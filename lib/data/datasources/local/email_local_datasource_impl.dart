import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import '../../../domain/entities/calendar_recurrence.dart';
import '../../../domain/entities/email.dart';
import '../../../domain/entities/email_address.dart';
import '../../../domain/entities/email_attachment.dart';
import '../../../domain/entities/folder_listing.dart';
import '../../../domain/entities/meeting_invite.dart';
import '../../../domain/entities/inline_attachment.dart';
import '../../database/app_database.dart';
import '../../services/inline_attachment_cache.dart';
import '../../../infrastructure/cache/cache_encryption_service.dart';
import '../../../infrastructure/sync/recent_mutation_store.dart';
import 'email_local_datasource.dart';

class EmailLocalDatasourceImpl implements EmailLocalDatasource {
  const EmailLocalDatasourceImpl({
    required this._database,
    required this._encryption,
    required this._inlineAttachments,
    required this._recentMutations,
  });

  final AppDatabase _database;
  final CacheEncryptionService _encryption;

  /// Inline images are cached on disk next to — but not inside — the SQLite
  /// cache, so removing a row here has to remove that email's files too.
  final InlineAttachmentCache _inlineAttachments;

  /// Read states the user set moments ago, overlaid on every read here.
  ///
  /// The rows cannot be trusted to hold them: [cacheEmails] writes a fetched
  /// copy's `isRead` verbatim, and its callers reconcile, then encrypt, then
  /// write — unordered against [updateEmailReadStatusInCache]. A list fetch
  /// that resolved just before the user clicked lands its stale `isRead` on
  /// top of theirs, and the poller's watched-folder sync has the same window
  /// every cycle. Making every writer wait on every other is not on the table,
  /// so the read side answers with the user's value instead, for as long as it
  /// takes the outbox to drain and the next fetch to bring the server's copy.
  final RecentMutationStore _recentMutations;

  /// Stamped into every row this version writes, and bumped whenever the
  /// attachment-parsing code changes such that rows written before it may hold
  /// wrong attachment metadata. [hasStaleAttachmentParse] compares against it
  /// so those rows are refetched once instead of serving bad metadata forever.
  ///
  /// * 1 — implicit; rows with no stamp at all. The IMAP walks treated every
  ///   `Content-Disposition: inline` part as body-rendered, so a message whose
  ///   attachments are inline *without* a `Content-Id` (Apple Mail photos) was
  ///   cached with `hasAttachments: false` and an empty attachment list. The
  ///   reading-pane path additionally missed attachments declared only via
  ///   `Content-Type; name="x"`.
  /// * 2 — the IMAP header walk numbered parts inside a `message/rfc822` with
  ///   the id of the rfc822 part itself, so every attachment in a *forwarded*
  ///   message shared one id and downloaded the whole forward. The ids are
  ///   what a row stores, so a message read before the fix keeps them: the
  ///   chips look right and every one of them fetches the wrong bytes.
  /// * 3 — a Graph message carrying an `invite.ics` that Exchange never turned
  ///   into a meeting had the parsed invite discarded unless its `METHOD` was
  ///   `PUBLISH`, so it drew no meeting banner at all. The invite is part of the
  ///   row, so a message read before the fix keeps offering no way onto the
  ///   calendar.
  /// * 4 — the invite those rows now carry holds a *title* the ICS parser made
  ///   up ('(No title)') and could not read at all when the sender qualified it
  ///   (`SUMMARY;LANGUAGE=en-AU:`). The title is cached inside the invite, so
  ///   the banner went on adding an event named '(No title)' from a row written
  ///   only moments earlier — the stamp is what a fetched invite is compared
  ///   against, so a fix to the *parse* needs one as much as a fix to the fetch.
  /// * 5 — an email attached in Outlook arrives as a Graph `itemAttachment`,
  ///   whose `name` is the attached message's *subject* and so carries no
  ///   extension. The reading pane decides whether to offer a preview from the
  ///   cached `name`/`contentType`, so a message read before the fix keeps a
  ///   chip that will never preview, however many times it is reopened.
  /// * 6 — a Gmail body split across several `text/html` parts (Apple Mail
  ///   interleaves one per inline image and attachment) was parsed as its
  ///   *last* fragment alone, which is routinely an empty `<blockquote>`
  ///   shell. The row is not empty, so nothing else here would refetch it: a
  ///   non-empty body short-circuits the network for good. The same fragment
  ///   carried none of the body's `cid:` references, so the message's inline
  ///   images were filed as ordinary attachments too.
  /// * 7 — the invite carried no recurrence: neither the ICS `RRULE` nor
  ///   Graph's `eventMessage.recurrence` was read, so a recurring invitation's
  ///   banner showed its first date as if it were the only one. The invite is
  ///   cached in the detail row, so one read before the fix would keep saying
  ///   so.
  static const attachmentParseVersion = 8;

  /// JSON key for [attachmentParseVersion]. Absent on pre-versioning rows,
  /// which read back as version 1.
  static const _parseVersionKey = 'attachmentParseVersion';

  /// The list projection only — no bodies, no inline image bytes.
  ///
  /// This is the hot path: it runs on every folder open, on the UI isolate, and
  /// it decrypts every row it returns. Reading the detail half here is what made
  /// a Sent folder take seconds to paint — see [CachedEmailDetails]. Nothing a
  /// list row draws lives in the detail blob, so nothing is missing; a caller
  /// that needs the body asks for one message ([getCachedEmailById]).
  @override
  Future<List<Email>> getCachedEmails({
    required String accountId,
    required String folderId,
  }) async {
    final rows = await (_database.select(_database.cachedEmails)
          ..where(
            (t) => t.accountId.equals(accountId) & t.folderId.equals(folderId),
          )
          ..orderBy([(t) => OrderingTerm.desc(t.receivedDateTimeMs)]))
        .get();

    final emails = <Email>[];
    for (final row in rows) {
      final plaintext = await _encryption.decrypt(row.encryptedData);
      final json = jsonDecode(plaintext) as Map<String, dynamic>;
      emails.add(_emailFromJson(json));
    }
    return _withRecentReadStates(accountId, emails);
  }

  /// Applies the user's recent read changes over what the rows hold — see
  /// [_recentMutations].
  List<Email> _withRecentReadStates(String accountId, List<Email> emails) {
    final states = _recentMutations.recentReadStates(accountId);
    if (states.isEmpty) return emails;
    return [
      for (final email in emails)
        switch (states[email.id]) {
          null => email,
          final isRead when isRead == email.isRead => email,
          final isRead => email.copyWith(isRead: isRead),
        },
    ];
  }

  @override
  Future<void> cacheEmails({
    required String accountId,
    required String folderId,
    required List<Email> emails,
    ListingWindow? window,
  }) async {
    // An empty page never rewrites anything — and with a [window] it must
    // not *clear* anything either. An empty fetch is far more likely a
    // transient (or every message tombstoned by an in-flight mutation) than a
    // genuinely emptied folder, and clearing on it blanks the cache the app
    // repaints from offline. Callers used to guard this individually; it lives
    // here so every caller gets it.
    if (emails.isEmpty) {
      if (window != null && !window.dateOrdered) return;
      // Except for what a page further down says about the coverage: listed
      // empty, the folder ends above it. Only the coverage hears that —
      // nothing is deleted on an empty answer.
      if (window != null && !window.isTop) {
        await _database.transaction(() async {
          await _advanceCoverage(
            accountId,
            folderId,
            await _coverageRow(accountId, folderId),
            // The window's own start, not "the end": a page the server
            // listed in full can arrive empty because reconciliation took
            // every row (all of them deleted or moved, still draining).
            ListingWindow.continuing(from: window.from, to: window.to!),
            false,
          );
        });
      }
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;

    // Encrypt all emails concurrently before opening the batch transaction.
    //
    // A list/poll fetch carries only a preview — empty body, no attachments, no
    // ICS — and must never clobber a message already cached in full from a prior
    // open. The body, its inline images and the invite look after themselves now:
    // they live in their own table keyed by message ([CachedEmailDetails]), so a
    // thin fetch writes no detail row and the existing one stands.
    //
    // Attachment metadata is the exception, because it is on the list row (see
    // [_listJson] for why) and a thin fetch would write it back empty. It is
    // carried over, with the parse stamp that describes it — stamping a thin
    // re-touch as current would mark stale metadata fresh and silently cancel
    // the one-time repair in [hasStaleAttachmentParse].
    final companions = await Future.wait(emails.map((email) async {
      var json = _listJson(email);
      // A thin fetch, and one this message has already been cached in full from:
      // a detail row is the record of that, standing in for the "did the old row
      // carry a body" test this used to make by decrypting it.
      if (email.body.isEmpty && await _hasDetailRow(accountId, email.id)) {
        // Any folder's copy will do: they all hold the same message, and this
        // reads only the small list projection.
        final existing = await _anyCachedRow(accountId, email.id);
        if (existing != null) {
          final old =
              jsonDecode(await _encryption.decrypt(existing.encryptedData))
                  as Map<String, dynamic>;
          final oldAttachments =
              old['attachments'] as List<dynamic>? ?? const [];
          json = {
            ...json,
            // The flag travels with the list, or the carry-over restores the
            // reading pane's chips while leaving the list row's paperclip off:
            // both are read out of this JSON, and the thin fetch set it false.
            if (oldAttachments.isNotEmpty) ...{
              'attachments': oldAttachments,
              'hasAttachments': true,
            },
            _parseVersionKey: old[_parseVersionKey],
          };
        }
      }

      // The same rule as the attachment carry-over above, for the field the
      // list groups by: a copy that names no conversation must not blank a row
      // that already knows its thread. Every provider's *listing* carries one,
      // so this lookup is not on the folder-load path in practice — it is the
      // single-message fetch (`EmailRepositoryImpl.getEmail`, which files its
      // result under the message's own parent folder) that can arrive without
      // one, from a provider path that rebuilt its model and dropped it. The
      // column is read straight off the row, so nothing is decrypted for it.
      var conversationId = email.conversationId;
      if (conversationId == null) {
        conversationId = (await _anyCachedRow(accountId, email.id))
            ?.conversationId;
        if (conversationId != null) {
          json = {...json, 'conversationId': conversationId};
        }
      }

      final encryptedData = await _encryption.encrypt(jsonEncode(json));
      final detail = _hasDetail(email)
          ? await _encryption.encrypt(jsonEncode(_detailJson(email)))
          : null;
      return (
        row: CachedEmailsCompanion.insert(
          emailId: email.id,
          accountId: accountId,
          folderId: folderId,
          isRead: email.isRead,
          // Off [json], not [email]: the carry-over above may have put an
          // attachment list back that this thin fetch never carried, and the
          // column is what [_anyCachedRow] ranks the copies by — written from
          // the thin value it would rank a restored copy below an empty one.
          hasAttachments:
              json['hasAttachments'] as bool? ?? email.hasAttachments,
          receivedDateTimeMs: email.receivedDateTime.millisecondsSinceEpoch,
          conversationId: Value(conversationId),
          cachedAtMs: now,
          encryptedData: encryptedData,
        ),
        detail: detail == null
            ? null
            : CachedEmailDetailsCompanion.insert(
                emailId: email.id,
                accountId: accountId,
                encryptedDetail: detail,
              ),
      );
    }));

    Future<void> insertAll() => _database.batch((batch) {
          for (final companion in companions) {
            batch.insert(
              _database.cachedEmails,
              companion.row,
              mode: InsertMode.insertOrReplace,
            );
            final detail = companion.detail;
            if (detail != null) {
              batch.insert(
                _database.cachedEmailDetails,
                detail,
                mode: InsertMode.insertOrReplace,
              );
            }
          }
        });

    if (window == null || (!window.dateOrdered && !window.isTop)) {
      await insertAll();
      return;
    }

    if (!window.dateOrdered) {
      // A listing out of date order (IMAP, by UID): its top page stands for
      // the folder, as every first page did before windows, and nothing is
      // vouched for beyond it — see [ListingWindow.dateOrdered].
      await _database.transaction(() async {
        await (_database.delete(_database.cachedEmails)
              ..where((t) =>
                  t.accountId.equals(accountId) & t.folderId.equals(folderId)))
            .go();
        await insertAll();
        await _pruneOrphanDetails();
        await (_database.delete(_database.folderCoverages)
              ..where((t) =>
                  t.accountId.equals(accountId) & t.folderId.equals(folderId)))
            .go();
      });
      return;
    }

    // The delete runs *after* the preservation lookups above and inside the
    // same transaction as the inserts. Doing it the other way round — the
    // caller clearing the folder and then calling cacheEmails — is what made
    // the preservation above dead code: the lookup found nothing, so every
    // refresh blanked every cached body in the folder and BodyPrefetchService
    // re-downloaded them.
    await _database.transaction(() async {
      final coverage = await _coverageRow(accountId, folderId);
      // Asked before the delete: whether this top page joins onto the rows
      // the cache already held, which is what lets the coverage below it
      // stand.
      final joins = window.isTop &&
          window.from != null &&
          await _holdsListedRowInWindow(accountId, folderId, window);
      await _deleteWindow(accountId, folderId, window);
      await insertAll();
      // A message that has dropped out of this folder and is in no other one
      // takes its body with it. Without this the rows that leak are precisely
      // the largest in the cache — see [_pruneOrphanDetails].
      await _pruneOrphanDetails();
      await _advanceCoverage(accountId, folderId, coverage, window, joins);
    });
  }

  /// Drops the folder's rows inside [window] — the page about to be inserted
  /// is the truth about that stretch.
  ///
  /// A date-ordered page carries whole threads, so it leaves alone a thread that also has
  /// rows *outside* the window: those belong to a window that will answer for
  /// them, and the page may not list the thread at all (Gmail dates a thread by
  /// its latest message, so a long one's old messages sit in a lower page's
  /// date range while the thread itself is listed at the top; a Graph thread's
  /// Sent reply can be newer than the folder message that lists it). Without
  /// this the top page deleted the Sent copy of every older thread replied to
  /// since, and nothing below the top ever put it back.
  Future<void> _deleteWindow(
    String accountId,
    String folderId,
    ListingWindow window,
  ) {
    final from = window.from?.millisecondsSinceEpoch;
    final to = window.to?.millisecondsSinceEpoch;
    final range = StringBuffer();
    final vars = <Variable<Object>>[
      Variable<String>(accountId),
      Variable<String>(folderId),
    ];
    if (from != null) {
      range.write(' AND received_date_time_ms >= ?');
      vars.add(Variable<int>(from));
    }
    if (to != null) {
      range.write(' AND received_date_time_ms <= ?');
      vars.add(Variable<int>(to));
    }
    var straddle = '';
    if (from != null || to != null) {
      final outside = [
        if (from != null) 'o.received_date_time_ms < ?',
        if (to != null) 'o.received_date_time_ms > ?',
      ].join(' OR ');
      straddle = ' AND (conversation_id IS NULL OR conversation_id NOT IN ('
          'SELECT o.conversation_id FROM cached_emails o '
          'WHERE o.account_id = ? AND o.folder_id = ? '
          'AND o.conversation_id IS NOT NULL AND ($outside)))';
      vars
        ..add(Variable<String>(accountId))
        ..add(Variable<String>(folderId));
      if (from != null) vars.add(Variable<int>(from));
      if (to != null) vars.add(Variable<int>(to));
    }
    return _database.customUpdate(
      'DELETE FROM cached_emails WHERE account_id = ? AND folder_id = ?'
      '$range$straddle',
      variables: vars,
      updates: {_database.cachedEmails},
      updateKind: UpdateKind.delete,
    );
  }

  /// Whether the folder already holds a row, dated inside [window], that the
  /// server listed on this page — proof the page overlaps what the cache held
  /// rather than sitting above a stretch nothing has listed.
  ///
  /// Only the server's own ids count ([ListingWindow.listedIds]): a moved
  /// message put back by reconciliation is already cached by construction, and
  /// counting it would vouch for a gap.
  Future<bool> _holdsListedRowInWindow(
    String accountId,
    String folderId,
    ListingWindow window,
  ) async {
    final ids = window.listedIds.toList();
    final from = window.from!.millisecondsSinceEpoch;
    for (var i = 0; i < ids.length; i += 500) {
      final chunk = ids.sublist(i, min(i + 500, ids.length));
      final row = await (_database.selectOnly(_database.cachedEmails)
            ..addColumns([_database.cachedEmails.emailId])
            ..where(_database.cachedEmails.accountId.equals(accountId) &
                _database.cachedEmails.folderId.equals(folderId) &
                _database.cachedEmails.receivedDateTimeMs
                    .isBiggerOrEqualValue(from) &
                _database.cachedEmails.emailId.isIn(chunk))
            ..limit(1))
          .getSingleOrNull();
      if (row != null) return true;
    }
    return false;
  }

  /// Moves the folder's coverage for a page written over [window].
  ///
  /// - A top page that reached the end of the folder covers all of it.
  /// - A top page that joins onto the cached rows keeps what lay below it.
  /// - A top page that does not (more new mail arrived than one page holds,
  ///   in a folder nothing listed meanwhile) vouches only for itself: the
  ///   older rows stay cached, but they sit below a stretch no listing has
  ///   seen, and showing them as the folder's continuation would hide it.
  /// - A page further down extends the coverage only if it starts at or above
  ///   the coverage's edge; a page below a gap moves nothing.
  Future<void> _advanceCoverage(
    String accountId,
    String folderId,
    FolderCoverageRow? row,
    ListingWindow window,
    bool joins,
  ) async {
    final from = window.from?.millisecondsSinceEpoch;
    final wasComplete = row?.complete ?? false;
    final coveredFrom = row?.coveredFromMs;
    int? nextFrom = coveredFrom;
    var nextComplete = wasComplete;
    if (window.isTop) {
      if (from == null) {
        nextComplete = true;
        nextFrom = null;
      } else if (joins && (wasComplete || coveredFrom != null)) {
        if (!wasComplete) nextFrom = min(coveredFrom!, from);
      } else {
        nextComplete = false;
        nextFrom = from;
      }
    } else if (!wasComplete &&
        coveredFrom != null &&
        window.to!.millisecondsSinceEpoch >= coveredFrom) {
      if (from == null) {
        nextComplete = true;
        nextFrom = null;
      } else {
        nextFrom = min(coveredFrom, from);
      }
    }
    if (row != null &&
        nextFrom == coveredFrom &&
        nextComplete == wasComplete) {
      return;
    }
    await _database.into(_database.folderCoverages).insertOnConflictUpdate(
          FolderCoveragesCompanion.insert(
            accountId: accountId,
            folderId: folderId,
            coveredFromMs: Value(nextFrom),
            complete: Value(nextComplete),
            lastFullPassMs: Value(row?.lastFullPassMs),
            walkBeforeMs: Value(row?.walkBeforeMs),
            walkOffset: Value(row?.walkOffset ?? 0),
            walkWindowEndMs: Value(row?.walkWindowEndMs),
            walkFull: Value(row?.walkFull ?? false),
          ),
        );
  }

  Future<FolderCoverageRow?> _coverageRow(String accountId, String folderId) =>
      (_database.select(_database.folderCoverages)
            ..where((t) =>
                t.accountId.equals(accountId) & t.folderId.equals(folderId)))
          .getSingleOrNull();

  @override
  Future<FolderCoverage> getFolderCoverage({
    required String accountId,
    required String folderId,
  }) async {
    final row = await _coverageRow(accountId, folderId);
    if (row == null) return const FolderCoverage();
    return FolderCoverage(
      coveredFrom: row.coveredFromMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row.coveredFromMs!),
      complete: row.complete,
      lastFullPassAt: row.lastFullPassMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row.lastFullPassMs!),
    );
  }

  @override
  Future<List<String>> getCoveredFolderIds(String accountId) async {
    final rows = await (_database.select(_database.folderCoverages)
          ..where((t) => t.accountId.equals(accountId)))
        .get();
    return [for (final r in rows) r.folderId];
  }

  @override
  Future<FolderWalk?> getFolderWalk({
    required String accountId,
    required String folderId,
  }) async {
    final row = await _coverageRow(accountId, folderId);
    final before = row?.walkBeforeMs;
    final windowEnd = row?.walkWindowEndMs;
    if (row == null || before == null || windowEnd == null) return null;
    return FolderWalk(
      before: DateTime.fromMillisecondsSinceEpoch(before),
      offset: row.walkOffset,
      windowEnd: DateTime.fromMillisecondsSinceEpoch(windowEnd),
      full: row.walkFull,
    );
  }

  @override
  Future<void> saveFolderWalk({
    required String accountId,
    required String folderId,
    FolderWalk? walk,
    DateTime? finishedFullPass,
  }) async {
    await _database.transaction(() async {
      final row = await _coverageRow(accountId, folderId);
      await _database.into(_database.folderCoverages).insertOnConflictUpdate(
            FolderCoveragesCompanion.insert(
              accountId: accountId,
              folderId: folderId,
              coveredFromMs: Value(row?.coveredFromMs),
              complete: Value(row?.complete ?? false),
              lastFullPassMs: Value(
                  finishedFullPass?.millisecondsSinceEpoch ??
                      row?.lastFullPassMs),
              walkBeforeMs: Value(walk?.before.millisecondsSinceEpoch),
              walkOffset: Value(walk?.offset ?? 0),
              walkWindowEndMs: Value(walk?.windowEnd.millisecondsSinceEpoch),
              walkFull: Value(walk?.full ?? false),
            ),
          );
    });
  }

  @override
  Future<CachedWindow> getCachedWindow({
    required String accountId,
    required String folderId,
    DateTime? from,
    CacheCursor? after,
    int? limitThreads,
  }) async {
    // Threads are keyed and dated in SQL, so only the rows of the threads in
    // the window are decrypted. Ordered by (date, key) so a window boundary
    // between two threads dated to the same millisecond loses neither.
    final where = StringBuffer();
    final vars = <Variable<Object>>[
      Variable<String>(accountId),
      Variable<String>(folderId),
    ];
    if (from != null) {
      where.write(' AND mx >= ?');
      vars.add(Variable<int>(from.millisecondsSinceEpoch));
    }
    if (after != null) {
      final ms = after.threadDate.millisecondsSinceEpoch;
      where.write(' AND (mx < ? OR (mx = ? AND k < ?))');
      vars
        ..add(Variable<int>(ms))
        ..add(Variable<int>(ms))
        ..add(Variable<String>(after.threadKey));
    }
    vars
      ..add(Variable<int>(limitThreads ?? -1))
      ..add(Variable<String>(accountId))
      ..add(Variable<String>(folderId));
    final rows = await _database.customSelect(
      'WITH t AS ('
      'SELECT COALESCE(conversation_id, email_id) AS k, '
      'MAX(received_date_time_ms) AS mx FROM cached_emails '
      'WHERE account_id = ? AND folder_id = ? GROUP BY k'
      '), w AS (SELECT k, mx FROM t WHERE 1 = 1$where '
      'ORDER BY mx DESC, k DESC LIMIT ?) '
      'SELECT ce.*, w.mx AS w_mx, w.k AS w_k FROM cached_emails ce '
      'JOIN w ON COALESCE(ce.conversation_id, ce.email_id) = w.k '
      'WHERE ce.account_id = ? AND ce.folder_id = ? '
      'ORDER BY ce.received_date_time_ms DESC',
      variables: vars,
      readsFrom: {_database.cachedEmails},
    ).get();

    CacheCursor? last;
    final threads = <String>{};
    final emails = <Email>[];
    for (final r in rows) {
      final mx = r.read<int>('w_mx');
      final k = r.read<String>('w_k');
      threads.add(k);
      if (last == null ||
          mx < last.threadDate.millisecondsSinceEpoch ||
          (mx == last.threadDate.millisecondsSinceEpoch &&
              k.compareTo(last.threadKey) < 0)) {
        last = CacheCursor(
          threadDate: DateTime.fromMillisecondsSinceEpoch(mx),
          threadKey: k,
        );
      }
      final row = _database.cachedEmails.map(r.data);
      final plaintext = await _encryption.decrypt(row.encryptedData);
      emails.add(
          _emailFromJson(jsonDecode(plaintext) as Map<String, dynamic>));
    }
    final more = limitThreads != null && threads.length >= limitThreads;
    return CachedWindow(
      emails: _withRecentReadStates(accountId, emails),
      next: more ? last : null,
    );
  }

  @override
  Future<Email?> getCachedEmailById({
    required String accountId,
    required String emailId,
  }) async {
    final row = await _anyCachedRow(accountId, emailId);
    if (row == null) return null;

    final plaintext = await _encryption.decrypt(row.encryptedData);
    final json = jsonDecode(plaintext) as Map<String, dynamic>;
    final email = _emailFromJson(
      json,
      detail: await _detailFor(accountId, emailId),
    );
    return _withRecentReadStates(accountId, [email]).single;
  }

  @override
  Future<Set<String>> getCachedFolderIdsOf({
    required String accountId,
    required String emailId,
  }) async {
    final query = _database.selectOnly(_database.cachedEmails)
      ..addColumns([_database.cachedEmails.folderId])
      ..where(_database.cachedEmails.accountId.equals(accountId) &
          _database.cachedEmails.emailId.equals(emailId));
    final rows = await query.get();
    return {
      for (final row in rows) row.read(_database.cachedEmails.folderId)!,
    };
  }

  /// Whether [emailId] has a detail row — i.e. has ever been fetched in full.
  ///
  /// Deliberately does not decrypt it: the answer is the row's existence, and
  /// this runs once per message on the write path, where the blob is the very
  /// thing not worth touching.
  Future<bool> _hasDetailRow(String accountId, String emailId) async {
    final row = await (_database.selectOnly(_database.cachedEmailDetails)
          ..addColumns([_database.cachedEmailDetails.emailId])
          ..where(_database.cachedEmailDetails.accountId.equals(accountId) &
              _database.cachedEmailDetails.emailId.equals(emailId))
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }

  /// The decrypted detail half of [emailId], or null if none is cached.
  ///
  /// One row per message rather than per folder, so this is the same answer
  /// whichever folder listing the caller came from.
  Future<Map<String, dynamic>?> _detailFor(
    String accountId,
    String emailId,
  ) async {
    final row = await (_database.select(_database.cachedEmailDetails)
          ..where((t) =>
              t.accountId.equals(accountId) & t.emailId.equals(emailId)))
        .getSingleOrNull();
    if (row == null) return null;
    return jsonDecode(await _encryption.decrypt(row.encryptedDetail))
        as Map<String, dynamic>;
  }

  /// Rows [restoreFolderMemberships] must not read a home folder off.
  ///
  /// Gmail's parser names a trashed message's *label* as its parent, because
  /// TRASH and SPAM are system labels it skips — so restoring one would put
  /// deleted mail into a label's cached listing, which is exactly what the
  /// listings exclude. Every other provider files a deleted message under the
  /// same folder its payload names, so it is skipped by the "already there"
  /// test instead and needs no id here. No Graph folder id or IMAP path this
  /// app has seen can collide with these two.
  static const _excludedFromRestore = {'TRASH', 'SPAM'};

  @override
  Future<int> restoreFolderMemberships({required String accountId}) async {
    final rows = await (_database.select(_database.cachedEmails)
          ..where((t) => t.accountId.equals(accountId)))
        .get();
    if (rows.isEmpty) return 0;

    // Which folders each message is already filed under. Doubles as the record
    // of what this pass has queued, so a message with several rows — or two
    // rows naming the same home folder — is only added once.
    final filedUnder = <String, Set<String>>{};
    for (final row in rows) {
      (filedUnder[row.emailId] ??= <String>{}).add(row.folderId);
    }

    final additions = <CachedEmailsCompanion>[];
    for (final row in rows) {
      if (_excludedFromRestore.contains(row.folderId)) continue;
      final json = jsonDecode(await _encryption.decrypt(row.encryptedData))
          as Map<String, dynamic>;
      final home = json['parentFolderId'] as String?;
      if (home == null || home.isEmpty) continue;
      if (!filedUnder[row.emailId]!.add(home)) continue;

      // The payload is copied across verbatim: it is the same message, so
      // re-encrypting it would only spend time producing the same row.
      additions.add(CachedEmailsCompanion.insert(
        emailId: row.emailId,
        accountId: accountId,
        folderId: home,
        isRead: row.isRead,
        hasAttachments: row.hasAttachments,
        receivedDateTimeMs: row.receivedDateTimeMs,
        conversationId: Value(row.conversationId),
        cachedAtMs: row.cachedAtMs,
        encryptedData: row.encryptedData,
      ));
    }
    if (additions.isEmpty) return 0;

    await _database.batch((batch) => batch.insertAll(
          _database.cachedEmails,
          additions,
          mode: InsertMode.insertOrIgnore,
        ));
    return additions.length;
  }

  /// The key a listing with no folder is filed under — `EmailListBloc` and
  /// `EmailRepositoryImpl` both use it, and it is a real key rather than
  /// residue, so it is never pruned as a foreign folder.
  static const _defaultFolderKey = '__DEFAULT__';

  /// How many message ids one delete statement names. The folder ids beside
  /// them are not chunked and need not be: they are the folder keys this
  /// account's cache holds that its folder tree does not, which is a handful at
  /// the very most — one, in every case this pass was written for.
  static const _pruneChunk = 400;

  @override
  Future<int> pruneForeignFolderRows({
    required String accountId,
    required Set<String> knownFolderIds,
  }) async {
    // An unknown folder tree is not an empty one. A fetch that failed, or an
    // account whose folders have not been listed yet, must prune nothing.
    if (knownFolderIds.isEmpty) return 0;

    // Ids and folder keys only — the payload is the bulk of a row and none of
    // this decrypts anything.
    final query = _database.selectOnly(_database.cachedEmails)
      ..addColumns([
        _database.cachedEmails.emailId,
        _database.cachedEmails.folderId,
      ])
      ..where(_database.cachedEmails.accountId.equals(accountId));
    final rows = await query
        .map((r) => (
              emailId: r.read(_database.cachedEmails.emailId)!,
              folderId: r.read(_database.cachedEmails.folderId)!,
            ))
        .get();

    bool isKnown(String folderId) =>
        folderId == _defaultFolderKey || knownFolderIds.contains(folderId);

    // A message is only droppable from a foreign folder while a known folder
    // still lists it. Anything else is the only copy there is, however oddly it
    // is filed, and is left alone — see [pruneForeignFolderRows].
    final filedSomewhereKnown = <String>{
      for (final row in rows)
        if (isKnown(row.folderId)) row.emailId,
    };
    final doomed = <String>{
      for (final row in rows)
        if (!isKnown(row.folderId) && filedSomewhereKnown.contains(row.emailId))
          row.emailId,
    };
    if (doomed.isEmpty) return 0;

    final foreignFolderIds = <String>{
      for (final row in rows)
        if (!isKnown(row.folderId)) row.folderId,
    }.toList();

    var deleted = 0;
    final ids = doomed.toList();
    for (var i = 0; i < ids.length; i += _pruneChunk) {
      final chunk = ids.sublist(i, min(i + _pruneChunk, ids.length));
      deleted += await (_database.delete(_database.cachedEmails)
            ..where((t) =>
                t.accountId.equals(accountId) &
                t.folderId.isIn(foreignFolderIds) &
                t.emailId.isIn(chunk)))
          .go();
    }
    return deleted;
  }

  /// The best cached copy of [emailId], whichever folder listing it was filed
  /// under.
  ///
  /// A message appears once per folder it was listed in (see [CachedEmails]).
  /// The body no longer distinguishes them — it lives once per message in
  /// [CachedEmailDetails] — but **attachment metadata still does**: it rides on
  /// the list row (see [_listJson]), and a list/poll fetch carries none, so a
  /// folder re-listed since the message was last opened in full holds a copy
  /// with an empty attachment list beside copies that have one. This used to
  /// take whichever row the engine happened to return first, on the premise
  /// that the copies disagreed about nothing but read state. They do, and the
  /// unordered `limit(1)` meant the reading pane's chips and the list's
  /// paperclip came and went with the arbitrary pick: a folder listing adding a
  /// second, thinner copy was enough to lose a message's attachments on screen
  /// while another folder's copy still held them.
  ///
  /// So the richest copy wins, decided in SQL off the `has_attachments` column
  /// rather than by decrypting each copy in turn — [cacheEmails] and
  /// [upgradeCachedEmailBody] both write that column from the same JSON the
  /// chips are read out of, so it answers for the payload without the blob
  /// being touched. The sort is over the handful of rows one message has, so
  /// it costs nothing that the column is not itself indexed; the primary key
  /// still serves the lookup. `cached_at` breaks the remaining tie, making the
  /// choice stable across calls instead of merely likely.
  Future<CachedEmail?> _anyCachedRow(String accountId, String emailId) =>
      (_database.select(_database.cachedEmails)
            ..where((t) =>
                t.accountId.equals(accountId) & t.emailId.equals(emailId))
            ..orderBy([
              (t) => OrderingTerm.desc(t.hasAttachments),
              (t) => OrderingTerm.desc(t.cachedAtMs),
            ])
            ..limit(1))
          .getSingleOrNull();

  @override
  Future<void> upgradeCachedEmailBody({
    required String accountId,
    required Email email,
  }) async {
    // The encrypt is inside the transaction, unlike cacheEmails' batch — this
    // updates rows that are already there, and doing it beforehand would reopen
    // the very gap the transaction exists to close.
    await _database.transaction(() async {
      final rows = await (_database.select(_database.cachedEmails)
            ..where((t) =>
                t.accountId.equals(accountId) & t.emailId.equals(email.id)))
          .get();
      // Deleted, junked or moved while the body was being fetched. Writing it
      // would put the message the user just got rid of back in the folder.
      if (rows.isEmpty) return;

      final now = DateTime.now().millisecondsSinceEpoch;

      // The body, its inline images and the attachment metadata belong to the
      // message, so they are written once here no matter how many folders hold a
      // copy — this is the write that used to be repeated per folder, carrying
      // the same megabytes each time.
      await _database
          .into(_database.cachedEmailDetails)
          .insertOnConflictUpdate(CachedEmailDetailsCompanion.insert(
            emailId: email.id,
            accountId: accountId,
            encryptedDetail:
                await _encryption.encrypt(jsonEncode(_detailJson(email))),
          ));

      for (final row in rows) {
        // Applied to the entity, not just the column: the row is read back out
        // of the encrypted JSON (see [getCachedEmailById]), so setting the
        // column alone would leave the stale flag as the one the reading pane
        // sees. Per copy, because each folder's row carries its own read state.
        //
        // This write *enriches* a row — a single-message fetch carrying a body
        // over a row listed without one — so it must never subtract. A fetched
        // copy that names no conversation keeps the row's own: the grouping key
        // going missing splits the message out of its thread on the list until
        // something re-lists the folder, and nothing about fetching a body can
        // make a known thread membership unknown.
        final merged = email.copyWith(
          isRead: row.isRead,
          conversationId: email.conversationId ?? row.conversationId,
        );
        final encryptedData =
            await _encryption.encrypt(jsonEncode(_listJson(merged)));
        await (_database.update(_database.cachedEmails)
              ..where((t) =>
                  t.accountId.equals(accountId) &
                  t.emailId.equals(email.id) &
                  t.folderId.equals(row.folderId)))
            .write(CachedEmailsCompanion(
              hasAttachments: Value(merged.hasAttachments),
              receivedDateTimeMs:
                  Value(merged.receivedDateTime.millisecondsSinceEpoch),
              conversationId: Value(merged.conversationId),
              cachedAtMs: Value(now),
              encryptedData: Value(encryptedData),
            ));
      }
    });
  }

  @override
  Future<bool> hasStaleAttachmentParse({
    required String accountId,
    required String emailId,
  }) async {
    final row = await _anyCachedRow(accountId, emailId);
    if (row == null) return false;

    // The stamp is read off the list row, and answers for the **detail** row
    // too — the meeting invite parsed out of an attached `.ics` lives there, and
    // is as much a product of the attachment parse as the metadata here is.
    //
    // That holds because nothing writes one half at a newer stamp than the
    // other. `cacheEmails` and `upgradeCachedEmailBody` write both together;
    // `updateCachedEmailFields` patches read/flag into the decrypted JSON and
    // leaves the stamp alone; and a thin preview re-touch deliberately carries
    // the *old* stamp forward (see [cacheEmails]) rather than declaring itself
    // current. Reading the detail row here instead would mean decrypting the
    // body and every inline image on every cached open just to fetch an int.
    //
    // [_anyCachedRow] answers with the *richest* copy, which is the right one
    // to trust here: the copy carrying the attachment metadata is the copy
    // whose stamp describes how that metadata was parsed. A carried-over copy
    // deliberately holds the older stamp while a thin sibling holds the
    // current one, so the message reports stale and takes its one repair
    // round-trip — which is the repair firing where it is meant to, not a
    // copy talking over the one that matters.
    final json = jsonDecode(await _encryption.decrypt(row.encryptedData))
        as Map<String, dynamic>;
    final version = json[_parseVersionKey] as int? ?? 1;
    return version < attachmentParseVersion;
  }

  @override
  Future<void> renameCachedEmailId({
    required String accountId,
    required String oldEmailId,
    required String newEmailId,
    required String newFolderId,
  }) async {
    await _database.transaction(() async {
      // The message may be cached under more than one folder; the move collapses
      // every copy into the destination, which is the whole of where it now is.
      final row = await _anyCachedRow(accountId, oldEmailId);
      if (row == null) return;

      final plaintext = await _encryption.decrypt(row.encryptedData);
      final json = jsonDecode(plaintext) as Map<String, dynamic>;
      json['id'] = newEmailId;
      json['parentFolderId'] = newFolderId;
      // The move landed it somewhere else, so its old membership is wrong. This
      // runs for single-folder providers (a move on Graph/IMAP mints a new id),
      // where the destination is the whole of it.
      json['folderIds'] = [newFolderId];
      final encryptedData = await _encryption.encrypt(jsonEncode(json));

      // The body and its inline images move with the message: the rename is the
      // same mail under a new id, so re-fetching them would be pure waste — and
      // on Graph/IMAP, where a move mints a new id, every move would otherwise
      // drop the body of whatever the user had just been reading.
      final detail = await (_database.select(_database.cachedEmailDetails)
            ..where((t) =>
                t.accountId.equals(accountId) & t.emailId.equals(oldEmailId)))
          .getSingleOrNull();

      // A row may already exist at newEmailId (e.g. a delta sync landed it
      // first) — clear it so the rename doesn't collide on the primary key.
      await (_database.delete(_database.cachedEmails)
            ..where((t) =>
                t.accountId.equals(accountId) & t.emailId.equals(newEmailId)))
          .go();
      await (_database.delete(_database.cachedEmails)
            ..where((t) =>
                t.accountId.equals(accountId) & t.emailId.equals(oldEmailId)))
          .go();
      await (_database.delete(_database.cachedEmailDetails)
            ..where((t) =>
                t.accountId.equals(accountId) &
                t.emailId.isIn([oldEmailId, newEmailId])))
          .go();
      if (detail != null) {
        await _database.into(_database.cachedEmailDetails).insert(
              CachedEmailDetailsCompanion.insert(
                emailId: newEmailId,
                accountId: accountId,
                encryptedDetail: detail.encryptedDetail,
              ),
            );
      }
      await _database.into(_database.cachedEmails).insert(
            CachedEmailsCompanion.insert(
              emailId: newEmailId,
              accountId: accountId,
              folderId: newFolderId,
              isRead: row.isRead,
              hasAttachments: row.hasAttachments,
              receivedDateTimeMs: row.receivedDateTimeMs,
              conversationId: Value(row.conversationId),
              cachedAtMs: DateTime.now().millisecondsSinceEpoch,
              encryptedData: encryptedData,
            ),
          );
    });
  }

  /// Drops detail blobs no [CachedEmails] row refers to any more.
  ///
  /// A detail row is keyed by message and a list row by message *and folder*, so
  /// removing a folder's rows — or one copy of a message — cannot decide on its
  /// own whether the body is still wanted. One statement afterwards can: the
  /// body outlives every copy or none of them. Without this the biggest rows in
  /// the cache would be exactly the ones that never get collected.
  Future<void> _pruneOrphanDetails() => _database.customStatement(
        'DELETE FROM cached_email_details WHERE NOT EXISTS ('
        'SELECT 1 FROM cached_emails e '
        'WHERE e.email_id = cached_email_details.email_id '
        'AND e.account_id = cached_email_details.account_id)',
      );

  @override
  Future<void> clearCacheForAccount(String accountId) async {
    await (_database.delete(_database.cachedEmails)
          ..where((t) => t.accountId.equals(accountId)))
        .go();
    await (_database.delete(_database.cachedEmailDetails)
          ..where((t) => t.accountId.equals(accountId)))
        .go();
    await (_database.delete(_database.folderCoverages)
          ..where((t) => t.accountId.equals(accountId)))
        .go();
    // The inline cache is keyed by email id alone, so there is no per-account
    // subset to target. Dropping all of it only costs a re-write on next view,
    // and this runs on account removal / an explicit "clear cached mail".
    await _inlineAttachments.clear();
  }

  // Deliberately does not touch the inline attachment cache: EmailListBloc
  // calls this on every successful folder refresh, immediately before writing
  // the fresh page back, so evicting here would throw the images away on each
  // poll. Genuinely removed emails come through deleteEmailFromCache; anything
  // else is caught by InlineAttachmentCache.prune on startup.
  @override
  Future<void> clearCacheForFolder({
    required String accountId,
    required String folderId,
  }) async {
    await (_database.delete(_database.cachedEmails)
          ..where((t) => t.accountId.equals(accountId) & t.folderId.equals(folderId)))
        .go();
    // Nothing is cached, so nothing is vouched for.
    await (_database.delete(_database.folderCoverages)
          ..where((t) => t.accountId.equals(accountId) & t.folderId.equals(folderId)))
        .go();
    // A message the folder shared with another one keeps its body; one that was
    // only here loses it. See [_pruneOrphanDetails].
    await _pruneOrphanDetails();
  }

  @override
  Future<void> deleteEmailFromCache({
    required String accountId,
    required String emailId,
    bool evictInlineAttachments = true,
  }) async {
    await (_database.delete(_database.cachedEmails)
          ..where((t) => t.accountId.equals(accountId) & t.emailId.equals(emailId)))
        .go();
    // Every copy of the message has gone, so its body is unreachable — deleted
    // by id rather than through the orphan sweep, which is for the folder-scoped
    // deletes that may leave other copies standing.
    await (_database.delete(_database.cachedEmailDetails)
          ..where(
              (t) => t.accountId.equals(accountId) & t.emailId.equals(emailId)))
        .go();
    if (evictInlineAttachments) {
      await _inlineAttachments.evictEmail(emailId);
    }
  }

  @override
  Future<void> updateEmailReadStatusInCache({
    required String accountId,
    required String emailId,
    required bool isRead,
  }) async {
    // Recorded before the write, so a read that lands between the two already
    // answers with the user's value.
    _recentMutations.recordReadChange(accountId, emailId, isRead: isRead);
    final rows = await (_database.select(_database.cachedEmails)
          ..where((t) => t.accountId.equals(accountId) & t.emailId.equals(emailId)))
        .get();
    if (rows.isEmpty) return;

    final plaintext = await _encryption.decrypt(rows.first.encryptedData);
    final json = jsonDecode(plaintext) as Map<String, dynamic>;
    json['isRead'] = isRead;
    final encryptedData = await _encryption.encrypt(jsonEncode(json));

    await (_database.update(_database.cachedEmails)
          ..where((t) => t.accountId.equals(accountId) & t.emailId.equals(emailId)))
        .write(CachedEmailsCompanion(
          isRead: Value(isRead),
          encryptedData: Value(encryptedData),
        ));
  }

  @override
  Future<void> updateCachedEmailFields({
    required String accountId,
    required String emailId,
    bool? isRead,
    bool? isFlagged,
  }) async {
    if (isRead == null && isFlagged == null) return;

    // Any copy answers for the message, and the write below covers all of them.
    final row = await _anyCachedRow(accountId, emailId);
    if (row == null) return;

    final json = jsonDecode(await _encryption.decrypt(row.encryptedData))
        as Map<String, dynamic>;
    if (isRead != null) json['isRead'] = isRead;
    if (isFlagged != null) json['isFlagged'] = isFlagged;
    final encryptedData = await _encryption.encrypt(jsonEncode(json));

    await (_database.update(_database.cachedEmails)
          ..where(
              (t) => t.accountId.equals(accountId) & t.emailId.equals(emailId)))
        .write(CachedEmailsCompanion(
          // isFlagged has no column of its own — it is read back out of the
          // encrypted payload — so only isRead is mirrored here.
          isRead: isRead == null ? const Value.absent() : Value(isRead),
          encryptedData: Value(encryptedData),
        ));
  }

  // ---------------------------------------------------------------------------
  // Serialisation helpers
  // ---------------------------------------------------------------------------

  /// The half of a message a list row draws, written to every folder's copy.
  ///
  /// Deliberately small and of bounded size: `bodyPreview` is a sentence, and
  /// nothing here scales with what the sender attached. Adding a field that does
  /// puts it back on the folder-open path for every row — see [CachedEmails].
  static Map<String, dynamic> _listJson(Email email) {
    return {
      'id': email.id,
      'subject': email.subject,
      'from': _addressToJson(email.from),
      'toRecipients': email.toRecipients.map(_addressToJson).toList(),
      'ccRecipients': email.ccRecipients.map(_addressToJson).toList(),
      'bccRecipients': email.bccRecipients.map(_addressToJson).toList(),
      'bodyPreview': email.bodyPreview,
      'isRead': email.isRead,
      'isFlagged': email.isFlagged,
      'receivedDateTime': email.receivedDateTime.toIso8601String(),
      'sentDateTime': email.sentDateTime?.toIso8601String(),
      'importance': switch (email.importance) {
        EmailImportance.low => 'low',
        EmailImportance.high => 'high',
        EmailImportance.normal => 'normal',
      },
      'conversationId': email.conversationId,
      'hasAttachments': email.hasAttachments,
      // Attachment *metadata* — name, type, size, no bytes — so it is bounded by
      // how many files were attached and costs nothing to carry. It stays on the
      // list side because it is part of [Email.props]: served empty here, every
      // IMAP folder would compare unequal to its own cache on every poll (IMAP
      // fills attachments in from BODYSTRUCTURE on list rows, unlike Graph and
      // Gmail) and `MailPollerCubit._samePage` would report a quiet mailbox as
      // changed every cycle.
      'attachments': email.attachments.map(_attachmentToJson).toList(),
      _parseVersionKey: attachmentParseVersion,
      'parentFolderId': email.parentFolderId,
      'folderIds': email.folderIds,
    };
  }

  /// The half only the reading pane needs — and effectively all of the bytes.
  ///
  /// `inlineAttachments` is the reason this table exists as much as `body` is:
  /// the images are base64-encoded straight into the JSON, so a message with
  /// pictures in it is megabytes.
  static Map<String, dynamic> _detailJson(Email email) {
    return {
      'body': email.body,
      'bodyType': email.bodyType == EmailBodyType.html ? 'html' : 'text',
      'inlineAttachments':
          email.inlineAttachments.map(_inlineAttachmentToJson).toList(),
      // Carried here rather than on the list row so a thin re-touch cannot drop
      // it: a list/poll fetch has no ICS, and losing it takes the
      // Accept/Decline banner with it.
      'meetingInvite': _meetingInviteToJson(email.meetingInvite),
      // Beside the body for the same reason: only a full fetch reads it.
      if (email.threatVerdict != null) 'threatVerdict': email.threatVerdict,
    };
  }

  /// Whether [email] carries anything worth a detail row.
  ///
  /// False for a list/poll fetch, which is what stops such a fetch writing an
  /// empty detail over a real one — most of the old preservation dance in
  /// [cacheEmails]. A message that genuinely has no body, no inline images and
  /// no invite has nothing to lose either way.
  static bool _hasDetail(Email email) =>
      email.body.isNotEmpty ||
      email.inlineAttachments.isNotEmpty ||
      email.meetingInvite != null;

  static Map<String, dynamic>? _meetingInviteToJson(MeetingInvite? invite) {
    if (invite == null) return null;
    return {
      'icsData': invite.icsData,
      'uid': invite.uid,
      'summary': invite.summary,
      'description': invite.description,
      'meetingStart': invite.meetingStart?.toIso8601String(),
      'meetingEnd': invite.meetingEnd?.toIso8601String(),
      'location': invite.location,
      'isAllDay': invite.isAllDay,
      'type': invite.type.name,
      'proposedStart': invite.proposedStart?.toIso8601String(),
      'proposedEnd': invite.proposedEnd?.toIso8601String(),
      'recurrence': _recurrenceToJson(invite.recurrence),
      'isRecurring': invite.isRecurring,
    };
  }

  static Map<String, dynamic>? _recurrenceToJson(CalendarRecurrence? r) {
    if (r == null) return null;
    return {
      'frequency': r.frequency.name,
      'interval': r.interval,
      'daysOfWeek': r.daysOfWeek,
      'endDate': r.endDate?.toIso8601String(),
      'count': r.count,
    };
  }

  static CalendarRecurrence? _recurrenceFromJson(Map<String, dynamic>? j) {
    if (j == null) return null;
    final frequency = RecurrenceFrequency.values
        .where((f) => f.name == j['frequency'])
        .firstOrNull;
    if (frequency == null) return null;
    final endDate = j['endDate'] as String?;
    return CalendarRecurrence(
      frequency: frequency,
      interval: j['interval'] as int? ?? 1,
      daysOfWeek: (j['daysOfWeek'] as List<dynamic>?)?.cast<int>(),
      endDate: endDate == null ? null : DateTime.tryParse(endDate),
      count: j['count'] as int?,
    );
  }

  static MeetingInvite? _meetingInviteFromJson(Map<String, dynamic>? j) {
    if (j == null) return null;
    final start = j['meetingStart'] as String?;
    final end = j['meetingEnd'] as String?;
    final proposedStart = j['proposedStart'] as String?;
    final proposedEnd = j['proposedEnd'] as String?;
    return MeetingInvite(
      icsData: j['icsData'] as String?,
      uid: j['uid'] as String?,
      summary: j['summary'] as String?,
      description: j['description'] as String?,
      meetingStart: start != null ? DateTime.parse(start) : null,
      meetingEnd: end != null ? DateTime.parse(end) : null,
      location: j['location'] as String?,
      isAllDay: j['isAllDay'] as bool? ?? false,
      type: MeetingEmailType.values.byName(
        j['type'] as String? ?? MeetingEmailType.invitation.name,
      ),
      proposedStart:
          proposedStart != null ? DateTime.tryParse(proposedStart) : null,
      proposedEnd: proposedEnd != null ? DateTime.tryParse(proposedEnd) : null,
      recurrence:
          _recurrenceFromJson(j['recurrence'] as Map<String, dynamic>?),
      isRecurring: j['isRecurring'] as bool? ?? false,
    );
  }

  /// Rebuilds a message from its list projection and, when the caller asked for
  /// one, its detail blob.
  ///
  /// [detail] is null on the folder-listing path, which is the point: the body
  /// and inline images are never read to draw a row. The resulting [Email] has an
  /// empty body — every list-row field is present and correct, and anything that
  /// renders a body goes through [getCachedEmailById].
  static Email _emailFromJson(
    Map<String, dynamic> j, {
    Map<String, dynamic>? detail,
  }) {
    final d = detail ?? const <String, dynamic>{};
    return Email(
      id: j['id'] as String,
      subject: j['subject'] as String,
      from: _addressFromJson(j['from'] as Map<String, dynamic>),
      toRecipients: (j['toRecipients'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .map(_addressFromJson)
          .toList(),
      ccRecipients: (j['ccRecipients'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .map(_addressFromJson)
          .toList(),
      // Absent on rows cached before Bcc was recorded.
      bccRecipients: (j['bccRecipients'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(_addressFromJson)
          .toList(),
      bodyPreview: j['bodyPreview'] as String,
      body: d['body'] as String? ?? '',
      bodyType: d['bodyType'] == 'html' ? EmailBodyType.html : EmailBodyType.text,
      isRead: j['isRead'] as bool,
      // Absent on rows cached before the flag was recorded — not flagged is the
      // honest answer, and the next sync of that message fills it in.
      isFlagged: j['isFlagged'] as bool? ?? false,
      receivedDateTime: DateTime.parse(j['receivedDateTime'] as String),
      sentDateTime: j['sentDateTime'] != null
          ? DateTime.parse(j['sentDateTime'] as String)
          : null,
      importance: switch (j['importance'] as String?) {
        'low' => EmailImportance.low,
        'high' => EmailImportance.high,
        _ => EmailImportance.normal,
      },
      conversationId: j['conversationId'] as String?,
      hasAttachments: j['hasAttachments'] as bool? ?? false,
      // Null-safe: absent whenever there is no detail blob, which is every row
      // on the folder-listing path. A bare `as List` would throw here — and this
      // runs inside getCachedEmailById, outside getEmail's try, so the whole
      // message would fail to load instead of just missing chips.
      attachments: (j['attachments'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(_attachmentFromJson)
          .toList(),
      inlineAttachments: (d['inlineAttachments'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(_inlineAttachmentFromJson)
          .whereType<InlineAttachment>()
          .toList(),
      parentFolderId: j['parentFolderId'] as String?,
      // Absent on rows cached before folder membership was recorded; an empty
      // list is the honest answer there and sends readers to the
      // parentFolderId fallback rather than claiming the message is nowhere.
      folderIds: (j['folderIds'] as List<dynamic>? ?? const []).cast<String>(),
      meetingInvite:
          _meetingInviteFromJson(d['meetingInvite'] as Map<String, dynamic>?),
      threatVerdict: d['threatVerdict'] as String?,
    );
  }

  static Map<String, dynamic> _addressToJson(EmailAddress a) => {
        'address': a.address,
        'name': a.name,
      };

  static EmailAddress _addressFromJson(Map<String, dynamic> j) =>
      EmailAddress(address: j['address'] as String, name: j['name'] as String?);

  static Map<String, dynamic> _attachmentToJson(EmailAttachment a) => {
        'id': a.id,
        'name': a.name,
        'contentType': a.contentType,
        'size': a.size,
      };

  static EmailAttachment _attachmentFromJson(Map<String, dynamic> j) =>
      EmailAttachment(
        id: j['id'] as String,
        name: j['name'] as String,
        contentType: j['contentType'] as String,
        size: j['size'] as int,
      );

  static Map<String, dynamic> _inlineAttachmentToJson(InlineAttachment a) => {
        'contentId': a.contentId,
        'contentType': a.contentType,
        'bytes': base64Encode(a.contentBytes),
      };

  static InlineAttachment? _inlineAttachmentFromJson(Map<String, dynamic> j) {
    final contentId = j['contentId'] as String?;
    final bytes = j['bytes'] as String?;
    if (contentId == null || bytes == null) return null;
    try {
      return InlineAttachment(
        contentId: contentId,
        contentType: j['contentType'] as String? ?? 'application/octet-stream',
        contentBytes: base64Decode(bytes),
      );
    } catch (_) {
      return null;
    }
  }
}
