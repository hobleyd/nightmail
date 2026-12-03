import 'dart:convert';

import '../../core/error/exceptions.dart';
import '../../data/datasources/local/email_local_datasource.dart';
import '../../data/datasources/local/pending_operations_datasource.dart';
import '../../data/datasources/remote/spam_db_sync_datasource.dart';
import '../accounts/account.dart';
import '../accounts/account_manager.dart';
import '../network/connectivity_service.dart';
import 'calendar_outbox_drain_service.dart';
import 'imap_connection_gate.dart';
import 'recent_mutation_store.dart';
import 'spam_db_sync_service.dart';

/// Replays queued mutations (see [PendingOperationsDatasource]) against the
/// server so an offline/optimistic mutation eventually reaches the mailbox.
///
/// Operations for an account are drained strictly in the order they were
/// queued, one at a time. This is deliberate, not just simple: a move
/// followed by another op on the same message (e.g. mark-read-then-move)
/// must see the first op's outcome — including a possible id change — before
/// the second is sent. Draining out of order, or in parallel, risks sending
/// a later op against an id the server has already replaced. On a failure,
/// only the remaining queued ops *for that same message* are skipped this
/// pass (left queued, retried next call) — a single permanently-failing op
/// (e.g. a move to a folder that no longer exists) must not head-of-line
/// block every other message's unrelated mutations.
class OutboxDrainService {
  OutboxDrainService({
    required this._pendingOperations,
    required this._localDatasource,
    required this._accountManager,
    required this._connectivityService,
    required this._spamDbSyncService,
    required this._calendarDrainService,
    required this._imapConnectionGate,
    required this._recentMutations,
  });

  final PendingOperationsDatasource _pendingOperations;
  final EmailLocalDatasource _localDatasource;
  final AccountManager _accountManager;
  final ConnectivityService _connectivityService;
  final SpamDbSyncService _spamDbSyncService;
  final ImapConnectionGate _imapConnectionGate;

  /// Re-armed here, at the moment the server acknowledges a removal — not only
  /// when the repository queued it.
  ///
  /// The repository records a removal tombstone as it enqueues the op, and the
  /// tombstone lives 30 s. But the op itself can take longer than that to
  /// reach the server: this drain waits for connectivity, chains behind the
  /// calendar drain and any drain already in flight, and a throttled Graph
  /// move sits out `Retry-After` up to five times. Once the op is dequeued
  /// nothing but the tombstone keeps the id out of a fetch, so a tombstone
  /// that lapsed *before* the server did the move guarded nothing — and
  /// Exchange Online answers a folder listing from a replica seconds behind
  /// the change, so the first snapshot after a slow drain re-cached the row
  /// the user had deleted, and the next delta took it away again. Observed
  /// as a deleted message that vanished, came back, and vanished.
  ///
  /// Recording it again here starts the 30 s from the acknowledgement, which
  /// is the window every reconciliation reader was written for.
  final RecentMutationStore _recentMutations;

  /// Queued calendar mutations are replayed before this queue is, because some
  /// of them are addressed by *message* id — see [_drainInner].
  final CalendarOutboxDrainService _calendarDrainService;

  /// Backstop so a permanently-failing op can't hammer the server on every
  /// poll forever (observed: ops stuck at thousands of retries). Once a
  /// mutation has failed this many times it is dropped rather than requeued.
  static const int _maxOpRetries = 25;

  /// Chains concurrent [drainForAccount] calls for the same account so at
  /// most one drain touches that account's shared IMAP connection at a time.
  /// Callers fire drains unawaited from multiple places (right after a
  /// mutation, on every poll tick, on reconnect) with no coordination between
  /// them — without this, two drains racing the same connection could
  /// interleave a SELECT from one with an EXPUNGE from the other and corrupt
  /// the wrong mailbox. Chaining (rather than dropping a call while one is
  /// in flight) still guarantees an op queued mid-drain gets picked up: the
  /// next drain re-reads getPendingOperations() after the prior one finishes.
  final Map<String, Future<void>> _inFlight = {};

  /// Drains every account's outbox. Safe to call opportunistically (app
  /// start, poll tick, network-restored) — accounts with an empty queue
  /// return immediately.
  Future<void> drainAll() async {
    for (final account in _accountManager.accounts) {
      await drainForAccount(account.id);
    }
  }

  Future<void> drainForAccount(String accountId) {
    final prior = _inFlight[accountId] ?? Future.value();
    final next = prior
        .then((_) => _drainInner(accountId))
        // A failed drain must not permanently wedge this account's chain —
        // the next call still needs to run even if this one threw.
        .catchError((_) {});
    _inFlight[accountId] = next;
    return next;
  }

  Future<void> _drainInner(String accountId) async {
    // A drain is also fired immediately, fire-and-forget, right after every
    // mutation (see EmailRepositoryImpl) — not just from the periodic poll,
    // which already gates on connectivity before calling in here. Without
    // this check here too, mutating something while offline would still
    // send a real request straight into the HTTP client's own ~30s connect
    // timeout in the background on every single mutation, instead of
    // failing fast and simply waiting for the next drain attempt.
    if (!await _connectivityService.isOnline) return;

    // Queued calendar mutations go first, and this ordering is load-bearing.
    // An RSVP or a remove-from-calendar is addressed to the *invitation email's*
    // id — Graph resolves `/messages/{id}/accept` itself, and the other
    // providers read the `UID` out of that message's ICS. The reading pane
    // deletes the invitation as soon as it has been answered, so draining this
    // queue first would delete the very message the calendar op needs and turn
    // the RSVP into a 404.
    //
    // Returns immediately when the calendar queue is empty, which is the usual
    // case; the two services keep separate in-flight chains, so this cannot
    // deadlock against a calendar drain already running.
    await _calendarDrainService.drainForAccount(accountId);

    Account? account;
    for (final a in _accountManager.accounts) {
      if (a.id == accountId) {
        account = a;
        break;
      }
    }
    if (account == null) return;

    final ds = _accountManager.buildEmailDatasourceForAccount(account);
    final ops = await _pendingOperations.getPendingOperations(accountId);

    // The whole batch is fetched once up front, so a remap applied mid-loop
    // (op.emailId in the fetched list is a snapshot) wouldn't reach a later
    // op for the same message unless resolved through this map — it mirrors
    // the rewrite persisted to the DB via remapEmailId for anything not yet
    // drained this pass.
    final idRemap = <String, String>{};

    // Messages whose op chain hit a failure this pass — keyed by the
    // *original* queued emailId, same as [idRemap]. Remaining ops for that
    // message are skipped (left queued) without touching other messages.
    final quarantined = <String>{};

    for (final op in ops) {
      if (quarantined.contains(op.emailId)) continue;
      final emailId = idRemap[op.emailId] ?? op.emailId;
      try {
        // Gated for every provider, not just IMAP — the gate is a cheap
        // per-account lock and applying it uniformly avoids a provider
        // conditional here; it only actually contends against another
        // caller (MailPollerCubit, account migration) on an IMAP account,
        // whose single stateful connection is the reason this exists.
        await _imapConnectionGate.runExclusive(accountId, () async {
          switch (op.opType) {
            case PendingOperationType.delete:
              final newId = await ds.deleteEmail(emailId);
              // Null for an op queued before deletes were re-filed, or one out
              // of the trash itself: the repository dropped the row instead.
              final trashFolderId = _destinationOf(op);
              if (trashFolderId == null) {
                _tombstoneAcknowledgedRemoval(accountId, op.emailId, emailId);
              } else {
                // Exactly move's handling, so the trash row follows the id
                // Graph minted and a restore queued behind it in this pass is
                // sent with that id rather than one the server has retired.
                await _remapIfNeeded(accountId, emailId, newId, trashFolderId);
                _tombstoneAcknowledgedRemoval(
                  accountId,
                  op.emailId,
                  emailId,
                  destinationFolderId: trashFolderId,
                );
                if (newId != null) {
                  _recentMutations.recordArrival(
                      accountId, newId, trashFolderId);
                }
                if (newId != null && newId != emailId) {
                  idRemap[op.emailId] = newId;
                }
              }

            case PendingOperationType.move:
              final payload = jsonDecode(op.payload) as Map<String, dynamic>;
              final destinationFolderId =
                  payload['destinationFolderId'] as String;
              final newId = await ds.moveEmail(emailId, destinationFolderId);
              await _remapIfNeeded(accountId, emailId, newId, destinationFolderId);
              _tombstoneAcknowledgedRemoval(
                accountId,
                op.emailId,
                emailId,
                destinationFolderId: destinationFolderId,
              );
              if (newId != null) {
                _recentMutations.recordArrival(
                    accountId, newId, destinationFolderId);
              }
              // Keyed by the *original* queued id (not the already-resolved
              // emailId) so a message remapped twice in one pass still
              // resolves to its final id via this single lookup.
              if (newId != null && newId != emailId) idRemap[op.emailId] = newId;

            case PendingOperationType.junk:
              final newId = await ds.reportJunk(emailId);
              await _remapIfNeeded(accountId, emailId, newId, 'junkemail');
              _tombstoneAcknowledgedRemoval(accountId, op.emailId, emailId);
              if (newId != null && newId != emailId) idRemap[op.emailId] = newId;

            case PendingOperationType.notJunk:
              final newId = await ds.notJunk(emailId);
              await _remapIfNeeded(accountId, emailId, newId, 'inbox');
              _tombstoneAcknowledgedRemoval(accountId, op.emailId, emailId);
              if (newId != null && newId != emailId) idRemap[op.emailId] = newId;

            case PendingOperationType.markRead:
              final payload = jsonDecode(op.payload) as Map<String, dynamic>;
              await ds.updateEmailReadStatus(
                id: emailId,
                isRead: payload['isRead'] as bool,
              );

            case PendingOperationType.emptyFolder:
              final payload = jsonDecode(op.payload) as Map<String, dynamic>;
              await ds.emptyFolder(
                op.folderId!,
                permanentDelete: payload['permanentDelete'] as bool? ?? false,
              );

            case PendingOperationType.spamDbPush:
              // Only IMAP datasources implement this; other providers never
              // have this op type queued (see SpamDbSyncService.enqueuePush,
              // gated on ImapAccount at the call site) but guard defensively.
              if (ds is SpamDbSyncDatasource) {
                await _spamDbSyncService.pushForAccount(
                    accountId, ds as SpamDbSyncDatasource);
              }
          }
        });
        await _pendingOperations.removeOperation(op.id);
      } catch (e) {
        // A delete/junk that 404s means the target message no longer exists
        // server-side, so the mutation's intent — that message gone from its
        // old location — is already satisfied; retrying can never succeed.
        // Drop it. Likewise drop any op that has exhausted its retry budget,
        // so one permanently-failing mutation can't re-fail on every poll
        // indefinitely. Everything else is recorded and left queued to retry
        // next pass.
        //
        // A **move** is deliberately not in that set. Its intent is that the
        // message *arrives* somewhere, which a 404 says nothing about: the id
        // is either stale (the message is still sitting in the source folder
        // under an id the server has since replaced) or genuinely gone. In the
        // stale case the move simply has not happened, and recording it as done
        // discards it silently — the repository already dropped the cache row
        // and returned success, so the message vanishes locally and comes back
        // on the next folder sync with nothing queued to explain it. Leaving it
        // queued preserves last_error and lets the retry budget be what ends it.
        // **notJunk** is a move (back to the inbox) wearing junk's clothes, and
        // follows move's reasoning rather than junk's for the same reason.
        final targetGone = e is ServerException &&
            e.statusCode == 404 &&
            (op.opType == PendingOperationType.delete ||
                op.opType == PendingOperationType.junk);
        final exhausted = op.retryCount + 1 >= _maxOpRetries;
        if (targetGone || exhausted) {
          await _pendingOperations.removeOperation(op.id);
          // The id is gone from the server either way; a lagging listing can
          // still name it, and the op that kept it out has just been dropped.
          if (targetGone) {
            _tombstoneAcknowledgedRemoval(accountId, op.emailId, emailId);
            // The repository re-filed a deleted message into the trash; there
            // is no message behind that row to restore.
            if (op.opType == PendingOperationType.delete &&
                _destinationOf(op) != null) {
              await _localDatasource.deleteEmailFromCache(
                accountId: accountId,
                emailId: emailId,
              );
            }
          }
        } else {
          await _pendingOperations.recordFailure(
              id: op.id, error: e.toString());
        }
        quarantined.add(op.emailId);
      }
    }
  }

  /// See [_recentMutations]. Both the id the op was queued under and the one
  /// it was sent with are recorded: a snapshot taken before an earlier remap
  /// in this pass carries the former, one taken after it the latter.
  ///
  /// Deliberately *not* the id the server assigned the moved copy. That copy
  /// is the message's new home — tombstoning it would drop it from the
  /// destination folder's own listing for the life of the tombstone, so a
  /// message filed into Archive would be missing from Archive for 30 s. It is
  /// recorded as an *arrival* instead, so an Exchange replica still behind the
  /// move cannot list Archive without it and wipe the row the rename filed.
  ///
  /// [destinationFolderId] is a move's destination. Gmail keeps the id across
  /// a move, so the queued id *is* the new home; carrying the destination is
  /// what keeps the tombstone out of that folder's listing.
  void _tombstoneAcknowledgedRemoval(
    String accountId,
    String queuedId,
    String sentId, {
    String? destinationFolderId,
  }) {
    _recentMutations.recordRemoval(accountId, queuedId,
        destinationFolderId: destinationFolderId);
    if (sentId != queuedId) {
      _recentMutations.recordRemoval(accountId, sentId,
          destinationFolderId: destinationFolderId);
    }
  }

  /// Where a queued move or delete re-filed the message, or null.
  static String? _destinationOf(PendingOperationRecord op) {
    try {
      final payload = jsonDecode(op.payload) as Map<String, dynamic>;
      return payload['destinationFolderId'] as String?;
    } catch (_) {
      return null;
    }
  }

  Future<void> _remapIfNeeded(
    String accountId,
    String oldId,
    String? newId,
    String newFolderId,
  ) async {
    // Unknown new id (e.g. IMAP, which doesn't currently report the UID a
    // move assigns) — leave the cache row and any queued ops alone rather
    // than guess. The next full folder sync will reconcile it.
    if (newId == null) return;
    if (newId != oldId) {
      await _pendingOperations.remapEmailId(
        accountId: accountId,
        oldEmailId: oldId,
        newEmailId: newId,
      );
    }
    // Still relocate the cache row to the new folder even when the id is
    // unchanged (Gmail: a label change keeps the same message id).
    await _localDatasource.renameCachedEmailId(
      accountId: accountId,
      oldEmailId: oldId,
      newEmailId: newId,
      newFolderId: newFolderId,
    );
  }
}
