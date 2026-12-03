import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:nightmail/data/database/app_database.dart';
import 'package:nightmail/data/datasources/local/email_local_datasource_impl.dart';
import 'package:nightmail/data/datasources/local/pending_operations_datasource.dart';
import 'package:nightmail/data/datasources/remote/email_remote_datasource.dart';
import 'package:nightmail/data/datasources/remote/spam_db_sync_datasource.dart';
import 'package:nightmail/core/error/exceptions.dart';
import 'package:nightmail/data/services/inline_attachment_cache.dart';
import 'package:nightmail/data/models/email_address_model.dart';
import 'package:nightmail/data/models/email_model.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/infrastructure/accounts/account_manager.dart';
import 'package:nightmail/infrastructure/cache/cache_encryption_service.dart';
import 'package:nightmail/infrastructure/network/connectivity_service.dart';
import 'package:nightmail/infrastructure/sync/calendar_outbox_drain_service.dart';
import 'package:nightmail/infrastructure/sync/imap_connection_gate.dart';
import 'package:nightmail/infrastructure/sync/outbox_drain_service.dart';
import 'package:nightmail/infrastructure/sync/recent_mutation_store.dart';
import 'package:nightmail/infrastructure/sync/spam_db_sync_service.dart';

import 'outbox_drain_service_test.mocks.dart';

// Bypasses secure-storage platform channels — tests only need round-trip
// fidelity of the cache, not real encryption.
class _PlaintextEncryption extends CacheEncryptionService {
  _PlaintextEncryption() : super(const FlutterSecureStorage());

  @override
  Future<void> initialize() async {}

  @override
  Future<String> encrypt(String plaintext) async => plaintext;

  @override
  Future<String> decrypt(String stored) async => stored;
}

const _account = MicrosoftAccount(
  id: 'acct-1',
  displayName: 'Test',
  emailAddress: 'test@example.com',
  tenantId: 'common',
);

EmailModel _email(String id, {String folderId = 'folder-1'}) => EmailModel(
      id: id,
      subject: 'Subject $id',
      from: const EmailAddressModel(address: 'a@b.com'),
      toRecipients: const [],
      ccRecipients: const [],
      bodyPreview: '',
      body: '',
      bodyType: EmailBodyType.text,
      isRead: false,
      receivedDateTime: DateTime(2026, 6, 1),
      importance: EmailImportance.normal,
      parentFolderId: folderId,
    );

// Implements both interfaces to stand in for ImapDatasourceImpl in the
// spamDbPush drain test below — a plain mock of EmailRemoteDatasource alone
// wouldn't satisfy the `ds is SpamDbSyncDatasource` check in the drain loop.
class _FakeSpamDbCapableDatasource extends Fake
    implements EmailRemoteDatasource, SpamDbSyncDatasource {}

@GenerateMocks([
  AccountManager,
  EmailRemoteDatasource,
  ConnectivityService,
  SpamDbSyncService,
  CalendarOutboxDrainService,
])
void main() {
  late AppDatabase db;
  late EmailLocalDatasourceImpl localDatasource;
  late MockAccountManager mockAccountManager;
  late MockEmailRemoteDatasource mockRemoteDatasource;
  late MockConnectivityService mockConnectivityService;
  late MockSpamDbSyncService mockSpamDbSyncService;
  late MockCalendarOutboxDrainService mockCalendarDrainService;
  late RecentMutationStore recentMutations;
  late OutboxDrainService service;

  /// The clock [recentMutations] reads. Advanced by the tests below to prove
  /// what a tombstone recorded at enqueue time no longer covers.
  late DateTime now;

  setUp(() {
    now = DateTime(2026, 6, 1, 9);
    recentMutations = RecentMutationStore(now: () => now);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    localDatasource = EmailLocalDatasourceImpl(
      database: db,
      encryption: _PlaintextEncryption(),
      inlineAttachments: InlineAttachmentCache(),
      recentMutations: RecentMutationStore(),
    );
    mockAccountManager = MockAccountManager();
    mockRemoteDatasource = MockEmailRemoteDatasource();
    mockConnectivityService = MockConnectivityService();
    mockSpamDbSyncService = MockSpamDbSyncService();
    mockCalendarDrainService = MockCalendarOutboxDrainService();
    when(mockAccountManager.accounts).thenReturn([_account]);
    when(mockAccountManager.buildEmailDatasourceForAccount(any))
        .thenReturn(mockRemoteDatasource);
    when(mockConnectivityService.isOnline).thenAnswer((_) async => true);
    when(mockCalendarDrainService.drainForAccount(any))
        .thenAnswer((_) async {});

    service = OutboxDrainService(
      pendingOperations: db,
      localDatasource: localDatasource,
      accountManager: mockAccountManager,
      connectivityService: mockConnectivityService,
      spamDbSyncService: mockSpamDbSyncService,
      calendarDrainService: mockCalendarDrainService,
      imapConnectionGate: ImapConnectionGate(),
      recentMutations: recentMutations,
    );
  });

  tearDown(() async => db.close());

  // Regression. The repository records a removal tombstone as it enqueues the
  // op, and the tombstone lives 30 s — but the drain can take longer than that
  // to reach the server (offline, chained behind another drain, a throttled
  // Graph move sitting out Retry-After). Once the op was dequeued nothing kept
  // the id out of a fetch, and Exchange Online's next listing — answered from
  // a replica seconds behind the move — put the deleted message back until the
  // following delta removed it again. Every earlier test of the tombstone
  // recorded it and fed a stale snapshot without moving the clock, so they
  // exercised the window the docs described rather than the one the code
  // implemented. These move the clock.
  group('removal tombstone re-armed at acknowledgement', () {
    test('a delete acknowledged after the enqueue-time tombstone lapsed is '
        'tombstoned again', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      // What EmailRepositoryImpl.deleteEmail does alongside the enqueue.
      recentMutations.recordRemoval('acct-1', 'email-1');
      when(mockRemoteDatasource.deleteEmail('email-1'))
          .thenAnswer((_) async => null);

      // The drain only gets to run a minute later.
      now = now.add(const Duration(seconds: 60));
      expect(recentMutations.recentlyRemovedIds('acct-1'), isEmpty,
          reason: 'the enqueue-time tombstone has lapsed by now');

      await service.drainForAccount('acct-1');

      expect(await db.getPendingOperations('acct-1'), isEmpty);
      expect(recentMutations.recentlyRemovedIds('acct-1'), {'email-1'},
          reason: 'the acknowledgement starts a fresh window, so the stale '
              'listing that follows a slow drain still drops the id');
    });

    test('a move, a junk report and a not-junk are tombstoned the same way',
        () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'moved',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'junked',
        opType: PendingOperationType.junk,
        payload: '{}',
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'rescued',
        opType: PendingOperationType.notJunk,
        payload: '{}',
      );
      when(mockRemoteDatasource.moveEmail('moved', 'folder-2'))
          .thenAnswer((_) async => 'moved-new');
      when(mockRemoteDatasource.reportJunk('junked'))
          .thenAnswer((_) async => 'junked-new');
      when(mockRemoteDatasource.notJunk('rescued'))
          .thenAnswer((_) async => 'rescued-new');

      await service.drainForAccount('acct-1');

      expect(recentMutations.recentlyRemovedIds('acct-1'),
          {'moved', 'junked', 'rescued'});
    });

    // The moved copy is the message's new home. Tombstoning its id would drop
    // it from the destination folder's own listing for the life of the
    // tombstone — a message filed into Archive missing from Archive for 30 s.
    test('never tombstones the id the server assigned the moved copy',
        () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'old-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      when(mockRemoteDatasource.moveEmail('old-id', 'folder-2'))
          .thenAnswer((_) async => 'new-id');

      await service.drainForAccount('acct-1');

      expect(recentMutations.recentlyRemovedIds('acct-1'), {'old-id'});
      // It is an arrival instead: a replica behind the move cannot list the
      // destination without it and wipe the renamed row.
      expect(recentMutations.recentArrivals('acct-1'), {'new-id': 'folder-2'});
      // The old id's tombstone keeps out of the destination's listing — on
      // Gmail the old id *is* the new home.
      expect(recentMutations.recentRemovals('acct-1'), {'old-id': 'folder-2'});
    });

    // A later op on a message remapped earlier in the same pass is sent under
    // the new id; a snapshot taken either side of that remap names one or the
    // other, so both are covered.
    test('records the id an op was queued under as well as the one it was '
        'sent with', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'first-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'first-id',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      when(mockRemoteDatasource.moveEmail('first-id', 'folder-2'))
          .thenAnswer((_) async => 'second-id');
      when(mockRemoteDatasource.deleteEmail('second-id'))
          .thenAnswer((_) async => null);

      await service.drainForAccount('acct-1');

      expect(recentMutations.recentlyRemovedIds('acct-1'),
          {'first-id', 'second-id'});
    });

    // The id is gone from the server either way, a lagging listing can still
    // name it, and the op that kept it out has just been dropped.
    test('a delete dropped on 404 is tombstoned too', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'gone-id',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      when(mockRemoteDatasource.deleteEmail('gone-id')).thenThrow(
          const ServerException(message: 'not found', statusCode: 404));

      await service.drainForAccount('acct-1');

      expect(recentMutations.recentlyRemovedIds('acct-1'), {'gone-id'});
    });

    test('a failure that leaves the op queued records nothing — the pending '
        'op is still what keeps the id out', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      when(mockRemoteDatasource.deleteEmail('email-1')).thenThrow(
          const ServerException(message: 'throttled', statusCode: 429));

      await service.drainForAccount('acct-1');

      expect(await db.getPendingOperations('acct-1'), hasLength(1));
      expect(recentMutations.recentlyRemovedIds('acct-1'), isEmpty);
    });
  });

  group('move (server assigns a new id — Graph)', () {
    test('renames the cache row, remaps queued ops, and removes the op',
        () async {
      await localDatasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('old-id')],
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'old-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      // A second op queued behind it for the same (pre-move) message.
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'old-id',
        opType: PendingOperationType.markRead,
        payload: jsonEncode({'isRead': true}),
      );
      when(mockRemoteDatasource.moveEmail('old-id', 'folder-2'))
          .thenAnswer((_) async => 'new-id');
      when(mockRemoteDatasource.updateEmailReadStatus(
        id: anyNamed('id'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async => _email('new-id'));

      await service.drainForAccount('acct-1');

      // Cache row moved to the new id/folder, old id gone.
      final renamed = await localDatasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'new-id');
      expect(renamed, isNotNull);
      final stale = await localDatasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'old-id');
      expect(stale, isNull);

      // The second op must have been sent against the remapped id.
      verify(mockRemoteDatasource.updateEmailReadStatus(
        id: 'new-id',
        isRead: true,
      )).called(1);

      // Outbox drained clean.
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });
  });

  // Regression: EmailRepositoryImpl.moveEmail deleted the cache row as it
  // queued the move, so the rename above found nothing and the destination
  // folder showed its stale cache until a network listing replaced it. The
  // repository now re-files the row under the destination at once (same id),
  // and the drain's rename carries it to the id the server assigned.
  group('move after the repository has already re-filed the row', () {
    test('ends with the message cached in the destination under its new id',
        () async {
      await localDatasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('old-id')],
      );
      // What EmailRepositoryImpl.moveEmail does alongside the enqueue.
      await localDatasource.renameCachedEmailId(
        accountId: 'acct-1',
        oldEmailId: 'old-id',
        newEmailId: 'old-id',
        newFolderId: 'folder-2',
      );
      expect(
        (await localDatasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'folder-2'))
            .map((e) => e.id),
        ['old-id'],
        reason: 'the destination shows it before the drain has run',
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'old-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      when(mockRemoteDatasource.moveEmail('old-id', 'folder-2'))
          .thenAnswer((_) async => 'new-id');

      await service.drainForAccount('acct-1');

      expect(
        (await localDatasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'folder-2'))
            .map((e) => e.id),
        ['new-id'],
      );
      expect(
        await localDatasource.getCachedEmails(
            accountId: 'acct-1', folderId: 'folder-1'),
        isEmpty,
      );
    });
  });

  // A delete is a move to the trash. The repository re-files the row there as
  // it queues the op (so the trash shows it at once), and the drain treats it
  // as move does: the row follows the id Graph mints, and a restore queued
  // behind it in the same pass is sent with that id.
  group('delete re-filed into the trash', () {
    Future<void> deleteAsTheRepositoryDoes(String id, String trash) async {
      await localDatasource.renameCachedEmailId(
        accountId: 'acct-1',
        oldEmailId: id,
        newEmailId: id,
        newFolderId: trash,
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: id,
        opType: PendingOperationType.delete,
        payload: jsonEncode({'destinationFolderId': trash}),
      );
      recentMutations.recordRemoval('acct-1', id, destinationFolderId: trash);
    }

    test('ends cached in the trash under the id the server minted', () async {
      await localDatasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('old-id')],
      );
      await deleteAsTheRepositoryDoes('old-id', 'trash');
      when(mockRemoteDatasource.deleteEmail('old-id'))
          .thenAnswer((_) async => 'new-id');

      await service.drainForAccount('acct-1');

      expect(
        (await localDatasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'trash'))
            .map((e) => e.id),
        ['new-id'],
      );
      expect(
        await localDatasource.getCachedEmails(
            accountId: 'acct-1', folderId: 'inbox'),
        isEmpty,
      );
      expect(recentMutations.recentArrivals('acct-1'), {'new-id': 'trash'});
      expect(recentMutations.recentRemovals('acct-1'), {'old-id': 'trash'});
    });

    test('a restore queued behind the delete is sent with the new id',
        () async {
      await localDatasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('old-id')],
      );
      await deleteAsTheRepositoryDoes('old-id', 'trash');
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'old-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'inbox'}),
      );
      when(mockRemoteDatasource.deleteEmail('old-id'))
          .thenAnswer((_) async => 'new-id');
      when(mockRemoteDatasource.moveEmail('new-id', 'inbox'))
          .thenAnswer((_) async => 'newer-id');

      await service.drainForAccount('acct-1');

      verify(mockRemoteDatasource.moveEmail('new-id', 'inbox')).called(1);
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });

    test('a 404 drops the re-filed row — nothing is behind it to restore',
        () async {
      await localDatasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('gone-id')],
      );
      await deleteAsTheRepositoryDoes('gone-id', 'trash');
      when(mockRemoteDatasource.deleteEmail('gone-id')).thenThrow(
          const ServerException(message: 'not found', statusCode: 404));

      await service.drainForAccount('acct-1');

      expect(
        await localDatasource.getCachedEmailById(
            accountId: 'acct-1', emailId: 'gone-id'),
        isNull,
      );
    });
  });

  group('move (id stable — Gmail label change)', () {
    test('relocates the cache row to the new folder without remapping ids',
        () async {
      await localDatasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('same-id')],
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'same-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      when(mockRemoteDatasource.moveEmail('same-id', 'folder-2'))
          .thenAnswer((_) async => 'same-id');

      await service.drainForAccount('acct-1');

      final row = await localDatasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'same-id');
      expect(row, isNotNull);
      expect(row!.parentFolderId, 'folder-2');
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });
  });

  group('move (server id unknown — IMAP)', () {
    test('removes the op without touching the cache row', () async {
      await localDatasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('imap-id')],
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'imap-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      when(mockRemoteDatasource.moveEmail('imap-id', 'folder-2'))
          .thenAnswer((_) async => null);

      await service.drainForAccount('acct-1');

      final row = await localDatasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'imap-id');
      expect(row, isNotNull);
      expect(row!.parentFolderId, 'folder-1'); // untouched
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });
  });

  group('ordering and failure handling', () {
    test(
        'a failure quarantines only the remaining ops for that message, '
        'leaving it queued for retry', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      when(mockRemoteDatasource.deleteEmail('email-1'))
          .thenThrow(Exception('throttled'));

      await service.drainForAccount('acct-1');

      final remaining = await db.getPendingOperations('acct-1');
      expect(remaining, hasLength(1));
      expect(remaining.first.retryCount, 1);
      expect(remaining.first.lastError, contains('throttled'));
    });

    // Regression: a single permanently-failing op used to stop draining for
    // the *whole account*, silently blocking every other queued message's
    // mutations behind it indefinitely. A failure must only quarantine the
    // remaining ops for its own message.
    test('a failing message does not block an unrelated message from '
        'draining in the same pass', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-2',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      when(mockRemoteDatasource.deleteEmail('email-1'))
          .thenThrow(Exception('throttled'));
      when(mockRemoteDatasource.deleteEmail('email-2'))
          .thenAnswer((_) async => null);

      await service.drainForAccount('acct-1');

      verify(mockRemoteDatasource.deleteEmail('email-2')).called(1);
      final remaining = await db.getPendingOperations('acct-1');
      expect(remaining, hasLength(1));
      expect(remaining.first.emailId, 'email-1');
    });

    // Regression: ops for the same message must still stop in order after
    // a failure for that message — quarantine must not accidentally let a
    // later op for the *same* email through.
    test('a failing message still blocks its own later queued ops',
        () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.markRead,
        payload: jsonEncode({'isRead': true}),
      );
      when(mockRemoteDatasource.moveEmail('email-1', 'folder-2'))
          .thenThrow(Exception('throttled'));

      await service.drainForAccount('acct-1');

      verifyNever(mockRemoteDatasource.updateEmailReadStatus(
        id: anyNamed('id'),
        isRead: anyNamed('isRead'),
      ));
      final remaining = await db.getPendingOperations('acct-1');
      expect(remaining, hasLength(2));
    });
  });

  group('giving up on doomed ops', () {
    // Regression: a delete/junk whose target 404s ("not found in the store")
    // can never succeed — the message is already gone. It used to be requeued
    // and re-fail on every single poll forever (live-observed at thousands of
    // retries). It must be dropped instead.
    test('drops a delete whose target 404s instead of retrying forever',
        () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'gone-id',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      when(mockRemoteDatasource.deleteEmail('gone-id')).thenThrow(
          const ServerException(message: 'not found', statusCode: 404));

      await service.drainForAccount('acct-1');

      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });

    // A move is the exception: unlike a delete, its intent is that the message
    // *arrives* somewhere, which a 404 does not report on. The id may simply be
    // stale, leaving the message sitting in the source folder — and dropping the
    // op there loses the move silently, because the repository already deleted
    // the cache row and told the caller it succeeded. It stays queued so the
    // error is recorded and the retry budget is what finally ends it.
    test('keeps a move whose target 404s queued rather than dropping it',
        () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'gone-id',
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': 'folder-2'}),
      );
      when(mockRemoteDatasource.moveEmail('gone-id', 'folder-2')).thenThrow(
          const ServerException(message: 'not found', statusCode: 404));

      await service.drainForAccount('acct-1');

      final remaining = await db.getPendingOperations('acct-1');
      expect(remaining, hasLength(1));
      expect(remaining.first.retryCount, 1);
      expect(remaining.first.lastError, contains('not found'));
    });

    // A non-404 failure (e.g. transient server/throttle) is still retryable,
    // so it stays queued — only its retry counter advances.
    test('keeps a non-404 failure queued for retry', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      when(mockRemoteDatasource.deleteEmail('email-1')).thenThrow(
          const ServerException(message: 'throttled', statusCode: 503));

      await service.drainForAccount('acct-1');

      final remaining = await db.getPendingOperations('acct-1');
      expect(remaining, hasLength(1));
      expect(remaining.first.retryCount, 1);
    });

    // Backstop: even a persistently-failing non-404 op is dropped once it has
    // burned through its retry budget, so it can't re-fail on every poll
    // indefinitely.
    test('drops an op that has exhausted its retry budget', () async {
      final id = await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      // Simulate an op that has already failed right up to the cap boundary.
      for (var i = 0; i < 24; i++) {
        await db.recordFailure(id: id, error: 'boom');
      }
      when(mockRemoteDatasource.deleteEmail('email-1'))
          .thenThrow(Exception('still failing'));

      await service.drainForAccount('acct-1');

      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });
  });

  group('connectivity gate', () {
    // Regression: drainForAccount is fired fire-and-forget immediately after
    // every mutation (not just from the periodic poll, which already gates
    // on connectivity itself). Without this check, mutating something while
    // offline sent a real request straight into the HTTP client's ~30s
    // connect timeout in the background, live-observed via a real
    // NetworkException recorded on a queued op after a genuine offline
    // toggle.
    test('does not attempt any remote calls while offline', () async {
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );

      await service.drainForAccount('acct-1');

      verifyNever(mockRemoteDatasource.deleteEmail(any));
      final remaining = await db.getPendingOperations('acct-1');
      expect(remaining, hasLength(1));
      expect(remaining.first.retryCount, 0);
    });
  });

  group('concurrent drainForAccount calls', () {
    // Regression: drainForAccount is fired unawaited from multiple
    // uncoordinated call sites (right after a mutation, every poll tick, on
    // reconnect, and now after enqueuing a SPAMDB push) — all sharing one
    // live IMAP connection per account with no per-operation locking. Two
    // overlapping drains could interleave a SELECT from one with an
    // EXPUNGE from the other and corrupt the wrong mailbox. Chaining, not
    // racing, is what makes routing SPAMDB push through the outbox actually
    // safe.
    test('a second call is chained behind an in-flight drain, not raced',
        () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );
      final gate = Completer<void>();
      var deleteCallCount = 0;
      when(mockRemoteDatasource.deleteEmail(any)).thenAnswer((_) async {
        deleteCallCount++;
        await gate.future;
        return null;
      });

      final first = service.drainForAccount('acct-1');
      final second = service.drainForAccount('acct-1');

      // Let both futures run as far as they can without the gate. If the
      // two drains were racing rather than chained, the second would have
      // already read the (still-present) queued op and called deleteEmail
      // too, making this 2.
      await Future<void>.delayed(Duration.zero);
      expect(deleteCallCount, 1,
          reason: 'the second drain must not start its own pass until the '
              'first one has finished');

      gate.complete();
      await Future.wait([first, second]);

      // Still 1: by the time the chained second drain actually ran, the
      // first had already removed the only queued op.
      expect(deleteCallCount, 1);
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });
  });

  group('emptyFolder', () {
    test('passes folderId and permanentDelete from the payload', () async {
      await db.enqueue(
        accountId: 'acct-1',
        emailId: '__folder__',
        folderId: 'folder-1',
        opType: PendingOperationType.emptyFolder,
        payload: jsonEncode({'permanentDelete': true}),
      );
      when(mockRemoteDatasource.emptyFolder('folder-1', permanentDelete: true))
          .thenAnswer((_) async {});

      await service.drainForAccount('acct-1');

      verify(mockRemoteDatasource.emptyFolder('folder-1', permanentDelete: true))
          .called(1);
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });
  });

  group('spamDbPush', () {
    test(
        'drains a queued push by calling SpamDbSyncService.pushForAccount on '
        'the account\'s own datasource — never run directly by callers, so '
        'this is the only path that can touch the shared IMAP connection',
        () async {
      final fakeDs = _FakeSpamDbCapableDatasource();
      when(mockAccountManager.buildEmailDatasourceForAccount(any))
          .thenReturn(fakeDs);
      when(mockSpamDbSyncService.pushForAccount(any, any))
          .thenAnswer((_) async {});
      await db.enqueue(
        accountId: 'acct-1',
        emailId: '__spamdb__',
        opType: PendingOperationType.spamDbPush,
        payload: '{}',
      );

      await service.drainForAccount('acct-1');

      verify(mockSpamDbSyncService.pushForAccount('acct-1', fakeDs)).called(1);
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });

    test('is skipped (not crashed on) when the datasource is not IMAP',
        () async {
      // mockRemoteDatasource (the default) doesn't implement
      // SpamDbSyncDatasource, mirroring Gmail/Graph.
      await db.enqueue(
        accountId: 'acct-1',
        emailId: '__spamdb__',
        opType: PendingOperationType.spamDbPush,
        payload: '{}',
      );

      await service.drainForAccount('acct-1');

      verifyNever(mockSpamDbSyncService.pushForAccount(any, any));
      expect(await db.getPendingOperations('acct-1'), isEmpty);
    });
  });

  group('ordering against the calendar outbox', () {
    test('queued calendar mutations are replayed before any mail mutation',
        () async {
      when(mockRemoteDatasource.deleteEmail(any)).thenAnswer((_) async => null);
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'invite-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );

      await service.drainForAccount('acct-1');

      // An RSVP is addressed to the *invitation email's* id, so deleting the
      // invitation first would turn the queued RSVP into a 404.
      verifyInOrder([
        mockCalendarDrainService.drainForAccount('acct-1'),
        mockRemoteDatasource.deleteEmail('invite-1'),
      ]);
    });

    test('nothing is drained at all while offline', () async {
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);
      await db.enqueue(
        accountId: 'acct-1',
        emailId: 'invite-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      );

      await service.drainForAccount('acct-1');

      verifyNever(mockCalendarDrainService.drainForAccount(any));
      verifyNever(mockRemoteDatasource.deleteEmail(any));
    });
  });
}
