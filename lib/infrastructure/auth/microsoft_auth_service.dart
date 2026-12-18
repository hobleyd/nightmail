import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';

import '../../core/error/exceptions.dart';
import '../../domain/entities/graph_endpoints.dart';
import 'auth_service.dart';
import 'auth_browser_launcher.dart';
import 'auth_token.dart';
import 'loopback_auth_flow.dart';
import 'oauth_state.dart';
import 'sign_in_identity.dart';
import 'token_refresh_coordinator.dart';
import 'token_refresh_error.dart';
import 'token_storage.dart';
import 'web_auth_stub.dart' if (dart.library.html) 'web_auth_web.dart';
import '../../core/platform/platform.dart';

/// Microsoft identity platform OAuth2 + PKCE implementation.
///
/// Requires an Azure AD app registration with:
///   - Platform: Mobile and Desktop (for native/desktop), or Single-page
///     application (for web)
///   - Redirect URI matching [redirectUri]
///   - API permissions: Mail.Read, Mail.ReadWrite, Mail.Send, Calendars.ReadWrite, Tasks.ReadWrite, offline_access
///
/// The same flow signs in to a NightMail Server: [endpoints] then names the
/// server's authorization and token endpoints and the scopes it publishes, in
/// place of Microsoft's authority for [tenantId] and the Graph scope list.
class MicrosoftAuthService implements AuthService {
  MicrosoftAuthService({
    required this.clientId,
    required this.tenantId,
    required this.redirectUri,
    required this._tokenStorage,
    this.clientSecret,
    this.extraScopes = const [],
    this.verifySignIn,
    GraphEndpoints? endpoints,
    Dio? httpClient,
  })  : endpoints = endpoints ?? GraphEndpoints.microsoft(tenantId: tenantId),
        _http = httpClient ?? Dio();

  final String clientId;

  /// Microsoft's tenant, which picks the authority when [endpoints] is the
  /// Microsoft default. Meaningless — and unused — for a NightMail Server.
  final String tenantId;

  /// Where this account signs in, and what it asks for. Microsoft's endpoints
  /// for [tenantId] unless given; see [GraphEndpoints].
  final GraphEndpoints endpoints;
  final String redirectUri;
  final String? clientSecret;
  final TokenStorage _tokenStorage;
  final Dio _http;

  /// Scopes to request on top of [_scopes], for a flow that exists *only* to
  /// ask for them — today, file read access for the cloud-document preview
  /// ([filesReadScope]).
  ///
  /// Microsoft only: a NightMail Server is asked for exactly the scopes it
  /// published, so these are dropped there — see [_signInScopes].
  ///
  /// Deliberately not part of [_scopes]. `Files.Read.All` is a scope a tenant
  /// may require an administrator to consent to, and an unconsented scope in
  /// the authorization request fails the request outright (AADSTS65001) — which
  /// would mean nobody in that tenant could add an account at all, over a
  /// feature they may never use. So it is asked for on its own, when the user
  /// clicks a SharePoint link and says yes, and everything else keeps working
  /// whether it is granted or refused.
  final List<String> extraScopes;

  /// Run on the token an interactive [signIn] produces, *before* it is stored.
  /// Throwing an [AuthException] refuses it: nothing is written, and whatever
  /// token was stored before stays. See `GmailAuthService.verifySignIn` and
  /// `sign_in_identity.dart`.
  final SignInVerifier? verifySignIn;

  // On Windows, Linux and macOS, open the system browser with a localhost
  // loopback redirect.
  // Microsoft Azure AD accepts any http://localhost:{port} for public-client
  // (Mobile and Desktop) app registrations without needing to pre-register the
  // specific port — RFC 8252 §7.3 / MSAL loopback support.
  //
  // On web: serve callback.html from the same origin so the BroadcastChannel
  // can relay the code back. On other native platforms: use the custom URI
  // scheme that ASWebAuthenticationSession / Custom Tabs intercept.
  static const _loopbackPort = 34571;

  // Windows and Linux run the loopback through flutter_web_auth_2's own Dart
  // server (`useWebview: false`).
  static bool get _usePluginLoopback =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux);

  // macOS runs it through [LoopbackAuthFlow] in the default browser, not
  // ASWebAuthenticationSession. Since macOS 14.4 that session is handed to the
  // default browser whenever the browser claims to support it, and Firefox
  // took the hand-off and never showed the page: Firefox came to the front,
  // nothing loaded, and NightMail spun until the plugin's timeout (December
  // 2026). A plain URL in the default browser plus our own listener does not
  // depend on any browser implementing that API.
  static bool get _useOwnLoopback => !kIsWeb && Platform.isMacOS;

  // iOS uses ASWebAuthenticationSession; Android uses Custom Tabs. Both
  // handle the nightmail:// custom scheme intercept natively, so they use the
  // stored redirectUri instead. Must agree with the branch taken in [signIn]:
  // a redirect_uri pointing where nothing is listening hangs until timeout.
  static bool get _useLoopback => _usePluginLoopback || _useOwnLoopback;

  String get _effectiveRedirectUri {
    if (kIsWeb) {
      return '${Uri.base.origin}/callback.html';
    }
    if (_useLoopback) {
      return 'http://localhost:$_loopbackPort';
    }
    return redirectUri;
  }

  static const _scopes = [
    'openid',
    'profile',
    'email',
    'offline_access',
    'https://graph.microsoft.com/User.Read',
    'https://graph.microsoft.com/Mail.Read',
    'https://graph.microsoft.com/Mail.ReadWrite',
    'https://graph.microsoft.com/Mail.Send',
    'https://graph.microsoft.com/MailboxSettings.Read',
    'https://graph.microsoft.com/Calendars.ReadWrite',
    'https://graph.microsoft.com/Tasks.ReadWrite',
    'https://graph.microsoft.com/User.Read.All',
    // Bulk address-book caching for the recipient typeahead: Contacts.Read
    // covers /me/contacts and People.Read covers /me/people. Accounts
    // authorised before these were added keep a token without them and 403 on
    // those two collections until they are re-authenticated from Settings —
    // GraphApiDatasourceImpl.fetchAllContacts records that as a partial sync
    // and still caches the Entra directory, which only needs User.Read.All.
    'https://graph.microsoft.com/Contacts.Read',
    'https://graph.microsoft.com/People.Read',
    // The tenant's room directory (`/places/microsoft.graph.room`), for the
    // event form's Location picker. Added after release, so accounts authorised
    // earlier hold a token without it and 403 on /places until they are
    // re-authenticated from Settings — GraphApiDatasourceImpl.getMeetingRooms
    // falls back to the beta findRooms endpoint (names and addresses only,
    // covered by the calendar permissions above) rather than showing an empty
    // picker. Free/busy for a room needs nothing extra: Calendars.ReadWrite
    // already covers getSchedule, which answers for rooms as it does for people.
    'https://graph.microsoft.com/Place.Read.All',
    // Shared mailboxes (Settings > Add Shared Mailbox): plain Mail.* only
    // covers this user's own mailbox, so `/users/{sharedAddress}/...` 403s
    // without the `.Shared` variants even when Exchange has granted Full
    // Access. Calendars.ReadWrite.Shared mirrors that for the shared
    // mailbox's calendar. Added after release, so accounts authorised
    // earlier hold a token without these and must be re-authenticated from
    // Settings before a shared mailbox can be added against them.
    'https://graph.microsoft.com/Mail.Read.Shared',
    'https://graph.microsoft.com/Mail.ReadWrite.Shared',
    'https://graph.microsoft.com/Mail.Send.Shared',
    'https://graph.microsoft.com/Calendars.ReadWrite.Shared',
  ];

  /// Read access to the account's OneDrive and the SharePoint sites it can
  /// reach, for previewing a document a message links to. Requested
  /// incrementally — see [extraScopes] for why it is not in [_scopes].
  ///
  /// `Files.Read.All` covers `/shares/{id}/driveItem`, which is how a sharing
  /// link is resolved, for both OneDrive and SharePoint content. `Sites.Read.All`
  /// is not part of this grant: the sharing-link route does not need it, and
  /// a tenant that restricts user consent is likelier to stop at it. Browsing
  /// SharePoint sites asks for it separately ([sitesReadScope]).
  static const filesReadScope = 'https://graph.microsoft.com/Files.Read.All';

  /// Whether a token's granted `scope` carries [filesReadScope].
  ///
  /// Microsoft echoes granted scopes back on both the token and refresh
  /// responses, so the stored token is the record of what was consented to —
  /// there is no separate flag to keep in step with it. Matched on the
  /// permission name because the response abbreviates the resource prefix.
  static bool grantsFileAccess(String? scope) =>
      scope != null && scope.contains('Files.Read');

  /// Write access to the account's OneDrive and the SharePoint files it can
  /// edit, for *sharing* a file the compose window links to with recipients
  /// who cannot open it (`/items/{id}/invite`). `Files.Read.All` cannot invite
  /// anybody. Requested incrementally — see [extraScopes] — and only when the
  /// sender chooses to share, never to browse or attach.
  static const filesReadWriteScope =
      'https://graph.microsoft.com/Files.ReadWrite.All';

  /// Whether a token's granted `scope` carries [filesReadWriteScope]. Whole
  /// tokens, not a substring: [grantsFileAccess]'s `Files.Read` is a prefix of
  /// it.
  static bool grantsFileWrite(String? scope) =>
      _hasScope(scope, filesReadWriteScope, 'Files.ReadWrite.All');

  /// Whether a token carries exactly [filesReadScope] — what a refresh may ask
  /// for again. [grantsFileAccess] also accepts the write scope, and asking a
  /// refresh for `Files.Read.All` on a token consented only to the write one
  /// would fail the refresh.
  static bool _grantsFileReadExactly(String? scope) =>
      _hasScope(scope, filesReadScope, 'Files.Read.All');

  /// Read access to the SharePoint sites the user can reach, for the compose
  /// picker's *SharePoint sites* view: `/me/followedSites`, `/sites?search=`
  /// and a site's `/drives` all need it, where [filesReadScope] reaches a
  /// library only once something hands over its drive id. Requested
  /// incrementally — see [extraScopes] — only when the sender opens that view
  /// and presses Grant access, never to preview, browse OneDrive or search.
  ///
  /// Kept apart from [filesReadScope] so a tenant that refuses it (user consent
  /// restricted to low-impact permissions) still previews, browses and
  /// searches files.
  static const sitesReadScope = 'https://graph.microsoft.com/Sites.Read.All';

  /// Whether a token carries [sitesReadScope]. Whole tokens: `Sites.Read` is
  /// a prefix of `Sites.ReadWrite.All`, which a refresh must not mistake for
  /// it.
  static bool grantsSitesRead(String? scope) =>
      _hasScope(scope, sitesReadScope, 'Sites.Read.All');

  static bool _hasScope(String? scope, String full, String short) {
    if (scope == null || scope.isEmpty) return false;
    return scope.split(RegExp(r'\s+')).any((s) => s == full || s == short);
  }

  /// Write access to the mailbox's own settings, which is what an automatic
  /// reply ("out of office") is stored in. Requested incrementally — see
  /// [extraScopes].
  ///
  /// Deliberately not in [_scopes], for a reason the other incremental scopes
  /// do not have: `MailboxSettings.ReadWrite` *supersedes* the
  /// `MailboxSettings.Read` already in the base set, so moving it there would
  /// leave every account authorised before today holding a token that reads
  /// the setting fine and 403s the moment the user presses Save — a silent
  /// failure a long way from the button that caused it. Asking for it when the
  /// user first saves an out-of-office puts the consent exactly where the
  /// action is, and existing accounts need nothing done to them beforehand.
  static const mailboxSettingsWriteScope =
      'https://graph.microsoft.com/MailboxSettings.ReadWrite';

  /// Whether a token's granted `scope` carries [mailboxSettingsWriteScope].
  ///
  /// Microsoft echoes granted scopes back on the token and every refresh, so
  /// the stored token is the record of the grant — no separate flag to fall
  /// out of step with it. Matched on whole tokens rather than by substring,
  /// because `MailboxSettings.Read` is a prefix of `MailboxSettings.ReadWrite`
  /// and a `contains` test in the other direction would read the base scope as
  /// the write one.
  static bool grantsMailboxSettingsWrite(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    return scope.split(RegExp(r'\s+')).any((s) =>
        s == mailboxSettingsWriteScope || s == 'MailboxSettings.ReadWrite');
  }

  /// Reporting a message to Microsoft as phishing — Graph's threat submission
  /// API, the channel Outlook's own Report button feeds. Requested
  /// incrementally — see [extraScopes].
  ///
  /// Two reasons it can never join [_scopes]. Microsoft marks it *admin
  /// consent required*, so an authorization request naming it fails outright
  /// (AADSTS65001) in every tenant whose administrator has not approved it —
  /// which would mean nobody in that tenant could add an account at all, over
  /// a button they may never press. And the API behind it is still `/beta`,
  /// which is no reason to put its consent screen in front of signing in.
  /// Asked for the first time the user reports phishing from a Microsoft
  /// account; see `AccountManager.requestThreatSubmissionAccess`.
  static const threatSubmissionScope =
      'https://graph.microsoft.com/ThreatSubmission.ReadWrite';

  /// Whether a token's granted `scope` carries [threatSubmissionScope].
  ///
  /// Microsoft echoes granted scopes back on the token and every refresh, so
  /// the stored token is the record of the grant. Matched on whole tokens, not
  /// by substring: `ThreatSubmission.Read` is a prefix of the scope wanted
  /// here. The `.All` variant is deliberately *not* accepted — a token could
  /// only carry it if it had been asked for, and [_refreshScopes] re-requests
  /// exactly this scope, which a tenant that consented to the other would
  /// refuse.
  static bool grantsThreatSubmission(String? scope) {
    if (scope == null || scope.isEmpty) return false;
    return scope.split(RegExp(r'\s+')).any((s) =>
        s == threatSubmissionScope || s == 'ThreatSubmission.ReadWrite');
  }

  /// Teams chats: listing them, reading and sending messages, starting a
  /// one-on-one. Requested incrementally — see [extraScopes] — the first time
  /// the Chat pane or window is opened on a Microsoft account. User-consentable,
  /// so it is asked for alone and never waits on [channelScopes].
  static const chatScope = 'https://graph.microsoft.com/Chat.ReadWrite';

  /// Whether a token's granted `scope` carries [chatScope]. Whole tokens:
  /// `Chat.Read` is a prefix of it.
  static bool grantsChat(String? scope) =>
      _hasScope(scope, chatScope, 'Chat.ReadWrite');

  /// Team channels: the teams and channels the user is in, their posts and
  /// replies. Asked for separately from [chatScope] because
  /// `ChannelMessage.Read.All` is *admin consent required* — one request
  /// carrying it fails outright (AADSTS65001) in a tenant whose administrator
  /// has not approved it, and chats must still work there.
  static const channelScopes = [
    'https://graph.microsoft.com/Team.ReadBasic.All',
    'https://graph.microsoft.com/Channel.ReadBasic.All',
    'https://graph.microsoft.com/ChannelMessage.Read.All',
    'https://graph.microsoft.com/ChannelMessage.Send',
  ];

  /// Whether a token carries every one of [channelScopes].
  static bool grantsChannels(String? scope) => channelScopes.every(
      (full) => _hasScope(scope, full, full.split('/').last));

  /// Removing someone from a group chat (`DELETE /chats/{id}/members/{id}`
  /// has no other delegated permission; adding works under [chatScope]).
  /// *Admin consent required*, so asked for alone, from the members dialog,
  /// and never with [chatScope] — a refusal must not take chats down.
  static const chatMemberScope =
      'https://graph.microsoft.com/ChatMember.ReadWrite';

  /// Whether a token carries [chatMemberScope]. Whole tokens:
  /// `ChatMember.ReadWrite` is a prefix of `ChatMember.ReadWrite.All`.
  static bool grantsChatMembers(String? scope) =>
      _hasScope(scope, chatMemberScope, 'ChatMember.ReadWrite');

  /// A channel's roster and changing it: `ChannelMember.ReadWrite.All` lists
  /// and changes a private or shared channel's; a standard channel's members
  /// are its team's, listed and changed under `TeamMember.ReadWrite.All` —
  /// `TeamMember.ReadWriteNonOwnerRole.All` would do for the change but
  /// cannot list the team (`team-list-members` wants `TeamMember.Read.All`
  /// or this), and the membership id a removal takes comes from that list.
  /// Both *admin consent required*; asked for from the members dialog, apart
  /// from [channelScopes] and [chatMemberScope].
  static const channelMemberScopes = [
    'https://graph.microsoft.com/ChannelMember.ReadWrite.All',
    'https://graph.microsoft.com/TeamMember.ReadWrite.All',
  ];

  /// Whether a token carries every one of [channelMemberScopes].
  static bool grantsChannelMembers(String? scope) => channelMemberScopes
      .every((full) => _hasScope(scope, full, full.split('/').last));

  /// The scopes a refresh must ask for: the base set, plus any incremental
  /// scope this token already carries.
  ///
  /// Load-bearing. A refresh names the scopes it wants, so refreshing with
  /// [_scopes] alone would quietly hand back an access token *without*
  /// `Files.Read.All` an hour after the user granted it — the grant would look
  /// like it had lapsed. Asking for an incremental scope that was never
  /// consented to fails the refresh, so it is added only when the token proves
  /// it was.
  ///
  /// A NightMail Server is asked for exactly what it published, every time:
  /// the incremental scopes are Graph permission URIs only Microsoft knows.
  List<String> _refreshScopes(AuthToken token) => endpoints.isMicrosoft
      ? [
          ..._scopes,
          if (_grantsFileReadExactly(token.scope)) filesReadScope,
          if (grantsFileWrite(token.scope)) filesReadWriteScope,
          if (grantsSitesRead(token.scope)) sitesReadScope,
          if (grantsMailboxSettingsWrite(token.scope))
            mailboxSettingsWriteScope,
          if (grantsThreatSubmission(token.scope)) threatSubmissionScope,
          if (grantsChat(token.scope)) chatScope,
          if (grantsChannels(token.scope)) ...channelScopes,
          if (grantsChatMembers(token.scope)) chatMemberScope,
          if (grantsChannelMembers(token.scope)) ...channelMemberScopes,
        ]
      : _serverScopes;

  /// What an interactive sign-in asks for: the base set plus [extraScopes]
  /// for Microsoft, the published set alone for a NightMail Server.
  List<String> get _signInScopes =>
      endpoints.isMicrosoft ? [..._scopes, ...extraScopes] : _serverScopes;

  List<String> get _serverScopes => endpoints.scopes ?? const [];

  /// [_refreshScopes], for tests. A refresh that drops an incremental scope
  /// hands back a token without it an hour after the user granted it, and the
  /// grant reads as having lapsed — a failure with no visible cause anywhere
  /// near this file.
  @visibleForTesting
  List<String> refreshScopesFor(AuthToken token) => _refreshScopes(token);

  /// What a plain sign-in asks for, for tests. An incremental scope that leaks
  /// into this list puts its consent screen in front of adding an account.
  @visibleForTesting
  static List<String> get baseScopes => List.unmodifiable(_scopes);

  /// The authorization request [signIn] opens, visible so the endpoint and
  /// the scopes it carries can be pinned without driving a browser.
  @visibleForTesting
  Uri buildAuthorizationUri({
    required String codeChallenge,
    required String state,
  }) =>
      Uri.parse(endpoints.authorizationEndpoint).replace(
        queryParameters: {
          'client_id': clientId,
          'response_type': 'code',
          'redirect_uri': _effectiveRedirectUri,
          'scope': _signInScopes.join(' '),
          'code_challenge': codeChallenge,
          'code_challenge_method': 'S256',
          'state': state,
          'response_mode': 'query',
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

    // On web, flutter_web_auth_2 is bypassed because Microsoft's COOP headers
    // sever window.opener in the popup, breaking its postMessage approach.
    // We use BroadcastChannel instead (see web_auth_web.dart / callback.html).
    //
    // preferEphemeral=true: on macOS without a sandbox, ASWebAuthenticationSession
    // would otherwise try to share session cookies via the Keychain (requiring
    // keychain-access-groups entitlement). Ephemeral mode skips that store.
    assert(() {
      // ignore: avoid_print
      print('[MicrosoftAuth] tenantId=$tenantId clientId=$clientId redirectUri=$_effectiveRedirectUri');
      // ignore: avoid_print
      print('[MicrosoftAuth] Opening: ${authUri.toString()}');
      return true;
    }());

    final String resultUrl;
    if (kIsWeb) {
      resultUrl = await authenticateWeb(authUri.toString());
    } else if (_useOwnLoopback) {
      // The redirect says `localhost` (what the app registration carries) and
      // the listener binds 127.0.0.1 — the same pairing the plugin's server
      // has run on Windows. Browsers fall back to IPv4 when ::1 refuses.
      resultUrl = await const LoopbackAuthFlow(
        launcher: AuthBrowserLauncher(preferChrome: false),
      ).authenticate(
        authorizationUrl: authUri,
        port: _loopbackPort,
        expectedState: state,
      );
    } else {
      // Windows/Linux: open the system browser + local server instead of
      // WebView2/WebKitGTK, which don't reliably fire NavigationStarting for
      // custom URI scheme redirects.
      // macOS/iOS/Android: ASWebAuthenticationSession / Custom Tabs handle
      // the nightmail:// intercept natively so WebView is not needed.
      final String callbackScheme = _usePluginLoopback
          ? 'http://localhost:$_loopbackPort'
          : 'nightmail';
      final FlutterWebAuth2Options authOptions = _usePluginLoopback
          ? const FlutterWebAuth2Options(useWebview: false)
          : const FlutterWebAuth2Options(preferEphemeral: true);

      try {
        resultUrl = await FlutterWebAuth2.authenticate(
          url: authUri.toString(),
          callbackUrlScheme: callbackScheme,
          options: authOptions,
        );
        assert(() {
          // ignore: avoid_print
          print('[MicrosoftAuth] Callback received: $resultUrl');
          return true;
        }());
      } catch (e) {
        assert(() {
          // ignore: avoid_print
          print('[MicrosoftAuth] Auth failed: $e');
          return true;
        }());
        rethrow;
      }
    }

    final uri = Uri.parse(resultUrl);
    final code = uri.queryParameters['code'];
    final error = uri.queryParameters['error'];

    if (error != null) {
      final description = uri.queryParameters['error_description'] ?? error;
      throw AuthException(message: description);
    }

    if (code == null) {
      throw const AuthException(message: 'No authorization code received');
    }

    // Checked on every path. Neither the plugin's own loopback server
    // (Windows/Linux) nor the `nightmail://` intercept nor the web popup does
    // it for us, and the plugin's server resolves on the first request
    // carrying a code just as ours used to.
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
        endpoints.tokenEndpoint,
        data: {
          'client_id': clientId,
          'grant_type': 'refresh_token',
          'refresh_token': effective.refreshToken,
          'scope': _refreshScopes(effective).join(' '),
          'redirect_uri': _effectiveRedirectUri,
          if (clientSecret != null && clientSecret!.isNotEmpty)
            'client_secret': clientSecret!,
        },
        options: Options(
          contentType: 'application/x-www-form-urlencoded',
        ),
      );

      final raw = AuthToken.fromJson(response.data as Map<String, dynamic>);
      // Microsoft may omit refresh_token from refresh responses; preserve the existing one.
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
        endpoints.tokenEndpoint,
        data: {
          'client_id': clientId,
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': _effectiveRedirectUri,
          'code_verifier': codeVerifier,
          if (clientSecret != null && clientSecret!.isNotEmpty)
            'client_secret': clientSecret!,
        },
        options: Options(
          contentType: 'application/x-www-form-urlencoded',
        ),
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
        return data['error_description'] as String? ??
            data['error'] as String?;
      }
    } catch (_) {}
    return null;
  }
}
