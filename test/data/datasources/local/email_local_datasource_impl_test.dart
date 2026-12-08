import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/data/database/app_database.dart';
import 'package:nightmail/data/datasources/local/email_local_datasource_impl.dart';
import 'package:nightmail/data/services/inline_attachment_cache.dart';
import 'package:nightmail/data/models/email_address_model.dart';
import 'package:nightmail/data/models/email_model.dart';
import 'package:nightmail/domain/entities/calendar_recurrence.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/folder_listing.dart';
import 'package:nightmail/domain/entities/email_attachment.dart';
import 'package:nightmail/domain/entities/inline_attachment.dart';
import 'package:nightmail/domain/entities/meeting_invite.dart';
import 'package:nightmail/infrastructure/cache/cache_encryption_service.dart';
import 'package:nightmail/infrastructure/sync/recent_mutation_store.dart';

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

EmailModel _email(
  String id, {
  required String body,
  String folderId = 'folder-1',
  String? conversationId,
  List<EmailAttachment> attachments = const [],
}) =>
    EmailModel(
      id: id,
      subject: 'Subject $id',
      from: const EmailAddressModel(address: 'a@b.com'),
      toRecipients: const [],
      ccRecipients: const [],
      bodyPreview: 'preview',
      body: body,
      bodyType: EmailBodyType.text,
      isRead: false,
      receivedDateTime: DateTime(2026, 6, 1),
      importance: EmailImportance.normal,
      conversationId: conversationId,
      hasAttachments: attachments.isNotEmpty,
      attachments: attachments,
      parentFolderId: folderId,
    );

const _attachment = EmailAttachment(
  id: 'att-1',
  name: 'report.pdf',
  contentType: 'application/pdf',
  size: 1024,
);

/// Rewrites a cached row without its parse stamp, standing in for a row
/// written before the stamp existed (the encryption here is plaintext, so the
/// stored payload is editable JSON).
Future<void> _stripParseVersion(
    AppDatabase db, String accountId, String emailId) async {
  final row = await (db.select(db.cachedEmails)
        ..where((t) => t.accountId.equals(accountId))
        ..where((t) => t.emailId.equals(emailId)))
      .getSingle();
  final json = jsonDecode(row.encryptedData) as Map<String, dynamic>;
  json.remove('attachmentParseVersion');
  await (db.update(db.cachedEmails)
        ..where((t) => t.accountId.equals(accountId))
        ..where((t) => t.emailId.equals(emailId)))
      .write(CachedEmailsCompanion(encryptedData: Value(jsonEncode(json))));
}

void main() {
  late AppDatabase db;
  late EmailLocalDatasourceImpl datasource;
  late DateTime clock;

  setUp(() {
    clock = DateTime(2026, 1, 1, 12);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    datasource = EmailLocalDatasourceImpl(
      database: db,
      encryption: _PlaintextEncryption(),
      // No temp directory under the test binding, so every cache call no-ops.
      inlineAttachments: InlineAttachmentCache(),
      recentMutations: RecentMutationStore(
        ttl: const Duration(seconds: 30),
        now: () => clock,
      ),
    );
  });

  tearDown(() async => db.close());

  group('updateEmailReadStatusInCache', () {
    // Regression: on Office 365 a message read in a folder went read → unread
    // and stayed there. The detail fetch had resolved (server: unread) just
    // before the click, so it passed reconciliation, and its unawaited encrypt
    // -and-write landed *after* the mark-read wrote the row — a lost update
    // the poller's watched-folder sync can also produce every cycle. The rows
    // cannot be ordered against each other, so the read side must answer with
    // the user's value for the window it takes the server to catch up.
    test('wins over a stale list write that lands after it, for the window',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );
      await datasource.updateEmailReadStatusInCache(
        accountId: 'acct-1',
        emailId: 'email-1',
        isRead: true,
      );
      // The fetch that resolved before the click writes its unread copy late.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')], // isRead: false
        window: const ListingWindow.top(),
      );

      final listed = await datasource.getCachedEmails(
          accountId: 'acct-1', folderId: 'folder-1');
      expect(listed.single.isRead, isTrue);
      final single = await datasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'email-1');
      expect(single!.isRead, isTrue);

      // Past the window the rows speak for themselves again: by then the
      // outbox has drained and the next fetch carries the server's value.
      clock = clock.add(const Duration(seconds: 31));
      final later = await datasource.getCachedEmails(
          accountId: 'acct-1', folderId: 'folder-1');
      expect(later.single.isRead, isFalse);
    });

    test('a later change to the same message replaces the earlier one',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );
      await datasource.updateEmailReadStatusInCache(
          accountId: 'acct-1', emailId: 'email-1', isRead: true);
      await datasource.updateEmailReadStatusInCache(
          accountId: 'acct-1', emailId: 'email-1', isRead: false);
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '').copyWith(isRead: true)],
        window: const ListingWindow.top(),
      );

      final listed = await datasource.getCachedEmails(
          accountId: 'acct-1', folderId: 'folder-1');
      expect(listed.single.isRead, isFalse);
    });
  });

  group('cacheEmails', () {
    // Regression: MailPollerCubit re-caches every message it sees in a
    // delta/list fetch, which only ever carries a preview (empty body) to
    // stay cheap. Re-running that write after the user had already opened
    // the message (which upgrades the cache row to a full body) must not
    // silently downgrade it back to empty — that would make an
    // already-fully-cached message unreadable offline again the next time
    // a poll tick or folder refresh happens to touch it.
    test('does not clobber an existing full body with a later thin '
        'preview-only write', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>full content</p>')],
      );

      // Simulates a subsequent poll/list fetch re-touching the same message
      // with only preview data (no body).
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached, isNotNull);
      expect(cached!.body, '<p>full content</p>');
    });

    test('still writes a thin row when nothing was cached before', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached, isNotNull);
      expect(cached!.body, isEmpty);
    });

    test('a later full-body write does replace a thin cached row', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>opened now</p>')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.body, '<p>opened now</p>');
    });

    // Regression, and the reason folder_id is in the primary key: both
    // providers expand a folder page with the same thread's copies from other
    // folders, and the whole page is cached under the folder being listed. With
    // one row per message that write *moved* the copies, so opening any folder
    // quietly emptied every other folder's cache of the mail they shared a
    // thread with. An Inbox of a dozen long-running threads drained to whatever
    // the last delta had added, and switching to that account showed those few
    // messages alone until the network page landed.
    test('caching a folder page leaves another folder listing the same message',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-1', body: ''), _email('email-2', body: '')],
      );

      // Listing 'archive' returns its own mail plus the Inbox copy of the
      // thread they share.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'archive',
        emails: [_email('email-3', body: ''), _email('email-1', body: '')],
        window: const ListingWindow.top(),
      );

      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'inbox'))
            .map((e) => e.id),
        containsAll(['email-1', 'email-2']),
      );
      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'archive'))
            .map((e) => e.id),
        containsAll(['email-1', 'email-3']),
      );
    });

    // The body belongs to the message, not to the listing that fetched it, so
    // the copy written into a second folder picks up a body already cached
    // under the first rather than re-downloading it.
    test('a thin row inherits a body cached under another folder', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-1', body: '<p>full content</p>')],
      );

      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'archive',
        emails: [_email('email-1', body: '')],
      );

      // Read by id, not off the listing: the body lives once per message in
      // cached_email_details and a folder listing deliberately never reads it.
      expect(
        (await datasource.getCachedEmailById(
                accountId: 'acct-1', emailId: 'email-1'))
            ?.body,
        '<p>full content</p>',
      );
      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'archive'))
            .single
            .id,
        'email-1',
        reason: 'the thin listing still holds the message',
      );
    });

    // The whole point of the split: a folder listing decrypts every row it
    // returns, so reading bodies there is what made a Sent folder of a few
    // hundred messages cost seconds of AES on the UI isolate before painting.
    test('a folder listing carries no body, however it was cached', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-1', body: '<p>full content</p>')],
      );

      final listed = (await datasource.getCachedEmails(
              accountId: 'acct-1', folderId: 'inbox'))
          .single;

      expect(listed.body, isEmpty);
      // Everything a row actually draws is still there.
      expect(listed.id, 'email-1');
      expect(listed.subject, isNotEmpty);
      expect(listed.from.address, isNotEmpty);
    });

    // A delete is addressed to the message, so it takes every listing of it —
    // the copy in another folder must not survive to be repainted back.
    test('deleting a message drops every folder copy of it', () async {
      for (final folder in ['inbox', 'archive']) {
        await datasource.cacheEmails(
          accountId: 'acct-1',
          folderId: folder,
          emails: [_email('email-1', body: '')],
        );
      }

      await datasource.deleteEmailFromCache(
        accountId: 'acct-1',
        emailId: 'email-1',
      );

      for (final folder in ['inbox', 'archive']) {
        expect(
          await datasource.getCachedEmails(
              accountId: 'acct-1', folderId: folder),
          isEmpty,
        );
      }
    });
  });

  // ---------------------------------------------------------------------------
  // pruneForeignFolderRows
  // ---------------------------------------------------------------------------

  // An account switch used to let one account's folder id reach the other's
  // fetch and cache write, filing a whole page under a key nothing lists. The
  // pass that clears that residue is handed a folder list that may itself be
  // wrong, so every guarantee below is about what it refuses to delete.
  group('pruneForeignFolderRows', () {
    Future<Set<String>> foldersHolding(String emailId) async {
      final rows = await db.select(db.cachedEmails).get();
      return {
        for (final row in rows)
          if (row.emailId == emailId) row.folderId,
      };
    }

    Future<void> cacheIn(String folderId, String emailId) =>
        datasource.cacheEmails(
          accountId: 'acct-1',
          folderId: folderId,
          emails: [_email(emailId, body: '')],
        );

    test('drops a row filed under a folder the account does not have',
        () async {
      await cacheIn('real-folder', 'email-1');
      await cacheIn('INBOX', 'email-1'); // the other account's folder id

      final removed = await datasource.pruneForeignFolderRows(
        accountId: 'acct-1',
        knownFolderIds: {'real-folder'},
      );

      expect(removed, 1);
      expect(await foldersHolding('email-1'), {'real-folder'});
    });

    // An unknown folder tree is not an empty one: a failed fetch, or an account
    // whose folders have never been listed, must cost nothing.
    test('prunes nothing at all when no folder is known', () async {
      await cacheIn('INBOX', 'email-1');

      expect(
        await datasource.pruneForeignFolderRows(
          accountId: 'acct-1',
          knownFolderIds: const {},
        ),
        0,
      );
      expect(await foldersHolding('email-1'), {'INBOX'});
    });

    // The one copy there is, however oddly it is filed. A folder list that
    // arrived incomplete would otherwise lose the message outright.
    test('keeps a row that is the message\'s only one', () async {
      await cacheIn('INBOX', 'email-1');

      expect(
        await datasource.pruneForeignFolderRows(
          accountId: 'acct-1',
          knownFolderIds: {'real-folder'},
        ),
        0,
      );
      expect(await foldersHolding('email-1'), {'INBOX'});
    });

    // The key a listing with no folder is filed under — a real key, not
    // residue, and never in a folder tree.
    test('never touches the default-folder key', () async {
      await cacheIn('real-folder', 'email-1');
      await cacheIn('__DEFAULT__', 'email-1');

      expect(
        await datasource.pruneForeignFolderRows(
          accountId: 'acct-1',
          knownFolderIds: {'real-folder'},
        ),
        0,
      );
      expect(await foldersHolding('email-1'), {'real-folder', '__DEFAULT__'});
    });

    // acct-2 is given the *same* shape acct-1 has — the message filed under
    // both a known folder and 'INBOX' — so the only thing keeping its INBOX row
    // alive is the account filter. Without that, the losslessness guard would
    // spare the row anyway and the test could not tell which rule fired.
    test('leaves another account\'s rows alone', () async {
      for (final folderId in ['real-folder', 'INBOX']) {
        await datasource.cacheEmails(
          accountId: 'acct-2',
          folderId: folderId,
          emails: [_email('email-1', body: '')],
        );
      }
      await cacheIn('real-folder', 'email-1');
      await cacheIn('INBOX', 'email-1');

      final removed = await datasource.pruneForeignFolderRows(
        accountId: 'acct-1',
        knownFolderIds: {'real-folder'},
      );

      expect(removed, 1);
      final rows = await db.select(db.cachedEmails).get();
      expect(
        rows.where((r) => r.accountId == 'acct-2').map((r) => r.folderId),
        unorderedEquals(['real-folder', 'INBOX']),
      );
    });

    // Bodies live once per message and are collected when no folder lists it,
    // so a prune that took the last row would take the body with it. It cannot:
    // a row only goes while a known folder still lists the message.
    test('orphans no cached body', () async {
      await cacheIn('real-folder', 'email-1');
      await cacheIn('INBOX', 'email-1');
      await datasource.upgradeCachedEmailBody(
        accountId: 'acct-1',
        email: _email('email-1', body: '<p>fetched</p>'),
      );

      await datasource.pruneForeignFolderRows(
        accountId: 'acct-1',
        knownFolderIds: {'real-folder'},
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.body, '<p>fetched</p>');
    });

    test('running it twice removes nothing the second time', () async {
      await cacheIn('real-folder', 'email-1');
      await cacheIn('INBOX', 'email-1');

      Future<int> prune() => datasource.pruneForeignFolderRows(
            accountId: 'acct-1',
            knownFolderIds: {'real-folder'},
          );

      expect(await prune(), 1);
      expect(await prune(), 0);
    });
  });

  // The same rule as the upgrade path below, for the other writer: a
  // single-message fetch is cached under the message's own parent folder, and a
  // provider path that rebuilt its model without the thread id would blank the
  // grouping key on the row the folder listing put there.
  group('cacheEmails and the thread id', () {
    test('a copy naming no conversation keeps the row\'s thread id', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '', conversationId: 'thread-1')],
      );

      // What EmailRepositoryImpl.getEmail writes: the same message, fetched
      // whole, filed under its own parent folder.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>fetched</p>')],
      );

      final listed = await datasource.getCachedEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
      );
      expect(listed.single.conversationId, 'thread-1');
    });

    // The carry-over only fills a gap. A copy that names its own conversation
    // is the newer answer, including when the row named a different one.
    test('a copy that names its own conversation wins', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '', conversationId: 'thread-1')],
      );

      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '', conversationId: 'thread-2')],
      );

      final listed = await datasource.getCachedEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
      );
      expect(listed.single.conversationId, 'thread-2');
    });
  });

  // Regression: BodyPrefetchService wrote its fetched body through cacheEmails,
  // which inserts. A message deleted while its body was in flight — the likeliest
  // case, since the prefetch targets exactly the mail the user is reading — was
  // put straight back into the folder by that write.
  group('upgradeCachedEmailBody', () {
    test('fills in the body of a row that is still cached', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      await datasource.upgradeCachedEmailBody(
        accountId: 'acct-1',
        email: _email('email-1', body: '<p>fetched</p>'),
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.body, '<p>fetched</p>');
    });

    // Regression: this write enriches a row, so it must never subtract. A
    // provider path that rebuilt its model and dropped the thread id handed one
    // in with conversationId null, and this wrote that null over every cached
    // copy — which is the list's grouping key, so the message fell out of its
    // thread and drew a row of its own until the folder was re-listed.
    test('a fetched copy naming no conversation keeps the row\'s thread id',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '', conversationId: 'thread-1')],
      );

      await datasource.upgradeCachedEmailBody(
        accountId: 'acct-1',
        email: _email('email-1', body: '<p>fetched</p>'),
      );

      // Read back off the list path, which is what the list groups by — and
      // which serves no body, so the upgrade itself is checked by id.
      final listed = await datasource.getCachedEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
      );
      expect(listed.single.conversationId, 'thread-1');
      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.body, '<p>fetched</p>');
      expect(cached.conversationId, 'thread-1');
    });

    test('writes nothing at all when the row has gone', () async {
      await datasource.upgradeCachedEmailBody(
        accountId: 'acct-1',
        email: _email('email-1', body: '<p>fetched</p>'),
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached, isNull, reason: 'a deleted message must not be inserted');
    });

    // Scoped by account as well as id, or an IMAP UID shared across two accounts
    // would let one account's prefetch write into the other's cache.
    test('does not treat another account\'s row as the one to upgrade',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-2',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      await datasource.upgradeCachedEmailBody(
        accountId: 'acct-1',
        email: _email('email-1', body: '<p>fetched</p>'),
      );

      expect(
        await datasource.getCachedEmailById(
            accountId: 'acct-1', emailId: 'email-1'),
        isNull,
      );
      expect(
        (await datasource.getCachedEmailById(
                accountId: 'acct-2', emailId: 'email-1'))!
            .body,
        isEmpty,
      );
    });

    // The row may carry an optimistic mark-as-read the outbox has not drained
    // yet, and the fetched copy reports the server's stale value.
    test('keeps the cached read state over the fetched one', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );
      await datasource.updateEmailReadStatusInCache(
        accountId: 'acct-1',
        emailId: 'email-1',
        isRead: true,
      );

      // _email builds isRead: false — the server has not caught up.
      await datasource.upgradeCachedEmailBody(
        accountId: 'acct-1',
        email: _email('email-1', body: '<p>fetched</p>'),
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.body, '<p>fetched</p>');
      expect(cached.isRead, isTrue);
      // Read back off the row as well as out of the payload: the list orders and
      // counts by the column.
      final row = await (db.select(db.cachedEmails)
            ..where((t) => t.emailId.equals('email-1')))
          .getSingle();
      expect(row.isRead, isTrue);
    });

    // It used to re-file the row under the folder it was given, which is how a
    // prefetch made while reading in one folder emptied another folder's cache
    // of the same message.
    test('upgrades every folder that lists the message, and files no new one',
        () async {
      for (final folder in ['folder-1', 'folder-2']) {
        await datasource.cacheEmails(
          accountId: 'acct-1',
          folderId: folder,
          emails: [_email('email-1', body: '')],
        );
      }

      await datasource.upgradeCachedEmailBody(
        accountId: 'acct-1',
        email: _email('email-1', body: '<p>fetched</p>', folderId: 'folder-3'),
      );

      // The body is stored once for the message rather than once per folder, so
      // "every folder gets it" is now structural: there is only one copy to get.
      expect(
        (await datasource.getCachedEmailById(
                accountId: 'acct-1', emailId: 'email-1'))
            ?.body,
        '<p>fetched</p>',
      );
      for (final folder in ['folder-1', 'folder-2']) {
        expect(
          (await datasource.getCachedEmails(
                  accountId: 'acct-1', folderId: folder))
              .single
              .id,
          'email-1',
          reason: '$folder still lists the message',
        );
      }
      expect(
        await datasource.getCachedEmails(
            accountId: 'acct-1', folderId: 'folder-3'),
        isEmpty,
        reason: 'a body fetch is not a folder listing',
      );
    });
  });

  // A partial delta item carries the changed property and nothing else, so it
  // is applied to the row rather than written as one — see MailDeltaFieldUpdate.
  group('updateCachedEmailFields', () {
    setUp(() => datasource.cacheEmails(
          accountId: 'acct-1',
          folderId: 'folder-1',
          emails: [_email('email-1', body: '<p>full content</p>')],
        ));

    test('changes only the fields it is given', () async {
      await datasource.updateCachedEmailFields(
        accountId: 'acct-1',
        emailId: 'email-1',
        isRead: true,
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.isRead, isTrue);
      // The whole point: everything the delta item did not mention survives.
      expect(cached.subject, 'Subject email-1');
      expect(cached.from.address, 'a@b.com');
      expect(cached.receivedDateTime, DateTime(2026, 6, 1));
      expect(cached.body, '<p>full content</p>');
    });

    test('mirrors isRead into the column the list reads', () async {
      await datasource.updateCachedEmailFields(
        accountId: 'acct-1',
        emailId: 'email-1',
        isRead: true,
      );

      final rows = await datasource.getCachedEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
      );
      expect(rows.single.isRead, isTrue);
    });

    test('leaves a field alone when it is null', () async {
      await datasource.updateCachedEmailFields(
        accountId: 'acct-1',
        emailId: 'email-1',
        isRead: true,
      );
      await datasource.updateCachedEmailFields(
        accountId: 'acct-1',
        emailId: 'email-1',
        isFlagged: true,
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.isFlagged, isTrue);
      expect(cached.isRead, isTrue);
    });

    test('no-ops on an email that is not cached', () async {
      await datasource.updateCachedEmailFields(
        accountId: 'acct-1',
        emailId: 'never-seen',
        isRead: true,
      );

      final rows = await datasource.getCachedEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
      );
      expect(rows.single.id, 'email-1');
    });
  });

  // ---------------------------------------------------------------------------
  // replaceFolder — the fresh page *becomes* the folder's contents.
  //
  // Regression: callers used to do this as clearCacheForFolder followed by a
  // plain cacheEmails. That defeated the body preservation above — the lookup
  // ran against a folder that had just been emptied, so it never found the old
  // row — and every poll that detected a change discarded every cached body in
  // the folder, which BodyPrefetchService then re-downloaded. Doing the delete
  // inside cacheEmails puts it after the preservation lookups and inside the
  // same transaction.
  // ---------------------------------------------------------------------------

  group('cacheEmails(window: const ListingWindow.top())', () {
    test('drops rows the fresh page no longer lists', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [
          _email('stays', body: ''),
          _email('moved-away', body: ''),
        ],
      );

      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('stays', body: '')],
        window: const ListingWindow.top(),
      );

      final rows = await datasource.getCachedEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
      );
      expect(rows.map((e) => e.id), ['stays']);
    });

    test('preserves an existing full body while replacing the folder',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>full content</p>')],
      );

      // The poll's page carries only a preview, exactly as a list fetch does.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
        window: const ListingWindow.top(),
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.body, '<p>full content</p>',
          reason: 'the delete must run after the preservation lookup');
    });

    test('leaves the folder alone when the page is empty', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      // An empty fetch is far more likely a transient — or every message
      // tombstoned by an in-flight mutation — than a genuinely emptied folder,
      // and clearing on it blanks the cache an offline repaint reads from.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: const [],
        window: const ListingWindow.top(),
      );

      final rows = await datasource.getCachedEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
      );
      expect(rows.map((e) => e.id), ['email-1']);
    });

    test('does not touch another folder or another account', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('a', body: '', folderId: 'folder-1')],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-2',
        emails: [_email('b', body: '', folderId: 'folder-2')],
      );
      await datasource.cacheEmails(
        accountId: 'acct-2',
        folderId: 'folder-1',
        emails: [_email('c', body: '', folderId: 'folder-1')],
      );

      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('a2', body: '', folderId: 'folder-1')],
        window: const ListingWindow.top(),
      );

      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'folder-2'))
            .map((e) => e.id),
        ['b'],
      );
      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-2', folderId: 'folder-1'))
            .map((e) => e.id),
        ['c'],
      );
    });
  });

  // A `cached_emails` row is one message *as seen in one folder*, and
  // attachment metadata rides on the list row — so a folder listed since the
  // message was last opened in full holds a copy with an empty attachment list
  // beside copies that have one. Which copy answers `getCachedEmailById` used
  // to be whichever the engine returned first.
  group("a message's per-folder copies disagree about attachments", () {
    // Regression: a Gmail thread whose attachment vanished from the reading
    // pane overnight. The message had been opened in full while a label was
    // the active folder (rich copy), and the next morning's INBOX listing —
    // Gmail lists with `format=metadata`, which carries no payload parts —
    // added a second, thin copy. The unordered `limit(1)` then started
    // answering with the thin one: no chips, and no paperclip on the list row
    // either, since both are read out of this JSON.
    test('the richest copy answers, not whichever row came back first',
        () async {
      // Thin first, so the lean row is the one a bare `limit(1)` finds.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [_email('email-1', body: '')],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'Label_1',
        emails: [
          _email('email-1', body: '<p>full</p>', attachments: [_attachment]),
        ],
      );

      final email = await datasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'email-1');
      expect(email!.attachments, [_attachment]);
      expect(email.hasAttachments, isTrue);
    });

    test('the choice is stable across calls', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [_email('email-1', body: '')],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'Label_1',
        emails: [
          _email('email-1', body: '<p>full</p>', attachments: [_attachment]),
        ],
      );

      for (var i = 0; i < 3; i++) {
        final email = await datasource.getCachedEmailById(
            accountId: 'acct-1', emailId: 'email-1');
        expect(email!.attachments, [_attachment]);
      }
    });

    // The carry-over restored the list but left the flag the thin fetch wrote,
    // so the reading pane drew chips while the list row showed no paperclip.
    test('a thin re-list of the same folder keeps both the list and the flag',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [
          _email('email-1', body: '<p>full</p>', attachments: [_attachment]),
        ],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [_email('email-1', body: '')],
      );

      final email = await datasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'email-1');
      expect(email!.attachments, [_attachment]);
      expect(email.hasAttachments, isTrue);
    });

    // The column is what the copies are ranked by, so a restored copy written
    // with the thin fetch's `false` would rank below an empty one.
    test('the has_attachments column describes the row actually written',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [
          _email('email-1', body: '<p>full</p>', attachments: [_attachment]),
        ],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [_email('email-1', body: '')],
      );

      final row = await (db.select(db.cachedEmails)
            ..where((t) => t.emailId.equals('email-1')))
          .getSingle();
      expect(row.hasAttachments, isTrue);
    });

    // A message that genuinely has none must not be dragged along by a
    // sibling: the carry-over only ever adds what a copy already recorded.
    test('a message with no attachments anywhere stays empty', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [_email('email-1', body: '')],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'Label_1',
        emails: [_email('email-1', body: '<p>full</p>')],
      );

      final email = await datasource.getCachedEmailById(
          accountId: 'acct-1', emailId: 'email-1');
      expect(email!.attachments, isEmpty);
      expect(email.hasAttachments, isFalse);
    });
  });

  group('attachment parse version', () {
    test('a row this version wrote is not stale', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>full</p>')],
      );

      expect(
        await datasource.hasStaleAttachmentParse(
            accountId: 'acct-1', emailId: 'email-1'),
        isFalse,
      );
    });

    test('an unstamped legacy row is stale', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>full</p>')],
      );
      await _stripParseVersion(db, 'acct-1', 'email-1');

      expect(
        await datasource.hasStaleAttachmentParse(
            accountId: 'acct-1', emailId: 'email-1'),
        isTrue,
      );
    });

    test('an uncached email is not stale — there is nothing to repair',
        () async {
      expect(
        await datasource.hasStaleAttachmentParse(
            accountId: 'acct-1', emailId: 'nope'),
        isFalse,
      );
    });

    // The preview-merge above copies the *old* row's attachment metadata
    // forward. Stamping that as current would mark stale metadata fresh and
    // silently cancel the one-time repair, so the old stamp has to travel with
    // it — a poll tick must not "fix" a stale row by touching it.
    test('a thin preview-only re-touch keeps a legacy row stale', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>full</p>')],
      );
      await _stripParseVersion(db, 'acct-1', 'email-1');

      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      expect(
        await datasource.hasStaleAttachmentParse(
            accountId: 'acct-1', emailId: 'email-1'),
        isTrue,
      );
    });

    test('a full-body rewrite clears staleness', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>full</p>')],
      );
      await _stripParseVersion(db, 'acct-1', 'email-1');

      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>refetched</p>')],
      );

      expect(
        await datasource.hasStaleAttachmentParse(
            accountId: 'acct-1', emailId: 'email-1'),
        isFalse,
      );
    });
  });

  group('meeting invite', () {
    EmailModel emailWithInvite(String id, {MeetingInvite? invite}) =>
        EmailModel(
          id: id,
          subject: 'Subject $id',
          from: const EmailAddressModel(address: 'a@b.com'),
          toRecipients: const [],
          ccRecipients: const [],
          bodyPreview: 'preview',
          body: '<p>invite</p>',
          bodyType: EmailBodyType.html,
          isRead: false,
          receivedDateTime: DateTime(2026, 6, 1),
          importance: EmailImportance.normal,
          parentFolderId: 'folder-1',
          meetingInvite: invite ?? MeetingInvite(
            icsData: 'BEGIN:VCALENDAR...',
            meetingStart: DateTime.utc(2026, 6, 15, 14, 0),
            meetingEnd: DateTime.utc(2026, 6, 15, 15, 0),
            location: 'Room 1',
            isAllDay: false,
            type: MeetingEmailType.invitation,
          ),
        );

    // Regression: the meeting-invite fields were dropped by the cache
    // serializer, so the Accept/Decline banner vanished as soon as the invite
    // email was re-served from the local cache (e.g. after an app restart).
    test('round-trips the meeting invite through the cache', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [emailWithInvite('email-1')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );

      expect(cached, isNotNull);
      final invite = cached!.meetingInvite;
      expect(invite, isNotNull);
      expect(invite!.type, MeetingEmailType.invitation);
      expect(invite.icsData, 'BEGIN:VCALENDAR...');
      expect(invite.meetingStart, DateTime.utc(2026, 6, 15, 14, 0));
      expect(invite.meetingEnd, DateTime.utc(2026, 6, 15, 15, 0));
      expect(invite.location, 'Room 1');
      expect(invite.isAllDay, isFalse);
    });

    test("round-trips the spam filter's threat verdict", () async {
      final email = emailWithInvite('email-9');
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [
          EmailModel.fromEntity(Email(
            id: email.id,
            subject: email.subject,
            from: email.from,
            toRecipients: email.toRecipients,
            ccRecipients: email.ccRecipients,
            bodyPreview: email.bodyPreview,
            body: email.body,
            bodyType: email.bodyType,
            isRead: email.isRead,
            receivedDateTime: email.receivedDateTime,
            importance: email.importance,
            parentFolderId: email.parentFolderId,
            threatVerdict: 'phishing',
          )),
        ],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-9',
      );

      expect(cached!.threatVerdict, 'phishing');
    });

    test("round-trips a series invitation's recurrence", () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [
          emailWithInvite(
            'email-1',
            invite: MeetingInvite(
              meetingStart: DateTime.utc(2026, 6, 15, 14, 0),
              recurrence: CalendarRecurrence(
                frequency: RecurrenceFrequency.weekly,
                interval: 2,
                daysOfWeek: const [2, 4],
                endDate: DateTime(2027, 2, 10),
              ),
              isRecurring: true,
            ),
          ),
        ],
      );

      final invite = (await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      ))!
          .meetingInvite!;
      expect(invite.isRecurring, isTrue);
      expect(
        invite.recurrence,
        CalendarRecurrence(
          frequency: RecurrenceFrequency.weekly,
          interval: 2,
          daysOfWeek: const [2, 4],
          endDate: DateTime(2027, 2, 10),
        ),
      );
    });

    // Regression: a poll/list fetch re-touches the row with a thin, ICS-less
    // email. That must not wipe the previously-cached invite, or the banner
    // would vanish on the next poll tick.
    test('preserves the cached invite across a later preview-only write',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [emailWithInvite('email-1')],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.meetingInvite, isNotNull);
      expect(cached.meetingInvite!.type, MeetingEmailType.invitation);
      expect(cached.meetingInvite!.meetingStart,
          DateTime.utc(2026, 6, 15, 14, 0));
    });

    test('leaves meetingInvite null for a non-invite email', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '<p>hi</p>')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );
      expect(cached!.meetingInvite, isNull);
    });
  });

  group('inline attachments', () {
    EmailModel emailWithInline(String id, {String body = '<img src="cid:ii_x">'}) =>
        EmailModel(
          id: id,
          subject: 'Subject $id',
          from: const EmailAddressModel(address: 'a@b.com'),
          toRecipients: const [],
          ccRecipients: const [],
          bodyPreview: 'preview',
          body: body,
          bodyType: EmailBodyType.html,
          isRead: false,
          receivedDateTime: DateTime(2026, 6, 1),
          importance: EmailImportance.normal,
          parentFolderId: 'folder-1',
          inlineAttachments: [
            InlineAttachment(
              contentId: '<ii_x@mail.gmail.com>',
              contentType: 'image/png',
              contentBytes: Uint8List.fromList([9, 8, 7, 6]),
            ),
          ],
        );

    // Regression: inline attachment bytes were dropped by the cache
    // serializer, so any already-opened email re-served from cache rendered
    // its cid: images broken.
    test('round-trips inline attachment bytes through the cache', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [emailWithInline('email-1')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );

      expect(cached, isNotNull);
      expect(cached!.inlineAttachments, hasLength(1));
      final inline = cached.inlineAttachments.first;
      expect(inline.contentId, '<ii_x@mail.gmail.com>');
      expect(inline.contentType, 'image/png');
      expect(inline.contentBytes, equals([9, 8, 7, 6]));
    });

    test('preserves cached inline attachments across a later preview-only '
        'write', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [emailWithInline('email-1')],
      );
      // A subsequent poll/list fetch re-touches the row with preview data only.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'folder-1',
        emails: [_email('email-1', body: '')],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );

      expect(cached!.inlineAttachments, hasLength(1));
      expect(cached.inlineAttachments.first.contentBytes, equals([9, 8, 7, 6]));
    });
  });

  // Which folders a message belongs to is what a folder-scoped delete consults
  // to decide whether it may touch it, and the list pane is frequently served
  // from cache — dropping membership here would put a thread's Sent copies
  // back in range of a delete aimed at the Inbox.
  group('folder membership', () {
    EmailModel emailIn(String id, List<String> folderIds) => EmailModel(
          id: id,
          subject: 'Subject $id',
          from: const EmailAddressModel(address: 'a@b.com'),
          toRecipients: const [],
          ccRecipients: const [],
          bodyPreview: 'preview',
          body: '',
          bodyType: EmailBodyType.text,
          isRead: false,
          receivedDateTime: DateTime(2026, 6, 1),
          importance: EmailImportance.normal,
          parentFolderId: folderIds.first,
          folderIds: folderIds,
        );

    test('round-trips every folder a message is in', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [emailIn('email-1', ['INBOX', 'SENT', 'Label_7'])],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );

      expect(cached!.folderIds, ['INBOX', 'SENT', 'Label_7']);
      expect(cached.isInFolder('SENT'), isTrue);
      expect(cached.isDeletableFrom('INBOX'), isFalse);
    });

    test('survives a later preview-only write', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [emailIn('email-1', ['SENT'])],
      );
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [emailIn('email-1', ['SENT'])],
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );

      expect(cached!.folderIds, ['SENT']);
    });

    // A row cached before membership was recorded has no folderIds. Reading it
    // back as empty is what sends it to the parentFolderId fallback; inventing
    // one would have it claim membership of a folder nobody checked.
    test('a row written before membership existed reads back empty', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [emailIn('email-1', ['INBOX'])],
      );
      final row = await (db.select(db.cachedEmails)
            ..where((t) => t.emailId.equals('email-1')))
          .getSingle();
      final json = jsonDecode(row.encryptedData) as Map<String, dynamic>;
      json.remove('folderIds');
      await (db.update(db.cachedEmails)
            ..where((t) => t.emailId.equals('email-1')))
          .write(CachedEmailsCompanion(encryptedData: Value(jsonEncode(json))));

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-1',
      );

      expect(cached!.folderIds, isEmpty);
      expect(cached.isInFolder('INBOX'), isTrue,
          reason: 'parentFolderId still answers for it');
      expect(cached.isInFolder('SENT'), isFalse);
    });

    // renameCachedEmailId runs when a move mints a new server id. The row's old
    // membership describes where the message no longer is.
    test('a rename onto a new folder replaces the old membership', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'INBOX',
        emails: [emailIn('email-1', ['INBOX'])],
      );

      await datasource.renameCachedEmailId(
        accountId: 'acct-1',
        oldEmailId: 'email-1',
        newEmailId: 'email-2',
        newFolderId: 'archive',
      );

      final cached = await datasource.getCachedEmailById(
        accountId: 'acct-1',
        emailId: 'email-2',
      );

      expect(cached!.folderIds, ['archive']);
      expect(cached.isInFolder('INBOX'), isFalse);
    });
  });

  // Repairs caches written while a message could only be filed under one
  // folder, when caching a folder page moved the thread's copies from elsewhere
  // into it. The rows are all still there — just under the wrong folder — and
  // each one names its own in its payload.
  group('restoreFolderMemberships', () {
    test('files a message back under its own folder', () async {
      // The theft: an Inbox message cached under the Archive listing that
      // expanded its thread.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'archive',
        emails: [_email('email-1', body: '', folderId: 'inbox')],
      );

      expect(
        await datasource.restoreFolderMemberships(accountId: 'acct-1'),
        1,
      );

      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'inbox'))
            .single
            .id,
        'email-1',
      );
      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'archive'))
            .single
            .id,
        'email-1',
        reason: 'the Archive listing really did show it — nothing is removed',
      );
    });

    test('adds nothing for a message already filed under its own folder',
        () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-1', body: '', folderId: 'inbox')],
      );

      expect(
        await datasource.restoreFolderMemberships(accountId: 'acct-1'),
        0,
      );
    });

    test('is a no-op the second time', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'archive',
        emails: [_email('email-1', body: '', folderId: 'inbox')],
      );

      await datasource.restoreFolderMemberships(accountId: 'acct-1');
      expect(
        await datasource.restoreFolderMemberships(accountId: 'acct-1'),
        0,
      );
      expect(
        await datasource.getCachedEmails(
            accountId: 'acct-1', folderId: 'inbox'),
        hasLength(1),
      );
    });

    test('carries the body across to the restored copy', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'archive',
        emails: [
          _email('email-1', body: '<p>read earlier</p>', folderId: 'inbox'),
        ],
      );

      await datasource.restoreFolderMemberships(accountId: 'acct-1');

      // The restored copy is a new *folder* row; the body is keyed by message,
      // so it is the same one both rows resolve to and there is nothing to copy.
      expect(
        (await datasource.getCachedEmails(
                accountId: 'acct-1', folderId: 'inbox'))
            .single
            .id,
        'email-1',
      );
      expect(
        (await datasource.getCachedEmailById(
                accountId: 'acct-1', emailId: 'email-1'))
            ?.body,
        '<p>read earlier</p>',
      );
    });

    // IMAP list rows come straight from the folder query and name no parent.
    test('leaves a message that names no folder of its own alone', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'archive',
        emails: [_email('email-1', body: '').copyWithParent(null)],
      );

      expect(
        await datasource.restoreFolderMemberships(accountId: 'acct-1'),
        0,
      );
    });

    // Gmail names a trashed message's label as its parent — TRASH and SPAM are
    // system labels its parser skips — so restoring one would put deleted mail
    // into a label's cached listing.
    test('leaves a trashed Gmail row where it is', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'TRASH',
        emails: [_email('email-1', body: '', folderId: 'Label_7')],
      );

      expect(
        await datasource.restoreFolderMemberships(accountId: 'acct-1'),
        0,
      );
      expect(
        await datasource.getCachedEmails(
            accountId: 'acct-1', folderId: 'Label_7'),
        isEmpty,
      );
    });

    test('does not reach into another account', () async {
      await datasource.cacheEmails(
        accountId: 'acct-2',
        folderId: 'archive',
        emails: [_email('email-1', body: '', folderId: 'inbox')],
      );

      expect(
        await datasource.restoreFolderMemberships(accountId: 'acct-1'),
        0,
      );
      expect(
        await datasource.getCachedEmails(
            accountId: 'acct-2', folderId: 'inbox'),
        isEmpty,
      );
    });
  });

  // A body belongs to the message, so it is stored once however many folders
  // list it — the same 7.6 MB message used to be held once per folder.
  group('cached_email_details', () {
    test('a message in two folders stores one body, not one per folder',
        () async {
      for (final folder in ['inbox', 'archive']) {
        await datasource.cacheEmails(
          accountId: 'acct-1',
          folderId: folder,
          emails: [_email('email-1', body: '<p>big</p>', folderId: folder)],
        );
      }

      expect((await db.select(db.cachedEmails).get()).length, 2,
          reason: 'one list row per folder');
      expect((await db.select(db.cachedEmailDetails).get()).length, 1,
          reason: 'one body for the message');
    });

    test('a body outlives one folder losing the message', () async {
      for (final folder in ['inbox', 'archive']) {
        await datasource.cacheEmails(
          accountId: 'acct-1',
          folderId: folder,
          emails: [_email('email-1', body: '<p>big</p>', folderId: folder)],
        );
      }

      await datasource.clearCacheForFolder(
          accountId: 'acct-1', folderId: 'inbox');

      expect(
        (await datasource.getCachedEmailById(
                accountId: 'acct-1', emailId: 'email-1'))
            ?.body,
        '<p>big</p>',
        reason: 'archive still lists it',
      );
    });

    // The rows that would leak are the biggest in the cache, so an unreferenced
    // body must not simply sit there.
    test('a body is collected once no folder lists the message', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-1', body: '<p>big</p>')],
      );
      expect((await db.select(db.cachedEmailDetails).get()), hasLength(1));

      await datasource.clearCacheForFolder(
          accountId: 'acct-1', folderId: 'inbox');

      expect(await db.select(db.cachedEmailDetails).get(), isEmpty);
    });

    test('a folder refresh that drops a message collects its body', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-1', body: '<p>big</p>')],
      );

      // The message is gone from the folder as of this refresh.
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-2', body: '')],
        window: const ListingWindow.top(),
      );

      expect(await db.select(db.cachedEmailDetails).get(), isEmpty);
    });

    // A move mints a new id on Graph and IMAP, so without this every move would
    // drop the body of whatever the user had just been reading.
    test('a rename carries the body to the new id', () async {
      await datasource.cacheEmails(
        accountId: 'acct-1',
        folderId: 'inbox',
        emails: [_email('email-1', body: '<p>big</p>')],
      );

      await datasource.renameCachedEmailId(
        accountId: 'acct-1',
        oldEmailId: 'email-1',
        newEmailId: 'email-9',
        newFolderId: 'archive',
      );

      expect(
        (await datasource.getCachedEmailById(
                accountId: 'acct-1', emailId: 'email-9'))
            ?.body,
        '<p>big</p>',
      );
      expect(await db.select(db.cachedEmailDetails).get(), hasLength(1));
    });
  });
}

extension on EmailModel {
  /// Rebuilds the model with no parent folder — the entity's own `copyWith`
  /// only takes isRead.
  EmailModel copyWithParent(String? parentFolderId) => EmailModel(
        id: id,
        subject: subject,
        from: EmailAddressModel(address: from.address, name: from.name),
        toRecipients: const [],
        ccRecipients: const [],
        bodyPreview: bodyPreview,
        body: body,
        bodyType: bodyType,
        isRead: isRead,
        receivedDateTime: receivedDateTime,
        importance: importance,
        parentFolderId: parentFolderId,
      );
}
