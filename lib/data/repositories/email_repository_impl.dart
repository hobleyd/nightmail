import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:fpdart/fpdart.dart';

import '../../core/error/exceptions.dart';
import '../../core/error/failures.dart';
import '../../core/utils/orphaned_thread_rows.dart';
import '../../domain/entities/email.dart';
import '../../domain/entities/email_folder.dart';
import '../../domain/entities/folder_listing.dart';
import '../../domain/entities/email_attachment.dart';
import '../../domain/entities/local_attachment.dart';
import '../../domain/repositories/email_repository.dart';
import '../../infrastructure/accounts/account.dart';
import '../../infrastructure/accounts/account_manager.dart';
import '../../infrastructure/network/connectivity_service.dart';
import '../../infrastructure/sync/outbox_drain_service.dart';
import '../../infrastructure/sync/pending_removals.dart';
import '../../infrastructure/sync/recent_mutation_store.dart';
import '../datasources/local/email_local_datasource.dart';
import '../datasources/local/folder_local_datasource.dart';
import '../datasources/local/pending_operations_datasource.dart';
import '../datasources/remote/conversation_folder_datasource.dart';
import '../datasources/remote/phishing_report_datasource.dart';
import '../datasources/remote/email_remote_datasource.dart';
import '../datasources/remote/listing_threads.dart';

class EmailRepositoryImpl implements EmailRepository {
  EmailRepositoryImpl({
    required this._accountManager,
    required this._localDatasource,
    required this._folderLocalDatasource,
    required this._pendingOperations,
    required this._outboxDrainService,
    required this._connectivityService,
    required this._recentMutations,
  });

  final AccountManager _accountManager;
  final EmailLocalDatasource _localDatasource;
  final FolderLocalDatasource _folderLocalDatasource;
  final PendingOperationsDatasource _pendingOperations;
  final OutboxDrainService _outboxDrainService;
  final ConnectivityService _connectivityService;
  final RecentMutationStore _recentMutations;

  static const _defaultFolderKey = '__DEFAULT__';

  void _tombstoneRemoval(String accountId, String emailId) {
    _recentMutations.recordRemoval(accountId, emailId);
  }

  /// Returns the datasource to send through for [accountId]. Falls back to
  /// the active account's datasource when [accountId] is null, matches the
  /// active account, or doesn't resolve to a configured account.
  EmailRemoteDatasource _datasourceFor(String? accountId) {
    if (accountId == null || accountId == _accountManager.activeAccount?.id) {
      return _accountManager.emailDatasource;
    }
    final account = _accountManager.accounts
        .cast<Account?>()
        .firstWhere((a) => a?.id == accountId, orElse: () => null);
    return account == null
        ? _accountManager.emailDatasource
        : _accountManager.buildEmailDatasourceForAccount(account);
  }

  @override
  Future<Either<Failure, List<Email>>> getEmails({
    String? folderId,
    int top = 25,
    int skip = 0,
    String? filter,
    String orderBy = 'receivedDateTime desc',
    DateTime? olderThan,
    DateTime? windowEnd,
  }) async {
    // Capture the active account id and its datasource together, before any
    // await, so the fetch and the cache write are bound to the *same* account.
    // Reading activeAccount?.id after the network await let an account switch
    // that landed mid-fetch cache one account's messages under the other
    // account's id (observed: a whole Gmail inbox fetch cached under a
    // Microsoft account's cache as folder 'INBOX').
    final accountId = _accountManager.activeAccount?.id;
    final datasource =
        accountId == null ? null : _accountManager.emailDatasource;
    final result = await _listFolderPage(
      accountId: accountId,
      datasource: datasource,
      folderId: folderId,
      top: top,
      skip: skip,
      filter: filter,
      orderBy: orderBy,
      olderThan: olderThan,
      windowEnd: windowEnd,
    );
    return result.map((page) => page.emails);
  }

  @override
  Future<Either<Failure, SyncedPage>> syncFolderPage({
    required String accountId,
    required String folderId,
    required int top,
    int skip = 0,
    DateTime? olderThan,
    DateTime? windowEnd,
  }) async {
    final EmailRemoteDatasource datasource;
    try {
      datasource = _datasourceFor(accountId);
    } on StateError catch (e) {
      return Left(ServerFailure(message: e.message));
    }
    final result = await _listFolderPage(
      accountId: accountId,
      datasource: datasource,
      folderId: folderId,
      top: top,
      skip: skip,
      olderThan: olderThan,
      windowEnd: windowEnd,
    );
    return result.map((page) => SyncedPage(
          rows: page.emails.length,
          windowStart: page.window?.from,
        ));
  }

  Future<Either<Failure, ({List<Email> emails, ListingWindow? window})>>
      _listFolderPage({
    required String? accountId,
    required EmailRemoteDatasource? datasource,
    required String? folderId,
    required int top,
    required int skip,
    String? filter,
    String orderBy = 'receivedDateTime desc',
    DateTime? olderThan,
    DateTime? windowEnd,
  }) async {
    final result = await _execute(
        () => (datasource ?? _accountManager.emailDatasource).getEmails(
          folderId: folderId,
          top: top,
          skip: skip,
          filter: filter,
          orderBy: orderBy,
          olderThan: olderThan,
        ));

    if (accountId == null || datasource == null) {
      return result.map((emails) => (emails: emails, window: null));
    }

    return result.fold(
      (failure) async =>
          Left<Failure, ({List<Email> emails, ListingWindow? window})>(failure),
      (emails) async {
        // Reconcile against still-queued outbox mutations before caching *or*
        // returning: a server snapshot taken before the outbox drain committed
        // the delete/move/junk would otherwise resurrect the just-removed
        // message into the cache, and the next poll's cache repaint would
        // put it back on screen. Mirrors MailPollerCubit's reconciliation.
        final isTopPage = skip == 0 && olderThan == null && filter == null;
        final reconciled = await _reconcileAgainstPendingOps(
          accountId,
          emails,
          folderId: folderId,
          keepArrivals: isTopPage,
        );
        // The stretch of the folder this page is the truth about — its
        // cached rows are replaced, so a message that has left the folder
        // (including a row a past bug or a stale cache once left behind)
        // stops being listed, while the rows outside it stay. Judged on the
        // server's own page: a moved message put back by reconciliation can
        // be years old and would stretch the window over everything since.
        // No window for a filtered (AI tool) query, nor for a load-more
        // page that cannot say where the page above it started.
        final dateOrdered = listingIsDateOrdered(datasource);
        final ListingWindow? window = filter != null
            ? null
            : isTopPage
                ? ListingWindow.topOf(emails,
                    folderId: folderId,
                    pageSize: top,
                    listedCount: listedCountOf(emails),
                    dateOrdered: dateOrdered)
                : windowEnd != null
                    ? ListingWindow.continuingOf(emails,
                        folderId: folderId,
                        pageSize: top,
                        to: windowEnd,
                        listedCount: listedCountOf(emails),
                        dateOrdered: dateOrdered)
                    : null;
        // An empty page further down still has something to say — the folder
        // ends above it — so it goes to the cache too, which moves only the
        // coverage for it (see EmailLocalDatasource.cacheEmails).
        if (reconciled.isNotEmpty || (window != null && !window.isTop)) {
          final write = _localDatasource.cacheEmails(
            accountId: accountId,
            folderId: folderId ?? _defaultFolderKey,
            emails: reconciled,
            window: window,
          );
          if (window == null) {
            unawaited(write);
          } else {
            // Awaited: the caller paints the folder from its cache next, and
            // a window write is what moves the coverage that paint reads.
            try {
              await write;
            } catch (e) {
              debugPrint('[EmailRepository] cache write failed for '
                  '${folderId ?? _defaultFolderKey}: $e');
            }
          }
        }
        return Right<Failure, ({List<Email> emails, ListingWindow? window})>(
            (emails: reconciled, window: window));
      },
    );
  }

  @override
  Future<Either<Failure, CachedWindow>> getCachedWindow({
    required String accountId,
    required String folderId,
    DateTime? from,
    CacheCursor? after,
    int? limitThreads,
  }) =>
      _executeLocal(() => _localDatasource.getCachedWindow(
            accountId: accountId,
            folderId: folderId,
            from: from,
            after: after,
            limitThreads: limitThreads,
          ));

  @override
  Future<Either<Failure, FolderCoverage>> getFolderCoverage({
    required String accountId,
    required String folderId,
  }) =>
      _executeLocal(() => _localDatasource.getFolderCoverage(
            accountId: accountId,
            folderId: folderId,
          ));

  @override
  Future<Either<Failure, List<String>>> getCoveredFolderIds(
          String accountId) =>
      _executeLocal(() => _localDatasource.getCoveredFolderIds(accountId));

  @override
  Future<Either<Failure, FolderWalk?>> getFolderWalk({
    required String accountId,
    required String folderId,
  }) =>
      _executeLocal(() => _localDatasource.getFolderWalk(
            accountId: accountId,
            folderId: folderId,
          ));

  @override
  Future<Either<Failure, Unit>> saveFolderWalk({
    required String accountId,
    required String folderId,
    FolderWalk? walk,
    DateTime? finishedFullPass,
  }) =>
      _executeLocal(() async {
        await _localDatasource.saveFolderWalk(
          accountId: accountId,
          folderId: folderId,
          walk: walk,
          finishedFullPass: finishedFullPass,
        );
        return unit;
      });

  /// Drops server results that still carry a pending delete/move/junk op, and
  /// preserves the cached read-state for a message with a pending markRead —
  /// the same reconciliation [MailPollerCubit] applies to its sync results.
  ///
  /// The outbox drain fires asynchronously after an optimistic mutation, so a
  /// [getEmails] fetch can overlap that window and return a stale snapshot
  /// still listing the deleted/moved message. Writing that snapshot to the
  /// cache un-reconciled is what makes a just-deleted email reappear until the
  /// drain finishes.
  ///
  /// [folderId] is the folder the listing was of, when it was one: a thread
  /// whose only message here was just removed loses its cross-folder rows too
  /// — see [dropThreadsLeftOutsideFolder] — and a message just *moved into* it
  /// is not a removal here. [keepArrivals] is for a listing that will replace
  /// the folder's cache: it puts back the moved-in messages the server does not
  /// list yet, or that write would wipe the copy [moveEmail] re-filed there.
  /// See [PendingRemovals].
  Future<List<Email>> _reconcileAgainstPendingOps(
    String accountId,
    List<Email> emails, {
    String? folderId,
    bool keepArrivals = false,
  }) async {
    final pendingOps = await _pendingOperations.getPendingOperations(accountId);

    // Recent mutations survive a short window past op dequeue, closing the
    // race where a server snapshot built before the mutation propagated
    // resolves after the outbox drain removed the pending op. Read-state needs
    // it as much as removal: Exchange Online routinely answers a folder
    // listing from a replica seconds behind the PATCH the drain just made.
    final removals =
        PendingRemovals.from(accountId, pendingOps, _recentMutations);
    final tombstoned = removals.tombstonedFor(folderId);
    final pendingReadIds = <String>{
      for (final op in pendingOps)
        if (op.opType == PendingOperationType.markRead) op.emailId,
      ..._recentMutations.recentReadStates(accountId).keys,
    };
    if (keepArrivals) {
      emails = await removals.withArrivals(
        emails,
        folderId: folderId,
        cachedById: (id) => _localDatasource.getCachedEmailById(
          accountId: accountId,
          emailId: id,
        ),
      );
    }
    if (tombstoned.isEmpty && pendingReadIds.isEmpty) return emails;

    final reconciled = <Email>[];
    final removed = <Email>[];
    for (final email in emails) {
      if (tombstoned.contains(email.id)) {
        removed.add(email);
        continue;
      }
      if (pendingReadIds.contains(email.id)) {
        final cached = await _localDatasource.getCachedEmailById(
          accountId: accountId,
          emailId: email.id,
        );
        if (cached != null && cached.isRead != email.isRead) {
          reconciled.add(email.copyWith(isRead: cached.isRead));
          continue;
        }
      }
      reconciled.add(email);
    }
    return dropThreadsLeftOutsideFolder(
      reconciled,
      removed: removed,
      folderId: folderId,
    );
  }

  @override
  Future<Either<Failure, Email>> getEmail(String id) async {
    // See getEmails: capture id + datasource together, before any await, so
    // an account switch mid-fetch can't cache one account's message under the
    // other account's id.
    final accountId = _accountManager.activeAccount?.id;
    final datasource =
        accountId == null ? null : _accountManager.emailDatasource;
    // Held beyond the block below so a failed refetch can still fall back to
    // it — see the failure branch of the fold.
    Email? cached;
    if (accountId != null) {
      cached = await _localDatasource.getCachedEmailById(
        accountId: accountId,
        emailId: id,
      );
      // List/delta fetches only request a preview select (bodyPreview, no
      // attachment payloads) to keep folder loads and polling cheap, so a
      // row cached from one of those has an empty body — not a real message
      // with a blank body (vanishingly rare in practice). Only trust the
      // cache for rows a prior single-message fetch actually filled in;
      // otherwise fall through to network below, which will also upgrade
      // the cached row to a full copy.
      //
      // Also refetch when the cached body references inline images via cid:
      // but carries no inline attachments — either an older cache written
      // before inline attachments were persisted, or a row whose inline parts
      // were misclassified. The network fetch resolves and re-caches them.
      //
      // And refetch when the row is flagged as having attachments but carries
      // an empty attachment list — a full body cached before an attachment
      // parsing/fetch fix (its metadata frozen incomplete) that would
      // otherwise render with no attachment chips forever, since a non-empty
      // body normally short-circuits the network. The next list fetch marks
      // hasAttachments from BODYSTRUCTURE, so this self-heals on next open.
      //
      // And refetch a row whose attachment metadata predates the current
      // parser. A row that recorded *no* attachments looks exactly like a
      // message that has none, so the guards above cannot spot a bad parse —
      // only its age gives it away. Rows written while the IMAP walks treated
      // every `inline` part as body-rendered are in that state
      // (`hasAttachments: false`, empty list, full body), so nothing else here
      // would ever refetch them. The rewrite carries the current stamp, so
      // this costs one round-trip per stale message, once.
      final staleAttachmentParse = cached == null
          ? false
          : await _localDatasource.hasStaleAttachmentParse(
              accountId: accountId,
              emailId: id,
            );

      final cachedCopy = cached;
      if (cachedCopy != null &&
          cachedCopy.body.isNotEmpty &&
          !_needsInlineRefetch(cachedCopy) &&
          !_hasIncompleteAttachments(cachedCopy) &&
          !staleAttachmentParse) {
        return Right(cachedCopy);
      }
    }

    final result = await _execute(
        () => (datasource ?? _accountManager.emailDatasource).getEmail(id));
    if (accountId == null) return result;

    return result.fold(
      (failure) async {
        // A 404 is the server confirming the id is gone for good — not a
        // transient hiccup — so the cached row that sent us here is a ghost:
        // one folder's cross-folder conversation expansion (getEmails) cached
        // a copy of a message whose *home* folder later dropped it (an
        // autosave draft deleted on send, a forward's transient server-side
        // draft, a delete that moved the message to a new id). That folder's
        // own delta/poll sync never notices, because the message was never
        // really its own — so without this the row sits in `cached_emails`
        // forever, reappearing every repaint and 404ing on every click.
        // Evicting it here, at the point the dead id is confirmed, is what
        // finally lets the folder listing stop offering it.
        if (failure is ServerFailure && failure.statusCode == 404) {
          unawaited(_localDatasource.deleteEmailFromCache(
            accountId: accountId,
            emailId: id,
          ));
          // The fallback below exists for a refetch gone wrong (offline, a
          // server hiccup) while composing this reply from the last known
          // copy — a 404 is neither: the server has just confirmed the copy
          // is gone for good, so showing it as if it were merely stale would
          // have the reader believe a dead message still exists. Bypassing
          // the fallback here is also what keeps this outcome in step with
          // the eviction above — a row that no longer exists in the cache but
          // is still handed back as a success would print, then vanish on
          // the next repaint with nothing to explain why.
          return Left<Failure, Email>(failure);
        }
        // A refetch we chose to make — for inline images or a stale attachment
        // parse — must not cost the user a readable message when it fails.
        // The cached copy is imperfect, not useless: show it and repair on a
        // later open. Rows with an empty body are excluded; there is nothing
        // to show and the failure is the honest answer.
        final fallback = cached;
        if (fallback != null && fallback.body.isNotEmpty) {
          return Right<Failure, Email>(fallback);
        }
        return Left<Failure, Email>(failure);
      },
      (email) async {
        // Same reconciliation as getEmails: don't let a fetch that overlaps
        // the outbox drain window write a just-deleted/moved message back into
        // the cache. Still return the fetched copy to the caller that
        // explicitly requested this id — we just skip the cache write when the
        // message is tombstoned by a pending delete/move/junk op.
        final reconciled = await _reconcileAgainstPendingOps(accountId, [email]);
        if (reconciled.isEmpty) return Right<Failure, Email>(email);
        final effectiveEmail = reconciled.first;
        final effectiveFolderId =
            effectiveEmail.parentFolderId ?? _defaultFolderKey;
        unawaited(_localDatasource.cacheEmails(
          accountId: accountId,
          folderId: effectiveFolderId,
          emails: [effectiveEmail],
        ));
        return Right<Failure, Email>(effectiveEmail);
      },
    );
  }

  /// A cached full message still needs a network refetch when its body
  /// references inline images (`cid:`) but no inline attachment bytes are
  /// cached to satisfy them.
  bool _needsInlineRefetch(Email email) =>
      email.inlineAttachments.isEmpty && email.body.contains('cid:');

  /// A cached full message flagged `hasAttachments` yet carrying *no*
  /// attachments of any kind — neither a regular chip nor an inline image.
  /// That contradiction means the row was filled by a code path that missed
  /// the attachment metadata, so refetch to repair it rather than render
  /// chips-less forever.
  ///
  /// Both lists must be empty: an email whose only attachments are inline
  /// images legitimately has an empty `attachments` list while `hasAttachments`
  /// is true (Gmail/Graph flag inline parts), and refetching those on every
  /// open would be a pointless round-trip.
  bool _hasIncompleteAttachments(Email email) =>
      email.hasAttachments &&
      email.attachments.isEmpty &&
      email.inlineAttachments.isEmpty;

  @override
  Future<Either<Failure, Email>> markAsRead({
    required String id,
    required bool isRead,
    String? accountId,
  }) async {
    final resolvedAccountId = accountId ?? _accountManager.activeAccount?.id;
    final cached = resolvedAccountId == null
        ? null
        : await _localDatasource.getCachedEmailById(
            accountId: resolvedAccountId, emailId: id);
    // No cached copy to update in place (e.g. acting on a search result that
    // was never cached) — fall back to the old network-first path rather
    // than fabricate a return value.
    if (resolvedAccountId == null || cached == null) {
      return _execute(() async {
        final updated = await _datasourceFor(resolvedAccountId)
            .updateEmailReadStatus(id: id, isRead: isRead);
        // A fetch from before this change can still be on its way into the
        // cache: opening an uncached message (a notification tap) writes its
        // unread copy without waiting. Recording the change answers for it.
        if (resolvedAccountId != null) {
          await _localDatasource.updateEmailReadStatusInCache(
            accountId: resolvedAccountId,
            emailId: id,
            isRead: isRead,
          );
        }
        return updated;
      });
    }

    return _executeLocal(() async {
      // Enqueue before mutating the cache: if the app dies in between, a
      // queued op with no local change just replays against server state
      // that already reflects it (server wins, harmless) — the reverse
      // (a cache change with nothing queued to replay) would silently lose
      // the mutation forever.
      await _pendingOperations.enqueue(
        accountId: resolvedAccountId,
        emailId: id,
        opType: PendingOperationType.markRead,
        payload: jsonEncode({'isRead': isRead}),
      );
      final updated = cached.copyWith(isRead: isRead);
      // The datasource records the change in RecentMutationStore, and answers
      // every cache read with it for the window — including the lookups the
      // reconciliation above makes.
      await _localDatasource.updateEmailReadStatusInCache(
        accountId: resolvedAccountId,
        emailId: id,
        isRead: isRead,
      );
      unawaited(_outboxDrainService.drainForAccount(resolvedAccountId));
      return updated;
    });
  }

  @override
  Future<Either<Failure, List<EmailFolder>>> getMailFolders() async {
    if (!await _connectivityService.isOnline) {
      return const Left(NetworkFailure(message: 'No network connection'));
    }
    try {
      // Capture the account id and its datasource together, before any await
      // — the same binding getEmails and getEmail make. The walk below is
      // several round trips (a paged root listing, then a getChildFolders
      // wave per level), and an account switch landing inside it used to
      // file the whole tree under whichever account was active when the walk
      // *finished*: observed as a Gmail account's folder cache replaced
      // wholesale by a Microsoft mailbox's 128 Graph folders.
      final accountId = _accountManager.activeAccount?.id;
      final remote = _accountManager.emailDatasource;
      // SPAMDB is an app-managed folder holding the synced spam filter
      // database (see SpamDbSyncDatasource) — it must never appear as a
      // browsable folder (folder tree, move-to dialogs, etc.).
      final topLevel = (await remote.getMailFolders())
          .where((f) => f.displayName.toLowerCase() != 'spamdb')
          .toList();
      final all = <EmailFolder>[...topLevel];

      List<EmailFolder> toExpand =
          topLevel.where((f) => f.childFolderCount > 0).toList();
      while (toExpand.isNotEmpty) {
        final nextLevel = <EmailFolder>[];
        final childResults = await Future.wait(
          toExpand.map((f) => remote.getChildFolders(f.id)),
        );
        for (final rawChildren in childResults) {
          // SPAMDB can land here instead of topLevel on abbreviated-
          // namespace servers, where it's created as e.g. INBOX.SPAMDB —
          // a child of INBOX rather than a root-level folder.
          final children = rawChildren
              .where((f) => f.displayName.toLowerCase() != 'spamdb')
              .toList();
          all.addAll(children);
          nextLevel.addAll(children.where((f) => f.childFolderCount > 0));
        }
        toExpand = nextLevel;
      }

      if (accountId != null) {
        unawaited(() async {
          await _folderLocalDatasource.clearFoldersForAccount(accountId);
          await _folderLocalDatasource.cacheFolders(
            accountId: accountId,
            folders: all,
          );
        }());
      }

      return Right(all);
    } on AuthException catch (e) {
      return Left(AuthFailure(message: e.message));
    } on NetworkException catch (e) {
      return Left(NetworkFailure(message: e.message));
    } on ServerException catch (e) {
      return Left(ServerFailure(message: e.message, statusCode: e.statusCode));
    } on CacheException catch (e) {
      return Left(CacheFailure(message: e.message));
    } catch (e) {
      return Left(ServerFailure(message: e.toString()));
    }
  }

  @override
  Future<Either<Failure, List<EmailFolder>>> getCachedFolders(
      String accountId) async {
    try {
      final folders =
          await _folderLocalDatasource.getCachedFolders(accountId);
      return Right(folders);
    } on CacheException catch (e) {
      return Left(CacheFailure(message: e.message));
    } catch (e) {
      return Left(CacheFailure(message: e.toString()));
    }
  }

  @override
  Future<Either<Failure, List<EmailFolder>>> getChildFolders(
      String parentFolderId) async {
    return _execute(
        () => _accountManager.emailDatasource.getChildFolders(parentFolderId));
  }

  @override
  Future<Either<Failure, Unit>> sendEmail({
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
    String? accountId,
  }) async {
    return _execute(() async {
      await _datasourceFor(accountId).sendEmail(
        toAddresses: toAddresses,
        ccAddresses: ccAddresses,
        bccAddresses: bccAddresses,
        subject: subject,
        body: body,
        bodyType: bodyType,
        newAttachments: newAttachments,
      );
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> replyToEmail({
    required String messageId,
    required String comment,
    String? subject,
    bool replyAll = false,
    List<String> toAddresses = const [],
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
    String? accountId,
  }) async {
    return _execute(() async {
      await _datasourceFor(accountId).replyToEmail(
        messageId: messageId,
        comment: comment,
        subject: subject,
        replyAll: replyAll,
        toAddresses: toAddresses,
        ccAddresses: ccAddresses,
        bccAddresses: bccAddresses,
        bodyType: bodyType,
        newAttachments: newAttachments,
      );
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> forwardEmail({
    required String messageId,
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String comment,
    String? subject,
    List<EmailAttachment> excludedAttachments = const [],
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
    String? accountId,
  }) async {
    return _execute(() async {
      await _datasourceFor(accountId).forwardEmail(
        messageId: messageId,
        toAddresses: toAddresses,
        ccAddresses: ccAddresses,
        bccAddresses: bccAddresses,
        comment: comment,
        subject: subject,
        excludedAttachments: excludedAttachments,
        bodyType: bodyType,
        newAttachments: newAttachments,
      );
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> moveEmail(
      String id, String destinationFolderId) async {
    final accountId = _accountManager.activeAccount?.id;
    if (accountId == null) {
      return _execute(() async {
        await _accountManager.emailDatasource.moveEmail(id, destinationFolderId);
        return unit;
      });
    }
    return _executeLocal(() async {
      await _pendingOperations.enqueue(
        accountId: accountId,
        emailId: id,
        opType: PendingOperationType.move,
        payload: jsonEncode({'destinationFolderId': destinationFolderId}),
      );
      _recentMutations.recordRemoval(
        accountId,
        id,
        destinationFolderId: destinationFolderId,
      );
      // Re-filed into the destination now rather than dropped, so opening that
      // folder shows the message — body and inline images included — before
      // the drain or a network listing has caught up. Deleting the row here
      // used to leave the drain's own re-file (`_remapIfNeeded`, which renames
      // to the id the server assigned) with nothing to rename, so the
      // destination showed its stale cache until a refresh landed. Same id for
      // now; the drain renames it when a Graph move mints a new one.
      await _localDatasource.renameCachedEmailId(
        accountId: accountId,
        oldEmailId: id,
        newEmailId: id,
        newFolderId: destinationFolderId,
      );
      unawaited(_outboxDrainService.drainForAccount(accountId));
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> removeConversationFromFolder({
    required String conversationId,
    required String folderId,
  }) async {
    final datasource = _accountManager.emailDatasource;
    if (datasource is! ConversationFolderDatasource) {
      return const Left(UnsupportedFailure(
        message: 'This account has no thread-level folder membership.',
      ));
    }
    // Bound outside the closure: a captured local loses its promotion inside
    // one, so the call would be against EmailRemoteDatasource again.
    final capable = datasource as ConversationFolderDatasource;
    return _execute(() async {
      await capable.removeConversationFromFolder(conversationId, folderId);
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> reportJunk(String id) async {
    final accountId = _accountManager.activeAccount?.id;
    if (accountId == null) {
      return _execute(() async {
        await _accountManager.emailDatasource.reportJunk(id);
        return unit;
      });
    }
    return _executeLocal(() async {
      await _pendingOperations.enqueue(
        accountId: accountId,
        emailId: id,
        opType: PendingOperationType.junk,
        payload: '{}',
      );
      _tombstoneRemoval(accountId, id);
      await _localDatasource.deleteEmailFromCache(
        accountId: accountId,
        emailId: id,
      );
      unawaited(_outboxDrainService.drainForAccount(accountId));
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> reportPhishing(String id) async {
    final datasource = _accountManager.emailDatasource;
    final phishingInbox =
        _accountManager.activeAccount?.phishingInbox.trim() ?? '';
    if (phishingInbox.isNotEmpty) {
      // A configured inbox replaces the provider's channel outright: no
      // threat submission, so no ThreatSubmission scope to check. The
      // original goes as an .eml attachment, headers intact, which is what a
      // security team needs to trace it. Sent before the move for the same
      // reason the submission is (the move mints a new id on Graph), and
      // synchronously for the same reason too — never queued.
      final reported = await _execute(() async {
        final raw = await datasource.getRawEmailBytes(id);
        await datasource.sendEmail(
          toAddresses: [phishingInbox],
          subject: 'Phishing report',
          body: 'The attached message was reported as phishing from '
              '${_accountManager.activeAccount?.emailAddress ?? 'NightMail'}.',
          newAttachments: [
            LocalAttachment(
              name: 'reported-message.eml',
              mimeType: 'message/rfc822',
              bytes: raw,
            ),
          ],
        );
        return unit;
      });
      if (reported.isLeft()) return reported;
      return reportJunk(id);
    }
    // A NightMail Server account is read through the Graph datasource too,
    // and since server 1.98 takes the same threat submission: it files the
    // message into Junk and marks it, so phishing reports stay apart from
    // ordinary junk on the server's phishing report list. Its token never
    // carries Microsoft's ThreatSubmission scope and needs none, so nothing is
    // asked for. An older server answers 501; the report is then the junk move
    // alone, as it was.
    final onNightmailServer = switch (_accountManager.activeAccount) {
      MicrosoftAccount(isNightmailServer: true) => true,
      _ => false,
    };
    if (datasource is PhishingReportDatasource) {
      final account = _accountManager.activeAccount;
      if (!onNightmailServer &&
          account != null &&
          !await _accountManager.hasThreatSubmissionAccess(account.id)) {
        // The ordinary first-run answer, not a failed attempt: the caller
        // offers the grant and retries. Nothing has been moved.
        return Left(PhishingReportAccessNotGranted(
          message: 'NightMail needs permission to report phishing to Microsoft',
          accountId: account.id,
          accountEmail: account.emailAddress,
        ));
      }
      // Bound outside the closure: a captured local loses its promotion inside
      // one, so the call would be against EmailRemoteDatasource again.
      final capable = datasource as PhishingReportDatasource;
      // Report *before* filing. The move that follows mints a new id on Graph,
      // and the submission names the message by the id it has now. Through
      // [_execute] rather than the outbox on purpose: a report that cannot be
      // sent is a settled failure to show the user, not a mutation to replay
      // later, and until it has gone the message stays exactly where it is.
      final reported = await _execute(() async {
        await capable.submitPhishingReport(id);
        return unit;
      });
      final serverTooOld = onNightmailServer &&
          reported.getLeft().toNullable() is ServerFailure &&
          (reported.getLeft().toNullable()! as ServerFailure).statusCode == 501;
      if (reported.isLeft() && !serverTooOld) return reported;
    }
    return reportJunk(id);
  }

  @override
  Future<Either<Failure, Unit>> notJunk(String id) async {
    final accountId = _accountManager.activeAccount?.id;
    if (accountId == null) {
      return _execute(() async {
        await _accountManager.emailDatasource.notJunk(id);
        return unit;
      });
    }
    return _executeLocal(() async {
      await _pendingOperations.enqueue(
        accountId: accountId,
        emailId: id,
        opType: PendingOperationType.notJunk,
        payload: '{}',
      );
      _tombstoneRemoval(accountId, id);
      await _localDatasource.deleteEmailFromCache(
        accountId: accountId,
        emailId: id,
      );
      unawaited(_outboxDrainService.drainForAccount(accountId));
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> deleteEmail(String id, {String? accountId}) async {
    final resolvedAccountId = accountId ?? _accountManager.activeAccount?.id;
    if (resolvedAccountId == null) {
      return _execute(() async {
        await _datasourceFor(resolvedAccountId).deleteEmail(id);
        return unit;
      });
    }
    return _executeLocal(() async {
      final trashFolderId = await _trashToRefileInto(resolvedAccountId, id);
      await _pendingOperations.enqueue(
        accountId: resolvedAccountId,
        emailId: id,
        opType: PendingOperationType.delete,
        payload: trashFolderId == null
            ? '{}'
            : jsonEncode({'destinationFolderId': trashFolderId}),
      );
      _recentMutations.recordRemoval(
        resolvedAccountId,
        id,
        destinationFolderId: trashFolderId,
      );
      if (trashFolderId == null) {
        await _localDatasource.deleteEmailFromCache(
          accountId: resolvedAccountId,
          emailId: id,
        );
      } else {
        // A delete is a move to the trash on every provider, so it is cached
        // as one: re-filed there now, so opening the trash to undo a slip
        // shows the message at once rather than after a network listing. The
        // op carries the folder, which makes it an arrival there for
        // reconciliation (`PendingRemovals`), and the drain renames the row to
        // the id Graph mints.
        await _localDatasource.renameCachedEmailId(
          accountId: resolvedAccountId,
          oldEmailId: id,
          newEmailId: id,
          newFolderId: trashFolderId,
        );
      }
      unawaited(_outboxDrainService.drainForAccount(resolvedAccountId));
      return unit;
    });
  }

  /// The trash folder [emailId] should be re-filed into on delete, or null to
  /// drop the row as before: the trash cannot be named from the cached folder
  /// list (never listed, or a localised Graph name), the message is not
  /// cached, or it is already in the trash — where IMAP expunges it, and Graph
  /// and Gmail leave it be.
  ///
  /// Local only, so a delete still works offline. "Already in the trash" is
  /// read from the folders the message is *cached under*, not its own
  /// `parentFolderId` — Graph spells Deleted Items `AQMk…` in the folder list
  /// and `AAMk…` on its messages — and means cached there *and nowhere else*:
  /// a Trash listing caches the threads it expands under Trash too, so an
  /// Inbox message with a deleted reply has a row there.
  Future<String?> _trashToRefileInto(String accountId, String emailId) async {
    final List<EmailFolder> folders;
    try {
      folders = await _folderLocalDatasource.getCachedFolders(accountId);
    } catch (_) {
      return null;
    }
    final trashFolderId = _trashFolderIn(
      folders,
      imap: _accountManager.accounts.any(
          (a) => a.id == accountId && a is ImapAccount),
    );
    if (trashFolderId == null) return null;
    final cachedIn = await _localDatasource.getCachedFolderIdsOf(
      accountId: accountId,
      emailId: emailId,
    );
    if (cachedIn.isEmpty || cachedIn.every((f) => f == trashFolderId)) {
      return null;
    }
    return trashFolderId;
  }

  /// Gmail's system label first — a user label may be called "Trash" too —
  /// then by name, a top-level folder before a nested one, in the order the
  /// provider's own delete looks: IMAP's `_findTrashPath` (Trash, Deleted
  /// Items, Deleted Messages), Deleted Items first on Microsoft, where a user
  /// folder called "Trash" is just a folder. Top level is a parent that is not
  /// itself a cached folder: Graph's root folders carry the mailbox root's id.
  static String? _trashFolderIn(
    List<EmailFolder> folders, {
    required bool imap,
  }) {
    for (final f in folders) {
      if (f.id == 'TRASH') return f.id;
    }
    final names = imap
        ? const ['trash', 'deleted items', 'deleted messages']
        : const ['deleted items', 'trash', 'deleted messages'];
    final ids = {for (final f in folders) f.id};
    bool topLevel(EmailFolder f) =>
        f.parentFolderId == null || !ids.contains(f.parentFolderId);
    for (final top in [true, false]) {
      for (final name in names) {
        for (final f in folders) {
          if (topLevel(f) == top &&
              f.displayName.trim().toLowerCase() == name) {
            return f.id;
          }
        }
      }
    }
    return null;
  }

  @override
  // Deliberately NOT outbox-first, unlike the other mutations above.
  // Emptying a folder can touch hundreds of messages server-side and has no
  // partial-progress visibility; going optimistic here would make the
  // "Delete All" shimmer always report success immediately and silently
  // strand a failed drain with no way for the UI to notice or recover — the
  // exact class of bug commit 7d29563 fixed on the network-first path
  // (re-fetch and restore on failure). Revisit once the outbox has failure
  // surfacing (see the delta-reconciliation/tombstone work), not before.
  Future<Either<Failure, Unit>> emptyFolder(
    String folderId, {
    bool permanentDelete = false,
  }) async {
    // Read before the await, as in getMailFolders: the folder id is this
    // account's, and a switch landing mid-request must not clear it from the
    // next account's cache.
    final accountId = _accountManager.activeAccount?.id;
    final result = await _execute(() async {
      await _accountManager.emailDatasource
          .emptyFolder(folderId, permanentDelete: permanentDelete);
      return unit;
    });
    result.fold((_) {}, (_) {
      if (accountId != null) {
        unawaited(_localDatasource.clearCacheForFolder(
          accountId: accountId,
          folderId: folderId,
        ));
      }
    });
    return result;
  }

  @override
  Future<Either<Failure, Uint8List>> downloadAttachment({
    required String messageId,
    required String attachmentId,
  }) async {
    return _execute(() => _accountManager.emailDatasource
        .downloadAttachment(messageId, attachmentId));
  }

  @override
  Future<Either<Failure, List<Email>>> getCachedEmails({
    required String accountId,
    required String folderId,
  }) async {
    try {
      final emails = await _localDatasource.getCachedEmails(
        accountId: accountId,
        folderId: folderId,
      );
      return Right(emails);
    } on CacheException catch (e) {
      return Left(CacheFailure(message: e.message));
    } catch (e) {
      return Left(CacheFailure(message: e.toString()));
    }
  }

  @override
  Future<Either<Failure, Unit>> cacheEmails({
    required String accountId,
    required String folderId,
    required List<Email> emails,
    ListingWindow? window,
  }) async {
    try {
      await _localDatasource.cacheEmails(
        accountId: accountId,
        folderId: folderId,
        emails: emails,
        window: window,
      );
      return const Right(unit);
    } on CacheException catch (e) {
      return Left(CacheFailure(message: e.message));
    } catch (e) {
      return Left(CacheFailure(message: e.toString()));
    }
  }

  @override
  Future<Either<Failure, Unit>> forgetCachedEmails(List<String> emailIds) async {
    final accountId = _accountManager.activeAccount?.id;
    if (accountId == null || emailIds.isEmpty) return const Right(unit);
    return _executeLocal(() async {
      for (final id in emailIds) {
        // Tombstoned as well as deleted, for the same reason every other
        // removal here is: a server snapshot built before this ran can still be
        // in flight, and re-caching it would put the row straight back.
        _tombstoneRemoval(accountId, id);
        // The message itself is untouched — it still exists, in Sent or
        // wherever it was already filed — so its inline images stay put rather
        // than being re-downloaded when that folder is next opened.
        await _localDatasource.deleteEmailFromCache(
          accountId: accountId,
          emailId: id,
          evictInlineAttachments: false,
        );
      }
      return unit;
    });
  }

  @override
  Future<Either<Failure, Unit>> clearCacheForAccount(String accountId) async {
    try {
      await _localDatasource.clearCacheForAccount(accountId);
      return const Right(unit);
    } on CacheException catch (e) {
      return Left(CacheFailure(message: e.message));
    } catch (e) {
      return Left(CacheFailure(message: e.toString()));
    }
  }

  @override
  Future<Either<Failure, Unit>> clearCacheForFolder({
    required String accountId,
    required String folderId,
  }) async {
    try {
      await _localDatasource.clearCacheForFolder(
        accountId: accountId,
        folderId: folderId,
      );
      return const Right(unit);
    } on CacheException catch (e) {
      return Left(CacheFailure(message: e.message));
    } catch (e) {
      return Left(CacheFailure(message: e.toString()));
    }
  }

  @override
  Future<Either<Failure, Uint8List>> getRawEmailBytes(String id) async {
    return _execute(() => _accountManager.emailDatasource.getRawEmailBytes(id));
  }

  @override
  Future<Either<Failure, EmailFolder>> createFolder({
    required String parentFolderId,
    required String displayName,
  }) async {
    return _execute(() async {
      // Every datasource returns the id the server assigned (Graph folder id,
      // Gmail label id, IMAP path), so the created folder can be handed back
      // whole. The caller doesn't have to wait for a folder-tree fetch to
      // learn it exists — and because the id is the server's, not a local
      // stand-in, the folder is a valid move destination straight away.
      final id = await _accountManager.emailDatasource.createFolder(
        parentFolderId: parentFolderId,
        displayName: displayName,
      );
      return EmailFolder(
        id: id,
        displayName: displayName,
        totalItemCount: 0,
        unreadItemCount: 0,
        parentFolderId: parentFolderId.isEmpty ? null : parentFolderId,
      );
    });
  }

  /// The folder cache is renamed *before* the provider is asked, and put back
  /// if the provider refuses (or the request never goes out — an offline
  /// rename is refused by [_execute] before the datasource sees it).
  ///
  /// The cache is what the next cold load, the poller and the background
  /// service read, so leaving the old name in it until the next tree fetch
  /// rewrote it meant a rename the user had just watched happen could come
  /// back under its old name from any of them. A cache failure on either
  /// write is logged and otherwise ignored: the cache is a copy, and the
  /// server's answer is the one that counts.
  ///
  /// When the id changes with the rename (IMAP — the id is the path) the
  /// cached row is left under the old id carrying the new name: every
  /// descendant's id changed too, and only the next tree fetch — which
  /// replaces the cache wholesale — can say what they are now.
  @override
  Future<Either<Failure, String>> renameFolder({
    required String folderId,
    required String newDisplayName,
  }) async {
    final accountId = _accountManager.activeAccount?.id;
    final previous = accountId == null
        ? null
        : await _renameCachedFolder(
            accountId: accountId,
            folderId: folderId,
            displayName: newDisplayName,
          );

    final result = await _execute(
      () => _accountManager.emailDatasource.renameFolder(
        folderId: folderId,
        newDisplayName: newDisplayName,
      ),
    );

    if (result.isLeft() && previous != null) {
      await _renameCachedFolder(
        accountId: accountId!,
        folderId: folderId,
        displayName: previous.displayName,
      );
    }
    return result;
  }

  /// Renames [folderId] in the folder cache and returns the row as it was, or
  /// null when the folder is not cached (nothing to rename, nothing to put
  /// back). Never throws: see [renameFolder].
  Future<EmailFolder?> _renameCachedFolder({
    required String accountId,
    required String folderId,
    required String displayName,
  }) async {
    try {
      final cached = await _folderLocalDatasource.getCachedFolders(accountId);
      final folder = cached.where((f) => f.id == folderId).firstOrNull;
      if (folder == null) return null;
      await _folderLocalDatasource.cacheFolders(
        accountId: accountId,
        folders: [folder.copyWith(displayName: displayName)],
      );
      return folder;
    } catch (e) {
      debugPrint('[EmailRepository] folder cache rename of $folderId '
          'failed: $e');
      return null;
    }
  }

  @override
  Future<Either<Failure, Unit>> deleteFolder({required String folderId}) async {
    return _execute(() async {
      await _accountManager.emailDatasource.deleteFolder(folderId: folderId);
      return unit;
    });
  }

  @override
  Future<Either<Failure, String>> moveFolder({
    required String folderId,
    required String newParentFolderId,
  }) async {
    return _execute(() => _accountManager.emailDatasource.moveFolder(
          folderId: folderId,
          newParentFolderId: newParentFolderId,
        ));
  }

  @override
  Future<Either<Failure, List<Email>>> searchEmails({
    String? folderId,
    required String query,
    int top = 50,
  }) {
    return _execute(() => _accountManager.emailDatasource.searchEmails(
          folderId: folderId,
          query: query,
          top: top,
        ));
  }

  @override
  Future<Either<Failure, List<Email>>> getConversationThread({
    required String conversationId,
    String? folderId,
  }) {
    return _execute(
        () => _accountManager.emailDatasource.getConversationMessages(
              conversationId,
              folderId: folderId,
            ));
  }

  @override
  Future<Either<Failure, String>> createServerDraft({
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) {
    return _execute(() => _accountManager.emailDatasource.createServerDraft(
          toAddresses: toAddresses,
          ccAddresses: ccAddresses,
          bccAddresses: bccAddresses,
          subject: subject,
          body: body,
          bodyType: bodyType,
          newAttachments: newAttachments,
        ));
  }

  @override
  Future<Either<Failure, String>> updateServerDraft({
    required String draftId,
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) {
    return _execute(() => _accountManager.emailDatasource.updateServerDraft(
          draftId: draftId,
          toAddresses: toAddresses,
          ccAddresses: ccAddresses,
          bccAddresses: bccAddresses,
          subject: subject,
          body: body,
          bodyType: bodyType,
          newAttachments: newAttachments,
        ));
  }

  @override
  Future<Either<Failure, Unit>> deleteServerDraft({required String draftId}) {
    return _execute(() async {
      await _accountManager.emailDatasource.deleteServerDraft(draftId: draftId);
      return unit;
    });
  }

  /// Wraps a call that actually reaches the network. Fails fast instead of
  /// waiting on an HTTP client's connect timeout (tens of seconds) before
  /// the caller can fall back to the cache.
  Future<Either<Failure, T>> _execute<T>(Future<T> Function() fn) async {
    if (!await _connectivityService.isOnline) {
      return const Left(NetworkFailure(message: 'No network connection'));
    }
    return _executeLocal(fn);
  }

  /// Same exception-to-Failure mapping as [_execute], but for bodies that
  /// only touch the outbox/cache (no network call) — an offline gate here
  /// would wrongly block the very thing that's supposed to work offline.
  Future<Either<Failure, T>> _executeLocal<T>(Future<T> Function() fn) async {
    try {
      return Right(await fn());
    } on AuthException catch (e) {
      return Left(AuthFailure(message: e.message));
    } on NetworkException catch (e) {
      return Left(NetworkFailure(message: e.message));
    } on ServerException catch (e) {
      return Left(ServerFailure(message: e.message, statusCode: e.statusCode));
    } on CacheException catch (e) {
      return Left(CacheFailure(message: e.message));
    } on StateError catch (e) {
      return Left(AuthFailure(message: e.message));
    } catch (e) {
      return Left(ServerFailure(message: e.toString()));
    }
  }
}
