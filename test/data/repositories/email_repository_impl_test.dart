import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:nightmail/core/error/exceptions.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/data/datasources/local/email_local_datasource.dart';
import 'package:nightmail/data/datasources/local/folder_local_datasource.dart';
import 'package:nightmail/data/datasources/local/pending_operations_datasource.dart';
import 'package:nightmail/data/datasources/remote/email_remote_datasource.dart';
import 'package:nightmail/data/datasources/remote/phishing_report_datasource.dart';
import 'package:nightmail/data/models/email_address_model.dart';
import 'package:nightmail/data/models/email_folder_model.dart';
import 'package:nightmail/data/models/email_model.dart';
import 'package:nightmail/data/repositories/email_repository_impl.dart';
import 'package:nightmail/domain/entities/graph_endpoints.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/folder_listing.dart';
import 'package:nightmail/domain/entities/email_attachment.dart';
import 'package:nightmail/domain/entities/email_folder.dart';
import 'package:nightmail/domain/entities/inline_attachment.dart';
import 'package:nightmail/domain/entities/local_attachment.dart';
import 'package:nightmail/domain/entities/meeting_invite.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/infrastructure/accounts/account_manager.dart';
import 'package:nightmail/infrastructure/network/connectivity_service.dart';
import 'package:nightmail/infrastructure/sync/outbox_drain_service.dart';
import 'package:nightmail/infrastructure/sync/recent_mutation_store.dart';

import 'email_repository_impl_test.mocks.dart';

/// What the Graph datasource is to the repository: a mail datasource that can
/// also report phishing. Mockito's `MockEmailRemoteDatasource` is deliberately
/// *not* one, which is how the Gmail/IMAP path is exercised.
class _FakePhishingCapableDatasource extends Fake
    implements EmailRemoteDatasource, PhishingReportDatasource {
  final submitted = <String>[];
  final junked = <String>[];
  final sent = <({List<String> to, List<LocalAttachment> attachments})>[];
  Object? submitError;
  Object? sendError;

  @override
  Future<void> submitPhishingReport(String id) async {
    if (submitError != null) throw submitError!;
    submitted.add(id);
  }

  @override
  Future<Uint8List> getRawEmailBytes(String id) async =>
      Uint8List.fromList('Subject: raw $id\r\n\r\nbody'.codeUnits);

  @override
  Future<void> sendEmail({
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) async {
    if (sendError != null) throw sendError!;
    sent.add((to: toAddresses, attachments: newAttachments));
  }

  @override
  Future<String?> reportJunk(String id) async {
    junked.add(id);
    return null;
  }
}

@GenerateMocks([
  AccountManager,
  EmailLocalDatasource,
  FolderLocalDatasource,
  EmailRemoteDatasource,
  PendingOperationsDatasource,
  OutboxDrainService,
  ConnectivityService,
])
void main() {
  late EmailRepositoryImpl repository;
  late MockAccountManager mockAccountManager;
  late MockEmailLocalDatasource mockLocalDatasource;
  late MockFolderLocalDatasource mockFolderLocalDatasource;
  late MockEmailRemoteDatasource mockRemoteDatasource;
  late MockPendingOperationsDatasource mockPendingOperations;
  late MockOutboxDrainService mockOutboxDrainService;
  late MockConnectivityService mockConnectivityService;
  late RecentMutationStore recentMutations;

  setUp(() {
    mockAccountManager = MockAccountManager();
    mockLocalDatasource = MockEmailLocalDatasource();
    mockFolderLocalDatasource = MockFolderLocalDatasource();
    mockRemoteDatasource = MockEmailRemoteDatasource();
    mockPendingOperations = MockPendingOperationsDatasource();
    mockOutboxDrainService = MockOutboxDrainService();
    mockConnectivityService = MockConnectivityService();
    recentMutations = RecentMutationStore();

    when(mockAccountManager.emailDatasource).thenReturn(mockRemoteDatasource);
    // Return null active account so getEmails() skips cache write by default
    when(mockAccountManager.activeAccount).thenReturn(null);
    when(mockPendingOperations.enqueue(
      accountId: anyNamed('accountId'),
      emailId: anyNamed('emailId'),
      folderId: anyNamed('folderId'),
      opType: anyNamed('opType'),
      payload: anyNamed('payload'),
    )).thenAnswer((_) async => 1);
    when(mockOutboxDrainService.drainForAccount(any))
        .thenAnswer((_) async {});
    // No queued outbox ops by default — reconciliation is a no-op unless a
    // test enqueues one. getEmails/getEmail run this against the active account.
    when(mockPendingOperations.getPendingOperations(any))
        .thenAnswer((_) async => []);
    // Online by default — tests that need offline behavior override this.
    when(mockConnectivityService.isOnline).thenAnswer((_) async => true);
    // Cached attachment metadata is current by default; the one-time repair
    // path is exercised by the tests that override this.
    when(mockLocalDatasource.hasStaleAttachmentParse(
      accountId: anyNamed('accountId'),
      emailId: anyNamed('emailId'),
    )).thenAnswer((_) async => false);

    repository = EmailRepositoryImpl(
      accountManager: mockAccountManager,
      localDatasource: mockLocalDatasource,
      folderLocalDatasource: mockFolderLocalDatasource,
      pendingOperations: mockPendingOperations,
      outboxDrainService: mockOutboxDrainService,
      connectivityService: mockConnectivityService,
      recentMutations: recentMutations,
    );
  });

  const tAccount = MicrosoftAccount(
    id: 'account-1',
    displayName: 'Test',
    emailAddress: 'test@example.com',
    tenantId: 'common',
  );

  final tEmailModel = EmailModel(
    id: 'email-1',
    subject: 'Test',
    from: const EmailAddressModel(address: 'a@b.com'),
    toRecipients: const [],
    ccRecipients: const [],
    bodyPreview: '',
    body: '',
    bodyType: EmailBodyType.text,
    isRead: false,
    receivedDateTime: DateTime(2026, 6, 1),
    importance: EmailImportance.normal,
  );

  final tFolderModel = EmailFolderModel(
    id: 'folder-1',
    displayName: 'Inbox',
    totalItemCount: 10,
    unreadItemCount: 3,
  );

  group('getEmails', () {
    test('returns Right(emails) on datasource success', () async {
      when(mockRemoteDatasource.getEmails(
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        orderBy: anyNamed('orderBy'),
      )).thenAnswer((_) async => [tEmailModel]);

      final result = await repository.getEmails();

      expect(result, isA<Right<Failure, List<Email>>>());
      final emails = (result as Right).value as List<Email>;
      expect(emails.first.id, 'email-1');
    });

    // Regression: the datasource's HTTP client has a 30-60s connect timeout,
    // so without a fast pre-check, an offline call would hang that long
    // before the caller could fall back to the cache — a "stuck spinner"
    // from the user's perspective even though cached data was ready to show.
    test('returns Left(NetworkFailure) immediately when offline, without '
        'calling the datasource', () async {
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.getEmails();

      expect(result.isLeft(), isTrue);
      expect((result as Left).value, isA<NetworkFailure>());
      verifyNever(mockRemoteDatasource.getEmails(
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        orderBy: anyNamed('orderBy'),
      ));
    });

    // Regression: a folder that is never refreshed or polled (anything but
    // the Inbox/watched folder) had no path that ever pruned a row that no
    // longer belonged — a message cross-folder-expansion-cached under it
    // once, or left behind by a past bug, resurfaced on every visit forever.
    // The first page of an unfiltered fetch stands for the folder's whole
    // contents, so it now replaces rather than upserts — same as
    // EmailListBloc's manual refresh and MailPollerCubit's syncs.
    test('replaces the folder cache on first page (skip=0, no filter)',
        () async {
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
      )).thenAnswer((_) async => [tEmailModel]);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
        window: anyNamed('window'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      await repository.getEmails(folderId: 'folder-1', skip: 0);
      await Future.delayed(Duration.zero);

      verify(mockLocalDatasource.cacheEmails(
        accountId: 'account-1',
        folderId: 'folder-1',
        emails: anyNamed('emails'),
        window: argThat(isNotNull, named: 'window'),
      )).called(1);
    });

    // The window is the server's page: judged on what reconciliation hands
    // back, a moved message put back into a page that lacks it (it can be
    // years old) stretched the window over everything since, and the page's
    // listed count is the only safe answer to "did the folder end here".
    test('a top page\'s window comes from the server\'s page and listed count',
        () async {
      final page = [
        for (var i = 0; i < 25; i++)
          EmailModel(
            id: 'm$i',
            subject: 's',
            from: const EmailAddressModel(address: 'a@b.com'),
            toRecipients: const [],
            ccRecipients: const [],
            bodyPreview: '',
            body: '',
            bodyType: EmailBodyType.text,
            isRead: true,
            receivedDateTime: DateTime(2026, 6, 1).subtract(Duration(hours: i)),
            importance: EmailImportance.normal,
            parentFolderId: 'folder-1',
          ),
      ];
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
        olderThan: anyNamed('olderThan'),
      )).thenAnswer((_) async => ListedPage(page, listedCount: 25));
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
        window: anyNamed('window'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      await repository.getEmails(folderId: 'folder-1');

      final window = verify(mockLocalDatasource.cacheEmails(
        accountId: 'account-1',
        folderId: 'folder-1',
        emails: anyNamed('emails'),
        window: captureAnyNamed('window'),
      )).captured.single as ListingWindow;
      expect(window.isTop, isTrue);
      expect(window.from, page.last.receivedDateTime);
      expect(window.listedIds, hasLength(25));
    });

    test('a continuation page with a windowEnd is written over its window',
        () async {
      final cutoff = DateTime(2026, 5, 1);
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
        olderThan: anyNamed('olderThan'),
      )).thenAnswer((_) async => ListedPage([tEmailModel], listedCount: 1));
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
        window: anyNamed('window'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      await repository.getEmails(
          folderId: 'folder-1', olderThan: cutoff, windowEnd: cutoff);

      verify(mockRemoteDatasource.getEmails(
        folderId: 'folder-1',
        top: anyNamed('top'),
        skip: 0,
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
        olderThan: cutoff,
      )).called(1);
      final window = verify(mockLocalDatasource.cacheEmails(
        accountId: 'account-1',
        folderId: 'folder-1',
        emails: anyNamed('emails'),
        window: captureAnyNamed('window'),
      )).captured.single as ListingWindow;
      expect(window.to, cutoff);
      expect(window.from, isNull, reason: 'one listed: the folder ends here');
    });

    test('does not replace the folder cache on subsequent pages (skip>0)',
        () async {
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
      )).thenAnswer((_) async => [tEmailModel]);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
        window: anyNamed('window'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      // A load-more page must only ever add — replacing would wipe out the
      // pages fetched just before it.
      await repository.getEmails(folderId: 'folder-1', skip: 25);
      await Future.delayed(Duration.zero);

      verify(mockLocalDatasource.cacheEmails(
        accountId: 'account-1',
        folderId: 'folder-1',
        emails: anyNamed('emails'),
        window: null,
      )).called(1);
    });

    // Regression: an AI-tool query filters to a subset (e.g. unread-only) of
    // the folder — replacing the folder cache with just that subset would
    // delete every cached read message on the next visit to the folder.
    test('does not replace the folder cache on a filtered fetch even at '
        'skip=0', () async {
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
      )).thenAnswer((_) async => [tEmailModel]);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
        window: anyNamed('window'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      await repository.getEmails(
        folderId: 'folder-1',
        skip: 0,
        filter: 'isRead eq false',
      );
      await Future.delayed(Duration.zero);

      verify(mockLocalDatasource.cacheEmails(
        accountId: 'account-1',
        folderId: 'folder-1',
        emails: anyNamed('emails'),
        window: null,
      )).called(1);
    });

    // Regression: a message optimistically removed then drained/dequeued must
    // stay gone even when no pending op references it any more — the removal
    // tombstone store closes that post-drain window (shared with the poller).
    test('drops a recently-removed message with no pending op (tombstone store)',
        () async {
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
      )).thenAnswer((_) async => [tEmailModel]); // id: 'email-1'
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      // No pending op (default stub returns []), but it was recently removed.
      recentMutations.recordRemoval('account-1', 'email-1');

      final result = await repository.getEmails(folderId: 'folder-1');

      expect(result.isRight(), isTrue);
      // Right → the reconciled list; falls back to a non-empty list only if it
      // were unexpectedly Left, which would (correctly) fail the isEmpty check.
      expect(result.getOrElse((_) => [tEmailModel]), isEmpty);
    });

    // Regression: on Office 365 a message moved out of a folder vanished, came
    // back labelled with its destination, and vanished at the next sync. A
    // listing from a replica behind the move still named the old id, so the
    // cross-folder expansion fetched the thread — including the moved copy
    // under the new id Graph assigned it, which no tombstone covers.
    test('drops the moved copy a stale listing expanded back into the folder',
        () async {
      EmailModel row(String id, String folder, String conversationId) =>
          EmailModel(
            id: id,
            subject: 'Test',
            from: const EmailAddressModel(address: 'a@b.com'),
            toRecipients: const [],
            ccRecipients: const [],
            bodyPreview: '',
            body: '',
            bodyType: EmailBodyType.text,
            isRead: true,
            receivedDateTime: DateTime(2026, 10, 15),
            importance: EmailImportance.normal,
            conversationId: conversationId,
            parentFolderId: folder,
            folderIds: [folder],
          );
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
      )).thenAnswer((_) async => [
            row('old-id', 'folder-1', 'moved-thread'),
            row('other', 'folder-1', 'other-thread'),
            row('new-id', 'projects', 'moved-thread'),
          ]);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
        window: anyNamed('window'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      recentMutations.recordRemoval('account-1', 'old-id');

      final result = await repository.getEmails(folderId: 'folder-1');

      final emails = result.getOrElse((_) => []);
      expect(emails.map((e) => e.id), ['other']);
    });

    group('a message just moved into the folder listed', () {
      EmailModel row(String id, String folder, {int day = 15}) => EmailModel(
            id: id,
            subject: 'Test',
            from: const EmailAddressModel(address: 'a@b.com'),
            toRecipients: const [],
            ccRecipients: const [],
            bodyPreview: '',
            body: '',
            bodyType: EmailBodyType.text,
            isRead: true,
            receivedDateTime: DateTime(2026, 10, day),
            importance: EmailImportance.normal,
            conversationId: 'thread-$id',
            parentFolderId: folder,
            folderIds: [folder],
          );

      void stubListing(List<EmailModel> page) {
        when(mockRemoteDatasource.getEmails(
          folderId: anyNamed('folderId'),
          top: anyNamed('top'),
          skip: anyNamed('skip'),
          filter: anyNamed('filter'),
          orderBy: anyNamed('orderBy'),
        )).thenAnswer((_) async => page);
        when(mockLocalDatasource.cacheEmails(
          accountId: anyNamed('accountId'),
          folderId: anyNamed('folderId'),
          emails: anyNamed('emails'),
          window: anyNamed('window'),
        )).thenAnswer((_) async {});
        when(mockAccountManager.activeAccount).thenReturn(tAccount);
      }

      // Gmail keeps a message's id across a move, so a folder-blind tombstone
      // dropped it from the very folder it had been filed into.
      test('is not dropped by its own tombstone (Gmail keeps the id)',
          () async {
        stubListing([row('moved', 'archive'), row('other', 'archive')]);
        recentMutations.recordRemoval('account-1', 'moved',
            destinationFolderId: 'archive');

        final result = await repository.getEmails(folderId: 'archive');

        expect(result.getOrElse((_) => []).map((e) => e.id),
            ['moved', 'other']);
      });

      test('is still dropped from every other folder listed', () async {
        stubListing([row('moved', 'inbox'), row('other', 'inbox')]);
        recentMutations.recordRemoval('account-1', 'moved',
            destinationFolderId: 'archive');

        final result = await repository.getEmails(folderId: 'inbox');

        expect(result.getOrElse((_) => []).map((e) => e.id), ['other']);
      });

      // The page replaces the folder's cached rows, so a listing that does not
      // name the message yet — the move still queued, or answered by a replica
      // behind it — wiped the copy the move had re-filed there.
      test('keeps its re-filed copy when the page does not list it yet',
          () async {
        stubListing([row('newer', 'archive', day: 16), row('older', 'archive', day: 1)]);
        when(mockPendingOperations.getPendingOperations('account-1'))
            .thenAnswer((_) async => [
                  const PendingOperationRecord(
                    id: 1,
                    accountId: 'account-1',
                    emailId: 'moved',
                    folderId: null,
                    opType: PendingOperationType.move,
                    payload: '{"destinationFolderId":"archive"}',
                    createdAtMs: 0,
                    retryCount: 0,
                    lastError: null,
                  ),
                ]);
        when(mockLocalDatasource.getCachedEmailById(
          accountId: 'account-1',
          emailId: 'moved',
        )).thenAnswer((_) async => row('moved', 'archive'));

        final result = await repository.getEmails(folderId: 'archive');
        await Future.delayed(Duration.zero);

        expect(result.getOrElse((_) => []).map((e) => e.id),
            ['newer', 'moved', 'older']);
        final written = verify(mockLocalDatasource.cacheEmails(
          accountId: 'account-1',
          folderId: 'archive',
          emails: captureAnyNamed('emails'),
          window: argThat(isNotNull, named: 'window'),
        )).captured.single as List<Email>;
        expect(written.map((e) => e.id), contains('moved'));
      });

      test('is not added to a load-more page', () async {
        stubListing([row('older', 'archive', day: 1)]);
        recentMutations.recordArrival('account-1', 'moved', 'archive');
        when(mockLocalDatasource.getCachedEmailById(
          accountId: anyNamed('accountId'),
          emailId: anyNamed('emailId'),
        )).thenAnswer((_) async => row('moved', 'archive'));

        final result =
            await repository.getEmails(folderId: 'archive', skip: 25);

        expect(result.getOrElse((_) => []).map((e) => e.id), ['older']);
      });
    });

    // Regression: on Office 365 a message read in a folder went read → unread
    // → read. The markRead op drained and dequeued within a second, then a
    // folder listing built before the PATCH landed resolved with isRead:false
    // and, with no pending op left to reconcile against, overwrote the cache.
    // The datasource records the change in RecentMutationStore and answers
    // cache reads with it; the repository has to consult the store too, or the
    // list it *returns* — which the bloc paints — carries the stale value.
    test('keeps the cached isRead for a just-marked message after its op has '
        'drained (no pending op)', () async {
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      // What updateEmailReadStatusInCache does; the outbox has already
      // dequeued the op (default stub returns []).
      recentMutations.recordReadChange('account-1', 'email-1', isRead: true);
      final readCopy = tEmailModel.copyWith(isRead: true);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => readCopy);
      when(mockRemoteDatasource.getEmails(
        folderId: anyNamed('folderId'),
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        filter: anyNamed('filter'),
        orderBy: anyNamed('orderBy'),
      )).thenAnswer((_) async => [tEmailModel]); // server: isRead false
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
        window: anyNamed('window'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmails(folderId: 'folder-1');

      final emails = result.getOrElse((_) => []);
      expect(emails.map((e) => e.id), ['email-1']);
      expect(emails.single.isRead, isTrue);
      final written = verify(mockLocalDatasource.cacheEmails(
        accountId: 'account-1',
        folderId: 'folder-1',
        emails: captureAnyNamed('emails'),
        window: anyNamed('window'),
      )).captured.single as List<Email>;
      expect(written.single.isRead, isTrue);
    });

    test('returns Left(ServerFailure) on ServerException', () async {
      when(mockRemoteDatasource.getEmails(
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        orderBy: anyNamed('orderBy'),
      )).thenThrow(const ServerException(message: 'Not found', statusCode: 404));

      final result = await repository.getEmails();

      expect(result, isA<Left<Failure, List<Email>>>());
      final failure = (result as Left).value;
      expect(failure, isA<ServerFailure>());
      expect((failure as ServerFailure).statusCode, 404);
    });

    test('returns Left(AuthFailure) on AuthException', () async {
      when(mockRemoteDatasource.getEmails(
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        orderBy: anyNamed('orderBy'),
      )).thenThrow(const AuthException(message: 'Unauthorized'));

      final result = await repository.getEmails();

      expect(result.isLeft(), isTrue);
      expect((result as Left).value, isA<AuthFailure>());
    });

    test('returns Left(NetworkFailure) on NetworkException', () async {
      when(mockRemoteDatasource.getEmails(
        top: anyNamed('top'),
        skip: anyNamed('skip'),
        orderBy: anyNamed('orderBy'),
      )).thenThrow(const NetworkException(message: 'No connection'));

      final result = await repository.getEmails();

      expect(result.isLeft(), isTrue);
      expect((result as Left).value, isA<NetworkFailure>());
    });
  });

  group('getEmail', () {
    // Regression: list/delta fetches only request a preview select
    // (bodyPreview, no attachments) to keep folder loads and polling cheap,
    // so rows they cache have an empty body. If getEmail() served those rows
    // cache-first without checking, opening a message that was only ever
    // seen via a folder load or background poll (the common case) would
    // show a permanently blank body/no attachments — never falling through
    // to the network fetch that actually has the full content.
    test('falls through to network when the cached row is a thin '
        'list-projection (empty body)', () async {
      final thinCached = EmailModel(
        id: 'email-1',
        subject: 'Test',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview only',
        body: '', // list/delta select never includes 'body'
        bodyType: EmailBodyType.text,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      final fullFromNetwork = EmailModel(
        id: 'email-1',
        subject: 'Test',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview only',
        body: '<p>the real content</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => thinCached);
      when(mockRemoteDatasource.getEmail(any))
          .thenAnswer((_) async => fullFromNetwork);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmail('email-1');

      expect(result.isRight(), isTrue);
      expect((result as Right).value.body, '<p>the real content</p>');
      verify(mockRemoteDatasource.getEmail('email-1')).called(1);
    });

    test('returns the cached copy without hitting network when it already '
        'has a full body', () async {
      final fullCached = EmailModel(
        id: 'email-1',
        subject: 'Test',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>already fetched</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => fullCached);

      final result = await repository.getEmail('email-1');

      expect(result.isRight(), isTrue);
      expect((result as Right).value.body, '<p>already fetched</p>');
      verifyNever(mockRemoteDatasource.getEmail(any));
    });

    test('falls through to network when nothing is cached', () async {
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => null);
      when(mockRemoteDatasource.getEmail(any))
          .thenAnswer((_) async => tEmailModel);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmail('email-1');

      expect(result.isRight(), isTrue);
      verify(mockRemoteDatasource.getEmail('email-1')).called(1);
    });

    // Regression: a full body cached by a code path that missed the attachment
    // metadata (hasAttachments true, attachments empty) would otherwise be
    // served cache-first forever, so the reading pane's
    // `if (email.attachments.isNotEmpty)` never renders chips. Refetch to
    // repair it.
    test('refetches a full-body row flagged hasAttachments but with an '
        'empty attachments list', () async {
      final incompleteCached = EmailModel(
        id: 'email-1',
        subject: 'Test',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>body but no chips</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
        hasAttachments: true,
        attachments: const [],
      );
      final repaired = EmailModel(
        id: 'email-1',
        subject: 'Test',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>body but no chips</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
        hasAttachments: true,
        attachments: const [
          EmailAttachment(
              id: '2', name: 'doc.pdf', contentType: 'application/pdf', size: 1),
        ],
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => incompleteCached);
      when(mockRemoteDatasource.getEmail(any))
          .thenAnswer((_) async => repaired);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmail('email-1');

      expect(result.isRight(), isTrue);
      expect((result as Right).value.attachments, hasLength(1));
      verify(mockRemoteDatasource.getEmail('email-1')).called(1);
    });

    test('does NOT refetch an inline-only email (hasAttachments true, no '
        'chips, but inline images present)', () async {
      final inlineOnly = EmailModel(
        id: 'email-1',
        subject: 'Newsletter',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>logo below</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
        hasAttachments: true,
        attachments: const [],
        inlineAttachments: [
          InlineAttachment(
            contentId: '<logo@x>',
            contentType: 'image/png',
            contentBytes: Uint8List.fromList(const [1, 2, 3]),
          ),
        ],
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => inlineOnly);

      final result = await repository.getEmail('email-1');

      expect(result.isRight(), isTrue);
      verifyNever(mockRemoteDatasource.getEmail(any));
    });

    // Regression: rows written before the IMAP read path learned to detect an
    // attachment declared only via `Content-Type; name="x"` carry
    // hasAttachments FALSE and an empty list, so they look exactly like a
    // message with no attachments — no guard above can spot them. Only the
    // parse stamp dates them.
    test('refetches a full-body row whose attachment parse is stale, even '
        'though it claims no attachments', () async {
      final staleCached = EmailModel(
        id: 'email-1',
        subject: 'Quote',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>body, chips missed by the old parser</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
        hasAttachments: false,
        attachments: const [],
      );
      final repaired = EmailModel(
        id: 'email-1',
        subject: 'Quote',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>body, chips missed by the old parser</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
        hasAttachments: true,
        attachments: const [
          EmailAttachment(
              id: '2', name: 'quote.pdf', contentType: 'application/pdf', size: 0),
        ],
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => staleCached);
      when(mockLocalDatasource.hasStaleAttachmentParse(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => true);
      when(mockRemoteDatasource.getEmail(any))
          .thenAnswer((_) async => repaired);
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmail('email-1');

      expect(result.isRight(), isTrue);
      expect((result as Right).value.attachments.single.name, 'quote.pdf');
      verify(mockRemoteDatasource.getEmail('email-1')).called(1);
    });

    // The stamp has to date a stale *invite* as well as stale attachment
    // metadata: the invite is parsed from an attached `.ics` but cached in the
    // detail row, and a message that has been opened once has a full body — so
    // nothing else here would ever go back to the network for it. That is how a
    // fixed parser went on serving an event titled '(No title)' from a row
    // written minutes earlier.
    test('refetches a full-body row to replace an invite its parser got wrong',
        () async {
      EmailModel withInviteTitled(String? summary) => EmailModel(
            id: 'email-1',
            subject: 'Your NIB health check',
            from: const EmailAddressModel(address: 'noreply@nib.com.au'),
            toRecipients: const [],
            ccRecipients: const [],
            bodyPreview: 'preview',
            body: '<p>invite attached</p>',
            bodyType: EmailBodyType.html,
            isRead: false,
            receivedDateTime: DateTime(2026, 6, 1),
            importance: EmailImportance.normal,
            meetingInvite: MeetingInvite(
              icsData: 'BEGIN:VCALENDAR...',
              type: MeetingEmailType.publishedEvent,
              summary: summary,
              meetingStart: DateTime.utc(2026, 9, 1, 9),
            ),
          );

      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => withInviteTitled('(No title)'));
      when(mockLocalDatasource.hasStaleAttachmentParse(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => true);
      when(mockRemoteDatasource.getEmail(any))
          .thenAnswer((_) async => withInviteTitled(null));
      when(mockLocalDatasource.cacheEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
        emails: anyNamed('emails'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmail('email-1');

      // Null, not '(No title)' — which is what lets the banner reach for the
      // email's own subject.
      expect((result as Right).value.meetingInvite!.summary, isNull);
      verify(mockRemoteDatasource.getEmail('email-1')).called(1);
    });

    // The repair must not make a readable message unreadable: if the refetch
    // it triggers fails (offline, server hiccup), fall back to the cached copy
    // and try again on a later open.
    test('falls back to the stale cached copy when the repair refetch fails',
        () async {
      final staleCached = EmailModel(
        id: 'email-1',
        subject: 'Quote',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>still readable</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => staleCached);
      when(mockLocalDatasource.hasStaleAttachmentParse(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => true);
      when(mockRemoteDatasource.getEmail(any))
          .thenThrow(ServerException(message: 'boom'));

      final result = await repository.getEmail('email-1');

      expect(result.isRight(), isTrue);
      expect((result as Right).value.body, '<p>still readable</p>');
      verify(mockRemoteDatasource.getEmail('email-1')).called(1);
    });

    test('a thin cached row (empty body) still surfaces a fetch failure',
        () async {
      final thinCached = EmailModel(
        id: 'email-1',
        subject: 'Quote',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '',
        bodyType: EmailBodyType.text,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => thinCached);
      when(mockRemoteDatasource.getEmail(any))
          .thenThrow(ServerException(message: 'boom'));

      final result = await repository.getEmail('email-1');

      expect(result.isLeft(), isTrue);
    });

    // Regression: a folder listing's cross-folder conversation expansion
    // caches a copy of a message under a folder that isn't its home (e.g. a
    // Drafts autosave that shares a thread with something in the Inbox). If
    // that message is later deleted/sent from its actual home, the expanded
    // row is a ghost the folder's own delta/poll sync never learns to evict —
    // it keeps reappearing on every repaint and 404ing on every click, until
    // opening it evicts the row that sent us here.
    test('evicts the cached row across every folder when the fetch 404s',
        () async {
      final ghostCached = EmailModel(
        id: 'email-1',
        subject: 'Fwd: Quote',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '',
        bodyType: EmailBodyType.text,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => ghostCached);
      when(mockRemoteDatasource.getEmail(any)).thenThrow(
        const ServerException(message: 'not found', statusCode: 404),
      );
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmail('email-1');

      expect(result.isLeft(), isTrue);
      verify(mockLocalDatasource.deleteEmailFromCache(
        accountId: tAccount.id,
        emailId: 'email-1',
      )).called(1);
    });

    test('does not evict the cached row on a non-404 failure', () async {
      final thinCached = EmailModel(
        id: 'email-1',
        subject: 'Quote',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '',
        bodyType: EmailBodyType.text,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => thinCached);
      when(mockRemoteDatasource.getEmail(any)).thenThrow(
        const ServerException(message: 'boom', statusCode: 500),
      );

      final result = await repository.getEmail('email-1');

      expect(result.isLeft(), isTrue);
      verifyNever(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      ));
    });

    // Regression: the fallback a few lines up exists for a refetch gone wrong
    // (offline, a server hiccup) while a full copy is already on hand — it
    // must not also catch a confirmed 404, which means the message is gone
    // for good. Falling back there would hand the caller a "successful" read
    // of a row the line above just evicted from the cache, then have it
    // silently vanish on the next repaint with nothing to explain why.
    test('a 404 bypasses the stale-copy fallback even with a full body '
        'cached', () async {
      final fullCached = EmailModel(
        id: 'email-1',
        subject: 'Quote',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: 'preview',
        body: '<p>still readable, but the server says gone</p>',
        bodyType: EmailBodyType.html,
        isRead: false,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => fullCached);
      when(mockLocalDatasource.hasStaleAttachmentParse(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => true); // forces the refetch despite a full body
      when(mockRemoteDatasource.getEmail(any)).thenThrow(
        const ServerException(message: 'not found', statusCode: 404),
      );
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.getEmail('email-1');

      expect(result.isLeft(), isTrue);
      verify(mockLocalDatasource.deleteEmailFromCache(
        accountId: tAccount.id,
        emailId: 'email-1',
      )).called(1);
    });
  });

  group('getMailFolders', () {
    test('returns Right(folders) on datasource success', () async {
      when(mockRemoteDatasource.getMailFolders())
          .thenAnswer((_) async => [tFolderModel]);
      when(mockRemoteDatasource.getChildFolders(any))
          .thenAnswer((_) async => []);

      final result = await repository.getMailFolders();

      expect(result.isRight(), isTrue);
    });

    test('returns Left(NetworkFailure) immediately when offline, without '
        'calling the datasource', () async {
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.getMailFolders();

      expect(result.isLeft(), isTrue);
      expect((result as Left).value, isA<NetworkFailure>());
      verifyNever(mockRemoteDatasource.getMailFolders());
    });

    test('filters out a root-level SPAMDB folder', () async {
      final spamDb = EmailFolderModel(
        id: 'SPAMDB',
        displayName: 'SPAMDB',
        totalItemCount: 1,
        unreadItemCount: 0,
      );
      when(mockRemoteDatasource.getMailFolders())
          .thenAnswer((_) async => [tFolderModel, spamDb]);
      when(mockRemoteDatasource.getChildFolders(any))
          .thenAnswer((_) async => []);

      final result = await repository.getMailFolders();

      final folders = (result as Right).value as List;
      expect(folders.map((f) => f.displayName), isNot(contains('SPAMDB')));
    });

    test(
        'filters out SPAMDB discovered as a child folder (abbreviated-'
        'namespace servers create it as e.g. INBOX.SPAMDB)', () async {
      final parent = EmailFolderModel(
        id: 'INBOX',
        displayName: 'Inbox',
        totalItemCount: 10,
        unreadItemCount: 3,
        childFolderCount: 1,
      );
      final spamDbChild = EmailFolderModel(
        id: 'INBOX.SPAMDB',
        displayName: 'SPAMDB',
        totalItemCount: 1,
        unreadItemCount: 0,
        parentFolderId: 'INBOX',
      );
      when(mockRemoteDatasource.getMailFolders())
          .thenAnswer((_) async => [parent]);
      when(mockRemoteDatasource.getChildFolders('INBOX'))
          .thenAnswer((_) async => [spamDbChild]);

      final result = await repository.getMailFolders();

      final folders = (result as Right).value as List;
      expect(folders.map((f) => f.displayName), isNot(contains('SPAMDB')));
    });
  });

  /// The tree walk is several round trips — a paged root listing and then a
  /// getChildFolders wave per level — so an account switch can land inside
  /// it. The id the cache write uses has to be the one bound at the start, with
  /// the datasource; reading it at the end filed one mailbox's whole tree under
  /// the other account (observed: a Gmail account's folders replaced wholesale
  /// by a Microsoft mailbox's 128 Graph folders).
  group('getMailFolders across an account switch', () {
    const leaving = MicrosoftAccount(
      id: 'leaving',
      displayName: 'Leaving',
      emailAddress: 'leaving@contoso.com',
      tenantId: 'common',
    );
    const arriving = GmailAccount(
      id: 'arriving',
      displayName: 'Arriving',
      emailAddress: 'arriving@gmail.com',
    );

    test('caches the tree under the account the fetch began with, not the '
        'one active when it finished', () async {
      final arrivingRemote = MockEmailRemoteDatasource();
      when(mockAccountManager.activeAccount).thenReturn(leaving);
      when(mockRemoteDatasource.getMailFolders()).thenAnswer((_) async {
        // The switch lands mid-walk: id and datasource both flip to the new
        // account before this listing returns.
        when(mockAccountManager.activeAccount).thenReturn(arriving);
        when(mockAccountManager.emailDatasource).thenReturn(arrivingRemote);
        return [tFolderModel];
      });
      when(mockRemoteDatasource.getChildFolders(any))
          .thenAnswer((_) async => []);
      when(mockFolderLocalDatasource.clearFoldersForAccount(any))
          .thenAnswer((_) async {});
      when(mockFolderLocalDatasource.cacheFolders(
        accountId: anyNamed('accountId'),
        folders: anyNamed('folders'),
      )).thenAnswer((_) async {});

      final result = await repository.getMailFolders();
      // The cache write is fire-and-forget; let it run.
      await pumpEventQueue();

      expect(result.isRight(), isTrue);
      verify(mockFolderLocalDatasource.clearFoldersForAccount('leaving'))
          .called(1);
      verify(mockFolderLocalDatasource.cacheFolders(
        accountId: 'leaving',
        folders: anyNamed('folders'),
      )).called(1);
      verifyNever(mockFolderLocalDatasource.clearFoldersForAccount('arriving'));
      verifyNever(mockFolderLocalDatasource.cacheFolders(
        accountId: 'arriving',
        folders: anyNamed('folders'),
      ));
      // Nor does the walk continue against the new account's mailbox.
      verifyNever(arrivingRemote.getMailFolders());
      verifyNever(arrivingRemote.getChildFolders(any));
    });
  });

  group('createFolder', () {
    test('returns the folder carrying the id the server assigned', () async {
      when(mockRemoteDatasource.createFolder(
        parentFolderId: anyNamed('parentFolderId'),
        displayName: anyNamed('displayName'),
      )).thenAnswer((_) async => 'AAMkAD-new-folder-id');

      final result = await repository.createFolder(
        parentFolderId: 'inbox-id',
        displayName: 'Receipts',
      );

      // The real id is the whole point: it lets the caller draw the folder
      // without a tree fetch, and mail can be moved into it at once.
      final folder = (result as Right).value as EmailFolder;
      expect(folder.id, 'AAMkAD-new-folder-id');
      expect(folder.displayName, 'Receipts');
      expect(folder.parentFolderId, 'inbox-id');
      expect(folder.unreadItemCount, 0);
    });

    test('a root-level create reports no parent rather than the sentinel',
        () async {
      when(mockRemoteDatasource.createFolder(
        parentFolderId: anyNamed('parentFolderId'),
        displayName: anyNamed('displayName'),
      )).thenAnswer((_) async => 'root-child-id');

      final result = await repository.createFolder(
        parentFolderId: '',
        displayName: 'Archive 2025',
      );

      // '' is the datasources' root sentinel, not a folder id — carrying it
      // through would make the folder a child of a folder that isn't there.
      expect(((result as Right).value as EmailFolder).parentFolderId, isNull);
    });

    test('returns Left(NetworkFailure) offline without calling the datasource',
        () async {
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.createFolder(
        parentFolderId: 'inbox-id',
        displayName: 'Receipts',
      );

      expect((result as Left).value, isA<NetworkFailure>());
      verifyNever(mockRemoteDatasource.createFolder(
        parentFolderId: anyNamed('parentFolderId'),
        displayName: anyNamed('displayName'),
      ));
    });
  });

  group('moveFolder', () {
    test("returns the folder's id after the move, which is not always the "
        'one that went in', () async {
      // IMAP mailbox / Gmail virtual folder: the id is a path, so moving the
      // folder mints a different one. The caller has to know, because every
      // descendant's id changed with it.
      when(mockRemoteDatasource.moveFolder(
        folderId: anyNamed('folderId'),
        newParentFolderId: anyNamed('newParentFolderId'),
      )).thenAnswer((_) async => 'Archive.Projects');

      final result = await repository.moveFolder(
        folderId: 'Projects',
        newParentFolderId: 'Archive',
      );

      expect((result as Right).value, 'Archive.Projects');
    });

    test('returns Left(NetworkFailure) offline without calling the datasource',
        () async {
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.moveFolder(
        folderId: 'projects-id',
        newParentFolderId: 'archive-id',
      );

      expect((result as Left).value, isA<NetworkFailure>());
      verifyNever(mockRemoteDatasource.moveFolder(
        folderId: anyNamed('folderId'),
        newParentFolderId: anyNamed('newParentFolderId'),
      ));
    });
  });

  group('renameFolder', () {
    final cachedProjects = EmailFolder(
      id: 'projects-id',
      displayName: 'Projects',
      totalItemCount: 4,
      unreadItemCount: 1,
      parentFolderId: 'archive-id',
      childFolderCount: 2,
    );

    setUp(() {
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockFolderLocalDatasource.getCachedFolders(any))
          .thenAnswer((_) async => [cachedProjects]);
      when(mockFolderLocalDatasource.cacheFolders(
        accountId: anyNamed('accountId'),
        folders: anyNamed('folders'),
      )).thenAnswer((_) async {});
    });

    List<EmailFolder> cachedWrites() => verify(mockFolderLocalDatasource
            .cacheFolders(
                accountId: 'account-1', folders: captureAnyNamed('folders')))
        .captured
        .map((c) => (c as List<EmailFolder>).single)
        .toList();

    test('renames the cached folder before asking the provider, and returns '
        "the folder's id after the rename", () async {
      // Regression: the cache kept the old name until the next tree fetch
      // rewrote it, so a cold load, the poller or the background service
      // could put the old name back on a folder the user had just renamed.
      final order = <String>[];
      when(mockFolderLocalDatasource.cacheFolders(
        accountId: anyNamed('accountId'),
        folders: anyNamed('folders'),
      )).thenAnswer((_) async => order.add('cache'));
      when(mockRemoteDatasource.renameFolder(
        folderId: anyNamed('folderId'),
        newDisplayName: anyNamed('newDisplayName'),
      )).thenAnswer((_) async {
        order.add('server');
        return 'projects-id';
      });

      final result = await repository.renameFolder(
        folderId: 'projects-id',
        newDisplayName: 'Work',
      );

      expect((result as Right).value, 'projects-id');
      expect(order, ['cache', 'server']);
      final written = cachedWrites().single;
      expect(written.displayName, 'Work');
      // Only the name changes: the row keeps its counts and its place.
      expect(written.id, 'projects-id');
      expect(written.parentFolderId, 'archive-id');
      expect(written.unreadItemCount, 1);
      expect(written.childFolderCount, 2);
    });

    test('puts the old name back in the cache when the provider refuses',
        () async {
      when(mockRemoteDatasource.renameFolder(
        folderId: anyNamed('folderId'),
        newDisplayName: anyNamed('newDisplayName'),
      )).thenThrow(const ServerException(message: 'nope'));

      final result = await repository.renameFolder(
        folderId: 'projects-id',
        newDisplayName: 'Work',
      );

      expect((result as Left).value, isA<ServerFailure>());
      expect(cachedWrites().map((f) => f.displayName), ['Work', 'Projects']);
    });

    test('offline: returns Left(NetworkFailure) without calling the '
        'datasource, and the cache ends up as it was', () async {
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.renameFolder(
        folderId: 'projects-id',
        newDisplayName: 'Work',
      );

      expect((result as Left).value, isA<NetworkFailure>());
      verifyNever(mockRemoteDatasource.renameFolder(
        folderId: anyNamed('folderId'),
        newDisplayName: anyNamed('newDisplayName'),
      ));
      expect(cachedWrites().map((f) => f.displayName), ['Work', 'Projects']);
    });

    test('a folder the cache does not hold is renamed on the server only',
        () async {
      when(mockFolderLocalDatasource.getCachedFolders(any))
          .thenAnswer((_) async => []);
      when(mockRemoteDatasource.renameFolder(
        folderId: anyNamed('folderId'),
        newDisplayName: anyNamed('newDisplayName'),
      )).thenAnswer((_) async => 'projects-id');

      final result = await repository.renameFolder(
        folderId: 'projects-id',
        newDisplayName: 'Work',
      );

      expect(result.isRight(), isTrue);
      verifyNever(mockFolderLocalDatasource.cacheFolders(
        accountId: anyNamed('accountId'),
        folders: anyNamed('folders'),
      ));
    });

    test('a cache that cannot be read does not stop the rename', () async {
      when(mockFolderLocalDatasource.getCachedFolders(any))
          .thenThrow(const CacheException(message: 'locked'));
      when(mockRemoteDatasource.renameFolder(
        folderId: anyNamed('folderId'),
        newDisplayName: anyNamed('newDisplayName'),
      )).thenAnswer((_) async => 'projects-id');

      final result = await repository.renameFolder(
        folderId: 'projects-id',
        newDisplayName: 'Work',
      );

      expect((result as Right).value, 'projects-id');
    });
  });

  group('markAsRead', () {
    test('delegates to datasource and returns updated email', () async {
      final updated = EmailModel(
        id: 'email-1',
        subject: 'Test',
        from: const EmailAddressModel(address: 'a@b.com'),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: '',
        body: '',
        bodyType: EmailBodyType.text,
        isRead: true,
        receivedDateTime: DateTime(2026, 6, 1),
        importance: EmailImportance.normal,
      );
      when(mockRemoteDatasource.updateEmailReadStatus(
        id: anyNamed('id'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async => updated);

      final result = await repository.markAsRead(id: 'email-1', isRead: true);

      expect(result.isRight(), isTrue);
      expect((result as Right).value.isRead, isTrue);
    });
  });

  group('getCachedEmails', () {
    test('returns Right(emails) from local datasource', () async {
      when(mockLocalDatasource.getCachedEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
      )).thenAnswer((_) async => [tEmailModel]);

      final result = await repository.getCachedEmails(
        accountId: 'account-1',
        folderId: '__DEFAULT__',
      );

      expect(result.isRight(), isTrue);
      final emails = (result as Right).value as List<Email>;
      expect(emails.first.id, 'email-1');
    });

    test('returns Right([]) when cache is empty', () async {
      when(mockLocalDatasource.getCachedEmails(
        accountId: anyNamed('accountId'),
        folderId: anyNamed('folderId'),
      )).thenAnswer((_) async => []);

      final result = await repository.getCachedEmails(
        accountId: 'account-1',
        folderId: '__DEFAULT__',
      );

      expect(result.isRight(), isTrue);
      expect((result as Right).value, isEmpty);
    });
  });

  group('clearCacheForAccount', () {
    test('delegates to local datasource', () async {
      when(mockLocalDatasource.clearCacheForAccount(any))
          .thenAnswer((_) async {});

      final result = await repository.clearCacheForAccount('account-1');

      expect(result.isRight(), isTrue);
      verify(mockLocalDatasource.clearCacheForAccount('account-1')).called(1);
    });
  });

  group('markAsRead', () {
    test('an uncached message still records the change locally', () async {
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => null);
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockRemoteDatasource.updateEmailReadStatus(
        id: anyNamed('id'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async => tEmailModel);

      final result = await repository.markAsRead(id: 'email-1', isRead: true);

      expect(result.isRight(), isTrue);
      verify(mockLocalDatasource.updateEmailReadStatusInCache(
        accountId: 'account-1',
        emailId: 'email-1',
        isRead: true,
      )).called(1);
    });

    test('reads the cached copy, updates it, and enqueues an outbox op '
        'instead of hitting the network', () async {
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => tEmailModel); // cached, isRead: false
      when(mockLocalDatasource.updateEmailReadStatusInCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      final result = await repository.markAsRead(id: 'email-1', isRead: true);

      expect(result.isRight(), isTrue);
      expect((result as Right).value.isRead, isTrue);
      verifyNever(mockRemoteDatasource.updateEmailReadStatus(
        id: anyNamed('id'),
        isRead: anyNamed('isRead'),
      ));
      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        opType: PendingOperationType.markRead,
        payload: anyNamed('payload'),
      )).called(1);
      verify(mockLocalDatasource.updateEmailReadStatusInCache(
        accountId: 'account-1',
        emailId: 'email-1',
        isRead: true,
      )).called(1);
    });

    test('still succeeds while offline', () async {
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => tEmailModel);
      when(mockLocalDatasource.updateEmailReadStatusInCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.markAsRead(id: 'email-1', isRead: true);

      expect(result.isRight(), isTrue);
      expect((result as Right).value.isRead, isTrue);
    });

    test('falls back to the network when the email is not cached', () async {
      when(mockLocalDatasource.getCachedEmailById(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => null);
      when(mockRemoteDatasource.updateEmailReadStatus(
        id: anyNamed('id'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async => tEmailModel);
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      final result = await repository.markAsRead(id: 'email-1', isRead: true);

      expect(result.isRight(), isTrue);
      verify(mockRemoteDatasource.updateEmailReadStatus(
        id: 'email-1',
        isRead: true,
      )).called(1);
      verifyNever(mockPendingOperations.enqueue(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        opType: anyNamed('opType'),
        payload: anyNamed('payload'),
      ));
    });

    test('does not touch cache when no active account', () async {
      when(mockRemoteDatasource.updateEmailReadStatus(
        id: anyNamed('id'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async => tEmailModel);

      await repository.markAsRead(id: 'email-1', isRead: true);

      verifyNever(mockLocalDatasource.updateEmailReadStatusInCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        isRead: anyNamed('isRead'),
      ));
    });

    // A notification action can target an account other than whichever is
    // active in the foreground UI (or none, if nothing is foregrounded at
    // all) — accountId must be honored over activeAccount when given.
    test('targets the given accountId, not the active account', () async {
      const otherAccount = MicrosoftAccount(
        id: 'account-2',
        displayName: 'Other',
        emailAddress: 'other@example.com',
        tenantId: 'common',
      );
      final otherRemoteDatasource = MockEmailRemoteDatasource();
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockAccountManager.accounts).thenReturn([tAccount, otherAccount]);
      when(mockAccountManager.buildEmailDatasourceForAccount(otherAccount))
          .thenReturn(otherRemoteDatasource);
      when(mockLocalDatasource.getCachedEmailById(
        accountId: 'account-2',
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async => tEmailModel);
      when(mockLocalDatasource.updateEmailReadStatusInCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        isRead: anyNamed('isRead'),
      )).thenAnswer((_) async {});

      final result = await repository.markAsRead(
        id: 'email-1',
        isRead: true,
        accountId: 'account-2',
      );

      expect(result.isRight(), isTrue);
      verify(mockPendingOperations.enqueue(
        accountId: 'account-2',
        emailId: 'email-1',
        opType: PendingOperationType.markRead,
        payload: anyNamed('payload'),
      )).called(1);
      verify(mockLocalDatasource.updateEmailReadStatusInCache(
        accountId: 'account-2',
        emailId: 'email-1',
        isRead: true,
      )).called(1);
    });
  });

  group('deleteEmail', () {
    test('removes email from cache and enqueues an outbox op instead of '
        'hitting the network', () async {
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      final result = await repository.deleteEmail('email-1');

      expect(result.isRight(), isTrue);
      verifyNever(mockRemoteDatasource.deleteEmail(any));
      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: anyNamed('payload'),
      )).called(1);
      verify(mockLocalDatasource.deleteEmailFromCache(
        accountId: 'account-1',
        emailId: 'email-1',
      )).called(1);
    });

    // Regression: the outbox path enqueues + updates the cache only — no
    // network call — so it must not be gated behind the same "are we
    // online" check that protects real network calls from a long connect
    // timeout. That check briefly leaked onto this path and made every
    // offline delete/move/junk/mark-read fail immediately instead of
    // queuing.
    test('still succeeds while offline', () async {
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.deleteEmail('email-1');

      expect(result.isRight(), isTrue);
      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: anyNamed('payload'),
      )).called(1);
    });

    test('does not touch cache when no active account', () async {
      when(mockRemoteDatasource.deleteEmail(any)).thenAnswer((_) async => null);

      final result = await repository.deleteEmail('email-1');

      expect(result.isRight(), isTrue);
      verifyNever(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      ));
    });

    // Same shape as markAsRead's equivalent test above.
    test('targets the given accountId, not the active account', () async {
      const otherAccount = MicrosoftAccount(
        id: 'account-2',
        displayName: 'Other',
        emailAddress: 'other@example.com',
        tenantId: 'common',
      );
      final otherRemoteDatasource = MockEmailRemoteDatasource();
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockAccountManager.accounts).thenReturn([tAccount, otherAccount]);
      when(mockAccountManager.buildEmailDatasourceForAccount(otherAccount))
          .thenReturn(otherRemoteDatasource);
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result =
          await repository.deleteEmail('email-1', accountId: 'account-2');

      expect(result.isRight(), isTrue);
      verifyNever(mockRemoteDatasource.deleteEmail(any));
      verify(mockPendingOperations.enqueue(
        accountId: 'account-2',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: anyNamed('payload'),
      )).called(1);
      verify(mockLocalDatasource.deleteEmailFromCache(
        accountId: 'account-2',
        emailId: 'email-1',
      )).called(1);
    });
  });

  // A slip of the delete key is undone from the trash, so the message has to
  // be there when the user opens it — not after the drain and a listing catch
  // up, which is what dropping the row used to mean.
  group('deleteEmail re-files into the trash', () {
    const trashId = 'AQMk-deleted-items';
    const deletedItems = EmailFolder(
      id: trashId,
      displayName: 'Deleted Items',
      totalItemCount: 0,
      unreadItemCount: 0,
    );
    const inbox = EmailFolder(
      id: 'inbox-id',
      displayName: 'Inbox',
      totalItemCount: 0,
      unreadItemCount: 0,
    );

    setUp(() {
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockAccountManager.accounts).thenReturn([tAccount]);
      when(mockLocalDatasource.renameCachedEmailId(
        accountId: anyNamed('accountId'),
        oldEmailId: anyNamed('oldEmailId'),
        newEmailId: anyNamed('newEmailId'),
        newFolderId: anyNamed('newFolderId'),
      )).thenAnswer((_) async {});
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});
      when(mockFolderLocalDatasource.getCachedFolders('account-1'))
          .thenAnswer((_) async => [inbox, deletedItems]);
    });

    void cachedIn(Set<String> folders) {
      when(mockLocalDatasource.getCachedFolderIdsOf(
        accountId: 'account-1',
        emailId: 'email-1',
      )).thenAnswer((_) async => folders);
    }

    test('re-files the cached row and queues the trash as its destination',
        () async {
      cachedIn({'inbox-id'});

      final result = await repository.deleteEmail('email-1');

      expect(result, isA<Right>(), reason: '$result');
      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: jsonEncode({'destinationFolderId': trashId}),
      )).called(1);
      verify(mockLocalDatasource.renameCachedEmailId(
        accountId: 'account-1',
        oldEmailId: 'email-1',
        newEmailId: 'email-1',
        newFolderId: trashId,
      )).called(1);
      verifyNever(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      ));
      // Tombstoned everywhere but the trash, or Gmail — which keeps the id —
      // would drop it from the trash's own listing.
      expect(
        recentMutations.recentRemovals('account-1'),
        {'email-1': trashId},
      );
    });

    test("prefers Gmail's TRASH label over a user label called Trash",
        () async {
      when(mockFolderLocalDatasource.getCachedFolders('account-1'))
          .thenAnswer((_) async => const [
                EmailFolder(
                  id: 'Label_1',
                  displayName: 'Trash',
                  totalItemCount: 0,
                  unreadItemCount: 0,
                ),
                EmailFolder(
                  id: 'TRASH',
                  displayName: 'Trash',
                  totalItemCount: 0,
                  unreadItemCount: 0,
                ),
              ]);
      cachedIn({'INBOX'});

      await repository.deleteEmail('email-1');

      verify(mockLocalDatasource.renameCachedEmailId(
        accountId: 'account-1',
        oldEmailId: 'email-1',
        newEmailId: 'email-1',
        newFolderId: 'TRASH',
      )).called(1);
    });

    test('drops the row when deleting from the trash itself', () async {
      cachedIn({trashId});

      await repository.deleteEmail('email-1');

      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        opType: PendingOperationType.delete,
        payload: '{}',
      )).called(1);
      verify(mockLocalDatasource.deleteEmailFromCache(
        accountId: 'account-1',
        emailId: 'email-1',
      )).called(1);
      verifyNever(mockLocalDatasource.renameCachedEmailId(
        accountId: anyNamed('accountId'),
        oldEmailId: anyNamed('oldEmailId'),
        newEmailId: anyNamed('newEmailId'),
        newFolderId: anyNamed('newFolderId'),
      ));
    });

    // A Trash listing caches the threads it expands under Trash too, so an
    // Inbox message whose reply was deleted has a row there as well.
    test('re-files a message whose thread also has a row under the trash',
        () async {
      cachedIn({'inbox-id', trashId});

      await repository.deleteEmail('email-1');

      verify(mockLocalDatasource.renameCachedEmailId(
        accountId: 'account-1',
        oldEmailId: 'email-1',
        newEmailId: 'email-1',
        newFolderId: trashId,
      )).called(1);
    });

    // Graph's root folders carry the mailbox root's id as their parent, which
    // is not itself a cached folder.
    test('on Microsoft, picks Deleted Items over a user folder called Trash',
        () async {
      when(mockFolderLocalDatasource.getCachedFolders('account-1'))
          .thenAnswer((_) async => const [
                EmailFolder(
                  id: 'user-trash',
                  displayName: 'Trash',
                  totalItemCount: 0,
                  unreadItemCount: 0,
                  parentFolderId: 'msgfolderroot',
                ),
                EmailFolder(
                  id: trashId,
                  displayName: 'Deleted Items',
                  totalItemCount: 0,
                  unreadItemCount: 0,
                  parentFolderId: 'msgfolderroot',
                ),
              ]);
      cachedIn({'inbox-id'});

      await repository.deleteEmail('email-1');

      verify(mockLocalDatasource.renameCachedEmailId(
        accountId: 'account-1',
        oldEmailId: 'email-1',
        newEmailId: 'email-1',
        newFolderId: trashId,
      )).called(1);
    });

    test('drops the row when no cached folder is recognisably the trash',
        () async {
      when(mockFolderLocalDatasource.getCachedFolders('account-1'))
          .thenAnswer((_) async => [inbox]);
      cachedIn({'inbox-id'});

      await repository.deleteEmail('email-1');

      verify(mockLocalDatasource.deleteEmailFromCache(
        accountId: 'account-1',
        emailId: 'email-1',
      )).called(1);
      expect(recentMutations.recentRemovals('account-1'), {'email-1': null});
    });
  });

  group('createServerDraft', () {
    test('returns Right(draftId) on datasource success', () async {
      when(mockRemoteDatasource.createServerDraft(
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        subject: anyNamed('subject'),
        body: anyNamed('body'),
      )).thenAnswer((_) async => 'draft-id-123');

      final result = await repository.createServerDraft(
        toAddresses: ['to@example.com'],
        subject: 'Draft',
        body: 'Body',
      );

      expect(result.getOrElse((_) => ''), equals('draft-id-123'));
      verify(mockRemoteDatasource.createServerDraft(
        toAddresses: ['to@example.com'],
        ccAddresses: [],
        subject: 'Draft',
        body: 'Body',
      )).called(1);
    });

    test('returns Left(ServerFailure) on ServerException', () async {
      when(mockRemoteDatasource.createServerDraft(
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        subject: anyNamed('subject'),
        body: anyNamed('body'),
      )).thenThrow(const ServerException(message: 'Server error'));

      final result = await repository.createServerDraft(
        toAddresses: ['to@example.com'],
        subject: 'Draft',
        body: 'Body',
      );

      expect(result.isLeft(), isTrue);
      expect(result.fold((f) => f, (_) => null), isA<ServerFailure>());
    });
  });

  group('updateServerDraft', () {
    test('returns Right(draftId) on datasource success', () async {
      when(mockRemoteDatasource.updateServerDraft(
        draftId: anyNamed('draftId'),
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        subject: anyNamed('subject'),
        body: anyNamed('body'),
      )).thenAnswer((_) async => 'draft-id-123');

      final result = await repository.updateServerDraft(
        draftId: 'draft-id-123',
        toAddresses: ['to@example.com'],
        subject: 'Draft',
        body: 'Body',
      );

      expect(result.getOrElse((_) => ''), equals('draft-id-123'));
    });

    test('returns Left(NetworkFailure) on NetworkException', () async {
      when(mockRemoteDatasource.updateServerDraft(
        draftId: anyNamed('draftId'),
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        subject: anyNamed('subject'),
        body: anyNamed('body'),
      )).thenThrow(const NetworkException(message: 'No connection'));

      final result = await repository.updateServerDraft(
        draftId: 'draft-id-123',
        toAddresses: ['to@example.com'],
        subject: 'Draft',
        body: 'Body',
      );

      expect(result.isLeft(), isTrue);
      expect(result.fold((f) => f, (_) => null), isA<NetworkFailure>());
    });
  });

  group('deleteServerDraft', () {
    test('returns Right(unit) on datasource success', () async {
      when(mockRemoteDatasource.deleteServerDraft(
        draftId: anyNamed('draftId'),
      )).thenAnswer((_) async {});

      final result = await repository.deleteServerDraft(draftId: 'draft-id-123');

      expect(result.isRight(), isTrue);
      verify(mockRemoteDatasource.deleteServerDraft(draftId: 'draft-id-123'))
          .called(1);
    });

    test('returns Left(ServerFailure) on ServerException', () async {
      when(mockRemoteDatasource.deleteServerDraft(
        draftId: anyNamed('draftId'),
      )).thenThrow(const ServerException(message: 'Not found'));

      final result =
          await repository.deleteServerDraft(draftId: 'draft-id-123');

      expect(result.isLeft(), isTrue);
      expect(result.fold((f) => f, (_) => null), isA<ServerFailure>());
    });
  });

  group('moveEmail', () {
    // Regression: the row used to be deleted here, which left the drain's
    // re-file into the destination nothing to rename — so the destination
    // folder showed its stale cache, without the message, until a refresh.
    test('re-files the cached row into the destination and enqueues an outbox '
        'op instead of hitting the network', () async {
      when(mockLocalDatasource.renameCachedEmailId(
        accountId: anyNamed('accountId'),
        oldEmailId: anyNamed('oldEmailId'),
        newEmailId: anyNamed('newEmailId'),
        newFolderId: anyNamed('newFolderId'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);

      final result = await repository.moveEmail('email-1', 'folder-2');

      expect(result.isRight(), isTrue);
      verifyNever(mockRemoteDatasource.moveEmail(any, any));
      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        opType: PendingOperationType.move,
        payload: anyNamed('payload'),
      )).called(1);
      verify(mockLocalDatasource.renameCachedEmailId(
        accountId: 'account-1',
        oldEmailId: 'email-1',
        newEmailId: 'email-1',
        newFolderId: 'folder-2',
      )).called(1);
      verifyNever(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        evictInlineAttachments: anyNamed('evictInlineAttachments'),
      ));
      // Tombstoned everywhere but the folder it went to.
      expect(
        recentMutations.recentRemovals('account-1'),
        {'email-1': 'folder-2'},
      );
    });

    test('still succeeds while offline', () async {
      when(mockLocalDatasource.renameCachedEmailId(
        accountId: anyNamed('accountId'),
        oldEmailId: anyNamed('oldEmailId'),
        newEmailId: anyNamed('newEmailId'),
        newFolderId: anyNamed('newFolderId'),
      )).thenAnswer((_) async {});
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.moveEmail('email-1', 'folder-2');

      expect(result.isRight(), isTrue);
      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        opType: PendingOperationType.move,
        payload: anyNamed('payload'),
      )).called(1);
    });

    test('does not touch cache when no active account', () async {
      when(mockRemoteDatasource.moveEmail(any, any))
          .thenAnswer((_) async => 'new-id');

      final result = await repository.moveEmail('email-1', 'folder-2');

      expect(result.isRight(), isTrue);
      verifyNever(mockLocalDatasource.renameCachedEmailId(
        accountId: anyNamed('accountId'),
        oldEmailId: anyNamed('oldEmailId'),
        newEmailId: anyNamed('newEmailId'),
        newFolderId: anyNamed('newFolderId'),
      ));
    });
  });

  // ---------------------------------------------------------------------------
  // forwardEmail — ccAddresses plumbing
  // ---------------------------------------------------------------------------

  group('forwardEmail', () {
    test('passes ccAddresses to datasource', () async {
      when(mockRemoteDatasource.forwardEmail(
        messageId: anyNamed('messageId'),
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        comment: anyNamed('comment'),
        excludedAttachments: anyNamed('excludedAttachments'),
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).thenAnswer((_) async {});

      await repository.forwardEmail(
        messageId: 'msg1',
        toAddresses: ['to@example.com'],
        ccAddresses: ['cc@example.com'],
        comment: 'FYI',
      );

      verify(mockRemoteDatasource.forwardEmail(
        messageId: 'msg1',
        toAddresses: ['to@example.com'],
        ccAddresses: ['cc@example.com'],
        comment: 'FYI',
        excludedAttachments: anyNamed('excludedAttachments'),
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).called(1);
    });

    test('passes empty ccAddresses when no Cc specified', () async {
      when(mockRemoteDatasource.forwardEmail(
        messageId: anyNamed('messageId'),
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        comment: anyNamed('comment'),
        excludedAttachments: anyNamed('excludedAttachments'),
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).thenAnswer((_) async {});

      await repository.forwardEmail(
        messageId: 'msg1',
        toAddresses: ['to@example.com'],
        comment: 'FYI',
      );

      verify(mockRemoteDatasource.forwardEmail(
        messageId: 'msg1',
        toAddresses: ['to@example.com'],
        ccAddresses: [],
        comment: 'FYI',
        excludedAttachments: anyNamed('excludedAttachments'),
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).called(1);
    });

    test('returns Right(unit) on success', () async {
      when(mockRemoteDatasource.forwardEmail(
        messageId: anyNamed('messageId'),
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        comment: anyNamed('comment'),
        excludedAttachments: anyNamed('excludedAttachments'),
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).thenAnswer((_) async {});

      final result = await repository.forwardEmail(
        messageId: 'msg1',
        toAddresses: ['to@example.com'],
        ccAddresses: ['cc@example.com'],
        comment: 'FYI',
      );

      expect(result.isRight(), isTrue);
    });
  });

  // ---------------------------------------------------------------------------
  // replyToEmail — recipient plumbing
  // ---------------------------------------------------------------------------

  group('replyToEmail', () {
    test('passes toAddresses and ccAddresses to datasource on plain reply', () async {
      when(mockRemoteDatasource.replyToEmail(
        messageId: anyNamed('messageId'),
        comment: anyNamed('comment'),
        replyAll: anyNamed('replyAll'),
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).thenAnswer((_) async {});

      await repository.replyToEmail(
        messageId: 'msg1',
        comment: 'Thanks',
        replyAll: false,
        toAddresses: ['sender@example.com'],
        ccAddresses: ['cc@example.com'],
      );

      verify(mockRemoteDatasource.replyToEmail(
        messageId: 'msg1',
        comment: 'Thanks',
        replyAll: false,
        toAddresses: ['sender@example.com'],
        ccAddresses: ['cc@example.com'],
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).called(1);
    });

    test('passes replyAll=true when replying to all', () async {
      when(mockRemoteDatasource.replyToEmail(
        messageId: anyNamed('messageId'),
        comment: anyNamed('comment'),
        replyAll: anyNamed('replyAll'),
        toAddresses: anyNamed('toAddresses'),
        ccAddresses: anyNamed('ccAddresses'),
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).thenAnswer((_) async {});

      await repository.replyToEmail(
        messageId: 'msg1',
        comment: 'Thanks',
        replyAll: true,
        toAddresses: ['a@example.com', 'b@example.com'],
        ccAddresses: ['cc1@example.com', 'cc2@example.com'],
      );

      verify(mockRemoteDatasource.replyToEmail(
        messageId: 'msg1',
        comment: 'Thanks',
        replyAll: true,
        toAddresses: ['a@example.com', 'b@example.com'],
        ccAddresses: ['cc1@example.com', 'cc2@example.com'],
        bodyType: anyNamed('bodyType'),
        newAttachments: anyNamed('newAttachments'),
      )).called(1);
    });
  });

  group('reportPhishing', () {
    const tMicrosoft = MicrosoftAccount(
      id: 'ms-1',
      displayName: 'Work',
      emailAddress: 'me@contoso.com',
      tenantId: 'common',
    );

    test('on a provider with no report channel it is reportJunk under another '
        'name — nothing is asked for, nothing is submitted', () async {
      // MockEmailRemoteDatasource is not a PhishingReportDatasource.
      when(mockAccountManager.activeAccount).thenReturn(tAccount);
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.reportPhishing('email-1');

      expect(result.isRight(), isTrue);
      verifyNever(mockAccountManager.hasThreatSubmissionAccess(any));
      verify(mockPendingOperations.enqueue(
        accountId: 'account-1',
        emailId: 'email-1',
        folderId: anyNamed('folderId'),
        opType: PendingOperationType.junk,
        payload: anyNamed('payload'),
      )).called(1);
    });

    const tNightware = MicrosoftAccount(
      id: 'nw-1',
      displayName: 'Server',
      emailAddress: 'me@example.com',
      tenantId: MicrosoftAccount.nightmailServerTenantId,
      server: GraphEndpoints(
        graphBaseUrl: 'https://mail.example.com/graph/v1.0',
        graphBetaBaseUrl: 'https://mail.example.com/graph/beta',
        authorizationEndpoint: 'https://mail.example.com/oauth2/authorize',
        tokenEndpoint: 'https://mail.example.com/oauth2/token',
        clientId: 'nightmail',
        scopes: ['openid'],
        serverUrl: 'https://mail.example.com',
      ),
    );

    test('a NightMail Server account submits the report to its server without '
        'asking for any scope, then files it as junk', () async {
      final ds = _FakePhishingCapableDatasource();
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(tNightware);
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.reportPhishing('email-1');

      expect(result.isRight(), isTrue);
      expect(ds.submitted, ['email-1']);
      verifyNever(mockAccountManager.hasThreatSubmissionAccess(any));
      verify(mockPendingOperations.enqueue(
        accountId: 'nw-1',
        emailId: 'email-1',
        folderId: anyNamed('folderId'),
        opType: PendingOperationType.junk,
        payload: anyNamed('payload'),
      )).called(1);
    });

    test('a NightMail Server too old to take reports (501) still gets the '
        'junk move', () async {
      final ds = _FakePhishingCapableDatasource()
        ..submitError = const ServerException(
            message: 'notImplemented', statusCode: 501);
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(tNightware);
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.reportPhishing('email-1');

      expect(result.isRight(), isTrue);
      verify(mockPendingOperations.enqueue(
        accountId: 'nw-1',
        emailId: 'email-1',
        folderId: anyNamed('folderId'),
        opType: PendingOperationType.junk,
        payload: anyNamed('payload'),
      )).called(1);
    });

    test('any other refusal from a NightMail Server leaves the message where '
        'it is', () async {
      final ds = _FakePhishingCapableDatasource()
        ..submitError =
            const ServerException(message: 'Forbidden', statusCode: 403);
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(tNightware);

      final result = await repository.reportPhishing('email-1');

      expect(result.getLeft().toNullable(), isA<ServerFailure>());
      verifyNever(mockPendingOperations.enqueue(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        folderId: anyNamed('folderId'),
        opType: anyNamed('opType'),
        payload: anyNamed('payload'),
      ));
    });

    test('submits to the provider first, then files as junk through the outbox',
        () async {
      final ds = _FakePhishingCapableDatasource();
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(tMicrosoft);
      when(mockAccountManager.hasThreatSubmissionAccess('ms-1'))
          .thenAnswer((_) async => true);
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.reportPhishing('email-1');

      expect(result.isRight(), isTrue);
      expect(ds.submitted, ['email-1']);
      // The move itself is the junk path: queued, cache row dropped, drained.
      verify(mockPendingOperations.enqueue(
        accountId: 'ms-1',
        emailId: 'email-1',
        folderId: anyNamed('folderId'),
        opType: PendingOperationType.junk,
        payload: anyNamed('payload'),
      )).called(1);
      verify(mockLocalDatasource.deleteEmailFromCache(
        accountId: 'ms-1',
        emailId: 'email-1',
      )).called(1);
      verify(mockOutboxDrainService.drainForAccount('ms-1')).called(1);
    });

    test('answers PhishingReportAccessNotGranted — and touches nothing — when '
        'the account has never been asked for the scope', () async {
      final ds = _FakePhishingCapableDatasource();
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(tMicrosoft);
      when(mockAccountManager.hasThreatSubmissionAccess('ms-1'))
          .thenAnswer((_) async => false);

      final result = await repository.reportPhishing('email-1');

      final failure = result.getLeft().toNullable();
      expect(failure, isA<PhishingReportAccessNotGranted>());
      expect((failure as PhishingReportAccessNotGranted).accountId, 'ms-1');
      expect(failure.accountEmail, 'me@contoso.com');
      expect(ds.submitted, isEmpty);
      verifyNever(mockPendingOperations.enqueue(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        folderId: anyNamed('folderId'),
        opType: anyNamed('opType'),
        payload: anyNamed('payload'),
      ));
      verifyNever(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      ));
    });

    test('a submission the provider refuses leaves the message where it is',
        () async {
      final ds = _FakePhishingCapableDatasource()
        ..submitError = const ServerException(
            message: 'Insufficient privileges', statusCode: 403);
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(tMicrosoft);
      when(mockAccountManager.hasThreatSubmissionAccess('ms-1'))
          .thenAnswer((_) async => true);

      final result = await repository.reportPhishing('email-1');

      expect(
        result.getLeft().toNullable(),
        isA<ServerFailure>().having((f) => f.statusCode, 'statusCode', 403),
      );
      verifyNever(mockPendingOperations.enqueue(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        folderId: anyNamed('folderId'),
        opType: anyNamed('opType'),
        payload: anyNamed('payload'),
      ));
    });

    test('with a Phishing Inbox set, mails the original there as an .eml and '
        'files it as junk — Microsoft is never asked or told', () async {
      final ds = _FakePhishingCapableDatasource();
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(
          tMicrosoft.copyWith(phishingInbox: ' security@contoso.com '));
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.reportPhishing('email-1');

      expect(result.isRight(), isTrue);
      expect(ds.submitted, isEmpty);
      verifyNever(mockAccountManager.hasThreatSubmissionAccess(any));
      expect(ds.sent, hasLength(1));
      expect(ds.sent.single.to, ['security@contoso.com']);
      final attachment = ds.sent.single.attachments.single;
      expect(attachment.mimeType, 'message/rfc822');
      expect(attachment.name, endsWith('.eml'));
      expect(String.fromCharCodes(attachment.bytes), contains('raw email-1'));
      verify(mockPendingOperations.enqueue(
        accountId: 'ms-1',
        emailId: 'email-1',
        folderId: anyNamed('folderId'),
        opType: PendingOperationType.junk,
        payload: anyNamed('payload'),
      )).called(1);
    });

    test('with a Phishing Inbox set on a Gmail/IMAP account, the report is '
        'mailed too, not just filed', () async {
      final ds = _FakePhishingCapableDatasource();
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(const GmailAccount(
        id: 'gmail-1',
        displayName: 'Personal',
        emailAddress: 'me@gmail.com',
        phishingInbox: 'abuse@example.com',
      ));
      when(mockLocalDatasource.deleteEmailFromCache(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
      )).thenAnswer((_) async {});

      final result = await repository.reportPhishing('email-1');

      expect(result.isRight(), isTrue);
      expect(ds.sent.single.to, ['abuse@example.com']);
    });

    test('a report mail that fails to send leaves the message where it is',
        () async {
      final ds = _FakePhishingCapableDatasource()
        ..sendError = const ServerException(message: 'Rejected', statusCode: 550);
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(
          tMicrosoft.copyWith(phishingInbox: 'security@contoso.com'));

      final result = await repository.reportPhishing('email-1');

      expect(result.getLeft().toNullable(), isA<ServerFailure>());
      verifyNever(mockPendingOperations.enqueue(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        folderId: anyNamed('folderId'),
        opType: anyNamed('opType'),
        payload: anyNamed('payload'),
      ));
    });

    test('offline, the report is a failure to show rather than a mutation to '
        'queue — unlike junk, which works offline', () async {
      final ds = _FakePhishingCapableDatasource();
      when(mockAccountManager.emailDatasource).thenReturn(ds);
      when(mockAccountManager.activeAccount).thenReturn(tMicrosoft);
      when(mockAccountManager.hasThreatSubmissionAccess('ms-1'))
          .thenAnswer((_) async => true);
      when(mockConnectivityService.isOnline).thenAnswer((_) async => false);

      final result = await repository.reportPhishing('email-1');

      expect(result.getLeft().toNullable(), isA<NetworkFailure>());
      expect(ds.submitted, isEmpty);
      verifyNever(mockPendingOperations.enqueue(
        accountId: anyNamed('accountId'),
        emailId: anyNamed('emailId'),
        folderId: anyNamed('folderId'),
        opType: anyNamed('opType'),
        payload: anyNamed('payload'),
      ));
    });
  });
}
