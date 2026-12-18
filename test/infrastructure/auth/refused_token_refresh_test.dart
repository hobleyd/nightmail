import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/infrastructure/auth/auth_service.dart';
import 'package:nightmail/infrastructure/auth/auth_token.dart';
import 'package:nightmail/infrastructure/auth/gmail_auth_service.dart';
import 'package:nightmail/infrastructure/auth/microsoft_auth_service.dart';
import 'package:nightmail/infrastructure/auth/token_storage.dart';

/// December 2026: the Mac's timezone moved from Sydney (AEDT) to Brisbane
/// (AEST). Every stored token's `expires_at` was a local time with no offset,
/// so each now read an hour later than the provider's real expiry. Graph and
/// Google answered 401 ("Invalid token lifetime"), the interceptor asked for a
/// refresh, and the refresh handed back the very token just refused because
/// the local clock still called it valid. Every retry 401'd again, and every
/// account was flagged for sign-in.
void main() {
  group('AuthToken storage', () {
    test('expires_at is written in UTC', () {
      final token = AuthToken(
        accessToken: 'a',
        expiresAt: DateTime(2026, 12, 18, 14, 50),
      );
      final written = token.toJson()['expires_at'] as String;
      expect(written, endsWith('Z'));
      final read = AuthToken.fromStorageJson(token.toJson());
      expect(read.expiresAt.isAtSameMomentAs(token.expiresAt), isTrue);
    });

    test('a legacy local expires_at still parses', () {
      final read = AuthToken.fromStorageJson({
        'access_token': 'a',
        'expires_at': '2026-12-18T14:50:00.000',
      });
      expect(read.expiresAt, DateTime(2026, 12, 18, 14, 50));
    });
  });

  /// A token the local clock believes in, but which the provider refused.
  AuthToken refused() => AuthToken(
        accessToken: 'refused',
        expiresAt: DateTime.now().add(const Duration(minutes: 50)),
        refreshToken: 'refresh-me',
      );

  final services = <String, AuthService Function(TokenStorage, Dio)>{
    'MicrosoftAuthService': (storage, dio) => MicrosoftAuthService(
          clientId: 'id',
          tenantId: 'common',
          redirectUri: 'http://localhost',
          tokenStorage: storage,
          httpClient: dio,
        ),
    'GmailAuthService': (storage, dio) => GmailAuthService(
          clientId: 'id',
          clientSecret: 'secret',
          redirectUri: 'http://localhost',
          tokenStorage: storage,
          httpClient: dio,
        ),
  };

  for (final MapEntry(key: name, value: build) in services.entries) {
    group('$name.refreshToken', () {
      test('asks the endpoint for a new token in place of the refused one',
          () async {
        var calls = 0;
        final storage = _FakeTokenStorage('${name}_refused', refused());
        final service = build(
          storage,
          _dio(() {
            calls++;
            return {
              'access_token': 'new',
              'expires_in': 3600,
              'refresh_token': 'rotated',
            };
          }),
        );

        final token = await service.refreshToken(refused());

        expect(calls, 1);
        expect(token.accessToken, 'new');
        expect((await storage.loadToken())?.accessToken, 'new');
      });

      test('reuses a different token another caller just stored', () async {
        final fresh = AuthToken(
          accessToken: 'fresh',
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
          refreshToken: 'rotated',
        );
        final service = build(
          _FakeTokenStorage('${name}_raced', fresh),
          _dio(() => fail('the rotated refresh token must not be spent twice')),
        );

        final token = await service.refreshToken(refused());

        expect(token.accessToken, 'fresh');
      });
    });
  }
}

Dio _dio(Map<String, dynamic> Function() respond) => Dio()
  ..httpClientAdapter = _StubAdapter(
    (_) async => ResponseBody.fromString(
      jsonEncode(respond()),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    ),
  );

class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this._respond);

  final Future<ResponseBody> Function(RequestOptions) _respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _respond(options);

  @override
  void close({bool force = false}) {}
}

/// [TokenStorage] without the keychain.
class _FakeTokenStorage extends TokenStorage {
  _FakeTokenStorage(String key, this._token)
      : super(const FlutterSecureStorage(), storageKey: key);

  AuthToken? _token;

  @override
  Future<AuthToken?> loadToken() async => _token;

  @override
  Future<void> saveToken(AuthToken token) async => _token = token;

  @override
  Future<void> clearToken() async => _token = null;
}
