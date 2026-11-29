import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/email_address.dart';
import 'package:nightmail/domain/usecases/cache_emails.dart';
import 'package:nightmail/domain/usecases/forget_cached_emails.dart';
import 'package:nightmail/domain/usecases/classify_emails.dart';
import 'package:nightmail/domain/usecases/delete_email.dart';
import 'package:nightmail/domain/usecases/empty_folder.dart';
import 'package:nightmail/domain/usecases/get_cached_emails.dart';
import 'package:nightmail/domain/usecases/get_conversation_thread.dart';
import 'package:nightmail/domain/usecases/get_email.dart';
import 'package:nightmail/domain/usecases/get_emails.dart';
import 'package:nightmail/domain/usecases/get_folder_coverage.dart';
import 'package:nightmail/domain/entities/folder_listing.dart';
import 'package:nightmail/domain/usecases/mark_email_as_read.dart';
import 'package:nightmail/domain/usecases/move_email.dart';
import 'package:nightmail/domain/usecases/not_junk.dart';
import 'package:nightmail/domain/usecases/remove_conversation_from_folder.dart';
import 'package:nightmail/domain/usecases/record_known_senders.dart';
import 'package:nightmail/domain/usecases/report_junk.dart';
import 'package:nightmail/domain/usecases/report_phishing.dart';
import 'package:nightmail/domain/usecases/search_emails.dart';
import 'package:nightmail/domain/usecases/train_spam_filter.dart';
import 'package:nightmail/data/datasources/remote/email_remote_datasource.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/infrastructure/accounts/account_manager.dart';
import 'package:nightmail/infrastructure/sync/body_prefetch_service.dart';
import 'package:nightmail/infrastructure/sync/outbox_drain_service.dart';
import 'package:nightmail/infrastructure/sync/spam_db_sync_service.dart';
import 'package:nightmail/presentation/blocs/email_list/email_list_bloc.dart';
import 'package:nightmail/presentation/blocs/email_list/email_list_event.dart';
import 'package:nightmail/presentation/blocs/email_list/email_list_state.dart';

import 'email_list_bloc_test.mocks.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

const _addr = EmailAddress(address: 'a@b.com', name: 'A');

/// EmailListBloc's own first-page size.
const _pageSize = 25;

Email _email(
  String id, {
  String? conversationId,
  bool isRead = true,
  String? parentFolderId,
  List<String> folderIds = const [],
  DateTime? receivedDateTime,
  String body = '',
}) =>
    Email(
      id: id,
      subject: 'Subject $id',
      from: _addr,
      toRecipients: const [],
      ccRecipients: const [],
      bodyPreview: '',
      body: body,
      bodyType: EmailBodyType.text,
      isRead: isRead,
      receivedDateTime: receivedDateTime ?? DateTime(2026),
      importance: EmailImportance.normal,
      conversationId: conversationId,
      parentFolderId: parentFolderId,
      folderIds: folderIds,
    );

// Fake AccountManager. Reports no active account by default, which keeps the
// BLoC from attempting cache writes or spam classification; tests that need the
// cache paths (a repaint reads it) set [account].
class _FakeAccountManager extends Fake implements AccountManager {
  Account? account;

  /// What the body warm fetches through. Left null, the getter throws the
  /// StateError the real manager throws with no active account.
  EmailRemoteDatasource? datasource;

  @override
  Account? get activeAccount => account;

  @override
  EmailRemoteDatasource get emailDatasource =>
      datasource ?? (throw StateError('No active account'));
}

class _FakeRemote extends Fake implements EmailRemoteDatasource {}

/// Records what the bloc asks to be warmed, without fetching anything.
class _RecordingBodyPrefetch extends Fake implements BodyPrefetchService {
  final List<({String accountId, List<Email> emails})> calls = [];

  @override
  Future<void> prefetchBodies({
    required String accountId,
    required EmailRemoteDatasource datasource,
    required List<Email> emails,
  }) async {
    calls.add((accountId: accountId, emails: emails));
  }
}

const _account = MicrosoftAccount(
  id: 'account-1',
  displayName: 'Test',
  emailAddress: 'test@example.com',
  tenantId: 'common',
);

/// The account switched *to* in the account-switch tests.
const _otherAccount = MicrosoftAccount(
  id: 'account-2',
  displayName: 'Other',
  emailAddress: 'other@example.com',
  tenantId: 'common',
);

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

@GenerateMocks([
  GetEmails,
  GetCachedEmails,
  CacheEmails,
  GetFolderCoverage,
  ForgetCachedEmails,
  MarkEmailAsRead,
  MoveEmail,
  RemoveConversationFromFolder,
  ReportJunk,
  ReportPhishing,
  NotJunk,
  DeleteEmail,
  EmptyFolder,
  RecordKnownSenders,
  ClassifyEmails,
  TrainSpamFilter,
  SearchEmails,
  GetEmail,
  GetConversationThread,
  SpamDbSyncService,
  OutboxDrainService,
])
void main() {
  late EmailListBloc bloc;
  late MockGetEmails mockGetEmails;
  late MockGetCachedEmails mockGetCachedEmails;
  late MockMoveEmail mockMoveEmail;
  late MockRemoveConversationFromFolder mockRemoveConversationFromFolder;
  late MockEmptyFolder mockEmptyFolder;
  late MockMarkEmailAsRead mockMarkEmailAsRead;
  late MockDeleteEmail mockDeleteEmail;
  late MockGetEmail mockGetEmail;
  late MockGetConversationThread mockGetConversationThread;
  late MockSearchEmails mockSearchEmails;
  late MockRecordKnownSenders mockRecordKnownSenders;
  late MockCacheEmails mockCacheEmails;
  late MockGetFolderCoverage mockGetFolderCoverage;
  late MockForgetCachedEmails mockForgetCachedEmails;
  late MockReportPhishing mockReportPhishing;
  late _FakeAccountManager fakeAccountManager;
  late _RecordingBodyPrefetch bodyPrefetch;

  setUpAll(() {
    // Mockito needs dummy values for sealed/generic types it can't construct.
    provideDummy<Either<Failure, List<Email>>>(const Right([]));
    provideDummy<Either<Failure, Email>>(Right(_email('dummy')));
    provideDummy<Either<Failure, Unit>>(const Right(unit));
    provideDummy<Set<String>>(<String>{});
    provideDummy<Either<Failure, FolderCoverage>>(
        const Right(FolderCoverage()));
  });

  setUp(() {
    mockGetEmails = MockGetEmails();
    mockGetCachedEmails = MockGetCachedEmails();
    mockMoveEmail = MockMoveEmail();
    mockRemoveConversationFromFolder = MockRemoveConversationFromFolder();
    mockEmptyFolder = MockEmptyFolder();
    mockMarkEmailAsRead = MockMarkEmailAsRead();
    mockDeleteEmail = MockDeleteEmail();
    mockGetEmail = MockGetEmail();
    mockGetConversationThread = MockGetConversationThread();
    mockSearchEmails = MockSearchEmails();
    mockRecordKnownSenders = MockRecordKnownSenders();
    mockCacheEmails = MockCacheEmails();
    mockForgetCachedEmails = MockForgetCachedEmails();
    when(mockForgetCachedEmails(any)).thenAnswer((_) async => const Right(unit));
    mockReportPhishing = MockReportPhishing();
    fakeAccountManager = _FakeAccountManager();
    bodyPrefetch = _RecordingBodyPrefetch();
    when(mockRecordKnownSenders(any)).thenAnswer((_) async => const Right(unit));
    when(mockCacheEmails(any)).thenAnswer((_) async => const Right(unit));
    mockGetFolderCoverage = MockGetFolderCoverage();
    when(mockGetFolderCoverage(any))
        .thenAnswer((_) async => const Right(FolderCoverage()));

    bloc = EmailListBloc(
      getEmails: mockGetEmails,
      getCachedEmails: mockGetCachedEmails,
      getFolderCoverage: mockGetFolderCoverage,
      forgetCachedEmails: mockForgetCachedEmails,
      markEmailAsRead: mockMarkEmailAsRead,
      moveEmail: mockMoveEmail,
      removeConversationFromFolder: mockRemoveConversationFromFolder,
      reportJunk: MockReportJunk(),
      reportPhishing: mockReportPhishing,
      notJunk: MockNotJunk(),
      deleteEmail: mockDeleteEmail,
      emptyFolder: mockEmptyFolder,
      accountManager: fakeAccountManager,
      recordKnownSenders: mockRecordKnownSenders,
      classifyEmails: MockClassifyEmails(),
      trainSpamFilter: MockTrainSpamFilter(),
      searchEmails: mockSearchEmails,
      getEmail: mockGetEmail,
      getConversationThread: mockGetConversationThread,
      spamDbSyncService: MockSpamDbSyncService(),
      outboxDrainService: MockOutboxDrainService(),
      bodyPrefetchService: bodyPrefetch,
    );
  });

  tearDown(() async => bloc.close());

  Future<void> loadEmails(List<Email> emails, {String? folderId}) async {
    when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
    when(mockGetEmails(any)).thenAnswer((_) async => Right(emails));
    bloc.add(EmailListLoadRequested(folderId: folderId));
    await bloc.stream.firstWhere((s) => s is EmailListLoaded);
  }

  // ---------------------------------------------------------------------------
  // EmailListPhishingReported
  // ---------------------------------------------------------------------------

  group('EmailListPhishingReported', () {
    test('takes the rows out at once and reports each id', () async {
      await loadEmails([_email('id1'), _email('id2'), _email('id3')]);
      when(mockReportPhishing(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListPhishingReported(emailIds: ['id1', 'id3']));

      final state = await bloc.stream
          .firstWhere((s) => s is EmailListLoaded) as EmailListLoaded;
      expect(state.emails.map((e) => e.id), ['id2']);

      await pumpEventQueue();
      verify(mockReportPhishing(const ReportPhishingParams(id: 'id1')));
      verify(mockReportPhishing(const ReportPhishingParams(id: 'id3')));
      verifyNever(mockReportPhishing(const ReportPhishingParams(id: 'id2')));
    });

    test(
        'a report that could not be sent puts its row back and says so — '
        'unlike junk, whose failures are retried from the outbox', () async {
      await loadEmails([_email('id1'), _email('id2')]);
      when(mockReportPhishing(const ReportPhishingParams(id: 'id1')))
          .thenAnswer((_) async => const Right(unit));
      when(mockReportPhishing(const ReportPhishingParams(id: 'id2')))
          .thenAnswer((_) async => const Left(
              NetworkFailure(message: 'No network connection')));

      bloc.add(const EmailListPhishingReported(emailIds: ['id1', 'id2']));

      final states = await bloc.stream
          .where((s) => s is EmailListLoaded)
          .cast<EmailListLoaded>()
          .take(2)
          .toList();
      // Optimistically gone...
      expect(states[0].emails, isEmpty);
      // ...then the failed one is back, with the reason attached to the list.
      expect(states[1].emails.map((e) => e.id), ['id2']);
      expect(states[1].actionFailure, isNotNull);
      expect(states[1].actionFailure!.message,
          'Could not report as phishing: No network connection');
    });

    test('the first-run "needs permission" answer is reported like any other',
        () async {
      await loadEmails([_email('id1')]);
      when(mockReportPhishing(any)).thenAnswer((_) async => const Left(
            PhishingReportAccessNotGranted(
              message: 'NightMail needs permission to report phishing',
              accountId: 'account-1',
              accountEmail: 'test@example.com',
            ),
          ));

      bloc.add(const EmailListPhishingReported(emailIds: ['id1']));

      final state = await bloc.stream
          .where((s) => s is EmailListLoaded)
          .cast<EmailListLoaded>()
          .firstWhere((s) => s.actionFailure != null);
      expect(state.emails.map((e) => e.id), ['id1']);
      expect(state.actionFailure!.message, contains('needs permission'));
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListEmailsMoved
  // ---------------------------------------------------------------------------

  group('EmailListEmailsMoved', () {
    test(
        'with conversationId removes all emails sharing that id, '
        'not just the ones listed in emailIds', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a'),
        _email('id2', conversationId: 'conv-a'),
        _email('id3', conversationId: 'conv-a'),
        _email('id4', conversationId: 'conv-b'),
        _email('id5', conversationId: 'conv-b'),
      ]);

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      // Only supply one ID — the other two conv-a emails must also be removed.
      bloc.add(const EmailListEmailsMoved(
        emailIds: ['id1'],
        destinationFolderId: 'folder-x',
        conversationId: 'conv-a',
      ));

      final state = await bloc.stream
          .firstWhere((s) => s is EmailListLoaded) as EmailListLoaded;
      final ids = state.emails.map((e) => e.id).toSet();

      expect(ids, isNot(contains('id1')));
      expect(ids, isNot(contains('id2')));
      expect(ids, isNot(contains('id3')));
      expect(ids, contains('id4'));
      expect(ids, contains('id5'));
    });

    test('without conversationId removes only the specified emailIds', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a'),
        _email('id2', conversationId: 'conv-a'),
        _email('id3', conversationId: 'conv-b'),
      ]);

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['id1'],
        destinationFolderId: 'folder-x',
      ));

      final state = await bloc.stream
          .firstWhere((s) => s is EmailListLoaded) as EmailListLoaded;
      final ids = state.emails.map((e) => e.id).toSet();

      expect(ids, isNot(contains('id1')));
      expect(ids, contains('id2')); // same conversation but not in emailIds
      expect(ids, contains('id3'));
    });

    // Regression: a prior fix incorrectly called _getEmails(filter: conversationId)
    // inside _onEmailsMoved, which cleared and replaced the entire folder cache
    // with only the conversation emails, corrupting subsequent refreshes.
    test('does not call getEmails during move', () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')]);

      clearInteractions(mockGetEmails);
      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['id1'],
        destinationFolderId: 'folder-x',
        conversationId: 'conv-a',
      ));

      await bloc.stream.firstWhere((s) => s is EmailListLoaded);

      verifyNever(mockGetEmails(any));
    });

    // Regression: reply to a message, then file the thread out of the folder.
    // The reply's copy in Sent is surfaced in this folder's listing purely as
    // thread context, and a folder-scoped move deliberately does not relocate
    // it — so nothing sent it through moveEmail, which is what drops a row from
    // the cache. It stayed cached under this folder, and the next repaint from
    // cache brought it back on its own: a reply sitting in the folder its thread
    // had just left. It only went away when a network refresh replaced the
    // folder wholesale, which is exactly the "disappears on the next refresh"
    // half of the report.
    test('forgets the cached rows a folder-scoped move spared', () async {
      await loadEmails([
        // In this folder, and the target of the move.
        _email('original',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
        // The reply's copy in Sent — same thread, listed here as context only.
        _email('reply-in-sent', conversationId: 'conv-a', folderIds: ['SENT']),
      ], folderId: 'INBOX');

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['original', 'reply-in-sent'],
        destinationFolderId: 'folder-x',
        conversationId: 'conv-a',
      ));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);
      await Future.delayed(const Duration(milliseconds: 50));

      // The Sent copy is not relocated on the server...
      final movedIds = verify(mockMoveEmail(captureAny))
          .captured
          .cast<MoveEmailParams>()
          .map((p) => p.id);
      expect(movedIds, ['original']);

      // ...but it does leave this folder's cache, or it comes back alone.
      final forgotten = verify(mockForgetCachedEmails(captureAny))
          .captured
          .cast<ForgetCachedEmailsParams>()
          .expand((p) => p.emailIds);
      expect(forgotten, ['reply-in-sent']);
    });

    test('does not forget anything when nothing was spared', () async {
      await loadEmails([
        _email('id1',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
      ], folderId: 'INBOX');
      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['id1'],
        destinationFolderId: 'folder-x',
        conversationId: 'conv-a',
      ));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);
      await Future.delayed(const Duration(milliseconds: 50));

      verifyNever(mockForgetCachedEmails(any));
    });

    test('calls moveEmail once per id in emailIds', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a'),
        _email('id2', conversationId: 'conv-a'),
        _email('id3', conversationId: 'conv-a'),
      ]);

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['id1', 'id2', 'id3'],
        destinationFolderId: 'folder-x',
        conversationId: 'conv-a',
      ));

      await bloc.stream.firstWhere((s) => s is EmailListLoaded);
      // Allow the awaited Future.wait inside _onEmailsMoved to complete.
      await Future.delayed(const Duration(milliseconds: 50));

      verify(mockMoveEmail(any)).called(3);
    });

    // Returns the ids _onEmailsMoved actually sent to the use case.
    List<String> movedIds() => verify(mockMoveEmail(captureAny))
        .captured
        .cast<MoveEmailParams>()
        .map((p) => p.id)
        .toList();

    // The same rule the delete path applies. On Gmail a move is a relabel, so
    // filing an Inbox thread by sweeping every id in it drops the destination
    // label onto the copies in Sent — and strips whatever labels they already
    // carried, because moveEmail removes every Label_* it finds on the message.
    test('leaves the copies in Sent alone when filing from another folder',
        () async {
      await loadEmails([
        _email('id1',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('id2',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
      ], folderId: 'INBOX');

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['id1', 'sent1', 'id2'],
        destinationFolderId: 'Label_18',
        conversationId: 'conv-a',
      ));

      await bloc.stream.firstWhere((s) => s is EmailListLoaded);
      await Future.delayed(const Duration(milliseconds: 50));

      final moved = movedIds();
      expect(moved, containsAll(['id1', 'id2']));
      expect(moved, isNot(contains('sent1')));
    });

    // The thread's in-folder members are gone, so the conversation no longer
    // belongs in this folder — the Sent rows kept on screen purely as context
    // go with it rather than leaving a stub behind.
    test('still clears the whole thread from view when sparing Sent copies',
        () async {
      await loadEmails([
        _email('id1',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('other',
            conversationId: 'conv-b',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
      ], folderId: 'INBOX');

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['id1', 'sent1'],
        destinationFolderId: 'Label_18',
        conversationId: 'conv-a',
      ));

      final state = await bloc.stream
          .firstWhere((s) => s is EmailListLoaded) as EmailListLoaded;
      final ids = state.emails.map((e) => e.id).toSet();

      expect(ids, isNot(contains('id1')));
      expect(ids, isNot(contains('sent1')));
      expect(ids, contains('other'));
    });

    // A thread on screen purely as other-folder context, on a provider that
    // files a message in exactly one folder: no move would have relocated
    // anything, so neither the server nor the list should be touched — and the
    // user is told nothing, because nothing went wrong.
    test('does nothing when the provider has no thread-level membership',
        () async {
      await loadEmails([
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('sent2', conversationId: 'conv-a', folderIds: ['SENT']),
      ], folderId: 'INBOX');

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));
      when(mockRemoveConversationFromFolder(any)).thenAnswer(
        (_) async => const Left(UnsupportedFailure(message: 'nope')),
      );

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['sent1', 'sent2'],
        destinationFolderId: 'Label_18',
        conversationId: 'conv-a',
      ));

      await Future.delayed(const Duration(milliseconds: 50));

      verifyNever(mockMoveEmail(any));
      final state = bloc.state as EmailListLoaded;
      expect(state.emails.map((e) => e.id), containsAll(['sent1', 'sent2']));
      expect(state.actionFailure, isNull);
    });

    // The Gmail case this whole fallback exists for: the *thread* is listed in
    // the folder while not one of its messages carries it, so the per-message
    // move has nothing to act on. Before the fallback this returned silently
    // and the thread came back on the next listing.
    test(
        'falls back to a thread-level removal when the thread is in the folder '
        'but none of its messages is', () async {
      await loadEmails([
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('filed', conversationId: 'conv-a', folderIds: ['Label_11']),
        _email('other', conversationId: 'conv-b', folderIds: ['INBOX']),
      ], folderId: 'INBOX');

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));
      when(mockRemoveConversationFromFolder(any))
          .thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['sent1', 'filed'],
        destinationFolderId: 'Label_18',
        conversationId: 'conv-a',
      ));

      await Future.delayed(const Duration(milliseconds: 50));

      // Never per message — that is the call that does nothing here.
      verifyNever(mockMoveEmail(any));
      final params = verify(mockRemoveConversationFromFolder(captureAny))
          .captured
          .single as RemoveConversationFromFolderParams;
      expect(params.conversationId, 'conv-a');
      expect(params.folderId, 'INBOX');

      final state = bloc.state as EmailListLoaded;
      expect(state.emails.map((e) => e.id), ['other']);
      expect(state.actionFailure, isNull);
    });

    // The silence is the bug, not just the inaction: a move that could not be
    // performed has to say so.
    test('reports a failed thread-level removal instead of returning silently',
        () async {
      await loadEmails([
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('filed', conversationId: 'conv-a', folderIds: ['Label_11']),
      ], folderId: 'INBOX');

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));
      when(mockRemoveConversationFromFolder(any)).thenAnswer(
        (_) async => const Left(ServerFailure(message: 'boom')),
      );

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['sent1', 'filed'],
        destinationFolderId: 'Label_18',
        conversationId: 'conv-a',
      ));

      await Future.delayed(const Duration(milliseconds: 50));

      final state = bloc.state as EmailListLoaded;
      expect(state.actionFailure, isNotNull);
      expect(state.actionFailure!.message, contains('boom'));
      // Nothing was removed on a failure — the thread is still there to retry.
      expect(state.emails.map((e) => e.id), containsAll(['sent1', 'filed']));
    });

    // Without a distinct sequence the second emit compares equal on props and
    // is dropped, so pressing the same broken button twice reports once.
    test('reports the same failure twice as two distinct states', () async {
      await loadEmails([
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
      ], folderId: 'INBOX');

      when(mockRemoveConversationFromFolder(any)).thenAnswer(
        (_) async => const Left(ServerFailure(message: 'boom')),
      );

      const move = EmailListEmailsMoved(
        emailIds: ['sent1'],
        destinationFolderId: 'Label_18',
        conversationId: 'conv-a',
      );

      bloc.add(move);
      await Future.delayed(const Duration(milliseconds: 50));
      final first = (bloc.state as EmailListLoaded).actionFailure!;

      bloc.add(move);
      await Future.delayed(const Duration(milliseconds: 50));
      final second = (bloc.state as EmailListLoaded).actionFailure!;

      expect(second.message, first.message);
      expect(second, isNot(first));
      expect(second.sequence, greaterThan(first.sequence));
    });

    // A single-message move must never reach the thread-level removal: it has
    // no conversation to address, and the removal cannot file anything anyway.
    test('does not fall back for a move with no conversationId', () async {
      await loadEmails([
        _email('sent1', folderIds: ['SENT']),
      ], folderId: 'INBOX');

      when(mockMoveEmail(any)).thenAnswer((_) async => const Right(unit));

      bloc.add(const EmailListEmailsMoved(
        emailIds: ['sent1'],
        destinationFolderId: 'Label_18',
      ));

      await Future.delayed(const Duration(milliseconds: 50));

      verifyNever(mockMoveEmail(any));
      verifyNever(mockRemoveConversationFromFolder(any));
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListGhostRemoved
  // ---------------------------------------------------------------------------

  group('EmailListGhostRemoved', () {
    // Regression: a cross-folder conversation expansion can cache a copy of a
    // message under a folder that isn't its home (an autosave draft, a
    // since-deleted message's old id). When that message 404s on open,
    // EmailRepositoryImpl.getEmail has already evicted the cache row — this
    // event only has to drop it from the list already on screen.
    test('drops the email from the list with no network call', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a'),
        _email('id2', conversationId: 'conv-b'),
      ]);

      bloc.add(const EmailListGhostRemoved(emailId: 'id1'));

      final state = await bloc.stream
          .firstWhere((s) => s is EmailListLoaded) as EmailListLoaded;
      final ids = state.emails.map((e) => e.id).toSet();

      expect(ids, isNot(contains('id1')));
      expect(ids, contains('id2'));
      verifyNever(mockDeleteEmail(any));
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListMarkThreadReadRequested
  // ---------------------------------------------------------------------------

  group('EmailListMarkThreadReadRequested', () {
    // Stubs markEmailAsRead to echo back the same email flipped to the
    // requested read state, mirroring the real use case's contract.
    void stubMarkReadEchoes(List<Email> emails) {
      final byId = {for (final e in emails) e.id: e};
      when(mockMarkEmailAsRead(any)).thenAnswer((inv) async {
        final params = inv.positionalArguments[0] as MarkEmailAsReadParams;
        final source = byId[params.id] ?? _email(params.id);
        return Right(source.copyWith(isRead: params.isRead));
      });
    }

    test('marks every listed email read, not just the first', () async {
      final emails = [
        _email('id1', conversationId: 'conv-a', isRead: false),
        _email('id2', conversationId: 'conv-a', isRead: false),
        _email('id3', conversationId: 'conv-a', isRead: false),
        _email('id4', conversationId: 'conv-b', isRead: false),
      ];
      await loadEmails(emails);
      stubMarkReadEchoes(emails);

      // Opening thread conv-a hands the BLoC all three of its unread ids.
      bloc.add(const EmailListMarkThreadReadRequested(
        emailIds: ['id1', 'id2', 'id3'],
        isRead: true,
      ));

      final state = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          s.emails.where((e) => !e.isRead).every((e) => e.id == 'id4'))
          as EmailListLoaded;

      Email byId(String id) => state.emails.firstWhere((e) => e.id == id);
      expect(byId('id1').isRead, isTrue);
      expect(byId('id2').isRead, isTrue);
      expect(byId('id3').isRead, isTrue);
      // A different thread is untouched.
      expect(byId('id4').isRead, isFalse);
    });

    test('calls markEmailAsRead once per listed id', () async {
      final emails = [
        _email('id1', conversationId: 'conv-a', isRead: false),
        _email('id2', conversationId: 'conv-a', isRead: false),
      ];
      await loadEmails(emails);
      stubMarkReadEchoes(emails);

      bloc.add(const EmailListMarkThreadReadRequested(
        emailIds: ['id1', 'id2'],
        isRead: true,
      ));

      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emails.every((e) => e.isRead));

      verify(mockMarkEmailAsRead(any)).called(2);
    });

    // A single message that fails to persist must not stop the rest of the
    // thread from being marked read.
    test('a failing id does not block the others', () async {
      final emails = [
        _email('id1', conversationId: 'conv-a', isRead: false),
        _email('id2', conversationId: 'conv-a', isRead: false),
      ];
      await loadEmails(emails);
      when(mockMarkEmailAsRead(any)).thenAnswer((inv) async {
        final params = inv.positionalArguments[0] as MarkEmailAsReadParams;
        if (params.id == 'id1') {
          return const Left(ServerFailure(message: 'boom'));
        }
        return Right(_email(params.id, conversationId: 'conv-a')
            .copyWith(isRead: params.isRead));
      });

      bloc.add(const EmailListMarkThreadReadRequested(
        emailIds: ['id1', 'id2'],
        isRead: true,
      ));

      final state = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          s.emails.firstWhere((e) => e.id == 'id2').isRead) as EmailListLoaded;

      expect(state.emails.firstWhere((e) => e.id == 'id1').isRead, isFalse);
      expect(state.emails.firstWhere((e) => e.id == 'id2').isRead, isTrue);
    });

    test('an empty id list makes no use-case calls', () async {
      await loadEmails([_email('id1', isRead: false)]);
      clearInteractions(mockMarkEmailAsRead);

      bloc.add(const EmailListMarkThreadReadRequested(
        emailIds: [],
        isRead: true,
      ));
      await Future.delayed(const Duration(milliseconds: 20));

      verifyNever(mockMarkEmailAsRead(any));
    });

    test('marks read while the list has not loaded', () async {
      // A notification tap that launched the app opens its message first.
      stubMarkReadEchoes([]);

      bloc.add(const EmailListMarkThreadReadRequested(
        emailIds: ['id1'],
        isRead: true,
      ));
      await Future.delayed(const Duration(milliseconds: 20));

      verify(mockMarkEmailAsRead(
        const MarkEmailAsReadParams(id: 'id1', isRead: true),
      )).called(1);
      expect(bloc.state, isNot(isA<EmailListLoaded>()));
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListConversationDeleted
  // ---------------------------------------------------------------------------

  group('EmailListConversationDeleted', () {
    setUp(() {
      when(mockDeleteEmail(any)).thenAnswer((_) async => const Right(unit));
    });

    List<String> deletedIds() =>
        verify(mockDeleteEmail(captureAny)).captured
            .map((p) => (p as DeleteEmailParams).id)
            .toList();

    test('deletes every in-folder message of the thread, not just the latest',
        () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', parentFolderId: 'inbox'),
        _email('id2', conversationId: 'conv-a', parentFolderId: 'inbox'),
        _email('id3', conversationId: 'conv-a', parentFolderId: 'inbox'),
        _email('id4', conversationId: 'conv-b', parentFolderId: 'inbox'),
      ], folderId: 'inbox');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      final state = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.emails.any((e) => e.conversationId == 'conv-a')) as EmailListLoaded;
      // Allow the awaited deletes to flush.
      await Future.delayed(const Duration(milliseconds: 20));

      final deleted = deletedIds();
      expect(deleted, containsAll(['id1', 'id2', 'id3']));
      expect(deleted, isNot(contains('id4')));
      // The other thread is left in view.
      expect(state.emails.map((e) => e.id), ['id4']);
    });

    test('leaves messages the thread has filed in a sub-folder untouched',
        () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', parentFolderId: 'inbox'),
        _email('id2', conversationId: 'conv-a', parentFolderId: 'inbox'),
        // Same thread, already filed into a sub-folder (cross-folder
        // augmentation surfaced it in the inbox view).
        _email('id3', conversationId: 'conv-a', parentFolderId: 'archive'),
      ], folderId: 'inbox');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      final state = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.emails.any((e) => e.conversationId == 'conv-a')) as EmailListLoaded;
      await Future.delayed(const Duration(milliseconds: 20));

      final deleted = deletedIds();
      expect(deleted, containsAll(['id1', 'id2']));
      expect(deleted, isNot(contains('id3')),
          reason: 'sub-folder member must survive');
      // Whole thread stub still leaves the current view.
      expect(state.emails.where((e) => e.conversationId == 'conv-a'), isEmpty);
    });

    test('treats a null parentFolderId as in-folder', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', parentFolderId: 'inbox'),
        _email('id2', conversationId: 'conv-a'), // null parentFolderId
      ], folderId: 'inbox');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.emails.isEmpty);
      await Future.delayed(const Duration(milliseconds: 20));

      expect(deletedIds(), containsAll(['id1', 'id2']));
    });

    test('deletes the whole thread when the view is unscoped (null folder)',
        () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', parentFolderId: 'inbox'),
        _email('id2', conversationId: 'conv-a', parentFolderId: 'archive'),
      ]); // no folderId → currentFolderId null

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.emails.isEmpty);
      await Future.delayed(const Duration(milliseconds: 20));

      expect(deletedIds(), containsAll(['id1', 'id2']));
    });

    // Gmail's folder listing is a *thread* listing: every message of a matching
    // thread comes back, labels and all. The sent replies carry only SENT, and
    // no parentFolderId the Inbox view would recognise — deleting the thread
    // out of the Inbox once took the record of what was sent with it.
    test('leaves the copies in Sent alone when deleting from another folder',
        () async {
      await loadEmails([
        _email('id1',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('id2',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX']),
        _email('sent2', conversationId: 'conv-a', folderIds: ['SENT']),
      ], folderId: 'INBOX');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.emails.any((e) => e.conversationId == 'conv-a'));
      await Future.delayed(const Duration(milliseconds: 20));

      final deleted = deletedIds();
      expect(deleted, containsAll(['id1', 'id2']));
      expect(deleted, isNot(contains('sent1')));
      expect(deleted, isNot(contains('sent2')));
    });

    test('leaves a draft in the thread alone', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', folderIds: ['INBOX']),
        _email('draft1', conversationId: 'conv-a', folderIds: ['DRAFT']),
      ], folderId: 'INBOX');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.emails.any((e) => e.conversationId == 'conv-a'));
      await Future.delayed(const Duration(milliseconds: 20));

      expect(deletedIds(), ['id1']);
    });

    // A sent message the user also filed under the label being viewed really is
    // in that label — but the sent record still must not be destroyed.
    test('leaves a sent message that also carries the current label alone',
        () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', folderIds: ['Label_7']),
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT', 'Label_7']),
      ], folderId: 'Label_7');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.emails.any((e) => e.conversationId == 'conv-a'));
      await Future.delayed(const Duration(milliseconds: 20));

      expect(deletedIds(), ['id1']);
    });

    test('deletes the sent messages when Sent is the folder being viewed',
        () async {
      await loadEmails([
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('sent2', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('id1', conversationId: 'conv-a', folderIds: ['INBOX']),
      ], folderId: 'SENT');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.emails.any((e) => e.conversationId == 'conv-a'));
      await Future.delayed(const Duration(milliseconds: 20));

      final deleted = deletedIds();
      expect(deleted, containsAll(['sent1', 'sent2']));
      expect(deleted, isNot(contains('id1')),
          reason: 'the inbox copy is not in Sent');
    });

    // A Gmail message carries every label it holds, so the one folder a
    // parentFolderId can name is not the only one it is in. Viewed under a user
    // label, an INBOX-labelled member of the thread is still in that label.
    test('deletes a message that holds the current label among others',
        () async {
      await loadEmails([
        _email('id1',
            conversationId: 'conv-a',
            parentFolderId: 'INBOX',
            folderIds: ['INBOX', 'Label_7']),
        _email('id2', conversationId: 'conv-a', folderIds: ['Label_7']),
        _email('other', conversationId: 'conv-a', folderIds: ['Archive']),
      ], folderId: 'Label_7');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.emails.any((e) => e.conversationId == 'conv-a'));
      await Future.delayed(const Duration(milliseconds: 20));

      final deleted = deletedIds();
      expect(deleted, containsAll(['id1', 'id2']));
      expect(deleted, isNot(contains('other')));
    });

    // Nothing to delete means nothing to hide: a thread on screen purely as
    // other-folder context must not vanish from a delete that does nothing.
    test('deletes nothing and keeps the thread when no member is in the folder',
        () async {
      await loadEmails([
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
        _email('filed1', conversationId: 'conv-a', folderIds: ['Archive']),
        _email('id9', conversationId: 'conv-b', folderIds: ['INBOX']),
      ], folderId: 'INBOX');

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));
      await Future.delayed(const Duration(milliseconds: 50));

      verifyNever(mockDeleteEmail(any));
      final state = bloc.state as EmailListLoaded;
      expect(state.emails.map((e) => e.id),
          containsAll(['sent1', 'filed1', 'id9']));
    });

    // The optimistic removal is a lie until the server agrees. A delete the
    // server refused leaves the message where it was, so the row has to come
    // back rather than wait for the next refresh to resurrect it.
    test('restores the thread when every delete fails', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', folderIds: ['INBOX']),
        _email('id2', conversationId: 'conv-a', folderIds: ['INBOX']),
        _email('sent1', conversationId: 'conv-a', folderIds: ['SENT']),
      ], folderId: 'INBOX');
      when(mockDeleteEmail(any))
          .thenAnswer((_) async => const Left(ServerFailure(message: 'boom')));

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      final state = await bloc.stream.firstWhere((s) =>
              s is EmailListLoaded &&
              s.emails.any((e) => e.conversationId == 'conv-a'))
          as EmailListLoaded;

      expect(state.emails.map((e) => e.id),
          containsAll(['id1', 'id2', 'sent1']),
          reason: 'the Sent row was hidden with the thread, so it comes back too');
    });

    test('restores only what the server did not delete', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', folderIds: ['INBOX']),
        _email('id2', conversationId: 'conv-a', folderIds: ['INBOX']),
      ], folderId: 'INBOX');
      when(mockDeleteEmail(any)).thenAnswer((inv) async {
        final params = inv.positionalArguments[0] as DeleteEmailParams;
        return params.id == 'id2'
            ? const Left(ServerFailure(message: 'boom'))
            : const Right(unit);
      });

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));

      final state = await bloc.stream.firstWhere((s) =>
              s is EmailListLoaded &&
              s.emails.any((e) => e.conversationId == 'conv-a'))
          as EmailListLoaded;

      expect(state.emails.map((e) => e.id), ['id2']);
    });

    test('does not restore into a folder the user has moved on to', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', folderIds: ['INBOX']),
      ], folderId: 'INBOX');
      final deleteBlocked = Completer<void>();
      when(mockDeleteEmail(any)).thenAnswer((_) async {
        await deleteBlocked.future;
        return const Left(ServerFailure(message: 'boom'));
      });

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emails.isEmpty);

      // The user switches folders while the delete is still in flight.
      when(mockGetEmails(any))
          .thenAnswer((_) async => Right([_email('other1')]));
      bloc.add(const EmailListLoadRequested(folderId: 'archive'));
      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.currentFolderId == 'archive');
      deleteBlocked.complete();
      await Future.delayed(const Duration(milliseconds: 50));

      final state = bloc.state as EmailListLoaded;
      expect(state.currentFolderId, 'archive');
      expect(state.emails.map((e) => e.id), ['other1']);
    });

    // A refresh landing mid-delete can put the surviving rows back on its own.
    test('does not restore a row the list already has', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a', folderIds: ['INBOX']),
        _email('id2', conversationId: 'conv-a', folderIds: ['INBOX']),
      ], folderId: 'INBOX');
      final deleteBlocked = Completer<void>();
      when(mockDeleteEmail(any)).thenAnswer((_) async {
        await deleteBlocked.future;
        return const Left(ServerFailure(message: 'boom'));
      });

      bloc.add(const EmailListConversationDeleted(conversationId: 'conv-a'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emails.isEmpty);

      // A reload of the same folder lands while the delete is still in flight
      // and puts one of the two rows back on its own.
      when(mockGetEmails(any)).thenAnswer((_) async => Right([
            _email('id1', conversationId: 'conv-a', folderIds: ['INBOX']),
          ]));
      bloc.add(const EmailListLoadRequested(folderId: 'INBOX'));
      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.emails.any((e) => e.id == 'id1'));
      deleteBlocked.complete();
      await Future.delayed(const Duration(milliseconds: 50));

      final state = bloc.state as EmailListLoaded;
      expect(state.emails.map((e) => e.id), ['id1', 'id2']);
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListFolderEmptied
  // ---------------------------------------------------------------------------

  group('EmailListFolderEmptied', () {
    // Regression: a Delete All that fails partway through (e.g. throttled by
    // the server on a large folder) must not leave the optimistic "folder is
    // empty" view standing — whatever the server never actually deleted has
    // to reappear.
    test('re-fetches the folder when emptyFolder fails, restoring emails '
        'the server never actually deleted', () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer((_) async => Right([_email('id1'), _email('id2')]));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);

      when(mockEmptyFolder(any)).thenAnswer(
          (_) async => const Left(ServerFailure(message: 'throttled')));
      // Server only actually deleted id1 before failing.
      when(mockGetEmails(any)).thenAnswer((_) async => Right([_email('id2')]));

      bloc.add(const EmailListFolderEmptied(folderId: 'folder-1'));

      final state = await bloc.stream
          .firstWhere((s) => s is EmailListLoaded && s.emails.isNotEmpty)
          as EmailListLoaded;

      expect(state.emails.map((e) => e.id), contains('id2'));
    });

    test('does not re-fetch when emptyFolder succeeds', () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer((_) async => Right([_email('id1'), _email('id2')]));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);

      when(mockEmptyFolder(any)).thenAnswer((_) async => const Right(unit));
      clearInteractions(mockGetEmails);

      bloc.add(const EmailListFolderEmptied(folderId: 'folder-1'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emptyingFolderIds.isEmpty);

      verifyNever(mockGetEmails(any));
    });

    // Regression: the folder-row shimmer is driven by emptyingFolderIds, which
    // is keyed by folder id, not by whichever folder is on screen. Navigating
    // to another folder while a large Delete All is still running server-side
    // used to overwrite emptyingFolderIds with a fresh empty set, killing the
    // shimmer for a delete that hadn't actually finished.
    test('navigating to another folder mid-delete keeps the emptying folder tracked',
        () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer((_) async => Right([_email('id1')]));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);

      final emptyCompleter = Completer<Either<Failure, Unit>>();
      when(mockEmptyFolder(any)).thenAnswer((_) => emptyCompleter.future);

      bloc.add(const EmailListFolderEmptied(folderId: 'folder-2'));
      final emptying = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          s.emptyingFolderIds.contains('folder-2')) as EmailListLoaded;
      expect(emptying.emptyingFolderIds, contains('folder-2'));

      // User navigates to a different folder while folder-2 is still being emptied.
      when(mockGetEmails(any)).thenAnswer((_) async => Right([_email('id3')]));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-3'));

      final loaded = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.currentFolderId == 'folder-3') as EmailListLoaded;
      expect(loaded.emptyingFolderIds, contains('folder-2'));

      emptyCompleter.complete(const Right(unit));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emptyingFolderIds.isEmpty);
    });

    // Regression: the recovery fetch above is a whole folder page — seconds on
    // Gmail, which spends a request per thread — and a user whose list has just
    // blanked routinely clicks elsewhere inside that window. The emit that
    // landed re-checked nothing, so Spam's mail was painted into the Inbox and
    // stayed there until a manual refresh.
    test('the recovery fetch is dropped when the user has moved to another '
        'folder while it was in flight', () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer((_) async => Right([_email('spam1')]));
      bloc.add(const EmailListLoadRequested(folderId: 'SPAM'));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);

      when(mockEmptyFolder(any)).thenAnswer(
          (_) async => const Left(ServerFailure(message: 'not supported')));

      // The recovery fetch of SPAM is held open; the INBOX load the user asks
      // for in the meantime answers at once.
      final spamFetch = Completer<Either<Failure, List<Email>>>();
      when(mockGetEmails(any)).thenAnswer((inv) {
        final params = inv.positionalArguments.first as GetEmailsParams;
        if (params.folderId == 'SPAM') return spamFetch.future;
        return Future.value(Right([_email('inbox1')]));
      });

      bloc.add(const EmailListFolderEmptied(folderId: 'SPAM'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emptyingFolderIds.isEmpty);

      bloc.add(const EmailListLoadRequested(folderId: 'INBOX'));
      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          s.currentFolderId == 'INBOX' &&
          s.emails.any((e) => e.id == 'inbox1'));

      spamFetch.complete(Right([_email('spam1'), _email('spam2')]));
      await Future.delayed(const Duration(milliseconds: 50));

      final state = bloc.state as EmailListLoaded;
      expect(state.currentFolderId, 'INBOX');
      expect(state.emails.map((e) => e.id), ['inbox1']);
    });

    // A Delete All that fails silently is a folder that reports itself emptied
    // and is not — which is how an unimplemented Gmail empty went unnoticed.
    test('reports a failed empty by name, over whatever list is on screen',
        () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer((_) async => Right([_email('id1')]));
      bloc.add(const EmailListLoadRequested(folderId: 'INBOX'));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);

      when(mockEmptyFolder(any)).thenAnswer(
          (_) async => const Left(ServerFailure(message: 'refused')));

      bloc.add(const EmailListFolderEmptied(
        folderId: 'SPAM',
        folderDisplayName: 'Spam',
      ));

      final state = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.actionFailure != null) as EmailListLoaded;

      expect(state.actionFailure!.message, contains('Spam'));
      expect(state.actionFailure!.message, contains('refused'));
      // The list it was reported over is untouched.
      expect(state.emails.map((e) => e.id), ['id1']);
    });
  });

  // ---------------------------------------------------------------------------
  // Folder-switch races
  // ---------------------------------------------------------------------------

  // ---------------------------------------------------------------------------
  // EmailListThreadFocusRequested
  // ---------------------------------------------------------------------------

  group('EmailListThreadFocusRequested', () {
    Future<EmailListLoaded> focus(String emailId) async {
      bloc.add(EmailListThreadFocusRequested(emailId: emailId));
      return await bloc.stream.firstWhere(
        (s) => s is EmailListLoaded && s.focusedThreadId != null,
      ) as EmailListLoaded;
    }

    test('keeps a read mark made while the thread was being fetched', () async {
      await loadEmails([_email('id1', conversationId: 'conv-a', isRead: false)]);
      final fetch = Completer<Either<Failure, List<Email>>>();
      when(mockGetConversationThread(any)).thenAnswer((_) => fetch.future);
      when(mockMarkEmailAsRead(any)).thenAnswer((_) async =>
          Right(_email('id1', conversationId: 'conv-a', isRead: true)));

      final focused = focus('id1');
      await Future.delayed(const Duration(milliseconds: 20));
      bloc.add(const EmailListMarkThreadReadRequested(
          emailIds: ['id1'], isRead: true));
      await Future.delayed(const Duration(milliseconds: 20));
      fetch.complete(
          Right([_email('id1', conversationId: 'conv-a', isRead: false)]));

      expect((await focused).emails.single.isRead, isTrue);
    });

    test('replaces the list with the anchor email\'s thread', () async {
      await loadEmails([
        _email('id1', conversationId: 'conv-a'),
        _email('id2', conversationId: 'conv-b'),
      ]);
      when(mockGetConversationThread(any)).thenAnswer((_) async => Right([
            _email('id1', conversationId: 'conv-a'),
            _email('id1-reply', conversationId: 'conv-a'),
          ]));

      final state = await focus('id1');

      expect(state.emails.map((e) => e.id), {'id1', 'id1-reply'});
      expect(state.focusedThreadId, 'conv-a');
      expect(state.focusedThreadSubject, 'Subject id1');
      expect(state.expandedConversationIds, contains('conv-a'),
          reason: 'a focused thread should open, not need a second click');
      expect(state.hasMore, isFalse,
          reason: 'scrolling must not append folder pages to the thread');
    });

    // The task being opened from may reference an email in a folder that was
    // never loaded — the id alone has to be enough.
    test('fetches the anchor by id when it is not in the current list',
        () async {
      await loadEmails([_email('other', conversationId: 'conv-b')]);
      when(mockGetEmail(any)).thenAnswer(
          (_) async => Right(_email('archived', conversationId: 'conv-z')));
      when(mockGetConversationThread(any)).thenAnswer((_) async =>
          Right([_email('archived', conversationId: 'conv-z')]));

      final state = await focus('archived');

      verify(mockGetEmail(any)).called(1);
      expect(state.focusedThreadId, 'conv-z');
      expect(state.emails.single.id, 'archived');
    });

    // A partial or failed thread fetch must never lose the message the
    // reading pane is already showing.
    test('keeps the anchor when the thread fetch fails', () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')]);
      when(mockGetConversationThread(any)).thenAnswer(
          (_) async => const Left(ServerFailure(message: 'boom')));

      final state = await focus('id1');

      expect(state.emails.map((e) => e.id), contains('id1'));
    });

    test('an anchor that cannot be resolved leaves the folder listing alone',
        () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')]);
      when(mockGetEmail(any)).thenAnswer(
          (_) async => const Left(ServerFailure(message: 'gone')));

      bloc.add(const EmailListThreadFocusRequested(emailId: 'missing'));
      await Future.delayed(const Duration(milliseconds: 50));

      final state = bloc.state as EmailListLoaded;
      expect(state.focusedThreadId, isNull);
      expect(state.emails.map((e) => e.id), ['id1']);
      expect(state.isLoadingFresh, isFalse);
    });

    // Regression: the poller repaints the list from the folder cache every
    // cycle. Left unguarded it would swap the thread out from under the user.
    test('a background cache refresh does not replace the focused thread',
        () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')]);
      when(mockGetConversationThread(any)).thenAnswer((_) async => Right([
            _email('id1', conversationId: 'conv-a'),
            _email('id1-reply', conversationId: 'conv-a'),
          ]));
      await focus('id1');

      bloc.add(const EmailListCacheRefreshRequested());
      await Future.delayed(const Duration(milliseconds: 50));

      final state = bloc.state as EmailListLoaded;
      expect(state.focusedThreadId, 'conv-a');
      expect(state.emails.map((e) => e.id), {'id1', 'id1-reply'});
      verifyNever(mockGetCachedEmails(any));
    });

    // Same hazard via the periodic foreground refresh: it should re-read the
    // thread, not fall back to the folder.
    test('a refresh re-fetches the thread instead of the folder', () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')]);
      when(mockGetConversationThread(any)).thenAnswer(
          (_) async => Right([_email('id1', conversationId: 'conv-a')]));
      await focus('id1');

      when(mockGetConversationThread(any)).thenAnswer((_) async => Right([
            _email('id1', conversationId: 'conv-a'),
            _email('id1-new', conversationId: 'conv-a'),
          ]));
      clearInteractions(mockGetEmails);

      bloc.add(const EmailListRefreshRequested());
      await Future.delayed(const Duration(milliseconds: 50));

      final state = bloc.state as EmailListLoaded;
      expect(state.focusedThreadId, 'conv-a');
      expect(state.emails.map((e) => e.id), contains('id1-new'));
      verifyNever(mockGetEmails(any));
    });

    test('clearing the focus reloads the folder', () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')],
          folderId: 'folder-1');
      when(mockGetConversationThread(any)).thenAnswer((_) async => Right([
            _email('id1', conversationId: 'conv-a'),
            _email('id1-reply', conversationId: 'conv-a'),
          ]));
      await focus('id1');

      when(mockGetEmails(any)).thenAnswer((_) async => Right([
            _email('id1', conversationId: 'conv-a'),
            _email('id9', conversationId: 'conv-c'),
          ]));

      bloc.add(const EmailListThreadFocusCleared());
      // The focus flags drop on the first emit (mirroring search-clear, so the
      // header reverts immediately); the folder listing lands on the next one.
      final state = await bloc.stream.firstWhere(
        (s) => s is EmailListLoaded && s.emails.any((e) => e.id == 'id9'),
      ) as EmailListLoaded;

      expect(state.focusedThreadId, isNull);
      expect(state.currentFolderId, 'folder-1');
      expect(state.emails.map((e) => e.id), contains('id9'));
      expect(state.focusedThreadSubject, isNull);
    });

    // Regression: Back from the phone's thread route while the thread was
    // still loading let the focus land afterwards, narrowing the inbox below.
    test('clearing before the thread arrives cancels the focus', () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')],
          folderId: 'folder-1');
      final threadCompleter = Completer<Either<Failure, List<Email>>>();
      when(mockGetConversationThread(any))
          .thenAnswer((_) => threadCompleter.future);

      bloc.add(const EmailListThreadFocusRequested(emailId: 'id1'));
      await pumpEventQueue();
      bloc.add(const EmailListThreadFocusCleared());
      await pumpEventQueue();
      threadCompleter.complete(Right([
        _email('id1', conversationId: 'conv-a'),
        _email('id1-reply', conversationId: 'conv-a'),
      ]));
      await pumpEventQueue();

      final state = bloc.state as EmailListLoaded;
      expect(state.focusedThreadId, isNull);
      expect(state.emails.map((e) => e.id), ['id1']);
      expect(state.isLoadingFresh, isFalse);
    });
  });

  group('folder switch races', () {
    // Regression: clicking folder A kicks off a server fetch; switching to
    // folder B before A's fetch resolves must not let A's late-arriving
    // result clobber B's state once it's on screen.
    test('a slow load for a folder navigated away from does not overwrite '
        'the newly selected folder', () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));

      final folderACompleter = Completer<Either<Failure, List<Email>>>();
      when(mockGetEmails(argThat(predicate<GetEmailsParams>(
              (p) => p.folderId == 'folder-a'))))
          .thenAnswer((_) => folderACompleter.future);

      bloc.add(const EmailListLoadRequested(
        folderId: 'folder-a',
        folderDisplayName: 'Folder A',
      ));
      // Let the cache-read phase (Phase 1) run so folder-a is genuinely
      // in flight before switching away.
      await Future.delayed(Duration.zero);

      when(mockGetEmails(argThat(predicate<GetEmailsParams>(
              (p) => p.folderId == 'folder-b'))))
          .thenAnswer((_) async => Right([_email('id-b')]));

      bloc.add(const EmailListLoadRequested(
        folderId: 'folder-b',
        folderDisplayName: 'Folder B',
      ));

      final loadedB = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.currentFolderId == 'folder-b') as EmailListLoaded;
      expect(loadedB.emails.map((e) => e.id), contains('id-b'));

      // Folder A's fetch finally resolves after the user is already on B.
      folderACompleter.complete(Right([_email('id-a')]));
      await Future.delayed(const Duration(milliseconds: 50));

      final finalState = bloc.state as EmailListLoaded;
      expect(finalState.currentFolderId, 'folder-b',
          reason: 'stale folder-a result must not overwrite folder-b');
      expect(finalState.emails.map((e) => e.id), contains('id-b'));
      expect(finalState.emails.map((e) => e.id), isNot(contains('id-a')));
    });

    // Regression: same bug via EmailListRefreshRequested — a refresh in
    // flight for the folder that was on screen must not clobber a folder
    // the user has since switched to.
    test('a slow refresh for the previous folder does not overwrite a '
        'folder switched to in the meantime', () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(argThat(predicate<GetEmailsParams>(
              (p) => p.folderId == 'folder-a'))))
          .thenAnswer((_) async => Right([_email('id-a')]));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-a'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.currentFolderId == 'folder-a');

      final refreshCompleter = Completer<Either<Failure, List<Email>>>();
      when(mockGetEmails(argThat(predicate<GetEmailsParams>(
              (p) => p.folderId == 'folder-a'))))
          .thenAnswer((_) => refreshCompleter.future);
      bloc.add(const EmailListRefreshRequested(folderId: 'folder-a'));
      await Future.delayed(Duration.zero);

      when(mockGetEmails(argThat(predicate<GetEmailsParams>(
              (p) => p.folderId == 'folder-b'))))
          .thenAnswer((_) async => Right([_email('id-b')]));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-b'));
      final loadedB = await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.currentFolderId == 'folder-b') as EmailListLoaded;
      expect(loadedB.emails.map((e) => e.id), contains('id-b'));

      refreshCompleter.complete(Right([_email('id-a-refreshed')]));
      await Future.delayed(const Duration(milliseconds: 50));

      final finalState = bloc.state as EmailListLoaded;
      expect(finalState.currentFolderId, 'folder-b',
          reason: 'stale refresh of folder-a must not overwrite folder-b');
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListRefreshRequested — cache ordering
  // ---------------------------------------------------------------------------

  // Regression: an empty Drafts folder on an Office 365 account filled with the
  // newest Deleted Items, Junk and filed mail of the whole mailbox on refresh.
  // The refresh read its folder off the loaded state; with the folder still
  // loading (empty cache, nothing on screen) or sitting on an error there was
  // no loaded state, so it fetched with no folder at all — which on Graph is
  // `/me/messages`, mailbox-wide — and painted that into the Drafts pane.
  group('EmailListRefreshRequested with nothing loaded', () {
    setUp(() {
      fakeAccountManager.account = _account;
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockCacheEmails(any)).thenAnswer((_) async => const Right(unit));
    });

    test('while the folder is still loading, does not list the mailbox',
        () async {
      final loadCompleter = Completer<Either<Failure, List<Email>>>();
      when(mockGetEmails(any)).thenAnswer((_) => loadCompleter.future);

      bloc.add(const EmailListLoadRequested(
        folderId: 'drafts',
        folderDisplayName: 'Drafts',
      ));
      await bloc.stream.firstWhere((s) => s is EmailListLoading);

      bloc.add(const EmailListRefreshRequested());
      await Future.delayed(Duration.zero);

      // The folder turns out to be empty.
      loadCompleter.complete(const Right([]));
      await bloc.stream.firstWhere((s) => s is EmailListLoaded);

      final state = bloc.state as EmailListLoaded;
      expect(state.currentFolderId, 'drafts');
      expect(state.emails, isEmpty);
      verifyNever(mockGetEmails(argThat(
          predicate<GetEmailsParams>((p) => p.folderId == null))));
    });

    test('after a failed first load, reloads that folder rather than the '
        'mailbox', () async {
      when(mockGetEmails(any)).thenAnswer(
          (_) async => const Left(ServerFailure(message: 'boom')));
      bloc.add(const EmailListLoadRequested(
        folderId: 'drafts',
        folderDisplayName: 'Drafts',
      ));
      await bloc.stream.firstWhere((s) => s is EmailListError);

      when(mockGetEmails(any))
          .thenAnswer((_) async => Right([_email('draft-1')]));
      bloc.add(const EmailListRefreshRequested());
      final state = await bloc.stream
          .firstWhere((s) => s is EmailListLoaded) as EmailListLoaded;

      expect(state.currentFolderId, 'drafts');
      expect(state.currentFolderName, 'Drafts');
      expect(state.emails.map((e) => e.id), ['draft-1']);
      verifyNever(mockGetEmails(argThat(
          predicate<GetEmailsParams>((p) => p.folderId == null))));
    });
  });

  // ---------------------------------------------------------------------------
  // The folder after a fresh page: the cache, inside its coverage
  //
  // The repository writes a listed page over the stretch of the folder it
  // answers for (awaited), and the list is read back from the cache — so what
  // a load shows and what a later repaint shows cannot disagree, and a folder
  // the user scrolled does not shrink back to one page. What the cache keeps
  // and drops is the local datasource's window replace; here the question is
  // only what the bloc reads, and from where Load More continues.
  // ---------------------------------------------------------------------------
  group('a folder read from its cache', () {
    final day = DateTime(2026, 6, 1);
    Email row(String id, int hoursAgo, {String? conversationId}) => _email(id,
        conversationId: conversationId,
        receivedDateTime: day.subtract(Duration(hours: hoursAgo)));
    List<Email> rows(String prefix, int from, int count) => [
          for (var i = from; i < from + count; i++) row('$prefix-$i', i),
        ];

    /// Answers GetCachedEmails the way the cache's window read does: whole
    /// threads, dated by their newest row, newest first.
    void cacheHolds(List<Email> cache) {
      when(mockGetCachedEmails(any)).thenAnswer((inv) async {
        final p = inv.positionalArguments.first as GetCachedEmailsParams;
        final keys = threadKeys(cache).entries.toList()
          ..sort((a, b) {
            final byDate = b.value.compareTo(a.value);
            return byDate != 0 ? byDate : b.key.compareTo(a.key);
          });
        final picked = <String>{};
        for (final entry in keys) {
          if (p.from != null && entry.value.isBefore(p.from!)) continue;
          final after = p.after;
          if (after != null &&
              !(entry.value.isBefore(after.threadDate) ||
                  (entry.value == after.threadDate &&
                      entry.key.compareTo(after.threadKey) < 0))) {
            continue;
          }
          if (p.limitThreads != null && picked.length >= p.limitThreads!) {
            break;
          }
          picked.add(entry.key);
        }
        return Right([
          for (final e in cache)
            if (picked.contains(e.conversationId ?? e.id)) e,
        ]);
      });
    }

    void coverageIs(FolderCoverage coverage) => when(mockGetFolderCoverage(any))
        .thenAnswer((_) async => Right(coverage));

    Future<EmailListLoaded> load() async {
      bloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      return await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && !s.isLoadingFresh) as EmailListLoaded;
    }

    setUp(() => fakeAccountManager.account = _account);

    test('shows the cached rows the coverage vouches for below the page, and '
        'not the ones under its edge', () async {
      final page = rows('page', 0, _pageSize);
      final below = rows('below', _pageSize, 10);
      // Under the coverage's edge — a message moved in from another folder,
      // filed here at once. Nothing has listed the stretch above it.
      final island = row('island', 24 * 400);
      cacheHolds([...page, ...below, island]);
      coverageIs(FolderCoverage(coveredFrom: below.last.receivedDateTime));
      when(mockGetEmails(any)).thenAnswer((_) async => Right(page));

      final state = await load();

      final ids = state.emails.map((e) => e.id);
      expect(ids, containsAll(below.map((e) => e.id)));
      expect(ids, isNot(contains('island')));
      expect(state.hasMore, isTrue);
    });

    test('a cache that vouches for nothing shows the page alone', () async {
      final page = rows('page', 0, _pageSize);
      cacheHolds([...page, ...rows('stale', _pageSize, 10)]);
      when(mockGetEmails(any)).thenAnswer((_) async => Right(page));

      final state = await load();

      expect(state.emails.map((e) => e.id), page.map((e) => e.id));
    });

    test('a refresh writes nothing itself and keeps the rows the user had '
        'scrolled to', () async {
      final page = rows('page', 0, _pageSize);
      final cache = [...page, ...rows('older', _pageSize, 150)];
      cacheHolds(cache);
      coverageIs(const FolderCoverage(complete: true));
      when(mockGetEmails(any)).thenAnswer((_) async => Right(page));
      await load();
      bloc.add(const EmailListLoadMoreRequested());
      final scrolled = await bloc.stream.firstWhere((s) =>
              s is EmailListLoaded && !s.isLoadingMore && s.emails.length > 100)
          as EmailListLoaded;

      bloc.add(const EmailListRefreshRequested());
      final refreshed = await bloc.stream.firstWhere(
              (s) => s is EmailListLoaded && !s.isLoadingFresh)
          as EmailListLoaded;

      expect(refreshed.emails.length, scrolled.emails.length);
      verifyNever(mockCacheEmails(any));
    });

    test('Load More reads the next cache window without the network, and '
        'stops at the end of a complete folder', () async {
      final page = rows('page', 0, _pageSize);
      final cache = [...page, ...rows('older', _pageSize, 125)];
      cacheHolds(cache);
      coverageIs(const FolderCoverage(complete: true));
      when(mockGetEmails(any)).thenAnswer((_) async => Right(page));

      final first = await load();
      expect(first.emails, hasLength(100));

      bloc.add(const EmailListLoadMoreRequested());
      final more = await bloc.stream.firstWhere(
              (s) => s is EmailListLoaded && !s.isLoadingMore)
          as EmailListLoaded;

      expect(more.emails, hasLength(150));
      expect(more.hasMore, isFalse);
      verify(mockGetEmails(any)).called(1);
    });

    test('Load More past the cache continues from the coverage edge, with the '
        'cutoff held fixed while it pages', () async {
      final page = rows('page', 0, _pageSize);
      final edge = page.last.receivedDateTime;
      cacheHolds(page);
      coverageIs(FolderCoverage(coveredFrom: edge));
      when(mockGetEmails(any)).thenAnswer((inv) async {
        final p = inv.positionalArguments.first as GetEmailsParams;
        if (p.olderThan == null) return Right(page);
        return Right(rows('net-${p.skip}', _pageSize + p.skip, _pageSize));
      });
      await load();

      bloc.add(const EmailListLoadMoreRequested());
      await bloc.stream
          .firstWhere((s) => s is EmailListLoaded && !s.isLoadingMore);
      bloc.add(const EmailListLoadMoreRequested());
      await bloc.stream
          .firstWhere((s) => s is EmailListLoaded && !s.isLoadingMore);

      final continued = verify(mockGetEmails(captureAny))
          .captured
          .cast<GetEmailsParams>()
          .where((p) => p.olderThan != null)
          .toList();
      expect(continued.map((p) => p.olderThan), [edge, edge]);
      expect(continued.map((p) => p.skip), [0, _pageSize]);
      expect(continued.first.windowEnd, edge);
    });
  });

  group('EmailListLoadRequested retry (active account)', () {
    EmailListBloc makeBloc({required List<Duration> retryDelays}) {
      final mockRecordKnownSenders = MockRecordKnownSenders();
      when(mockRecordKnownSenders(any))
          .thenAnswer((_) async => const Right(unit));
      return EmailListBloc(
        getEmails: mockGetEmails,
        getCachedEmails: mockGetCachedEmails,
        getFolderCoverage: mockGetFolderCoverage,
        forgetCachedEmails: mockForgetCachedEmails,
        markEmailAsRead: MockMarkEmailAsRead(),
        moveEmail: mockMoveEmail,
        removeConversationFromFolder: mockRemoveConversationFromFolder,
        reportJunk: MockReportJunk(),
        reportPhishing: MockReportPhishing(),
        notJunk: MockNotJunk(),
        deleteEmail: MockDeleteEmail(),
        emptyFolder: mockEmptyFolder,
        accountManager: _FakeActiveAccountManager(),
        recordKnownSenders: mockRecordKnownSenders,
        classifyEmails: MockClassifyEmails(),
        trainSpamFilter: MockTrainSpamFilter(),
        searchEmails: MockSearchEmails(),
        getEmail: MockGetEmail(),
        getConversationThread: MockGetConversationThread(),
        spamDbSyncService: MockSpamDbSyncService(),
        outboxDrainService: MockOutboxDrainService(),
        bodyPrefetchService: _RecordingBodyPrefetch(),
        staleRetryDelays: retryDelays,
      );
    }

    test('retries and replaces the cached page with the fresh one', () async {
      final retryBloc = makeBloc(retryDelays: const [Duration.zero]);
      addTearDown(retryBloc.close);

      when(mockGetCachedEmails(any))
          .thenAnswer((_) async => Right([_email('yesterday')]));
      var calls = 0;
      when(mockGetEmails(any)).thenAnswer((_) async {
        calls++;
        return calls == 1
            ? const Left(NetworkFailure(message: 'No network connection'))
            : Right([_email('this-morning')]);
      });

      retryBloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      final state = await retryBloc.stream.firstWhere((s) =>
              s is EmailListLoaded &&
              s.emails.any((e) => e.id == 'this-morning'))
          as EmailListLoaded;

      expect(calls, 2);
      expect(state.emails.first.id, 'this-morning');
      expect(state.isLoadingFresh, isFalse);
    });

    test('gives up after the configured attempts, cached mail still showing',
        () async {
      final retryBloc =
          makeBloc(retryDelays: const [Duration.zero, Duration.zero]);
      addTearDown(retryBloc.close);

      when(mockGetCachedEmails(any))
          .thenAnswer((_) async => Right([_email('yesterday')]));
      when(mockGetEmails(any)).thenAnswer(
        (_) async => const Left(NetworkFailure(message: 'No network')),
      );

      retryBloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      await pumpEventQueue(times: 50);

      verify(mockGetEmails(any)).called(3);
      final state = retryBloc.state as EmailListLoaded;
      expect(state.emails.single.id, 'yesterday');
      expect(state.isLoadingFresh, isFalse);
    });

    test('does not retry when there was nothing cached to go stale', () async {
      final retryBloc = makeBloc(retryDelays: const [Duration.zero]);
      addTearDown(retryBloc.close);

      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer(
        (_) async => const Left(NetworkFailure(message: 'No network')),
      );

      retryBloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      await retryBloc.stream.firstWhere((s) => s is EmailListError);
      await pumpEventQueue();

      verify(mockGetEmails(any)).called(1);
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListResultsFocusRequested — an AI assistant's result set in the list
  // ---------------------------------------------------------------------------

  group('EmailListResultsFocusRequested', () {
    setUp(() => fakeAccountManager.account = _account);

    const search = EmailListResultSet(
      title: 'invoice',
      accountId: 'account-1',
      query: 'invoice',
      folderId: 'folder-ai',
      top: 30,
    );

    Future<EmailListLoaded> show(EmailListResultSet results) async {
      bloc.add(EmailListResultsFocusRequested(results: results));
      return await bloc.stream.firstWhere(
        (s) => s is EmailListLoaded && s.focusedResults != null,
      ) as EmailListLoaded;
    }

    test('re-runs the search and shows its hits in place of the folder',
        () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit1'), _email('hit2')]));

      final state = await show(search);

      expect(state.emails.map((e) => e.id), ['hit1', 'hit2']);
      expect(state.focusedResults, search);
      expect(state.isShowingFolder, isFalse);
      expect(state.currentFolderId, 'folder-1',
          reason: 'the folder behind the results is what closing returns to');
      final params =
          verify(mockSearchEmails(captureAny)).captured.single
              as SearchEmailsParams;
      expect(params, const SearchEmailsParams(
          folderId: 'folder-ai', query: 'invoice', top: 30));
    });

    test('a listing re-runs as an unread-only folder fetch', () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      when(mockGetEmails(any))
          .thenAnswer((_) async => Right([_email('unread1')]));
      clearInteractions(mockGetEmails);

      final state = await show(const EmailListResultSet(
        title: 'Unread emails',
        accountId: 'account-1',
        folderId: 'folder-1',
        top: 25,
        unreadOnly: true,
      ));

      expect(state.emails.map((e) => e.id), ['unread1']);
      final params = verify(mockGetEmails(captureAny)).captured.single
          as GetEmailsParams;
      expect(params.filter, 'isRead eq false');
      expect(params.top, 25);
    });

    test('a picked set reads each email back, newest first, skipping gone ones',
        () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      when(mockGetEmail(any)).thenAnswer((inv) async {
        final id = (inv.positionalArguments.single as GetEmailParams).id;
        return switch (id) {
          'old' => Right(_email('old', receivedDateTime: DateTime(2026, 5, 2))),
          'new' => Right(_email('new', receivedDateTime: DateTime(2026, 5, 9))),
          _ => const Left(ServerFailure(message: 'gone')),
        };
      });

      final state = await show(const EmailListResultSet(
        title: 'MacBook purchase',
        accountId: 'account-1',
        ids: ['old', 'deleted', 'new'],
      ));

      expect(state.emails.map((e) => e.id), ['new', 'old']);
      verifyNever(mockSearchEmails(any));
    });

    // A folder id means nothing to another account — see the account-switch
    // notes in lib/presentation/blocs/email_list/CLAUDE.md.
    test('a set from another account is refused, not run', () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');

      bloc.add(const EmailListResultsFocusRequested(
        results: EmailListResultSet(
          title: 'invoice',
          accountId: 'account-2',
          query: 'invoice',
        ),
      ));
      final state = await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.actionFailure != null)
          as EmailListLoaded;

      expect(state.focusedResults, isNull);
      expect(state.emails.map((e) => e.id), ['id1']);
      verifyNever(mockSearchEmails(any));
    });

    test('a refresh re-runs the set instead of loading the folder', () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit1')]));
      await show(search);

      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit1'), _email('hit3')]));
      clearInteractions(mockGetEmails);

      bloc.add(const EmailListRefreshRequested());
      await pumpEventQueue();

      final state = bloc.state as EmailListLoaded;
      expect(state.focusedResults, search);
      expect(state.emails.map((e) => e.id), ['hit1', 'hit3']);
      verifyNever(mockGetEmails(any));
    });

    test('a background cache repaint leaves the results alone', () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit1')]));
      await show(search);
      clearInteractions(mockGetCachedEmails);

      bloc.add(const EmailListCacheRefreshRequested());
      await pumpEventQueue();

      expect((bloc.state as EmailListLoaded).emails.map((e) => e.id),
          ['hit1']);
      verifyNever(mockGetCachedEmails(any));
    });

    test('clearing the set reloads the folder', () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit1')]));
      await show(search);

      when(mockGetEmails(any))
          .thenAnswer((_) async => Right([_email('id1'), _email('id9')]));
      bloc.add(const EmailListResultsFocusCleared());
      final state = await bloc.stream.firstWhere(
        (s) => s is EmailListLoaded && s.emails.any((e) => e.id == 'id9'),
      ) as EmailListLoaded;

      expect(state.focusedResults, isNull);
      expect(state.currentFolderId, 'folder-1');
      expect(state.isShowingFolder, isTrue);
    });

    test('clearing before the results arrive cancels them', () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      final searchCompleter = Completer<Either<Failure, List<Email>>>();
      when(mockSearchEmails(any)).thenAnswer((_) => searchCompleter.future);

      bloc.add(const EmailListResultsFocusRequested(results: search));
      await pumpEventQueue();
      bloc.add(const EmailListResultsFocusCleared());
      await pumpEventQueue();
      searchCompleter.complete(Right([_email('hit1')]));
      await pumpEventQueue();

      final state = bloc.state as EmailListLoaded;
      expect(state.focusedResults, isNull);
      expect(state.emails.map((e) => e.id), ['id1']);
    });

    test('focusing a thread replaces the results', () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')],
          folderId: 'folder-1');
      when(mockSearchEmails(any)).thenAnswer(
          (_) async => Right([_email('id1', conversationId: 'conv-a')]));
      await show(search);
      when(mockGetConversationThread(any)).thenAnswer(
          (_) async => Right([_email('id1', conversationId: 'conv-a')]));

      bloc.add(const EmailListThreadFocusRequested(emailId: 'id1'));
      final state = await bloc.stream.firstWhere(
              (s) => s is EmailListLoaded && s.focusedThreadId != null)
          as EmailListLoaded;

      expect(state.focusedResults, isNull);
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListCacheRefreshRequested — the poller's repaint must not be dropped
  // ---------------------------------------------------------------------------

  group('EmailListCacheRefreshRequested (active account)', () {
    setUp(() => fakeAccountManager.account = _account);

    // Regression: the handler returned when the state wasn't Loaded — which is
    // precisely the cold start whose first fetch failed with an empty cache,
    // the state MailPollerCubit's first-cycle staleness check exists to repair.
    test('a repaint arriving on a failed cold start loads the folder instead',
        () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer(
          (_) async => const Left(NetworkFailure(message: 'No network')));
      bloc.add(const EmailListLoadRequested(
        folderId: 'folder-1',
        folderDisplayName: 'Inbox',
      ));
      await bloc.stream.firstWhere((s) => s is EmailListError);

      when(mockGetEmails(any))
          .thenAnswer((_) async => Right([_email('id1')]));
      bloc.add(const EmailListCacheRefreshRequested());

      final state = await bloc.stream.firstWhere((s) => s is EmailListLoaded)
          as EmailListLoaded;
      expect(state.emails.map((e) => e.id), ['id1']);
      expect(state.currentFolderId, 'folder-1',
          reason: 'the reload must target the folder that failed to load');
      expect(state.currentFolderName, 'Inbox');
    });

    // Regression: HomePage routes a poll here while a search or a focused
    // thread is showing, expecting the bloc to defer the repaint. Standing
    // down was right; losing the signal was not.
    test('a repaint deferred during a search is spent when the search clears',
        () async {
      await loadEmails([_email('id1')], folderId: 'folder-1');
      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit')]));
      bloc.add(const EmailListSearchRequested(query: 'q'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.activeSearchQuery == 'q');

      clearInteractions(mockGetCachedEmails);
      when(mockGetCachedEmails(any))
          .thenAnswer((_) async => Right([_email('id1'), _email('id2')]));
      bloc.add(const EmailListCacheRefreshRequested());
      await pumpEventQueue();

      expect((bloc.state as EmailListLoaded).emails.map((e) => e.id), ['hit'],
          reason: 'the search results are what the user is looking at');
      verifyNever(mockGetCachedEmails(any));

      // Clearing the search re-fetches the folder and that fetch fails, so what
      // is left on screen is the repaint that was owed — not the dismissed
      // search results.
      when(mockGetEmails(any)).thenAnswer(
          (_) async => const Left(NetworkFailure(message: 'No network')));
      bloc.add(const EmailListSearchCleared());
      await pumpEventQueue();

      expect((bloc.state as EmailListLoaded).emails.map((e) => e.id),
          ['id1', 'id2']);
    });

    test('a repaint deferred during a focused thread is spent when it clears',
        () async {
      await loadEmails([_email('id1', conversationId: 'conv-a')],
          folderId: 'folder-1');
      when(mockGetConversationThread(any)).thenAnswer((_) async =>
          Right([_email('id1', conversationId: 'conv-a')]));
      bloc.add(const EmailListThreadFocusRequested(emailId: 'id1'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.focusedThreadId == 'conv-a');

      when(mockGetCachedEmails(any))
          .thenAnswer((_) async => Right([_email('id1'), _email('id2')]));
      bloc.add(const EmailListCacheRefreshRequested());
      await pumpEventQueue();
      expect((bloc.state as EmailListLoaded).focusedThreadId, 'conv-a');

      when(mockGetEmails(any)).thenAnswer(
          (_) async => const Left(NetworkFailure(message: 'No network')));
      bloc.add(const EmailListThreadFocusCleared());
      await pumpEventQueue();

      expect((bloc.state as EmailListLoaded).emails.map((e) => e.id),
          ['id1', 'id2']);
    });

    // Regression: a repaint that shortened the list left the server offset
    // past the end of the folder, so the next Load-more skipped the rows that
    // had shifted up into page one and left a hole nothing ever filled.
    test('a repaint that shortens the folder pulls the server offset back',
        () async {
      final page = List.generate(25, (i) => _email('id$i'));
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer((_) async => Right(page));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emails.length == 25);

      // Five were deleted elsewhere, so the poller's cache is 20 rows deep.
      when(mockGetCachedEmails(any))
          .thenAnswer((_) async => Right(page.take(20).toList()));
      bloc.add(const EmailListCacheRefreshRequested());
      await pumpEventQueue();
      expect((bloc.state as EmailListLoaded).emails, hasLength(20));

      clearInteractions(mockGetEmails);
      when(mockGetEmails(any)).thenAnswer((_) async => const Right([]));
      bloc.add(const EmailListLoadMoreRequested());
      await pumpEventQueue();

      final params =
          verify(mockGetEmails(captureAny)).captured.single as GetEmailsParams;
      expect(params.skip, 20,
          reason: 'skip 25 would jump the five rows that moved up');
    });

    test('a repaint never raises the offset above what was paged in', () async {
      // Cross-folder conversation expansion puts more rows on screen than the
      // server was ever asked for, so the cached count is a ceiling rather
      // than a measurement of how far in we have read.
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any))
          .thenAnswer((_) async => Right(List.generate(25, (i) => _email('id$i'))));
      bloc.add(const EmailListLoadRequested(folderId: 'folder-1'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.emails.length == 25);

      when(mockGetCachedEmails(any)).thenAnswer(
          (_) async => Right(List.generate(40, (i) => _email('id$i'))));
      bloc.add(const EmailListCacheRefreshRequested());
      await pumpEventQueue();

      clearInteractions(mockGetEmails);
      when(mockGetEmails(any)).thenAnswer((_) async => const Right([]));
      bloc.add(const EmailListLoadMoreRequested());
      await pumpEventQueue();

      final params =
          verify(mockGetEmails(captureAny)).captured.single as GetEmailsParams;
      expect(params.skip, 25);
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListMessageSent — a reply's Sent copy reaches its thread by a
  // re-listing, never by the poll
  //
  // Regression: a reply sent from the compose window did not show in its
  // thread until the user pressed Refresh. Nothing told the main window a
  // message had gone, and the Inbox's poll is a folder-scoped delta on both
  // providers, so the copy in Sent never reached the Inbox listing. Only the
  // folder listing's cross-folder expansion lists it beside the message it
  // answered.
  // ---------------------------------------------------------------------------

  group('EmailListMessageSent', () {
    /// The user's own reply as a Sent copy listed in the thread.
    Email sentCopy(String id, {required DateTime at}) => Email(
          id: id,
          subject: 'Re: thread',
          from: EmailAddress(address: _account.emailAddress, name: 'Me'),
          toRecipients: const [_addr],
          ccRecipients: const [],
          bodyPreview: '',
          body: '',
          bodyType: EmailBodyType.text,
          isRead: true,
          receivedDateTime: at,
          importance: EmailImportance.normal,
          conversationId: 'thread-1',
          parentFolderId: 'sent',
        );

    late EmailListBloc sentBloc;
    late DateTime sentAt;

    setUp(() {
      fakeAccountManager.account = _account;
      sentAt = DateTime(2026, 10, 7, 8, 25);
      // A settle delay short enough to wait out in a test, long enough that a
      // retry which should not happen cannot be mistaken for one that should.
      sentBloc = EmailListBloc(
        getEmails: mockGetEmails,
        getCachedEmails: mockGetCachedEmails,
        getFolderCoverage: mockGetFolderCoverage,
        forgetCachedEmails: mockForgetCachedEmails,
        markEmailAsRead: mockMarkEmailAsRead,
        moveEmail: mockMoveEmail,
        removeConversationFromFolder: mockRemoveConversationFromFolder,
        reportJunk: MockReportJunk(),
        reportPhishing: MockReportPhishing(),
        notJunk: MockNotJunk(),
        deleteEmail: mockDeleteEmail,
        emptyFolder: mockEmptyFolder,
        accountManager: fakeAccountManager,
        recordKnownSenders: mockRecordKnownSenders,
        classifyEmails: MockClassifyEmails(),
        trainSpamFilter: MockTrainSpamFilter(),
        searchEmails: mockSearchEmails,
        getEmail: mockGetEmail,
        getConversationThread: mockGetConversationThread,
        spamDbSyncService: MockSpamDbSyncService(),
        outboxDrainService: MockOutboxDrainService(),
        bodyPrefetchService: _RecordingBodyPrefetch(),
        sentCopySettleDelay: const Duration(milliseconds: 50),
      );
      addTearDown(sentBloc.close);
    });

    /// Loads the Inbox with the correspondent's message, expanded, and then
    /// answers every listing from [pages] in turn (the last one repeating).
    Future<void> loadThread(List<List<Email>> pages) async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any))
          .thenAnswer((_) async => Right([_email('in1', conversationId: 'thread-1')]));
      sentBloc.add(const EmailListLoadRequested(folderId: 'inbox'));
      await sentBloc.stream.firstWhere(
          (s) => s is EmailListLoaded && !s.isLoadingFresh);
      sentBloc.add(const EmailListToggleConversation(conversationId: 'thread-1'));
      await sentBloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          s.expandedConversationIds.contains('thread-1'));

      var call = 0;
      when(mockGetEmails(any)).thenAnswer((_) async {
        final page = pages[call < pages.length ? call : pages.length - 1];
        call++;
        return Right(page);
      });
    }

    test('re-lists the folder from the network and keeps the thread open',
        () async {
      final reply = sentCopy('sent1', at: sentAt);
      await loadThread([
        [_email('in1', conversationId: 'thread-1'), reply],
      ]);
      clearInteractions(mockGetEmails);

      sentBloc.add(
          EmailListMessageSent(conversationId: 'thread-1', sentAt: sentAt));
      final loaded = await sentBloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.isLoadingFresh &&
          s.emails.any((e) => e.id == 'sent1')) as EmailListLoaded;

      verify(mockGetEmails(any)).called(1);
      expect(loaded.expandedConversationIds, contains('thread-1'),
          reason: 'the refresh must not collapse the thread the reply joined');
    });

    test('lists once more after the settle delay when the copy is not there yet',
        () async {
      // Graph: the reply is a 202 and the Sent Items copy is filed a beat
      // later, so the first listing shows the thread as it was.
      final reply = sentCopy('sent1', at: sentAt);
      await loadThread([
        [_email('in1', conversationId: 'thread-1')],
        [_email('in1', conversationId: 'thread-1'), reply],
      ]);
      clearInteractions(mockGetEmails);

      sentBloc.add(
          EmailListMessageSent(conversationId: 'thread-1', sentAt: sentAt));
      final loaded = await sentBloc.stream
          .firstWhere((s) =>
              s is EmailListLoaded &&
              !s.isLoadingFresh &&
              s.emails.any((e) => e.id == 'sent1'))
          .timeout(const Duration(seconds: 2)) as EmailListLoaded;

      verify(mockGetEmails(any)).called(2);
      expect(loaded.emails.map((e) => e.id), contains('sent1'));
    });

    test('does not list again once the copy is on screen', () async {
      // Gmail: messages.send is synchronous and the first listing has the
      // copy. A second listing would be 1,010 quota units for nothing.
      final reply = sentCopy('sent1', at: sentAt);
      await loadThread([
        [_email('in1', conversationId: 'thread-1'), reply],
      ]);
      clearInteractions(mockGetEmails);

      sentBloc.add(
          EmailListMessageSent(conversationId: 'thread-1', sentAt: sentAt));
      await sentBloc.stream.firstWhere((s) =>
          s is EmailListLoaded &&
          !s.isLoadingFresh &&
          s.emails.any((e) => e.id == 'sent1'));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      verify(mockGetEmails(any)).called(1);
    });

    test('an earlier reply of the user\'s own does not count as the copy',
        () async {
      // The thread already held a reply sent yesterday; the one just sent is
      // still on its way. The old copy must not satisfy the wait.
      final old = sentCopy('sent0', at: sentAt.subtract(const Duration(days: 1)));
      final reply = sentCopy('sent1', at: sentAt);
      await loadThread([
        [_email('in1', conversationId: 'thread-1'), old],
        [_email('in1', conversationId: 'thread-1'), old, reply],
      ]);
      clearInteractions(mockGetEmails);

      sentBloc.add(
          EmailListMessageSent(conversationId: 'thread-1', sentAt: sentAt));
      await sentBloc.stream
          .firstWhere((s) =>
              s is EmailListLoaded &&
              !s.isLoadingFresh &&
              s.emails.any((e) => e.id == 'sent1'))
          .timeout(const Duration(seconds: 2));

      verify(mockGetEmails(any)).called(2);
    });

    test('a new message with no thread gets one listing and no retry',
        () async {
      await loadThread([
        [_email('in1', conversationId: 'thread-1')],
      ]);
      clearInteractions(mockGetEmails);

      sentBloc.add(EmailListMessageSent(sentAt: sentAt));
      await sentBloc.stream
          .firstWhere((s) => s is EmailListLoaded && !s.isLoadingFresh);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      verify(mockGetEmails(any)).called(1);
    });

    test('closing the bloc cancels a pending retry', () async {
      await loadThread([
        [_email('in1', conversationId: 'thread-1')],
      ]);
      clearInteractions(mockGetEmails);

      sentBloc.add(
          EmailListMessageSent(conversationId: 'thread-1', sentAt: sentAt));
      await sentBloc.stream
          .firstWhere((s) => s is EmailListLoaded && !s.isLoadingFresh);
      await sentBloc.close();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      verify(mockGetEmails(any)).called(1);
    });
  });

  // ---------------------------------------------------------------------------
  // EmailListRefreshRequested — search guard
  // ---------------------------------------------------------------------------

  group('EmailListRefreshRequested during a search', () {
    // Regression: the handler guarded a focused thread but not a search, so a
    // network refresh — the manual Refresh button, the mobile foreground timer,
    // or a poll on a folder whose cache the poller did not write — replaced the
    // results with the folder's contents.
    test('re-runs the query instead of replacing it with the folder', () async {
      await loadEmails([_email('folder-row')], folderId: 'folder-1');
      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit')]));
      bloc.add(const EmailListSearchRequested(query: 'q'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.activeSearchQuery == 'q');

      clearInteractions(mockGetEmails);
      when(mockSearchEmails(any)).thenAnswer(
          (_) async => Right([_email('hit'), _email('hit-2')]));
      bloc.add(const EmailListRefreshRequested());
      await pumpEventQueue();

      final state = bloc.state as EmailListLoaded;
      expect(state.activeSearchQuery, 'q');
      expect(state.emails.map((e) => e.id), ['hit', 'hit-2']);
      expect(state.isLoadingFresh, isFalse);
      verifyNever(mockGetEmails(any));
    });

    test('a failed re-run leaves the results on screen', () async {
      await loadEmails([_email('folder-row')], folderId: 'folder-1');
      when(mockSearchEmails(any))
          .thenAnswer((_) async => Right([_email('hit')]));
      bloc.add(const EmailListSearchRequested(query: 'q'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && s.activeSearchQuery == 'q');

      when(mockSearchEmails(any)).thenAnswer(
          (_) async => const Left(NetworkFailure(message: 'No network')));
      bloc.add(const EmailListRefreshRequested());
      await pumpEventQueue();

      final state = bloc.state as EmailListLoaded;
      expect(state.emails.map((e) => e.id), ['hit']);
      expect(state.isLoadingFresh, isFalse);
    });
  });

  // ---------------------------------------------------------------------------
  // Switching accounts
  // ---------------------------------------------------------------------------

  // AccountManager.activeAccount flips before AccountCubit emits, so for a
  // moment this bloc holds one account's folder id while every use case it
  // calls has already become the next account's. A folder id is only
  // meaningful to the account it came from.
  group('after the active account has changed under the list', () {
    setUp(() => fakeAccountManager.account = _account);

    test('a refresh fetches nothing and caches nothing', () async {
      await loadEmails([_email('a')], folderId: 'INBOX');
      clearInteractions(mockGetEmails);
      clearInteractions(mockCacheEmails);

      fakeAccountManager.account = _otherAccount;
      bloc.add(const EmailListRefreshRequested());
      await pumpEventQueue();

      // Observed before this guard: the *new* account's datasource answering
      // for the *old* account's folder id, and a whole page cached under it.
      verifyNever(mockGetEmails(any));
      verifyNever(mockCacheEmails(any));
    });

    test('a load-more fetches nothing', () async {
      // A full page, or hasMore is false and the handler returns before the
      // guard is reached — the test would pass without it.
      await loadEmails(
        [for (var i = 0; i < 25; i++) _email('a$i')],
        folderId: 'INBOX',
      );
      expect((bloc.state as EmailListLoaded).hasMore, isTrue);
      clearInteractions(mockGetEmails);

      fakeAccountManager.account = _otherAccount;
      bloc.add(const EmailListLoadMoreRequested());
      await pumpEventQueue();

      verifyNever(mockGetEmails(any));
    });

    test('a cache repaint reads nothing', () async {
      await loadEmails([_email('a')], folderId: 'INBOX');
      clearInteractions(mockGetCachedEmails);

      fakeAccountManager.account = _otherAccount;
      bloc.add(const EmailListCacheRefreshRequested());
      await pumpEventQueue();

      // The read would be the new account's cache under the old account's
      // folder key — which can hold rows, since the same race used to file a
      // page there — and a hit paints one mailbox under the other's name.
      verifyNever(mockGetCachedEmails(any));
      expect((bloc.state as EmailListLoaded).emails.map((e) => e.id), ['a']);
    });

    // The fourth guarded path, and the only one that fires on a *non-loaded*
    // state: a cold start whose first fetch failed sits on an error with both
    // _lastLoadedFolderId and _loadedAccountId set from the account being left,
    // and the poller's repaint signal is what would reload that folder.
    test('the repaint\'s cold-start reload loads nothing', () async {
      when(mockGetCachedEmails(any)).thenAnswer((_) async => const Right([]));
      when(mockGetEmails(any)).thenAnswer(
          (_) async => const Left(NetworkFailure(message: 'No network')));
      bloc.add(const EmailListLoadRequested(folderId: 'INBOX'));
      await bloc.stream.firstWhere((s) => s is EmailListError);
      clearInteractions(mockGetEmails);

      fakeAccountManager.account = _otherAccount;
      bloc.add(const EmailListCacheRefreshRequested());
      await pumpEventQueue();

      verifyNever(mockGetEmails(any));
      expect(bloc.state, isA<EmailListError>());
    });

    test('the folder the new account loads is fetched as normal', () async {
      await loadEmails([_email('a')], folderId: 'INBOX');

      fakeAccountManager.account = _otherAccount;
      // What HomePage does once the new account's folder list lands.
      bloc.add(const EmailListCleared());
      await loadEmails([_email('b')], folderId: 'folder-2');
      clearInteractions(mockGetEmails);

      bloc.add(const EmailListRefreshRequested());
      await pumpEventQueue();

      verify(mockGetEmails(any)).called(1);
    });
  });

  // ---------------------------------------------------------------------------
  // Unread bodies are warmed after a fresh page
  //
  // A listing carries no bodies, and the poller only warms what a *sync*
  // writes — so the Inbox at launch, a folder or account just switched to and
  // a manual Refresh all put thin rows on screen that opened with a download.
  // ---------------------------------------------------------------------------

  group('Body warm after a fresh page', () {
    setUp(() {
      fakeAccountManager.account = _account;
      fakeAccountManager.datasource = _FakeRemote();
    });

    test('warms the unread, body-less rows of a freshly listed page',
        () async {
      await loadEmails([
        _email('unread-thin', isRead: false),
        _email('read-thin', isRead: true),
        _email('unread-full', isRead: false, body: '<p>already here</p>'),
        _email('unread-thin-2', isRead: false),
      ], folderId: 'INBOX');
      await pumpEventQueue();

      expect(bodyPrefetch.calls, hasLength(1));
      expect(bodyPrefetch.calls.single.accountId, _account.id);
      expect(bodyPrefetch.calls.single.emails.map((e) => e.id),
          ['unread-thin', 'unread-thin-2']);
    });

    test('asks for nothing when the page has no unread thin rows', () async {
      await loadEmails([
        _email('read', isRead: true),
        _email('unread-full', isRead: false, body: 'x'),
      ], folderId: 'INBOX');
      await pumpEventQueue();

      expect(bodyPrefetch.calls, isEmpty);
    });

    test('warms again after a Refresh re-lists the folder', () async {
      await loadEmails([_email('a', isRead: false)], folderId: 'INBOX');
      await pumpEventQueue();
      expect(bodyPrefetch.calls, hasLength(1));

      when(mockGetEmails(any)).thenAnswer((_) async => Right([
            _email('a', isRead: false),
            _email('b', isRead: false),
          ]));
      bloc.add(const EmailListRefreshRequested());
      await bloc.stream.firstWhere((s) =>
          s is EmailListLoaded && s.emails.any((e) => e.id == 'b'));
      await pumpEventQueue();

      expect(bodyPrefetch.calls, hasLength(2));
      expect(bodyPrefetch.calls.last.emails.map((e) => e.id), ['a', 'b']);
    });

    test('a failed listing warms nothing', () async {
      when(mockGetCachedEmails(any))
          .thenAnswer((_) async => Right([_email('cached', isRead: false)]));
      when(mockGetEmails(any)).thenAnswer(
          (_) async => const Left(NetworkFailure(message: 'offline')));

      bloc.add(const EmailListLoadRequested(folderId: 'INBOX'));
      await bloc.stream.firstWhere(
          (s) => s is EmailListLoaded && !s.isLoadingFresh);
      await pumpEventQueue();

      expect(bodyPrefetch.calls, isEmpty);
    });

    test('warms nothing with no active account', () async {
      fakeAccountManager.account = null;
      await loadEmails([_email('a', isRead: false)], folderId: 'INBOX');
      await pumpEventQueue();

      expect(bodyPrefetch.calls, isEmpty);
    });
  });
}

class _FakeActiveAccountManager extends Fake implements AccountManager {
  @override
  Account? get activeAccount => _account;

  @override
  EmailRemoteDatasource get emailDatasource => _FakeRemote();
}
