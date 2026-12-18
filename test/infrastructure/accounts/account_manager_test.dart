import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Left, Right;
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/infrastructure/accounts/file_sites_refresh.dart';
import 'package:nightmail/core/config/oauth_client_id_storage.dart';
import 'package:nightmail/data/datasources/remote/gmail_datasource_impl.dart';
import 'package:nightmail/data/datasources/remote/graph_api_datasource_impl.dart';
import 'package:nightmail/data/datasources/remote/graph_drive_datasource_impl.dart';
import 'package:nightmail/domain/entities/cloud_document.dart';
import 'package:nightmail/domain/entities/graph_endpoints.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/infrastructure/accounts/account_manager.dart';
import 'package:nightmail/infrastructure/accounts/account_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mockito/mockito.dart';
import 'package:mockito/annotations.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'account_manager_test.mocks.dart';

class MockPathProviderPlatform extends Mock
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async => '.';
}

@GenerateMocks([AccountStorage, FlutterSecureStorage])
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PathProviderPlatform.instance = MockPathProviderPlatform();
  late AccountManager accountManager;
  late MockAccountStorage mockAccountStorage;
  late MockFlutterSecureStorage mockSecureStorage;

  setUp(() {
    mockAccountStorage = MockAccountStorage();
    mockSecureStorage = MockFlutterSecureStorage();
    accountManager = AccountManager(
      accountStorage: mockAccountStorage,
      secureStorage: mockSecureStorage,
      clientIdStorage: OAuthClientIdStorage(mockSecureStorage),
    );
  });

  /// A shared Microsoft mailbox holds no credentials of its own: its token
  /// lives under the signed-in owner's key (`_microsoftAuthConfig` resolves
  /// `parentAccountId` for exactly that). Asking the shared account directly
  /// reads no token at all — which reports "permission needed" forever, and
  /// then re-authenticates the wrong mailbox when the user agrees.
  group('out-of-office write access resolves the credential owner', () {
    const owner = MicrosoftAccount(
      id: 'owner-1',
      displayName: 'Owner',
      emailAddress: 'owner@contoso.com',
      tenantId: 'common',
    );
    const shared = MicrosoftAccount(
      id: 'shared-1',
      displayName: 'Support',
      emailAddress: 'support@contoso.com',
      tenantId: 'common',
      parentAccountId: 'owner-1',
    );

    String tokenJson(String scope) => jsonEncode({
          'access_token': 'a',
          'expires_at':
              DateTime.now().add(const Duration(hours: 1)).toIso8601String(),
          'refresh_token': 'r',
          'token_type': 'Bearer',
          'scope': scope,
        });

    Future<void> signIn(String ownerScope) async {
      when(mockAccountStorage.loadAccounts())
          .thenAnswer((_) async => [owner, shared]);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      when(mockSecureStorage.read(key: anyNamed('key')))
          .thenAnswer((_) async => null);
      when(mockSecureStorage.read(key: 'token_owner-1'))
          .thenAnswer((_) async => tokenJson(ownerScope));
      // The shared mailbox's own key holds nothing — that is the whole point.
      when(mockSecureStorage.read(key: 'token_shared-1'))
          .thenAnswer((_) async => null);
      await accountManager.initialize();
    }

    test('reads the owner\'s grant, not the shared mailbox\'s empty key',
        () async {
      await signIn('Mail.ReadWrite MailboxSettings.ReadWrite');
      expect(await accountManager.hasOutOfOfficeWriteAccess('shared-1'), isTrue);
    });

    test('and still reports a missing grant as missing', () async {
      await signIn('Mail.ReadWrite MailboxSettings.Read');
      expect(
          await accountManager.hasOutOfOfficeWriteAccess('shared-1'), isFalse);
      expect(await accountManager.hasOutOfOfficeWriteAccess('owner-1'), isFalse);
    });
  });

  /// The automatic post-sign-in profile prefill must never touch an account
  /// that has no profile of its own to fetch: IMAP has no directory API, and
  /// a shared mailbox's token is the owner's — `/me` there would write the
  /// owner's name and phone onto the shared account.
  group('prefillOwnProfileFields skips accounts without an own profile', () {
    const owner = MicrosoftAccount(
      id: 'owner-1',
      displayName: 'Owner',
      emailAddress: 'owner@contoso.com',
      tenantId: 'common',
    );
    const shared = MicrosoftAccount(
      id: 'shared-1',
      displayName: 'Support',
      emailAddress: 'support@contoso.com',
      tenantId: 'common',
      parentAccountId: 'owner-1',
    );
    const imap = ImapAccount(
      id: 'imap-1',
      displayName: 'IMAP',
      emailAddress: 'me@example.com',
      host: 'imap.example.com',
      port: 993,
      useSsl: true,
      smtpHost: 'smtp.example.com',
      smtpPort: 587,
      smtpUseSsl: false,
    );

    setUp(() async {
      when(mockAccountStorage.loadAccounts())
          .thenAnswer((_) async => [owner, shared, imap]);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      when(mockAccountStorage.saveAccounts(any)).thenAnswer((_) async {});
      when(mockAccountStorage.saveActiveIndex(any)).thenAnswer((_) async {});
      when(mockSecureStorage.read(key: anyNamed('key')))
          .thenAnswer((_) async => null);
      await accountManager.initialize();
      clearInteractions(mockAccountStorage);
    });

    test('IMAP account: nothing fetched, nothing saved', () async {
      expect(await accountManager.prefillOwnProfileFields('imap-1'), isFalse);
      verifyNever(mockAccountStorage.saveAccounts(any));
    });

    test('shared mailbox: nothing fetched, nothing saved', () async {
      expect(await accountManager.prefillOwnProfileFields('shared-1'), isFalse);
      verifyNever(mockAccountStorage.saveAccounts(any));
    });

    test('unknown account id: nothing saved', () async {
      expect(await accountManager.prefillOwnProfileFields('nope'), isFalse);
      verifyNever(mockAccountStorage.saveAccounts(any));
    });
  });

  group('AccountManager Sorting', () {
    test('should sort accounts alphabetically by display name on initialize', () async {
      final accounts = [
        const GmailAccount(id: '1', displayName: 'Zebra', emailAddress: 'z@test.com'),
        const GmailAccount(id: '2', displayName: 'Alpha', emailAddress: 'a@test.com'),
      ];

      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => accounts);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      when(mockSecureStorage.read(key: anyNamed('key'))).thenAnswer((_) async => null);

      await accountManager.initialize();

      expect(accountManager.accounts[0].displayName, 'Alpha');
      expect(accountManager.accounts[1].displayName, 'Zebra');
      // Original active index 0 was 'Zebra', which is now at index 1
      expect(accountManager.activeIndex, 1);
    });

    test('should sort by email if display name is empty', () async {
      final accounts = [
        const GmailAccount(id: '1', displayName: '', emailAddress: 'z@test.com'),
        const GmailAccount(id: '2', displayName: '', emailAddress: 'a@test.com'),
      ];

      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => accounts);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      when(mockSecureStorage.read(key: anyNamed('key'))).thenAnswer((_) async => null);

      await accountManager.initialize();

      expect(accountManager.accounts[0].emailAddress, 'a@test.com');
      expect(accountManager.accounts[1].emailAddress, 'z@test.com');
    });

    test('addAccount should maintain alphabetical order', () async {
       final accounts = [
        const GmailAccount(id: '1', displayName: 'Zebra', emailAddress: 'z@test.com'),
      ];

      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => accounts);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      when(mockAccountStorage.saveAccounts(any)).thenAnswer((_) async {});
      when(mockAccountStorage.saveActiveIndex(any)).thenAnswer((_) async {});
      when(mockSecureStorage.read(key: anyNamed('key'))).thenAnswer((_) async => null);

      await accountManager.initialize();

      final newAccount = const GmailAccount(id: '2', displayName: 'Alpha', emailAddress: 'a@test.com');
      await accountManager.addAccount(newAccount);

      expect(accountManager.accounts[0].displayName, 'Alpha');
      expect(accountManager.accounts[1].displayName, 'Zebra');
      // Alpha is active, so index should be 0
      expect(accountManager.activeIndex, 0);
    });

    test('updateAccount should maintain alphabetical order', () async {
      final accounts = [
        const GmailAccount(id: '1', displayName: 'Beta', emailAddress: 'b@test.com'),
        const GmailAccount(id: '2', displayName: 'Zebra', emailAddress: 'z@test.com'),
      ];

      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => accounts);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0); // Beta
      when(mockAccountStorage.saveAccounts(any)).thenAnswer((_) async {});
      when(mockAccountStorage.saveActiveIndex(any)).thenAnswer((_) async {});
      when(mockSecureStorage.read(key: anyNamed('key'))).thenAnswer((_) async => null);

      await accountManager.initialize();

      final updatedAccount = const GmailAccount(id: '2', displayName: 'Alpha', emailAddress: 'a@test.com');
      await accountManager.updateAccount(updatedAccount);

      expect(accountManager.accounts[0].displayName, 'Alpha');
      expect(accountManager.accounts[1].displayName, 'Beta');
      // Beta was active, now it's at index 1
      expect(accountManager.activeIndex, 1);
    });

    test('removeAccount should maintain alphabetical order of remaining accounts', () async {
      final accounts = [
        const ImapAccount(
          id: '1',
          displayName: 'Alpha',
          emailAddress: 'a@test.com',
          host: 'imap.test.com',
          port: 993,
          useSsl: true,
          smtpHost: 'smtp.test.com',
          smtpPort: 587,
          smtpUseSsl: false,
        ),
        const ImapAccount(
          id: '2',
          displayName: 'Beta',
          emailAddress: 'b@test.com',
          host: 'imap.test.com',
          port: 993,
          useSsl: true,
          smtpHost: 'smtp.test.com',
          smtpPort: 587,
          smtpUseSsl: false,
        ),
        const ImapAccount(
          id: '3',
          displayName: 'Zebra',
          emailAddress: 'z@test.com',
          host: 'imap.test.com',
          port: 993,
          useSsl: true,
          smtpHost: 'smtp.test.com',
          smtpPort: 587,
          smtpUseSsl: false,
        ),
      ];

      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => accounts);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 2); // Zebra
      when(mockAccountStorage.saveAccounts(any)).thenAnswer((_) async {});
      when(mockAccountStorage.saveActiveIndex(any)).thenAnswer((_) async {});
      when(mockSecureStorage.read(key: anyNamed('key')))
          .thenAnswer((_) async => null);
      when(mockSecureStorage.delete(key: anyNamed('key')))
          .thenAnswer((_) async {});

      await accountManager.initialize();

      await accountManager.removeAccount('2'); // Remove Beta

      expect(accountManager.accounts.length, 2);
      expect(accountManager.accounts[0].displayName, 'Alpha');
      expect(accountManager.accounts[1].displayName, 'Zebra');
      // Zebra was at index 2, now it should be at index 1
      expect(accountManager.activeIndex, 1);
      expect(accountManager.activeAccount!.displayName, 'Zebra');
    });
  });

  // ---------------------------------------------------------------------------
  // contactsDatasource lifecycle
  // ---------------------------------------------------------------------------

  void stubStorageEmpty() {
    when(mockSecureStorage.read(key: anyNamed('key')))
        .thenAnswer((_) async => null);
  }

  void stubSave() {
    when(mockAccountStorage.saveAccounts(any)).thenAnswer((_) async {});
    when(mockAccountStorage.saveActiveIndex(any)).thenAnswer((_) async {});
  }

  group('contactsDatasource lifecycle', () {
    test('is non-null after a Gmail account is added', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => []);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
      stubSave();

      await accountManager.initialize();
      await accountManager.addAccount(
          const GmailAccount(id: '1', displayName: 'Alice', emailAddress: 'a@gmail.com'));

      expect(accountManager.contactsDatasource, isNotNull);
    });

    test('is null for a Microsoft account', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => []);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
      stubSave();

      await accountManager.initialize();
      await accountManager.addAccount(const MicrosoftAccount(
          id: '1', displayName: 'Bob', emailAddress: 'b@corp.com', tenantId: 'tid'));

      expect(accountManager.contactsDatasource, isNull);
    });

    test('is cleared when the last account is removed', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const GmailAccount(id: '1', displayName: 'Alice', emailAddress: 'a@gmail.com'),
          ]);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
      stubSave();
      when(mockSecureStorage.delete(key: anyNamed('key')))
          .thenAnswer((_) async {});

      await accountManager.initialize();
      expect(accountManager.contactsDatasource, isNotNull);

      await accountManager.removeAccount('1');
      expect(accountManager.contactsDatasource, isNull);
    });
  });

  /// EmailRepositoryImpl reads activeAccount and emailDatasource together,
  /// before its first await, so a switch landing mid-fetch cannot bind one
  /// account's id to the other's data. That only holds if the two can never
  /// disagree — and they did, for the length of the storage write that used
  /// to sit between changing the index and rebuilding the datasources.
  group('activeAccount and emailDatasource change together', () {
    const graph = MicrosoftAccount(
      id: 'm',
      displayName: 'A Microsoft',
      emailAddress: 'm@contoso.com',
      tenantId: 'common',
    );
    const gmail = GmailAccount(
      id: 'g',
      displayName: 'B Gmail',
      emailAddress: 'g@gmail.com',
    );

    setUp(() {
      stubStorageEmpty();
      stubSave();
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
    });

    test('switchToAccount: the new datasource is in place before the index '
        'is persisted', () async {
      when(mockAccountStorage.loadAccounts())
          .thenAnswer((_) async => [graph, gmail]);
      await accountManager.initialize();
      expect(accountManager.emailDatasource, isA<GraphApiDatasourceImpl>());

      final persisted = Completer<void>();
      when(mockAccountStorage.saveActiveIndex(any))
          .thenAnswer((_) => persisted.future);

      final switching = accountManager.switchToAccount(1);
      // The caller has not had control back yet: this is the window a fetch
      // that reads the two "together" runs in.
      expect(accountManager.activeAccount?.id, 'g');
      expect(accountManager.emailDatasource, isA<GmailDatasourceImpl>(),
          reason: 'a fetch here would bind the Gmail account id to the '
              'Graph datasource');

      persisted.complete();
      await switching;
    });

    test('cycleToNextAccount: likewise', () async {
      when(mockAccountStorage.loadAccounts())
          .thenAnswer((_) async => [graph, gmail]);
      await accountManager.initialize();

      final persisted = Completer<void>();
      when(mockAccountStorage.saveActiveIndex(any))
          .thenAnswer((_) => persisted.future);

      final cycling = accountManager.cycleToNextAccount();
      expect(accountManager.activeAccount?.id, 'g');
      expect(accountManager.emailDatasource, isA<GmailDatasourceImpl>());

      persisted.complete();
      expect((await cycling).id, 'g');
    });

    test('addAccount: the new account and its datasource become active '
        'together', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [graph]);
      await accountManager.initialize();
      expect(accountManager.emailDatasource, isA<GraphApiDatasourceImpl>());

      final persisted = Completer<void>();
      when(mockAccountStorage.saveAccounts(any))
          .thenAnswer((_) => persisted.future);

      final adding = accountManager.addAccount(gmail);
      expect(accountManager.activeAccount?.id, 'g');
      expect(accountManager.emailDatasource, isA<GmailDatasourceImpl>());

      persisted.complete();
      await adding;
    });
  });

  group('accountById', () {
    setUp(() {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const GmailAccount(
                id: '1', displayName: 'Alice', emailAddress: 'a@gmail.com'),
            const MicrosoftAccount(
                id: '2',
                displayName: 'Bob',
                emailAddress: 'b@corp.com',
                tenantId: 'tid'),
          ]);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
    });

    test('finds a configured account regardless of which is active', () async {
      await accountManager.initialize();

      expect(accountManager.accountById('2')?.emailAddress, 'b@corp.com');
      expect(accountManager.activeAccount?.id, isNot('2'));
    });

    test('returns null for an unknown id or a null id', () async {
      await accountManager.initialize();

      expect(accountManager.accountById('nope'), isNull);
      expect(accountManager.accountById(null), isNull);
    });
  });

  group('reauthenticateOAuthAccount', () {
    setUp(() {
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
    });

    test('throws for an unknown account id', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const GmailAccount(
                id: '1', displayName: 'Alice', emailAddress: 'a@gmail.com'),
          ]);
      await accountManager.initialize();

      expect(
        () => accountManager.reauthenticateOAuthAccount('missing'),
        throwsA(isA<StateError>()),
      );
    });

    test('throws for an IMAP account, which has no OAuth flow', () async {
      // IMAP re-authentication is a stored password, re-entered through the
      // Settings edit fields — Settings must not offer the browser flow for it.
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const ImapAccount(
              id: '1',
              displayName: 'Mail',
              emailAddress: 'me@example.com',
              host: 'imap.example.com',
              port: 993,
              useSsl: true,
              smtpHost: 'smtp.example.com',
              smtpPort: 587,
              smtpUseSsl: true,
            ),
          ]);
      await accountManager.initialize();

      expect(
        () => accountManager.reauthenticateOAuthAccount('1'),
        throwsA(isA<StateError>()),
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Shared mailboxes (MicrosoftAccount.parentAccountId)
  // ---------------------------------------------------------------------------

  group('addSharedMailbox', () {
    setUp(() {
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
      stubSave();
    });

    test('throws when the parent account is not Microsoft', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const GmailAccount(
                id: '1', displayName: 'Alice', emailAddress: 'a@gmail.com'),
          ]);
      await accountManager.initialize();

      expect(
        () => accountManager.addSharedMailbox(
          parentAccountId: '1',
          email: 'sales@corp.com',
          displayName: 'Sales',
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('adds a MicrosoftAccount riding on the parent and makes it active',
        () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const MicrosoftAccount(
                id: '1',
                displayName: 'Bob',
                emailAddress: 'b@corp.com',
                tenantId: 'tid-1'),
          ]);
      await accountManager.initialize();

      final added = await accountManager.addSharedMailbox(
        parentAccountId: '1',
        email: 'sales@corp.com',
        displayName: 'Sales Team',
      );

      final shared = added as MicrosoftAccount;
      expect(shared.parentAccountId, '1');
      expect(shared.isSharedMailbox, isTrue);
      expect(shared.emailAddress, 'sales@corp.com');
      // Tenant is inherited from the parent — a shared mailbox has no OAuth
      // flow of its own to have discovered one independently.
      expect(shared.tenantId, 'tid-1');
      expect(accountManager.activeAccount?.id, shared.id);
      expect(accountManager.accounts.map((a) => a.id), containsAll(['1', shared.id]));
    });
  });

  group('resolveSharedMailboxCandidate', () {
    setUp(() {
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
    });

    test('returns null when the parent id is not a Microsoft account',
        () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const GmailAccount(
                id: '1', displayName: 'Alice', emailAddress: 'a@gmail.com'),
          ]);
      await accountManager.initialize();

      final result = await accountManager
          .resolveSharedMailboxCandidate('1', 'sales@corp.com');

      expect(result, isNull);
    });

    test(
        'reports needsReauth without reaching the directory when the stored '
        'token predates the .Shared scopes', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const MicrosoftAccount(
                id: '1',
                displayName: 'Bob',
                emailAddress: 'b@corp.com',
                tenantId: 'tid'),
          ]);
      await accountManager.initialize();

      // A token saved before Mail.Read.Shared was added to the requested
      // scopes — the parent can read its own mail but not a shared mailbox.
      when(mockSecureStorage.read(key: 'token_1')).thenAnswer((_) async => jsonEncode({
            'access_token': 'tok',
            'expires_at':
                DateTime.now().add(const Duration(hours: 1)).toIso8601String(),
            'refresh_token': 'refresh',
            'token_type': 'Bearer',
            'scope': 'openid profile https://graph.microsoft.com/Mail.Read',
          }));

      // No Dio/network mocking exists anywhere in this file — if this reached
      // the directory lookup or the probe, the underlying real Dio() would
      // either hang or throw against this sandbox's lack of network access.
      // Completing with the expected result proves the scope check runs
      // first and short-circuits both network calls.
      final result = await accountManager
          .resolveSharedMailboxCandidate('1', 'sales@corp.com');

      expect(result, isNotNull);
      expect(result!.needsReauth, isTrue);
      expect(result.hasAccess, isFalse);
    });

    test(
        'a NightMail Server token never needs the .Shared scopes: the server '
        'publishes none and answers the probe itself', () {
      const server = GraphEndpoints(
        graphBaseUrl: 'https://mail.example.com/graph/v1.0',
        graphBetaBaseUrl: 'https://mail.example.com/graph/beta',
        authorizationEndpoint: 'https://mail.example.com/oauth2/authorize',
        tokenEndpoint: 'https://mail.example.com/oauth2/token',
        clientId: 'nightmail',
        scopes: ['openid', 'email', 'profile', 'offline_access'],
        serverUrl: 'https://mail.example.com',
      );
      const nw = MicrosoftAccount(
        id: 'nw',
        displayName: 'Server',
        emailAddress: 'me@example.com',
        tenantId: MicrosoftAccount.nightmailServerTenantId,
        clientId: 'nightmail',
        server: server,
      );
      const ms = MicrosoftAccount(
        id: 'ms',
        displayName: 'Microsoft',
        emailAddress: 'me@contoso.com',
        tenantId: 'tid',
      );
      const serverScope = 'openid email profile offline_access';

      expect(
          AccountManager.tokenPredatesSharedMailboxScopes(nw, serverScope),
          isFalse);
      expect(
          AccountManager.tokenPredatesSharedMailboxScopes(ms, serverScope),
          isTrue);
      expect(
          AccountManager.tokenPredatesSharedMailboxScopes(
              ms, '$serverScope https://graph.microsoft.com/Mail.Read.Shared'),
          isFalse);
    });
  });

  group('shared mailbox accounts', () {
    setUp(() {
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
      stubSave();
      when(mockSecureStorage.delete(key: anyNamed('key')))
          .thenAnswer((_) async {});
    });

    test('removing the parent cascades to its shared mailboxes', () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const MicrosoftAccount(
                id: '1',
                displayName: 'Bob',
                emailAddress: 'b@corp.com',
                tenantId: 'tid'),
            const MicrosoftAccount(
                id: '2',
                displayName: 'Sales',
                emailAddress: 'sales@corp.com',
                tenantId: 'tid',
                parentAccountId: '1'),
          ]);
      await accountManager.initialize();

      await accountManager.removeAccount('1');

      expect(accountManager.accounts, isEmpty);
    });

    test("removing a shared mailbox does not clear the parent's token",
        () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const MicrosoftAccount(
                id: '1',
                displayName: 'Bob',
                emailAddress: 'b@corp.com',
                tenantId: 'tid'),
            const MicrosoftAccount(
                id: '2',
                displayName: 'Sales',
                emailAddress: 'sales@corp.com',
                tenantId: 'tid',
                parentAccountId: '1'),
          ]);
      await accountManager.initialize();

      await accountManager.removeAccount('2');

      verifyNever(mockSecureStorage.delete(key: 'token_1'));
      expect(accountManager.accounts.map((a) => a.id), ['1']);
    });

    test(
        "getUnauthenticatedAccountIds follows the parent's credential status",
        () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const MicrosoftAccount(
                id: '1',
                displayName: 'Bob',
                emailAddress: 'b@corp.com',
                tenantId: 'tid'),
            const MicrosoftAccount(
                id: '2',
                displayName: 'Sales',
                emailAddress: 'sales@corp.com',
                tenantId: 'tid',
                parentAccountId: '1'),
          ]);
      await accountManager.initialize();
      // Parent '1' has no stored token (stubStorageEmpty) — the shared
      // mailbox '2' never has one of its own either way.

      final unauth = await accountManager.getUnauthenticatedAccountIds();

      expect(unauth, containsAll(['1', '2']));
    });

    test(
        'getUnauthenticatedAccountIds treats the shared mailbox as '
        "authenticated once the parent's token is valid", () async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [
            const MicrosoftAccount(
                id: '1',
                displayName: 'Bob',
                emailAddress: 'b@corp.com',
                tenantId: 'tid'),
            const MicrosoftAccount(
                id: '2',
                displayName: 'Sales',
                emailAddress: 'sales@corp.com',
                tenantId: 'tid',
                parentAccountId: '1'),
          ]);
      await accountManager.initialize();

      when(mockSecureStorage.read(key: 'token_1')).thenAnswer((_) async => jsonEncode({
            'access_token': 'tok',
            'expires_at':
                DateTime.now().add(const Duration(hours: 1)).toIso8601String(),
            'refresh_token': 'refresh',
          }));

      final unauth = await accountManager.getUnauthenticatedAccountIds();

      expect(unauth, isEmpty);
    });
  });

  /// A Gmail account added before 1.37.4 was recorded with no address, and a
  /// token that refreshes silently never re-signs in to learn one — so the
  /// phone's reply-all kept the user in the recipients for months after the
  /// desktop, re-signed-in once, had stopped. The startup backfill asks the
  /// provider for every account that does not know what its mailbox answers
  /// for, aliases included, and records the answer so it is asked once.
  group('ensureEmailPopulated learns what each mailbox answers for', () {
    const unaddressed = GmailAccount(
      id: 'g',
      displayName: 'HTW',
      emailAddress: '',
    );
    const primaryOnly = MicrosoftAccount(
      id: 'm',
      displayName: 'SharpBlue',
      emailAddress: 'me@sharpblue.com.au',
      tenantId: 'common',
    );
    const shared = MicrosoftAccount(
      id: 's',
      displayName: 'Support',
      emailAddress: 'support@sharpblue.com.au',
      tenantId: 'common',
      parentAccountId: 'm',
    );
    const imap = ImapAccount(
      id: 'i',
      displayName: 'IMAP',
      emailAddress: 'me@example.com',
      host: 'imap.example.com',
      port: 993,
      useSsl: true,
      smtpHost: 'smtp.example.com',
      smtpPort: 587,
      smtpUseSsl: false,
    );

    late List<String> asked;

    /// A manager over [accounts] whose provider lookup answers from [answers]
    /// by account id — an empty list for anyone else — or throws when
    /// [failing].
    Future<AccountManager> loaded(
      List<Account> accounts, {
      Map<String, List<String>> answers = const {},
      bool failing = false,
    }) async {
      asked = [];
      when(mockAccountStorage.loadAccounts())
          .thenAnswer((_) async => accounts);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      stubStorageEmpty();
      stubSave();
      final manager = AccountManager(
        accountStorage: mockAccountStorage,
        secureStorage: mockSecureStorage,
        clientIdStorage: OAuthClientIdStorage(mockSecureStorage),
        mailboxAddresses: (account) async {
          asked.add(account.id);
          if (failing) throw Exception('offline');
          return answers[account.id] ?? const [];
        },
      );
      await manager.initialize();
      clearInteractions(mockAccountStorage);
      return manager;
    }

    test('an account recorded without an address adopts the primary, keeps '
        'the aliases, and is saved so the next launch does not ask', () async {
      final manager = await loaded([unaddressed], answers: {
        'g': ['me@acme.com.au', 'alias@acme.com.au'],
      });

      await manager.ensureEmailPopulated();

      final account = manager.accountById('g')!;
      expect(account.emailAddress, 'me@acme.com.au');
      expect(account.aliases, ['alias@acme.com.au']);
      final saved = verify(mockAccountStorage.saveAccounts(captureAny))
          .captured
          .last as List<Account>;
      expect(saved.single.allAddresses, {'me@acme.com.au', 'alias@acme.com.au'});

      await manager.ensureEmailPopulated();
      expect(asked, ['g']);
    });

    test('an account that knows its primary but was never asked for aliases '
        'is asked once, even when the answer is "none"', () async {
      final manager = await loaded([primaryOnly], answers: {
        'm': ['me@sharpblue.com.au'],
      });

      await manager.ensureEmailPopulated();
      await manager.ensureEmailPopulated();

      expect(asked, ['m']);
      expect(manager.accountById('m')!.aliases, isEmpty);
      verify(mockAccountStorage.saveAccounts(any)).called(1);
    });

    test('asks for every account, not only the active one', () async {
      final manager = await loaded([primaryOnly, unaddressed], answers: {
        'm': ['me@sharpblue.com.au', 'alias@sharpblue.com.au'],
        'g': ['me@acme.com.au'],
      });
      expect(manager.activeAccount?.id, 'm');

      await manager.ensureEmailPopulated();

      expect(asked, unorderedEquals(['m', 'g']));
      expect(manager.accountById('m')!.aliases, ['alias@sharpblue.com.au']);
      expect(manager.accountById('g')!.emailAddress, 'me@acme.com.au');
    });

    test('leaves IMAP accounts, shared mailboxes and accounts that already '
        'know alone', () async {
      final manager = await loaded([
        primaryOnly.copyWith(aliases: const []),
        shared,
        imap,
      ]);

      await manager.ensureEmailPopulated();

      expect(asked, isEmpty);
      verifyNever(mockAccountStorage.saveAccounts(any));
    });

    test('an empty answer changes nothing and is asked again next time',
        () async {
      final manager = await loaded([unaddressed]);

      await manager.ensureEmailPopulated();
      await manager.ensureEmailPopulated();

      expect(asked, ['g', 'g']);
      expect(manager.accountById('g'), unaddressed);
      verifyNever(mockAccountStorage.saveAccounts(any));
    });

    test('a failed lookup is swallowed, and the next account is still asked',
        () async {
      final manager = await loaded([primaryOnly, unaddressed], failing: true);

      await manager.ensureEmailPopulated();

      expect(asked, unorderedEquals(['m', 'g']));
      expect(manager.accountById('g'), unaddressed);
      expect(manager.accountById('m'), primaryOnly);
      verifyNever(mockAccountStorage.saveAccounts(any));
    });

    test('keeps an address typed into Settings as the primary, and every '
        'address the provider lists as an alias of it', () async {
      final typed = primaryOnly.copyWith(emailAddress: 'typed@sharpblue.com.au');
      final manager = await loaded([typed], answers: {
        'm': ['me@sharpblue.com.au', 'alias@sharpblue.com.au'],
      });

      await manager.ensureEmailPopulated();

      final account = manager.accountById('m')!;
      expect(account.emailAddress, 'typed@sharpblue.com.au');
      expect(account.aliases, ['me@sharpblue.com.au', 'alias@sharpblue.com.au']);
    });
  });

  /// A NightMail Server account goes through every Graph pipeline the
  /// manager builds, pointed at its server — and is kept out of the features
  /// only Microsoft has, rather than prompted for Graph consent the server
  /// would refuse.
  group('NightMail Server accounts', () {
    const server = GraphEndpoints(
      graphBaseUrl: 'https://mail.example.com/graph/v1.0',
      graphBetaBaseUrl: 'https://mail.example.com/graph/beta',
      authorizationEndpoint: 'https://mail.example.com/oauth2/authorize',
      tokenEndpoint: 'https://mail.example.com/oauth2/token',
      clientId: 'nightmail',
      scopes: ['openid', 'email', 'profile', 'offline_access'],
      serverUrl: 'https://mail.example.com',
    );
    const nw = MicrosoftAccount(
      id: 'nw',
      displayName: 'Server',
      emailAddress: 'me@example.com',
      tenantId: MicrosoftAccount.nightmailServerTenantId,
      clientId: 'nightmail',
      server: server,
    );
    const ms = MicrosoftAccount(
      id: 'ms',
      displayName: 'Microsoft',
      emailAddress: 'me@contoso.com',
      tenantId: 'tid',
    );

    String tokenJson(String scope) => jsonEncode({
          'access_token': 'a',
          'expires_at':
              DateTime.now().add(const Duration(hours: 1)).toIso8601String(),
          'refresh_token': 'r',
          'token_type': 'Bearer',
          'scope': scope,
        });

    setUp(() async {
      when(mockAccountStorage.loadAccounts()).thenAnswer((_) async => [nw, ms]);
      when(mockAccountStorage.loadActiveIndex()).thenAnswer((_) async => 0);
      when(mockAccountStorage.saveAccounts(any)).thenAnswer((_) async {});
      when(mockAccountStorage.saveActiveIndex(any)).thenAnswer((_) async {});
      when(mockSecureStorage.read(key: anyNamed('key')))
          .thenAnswer((_) async => tokenJson('openid email profile'));
      await accountManager.initialize();
    });

    test(
        "watches a change stream only where the server publishes one, a "
        "shared mailbox by its own address through its owner's server",
        () async {
      const streaming = GraphEndpoints(
        graphBaseUrl: 'https://mail.example.com/graph/v1.0',
        graphBetaBaseUrl: 'https://mail.example.com/graph/beta',
        authorizationEndpoint: 'https://mail.example.com/oauth2/authorize',
        tokenEndpoint: 'https://mail.example.com/oauth2/token',
        serverUrl: 'https://mail.example.com',
        changesUrl: 'https://mail.example.com/graph/nightware/v1/changes',
      );
      const owner = MicrosoftAccount(
        id: 'nw',
        displayName: 'Server',
        emailAddress: 'me@example.com',
        tenantId: MicrosoftAccount.nightmailServerTenantId,
        server: streaming,
      );
      const shared = MicrosoftAccount(
        id: 'support',
        displayName: 'Support',
        emailAddress: 'support@example.com',
        tenantId: MicrosoftAccount.nightmailServerTenantId,
        parentAccountId: 'nw',
        server: streaming,
      );

      expect(accountManager.changeStreamTargetFor(nw), isNull,
          reason: 'its server published no changesUrl');
      expect(accountManager.changeStreamTargetFor(ms), isNull);
      expect(accountManager.changeStreamTargetFor(owner),
          (url: streaming.changesUrl!, mailbox: null));
      // A shared mailbox follows its owner's endpoints, not the copy it
      // carries: the loaded 'nw' publishes no stream.
      expect(accountManager.changeStreamTargetFor(shared), isNull);

      when(mockAccountStorage.loadAccounts())
          .thenAnswer((_) async => [owner, shared]);
      await accountManager.initialize();
      expect(accountManager.changeStreamTargetFor(shared),
          (url: streaming.changesUrl!, mailbox: 'support@example.com'));
    });

    group('refreshServerFileSites', () {
      final published = GraphEndpoints(
        graphBaseUrl: server.graphBaseUrl,
        graphBetaBaseUrl: server.graphBetaBaseUrl,
        authorizationEndpoint: server.authorizationEndpoint,
        tokenEndpoint: server.tokenEndpoint,
        clientId: server.clientId,
        scopes: server.scopes,
        serverUrl: server.serverUrl,
        filesBaseUrls: const ['https://cloud.example.com'],
      );

      test('an account discovered before file sites existed adopts them, '
          'turning on Nextcloud previews, and is saved', () async {
        expect(accountManager.cloudDriveDatasourceForAccount('nw'), isNull);
        final microsoftBefore = accountManager.accountById('ms');
        final asked = <String>[];

        final outcomes =
            await accountManager.refreshServerFileSites((url) async {
          asked.add(url);
          return Right(published);
        });

        expect(outcomes.single, isA<FileSitesUpdated>());
        expect(outcomes.single.previewsOff, isFalse);
        expect(asked, ['https://mail.example.com']);
        final account = accountManager.accountById('nw') as MicrosoftAccount;
        expect(account.endpoints.filesBaseUrls, ['https://cloud.example.com']);
        expect(account.endpoints.tokenEndpoint, server.tokenEndpoint);
        expect(accountManager.cloudDriveDatasourceForAccount('nw'), isNotNull);
        final saved = verify(mockAccountStorage.saveAccounts(captureAny))
            .captured
            .last as List<Account>;
        expect(
            saved
                .whereType<MicrosoftAccount>()
                .firstWhere((a) => a.id == 'nw')
                .endpoints
                .filesBaseUrls,
            ['https://cloud.example.com']);
        // Microsoft is never asked and never changes.
        expect(accountManager.accountById('ms'), same(microsoftBefore));
      });

      test('nothing is saved when the server publishes what is stored',
          () async {
        clearInteractions(mockAccountStorage);

        final outcomes = await accountManager
            .refreshServerFileSites((_) async => Right(server));

        expect(outcomes.single, isA<FileSitesUnchanged>());
        // The server publishes no file sites, so there is nothing to preview.
        expect(outcomes.single.previewsOff, isTrue);
        verifyNever(mockAccountStorage.saveAccounts(any));
      });

      test('an unreachable or failing server leaves the account as it was',
          () async {
        clearInteractions(mockAccountStorage);

        final failed = await accountManager.refreshServerFileSites(
            (_) async => const Left(NetworkFailure(message: 'offline')));
        expect(
            failed.single,
            isA<FileSitesUnreachable>()
                .having((o) => o.reason, 'reason', 'offline')
                .having((o) => o.previewsOff, 'previewsOff', isTrue));
        final threw = await accountManager
            .refreshServerFileSites((_) async => throw Exception('down'));
        expect(threw.single, isA<FileSitesUnreachable>());

        expect(accountManager.accountById('nw'), nw);
        verifyNever(mockAccountStorage.saveAccounts(any));
      });

      test('a server that moved its sign-in endpoints is not half-applied',
          () async {
        final moved = GraphEndpoints(
          graphBaseUrl: server.graphBaseUrl,
          graphBetaBaseUrl: server.graphBetaBaseUrl,
          authorizationEndpoint: server.authorizationEndpoint,
          tokenEndpoint: 'https://auth.example.com/token',
          clientId: server.clientId,
          scopes: server.scopes,
          serverUrl: server.serverUrl,
          filesBaseUrls: const ['https://cloud.example.com'],
        );

        final outcomes =
            await accountManager.refreshServerFileSites((_) async => Right(moved));
        expect(
            outcomes.single,
            isA<FileSitesRefused>()
                .having((o) => o.changed, 'changed', 'tokenEndpoint')
                .having((o) => o.previewsOff, 'previewsOff', isTrue));
        expect(accountManager.accountById('nw'), nw);
      });

      test('serverUrl limits the refresh to that server', () async {
        final asked = <String>[];
        final outcomes = await accountManager.refreshServerFileSites(
            (url) async {
          asked.add(url);
          return Right(published);
        }, serverUrl: 'https://elsewhere.example.com');

        expect(outcomes, isEmpty);
        expect(asked, isEmpty);
      });
    });

    group('serverWithoutFileSitesAt', () {
      test('names a server at that host whose accounts hold no file sites',
          () {
        expect(accountManager.serverWithoutFileSitesAt('MAIL.example.com'),
            'https://mail.example.com');
        expect(accountManager.serverWithoutFileSitesAt('example.org'), isNull);
      });

      test('is null once the server has published its file sites', () async {
        await accountManager.refreshServerFileSites(
            (_) async => Right(server.withPublishedFeaturesFrom(GraphEndpoints(
                  graphBaseUrl: server.graphBaseUrl,
                  graphBetaBaseUrl: server.graphBetaBaseUrl,
                  authorizationEndpoint: server.authorizationEndpoint,
                  tokenEndpoint: server.tokenEndpoint,
                  clientId: server.clientId,
                  scopes: server.scopes,
                  serverUrl: server.serverUrl,
                  filesBaseUrls: const ['https://mail.example.com/cloud'],
                ))));

        expect(accountManager.serverWithoutFileSitesAt('mail.example.com'),
            isNull);
      });
    });

    test('its datasources talk to the server; Microsoft\'s are unchanged', () {
      final serverDs = accountManager.buildEmailDatasourceForAccount(nw)
          as GraphApiDatasourceImpl;
      expect(serverDs.graphRoots,
          (v1: server.graphBaseUrl, beta: server.graphBetaBaseUrl));
      for (final ds in [
        accountManager.buildCalendarDatasourceForAccount(nw),
        accountManager.buildTasksDatasourceForAccount(nw),
        accountManager.directoryDatasourceForAccount('nw'),
      ]) {
        expect((ds as GraphApiDatasourceImpl).graphRoots.v1,
            server.graphBaseUrl);
      }
      final msDs = accountManager.buildEmailDatasourceForAccount(ms)
          as GraphApiDatasourceImpl;
      expect(msDs.graphRoots, (
        v1: 'https://graph.microsoft.com/v1.0',
        beta: 'https://graph.microsoft.com/beta',
      ));
    });

    test('a shared mailbox on it inherits the server', () async {
      final shared = await accountManager.addSharedMailbox(
        parentAccountId: 'nw',
        email: 'team@example.com',
        displayName: 'Team',
      ) as MicrosoftAccount;
      expect(shared.server, server);
      final ds = accountManager.buildEmailDatasourceForAccount(shared)
          as GraphApiDatasourceImpl;
      expect(ds.graphRoots.v1, server.graphBaseUrl);
      expect(ds.mailboxBase, '/users/team@example.com');
    });

    test('a shared mailbox follows its parent even without its own copy', () {
      const shared = MicrosoftAccount(
        id: 'sh',
        displayName: 'Team',
        emailAddress: 'team@example.com',
        tenantId: MicrosoftAccount.nightmailServerTenantId,
        parentAccountId: 'nw',
      );
      final ds = accountManager.buildEmailDatasourceForAccount(shared)
          as GraphApiDatasourceImpl;
      expect(ds.graphRoots.v1, server.graphBaseUrl);
    });

    test('is never offered SharePoint/OneDrive previews', () async {
      expect(accountManager.nextcloudFileBaseUrls, isEmpty);
      expect(
          accountManager.cloudDriveCandidates(CloudDriveProvider.nextcloud,
              url: 'https://mail.example.com/s/AbCdEfGh'),
          isEmpty);
      expect(
        accountManager
            .cloudDriveCandidates(CloudDriveProvider.microsoft)
            .map((a) => a.id),
        ['ms'],
      );
      expect(accountManager.cloudDriveDatasourceForAccount('nw'), isNull);
      expect(await accountManager.hasCloudDriveAccess('nw'), isFalse);
      expect(await accountManager.requestCloudDriveAccess('nw'), isFalse);
    });

    test('one that advertises file sites previews Nextcloud links on them',
        () async {
      const files = MicrosoftAccount(
        id: 'nwf',
        displayName: 'Server with files',
        emailAddress: 'me@files.example.com',
        tenantId: MicrosoftAccount.nightmailServerTenantId,
        clientId: 'nightmail',
        server: GraphEndpoints(
          graphBaseUrl: 'https://graph.files.example.com/v1.0',
          graphBetaBaseUrl: 'https://graph.files.example.com/beta',
          authorizationEndpoint: 'https://auth.files.example.com/authorize',
          tokenEndpoint: 'https://auth.files.example.com/token',
          clientId: 'nightmail',
          scopes: ['openid'],
          serverUrl: 'https://files.example.com',
          filesBaseUrls: ['https://cloud.files.example.com'],
        ),
      );
      const shared = MicrosoftAccount(
        id: 'nwf-shared',
        displayName: 'Team',
        emailAddress: 'team@files.example.com',
        tenantId: MicrosoftAccount.nightmailServerTenantId,
        parentAccountId: 'nwf',
      );
      when(mockAccountStorage.loadAccounts())
          .thenAnswer((_) async => [nw, ms, files, shared]);
      await accountManager.initialize();

      expect(accountManager.nextcloudFileBaseUrls,
          ['https://cloud.files.example.com']);
      expect(
        accountManager
            .cloudDriveCandidates(CloudDriveProvider.nextcloud,
                url: 'https://cloud.files.example.com/s/AbCdEfGh')
            .map((a) => a.id),
        ['nwf'],
      );
      // Not its host, not its link shape, or no link at all: nobody.
      for (final url in [
        'https://cloud.example.com/s/AbCdEfGh',
        'https://cloud.files.example.com/apps/files/',
        null,
      ]) {
        expect(
            accountManager.cloudDriveCandidates(CloudDriveProvider.nextcloud,
                url: url),
            isEmpty,
            reason: url);
      }
      expect(await accountManager.hasCloudDriveAccess('nwf'), isTrue);
      final ds = accountManager.cloudDriveDatasourceForAccount('nwf');
      expect(ds, isA<GraphDriveDatasourceImpl>());
      // Still never a SharePoint/OneDrive candidate, nor asked for its scope.
      expect(
        accountManager
            .cloudDriveCandidates(CloudDriveProvider.microsoft)
            .map((a) => a.id),
        ['ms'],
      );
      expect(await accountManager.requestCloudDriveAccess('nwf'), isFalse);
    });

    test('has no Microsoft threat submission to ask consent for', () async {
      expect(await accountManager.hasThreatSubmissionAccess('nw'), isFalse);
      expect(
          await accountManager.requestThreatSubmissionAccess('nw'), isFalse);
    });

    test('needs no incremental consent to save an out-of-office', () async {
      expect(await accountManager.hasOutOfOfficeWriteAccess('nw'), isTrue);
      expect(await accountManager.requestOutOfOfficeWriteAccess('nw'), isTrue);
      // The Microsoft account still reads its grant off the token.
      expect(await accountManager.hasOutOfOfficeWriteAccess('ms'), isFalse);
    });
  });
}
