import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:fpdart/fpdart.dart';

import '../../../core/error/failures.dart';
import '../../../core/utils/stale_data_retry.dart';
import '../../../domain/entities/email.dart';
import '../../../domain/entities/folder_listing.dart';
import '../../../domain/usecases/classify_emails.dart';
import '../../../domain/usecases/delete_email.dart';
import '../../../domain/usecases/forget_cached_emails.dart';
import '../../../domain/usecases/get_conversation_thread.dart';
import '../../../domain/usecases/get_email.dart';
import '../../../domain/usecases/not_junk.dart';
import '../../../domain/usecases/report_junk.dart';
import '../../../domain/usecases/report_phishing.dart';
import '../../../domain/usecases/search_emails.dart';
import '../../../domain/usecases/train_spam_filter.dart';
import '../../../infrastructure/accounts/account.dart';
import '../../../domain/usecases/empty_folder.dart';
import '../../../domain/usecases/get_cached_emails.dart';
import '../../../domain/usecases/get_emails.dart';
import '../../../domain/usecases/get_folder_coverage.dart';
import '../../../domain/usecases/mark_email_as_read.dart';
import '../../../domain/usecases/move_email.dart';
import '../../../domain/usecases/remove_conversation_from_folder.dart';
import '../../../domain/usecases/record_known_senders.dart';
import '../../../data/datasources/remote/email_remote_datasource.dart';
import '../../../infrastructure/accounts/account_manager.dart';
import '../../../infrastructure/sync/body_prefetch_service.dart';
import '../../../infrastructure/sync/outbox_drain_service.dart';
import '../../../infrastructure/sync/spam_db_sync_service.dart';
import 'email_list_event.dart';
import 'email_list_state.dart';

const _pageSize = 25;
const _defaultFolderKey = '__DEFAULT__';

class EmailListBloc extends Bloc<EmailListEvent, EmailListState> {
  EmailListBloc({
    required this._getEmails,
    required this._getCachedEmails,
    required this._getFolderCoverage,
    required this._forgetCachedEmails,
    required this._markEmailAsRead,
    required this._moveEmail,
    required this._removeConversationFromFolder,
    required this._reportJunk,
    required this._reportPhishing,
    required this._notJunk,
    required this._deleteEmail,
    required this._emptyFolder,
    required this._accountManager,
    required this._recordKnownSenders,
    required this._classifyEmails,
    required this._trainSpamFilter,
    required this._searchEmails,
    required this._getEmail,
    required this._getConversationThread,
    required this._spamDbSyncService,
    required this._outboxDrainService,
    required BodyPrefetchService bodyPrefetchService,
    this._staleRetryDelays = staleDataRetryDelays,
    this._sentCopySettleDelay = _defaultSentCopySettleDelay,
  })  : _bodyPrefetch = bodyPrefetchService,
        super(const EmailListInitial()) {
    on<EmailListLoadRequested>(_onLoadRequested);
    on<EmailListLoadMoreRequested>(_onLoadMoreRequested);
    on<EmailListRefreshRequested>(_onRefreshRequested);
    on<EmailListMessageSent>(_onMessageSent);
    on<EmailListCacheRefreshRequested>(_onCacheRefreshRequested);
    on<EmailListMarkReadRequested>(_onMarkReadRequested);
    on<EmailListMarkThreadReadRequested>(_onMarkThreadReadRequested);
    on<EmailListToggleConversation>(_onToggleConversation);
    on<EmailListEmailsMoved>(_onEmailsMoved);
    on<EmailListEmailDeleted>(_onEmailDeleted);
    on<EmailListGhostRemoved>(_onGhostRemoved);
    on<EmailListEmailsBulkDeleted>(_onEmailsBulkDeleted);
    on<EmailListConversationDeleted>(_onConversationDeleted);
    on<EmailListJunkReported>(_onJunkReported);
    on<EmailListPhishingReported>(_onPhishingReported);
    on<EmailListNotJunkReported>(_onNotJunkReported);
    on<EmailListFolderEmptied>(_onFolderEmptied);
    on<EmailListCleared>(_onCleared);
    on<EmailListSearchModeActivated>(_onSearchModeActivated);
    on<EmailListSearchRequested>(_onSearchRequested);
    on<EmailListSearchCleared>(_onSearchCleared);
    on<EmailListThreadFocusRequested>(_onThreadFocusRequested);
    on<EmailListThreadFocusCleared>(_onThreadFocusCleared);
    on<EmailListResultsFocusRequested>(_onResultsFocusRequested);
    on<EmailListResultsFocusCleared>(_onResultsFocusCleared);
  }

  final GetEmails _getEmails;
  final BodyPrefetchService _bodyPrefetch;
  final GetCachedEmails _getCachedEmails;
  final GetFolderCoverage _getFolderCoverage;
  final ForgetCachedEmails _forgetCachedEmails;
  final MarkEmailAsRead _markEmailAsRead;
  final MoveEmail _moveEmail;
  final RemoveConversationFromFolder _removeConversationFromFolder;
  final ReportJunk _reportJunk;
  final ReportPhishing _reportPhishing;
  final NotJunk _notJunk;
  final DeleteEmail _deleteEmail;
  final EmptyFolder _emptyFolder;
  final AccountManager _accountManager;
  final RecordKnownSenders _recordKnownSenders;
  final ClassifyEmails _classifyEmails;
  final TrainSpamFilter _trainSpamFilter;
  final SearchEmails _searchEmails;
  final GetEmail _getEmail;
  final GetConversationThread _getConversationThread;
  final SpamDbSyncService _spamDbSyncService;
  final OutboxDrainService _outboxDrainService;
  final List<Duration> _staleRetryDelays;

  /// How long [_onMessageSent] gives a provider to file the Sent copy before
  /// re-reading the listing once more.
  final Duration _sentCopySettleDelay;
  static const _defaultSentCopySettleDelay = Duration(seconds: 5);

  /// Margin for this machine's clock against the server's stamp on the Sent
  /// copy — see [_showsSentCopy].
  static const _sentCopyClockSkew = Duration(minutes: 2);

  Timer? _sentCopyRetry;

  /// Makes each reported failure a distinct state — see
  /// [EmailListActionFailure.sequence].
  int _actionFailureSequence = 0;

  /// The server-side skip offset for a folder whose cache vouches for nothing
  /// (no active account, or the write that would have said failed) — the
  /// paging every folder used before the cache kept more than a page. Tracked
  /// apart from the in-memory email count, which cross-folder conversation
  /// expansion inflates.
  int _serverOffset = 0;

  /// Threads read from the cache per window: what a folder open paints and
  /// what each Load More adds while the cache still has more.
  static const _cacheWindowThreads = 100;

  /// How much of the folder on screen the cache vouches for, as of the last
  /// read — see [FolderCoverage]. The list only ever continues into cached
  /// rows inside it, and the network listing continues from its edge.
  FolderCoverage _coverage = const FolderCoverage();

  /// The last cached thread on screen, where the next cache window starts.
  CacheCursor? _cacheAfter;

  /// Whether the cache has nothing more inside the coverage than what is on
  /// screen, so Load More goes to the network (or stops, at a complete one).
  bool _cacheExhausted = false;

  /// The network continuation below the coverage: a cutoff fixed for the
  /// whole scroll (see `EmailRemoteDatasource.getEmails` on why it must not
  /// move), how far into that listing it has paged, and the top of the
  /// stretch the next page answers for.
  DateTime? _netBefore;
  int _netOffset = 0;
  DateTime? _netWindowEnd;

  bool get _hasCoverage => _coverage.complete || _coverage.coveredFrom != null;

  /// The oldest thread a cache read may return: the coverage's edge, or
  /// nothing at all once the cache holds the whole folder.
  DateTime? get _coverageFrom =>
      _coverage.complete ? null : _coverage.coveredFrom;

  /// Whether anything lies beyond the rows on screen.
  bool get _hasMoreBeyondCache => !(_coverage.complete && _cacheExhausted);

  void _resetPaging() {
    _cacheAfter = null;
    _cacheExhausted = false;
    _netBefore = null;
    _netOffset = 0;
    _netWindowEnd = null;
  }

  Future<void> _loadCoverage(String accountId, String folderKey) async {
    final result = await _getFolderCoverage(
        GetFolderCoverageParams(accountId: accountId, folderId: folderKey));
    _coverage = result.getOrElse((_) => const FolderCoverage());
  }

  /// The top of the folder's cache, at least [threads] threads, inside the
  /// coverage; null when the read failed or, with [requireCoverage], when the
  /// cache vouches for nothing beyond the page just listed. Resets the paging
  /// to continue below what it returns.
  Future<List<Email>?> _readCacheTop(
    String accountId,
    String folderKey, {
    int threads = _cacheWindowThreads,
    bool requireCoverage = true,
  }) async {
    if (requireCoverage && !_hasCoverage) return null;
    final result = await _getCachedEmails(GetCachedEmailsParams(
      accountId: accountId,
      folderId: folderKey,
      from: _coverageFrom,
      limitThreads: threads,
    ));
    return result.fold((_) => null, (rows) {
      _resetPaging();
      _cacheAfter = lastThreadOf(rows);
      _cacheExhausted = threadKeys(rows).length < threads;
      return rows;
    });
  }

  /// What the folder shows once a fresh first page has landed: the page and
  /// the cached rows the coverage vouches for below it, read back from the
  /// cache the repository has just written the page into — so the list is
  /// the cache and a repaint from it can never disagree with what the load
  /// showed. At least [shownThreads] threads, so a folder the user had
  /// scrolled does not shrink back to a page on every refresh.
  ///
  /// The page alone when the cache has nothing to add: no account, an empty
  /// page (nothing was written, and the stale rows are not the folder), or a
  /// write that failed. A page row the read did not return is kept anyway.
  Future<({List<Email> emails, bool hasMore})> _folderAfterFreshPage(
    String? accountId,
    String? folderId,
    List<Email> fresh, {
    int shownThreads = 0,
  }) async {
    _resetPaging();
    _serverOffset = _pageSize;
    if (accountId == null || fresh.isEmpty) {
      _coverage = const FolderCoverage();
      return (emails: fresh, hasMore: fresh.length >= _pageSize);
    }
    final key = folderId ?? _defaultFolderKey;
    await _loadCoverage(accountId, key);
    final rows = await _readCacheTop(accountId, key,
        threads: max(_cacheWindowThreads, shownThreads));
    if (rows == null || rows.isEmpty) {
      return (emails: fresh, hasMore: fresh.length >= _pageSize);
    }
    final cachedIds = {for (final e in rows) e.id};
    final missing = [
      for (final e in fresh)
        if (!cachedIds.contains(e.id)) e,
    ];
    return (
      emails: missing.isEmpty ? rows : [...rows, ...missing],
      hasMore: _hasMoreBeyondCache,
    );
  }

  /// How many threads [emails] holds — what a re-read has to cover so the
  /// list does not shrink under the user.
  static int _threadCount(List<Email> emails) => threadKeys(emails).length;

  /// Bumped only by [_onLoadRequested] (a folder switch). Other handlers that
  /// emit after an await (refresh, load-more) capture it at the start and
  /// bail if it has changed by the time their await resolves, so a stale
  /// fetch for a folder the user has since navigated away from can't
  /// overwrite the newer folder's state. Events are handled with the default
  /// concurrent transformer, so without this multiple in-flight fetches for
  /// different folders can resolve out of order.
  int _activeRequestGeneration = 0;

  /// The generation of a thread focus still fetching its thread, so a clear
  /// that arrives first can cancel it — see [_onThreadFocusCleared].
  int? _pendingFocusGeneration;

  /// The folder [_onLoadRequested] last asked for. A repaint that arrives while
  /// the list is in a non-loaded state has no state to read the folder off, so
  /// it reloads this one.
  String? _lastLoadedFolderId;
  String? _lastLoadedFolderName;

  /// The account that was active when the folder on screen was chosen.
  ///
  /// `AccountManager.activeAccount` flips *before* `AccountCubit` emits, so
  /// between the switch and the `EmailListCleared` that follows it this bloc
  /// holds one account's folder id while the datasource, the cache key and the
  /// account id every use case reads have already become the next account's. A
  /// handler that reuses `currentFolderId` in that window addresses the new
  /// account with the old account's folder — and a folder id is only meaningful
  /// to the account it came from. Observed: a Graph inbox fetched under the
  /// Gmail label `INBOX` and cached under that key, a whole page of a mailbox
  /// filed where nothing lists it (and where a cache repaint then found it, and
  /// painted one account's Inbox under the other's name).
  ///
  /// Not cleared by [EmailListCleared]: that event *arrives* in the window this
  /// guards, so clearing there would disarm the guard for exactly as long as it
  /// is needed. The next [EmailListLoadRequested] — the only thing that
  /// establishes a folder — overwrites it, the same way [_lastLoadedFolderId]
  /// is handled.
  String? _loadedAccountId;

  /// Whether the folder on screen belongs to an account that is no longer the
  /// active one. Nothing may be fetched for it, cached under it, or read back
  /// out of the new account's cache by its id.
  bool get _folderBelongsToAnotherAccount =>
      _loadedAccountId != null &&
      _loadedAccountId != _accountManager.activeAccount?.id;

  /// Read marks made while a thread focus is still fetching. A linked email is
  /// marked as soon as it opens, and the fetch's copy can predate that.
  final Map<String, bool> _marksDuringFocus = {};

  /// A cache repaint that arrived while search results or a focused thread were
  /// on screen. Repainting from the folder then would wipe out what the user is
  /// looking at, so the signal is held rather than dropped and applied when the
  /// folder listing comes back — see [_onSearchCleared] / [_onThreadFocusCleared].
  bool _pendingCacheRepaint = false;

  Future<void> _onLoadRequested(
    EmailListLoadRequested event,
    Emitter<EmailListState> emit,
  ) async {
    _serverOffset = 0;
    // This load supersedes any repaint owed to a view that is going away.
    _pendingCacheRepaint = false;
    _lastLoadedFolderId = event.folderId;
    _lastLoadedFolderName = event.folderDisplayName;
    final myGeneration = ++_activeRequestGeneration;
    final accountId = _accountManager.activeAccount?.id;
    final warmDatasource = _datasourceForWarming(accountId);
    // This load is what binds the folder to an account — see
    // [_folderBelongsToAnotherAccount].
    _loadedAccountId = accountId;
    final folderKey = event.folderId ?? _defaultFolderKey;
    List<Email> cachedEmails = [];
    // Preserve in-flight Delete All tracking across a folder switch — it is
    // keyed by folder id, not tied to whichever folder happens to be on
    // screen, so navigating away must not make its shimmer vanish.
    final priorEmptyingIds =
        state is EmailListLoaded ? (state as EmailListLoaded).emptyingFolderIds : const <String>{};

    // Phase 1: serve cache immediately so the UI has content with no spinner
    //
    // A window of it, not the whole folder: the cache can hold every message
    // the folder has (the listing replaces a window at a time and the offline
    // backfill fills the rest), and each row read is decrypted here on the UI
    // isolate. Inside the coverage when there is one; a folder no listing has
    // vouched for yet shows the newest of whatever it holds, as it always did.
    _coverage = const FolderCoverage();
    _resetPaging();
    if (accountId != null) {
      await _loadCoverage(accountId, folderKey);
      if (myGeneration != _activeRequestGeneration) return;
      final cached =
          await _readCacheTop(accountId, folderKey, requireCoverage: false);
      if (myGeneration != _activeRequestGeneration) return;
      if (cached == null || cached.isEmpty) {
        emit(const EmailListLoading());
      } else {
        cachedEmails = cached;
        emit(EmailListLoaded(
          emails: cached,
          hasMore: true,
          isLoadingFresh: true,
          currentFolderId: event.folderId,
          currentFolderName: event.folderDisplayName,
          emptyingFolderIds: priorEmptyingIds,
        ));
      }
    } else {
      emit(const EmailListLoading());
    }

    // Phase 2: network fetch — always attempted regardless of cache state.
    //
    // A failure with cached mail on screen keeps that mail visible and says
    // nothing, which is right, but on its own leaves the folder frozen at
    // whatever was on disk when the app was last closed — nothing loads it
    // again until the user refreshes by hand. So retry a few times: the first
    // fetch of a session is the one most likely to fail transiently (see
    // [staleDataRetryDelays]).
    List<Email>? loaded;
    for (var attempt = 0;; attempt++) {
      final result = await _getEmails(GetEmailsParams(
        folderId: event.folderId,
        top: _pageSize,
      ));
      if (isClosed || myGeneration != _activeRequestGeneration) return;

      // The page is in the cache by now (the repository awaits a top page's
      // write), so the folder is read back from it — see
      // [_folderAfterFreshPage].
      final view = await result.fold(
        (_) async => null,
        (fresh) => _folderAfterFreshPage(accountId, event.folderId, fresh,
            shownThreads: _threadCount(cachedEmails)),
      );
      if (isClosed || myGeneration != _activeRequestGeneration) return;

      result.fold(
        (failure) {
          debugPrint('[EmailList] fetch failed on attempt ${attempt + 1} for '
              '${event.folderDisplayName ?? event.folderId ?? 'default folder'} '
              '(${cachedEmails.isEmpty ? 'nothing to show' : '${cachedEmails.length} cached rows on screen'}): '
              '${failure.runtimeType} — ${failure.message}');
          if (cachedEmails.isNotEmpty) {
            // Keep cached emails visible; just clear the refresh indicator
            final s = state;
            if (s is EmailListLoaded) emit(s.copyWith(isLoadingFresh: false));
          } else {
            emit(EmailListError(message: failure.message));
          }
        },
        (freshEmails) {
          if (attempt > 0) {
            debugPrint('[EmailList] fetch recovered on attempt ${attempt + 1}');
          }
          loaded = freshEmails;
          final s = state;
          emit(EmailListLoaded(
            emails: view!.emails,
            hasMore: view.hasMore,
            isLoadingFresh: false,
            currentFolderId: event.folderId,
            currentFolderName: event.folderDisplayName,
            emptyingFolderIds: s is EmailListLoaded ? s.emptyingFolderIds : priorEmptyingIds,
          ));
          _recordSenders(freshEmails, event.folderDisplayName);
          _warmUnreadBodies(accountId, warmDatasource, freshEmails);
        },
      );

      // Only a stale list is worth retrying behind the user's back: with
      // nothing cached, the error emitted above is on screen already.
      if (loaded != null ||
          cachedEmails.isEmpty ||
          attempt >= _staleRetryDelays.length) {
        if (loaded == null && cachedEmails.isNotEmpty) {
          debugPrint('[EmailList] giving up after ${attempt + 1} attempts — '
              'the list on screen is the cached one');
        }
        break;
      }
      await Future<void>.delayed(_staleRetryDelays[attempt]);
      if (isClosed || myGeneration != _activeRequestGeneration) return;
    }
    if (loaded != null) {
      await _classifyAndTrainIfImap(emit, loaded!);
    }
  }

  /// The next stretch of the folder: from the cache while it has threads
  /// inside the coverage below the ones on screen — no network, no wait —
  /// and then from the server, continuing from the coverage's edge.
  Future<void> _onLoadMoreRequested(
    EmailListLoadMoreRequested event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded || !current.hasMore || current.isLoadingMore) {
      return;
    }
    // The page after this one belongs to the account this folder came from.
    if (_folderBelongsToAnotherAccount) return;
    final myGeneration = _activeRequestGeneration;
    final accountId = _accountManager.activeAccount?.id;
    final folderKey = current.currentFolderId ?? _defaultFolderKey;

    emit(current.copyWith(isLoadingMore: true));

    List<Email> appended(List<Email> rows) {
      final existingIds = current.emails.map((e) => e.id).toSet();
      return [
        for (final e in rows)
          if (!existingIds.contains(e.id)) e,
      ];
    }

    if (accountId != null && _hasCoverage && !_cacheExhausted) {
      final result = await _getCachedEmails(GetCachedEmailsParams(
        accountId: accountId,
        folderId: folderKey,
        from: _coverageFrom,
        after: _cacheAfter,
        limitThreads: _cacheWindowThreads,
      ));
      // Re-checked after every await, for the reason the network branch
      // below gives.
      if (myGeneration != _activeRequestGeneration) return;
      final rows = result.getOrElse((_) => const []);
      _cacheAfter = lastThreadOf(rows) ?? _cacheAfter;
      if (result.isLeft() || threadKeys(rows).length < _cacheWindowThreads) {
        _cacheExhausted = true;
      }
      final more = appended(rows);
      if (more.isNotEmpty || _coverage.complete) {
        emit(current.copyWith(
          emails: [...current.emails, ...more],
          hasMore: _hasMoreBeyondCache,
          isLoadingMore: false,
        ));
        return;
      }
    }

    // Below the coverage the listing continues from its edge, never from the
    // oldest row on screen: rows under the edge can be islands (a message
    // moved in, filed under its destination at once), and continuing from one
    // would skip everything between it and the edge for good.
    final continuing =
        accountId != null && _hasCoverage && !_coverage.complete;
    if (continuing) {
      _netBefore ??= _coverage.coveredFrom;
      _netWindowEnd ??= _coverage.coveredFrom;
    }
    final result = await _getEmails(continuing
        ? GetEmailsParams(
            folderId: current.currentFolderId,
            top: _pageSize,
            skip: _netOffset,
            olderThan: _netBefore,
            windowEnd: _netWindowEnd,
          )
        : GetEmailsParams(
            folderId: current.currentFolderId,
            top: _pageSize,
            skip: _serverOffset,
          ));
    // Re-check: the user may have switched folders (bumping the generation
    // via _onLoadRequested) while this page was in flight. `current` here is
    // still the pre-await snapshot, so emitting unconditionally would splice
    // this page onto — or replace — whatever folder is now on screen.
    if (myGeneration != _activeRequestGeneration) return;

    var hasMore = false;
    if (result.isRight()) {
      final page = result.getOrElse((_) => const []);
      if (continuing) {
        _netOffset += _pageSize;
        // The page was written over its window; if that joined onto the
        // coverage, the coverage now ends where the page does and the next
        // page's window starts there. A page that did not join (another
        // listing reset the coverage meanwhile) is only added, not replaced
        // over.
        final before = _coverage;
        await _loadCoverage(accountId, folderKey);
        if (myGeneration != _activeRequestGeneration) return;
        _netWindowEnd = _coverage != before ? _coverage.coveredFrom : null;
        _cacheExhausted = true;
        hasMore = page.isNotEmpty && !_coverage.complete;
      } else {
        _serverOffset += _pageSize;
        hasMore = page.length >= _pageSize;
      }
    }

    List<Email>? loadedMore;
    result.fold(
      (failure) => emit(EmailListError(message: failure.message)),
      (newEmails) {
        // Dedup: cross-folder expansion can return messages already in the
        // list, and an inclusive cutoff repeats the rows at its edge.
        final uniqueNew = appended(newEmails);
        loadedMore = uniqueNew;
        emit(current.copyWith(
          emails: [...current.emails, ...uniqueNew],
          hasMore: hasMore,
          isLoadingMore: false,
        ));
        _recordSenders(uniqueNew, current.currentFolderName);
      },
    );
    if (loadedMore != null) {
      await _classifyAndTrainIfImap(emit, loadedMore!);
    }
  }

  Future<void> _onRefreshRequested(
    EmailListRefreshRequested event,
    Emitter<EmailListState> emit,
  ) async {
    // Before anything else, including the thread and search branches below:
    // in that window nothing the state holds — folder id, thread, query —
    // belongs to the account a fetch would now go to. The load for the new
    // account is already on its way.
    if (_folderBelongsToAnotherAccount) return;

    final prior = state is EmailListLoaded ? state as EmailListLoaded : null;

    // The list may be showing a single conversation rather than the folder.
    // Refresh is also fired periodically in the background, so falling
    // through here would silently swap the thread for the folder listing.
    if (prior != null && prior.focusedThreadId != null) {
      await _refreshFocusedThread(prior, emit);
      return;
    }
    // Search results are not the folder's contents either. HomePage routes a
    // poll to the cache-refresh event while a search is up, but the manual
    // Refresh button and the mobile foreground timer both arrive here, so
    // re-run the query instead of replacing it with the folder listing.
    if (prior != null && prior.activeSearchQuery != null) {
      await _refreshSearch(prior, emit);
      return;
    }
    // Nor is an AI result set; it re-runs like a search.
    if (prior != null && prior.focusedResults != null) {
      await _refreshResults(prior, emit);
      return;
    }

    // A load already running will emit on its own account. Refreshing beside
    // it would race two fetches of the same generation, and the slower one —
    // this one, if it fell through to the mailbox-wide listing below — would
    // win the screen.
    if (state is EmailListLoading) return;

    _serverOffset = 0;
    final myGeneration = _activeRequestGeneration;
    // With nothing loaded — the folder's first fetch failed, or a repaint
    // arrived on an error — the folder has to come from the last load rather
    // than the state. `prior?.currentFolderId` here read null, and a null
    // folder is not "no folder": on Graph it is `/me/messages`, the newest
    // mail of the *whole mailbox*, cached under `__DEFAULT__` and painted into
    // whatever folder the panel still names. An empty Drafts folder showed
    // the Deleted Items, Junk and filed mail of the last few hours.
    final folderId = event.folderId ??
        (prior != null ? prior.currentFolderId : _lastLoadedFolderId);
    final folderName =
        prior != null ? prior.currentFolderName : _lastLoadedFolderName;
    final accountId = _accountManager.activeAccount?.id;
    final warmDatasource = _datasourceForWarming(accountId);

    if (prior != null) {
      emit(prior.copyWith(isLoadingFresh: true));
    }

    final result = await _getEmails(GetEmailsParams(
      folderId: folderId,
      top: _pageSize,
    ));
    // A folder switch (which bumps the generation via _onLoadRequested) while
    // this refresh was in flight means `folderId` no longer reflects what's
    // on screen — drop the stale result instead of overwriting the newer
    // folder's state.
    if (myGeneration != _activeRequestGeneration) return;

    List<Email>? refreshed;
    await result.fold(
      (failure) async {
        // Network failed — leave the existing (possibly cache-sourced) list
        // on screen untouched rather than wiping it out.
        final s = state;
        if (s is EmailListLoaded) {
          emit(s.copyWith(isLoadingFresh: false));
        } else {
          emit(EmailListError(message: failure.message));
        }
      },
      (emails) async {
        // The repository has replaced the page's window of the folder's cache
        // (awaited, inside getEmails) — so a message deleted or moved
        // elsewhere has stopped being listed — and the folder is read back
        // from it, keeping the rows the user had scrolled to.
        final view = await _folderAfterFreshPage(accountId, folderId, emails,
            shownThreads: prior == null ? 0 : _threadCount(prior.emails));
        if (myGeneration != _activeRequestGeneration) return;
        refreshed = emails;
        final s = state;
        emit(EmailListLoaded(
          emails: view.emails,
          hasMore: view.hasMore,
          currentFolderId: folderId,
          currentFolderName: folderName,
          // A refresh replaces the rows, not what the user has opened. The
          // thread they have just replied in is re-listed to show the reply
          // (_onMessageSent); collapsing it here hid the very row the
          // listing was fetched for.
          expandedConversationIds:
              s is EmailListLoaded ? s.expandedConversationIds : const {},
          emptyingFolderIds: s is EmailListLoaded ? s.emptyingFolderIds : const {},
        ));
        _recordSenders(emails, folderName);
        _warmUnreadBodies(accountId, warmDatasource, emails);
      },
    );
    if (refreshed != null) {
      await _classifyAndTrainIfImap(emit, refreshed!);
    }
  }

  /// The active account's datasource, captured beside [accountId] *before* the
  /// listing's await for the same reason the repository captures its own: an
  /// account switch mid-fetch must not warm one account's rows through the
  /// other's client. Null when there is no active account.
  EmailRemoteDatasource? _datasourceForWarming(String? accountId) {
    if (accountId == null) return null;
    try {
      return _accountManager.emailDatasource;
    } on StateError {
      return null;
    }
  }

  /// Warms the bodies of the unread rows on a page that has just been listed
  /// from the network, so the mail the user is about to click opens from the
  /// cache instead of with a download.
  ///
  /// A listing carries no bodies on any provider, and the poller's own warm
  /// only covers what a *sync* writes — new arrivals, a changed watched
  /// folder. What it never sees is the page a load or refresh fetched: the
  /// Inbox at launch, the folder just switched to, the account just switched
  /// to, the one Refresh re-listed. Each of those put thin rows on screen that
  /// opened with a round-trip.
  ///
  /// Unread rows only, and not the pages Load More fetches. Read mail the
  /// user never opened here is rarely opened later, and on Gmail every body
  /// is a `messages.get` at 20 units: a folder page already costs 1,010, and a
  /// user flipping between folders would spend a further 400 on each one's
  /// read mail. Unread rows are what gets clicked, and they bound the cost by
  /// how much new mail there is. Fire-and-forget: the service caps and orders
  /// the batch, swallows per-message failures and drops a batch that overlaps
  /// one already running for the account (the poller's, typically).
  void _warmUnreadBodies(
    String? accountId,
    EmailRemoteDatasource? datasource,
    List<Email> page,
  ) {
    if (accountId == null || datasource == null) return;
    final unread =
        page.where((e) => !e.isRead && e.body.isEmpty).toList(growable: false);
    if (unread.isEmpty) return;
    unawaited(_bodyPrefetch
        .prefetchBodies(
          accountId: accountId,
          datasource: datasource,
          emails: unread,
        )
        .catchError((Object e) {
      debugPrint('[EmailList] body warm failed for $accountId: $e');
    }));
  }

  @override
  Future<void> close() {
    _sentCopyRetry?.cancel();
    return super.close();
  }

  /// Re-reads the listing so the message's Sent copy joins its thread, and
  /// once more a beat later if the thread still shows no sign of it.
  ///
  /// The poll cannot do this. Both providers' Inbox sync is a folder-scoped
  /// delta — Graph's `/mailFolders/inbox/messages/delta`, Gmail's history
  /// reduced to the `INBOX` label — and the copy lives in Sent, so neither
  /// ever hands it to the Inbox's cache. Only a full folder listing carries
  /// the cross-folder expansion that lists a thread's Sent copies beside the
  /// message they answered, so a reply used to sit invisible until the user
  /// pressed Refresh. This is that Refresh, made automatic.
  ///
  /// Gmail's `messages.send` is synchronous: the copy is in the thread by the
  /// time the compose window hears back, and the first listing shows it.
  /// Graph's `/reply` is a 202 — the Sent Items copy is filed a moment later,
  /// or a listing is answered from a replica behind it — so the listing is
  /// read once more after [_sentCopySettleDelay]. Once, and only when the
  /// thread is known and shows no copy: a Gmail listing costs 1,010 quota
  /// units, and a copy already on screen has nothing left to wait for. A new
  /// message has no thread on screen to join, so it gets the one listing.
  Future<void> _onMessageSent(
    EmailListMessageSent event,
    Emitter<EmailListState> emit,
  ) async {
    _sentCopyRetry?.cancel();
    _sentCopyRetry = null;
    await _onRefreshRequested(const EmailListRefreshRequested(), emit);
    final threadId = event.conversationId;
    if (threadId == null || _showsSentCopy(threadId, event.sentAt)) return;
    _sentCopyRetry = Timer(_sentCopySettleDelay, () {
      _sentCopyRetry = null;
      if (!isClosed) add(const EmailListRefreshRequested());
    });
  }

  /// Whether the listing on screen holds a message of [threadId] that the
  /// user sent at or after [sentAt] — the Sent copy a refresh was waiting for.
  ///
  /// The server stamps the copy and this machine's clock said when the send
  /// came back, so the comparison allows [_sentCopyClockSkew]. A clock ahead
  /// of the server by more than that misses the copy and lists once more,
  /// which is harmless; one behind can only be fooled by an earlier reply of
  /// the user's own inside the margin. A from-less row is a draft, never a
  /// sent copy, and an account with no address cannot tell its own mail.
  bool _showsSentCopy(String threadId, DateTime sentAt) {
    final s = state;
    if (s is! EmailListLoaded) return false;
    final self =
        _accountManager.activeAccount?.emailAddress.trim().toLowerCase() ?? '';
    if (self.isEmpty) return false;
    final notBefore = sentAt.subtract(_sentCopyClockSkew);
    for (final email in s.emails) {
      if (email.conversationId != threadId) continue;
      final from = email.from.address.trim().toLowerCase();
      if (from.isEmpty || from != self) continue;
      if (!email.receivedDateTime.isBefore(notBefore)) return true;
    }
    return false;
  }

  Future<void> _onCacheRefreshRequested(
    EmailListCacheRefreshRequested event,
    Emitter<EmailListState> emit,
  ) async {
    final s = state;
    if (s is! EmailListLoaded) {
      // A load already running will emit on its own account.
      if (s is EmailListLoading) return;
      // Nothing on screen to repaint — which is exactly the cold start whose
      // first fetch failed, sitting on an error with an empty cache. This
      // signal is the poller saying it has data now, so load the folder
      // properly rather than discard it. Unless the folder it would reload is
      // the account being left's: the new account's own load is on its way.
      if (_folderBelongsToAnotherAccount) return;
      await _onLoadRequested(
        EmailListLoadRequested(
          folderId: _lastLoadedFolderId,
          folderDisplayName: _lastLoadedFolderName,
        ),
        emit,
      );
      return;
    }
    // Search results and a focused thread aren't the folder's contents —
    // repainting them from the folder cache would wipe out what the user is
    // looking at. HomePage routes those here on purpose, expecting the repaint
    // to be deferred rather than lost.
    if (!s.isShowingFolder) {
      _pendingCacheRepaint = true;
      return;
    }
    await _repaintFromCache(emit);
  }

  /// Repaints the list from the current folder's cached rows.
  Future<void> _repaintFromCache(Emitter<EmailListState> emit) async {
    final s = state;
    if (s is! EmailListLoaded) return;
    // The worst of the window this guards: the read would be the *new*
    // account's cache under the *old* account's folder key, and that key can
    // hold rows — the same race used to file a page there. A hit paints one
    // account's mail into a list the folder panel still names as the other's,
    // with no network call to fail and nothing to report.
    if (_folderBelongsToAnotherAccount) return;
    final accountId = _accountManager.activeAccount?.id;
    if (accountId == null) return;

    final folderKey = s.currentFolderId ?? _defaultFolderKey;
    // As far down as the list reaches now, no further: the cache can hold the
    // whole folder, and painting all of it would decrypt every row on each
    // poll and lose the user's place in a list that suddenly ran to the end.
    // Never below the coverage's edge — rows there can be islands.
    await _loadCoverage(accountId, folderKey);
    DateTime? from = s.emails.isEmpty
        ? null
        : threadKeys(s.emails).values.reduce((a, b) => a.isBefore(b) ? a : b);
    final edge = _coverageFrom;
    if (edge != null && (from == null || from.isBefore(edge))) from = edge;
    final result = await _getCachedEmails(GetCachedEmailsParams(
      accountId: accountId,
      folderId: folderKey,
      from: from,
      limitThreads: from == null ? _cacheWindowThreads : null,
    ));
    result.fold((_) {}, (cached) {
      // Re-check after the await: the user may have switched folders while
      // this was in flight, and a stale repaint would flash the previous
      // folder's content over the one now on screen.
      final current = state;
      if (current is! EmailListLoaded ||
          current.currentFolderId != s.currentFolderId) {
        return;
      }
      // A folder that shrank (mail deleted or moved elsewhere) leaves the
      // server offset past the end of it, so the next Load-more would skip the
      // rows that shifted up and leave a hole nothing ever fills. Only ever
      // lower it: cross-folder conversation expansion inflates the row count
      // above what was actually paged in, so the cached length is a ceiling
      // rather than a measurement.
      if (cached.length < _serverOffset) _serverOffset = cached.length;
      // Load More's cache window goes on from the last thread now shown. It
      // does not un-exhaust the cache: whatever lies below was there before.
      _cacheAfter = lastThreadOf(cached) ?? _cacheAfter;
      emit(current.copyWith(emails: cached));
    });
  }

  /// Spends a repaint deferred by [_onCacheRefreshRequested]. Called as the
  /// folder listing comes back, *before* the network fetch that follows: the
  /// cached rows are the poller's, so a fetch that fails leaves the folder on
  /// screen rather than the search results the user has just dismissed.
  Future<void> _applyPendingCacheRepaint(Emitter<EmailListState> emit) async {
    if (!_pendingCacheRepaint) return;
    _pendingCacheRepaint = false;
    await _repaintFromCache(emit);
  }

  Future<void> _onMarkReadRequested(
    EmailListMarkReadRequested event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;

    final result = await _markEmailAsRead(
      MarkEmailAsReadParams(id: event.emailId, isRead: event.isRead),
    );

    result.fold(
      (_) {},
      (updated) {
        final updatedList = current.emails.map((e) {
          return e.id == updated.id ? updated : e;
        }).toList();
        emit(current.copyWith(emails: updatedList));
      },
    );
  }

  Future<void> _onMarkThreadReadRequested(
    EmailListMarkThreadReadRequested event,
    Emitter<EmailListState> emit,
  ) async {
    // Not gated on a loaded list: a notification tap that launched the app
    // opens its message while the list is still loading, and the load reads
    // the mark back from the cache.
    final updates = <String, Email>{};
    for (final id in event.emailIds) {
      if (_pendingFocusGeneration != null) {
        _marksDuringFocus[id] = event.isRead;
      }
      final result = await _markEmailAsRead(
        MarkEmailAsReadParams(id: id, isRead: event.isRead),
      );
      result.fold((_) {}, (updated) => updates[updated.id] = updated);
    }
    if (updates.isEmpty) return;

    // Re-read state: it may have changed while the awaits were in flight.
    final latest = state;
    if (latest is! EmailListLoaded) return;
    final updatedList =
        latest.emails.map((e) => updates[e.id] ?? e).toList();
    emit(latest.copyWith(emails: updatedList));
  }

  void _onToggleConversation(
    EmailListToggleConversation event,
    Emitter<EmailListState> emit,
  ) {
    final current = state;
    if (current is! EmailListLoaded) return;

    final expanded = Set<String>.from(current.expandedConversationIds);
    if (expanded.contains(event.conversationId)) {
      expanded.remove(event.conversationId);
    } else {
      expanded.add(event.conversationId);
    }

    emit(current.copyWith(expandedConversationIds: expanded));
  }

  Future<void> _onEmailsMoved(
    EmailListEmailsMoved event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;

    // Move only the messages the folder being viewed actually holds. Both Graph
    // and Gmail surface a thread's other-folder messages in this list — replies
    // already filed elsewhere, and the copies in Sent — and filing the thread
    // out of this folder must not drag those along. Same rule the delete path
    // applies; see [Email.isMovableFrom].
    final folderId = current.currentFolderId;
    final byId = {for (final e in current.emails) e.id: e};
    final idsToMove = event.emailIds
        .where((id) => byId[id]?.isMovableFrom(folderId) ?? true)
        .toList();

    // Nothing of this selection is in this folder. Two different situations
    // arrive here, and only one of them is "leave it alone".
    //
    // The benign one: the selection is on screen purely as other-folder
    // context — a thread's replies already filed elsewhere, its copies in
    // Sent — and no move would have relocated any of it. Hiding those would be
    // a lie.
    //
    // The other one: the *thread* is in this folder while none of its messages
    // is. Only Gmail can be in that state, because only Gmail lists a folder by
    // thread (`threads?labelIds=…`) and then shows every message of it — so a
    // thread stays listed in the Inbox with not one of its messages carrying
    // `INBOX`. A real mailbox gets there by a move that reached some messages
    // and not others, a filter, or a label edit from another client. Left as an
    // early return, this is the folder-scoped move quietly doing nothing,
    // forever: the user presses Move, no request is sent, no error is shown, and
    // the thread is back on the next listing. Drop to the thread-level removal,
    // which is the one operation that can take it out.
    if (idsToMove.isEmpty) {
      if (event.conversationId != null) {
        await _removeConversationFromThisFolder(event, emit);
      }
      return;
    }

    // When a conversationId is present, remove the entire thread from view
    // (including the cross-folder rows just spared above). With its in-folder
    // members gone the conversation no longer belongs in this folder, so the
    // rows kept on screen purely as context should go with it rather than
    // leave a stub that reappears after the optimistic update.
    final movedIds = idsToMove.toSet();
    final removedEmails = event.conversationId != null
        ? current.emails
            .where((e) => e.conversationId == event.conversationId)
            .toList()
        : current.emails.where((e) => movedIds.contains(e.id)).toList();
    final filteredEmails = event.conversationId != null
        ? current.emails
            .where((e) => e.conversationId != event.conversationId)
            .toList()
        : current.emails.where((e) => !movedIds.contains(e.id)).toList();
    emit(current.copyWith(emails: filteredEmails));

    // The rows spared above leave this folder's *cache* as well as its list.
    // Only the moved messages go through moveEmail, which is what drops a row
    // from the cache — so without this the thread's copy in Sent stayed cached
    // under this folder, and the next repaint from cache brought it back on its
    // own, a reply sitting in the folder its thread had just left. It survived
    // until a network refresh replaced the folder wholesale.
    await _forgetSparedRows(removedEmails, movedIds);

    final results = await Future.wait(
      idsToMove.map((id) => _moveEmail(MoveEmailParams(
            id: id,
            destinationFolderId: event.destinationFolderId,
          ))),
    );

    final failedIds = {
      for (var i = 0; i < idsToMove.length; i++)
        if (results[i].isLeft()) idsToMove[i],
    };
    if (failedIds.isNotEmpty) {
      final after = state;
      if (after is EmailListLoaded) {
        // For conversation moves, restore everything removed if any item
        // failed (the thread stub is still on the server). For individual
        // moves, restore only the ones that failed.
        final toRestore = event.conversationId != null
            ? removedEmails
            : removedEmails.where((e) => failedIds.contains(e.id)).toList();
        if (toRestore.isNotEmpty) {
          emit(after.copyWith(
            emails: [...after.emails, ...toRestore],
          ));
        }
      }
    }
  }

  /// Takes a conversation out of the folder being viewed when no *message* of
  /// it is in that folder — the Gmail thread-listing case described at the call
  /// site.
  ///
  /// **This can only remove, never file.** The thread's messages keep whatever
  /// labels they already carry, so [EmailListEmailsMoved.destinationFolderId] is
  /// not honoured: the messages are not in the folder being left, and relabelling
  /// mail sitting in some *other* folder is not what "move this out of here"
  /// asked for. In practice the thread that reaches this state has usually been
  /// moved before — the labels are already right and the stuck listing is all
  /// that is wrong. See [ConversationFolderDatasource].
  ///
  /// Unlike the per-message path above this acts *before* touching the list.
  /// There is no optimistic removal to make: it is a rare corrective action, and
  /// pulling rows out only to put them back on the [UnsupportedFailure] that
  /// every non-Gmail account returns would flicker the list on the common case.
  Future<void> _removeConversationFromThisFolder(
    EmailListEmailsMoved event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    final folderId = current.currentFolderId;
    final conversationId = event.conversationId;
    if (folderId == null || conversationId == null) return;

    final result = await _removeConversationFromFolder(
      RemoveConversationFromFolderParams(
        conversationId: conversationId,
        folderId: folderId,
      ),
    );

    final after = state;
    if (after is! EmailListLoaded) return;

    result.fold(
      (failure) {
        // Graph and IMAP file a message in exactly one folder, so there is no
        // thread-level membership for this to have repaired and nothing went
        // wrong — the selection really was other-folder context. Stay silent,
        // which is the behaviour this whole branch replaced.
        if (failure is UnsupportedFailure) return;
        emit(after.copyWith(
          actionFailure: EmailListActionFailure(
            message: 'Could not move this conversation out of '
                '${after.currentFolderName ?? folderId}: ${failure.message}',
            sequence: ++_actionFailureSequence,
          ),
        ));
      },
      (_) {
        final removed = after.emails
            .where((e) => e.conversationId == conversationId)
            .toList();
        emit(after.copyWith(
          emails: after.emails
              .where((e) => e.conversationId != conversationId)
              .toList(),
        ));
        // Nothing above went through moveEmail, so no row has been un-cached —
        // all of them are "spared" in the sense [_forgetSparedRows] means.
        // That drops each message's rows under *every* folder, not just this
        // one, which is deliberate and the same reach the spared-rows path
        // already has: the labels these messages do carry are re-listed by the
        // next fetch of those folders, and leaving this folder's rows behind
        // would put the thread straight back on the next repaint from cache.
        unawaited(_forgetSparedRows(removed, const {}));
      },
    );
  }

  /// Drops the cached rows of messages a folder-scoped move or delete removed
  /// from the list but deliberately did not touch on the server.
  ///
  /// [removed] is everything that left the list; [acted] is the subset the
  /// server action was actually addressed to, which the repository already
  /// tombstones and un-caches itself. The difference is the thread's copies in
  /// Sent or another folder — real messages that must survive, but not here.
  Future<void> _forgetSparedRows(
    List<Email> removed,
    Set<String> acted,
  ) async {
    final spared = [
      for (final email in removed)
        if (!acted.contains(email.id)) email.id,
    ];
    if (spared.isEmpty) return;
    await _forgetCachedEmails(ForgetCachedEmailsParams(emailIds: spared));
  }

  Future<void> _onEmailDeleted(
    EmailListEmailDeleted event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    // Optimistically remove from list before API call completes
    emit(current.copyWith(
      emails: current.emails.where((e) => e.id != event.emailId).toList(),
    ));
    await _deleteEmail(DeleteEmailParams(id: event.emailId));
  }

  // No network call, unlike [_onEmailDeleted]: the message is already gone
  // server-side (that is why this fired) and the cache row named it before
  // GetEmail evicted it — issuing a delete against an id the server has never
  // heard of would just 404 again for nothing.
  void _onGhostRemoved(
    EmailListGhostRemoved event,
    Emitter<EmailListState> emit,
  ) {
    final current = state;
    if (current is! EmailListLoaded) return;
    emit(current.copyWith(
      emails: current.emails.where((e) => e.id != event.emailId).toList(),
    ));
  }

  Future<void> _onEmailsBulkDeleted(
    EmailListEmailsBulkDeleted event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    final ids = event.emailIds.toSet();
    // Optimistically remove all selected emails before API calls complete
    emit(current.copyWith(
      emails: current.emails.where((e) => !ids.contains(e.id)).toList(),
    ));
    await Future.wait(
      event.emailIds.map((id) => _deleteEmail(DeleteEmailParams(id: id))),
    );
  }

  Future<void> _onConversationDeleted(
    EmailListConversationDeleted event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;

    final threadEmails = current.emails
        .where((e) => e.conversationId == event.conversationId)
        .toList();
    if (threadEmails.isEmpty) return;

    // Delete only the messages the folder being viewed actually holds. Graph
    // and Gmail both surface a thread's other-folder messages in this list —
    // replies already filed elsewhere, and the copies in Sent — and deleting
    // the thread out of this folder must not take those with it. See
    // [Email.isDeletableFrom] for the rule.
    final folderId = current.currentFolderId;
    final toDelete =
        threadEmails.where((e) => e.isDeletableFrom(folderId)).toList();
    // Nothing of this thread is in this folder: it is on screen purely as
    // other-folder context. Leave both the server and the list alone rather
    // than hiding a thread that no delete would have removed.
    if (toDelete.isEmpty) return;

    // Remove the whole thread from view: with its in-folder members gone the
    // conversation no longer belongs in this folder, so any augmented
    // other-folder rows should disappear with it rather than leave a stub.
    emit(current.copyWith(
      emails: current.emails
          .where((e) => e.conversationId != event.conversationId)
          .toList(),
    ));

    // ...and out of this folder's cache too, or a later repaint from cache
    // brings the spared rows back on their own. Same reasoning as the move path.
    await _forgetSparedRows(
      threadEmails,
      {for (final e in toDelete) e.id},
    );

    final results = await Future.wait(
      toDelete.map((e) => _deleteEmail(DeleteEmailParams(id: e.id))),
    );

    // Put back what the server still holds. Anything that failed is plainly
    // still there, and so are the other-folder rows hidden alongside it — the
    // thread still has members in this folder, so it still belongs on screen.
    final deletedIds = {
      for (var i = 0; i < toDelete.length; i++)
        if (results[i].isRight()) toDelete[i].id,
    };
    if (deletedIds.length == toDelete.length) return;
    final after = state;
    // The list has moved on — another folder is on screen, so these rows have
    // no business being put back into it. Whatever survived is still on the
    // server and will reappear the next time this folder is read.
    if (after is! EmailListLoaded || after.currentFolderId != folderId) return;
    final onScreen = after.emails.map((e) => e.id).toSet();
    final toRestore = threadEmails
        .where((e) => !deletedIds.contains(e.id) && !onScreen.contains(e.id))
        .toList();
    if (toRestore.isEmpty) return;
    emit(after.copyWith(emails: [...after.emails, ...toRestore]));
  }

  Future<void> _onJunkReported(
    EmailListJunkReported event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    final ids = event.emailIds.toSet();
    final junkEmails = current.emails.where((e) => ids.contains(e.id)).toList();
    emit(current.copyWith(
      emails: current.emails.where((e) => !ids.contains(e.id)).toList(),
    ));
    final results = await Future.wait(
      event.emailIds.map((id) => _reportJunk(ReportJunkParams(id: id))),
    );
    final failedIds = {
      for (var i = 0; i < event.emailIds.length; i++)
        if (results[i].isLeft()) event.emailIds[i],
    };
    if (failedIds.isNotEmpty) {
      final after = state;
      if (after is EmailListLoaded) {
        final failedEmails =
            junkEmails.where((e) => failedIds.contains(e.id)).toList();
        emit(after.copyWith(
          emails: [...after.emails, ...failedEmails],
        ));
      }
    }
    if (_accountManager.activeAccount is ImapAccount) {
      final accountId = _accountManager.activeAccount?.id;
      if (accountId != null && junkEmails.isNotEmpty) {
        // Training must finish writing before enqueuePush's next read of it.
        // The push itself is *not* run directly from here — it's enqueued
        // and drained by OutboxDrainService alongside this account's other
        // pending mutations, since ImapDatasourceImpl's one live connection
        // has no per-operation locking: a SPAMDB SELECT run directly from
        // here could still be in flight when some other flow selects a
        // different mailbox on that same connection, corrupting whichever
        // operation runs second. See SpamDbSyncService's class doc.
        await _trainSpamFilter(TrainSpamFilterParams(
          accountId: accountId,
          emails: junkEmails,
          isSpam: true,
        ));
        await _spamDbSyncService.enqueuePush(accountId);
        unawaited(_outboxDrainService.drainForAccount(accountId));
      }
    }
  }

  /// [_onJunkReported] with the provider told first — `reportPhishing` submits
  /// the message to Microsoft and then files it as junk; on Gmail and IMAP it
  /// is the junk move alone. Differs from junk in one respect: a failure is
  /// *reported*, not just undone. A junk move that failed is queued in the
  /// outbox and will be retried, so the row coming back says enough; a
  /// phishing report that could not be sent is settled (offline, a tenant
  /// that refused the scope, the message gone) and a row silently reappearing
  /// would read as the button doing nothing.
  Future<void> _onPhishingReported(
    EmailListPhishingReported event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    final ids = event.emailIds.toSet();
    final reportedEmails =
        current.emails.where((e) => ids.contains(e.id)).toList();
    emit(current.copyWith(
      emails: current.emails.where((e) => !ids.contains(e.id)).toList(),
    ));
    final results = await Future.wait(
      event.emailIds.map((id) => _reportPhishing(ReportPhishingParams(id: id))),
    );
    final failedIds = <String>{};
    Failure? firstFailure;
    for (var i = 0; i < event.emailIds.length; i++) {
      final failure = results[i].getLeft().toNullable();
      if (failure == null) continue;
      failedIds.add(event.emailIds[i]);
      firstFailure ??= failure;
    }
    if (firstFailure != null) {
      final after = state;
      if (after is EmailListLoaded) {
        final failedEmails =
            reportedEmails.where((e) => failedIds.contains(e.id)).toList();
        emit(after.copyWith(
          emails: [...after.emails, ...failedEmails],
          actionFailure: EmailListActionFailure(
            message: 'Could not report as phishing: ${firstFailure.message}',
            sequence: ++_actionFailureSequence,
          ),
        ));
      }
    }
    if (_accountManager.activeAccount is ImapAccount) {
      final accountId = _accountManager.activeAccount?.id;
      if (accountId != null && reportedEmails.isNotEmpty) {
        // Same ordering constraint as [_onJunkReported]: training must finish
        // writing before enqueuePush's next read of it, and the push runs
        // through the drain for the one-live-connection reason given there.
        await _trainSpamFilter(TrainSpamFilterParams(
          accountId: accountId,
          emails: reportedEmails,
          isSpam: true,
        ));
        await _spamDbSyncService.enqueuePush(accountId);
        unawaited(_outboxDrainService.drainForAccount(accountId));
      }
    }
  }

  /// Mirrors [_onJunkReported], but — unlike that direction — must filter to
  /// messages the folder on screen actually holds first. Viewing Junk means
  /// [EmailListEmailsMoved]'s cross-folder expansion is switched off (Junk is
  /// itself one of the excluded folders), so a *conversation's* row here can
  /// still carry the thread's Inbox/Sent copies alongside its Junk one; without
  /// this guard `conv.allEmailIds` would hand a Sent message straight to
  /// `notJunk`, which — being a move to the inbox — happily obliges.
  Future<void> _onNotJunkReported(
    EmailListNotJunkReported event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    final folderId = current.currentFolderId;
    final byId = {for (final e in current.emails) e.id: e};
    final idsToNotJunk = event.emailIds
        .where((id) => byId[id]?.isMovableFrom(folderId) ?? true)
        .toList();
    if (idsToNotJunk.isEmpty) return;

    final ids = idsToNotJunk.toSet();
    final notJunkEmails =
        current.emails.where((e) => ids.contains(e.id)).toList();
    emit(current.copyWith(
      emails: current.emails.where((e) => !ids.contains(e.id)).toList(),
    ));
    final results = await Future.wait(
      idsToNotJunk.map((id) => _notJunk(NotJunkParams(id: id))),
    );
    final failedIds = {
      for (var i = 0; i < idsToNotJunk.length; i++)
        if (results[i].isLeft()) idsToNotJunk[i],
    };
    if (failedIds.isNotEmpty) {
      final after = state;
      if (after is EmailListLoaded) {
        final failedEmails =
            notJunkEmails.where((e) => failedIds.contains(e.id)).toList();
        emit(after.copyWith(
          emails: [...after.emails, ...failedEmails],
        ));
      }
    }
    if (_accountManager.activeAccount is ImapAccount) {
      final accountId = _accountManager.activeAccount?.id;
      if (accountId != null && notJunkEmails.isNotEmpty) {
        // Same ordering constraint as the junk direction: training must finish
        // writing before enqueuePush's next read of it, and the push itself
        // runs through the drain rather than directly, for the same one-live-
        // connection reason documented on [_onJunkReported].
        await _trainSpamFilter(TrainSpamFilterParams(
          accountId: accountId,
          emails: notJunkEmails,
          isSpam: false,
        ));
        await _spamDbSyncService.enqueuePush(accountId);
        unawaited(_outboxDrainService.drainForAccount(accountId));
      }
    }
  }

  Future<void> _onFolderEmptied(
    EmailListFolderEmptied event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is EmailListLoaded) {
      final emptyingIds = {...current.emptyingFolderIds, event.folderId};
      emit(current.copyWith(
        emails: current.currentFolderId == event.folderId ? [] : current.emails,
        hasMore: current.currentFolderId == event.folderId ? false : current.hasMore,
        emptyingFolderIds: emptyingIds,
      ));
    }

    final result = await _emptyFolder(EmptyFolderParams(
      folderId: event.folderId,
      permanentDelete: event.permanentDelete,
    ));

    final after = state;
    if (after is EmailListLoaded) {
      emit(after.copyWith(
        emptyingFolderIds: after.emptyingFolderIds.difference({event.folderId}),
      ));
    }

    // Said out loud, over whatever is on screen. An empty that fails silently
    // is a folder that reports itself emptied and is not — the shape this whole
    // handler was found by — and the snack bar reaches the user whether or not
    // they are still looking at the folder they emptied. [sequence] for the
    // reason [EmailListActionFailure] carries one: twice in a row is two
    // events, not one dropped emit.
    result.fold(
      (failure) {
        final s = state;
        if (s is! EmailListLoaded) return;
        emit(s.copyWith(
          actionFailure: EmailListActionFailure(
            message: 'Could not empty '
                '${event.folderDisplayName ?? 'this folder'}: '
                '${failure.message}',
            sequence: ++_actionFailureSequence,
          ),
        ));
      },
      (_) {},
    );

    // A failed/partial empty (e.g. throttled partway through a large folder)
    // must not leave the optimistic "folder is empty" view above standing —
    // re-fetch so whatever is actually still on the server reappears.
    final afterClear = state;
    if (result.isLeft() &&
        afterClear is EmailListLoaded &&
        afterClear.currentFolderId == event.folderId) {
      final fetchResult = await _getEmails(GetEmailsParams(
        folderId: event.folderId,
        top: _pageSize,
      ));
      if (fetchResult.isLeft()) return;
      // Checked *after* the await as well as before it. The fetch is a
      // folder page — seconds, on Gmail, where it is one request per thread
      // — and a user whose list has just blanked routinely clicks somewhere
      // else inside it. Emitting then paints the emptied folder's mail into
      // whichever folder is now on screen, with nothing but a manual
      // refresh to take it away again: a list pane showing the Inbox, full
      // of Spam. The paging would be reset under that folder too.
      bool stillHere() {
        final s = state;
        return s is EmailListLoaded &&
            s.currentFolderId == event.folderId &&
            !_folderBelongsToAnotherAccount;
      }

      if (!stillHere()) return;
      final view = await _folderAfterFreshPage(
        _accountManager.activeAccount?.id,
        event.folderId,
        fetchResult.getOrElse((_) => const []),
      );
      final s = state;
      if (!stillHere() || s is! EmailListLoaded) return;
      emit(s.copyWith(emails: view.emails, hasMore: view.hasMore));
    }
  }

  void _onCleared(
    EmailListCleared event,
    Emitter<EmailListState> emit,
  ) {
    emit(const EmailListInitial());
  }

  Future<void> _classifyAndTrainIfImap(
    Emitter<EmailListState> emit,
    List<Email> emails,
  ) async {
    if (_accountManager.activeAccount is! ImapAccount) return;
    final accountId = _accountManager.activeAccount?.id;
    if (accountId == null || emails.isEmpty) return;

    final spamIds = await _classifyEmails(ClassifyEmailsParams(
      accountId: accountId,
      emails: emails,
    ));

    final current = state;
    if (current is EmailListLoaded && spamIds.isNotEmpty) {
      emit(current.copyWith(spamEmailIds: spamIds));
    }

    // Each message is learnt by the folder it sits in — Junk as spam, Trash
    // not at all — never "everything listed is ham": that trained every
    // reported message straight back as ham the next time Junk was opened.
    unawaited(_trainSpamFilter(TrainSpamFilterParams.fromListing(
      accountId: accountId,
      emails: emails,
    )));
  }

  void _onSearchModeActivated(
    EmailListSearchModeActivated event,
    Emitter<EmailListState> emit,
  ) {
    final current = state;
    if (current is EmailListLoaded) {
      emit(current.copyWith(isSearchMode: true));
    }
  }

  Future<void> _onSearchRequested(
    EmailListSearchRequested event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;

    emit(current.copyWith(isLoadingFresh: true));

    final result = await _searchEmails(SearchEmailsParams(
      folderId: current.currentFolderId,
      query: event.query,
    ));

    result.fold(
      (failure) {
        final s = state;
        if (s is EmailListLoaded) emit(s.copyWith(isLoadingFresh: false));
      },
      (emails) => emit(current.copyWith(
        emails: emails,
        isLoadingFresh: false,
        isSearchMode: true,
        activeSearchQuery: event.query,
        hasMore: false,
        focusedThreadId: null,
        focusedThreadSubject: null,
        focusedResults: null,
      )),
    );
  }

  Future<void> _onSearchCleared(
    EmailListSearchCleared event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;

    final folderId = current.currentFolderId;
    final folderName = current.currentFolderName;

    emit(current.copyWith(
      isSearchMode: false,
      activeSearchQuery: null,
      focusedResults: null,
      isLoadingFresh: true,
    ));
    await _applyPendingCacheRepaint(emit);

    final result = await _getEmails(GetEmailsParams(
      folderId: folderId,
      top: _pageSize,
    ));

    result.fold(
      (failure) {
        final s = state;
        if (s is EmailListLoaded) emit(s.copyWith(isLoadingFresh: false));
      },
      (_) {},
    );
    final emails = result.getOrElse((_) => const []);
    if (result.isLeft()) return;
    final view = await _folderAfterFreshPage(
        _accountManager.activeAccount?.id, folderId, emails);
    emit(EmailListLoaded(
      emails: view.emails,
      hasMore: view.hasMore,
      currentFolderId: folderId,
      currentFolderName: folderName,
      emptyingFolderIds: current.emptyingFolderIds,
    ));
    _recordSenders(emails, folderName);
  }

  Future<void> _onThreadFocusRequested(
    EmailListThreadFocusRequested event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;

    // Focusing a thread is a view change like a folder switch: bump the
    // generation so a folder fetch already in flight can't land on top of it.
    final myGeneration = ++_activeRequestGeneration;
    _pendingFocusGeneration = myGeneration;
    _marksDuringFocus.clear();
    emit(current.copyWith(isLoadingFresh: true));

    // The email is usually already on screen (a task made from the inbox
    // email being viewed), but it may equally live in a folder that isn't
    // loaded — fall back to fetching it by id.
    var anchor = _emailInList(current.emails, event.emailId);
    if (anchor == null) {
      final result = await _getEmail(GetEmailParams(id: event.emailId));
      if (myGeneration != _activeRequestGeneration) return;
      anchor = result.fold((_) => null, (email) => email);
    }
    if (anchor == null) {
      _pendingFocusGeneration = null;
      final s = state;
      if (s is EmailListLoaded) emit(s.copyWith(isLoadingFresh: false));
      return;
    }

    final threadId = anchor.conversationId ?? anchor.id;
    final thread = await _threadFor(anchor, current.emails);
    if (myGeneration != _activeRequestGeneration) return;
    _pendingFocusGeneration = null;

    final s = state;
    if (s is! EmailListLoaded) return;
    emit(s.copyWith(
      emails: [
        for (final e in thread)
          e.copyWith(isRead: _marksDuringFocus[e.id] ?? e.isRead),
      ],
      hasMore: false,
      isLoadingMore: false,
      isLoadingFresh: false,
      // Always open — seeing the messages is the whole point of focusing.
      expandedConversationIds: {...s.expandedConversationIds, threadId},
      focusedThreadId: threadId,
      focusedThreadSubject: anchor.subject,
      // A thread replaces search results; don't leave a stale query behind.
      isSearchMode: false,
      activeSearchQuery: null,
      focusedResults: null,
    ));
  }

  Future<void> _onThreadFocusCleared(
    EmailListThreadFocusCleared event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    if (current.focusedThreadId == null) {
      // Cleared before the thread arrived (Back from the phone's thread route
      // while it was still loading): cancel the focus, or it lands afterwards
      // and narrows a list nobody asked to narrow.
      if (_pendingFocusGeneration == _activeRequestGeneration) {
        _pendingFocusGeneration = null;
        ++_activeRequestGeneration;
        emit(current.copyWith(isLoadingFresh: false));
      }
      return;
    }

    final myGeneration = ++_activeRequestGeneration;
    emit(current.copyWith(
      focusedThreadId: null,
      focusedThreadSubject: null,
      isLoadingFresh: true,
    ));
    await _returnToFolder(current, myGeneration, emit);
  }

  /// Reloads the folder [narrowed] was narrowed from, once a thread or result
  /// set has been dismissed. The deferred repaint goes first so a fetch that
  /// fails still leaves the folder on screen.
  Future<void> _returnToFolder(
    EmailListLoaded narrowed,
    int myGeneration,
    Emitter<EmailListState> emit,
  ) async {
    final folderId = narrowed.currentFolderId;
    final folderName = narrowed.currentFolderName;
    await _applyPendingCacheRepaint(emit);

    _serverOffset = 0;
    final result = await _getEmails(GetEmailsParams(
      folderId: folderId,
      top: _pageSize,
    ));
    if (myGeneration != _activeRequestGeneration) return;

    result.fold(
      (failure) {
        final s = state;
        if (s is EmailListLoaded) emit(s.copyWith(isLoadingFresh: false));
      },
      (_) {},
    );
    if (result.isLeft()) return;
    final emails = result.getOrElse((_) => const []);
    final view = await _folderAfterFreshPage(
        _accountManager.activeAccount?.id, folderId, emails);
    if (myGeneration != _activeRequestGeneration) return;
    emit(EmailListLoaded(
      emails: view.emails,
      hasMore: view.hasMore,
      currentFolderId: folderId,
      currentFolderName: folderName,
      emptyingFolderIds: narrowed.emptyingFolderIds,
    ));
    _recordSenders(emails, folderName);
  }

  Future<void> _onResultsFocusRequested(
    EmailListResultsFocusRequested event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    final results = event.results;
    if (results.accountId != _accountManager.activeAccount?.id) {
      emit(current.copyWith(
        actionFailure: EmailListActionFailure(
          message: 'Those results are from another account.',
          sequence: ++_actionFailureSequence,
        ),
      ));
      return;
    }

    // A view change like a thread focus: a folder fetch already in flight
    // must not land on top of it, and a clear can beat it.
    final myGeneration = ++_activeRequestGeneration;
    _pendingFocusGeneration = myGeneration;
    emit(current.copyWith(isLoadingFresh: true));

    final result = await _fetchResults(results);
    if (myGeneration != _activeRequestGeneration) return;
    _pendingFocusGeneration = null;

    final s = state;
    if (s is! EmailListLoaded) return;
    result.fold(
      (failure) => emit(s.copyWith(
        isLoadingFresh: false,
        actionFailure: EmailListActionFailure(
          message: "Couldn't show those results: ${failure.message}",
          sequence: ++_actionFailureSequence,
        ),
      )),
      (emails) => emit(s.copyWith(
        emails: emails,
        hasMore: false,
        isLoadingMore: false,
        isLoadingFresh: false,
        focusedResults: results,
        focusedThreadId: null,
        focusedThreadSubject: null,
        isSearchMode: false,
        activeSearchQuery: null,
      )),
    );
  }

  Future<void> _onResultsFocusCleared(
    EmailListResultsFocusCleared event,
    Emitter<EmailListState> emit,
  ) async {
    final current = state;
    if (current is! EmailListLoaded) return;
    if (current.focusedResults == null) {
      // Cleared before the results arrived: cancel them, as a thread clear
      // does, or they land afterwards over the folder.
      if (_pendingFocusGeneration == _activeRequestGeneration) {
        _pendingFocusGeneration = null;
        ++_activeRequestGeneration;
        emit(current.copyWith(isLoadingFresh: false));
      }
      return;
    }

    final myGeneration = ++_activeRequestGeneration;
    emit(current.copyWith(focusedResults: null, isLoadingFresh: true));
    await _returnToFolder(current, myGeneration, emit);
  }

  /// Re-runs the result set on screen, leaving it up.
  Future<void> _refreshResults(
    EmailListLoaded current,
    Emitter<EmailListState> emit,
  ) async {
    final results = current.focusedResults;
    if (results == null) return;
    if (results.accountId != _accountManager.activeAccount?.id) return;

    final myGeneration = _activeRequestGeneration;
    emit(current.copyWith(isLoadingFresh: true));

    final result = await _fetchResults(results);
    if (myGeneration != _activeRequestGeneration) return;

    final s = state;
    if (s is! EmailListLoaded || s.focusedResults != results) return;
    result.fold(
      (_) => emit(s.copyWith(isLoadingFresh: false)),
      // As with a search, an empty result is a real answer.
      (emails) => emit(s.copyWith(
        emails: emails,
        hasMore: false,
        isLoadingFresh: false,
      )),
    );
  }

  /// The same call the AI tool made: a search, a (possibly unread-only)
  /// listing of one folder, or the emails it picked out by id.
  Future<Either<Failure, List<Email>>> _fetchResults(
    EmailListResultSet results,
  ) {
    if (results.ids case final ids?) return _fetchPicked(ids);
    final query = results.query;
    if (query != null) {
      return _searchEmails(SearchEmailsParams(
        folderId: results.folderId,
        query: query,
        top: results.top,
      ));
    }
    return _getEmails(GetEmailsParams(
      folderId: results.folderId,
      top: results.top,
      filter: results.unreadOnly ? 'isRead eq false' : null,
    ));
  }

  /// Reads each picked email, newest first like any listing. One that has
  /// gone since (deleted, moved off a provider that keys by folder) is left
  /// out; only when none can be read is it a failure.
  Future<Either<Failure, List<Email>>> _fetchPicked(List<String> ids) async {
    final results =
        await Future.wait(ids.map((id) => _getEmail(GetEmailParams(id: id))));
    final emails = <Email>[];
    Failure? failure;
    for (final r in results) {
      r.fold((f) => failure ??= f, emails.add);
    }
    if (emails.isEmpty && failure != null) return Left(failure!);
    emails.sort((a, b) => b.receivedDateTime.compareTo(a.receivedDateTime));
    return Right(emails);
  }

  /// Re-fetches the thread currently on screen, leaving focus mode intact.
  Future<void> _refreshFocusedThread(
    EmailListLoaded current,
    Emitter<EmailListState> emit,
  ) async {
    final threadId = current.focusedThreadId;
    if (threadId == null) return;

    final myGeneration = _activeRequestGeneration;
    emit(current.copyWith(isLoadingFresh: true));

    final result = await _getConversationThread(GetConversationThreadParams(
      conversationId: threadId,
      folderId: _folderHintFor(current),
    ));
    if (myGeneration != _activeRequestGeneration) return;

    final s = state;
    if (s is! EmailListLoaded || s.focusedThreadId != threadId) return;
    result.fold(
      (_) => emit(s.copyWith(isLoadingFresh: false)),
      (emails) => emit(s.copyWith(
        // An empty result means the lookup found nothing, not that the thread
        // vanished — keep showing what's there rather than emptying the pane.
        emails: emails.isEmpty ? s.emails : emails,
        hasMore: false,
        isLoadingFresh: false,
      )),
    );
  }

  /// Re-runs the query currently on screen, leaving search mode intact.
  Future<void> _refreshSearch(
    EmailListLoaded current,
    Emitter<EmailListState> emit,
  ) async {
    final query = current.activeSearchQuery;
    if (query == null) return;

    final myGeneration = _activeRequestGeneration;
    emit(current.copyWith(isLoadingFresh: true));

    final result = await _searchEmails(SearchEmailsParams(
      folderId: current.currentFolderId,
      query: query,
    ));
    if (myGeneration != _activeRequestGeneration) return;

    final s = state;
    if (s is! EmailListLoaded || s.activeSearchQuery != query) return;
    result.fold(
      (_) => emit(s.copyWith(isLoadingFresh: false)),
      // Unlike a thread refresh, an empty result is a real answer: the mail
      // that matched has been read, filed or deleted since.
      (emails) => emit(s.copyWith(
        emails: emails,
        hasMore: false,
        isLoadingFresh: false,
      )),
    );
  }

  /// Every message in [anchor]'s conversation, merged with any thread members
  /// already on screen. A provider fetch can fail or come back partial, and
  /// the anchor must always be present since the reading pane is showing it.
  Future<List<Email>> _threadFor(Email anchor, List<Email> onScreen) async {
    final conversationId = anchor.conversationId;
    if (conversationId == null) return [anchor];

    final result = await _getConversationThread(GetConversationThreadParams(
      conversationId: conversationId,
      folderId: anchor.parentFolderId,
    ));
    final fetched = result.fold((_) => const <Email>[], (emails) => emails);

    final byId = <String, Email>{for (final e in fetched) e.id: e};
    for (final e in onScreen) {
      if (e.conversationId == conversationId) byId.putIfAbsent(e.id, () => e);
    }
    byId.putIfAbsent(anchor.id, () => anchor);
    return byId.values.toList();
  }

  /// Folder to scope a thread lookup to, for providers that need one (IMAP).
  static String? _folderHintFor(EmailListLoaded state) {
    for (final email in state.emails) {
      final parent = email.parentFolderId;
      if (parent != null) return parent;
    }
    return state.currentFolderId;
  }

  static Email? _emailInList(List<Email> emails, String id) {
    for (final email in emails) {
      if (email.id == id) return email;
    }
    return null;
  }

  void _recordSenders(List<Email> emails, String? folderName) {
    if (_isJunkFolder(folderName)) return;
    final accountId = _accountManager.activeAccount?.id;
    if (accountId == null) return;
    unawaited(_recordKnownSenders(RecordKnownSendersParams(
      accountId: accountId,
      emails: emails,
    )));
  }

  static bool _isJunkFolder(String? name) {
    if (name == null) return false;
    return switch (name.toLowerCase()) {
      'junk' || 'junk email' || 'spam' => true,
      _ => false,
    };
  }
}
