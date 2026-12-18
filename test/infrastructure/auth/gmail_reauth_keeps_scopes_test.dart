import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/infrastructure/auth/gmail_auth_service.dart';
import 'package:nightmail/infrastructure/auth/token_storage.dart';

/// December 2026: signing in again from the re-auth banner asked Google for
/// the mail scopes alone, without `include_granted_scopes`, and Google
/// replaced the grant rather than adding to it. Chat, Drive and Meet were
/// gone, and every Chat call answered 403. Every sign-in keeps what the
/// account had already granted.
void main() {
  GmailAuthService service({List<String> extraScopes = const []}) =>
      GmailAuthService(
        clientId: 'client',
        clientSecret: '',
        redirectUri: 'nightmail://auth',
        tokenStorage: TokenStorage(const FlutterSecureStorage()),
        accountEmail: 'me@contoso.com',
        extraScopes: extraScopes,
      );

  String? includeGranted(GmailAuthService s) => s
      .buildAuthorizationUri(codeChallenge: 'c', state: 's')
      .queryParameters['include_granted_scopes'];

  test('a plain re-auth keeps the scopes already granted', () {
    expect(includeGranted(service()), 'true');
  });

  test('an incremental request keeps them too', () {
    expect(
      includeGranted(service(extraScopes: GmailAuthService.chatScopes)),
      'true',
    );
  });
}
