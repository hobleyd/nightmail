import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/infrastructure/auth/auth_token.dart';
import 'package:nightmail/infrastructure/auth/gmail_auth_service.dart';
import 'package:nightmail/infrastructure/auth/microsoft_auth_service.dart';
import 'package:nightmail/infrastructure/auth/token_storage.dart';

/// The scopes that change who is in a chat or channel are incremental, asked
/// for from the members dialog. On Microsoft 365 every one needs a tenant
/// administrator, so none may ride along with sign-in, chat or channel
/// consent — a refusal would take those down — and a refresh must keep each
/// only once the token proves it was granted.
MicrosoftAuthService _microsoft() => MicrosoftAuthService(
      clientId: 'client',
      tenantId: 'common',
      redirectUri: 'nightmail://auth',
      tokenStorage: TokenStorage(const FlutterSecureStorage()),
    );

AuthToken _token(String scope) => AuthToken(
      accessToken: 'a',
      expiresAt: DateTime.now().add(const Duration(hours: 1)),
      refreshToken: 'r',
      scope: scope,
    );

void main() {
  const member = [
    MicrosoftAuthService.chatMemberScope,
    ...MicrosoftAuthService.channelMemberScopes,
  ];

  test('Microsoft: never at sign-in, never with chat or channel consent', () {
    for (final s in member) {
      expect(MicrosoftAuthService.baseScopes, isNot(contains(s)));
      expect(MicrosoftAuthService.channelScopes, isNot(contains(s)));
      expect(s, isNot(MicrosoftAuthService.chatScope));
    }
  });

  test('ChatMember.ReadWrite.All is not read as ChatMember.ReadWrite', () {
    expect(MicrosoftAuthService.grantsChatMembers('ChatMember.ReadWrite.All'),
        isFalse);
    expect(MicrosoftAuthService.grantsChatMembers('openid ChatMember.ReadWrite'),
        isTrue);
  });

  test('channel members need both scopes', () {
    expect(
        MicrosoftAuthService.grantsChannelMembers(
            'ChannelMember.ReadWrite.All'),
        isFalse);
    expect(
        MicrosoftAuthService.grantsChannelMembers(
            'ChannelMember.ReadWrite.All TeamMember.ReadWrite.All'),
        isTrue);
  });

  test('a refresh keeps each member grant only when the token carries it', () {
    final none = _microsoft()
        .refreshScopesFor(_token('openid Chat.ReadWrite'));
    for (final s in member) {
      expect(none, isNot(contains(s)));
    }
    final chat = _microsoft().refreshScopesFor(
        _token('openid Chat.ReadWrite ChatMember.ReadWrite'));
    expect(chat, contains(MicrosoftAuthService.chatMemberScope));
    for (final s in MicrosoftAuthService.channelMemberScopes) {
      expect(chat, isNot(contains(s)));
    }
    final channel = _microsoft().refreshScopesFor(_token(
        'openid ChannelMember.ReadWrite.All TeamMember.ReadWrite.All'));
    expect(channel, containsAll(MicrosoftAuthService.channelMemberScopes));
    expect(channel, isNot(contains(MicrosoftAuthService.chatMemberScope)));
  });

  test('Google: never at sign-in nor with the chat scopes; read by whole '
      'scope', () {
    for (final email in [null, 'someone@gmail.com', 'me@contoso.com']) {
      expect(GmailAuthService.scopesForAccount(email),
          isNot(contains(GmailAuthService.chatMembershipScope)));
    }
    expect(GmailAuthService.chatScopes,
        isNot(contains(GmailAuthService.chatMembershipScope)));
    expect(
        GmailAuthService.grantsChatMemberships(
            'https://www.googleapis.com/auth/chat.memberships.readonly'),
        isFalse);
    expect(
        GmailAuthService.grantsChatMemberships(
            'openid https://www.googleapis.com/auth/chat.memberships'),
        isTrue);
    expect(GmailAuthService.grantsChatMemberships(null), isFalse);
  });
}
