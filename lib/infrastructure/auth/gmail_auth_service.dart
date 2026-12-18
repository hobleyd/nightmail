import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';

import '../../core/error/exceptions.dart';
import '../../core/utils/consumer_email_domain.dart';
import 'auth_service.dart';
import 'auth_token.dart';
import 'loopback_auth_flow.dart';
import 'oauth_state.dart';
import 'sign_in_identity.dart';
import 'token_refresh_coordinator.dart';
import 'token_refresh_error.dart';
import 'token_storage.dart';
import 'web_auth_stub.dart' if (dart.library.html) 'web_auth_web.dart';
import '../../core/platform/platform.dart';

/// Google OAuth2 + PKCE implementation for Gmail and Google Calendar access.
///
/// Requires a Google Cloud Console project with:
///   - Application type: Desktop app (allows loopback redirect on Windows/Linux)
///   - API permissions: Gmail API, Google Calendar API
class GmailAuthService implements AuthService {
  GmailAuthService({
    required this.clientId,
    required this.clientSecret,
    required this.redirectUri,
    required this._tokenStorage,
    this.accountEmail,
    this.workspace = false,
    this.extraScopes = const [],
    this.verifySignIn,
    Dio? httpClient,
  }) : _http = httpClient ?? Dio();

  final String clientId;
  final String clientSecret;
  final String redirectUri;
  final TokenStorage _tokenStorage;
  final Dio _http;

  /// The account being signed in, when it is already known — i.e. every path
  /// except adding a brand-new account. Used only to decide whether the
  /// Workspace-admin room scope may be requested; see [_requestedScopes].
  final String? accountEmail;

  /// The user said this is a Google Workspace account when adding it — the
  /// "Google Workspace" button rather than "Gmail". Lets a brand-new account,
  /// whose address is not known yet, ask for the room scope on its first
  /// sign-in instead of only on a later re-auth. Ignored once [accountEmail]
  /// is known: the address decides then. See [scopesForAccount].
  final bool workspace;

  /// Scopes to request on top of the usual set, for a flow that exists *only*
  /// to ask for them — today, Drive read access for the cloud-document preview
  /// ([driveReadonlyScope]).
  ///
  /// Same reasoning as [_roomDirectoryScope], one step further: Google treats
  /// `drive.readonly` as a *restricted* scope, so quietly adding it to every
  /// sign-in would put a heavier consent screen (and, on the bundled client id,
  /// a verification requirement) in front of adding a mail account. It is asked
  /// for on its own, when the user clicks a Drive link and says yes.
  final List<String> extraScopes;

  /// Run on the token an interactive [signIn] produces, *before* it is stored.
  /// Throwing an [AuthException] refuses it: nothing is written, and whatever
  /// token was stored before stays. `AccountManager` uses it to make sure the
  /// mailbox that signed in is the one the account is for — see
  /// `sign_in_identity.dart`. Null when adding a brand-new account, where
  /// there is nothing yet to compare against.
  final SignInVerifier? verifySignIn;

  static const _scopes = [
    'openid',
    'profile',
    'email',
    'https://www.googleapis.com/auth/gmail.modify',
    'https://www.googleapis.com/auth/calendar.events',
    // Read-only access to calendarList entries (calendarList.get), needed to
    // resolve an event's reminders.useDefault into actual minutes — that
    // value lives on the CalendarList resource, not the Events resource
    // calendar.events grants access to. Without it, calendarList.get 403s
    // and every event using the calendar's default reminder (i.e. any event
    // without an explicit per-event override) silently gets no reminder.
    'https://www.googleapis.com/auth/calendar.calendarlist.readonly',
    // Free/busy lookups for meeting guests (freeBusy.query). calendar.events
    // does not cover it, so without this the scheduling assistant has no data
    // to show for a Gmail account. Accounts authorised before this scope was
    // added keep a token without it and 403 until they are signed in again —
    // GoogleCalendarDatasourceImpl.getAttendeesSchedule degrades to "unknown"
    // rather than surfacing an error in that case.
    'https://www.googleapis.com/auth/calendar.freebusy',
    'https://www.googleapis.com/auth/tasks',
    'https://www.googleapis.com/auth/contacts.readonly',
    'https://www.googleapis.com/auth/contacts.other.readonly',
    'https://www.googleapis.com/auth/directory.readonly',
  ];

  /// Lists the Workspace tenant's bookable rooms (Admin SDK
  /// `resources.calendars.list`) for the event form's Location picker.
  ///
  /// Deliberately *not* in [_scopes]: Google rejects the whole authorization
  /// request with `invalid_scope` when an `admin.directory.*` scope is asked for
  /// on a personal @gmail.com account, which would break adding one entirely.
  /// So it is only appended once we know the account is on a Workspace domain,
  /// or the user added it with the "Google Workspace" button ([workspace]) —
  /// see [_requestedScopes].
  /// Read-only access to Drive files, for previewing a document a message links
  /// to. Requested incrementally — see [extraScopes].
  ///
  /// `drive.readonly` is the narrowest scope that can read a file the user was
  /// merely *sent* a link to: `drive.file` is limited to files this app itself
  /// created or the user picked through Google's own picker, which a link in a
  /// message is neither.
  static const driveReadonlyScope =
      'https://www.googleapis.com/auth/drive.readonly';

  /// Whether a token's granted `scope` carries [driveReadonlyScope].
  ///
  /// Google echoes the granted scopes on both the code exchange and every
  /// refresh, so the stored token is the record of what was consented to — no
  /// separate flag to fall out of step with it.
  static bool grantsFileAccess(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    // Exact membership, not a substring test: `drive.metadata.readonly` grants
    // no file *content*, and a substring match on `auth/drive` would accept it.
    final granted = scope.split(RegExp(r'\s+')).toSet();
    return granted.contains(driveReadonlyScope) ||
        granted.contains('https://www.googleapis.com/auth/drive');
  }

  /// Full Drive access, for *sharing* a file the compose window links to with
  /// recipients who cannot open it (`permissions.create`). Requested
  /// incrementally — see [extraScopes] — and only when the sender chooses to
  /// share.
  ///
  /// Nothing narrower can do it: `drive.readonly` writes nothing, and
  /// `drive.file` reaches only files this app created or the user picked
  /// through Google's own picker, which NightMail's picker is not. Like
  /// `drive.readonly` it is restricted, which is the reason it is never asked
  /// for until the moment it is needed.
  static const driveScope = 'https://www.googleapis.com/auth/drive';

  /// Whether a token's granted `scope` carries [driveScope]. Exact membership:
  /// every narrower Drive scope starts with the same string.
  static bool grantsDriveWrite(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    return scope.split(RegExp(r'\s+')).contains(driveScope);
  }

  /// Full mailbox access, for permanently deleting mail (`messages.batchDelete`
  /// and `messages.delete`, which accept no lesser scope). Requested
  /// incrementally — see [extraScopes].
  ///
  /// Google classes this as *restricted*, and it is the broadest scope Gmail
  /// has: it carries send, read and delete over the whole mailbox. Putting it
  /// in [_scopes] would therefore put the heaviest consent screen Google shows
  /// — and, on a client id that has not been through verification, a warning
  /// interstitial — in front of *adding a mail account*, over an action most
  /// accounts will never take. It is asked for on its own, when the user
  /// empties the trash and agrees.
  static const fullMailScope = 'https://mail.google.com/';

  /// Whether a token's granted `scope` carries [fullMailScope].
  ///
  /// Google echoes the granted scopes on both the code exchange and every
  /// refresh, so the stored token is the record of the grant — the same
  /// reasoning as [grantsFileAccess], and the same reason there is no flag.
  static bool grantsFullMailAccess(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    // Exact membership. `gmail.modify` is a prefix of nothing here, but
    // `https://mail.google.com/` differing from the granted string by so much
    // as its trailing slash is a real possibility, so compare whole tokens
    // with the slash normalised rather than by substring.
    return scope
        .split(RegExp(r'\s+'))
        .any((s) => s == fullMailScope || s == 'https://mail.google.com');
  }

  /// Write access to the mailbox's settings, which is where Gmail keeps the
  /// vacation responder — an out-of-office reply. Requested incrementally —
  /// see [extraScopes].
  ///
  /// Reading the responder needs nothing new: `users.settings.getVacation`
  /// accepts `gmail.modify`, which is already in [_scopes], so the screen can
  /// show the mailbox's current state before anybody is asked for anything.
  /// Only `updateVacation` insists on this one, so the consent lands on Save
  /// rather than in front of *adding a mail account* — the same reasoning as
  /// [driveReadonlyScope] and [fullMailScope].
  static const mailSettingsScope =
      'https://www.googleapis.com/auth/gmail.settings.basic';

  /// Whether a token's granted `scope` lets it write the vacation responder.
  ///
  /// [fullMailScope] covers the settings endpoints too, so an account that has
  /// already granted it for permanently deleting mail is not asked again.
  static bool grantsMailSettingsAccess(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    final granted = scope.split(RegExp(r'\s+')).toSet();
    return granted.contains(mailSettingsScope) ||
        granted.contains(fullMailScope) ||
        granted.contains('https://mail.google.com');
  }

  /// Google Chat as the user: listing spaces and their members, finding and
  /// starting a direct message, reading and sending messages. Requested
  /// incrementally — see [extraScopes] — the first time Chat is opened on a
  /// Workspace account; never on `@gmail.com`, whose accounts Chat's API does
  /// not serve. `chat.spaces.create` rather than `chat.spaces`: starting a DM
  /// needs no power to rename or delete spaces.
  static const chatScopes = [
    'https://www.googleapis.com/auth/chat.spaces.readonly',
    'https://www.googleapis.com/auth/chat.spaces.create',
    'https://www.googleapis.com/auth/chat.messages',
    'https://www.googleapis.com/auth/chat.memberships.readonly',
    // Read and set the user's read state: the Chat button's unread dot, and
    // marking a space read when it is on screen.
    'https://www.googleapis.com/auth/chat.users.readstate',
  ];

  /// Whether a token's granted `scope` carries every one of [chatScopes].
  /// Exact membership: `chat.messages` is a prefix of
  /// `chat.messages.readonly`, which cannot send.
  static bool grantsChat(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    final granted = scope.split(RegExp(r'\s+')).toSet();
    return chatScopes.every(granted.contains);
  }

  /// Creating Google Meet meetings (`POST meet.googleapis.com/v2/spaces`)
  /// for a call from a chat avatar, and reading only the ones NightMail
  /// made. Sensitive. Requested incrementally — see [extraScopes] — the
  /// first time a call is started, never with [chatScopes]: [grantsChat]
  /// wants every one of those, so adding it there would send every account
  /// that already chats back through consent.
  static const meetScope =
      'https://www.googleapis.com/auth/meetings.space.created';

  /// Whether a token's granted `scope` carries [meetScope]. Exact
  /// membership, as [grantsChat].
  static bool grantsMeet(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    return scope.split(RegExp(r'\s+')).contains(meetScope);
  }

  /// Adding and removing people in a Chat space or group chat
  /// (`spaces.members.create`/`delete`). Sensitive — it must be on the OAuth
  /// client's consent screen. Requested incrementally — see [extraScopes] —
  /// from the members dialog, never with [chatScopes], for the same reason as
  /// [meetScope].
  static const chatMembershipScope =
      'https://www.googleapis.com/auth/chat.memberships';

  /// Whether a token's granted `scope` carries [chatMembershipScope]. Exact
  /// membership: it is a prefix of `chat.memberships.readonly`, which
  /// [chatScopes] holds.
  static bool grantsChatMemberships(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    return scope.split(RegExp(r'\s+')).contains(chatMembershipScope);
  }

  static const _roomDirectoryScope =
      'https://www.googleapis.com/auth/admin.directory.resource.calendar.readonly';


  /// The scopes to ask for, which depend on whether we already know who is
  /// signing in.
  ///
  /// Adding a new account cannot know from the address — the whole point of the
  /// flow is to find it out — so it goes by which button the user pressed:
  /// "Google Workspace" asks for [_roomDirectoryScope] up front, "Gmail" asks
  /// for [_scopes] only and that account's room picker falls back to the
  /// resource calendars the user has subscribed to
  /// (`GoogleCalendarDatasourceImpl._fetchRoomsFromCalendarList`) until it is
  /// signed in again from Settings, which *does* know the address. Non-admin
  /// Workspace users are granted the scope and still get 403 from the Admin
  /// SDK, which is handled the same way as not having it.
  List<String> get _requestedScopes => [
        ...scopesForAccount(accountEmail, workspace: workspace),
        ...extraScopes,
      ];

  /// The list above, for tests. What a sign-in *sends* is the thing that
  /// matters — an incremental scope that never reaches the authorization URL
  /// fails as a silent 403 later, a long way from here, and every check
  /// against the token it comes back with still passes because the token
  /// simply does not carry it.
  @visibleForTesting
  List<String> get requestedScopes => _requestedScopes;

  @visibleForTesting
  static List<String> scopesForAccount(
    String? accountEmail, {
    bool workspace = false,
  }) {
    // No address yet (adding an account): trust the button the user pressed.
    // A wrong press of "Google Workspace" with a personal account costs that
    // one sign-in an `invalid_scope` — see [signIn] — never a stored account.
    final email = accountEmail?.trim() ?? '';
    if (email.isEmpty) {
      return workspace ? [..._scopes, _roomDirectoryScope] : _scopes;
    }
    // Anything that is not a consumer domain is a Workspace (or Cloud
    // Identity) one, where the room scope is at worst refused by the API
    // rather than by the authorization endpoint. `isConsumerGoogleAddress` is
    // shared with the Out of Office screen — see its own doc for why there is
    // only one copy of that list.
    if (isConsumerGoogleAddress(accountEmail)) return _scopes;
    return [..._scopes, _roomDirectoryScope];
  }

  /// Visible for testing so the gating above can be asserted without driving a
  /// browser flow — getting it wrong breaks adding a personal Gmail account.
  @visibleForTesting
  static String get roomDirectoryScope => _roomDirectoryScope;

  static const _authEndpoint = 'https://accounts.google.com/o/oauth2/v2/auth';
  static const _tokenEndpoint = 'https://oauth2.googleapis.com/token';

  // Windows and Linux use the loopback server approach.
  // Google accepts the loopback IP (with any port) as a redirect URI for
  // Desktop app registrations at runtime per RFC 8252 §7.3 — no Console
  // registration required.
  //
  // Use the literal 127.0.0.1, NOT "localhost": flutter_web_auth_2's desktop
  // server binds only to IPv4 127.0.0.1, but on Windows "localhost" often
  // resolves to the IPv6 loopback (::1) first. The browser then redirects to
  // a socket nothing is listening on, the callback never arrives, and
  // authenticate() hangs until timeout — the sign-in silently fails.
  static const _loopbackPort = 34572;
  static const _loopbackRedirect = 'http://127.0.0.1:$_loopbackPort';

  /// Windows and Linux run the loopback flow through flutter_web_auth_2's own
  /// Dart server (`useWebview: false`).
  static bool get _usePluginLoopback =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux);

  /// macOS runs the same loopback flow, but through [LoopbackAuthFlow] instead
  /// of the plugin, so sign-in opens in Chrome rather than in Safari's WebKit.
  /// See the class doc there for why the plugin cannot be asked to do this.
  static bool get _useOwnLoopback => !kIsWeb && Platform.isMacOS;

  /// Both loopback paths redirect to [_loopbackRedirect]; only the custom
  /// scheme intercepted by Custom Tabs (Android) uses [redirectUri]. This must
  /// agree with the branch taken in [signIn] — a redirect_uri pointing where
  /// nothing is listening hangs the flow until it times out.
  static bool get _useLoopbackRedirect => _usePluginLoopback || _useOwnLoopback;

  String get _effectiveRedirectUri {
    if (kIsWeb) return '${Uri.base.origin}/callback.html';
    if (_useLoopbackRedirect) return _loopbackRedirect;
    return redirectUri;
  }

  /// The authorization URL [signIn] opens. Visible so its parameters can be
  /// pinned without driving a browser.
  @visibleForTesting
  Uri buildAuthorizationUri({
    required String codeChallenge,
    required String state,
  }) =>
      Uri.parse(_authEndpoint).replace(
        queryParameters: {
          'client_id': clientId,
          'response_type': 'code',
          'redirect_uri': _effectiveRedirectUri,
          'scope': _requestedScopes.join(' '),
          'code_challenge': codeChallenge,
          'code_challenge_method': 'S256',
          'state': state,
          'access_type': 'offline',
          'prompt': 'consent',
          // Keep everything already granted rather than replacing it with just
          // the scopes named here — on *every* sign-in. A flow run to add Drive
          // would otherwise come back holding only Drive, and a plain re-auth
          // (the sign-in banner) holding only mail: Chat, Drive and Meet were
          // silently dropped while the chat pane still thought Chat was granted,
          // and every Chat call 403'd (December 2026).
          'include_granted_scopes': 'true',
          // Pins the flow to the account we built the scope list for. Without it a
          // re-auth can land on a different account in the browser's session — and
          // if that one is a personal @gmail.com, the Workspace room scope it was
          // never meant to see comes with it and Google answers `invalid_scope`.
          if (accountEmail != null && accountEmail!.isNotEmpty)
            'login_hint': accountEmail!,
        },
      );

  @override
  Future<AuthToken> signIn() async {
    final codeVerifier = _generateCodeVerifier();
    final codeChallenge = _generateCodeChallenge(codeVerifier);
    // A local, not a field: nothing serialises sign-ins, and a redirect may
    // only ever be checked against the state the flow it belongs to sent.
    final state = generateOAuthState();

    final authUri =
        buildAuthorizationUri(codeChallenge: codeChallenge, state: state);

    final String resultUrl;
    if (kIsWeb) {
      resultUrl = await authenticateWeb(authUri.toString());
    } else if (_useOwnLoopback) {
      assert(() {
        // ignore: avoid_print
        print('[GmailAuth] own loopback redirectUri=$_effectiveRedirectUri');
        // ignore: avoid_print
        print('[GmailAuth] opening: $authUri');
        return true;
      }());
      resultUrl = await const LoopbackAuthFlow().authenticate(
        authorizationUrl: authUri,
        port: _loopbackPort,
        expectedState: state,
      );
      assert(() {
        // ignore: avoid_print
        print('[GmailAuth] callback received: $resultUrl');
        return true;
      }());
    } else {
      final String callbackScheme = _usePluginLoopback
          ? _loopbackRedirect
          : Uri.parse(redirectUri).scheme;
      final FlutterWebAuth2Options authOptions = _usePluginLoopback
          ? const FlutterWebAuth2Options(useWebview: false)
          : const FlutterWebAuth2Options(preferEphemeral: true);

      assert(() {
        // ignore: avoid_print
        print('[GmailAuth] loopback=$_usePluginLoopback '
            'redirectUri=$_effectiveRedirectUri callbackScheme=$callbackScheme');
        // ignore: avoid_print
        print('[GmailAuth] opening: $authUri');
        return true;
      }());

      try {
        resultUrl = await FlutterWebAuth2.authenticate(
          url: authUri.toString(),
          callbackUrlScheme: callbackScheme,
          options: authOptions,
        );
        assert(() {
          // ignore: avoid_print
          print('[GmailAuth] callback received: $resultUrl');
          return true;
        }());
      } catch (e) {
        assert(() {
          // ignore: avoid_print
          print('[GmailAuth] authenticate failed: $e');
          return true;
        }());
        rethrow;
      }
    }

    final uri = Uri.parse(resultUrl);
    final code = uri.queryParameters['code'];
    final error = uri.queryParameters['error'];

    if (error != null) {
      // Only reachable from the "Google Workspace" button: the room scope is
      // the one thing Google refuses for a personal account, and it is never
      // sent for an address already known to be one.
      if (error == 'invalid_scope' &&
          workspace &&
          (accountEmail ?? '').isEmpty) {
        throw const AuthException(
          message: 'That looks like a personal Google account. Use the Gmail '
              'button to add it.',
        );
      }
      final description = uri.queryParameters['error_description'] ?? error;
      throw AuthException(message: description);
    }

    if (code == null) {
      throw const AuthException(message: 'No authorization code received');
    }

    // Every path lands here — the loopback flow above checks it too, since it
    // has to decide which request *is* the redirect, but the plugin and web
    // paths have no listener of ours to do it in.
    verifyOAuthState(expected: state, redirect: uri);

    return exchangeCodeForToken(code: code, codeVerifier: codeVerifier);
  }

  @override
  Future<AuthToken> refreshToken(AuthToken currentToken) {
    // Coalesce with any concurrent refresh for this account so a rotated
    // refresh token is never spent twice (see TokenRefreshCoordinator).
    return TokenRefreshCoordinator.coalesce(
      _tokenStorage.storageKey,
      () => _performRefresh(currentToken),
    );
  }

  Future<AuthToken> _performRefresh(AuthToken currentToken) async {
    // Another instance may have refreshed while this call was queued behind it.
    // If storage now holds a *different* token that is no longer about to
    // expire, reuse it rather than spending our (now-stale) refresh token.
    // Never the one we were asked to replace: the interceptor refreshes on a
    // 401, and handing back the token the provider just refused — because the
    // local clock still called it valid — made every retry 401 again and
    // flagged the account for sign-in.
    final latest = await _tokenStorage.loadToken();
    if (latest != null &&
        latest.refreshToken != null &&
        latest.accessToken != currentToken.accessToken &&
        !latest.isAboutToExpire) {
      return latest;
    }
    final effective = latest ?? currentToken;
    if (effective.refreshToken == null) {
      throw const AuthException(message: 'No refresh token available');
    }

    try {
      final response = await _http.post(
        _tokenEndpoint,
        data: {
          'client_id': clientId,
          'client_secret': clientSecret,
          'grant_type': 'refresh_token',
          'refresh_token': effective.refreshToken,
        },
        options: Options(contentType: 'application/x-www-form-urlencoded'),
      );

      final raw = AuthToken.fromJson(response.data as Map<String, dynamic>);
      // Google omits refresh_token from refresh responses; preserve the existing one.
      final token = raw.refreshToken != null
          ? raw
          : AuthToken(
              accessToken: raw.accessToken,
              expiresAt: raw.expiresAt,
              refreshToken: effective.refreshToken,
              tokenType: raw.tokenType,
              scope: raw.scope,
            );
      await _tokenStorage.saveToken(token);
      return token;
    } on DioException catch (e) {
      final message = _extractErrorMessage(e) ?? e.message ?? e.toString();
      // NetworkException when the token endpoint was never reached; being
      // offline says nothing about the credentials. See tokenRefreshFailure.
      throw tokenRefreshFailure(e, message);
    }
  }

  @override
  Future<AuthToken?> getStoredToken() => _tokenStorage.loadToken();

  @override
  Future<void> signOut() async {
    await _tokenStorage.clearToken();
  }

  /// The code exchange, then [verifySignIn], then the store — in that order,
  /// so a refused token is never on disk, not even for the length of a check.
  /// Visible so the ordering can be pinned without driving a browser.
  @visibleForTesting
  Future<AuthToken> exchangeCodeForToken({
    required String code,
    required String codeVerifier,
  }) async {
    final AuthToken token;
    try {
      final response = await _http.post(
        _tokenEndpoint,
        data: {
          'client_id': clientId,
          'client_secret': clientSecret,
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': _effectiveRedirectUri,
          'code_verifier': codeVerifier,
        },
        options: Options(contentType: 'application/x-www-form-urlencoded'),
      );
      token = AuthToken.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      final message = _extractErrorMessage(e) ?? e.message ?? e.toString();
      throw AuthException(message: 'Token exchange failed: $message');
    }

    await verifySignIn?.call(token);
    await _tokenStorage.saveToken(token);
    return token;
  }

  String _generateCodeVerifier() {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
    final random = Random.secure();
    return List.generate(128, (_) => chars[random.nextInt(chars.length)])
        .join();
  }

  String _generateCodeChallenge(String verifier) {
    final bytes = utf8.encode(verifier);
    final digest = sha256.convert(bytes);
    return base64Url
        .encode(digest.bytes)
        .replaceAll('=', '')
        .replaceAll('+', '-')
        .replaceAll('/', '_');
  }

  String? _extractErrorMessage(DioException e) {
    try {
      final data = e.response?.data;
      if (data is Map) {
        return data['error_description'] as String? ?? data['error'] as String?;
      }
    } catch (_) {}
    return null;
  }
}
