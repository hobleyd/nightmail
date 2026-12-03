import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:enough_mail/enough_mail.dart';
import 'package:flutter/foundation.dart';

import '../../../core/utils/mail_address_format.dart';
import '../../../core/error/exceptions.dart';
import '../../../core/utils/special_folder_kind.dart';
import '../../../core/utils/subject_prefixes.dart';
import '../../../domain/entities/email.dart';
import '../../../domain/entities/email_attachment.dart';
import '../../../domain/entities/local_attachment.dart';
import '../../../domain/entities/inline_attachment.dart';
import '../../../domain/entities/mail_rule.dart';
import '../../../domain/entities/meeting_invite.dart';
import '../../../domain/entities/out_of_office_settings.dart';
import '../../../infrastructure/http/gmail_http_client.dart';
import '../../models/email_address_model.dart';
import '../../models/email_folder_model.dart';
import '../../models/email_model.dart';
import '../../models/mail_delta_result.dart';
import 'contact_bulk_parser.dart' show googleNextPageToken;
import 'conversation_folder_datasource.dart';
import 'email_remote_datasource.dart';
import 'gmail_message_parser.dart';
import 'mail_delta_datasource.dart';
import 'mail_rule_codecs.dart';
import 'mail_rules_datasource.dart';
import 'mail_search_query.dart';
import 'mime_attachment_builder.dart';
import 'out_of_office_datasource.dart';
import 'thread_index_datasource.dart';

/// What a Gmail account's label counts were last read as, and the point in the
/// mailbox's history they were read at.
///
/// Held by `AccountManager` per account and handed to every
/// [GmailDatasourceImpl] built for it, because the poller builds a fresh
/// datasource each cycle (the HTTP client is stateless) while the point of this
/// is to carry what the *last* cycle learned into the next one. See
/// [GmailDatasourceImpl._refreshLabelCounts] for how it is used.
class GmailLabelCountMemo {
  /// `(unread, total)` as each label last actually reported it.
  ///
  /// Counts come from one request per label, so a single transient failure in
  /// that burst must not be reported as a count of 0: the badge clears, the
  /// poller reads the drop as a change and recaches the folder, then overwrites
  /// its baseline with the zero — so the true count is never noticed again.
  /// A label whose request failed keeps its last known count instead, and is
  /// listed in [stale] so the next refresh asks again.
  final Map<String, (int, int)> counts = {};

  /// The mailbox `historyId` [counts] is complete as of, or null when the
  /// counts have never been read in full against a known point in history.
  String? historyId;

  /// Labels whose last count request failed.
  final Set<String> stale = {};
}

class GmailDatasourceImpl
    implements
        EmailRemoteDatasource,
        MailDeltaDatasource,
        ConversationFolderDatasource,
        OutOfOfficeDatasource,
        MailRulesDatasource,
        MailRuleSearchDatasource,
        ThreadIndexDatasource {
  GmailDatasourceImpl({
    required GmailHttpClient client,
    this.displayName = '',
    this.accountEmail = '',
    GmailLabelCountMemo? labelCounts,
  })  : _dio = client.dio,
        _counts = labelCounts ?? GmailLabelCountMemo();

  @visibleForTesting
  GmailDatasourceImpl.withDio(
    this._dio, {
    this.displayName = '',
    this.accountEmail = '',
    GmailLabelCountMemo? labelCounts,
  }) : _counts = labelCounts ?? GmailLabelCountMemo();

  final Dio _dio;
  final String displayName;
  /// The address the account was added under: the From address to fall back
  /// on when the profile lookup cannot supply one (see [_getUserEmail]).
  final String accountEmail;
  String? _cachedUserEmail;

  /// Stores the Gmail API nextPageToken per label/folder ID.
  /// Cleared on skip==0 (new list load); used on skip>0 (load-more).
  final Map<String?, String> _pageTokens = {};

  /// Label counts, and the point in the mailbox's history they are good for.
  /// Shared by every datasource built for the same account — see
  /// [GmailLabelCountMemo].
  final GmailLabelCountMemo _counts;

  @override
  Future<List<EmailFolderModel>> getMailFolders() async {
    try {
      final response =
          await _dio.get<Map<String, dynamic>>('/users/me/labels');
      final data = response.data;
      if (data == null) return [];

      final labels = data['labels'] as List<dynamic>? ?? [];

      // First pass: collect raw label data, skipping hidden system labels.
      final rawLabels = <Map<String, dynamic>>[];
      for (final label in labels) {
        final map = label as Map<String, dynamic>;
        final id = map['id'] as String;
        final type = map['type'] as String? ?? '';
        if (type == 'system' && isHiddenGmailSystemLabel(id)) continue;
        rawLabels.add(map);
      }

      // Build a map from label name → label id for hierarchy resolution.
      final nameToId = <String, String>{};
      for (final map in rawLabels) {
        final name = map['name'] as String? ?? '';
        if (name.isNotEmpty) nameToId[name] = map['id'] as String;
      }

      // Second pass: build folder models, expanding "/" into parent/child links.
      final folders = <EmailFolderModel>[];
      final virtualFolderIds = <String>{};

      for (final map in rawLabels) {
        final id = map['id'] as String;
        final rawName = _transformLabelName(map['name'] as String? ?? id);
        final parts = rawName.split('/');

        // For each intermediate path segment, create a virtual parent folder
        // if no real Gmail label exists with that path.
        for (int i = 1; i < parts.length; i++) {
          final ancestorPath = parts.sublist(0, i).join('/');
          if (nameToId.containsKey(ancestorPath)) continue;
          final virtualId = '__virtual__$ancestorPath';
          if (virtualFolderIds.contains(virtualId)) continue;
          virtualFolderIds.add(virtualId);
          final grandParentPath =
              i > 1 ? parts.sublist(0, i - 1).join('/') : null;
          final virtualParentId = grandParentPath == null
              ? null
              : nameToId[grandParentPath] ?? '__virtual__$grandParentPath';
          folders.add(EmailFolderModel(
            id: virtualId,
            displayName: parts[i - 1],
            totalItemCount: 0,
            unreadItemCount: 0,
            parentFolderId: virtualParentId,
            isHidden: false,
            childFolderCount: 0,
          ));
        }

        // Determine the parent id for this label.
        String? parentFolderId;
        if (parts.length > 1) {
          final parentPath = parts.sublist(0, parts.length - 1).join('/');
          parentFolderId =
              nameToId[parentPath] ?? '__virtual__$parentPath';
        }

        folders.add(EmailFolderModel(
          id: id,
          displayName: _labelDisplayName(parts.last),
          totalItemCount: 0,
          unreadItemCount: 0,
          parentFolderId: parentFolderId,
          isHidden: false,
          childFolderCount: 0,
        ));
      }

      // Fix up childFolderCount based on actual parent references.
      final childCountByParent = <String, int>{};
      for (final f in folders) {
        if (f.parentFolderId != null) {
          childCountByParent[f.parentFolderId!] =
              (childCountByParent[f.parentFolderId!] ?? 0) + 1;
        }
      }

      // The labels list endpoint omits message counts, and they cost a request
      // per label — so only the labels the mailbox's history says have moved
      // are asked for (see [_refreshLabelCounts]).
      final realIds = folders
          .where((f) => !f.id.startsWith('__virtual__'))
          .map((f) => f.id)
          .toList();
      await _refreshLabelCounts(realIds);

      return folders.map((f) {
        final childCount = childCountByParent[f.id] ?? 0;
        final counts = _counts.counts[f.id];
        if (childCount == 0 && counts == null) return f;
        return EmailFolderModel(
          id: f.id,
          displayName: f.displayName,
          totalItemCount: counts?.$2 ?? f.totalItemCount,
          unreadItemCount: counts?.$1 ?? f.unreadItemCount,
          parentFolderId: f.parentFolderId,
          isHidden: f.isHidden,
          childFolderCount: childCount,
        );
      }).toList();
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  /// Label detail requests in flight at once while refreshing counts.
  ///
  /// The labels *list* carries no counts, so every label costs a request of its
  /// own. Firing all of them at once is enough for Gmail to close connections
  /// mid-header on a mailbox with a few dozen labels ("Connection closed before
  /// full header was received"), which loses the counts this is here to fetch —
  /// and every folder-list load pays it again.
  static const _labelCountConcurrency = 8;

  /// Thread fetches in flight at once while expanding a folder page.
  ///
  /// Gmail has no multi-thread get, so the expansion costs one request per
  /// thread and the only lever is how many go out together. Same ceiling as
  /// [_labelCountConcurrency]: past it Gmail starts closing connections
  /// mid-header and throttling, and each 429 buys a second or more of
  /// `RetryInterceptor` backoff — which is slower than the queue it replaced.
  static const _threadFetchConcurrency = 8;

  /// Message ids asked for per round of [emptyFolder].
  ///
  /// 500 is `messages.list`'s own ceiling, and comfortably inside
  /// `batchModify`'s 1000-id limit, so a round is always one list and one
  /// modify.
  static const _emptyFolderPageSize = 500;

  /// Brings [_counts] up to date for [labelIds], asking Gmail for as few
  /// labels as the mailbox's history allows.
  ///
  /// A label's counts are not in the labels list; `labels.get` is one request
  /// — and one quota unit — per label, which on a mailbox with 129 labels was
  /// 130 units for every folder-list load, including the one every 30 s poll
  /// cycle makes. Under the 6,000 units/minute per-user quota that is a
  /// twentieth of the budget spent re-reading counts that had not changed.
  ///
  /// The mailbox's `historyId` (`getProfile`, 1 unit) says whether *anything*
  /// changed since the counts were last read, and `history.list` from that id
  /// (2 units a page) says which labels it touched — every record names the
  /// labels it added or removed and the current labels of the message it
  /// changed, and a count can only move for one of those. So a quiet cycle
  /// costs 1 unit, a busy one costs the labels that actually moved, and only a
  /// memo with no history to walk from — the first call, or history Gmail has
  /// expired or that runs past the page budget — pays the full per-label round.
  ///
  /// Never leaves the listing without counts it could have had: any failure on
  /// the cheap path falls back to reading every label, and a label whose own
  /// read fails keeps its last known count and is asked again next time
  /// ([GmailLabelCountMemo.stale]).
  Future<void> _refreshLabelCounts(List<String> labelIds) async {
    final current = labelIds.toSet();
    _counts.counts.removeWhere((id, _) => !current.contains(id));
    _counts.stale.removeWhere((id) => !current.contains(id));

    // Read *before* the counts are: a change that lands while they are being
    // fetched is then walked again next time rather than lost. Re-reading a
    // count is harmless; skipping one is not.
    String? now;
    try {
      now = (await _profile())['historyId']?.toString();
    } catch (_) {
      now = null;
    }
    if (now == null || now.isEmpty) {
      // Nothing to remember the counts against — read them all, as before.
      await _fetchLabelCounts(labelIds);
      _counts.historyId = null;
      return;
    }

    final since = _counts.historyId;
    // Null means "every label": no point in history to walk from, or a walk
    // that cannot be trusted to be complete.
    final touched = since == null
        ? null
        : since == now
            ? const <String>{}
            : await _touchedLabelsSince(since);

    await _fetchLabelCounts([
      for (final id in labelIds)
        if (touched == null ||
            touched.contains(id) ||
            _counts.stale.contains(id) ||
            !_counts.counts.containsKey(id))
          id,
    ]);
    _counts.historyId = now;
  }

  /// Every label a history record since [since] names, or null when the walk
  /// cannot be trusted to be complete — history Gmail no longer holds (404),
  /// more pages than [_historyPageBudget], a page that will not decode, any
  /// failure — in which case every label is re-read.
  Future<Set<String>?> _touchedLabelsSince(String since) async {
    final rawPages = <String>[];
    String? pageToken;
    try {
      for (var page = 0;; page++) {
        if (page >= _historyPageBudget) return null;
        final resp = await _dio.get<String>(
          '/users/me/history',
          queryParameters: {
            'startHistoryId': since,
            'maxResults': _historyPageSize,
            'pageToken': ?pageToken,
          },
          options: Options(responseType: ResponseType.plain),
        );
        final raw = resp.data ?? '';
        if (raw.isNotEmpty) rawPages.add(raw);
        pageToken = raw.isEmpty ? null : googleNextPageToken(raw);
        if (pageToken == null) break;
      }
    } catch (_) {
      return null;
    }
    return compute(parseGmailHistoryTouchedLabels, rawPages);
  }

  /// Reads the counts of [ids], a chunk at a time (see
  /// [_labelCountConcurrency]).
  Future<void> _fetchLabelCounts(List<String> ids) =>
      _fetchInChunks(ids, _labelCountConcurrency, _fetchLabelCount);

  /// Reads one label's message counts into [_counts]. Never throws: a label
  /// that could not be counted keeps its last known figures rather than failing
  /// the whole folder listing.
  Future<void> _fetchLabelCount(String id) async {
    try {
      final resp = await _dio.get<Map<String, dynamic>>('/users/me/labels/$id');
      final d = resp.data;
      if (d == null) return;
      _counts.counts[id] = (
        d['messagesUnread'] as int? ?? 0,
        d['messagesTotal'] as int? ?? 0,
      );
      _counts.stale.remove(id);
    } catch (e) {
      // Leave the last known count in place — see [GmailLabelCountMemo].
      _counts.stale.add(id);
      final reason = e is DioException
          ? _extractGoogleErrorMessage(e) ??
              'HTTP ${e.response?.statusCode ?? '?'}'
          : '$e';
      debugPrint('[Gmail] label count fetch failed for $id: $reason');
    }
  }

  /// Runs [fetch] over [ids] with at most [concurrency] in flight, keeping
  /// the results in [ids]' order.
  ///
  /// Gmail has no multi-get for messages or threads, so every expansion costs
  /// one request per id and the only lever is how many go out together. Past
  /// about eight Gmail starts closing connections mid-header and throttling,
  /// and each 429 buys a second or more of `RetryInterceptor` backoff — so
  /// firing a whole page at once made the page slower rather than faster.
  Future<List<T>> _fetchInChunks<T>(
    List<String> ids,
    int concurrency,
    Future<T> Function(String id) fetch,
  ) async {
    final out = <T>[];
    for (var i = 0; i < ids.length; i += concurrency) {
      final chunk = ids.sublist(i, (i + concurrency).clamp(0, ids.length));
      out.addAll(await Future.wait(chunk.map(fetch)));
    }
    return out;
  }

  @override
  Future<List<EmailFolderModel>> getChildFolders(String parentFolderId) async {
    // Gmail labels are flat — no children.
    return [];
  }

  @override
  Future<List<EmailModel>> getEmails({
    String? folderId,
    int top = 25,
    int skip = 0,
    String? filter,
    String orderBy = 'receivedDateTime desc',
    DateTime? olderThan,
  }) async {
    try {
      if (olderThan != null) {
        return await _getEmailsOlderThan(
          folderId: folderId,
          top: top,
          skip: skip,
          olderThan: olderThan,
        );
      }
      // Use the Threads API so that cross-folder messages are included.
      // labelIds filters *which threads* to show (threads that have at least
      // one message with that label), but every message in each thread is
      // returned regardless of which label it carries.
      if (skip == 0) {
        // Fresh load: discard any stored page token for this folder.
        _pageTokens.remove(folderId);
      }

      final queryParams = <String, dynamic>{
        'maxResults': top,
        'labelIds': ?folderId,
        'pageToken': ?_pageTokens[folderId],
      };

      // Plain like the per-thread fetches below, and decoded here rather than in
      // an isolate: this response is only thread ids and a page token, so the
      // decode is trivial — the bulk is in the bodies, which do go to the
      // isolate. Keeping one response type across the message endpoints also
      // keeps them stubbable as one thing in tests, since a Dart `Invocation`
      // does not carry the type argument that would tell `get<Map>` from
      // `get<String>`.
      final listResp = await _dio.get<String>(
        '/users/me/threads',
        queryParameters: queryParams,
        options: Options(responseType: ResponseType.plain),
      );

      final rawList = listResp.data;
      if (rawList == null || rawList.isEmpty) return [];
      final data = jsonDecode(rawList) as Map<String, dynamic>;

      // Store the next page token so the next load-more call can advance.
      final nextToken = data['nextPageToken'] as String?;
      if (nextToken != null) {
        _pageTokens[folderId] = nextToken;
      } else {
        _pageTokens.remove(folderId);
      }

      final threads = data['threads'] as List<dynamic>? ?? [];
      if (threads.isEmpty) return [];

      // Fetch all messages in each thread in parallel.
      // When viewing a normal folder (not Trash/Spam), exclude messages that
      // have been trashed or marked as spam — they belong to those folders and
      // must not be re-cached under the current folder (the cache primary key
      // is (emailId, accountId), so an insertOrReplace would move them here).
      final threadIds = [
        for (final t in threads) (t as Map<String, dynamic>)['id'] as String,
      ];
      return ListedPage(
        await _fetchThreads(
          threadIds,
          excludeLabels: _excludedWhenListing(folderId),
        ),
        listedCount: threadIds.length,
      );
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  /// Page tokens of the "older than" listings, keyed by folder and cutoff,
  /// with the page each one continues from. Kept apart from [_pageTokens]:
  /// the list on screen and the offline backfill can page the same folder at
  /// once, each below a cutoff of its own.
  final Map<String, ({int skip, String token})> _olderThanTokens = {};

  /// [getEmails] with an `olderThan`: the folder's threads holding a message
  /// at or before the cutoff (`before:` is exclusive and in whole seconds,
  /// hence the second added), [skip] pages in.
  ///
  /// Gmail pages by token, not offset. A token left by the previous page of
  /// the same listing is used when it continues from [skip]; otherwise —
  /// after a restart, or a page re-asked — the listing is fast-forwarded by
  /// thread ids alone, 10 quota units per 500 threads, rather than by
  /// fetching every page in between at 1,010 apiece.
  Future<List<EmailModel>> _getEmailsOlderThan({
    required String? folderId,
    required int top,
    required int skip,
    required DateTime olderThan,
  }) async {
    final seconds = olderThan.millisecondsSinceEpoch ~/ 1000 + 1;
    final key = '${folderId ?? ''}|$seconds';
    Future<Map<String, dynamic>> list(int maxResults, String? token) async {
      final resp = await _dio.get<String>(
        '/users/me/threads',
        queryParameters: <String, dynamic>{
          'maxResults': maxResults,
          'labelIds': ?folderId,
          'q': 'before:$seconds',
          'pageToken': ?token,
        },
        options: Options(responseType: ResponseType.plain),
      );
      final raw = resp.data;
      if (raw == null || raw.isEmpty) return const {};
      return jsonDecode(raw) as Map<String, dynamic>;
    }

    String? token;
    final stored = _olderThanTokens[key];
    if (skip > 0 && stored != null && stored.skip == skip) {
      token = stored.token;
    } else if (skip > 0) {
      var passed = 0;
      while (passed < skip) {
        final data = await list(min(500, skip - passed), token);
        final threads = data['threads'] as List<dynamic>? ?? const [];
        passed += threads.length;
        token = data['nextPageToken'] as String?;
        if (token == null || threads.isEmpty) {
          _olderThanTokens.remove(key);
          return [];
        }
      }
    }

    final data = await list(top, token);
    final next = data['nextPageToken'] as String?;
    if (next != null) {
      _olderThanTokens[key] = (skip: skip + top, token: next);
    } else {
      _olderThanTokens.remove(key);
    }
    final threads = data['threads'] as List<dynamic>? ?? const [];
    if (threads.isEmpty) return [];
    return ListedPage(
      await _fetchThreads(
        [for (final t in threads) (t as Map<String, dynamic>)['id'] as String],
        excludeLabels: _excludedWhenListing(folderId),
      ),
      listedCount: threads.length,
    );
  }

  /// Labels whose messages must not be re-cached under [folderId] — see
  /// [getEmails].
  static Set<String> _excludedWhenListing(String? folderId) =>
      (folderId == 'TRASH' || folderId == 'SPAM')
          ? const <String>{}
          : const {'TRASH', 'SPAM'};

  /// Fetches every thread in [threadIds] (network only — no decoding), then
  /// parses them all in a single background isolate. One compute() for the
  /// page rather than one per thread: each call spawns its own isolate, and
  /// paying that 25 times over would cost more than the parse.
  ///
  /// A chunk at a time — see [_fetchInChunks] and [_threadFetchConcurrency].
  ///
  /// A thread whose fetch fails is skipped, as a listing always has; with
  /// [complete] it fails the whole fetch instead.
  Future<List<EmailModel>> _fetchThreads(
    List<String> threadIds, {
    required Set<String> excludeLabels,
    bool complete = false,
  }) async {
    final rawBodies = await _fetchInChunks(
      threadIds,
      _threadFetchConcurrency,
      complete ? _fetchThreadRawOrThrow : _fetchThreadRaw,
    );
    return compute(
      parseGmailThreads,
      GmailThreadParseParams(
        rawThreadBodies: rawBodies,
        excludeLabels: excludeLabels,
      ),
    );
  }

  @override
  Future<List<ThreadIndexEntry>> listThreadIndex(
    String folderId, {
    int top = 25,
  }) async {
    try {
      // Nothing here touches [_pageTokens]: the list on screen may be part way
      // through loading more of this very folder.
      //
      // `fields` trims each entry to the two values the index is made of; the
      // snippet a listing otherwise carries is most of the response.
      final resp = await _dio.get<String>(
        '/users/me/threads',
        queryParameters: {
          'maxResults': top,
          'labelIds': folderId,
          'fields': 'threads(id,historyId)',
        },
        options: Options(responseType: ResponseType.plain),
      );
      final raw = resp.data;
      if (raw == null || raw.isEmpty) return const [];
      final data = jsonDecode(raw) as Map<String, dynamic>;
      return [
        for (final t in data['threads'] as List<dynamic>? ?? const [])
          if (t is Map<String, dynamic> && t['id'] is String)
            ThreadIndexEntry(
              threadId: t['id'] as String,
              historyId: t['historyId']?.toString() ?? '',
            ),
      ];
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  /// Fails rather than skipping a thread that could not be fetched, unlike a
  /// listing. A page built from an index is a receipt for the cache it
  /// replaces: a thread silently missing from it would be dropped from the
  /// folder and — its stamp recorded as seen — not fetched again until it next
  /// changed. A failed cycle costs nothing but the next cycle's retry.
  @override
  Future<List<EmailModel>> getThreadMessages(
    List<String> threadIds, {
    required String folderId,
  }) async {
    if (threadIds.isEmpty) return const [];
    return _fetchThreads(
      threadIds,
      excludeLabels: _excludedWhenListing(folderId),
      complete: true,
    );
  }

  /// Gmail's conversationId *is* the thread id, so this is a direct thread
  /// fetch. Unlike the folder listing above nothing is excluded — a thread
  /// opened on its own should show all of its messages, including any that
  /// have since been trashed or marked spam. [folderId] is ignored.
  @override
  Future<List<EmailModel>> getConversationMessages(
    String conversationId, {
    String? folderId,
  }) async {
    final raw = await _fetchThreadRaw(conversationId);
    if (raw == null) return [];
    return compute(
      parseGmailThreads,
      GmailThreadParseParams(
        rawThreadBodies: [raw],
        excludeLabels: const {},
      ),
    );
  }

  /// Fetches one message's list-projection response **undecoded**, for a parser
  /// isolate to decode. Returns null when the fetch fails, which the batch
  /// parser skips. Shared by the search path and the history sync.
  Future<String?> _fetchMessageMetadataRaw(String id) async {
    try {
      final resp = await _dio.get<String>(
        '/users/me/messages/$id',
        queryParameters: {
          'format': 'metadata',
          'metadataHeaders': ['From', 'To', 'Cc', 'Subject', 'Date'],
        },
        options: Options(responseType: ResponseType.plain),
      );
      return resp.data;
    } catch (_) {
      return null;
    }
  }

  /// Fetches one thread's response **undecoded**, for a parser isolate to
  /// decode. Returns null when the fetch fails, which the batch parser skips.
  Future<String?> _fetchThreadRaw(String threadId) async {
    try {
      return await _fetchThreadRawOrThrow(threadId);
    } catch (_) {
      return null;
    }
  }

  /// [_fetchThreadRaw] that fails instead of skipping — for a page that has to
  /// be complete or not be at all (see [getThreadMessages]).
  Future<String?> _fetchThreadRawOrThrow(String threadId) async {
    try {
      final resp = await _dio.get<String>(
        '/users/me/threads/$threadId',
        queryParameters: {
          'format': 'metadata',
          'metadataHeaders': ['From', 'To', 'Cc', 'Subject', 'Date'],
        },
        options: Options(responseType: ResponseType.plain),
      );
      return resp.data;
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<List<EmailModel>> searchEmails({
    String? folderId,
    required String query,
    int top = 50,
  }) async {
    try {
      // Plain, decoded here — an id list, same as the thread index in getEmails.
      final listResp = await _dio.get<String>(
        '/users/me/messages',
        queryParameters: {'maxResults': top, 'q': gmailSearchQuery(query)},
        options: Options(responseType: ResponseType.plain),
      );

      final rawList = listResp.data;
      if (rawList == null || rawList.isEmpty) return [];
      final data = jsonDecode(rawList) as Map<String, dynamic>;

      final messages = data['messages'] as List<dynamic>? ?? [];
      if (messages.isEmpty) return [];

      final ids = [
        for (final m in messages) (m as Map<String, dynamic>)['id'] as String,
      ];

      // As in getEmails: a bounded number in flight, decoded once off the UI
      // isolate. This used to fire every result at once — up to 100 requests
      // at 20 quota units each, a third of the per-minute quota in one burst.
      final rawBodies = await _fetchInChunks(
          ids, _threadFetchConcurrency, _fetchMessageMetadataRaw);
      return await compute(parseGmailMetadataMessages, rawBodies);
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<EmailModel> getEmail(String id) async {
    try {
      // Undecoded: the parser isolate does the jsonDecode as well as the parse.
      // A `format=full` body carries the message body and every inline image as
      // base64, so decoding it here would leave the larger half of the cost on
      // the UI isolate — which is the whole reason this moved.
      final resp = await _dio.get<String>(
        '/users/me/messages/$id',
        queryParameters: {'format': 'full'},
        options: Options(responseType: ResponseType.plain),
      );
      final raw = resp.data;
      if (raw == null || raw.isEmpty) {
        throw ServerException(message: 'Empty response for message $id');
      }

      final parsed = await compute(parseGmailFullMessage, raw);
      final email = parsed.email;

      // If no ICS was inlined in the payload, check for a calendar attachment
      // stored separately — Gmail omits body.data for some parts even when
      // the content is small, requiring a dedicated attachment fetch. The
      // isolate reported the id while it had the payload open.
      MeetingInvite? meetingInvite = email.meetingInvite;
      final icsId = parsed.icsAttachmentId;
      if (meetingInvite == null && icsId != null) {
        try {
          final ar = await _dio.get<String>(
            '/users/me/messages/$id/attachments/$icsId',
            options: Options(responseType: ResponseType.plain),
          );
          final body = ar.data;
          if (body != null && body.isNotEmpty) {
            meetingInvite = await compute(parseGmailIcsAttachment, body);
          }
        } catch (_) {}
      }

      // Large inline attachments (>2 MB) have only an attachmentId — no data
      // field in the payload. Fetch them concurrently and merge.
      final pending = parsed.pendingInline;

      if (pending.isEmpty && meetingInvite == email.meetingInvite) return email;

      List<InlineAttachment> enriched = email.inlineAttachments;
      if (pending.isNotEmpty) {
        final fetched = await Future.wait(
          pending.map((a) => _fetchLargeInlineAttachment(id, a)),
        );
        enriched = [
          ...email.inlineAttachments,
          ...fetched.whereType<InlineAttachment>(),
        ];
      }

      // Every field is carried, not just the ones being changed. A rebuild
      // that quietly drops one writes that loss into the cache — this path is
      // reached by BodyPrefetchService for *newly arrived* mail, and
      // `upgradeCachedEmailBody` applies what it returns to every folder's copy
      // of the message.
      //
      // `conversationId` is the one that bites. It is the list's grouping key
      // (`groupIntoConversations`), and Gmail's thread id is routinely also the
      // id of the thread's first message — so dropping it is invisible on that
      // first message and splits every *reply* into a thread of its own. Two
      // messages arriving in one thread therefore drew two rows until a manual
      // refresh re-listed the folder and wrote the thread id back.
      return EmailModel(
        id: email.id,
        subject: email.subject,
        from: EmailAddressModel.fromEntity(email.from),
        toRecipients:
            email.toRecipients.map(EmailAddressModel.fromEntity).toList(),
        ccRecipients:
            email.ccRecipients.map(EmailAddressModel.fromEntity).toList(),
        bccRecipients:
            email.bccRecipients.map(EmailAddressModel.fromEntity).toList(),
        bodyPreview: email.bodyPreview,
        body: email.body,
        bodyType: email.bodyType,
        isRead: email.isRead,
        isFlagged: email.isFlagged,
        receivedDateTime: email.receivedDateTime,
        sentDateTime: email.sentDateTime,
        importance: email.importance,
        conversationId: email.conversationId,
        parentFolderId: email.parentFolderId,
        folderIds: email.folderIds,
        hasAttachments: email.hasAttachments,
        attachments: email.attachments,
        inlineAttachments: enriched,
        meetingInvite: meetingInvite,
      );
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  Future<InlineAttachment?> _fetchLargeInlineAttachment(
      String messageId, GmailPendingInline a) async {
    try {
      final response = await _dio.get<String>(
        '/users/me/messages/$messageId/attachments/${a.attachmentId}',
        options: Options(responseType: ResponseType.plain),
      );
      final body = response.data;
      if (body == null || body.isEmpty) return null;
      // These are the >2 MB images, so the base64 decode is worth an isolate.
      final bytes = await compute(decodeGmailAttachmentBytes, body);
      if (bytes == null) return null;
      return InlineAttachment(
        contentId: a.contentId,
        contentType: a.contentType,
        contentBytes: bytes,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<EmailModel> updateEmailReadStatus({
    required String id,
    required bool isRead,
  }) async {
    try {
      final body = isRead
          ? {'removeLabelIds': ['UNREAD']}
          : {'addLabelIds': ['UNREAD']};

      await _dio.post<Map<String, dynamic>>(
        '/users/me/messages/$id/modify',
        data: body,
      );

      // Re-fetch the message to return updated state.
      return await getEmail(id);
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  // ---------------------------------------------------------------------------
  // Parsing helpers
  // ---------------------------------------------------------------------------
  //
  // Message parsing lives in gmail_message_parser.dart as top-level functions
  // so it can run in a background isolate via compute(). Only label naming,
  // which is cheap and never touches a message body, is left here.

  String _transformLabelName(String name) {
    if (!name.startsWith('CATEGORY_')) return name;
    final suffix = name.substring('CATEGORY_'.length);
    final titled = suffix[0].toUpperCase() + suffix.substring(1).toLowerCase();
    return 'Category/$titled';
  }

  String _labelDisplayName(String name) {
    return switch (name) {
      'INBOX' => 'Inbox',
      'SENT' => 'Sent',
      'DRAFT' => 'Drafts',
      'TRASH' => 'Trash',
      'SPAM' => 'Spam',
      _ => name,
    };
  }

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
    try {
      final fromEmail = await _getUserEmail();
      final builder = MessageBuilder()
        ..from = _fromAddress(fromEmail)
        ..to = toAddresses.map(parseMailAddress).toList()
        ..cc = ccAddresses.map(parseMailAddress).toList()
        ..bcc = bccAddresses.map(parseMailAddress).toList()
        ..subject = subject;
      if (bodyType == EmailBodyType.html) {
        builder.addTextHtml(body);
      } else {
        builder.addTextPlain(body);
      }
      await _addAttachmentsToBuilder(builder, newAttachments);
      final mime = builder.buildMimeMessage();
      final encoded = base64Url
          .encode(utf8.encode(mime.renderMessage()))
          .replaceAll('=', '');
      await _dio.post<void>('/users/me/messages/send', data: {'raw': encoded});
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<void> replyToEmail({
    required String messageId,
    required String comment,
    String? subject,
    bool replyAll = false,
    List<String> toAddresses = const [],
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) async {
    try {
      // Plain for the same reason as the rest of the message endpoints, though
      // here the decode stays local: MessageBuilder.prepareReplyToMessage needs
      // the original as a live MimeMessage on this isolate, so there is nothing
      // to gain by decoding elsewhere and no way to send the object back. This
      // is a user-initiated one-off rather than the polling path.
      final rawResp = await _dio.get<String>(
        '/users/me/messages/$messageId',
        queryParameters: {'format': 'raw'},
        options: Options(responseType: ResponseType.plain),
      );
      final rawBody = rawResp.data;
      if (rawBody == null || rawBody.isEmpty) {
        throw const ServerException(message: 'Message not found');
      }
      final rawJson = jsonDecode(rawBody) as Map<String, dynamic>;
      final rawBase64 = rawJson['raw'] as String?;
      if (rawBase64 == null) {
        throw const ServerException(message: 'No raw data in response');
      }
      final threadId = rawJson['threadId'] as String?;

      final rawBytes = base64Url.decode(padGmailBase64(rawBase64));
      final original = MimeMessage.parseFromData(rawBytes);

      final fromEmail = await _getUserEmail();
      final builder = MessageBuilder.prepareReplyToMessage(
        original,
        MailAddress(displayName.isEmpty ? null : displayName, fromEmail),
        replyAll: replyAll,
      )..subject = _sentSubject(subject) ??
          replySubjectFor(original.decodeSubject() ?? '');
      // prepareReplyToMessage needs a sender to leave out of a reply-all; the
      // header itself follows the same rule as every other send.
      builder.from = _fromAddress(fromEmail);
      if (toAddresses.isNotEmpty) {
        builder.to = toAddresses.map(parseMailAddress).toList();
      }
      if (ccAddresses.isNotEmpty) {
        builder.cc = ccAddresses.map(parseMailAddress).toList();
      }
      if (bccAddresses.isNotEmpty) {
        builder.bcc = bccAddresses.map(parseMailAddress).toList();
      }
      if (bodyType == EmailBodyType.html) {
        builder.addTextHtml(comment);
      } else {
        builder.addTextPlain(comment);
      }
      await _addAttachmentsToBuilder(builder, newAttachments);

      final mime = builder.buildMimeMessage();
      final encoded = base64Url
          .encode(utf8.encode(mime.renderMessage()))
          .replaceAll('=', '');

      await _dio.post<void>(
        '/users/me/messages/send',
        data: {
          'raw': encoded,
          'threadId': ?threadId,
        },
      );
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  /// The compose window's subject, or null when it has nothing to say so the
  /// caller derives one from the original message.
  static String? _sentSubject(String? subject) {
    final trimmed = subject?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  @override
  Future<void> forwardEmail({
    required String messageId,
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String comment,
    String? subject,
    List<EmailAttachment> excludedAttachments = const [],
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) async {
    try {
      final resp = await _dio.get<String>(
        '/users/me/messages/$messageId',
        queryParameters: {'format': 'full'},
        options: Options(responseType: ResponseType.plain),
      );
      final raw = resp.data;
      if (raw == null || raw.isEmpty) {
        throw const ServerException(message: 'Message not found');
      }

      final source = await compute(parseGmailForwardSource, raw);
      final threadId = source.threadId;
      final fwdSubject =
          _sentSubject(subject) ?? forwardSubjectFor(source.subject);

      final fromEmail = await _getUserEmail();

      final builder = MessageBuilder()
        ..to = toAddresses.map(parseMailAddress).toList()
        ..subject = fwdSubject;

      if (ccAddresses.isNotEmpty) {
        builder.cc = ccAddresses.map(parseMailAddress).toList();
      }

      if (bccAddresses.isNotEmpty) {
        builder.bcc = bccAddresses.map(parseMailAddress).toList();
      }

      builder.from = _fromAddress(fromEmail);

      // Compose body already contains the full forwarded content the user can edit;
      // send it as-is rather than re-appending the original.
      if (bodyType == EmailBodyType.html) {
        builder.addTextHtml(comment);
      } else {
        builder.addTextPlain(comment);
      }

      // Gmail mints a fresh attachmentId on every messages.get, so the ids the
      // compose window was shown rarely match this fetch: fall back to name +
      // size, and drop one part per removed chip so an identical copy the
      // user kept still goes.
      final excluded = [...excludedAttachments];
      for (final att in source.attachments) {
        final i = excluded.indexWhere((e) =>
            e.id == att.attachmentId ||
            (e.name == att.name && e.size == att.size));
        if (i >= 0) {
          excluded.removeAt(i);
          continue;
        }
        try {
          final bytes = await downloadAttachment(messageId, att.attachmentId);
          builder.addBinary(
            bytes,
            MediaType.fromText(
              att.contentType.isNotEmpty
                  ? att.contentType
                  : 'application/octet-stream',
            ),
            filename: att.name,
          );
        } catch (_) {
          // skip attachments that fail to download
        }
      }

      await _addAttachmentsToBuilder(builder, newAttachments);

      final mime = builder.buildMimeMessage();
      final rawMime = mime.renderMessage();
      final rawBase64 =
          base64Url.encode(utf8.encode(rawMime)).replaceAll('=', '');

      await _dio.post<void>(
        '/users/me/messages/send',
        data: {
          'raw': rawBase64,
          'threadId': ?threadId,
        },
      );
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  Future<void> _addAttachmentsToBuilder(
      MessageBuilder builder, List<LocalAttachment> attachments) async {
    for (final att in attachments) {
      addLocalAttachment(builder, att);
    }
  }

  /// The From header for [email], or none when no address is known — Gmail
  /// then fills in the authenticated user's, which beats an empty `<>` it
  /// rejects outright.
  List<MailAddress>? _fromAddress(String email) => email.isEmpty
      ? null
      : [MailAddress(displayName.isEmpty ? null : displayName, email)];

  Future<String> _getUserEmail() async {
    final cached = _cachedUserEmail;
    if (cached != null && cached.isNotEmpty) return cached;
    try {
      final email = (await _profile())['emailAddress'] as String? ?? '';
      if (email.isNotEmpty) {
        _cachedUserEmail = email;
        return email;
      }
    } catch (_) {}
    // A failed profile lookup used to answer with an empty address, which the
    // builders rendered as `From: "Name" <>` — Google refuses that with a 400
    // on send and on every draft save, and the profile call's error was
    // swallowed, so nothing said why. The account's own address is right for
    // the one mailbox this datasource talks to.
    return accountEmail;
  }

  /// `users.getProfile`, decoded here rather than in an isolate: it is four
  /// fields, the same reason the thread and search indexes are decoded locally.
  ///
  /// Plain like every other request this class makes, and that is not a detail —
  /// Mockito cannot tell `get<Map>` from `get<String>` (a Dart `Invocation` does
  /// not carry the type argument), so a second response type on any endpoint the
  /// message path also touches makes the stubs collide and the last one
  /// registered win.
  Future<Map<String, dynamic>> _profile() async {
    final resp = await _dio.get<String>(
      '/users/me/profile',
      options: Options(responseType: ResponseType.plain),
    );
    final raw = resp.data;
    if (raw == null || raw.isEmpty) return const {};
    return jsonDecode(raw) as Map<String, dynamic>;
  }

  @override
  Future<String?> moveEmail(String id, String destinationFolderId) async {
    // Fetch current labels so we know what to remove. Using metadata format
    // with a field mask avoids downloading the full message body.
    final metaResp = await _dio.get<Map<String, dynamic>>(
      '/users/me/messages/$id',
      queryParameters: {
        'format': 'metadata',
        'fields': 'labelIds',
      },
    );
    final currentLabels =
        (metaResp.data?['labelIds'] as List<dynamic>? ?? []).cast<String>();

    // Labels that act as "folders" — either user-created (Label_xxx) or the
    // small set of system labels that represent a mailbox location.
    // SENT cannot be removed via the Gmail API (returns 400) — exclude it so
    // the entire modify call doesn't fail for messages that carry that label.
    const folderLike = {'INBOX', 'SPAM', 'TRASH'};
    final toRemove = currentLabels
        .where((l) => l != destinationFolderId)
        .where((l) => folderLike.contains(l) || l.startsWith('Label_'))
        .toList();

    await _dio.post<void>(
      '/users/me/messages/$id/modify',
      data: {
        'addLabelIds': [destinationFolderId],
        if (toRemove.isNotEmpty) 'removeLabelIds': toRemove,
      },
    );
    // Gmail's "move" is a label change — the message id is stable.
    return id;
  }

  @override
  Future<void> removeConversationFromFolder(
    String conversationId,
    String folderId,
  ) async {
    try {
      // `threads/{id}/modify`, not a loop over `messages/{id}/modify`. The two
      // are not equivalent here: this is reached precisely when *no* message
      // carries [folderId], so the per-message calls would each be a no-op and
      // leave the thread listed under it. The thread endpoint writes the
      // conversation's own label state, which is what the listing reads.
      //
      // No `addLabelIds` — see [ConversationFolderDatasource].
      await _dio.post<void>(
        '/users/me/threads/$conversationId/modify',
        data: {
          'removeLabelIds': [folderId],
        },
      );
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<String?> reportJunk(String id) async {
    await _dio.post<void>(
      '/users/me/messages/$id/modify',
      data: {
        'addLabelIds': ['SPAM'],
        'removeLabelIds': ['INBOX'],
      },
    );
    return id;
  }

  @override
  Future<String?> notJunk(String id) async {
    await _dio.post<void>(
      '/users/me/messages/$id/modify',
      data: {
        'addLabelIds': ['INBOX'],
        'removeLabelIds': ['SPAM'],
      },
    );
    return id;
  }

  @override
  Future<String?> deleteEmail(String id) async {
    await _dio.post<void>('/users/me/messages/$id/trash');
    // Trashing is a label change: the message keeps its id.
    return id;
  }

  /// Ids Gmail lists under [folderId], newest first, one page at a time.
  ///
  /// `includeSpamTrash` because the listing hides both by default — asking for
  /// `labelIds=SPAM` without it is the failure this whole path exists to avoid:
  /// no ids, nothing modified, and a "Delete All" that reports success over a
  /// folder it never touched.
  ///
  /// Plain and decoded here, like every other request this class makes: the
  /// response is ids and a token, and one response type across the message
  /// endpoints is what keeps them stubbable as one thing (a Dart `Invocation`
  /// does not carry the type argument that would tell `get<Map>` from
  /// `get<String>`).
  Future<List<String>> _listMessageIds(String folderId) async {
    final resp = await _dio.get<String>(
      '/users/me/messages',
      queryParameters: {
        'labelIds': folderId,
        'maxResults': _emptyFolderPageSize,
        'includeSpamTrash': true,
        'fields': 'messages/id',
      },
      options: Options(responseType: ResponseType.plain),
    );
    final raw = resp.data;
    if (raw == null || raw.isEmpty) return const [];
    final data = jsonDecode(raw) as Map<String, dynamic>;
    final messages = data['messages'] as List<dynamic>? ?? const [];
    return [
      for (final m in messages) (m as Map<String, dynamic>)['id'] as String,
    ];
  }

  @override
  Future<void> emptyFolder(String folderId, {bool permanentDelete = false}) async {
    if (folderId.startsWith('__virtual__')) {
      // A path segment carrying no label of its own: there is no label to list
      // by and none to remove, so the ids would come back empty and the whole
      // thing would report having emptied a folder it never looked at. Its
      // messages are its children's, and taking mail out of folders the user
      // did not name is the one direction that cannot be undone — unlike
      // `deleteFolder`, which resolves the same id to its descendants because
      // deleting a *label* takes no message anywhere.
      throw const ServerException(
        message: 'This folder holds no messages of its own — '
            'empty the folders inside it instead.',
      );
    }
    // The trash takes the permanent route whether or not the flag says so:
    // emptying it *is* a permanent delete, and the alternative reading —
    // `addLabelIds: [TRASH]` alongside `removeLabelIds: [TRASH]` in one
    // request — is a contradiction Gmail resolves however it pleases. The two
    // are decided in different places (the menu asks `AccountCubit`, this runs
    // off `AccountManager.emailDatasource`), so they are not assumed to agree.
    final destroy = permanentDelete || folderId == 'TRASH';
    try {
      // List, modify, re-list — never paginate. Each batch stops carrying
      // [folderId], so the next listing *is* the next page, and a page token
      // minted before the labels moved out from under it is not.
      //
      // One `batchModify`/`batchDelete` per page rather than Graph's request
      // per message: a spam folder is routinely hundreds of messages, and the
      // per-message shape spends hundreds of round trips to earn a 429.
      final seen = <String>{};
      while (true) {
        final ids = await _listMessageIds(folderId);
        if (ids.isEmpty) break;
        final fresh = [for (final id in ids) if (seen.add(id)) id];
        // Listed again, unchanged: the write answered 200 without taking. Not
        // a finished empty — returning here would report success over a folder
        // still full of mail, and the repository would clear its cache on the
        // strength of it. Re-listing the same ids forever is the only worse
        // answer.
        if (fresh.isEmpty) {
          throw const ServerException(
            message: 'Gmail kept listing the same messages under this folder — '
                'some of them were not deleted.',
          );
        }
        if (destroy) {
          // `messages.batchDelete` is Gmail's only permanent delete — there is
          // no lesser scope for it, which is why
          // [GmailAuthService.fullMailScope] is asked for before the user gets
          // here (`AccountManager.requestFullMailAccess`). Without the grant
          // this is a 403, reported like any other server refusal.
          await _dio.post<void>(
            '/users/me/messages/batchDelete',
            data: {'ids': fresh},
          );
        } else {
          await _dio.post<void>(
            '/users/me/messages/batchModify',
            data: {
              'ids': fresh,
              'addLabelIds': ['TRASH'],
              // The source label goes with it, exactly as [moveEmail] does it:
              // a message that keeps SPAM is still listed under Spam by
              // `threads.list`, which is what the folder on screen reads.
              'removeLabelIds': [folderId],
            },
          );
        }
      }
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<Uint8List> downloadAttachment(
      String messageId, String attachmentId) async {
    try {
      final response = await _dio.get<String>(
        '/users/me/messages/$messageId/attachments/$attachmentId',
        options: Options(responseType: ResponseType.plain),
      );
      final body = response.data;
      if (body == null || body.isEmpty) {
        throw const ServerException(message: 'Empty response from server');
      }
      // An attachment is by definition the large kind of payload, so both the
      // jsonDecode and the base64 decode go to a background isolate.
      final bytes = await compute(decodeGmailAttachmentBytes, body);
      if (bytes == null) {
        throw const ServerException(message: 'No attachment data in response');
      }
      return bytes;
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<Uint8List> getRawEmailBytes(String id) async {
    try {
      // Plain, like every other message fetch in this file — jsonDecode of a
      // full message (body + every inline image as base64) is the expensive
      // half, and letting Dio decode it would put that back on the UI
      // isolate. There's no parsing to do here beyond the outer envelope
      // though, so it stays inline rather than going through compute().
      final rawResp = await _dio.get<String>(
        '/users/me/messages/$id',
        queryParameters: {'format': 'raw'},
        options: Options(responseType: ResponseType.plain),
      );
      final rawBody = rawResp.data;
      if (rawBody == null || rawBody.isEmpty) {
        throw const ServerException(message: 'Message not found');
      }
      final rawJson = jsonDecode(rawBody) as Map<String, dynamic>;
      final rawBase64 = rawJson['raw'] as String?;
      if (rawBase64 == null) {
        throw const ServerException(message: 'No raw data in response');
      }
      return base64Url.decode(padGmailBase64(rawBase64));
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<Map<SpecialFolderKind, String>> getSpecialFolderIds() async {
    // Gmail's special labels are well-known constant ids, not per-account —
    // no request needed. Gmail has no distinct Archive: "archiving" there
    // just means removing the INBOX label, so that kind is omitted rather
    // than guessed at.
    return const {
      SpecialFolderKind.inbox: 'INBOX',
      SpecialFolderKind.sent: 'SENT',
      SpecialFolderKind.trash: 'TRASH',
      SpecialFolderKind.junk: 'SPAM',
    };
  }

  @override
  Future<String> insertRawMessage({
    required String folderId,
    required Uint8List rawBytes,
    required DateTime receivedAt,
    required bool isRead,
  }) async {
    try {
      // `insert` (not `import`) deliberately: import re-runs Gmail's spam
      // classifier and delivery scanning, which could reroute a message away
      // from the label we're explicitly placing it under. insert bypasses
      // that, matching IMAP APPEND's "land exactly where told" semantics.
      final encoded = base64Url.encode(rawBytes).replaceAll('=', '');
      final resp = await _dio.post<Map<String, dynamic>>(
        '/users/me/messages',
        queryParameters: {'internalDateSource': 'dateHeader'},
        data: {
          'raw': encoded,
          'labelIds': [folderId, if (!isRead) 'UNREAD'],
        },
      );
      final id = resp.data?['id'] as String?;
      if (id == null) {
        throw const ServerException(message: 'No message ID in response');
      }
      return id;
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<String> createFolder({
    required String parentFolderId,
    required String displayName,
  }) async {
    try {
      // Empty parentFolderId is the root sentinel (account migration's
      // folder-hierarchy build-out is the only caller that ever creates a
      // genuine top-level folder — every other caller creates a child of a
      // folder the user is looking at). Skip the parent-name lookup below;
      // there is no parent label to prefix with.
      String labelName = displayName;
      if (parentFolderId.isNotEmpty) {
        final parentResp = await _dio.get<Map<String, dynamic>>(
          '/users/me/labels/$parentFolderId',
        );
        final parentName = parentResp.data?['name'] as String? ?? '';
        labelName =
            parentName.isEmpty ? displayName : '$parentName/$displayName';
      }
      try {
        final resp = await _dio.post<Map<String, dynamic>>(
          '/users/me/labels',
          data: {'name': labelName},
        );
        final id = resp.data?['id'] as String?;
        if (id == null) {
          throw const ServerException(message: 'No label ID in response');
        }
        return id;
      } on DioException catch (e) {
        // A duplicate label name is success from this method's point of
        // view — callers (notably account migration, on every resume) treat
        // "the folder already exists" the same as having just created it.
        if (e.response?.statusCode != 409) rethrow;
        final listResp =
            await _dio.get<Map<String, dynamic>>('/users/me/labels');
        final labels = (listResp.data?['labels'] as List<dynamic>? ?? [])
            .cast<Map<String, dynamic>>();
        for (final label in labels) {
          if ((label['name'] as String?) == labelName) {
            return label['id'] as String;
          }
        }
        rethrow;
      }
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<String> renameFolder({
    required String folderId,
    required String newDisplayName,
  }) async {
    try {
      // Fetch the current label to extract the parent prefix.
      final resp = await _dio.get<Map<String, dynamic>>(
        '/users/me/labels/$folderId',
      );
      final currentName = resp.data?['name'] as String? ?? '';
      final lastSlash = currentName.lastIndexOf('/');
      final newName = lastSlash >= 0
          ? '${currentName.substring(0, lastSlash)}/$newDisplayName'
          : newDisplayName;
      await _dio.patch<void>(
        '/users/me/labels/$folderId',
        data: {'name': newName},
      );
      // A label id is opaque: the name is what changed, not the id.
      return folderId;
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  /// A Gmail label's children are separate labels sharing its name as a path
  /// prefix — deleting `Vendors` leaves `Vendors/Datadog` behind as a root
  /// folder — so the descendants go too, and a *virtual* folder (a path
  /// segment with no label of its own) is precisely the case where the
  /// descendants are all there is to delete.
  ///
  /// The messages are untouched: a label is a tag, and one a message loses
  /// still leaves it in All Mail with whatever else it carries.
  @override
  Future<void> deleteFolder({required String folderId}) async {
    try {
      final listResp =
          await _dio.get<Map<String, dynamic>>('/users/me/labels');
      final labels = (listResp.data?['labels'] as List<dynamic>? ?? [])
          .cast<Map<String, dynamic>>();
      String? path;
      if (folderId.startsWith('__virtual__')) {
        path = folderId.substring('__virtual__'.length);
      } else {
        for (final l in labels) {
          if ((l['id'] as String?) == folderId) {
            path = l['name'] as String?;
            break;
          }
        }
      }
      if (path == null) {
        throw const ServerException(message: 'Folder not found');
      }
      for (final l in labels) {
        final id = l['id'] as String?;
        final name = l['name'] as String?;
        if (id == null || name == null) continue;
        if (name == path || name.startsWith('$path/')) {
          await _dio.delete<void>('/users/me/labels/$id');
        }
      }
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<String> moveFolder({
    required String folderId,
    required String newParentFolderId,
  }) async {
    try {
      // List all labels once — we resolve names, find descendants, and rename.
      final listResp =
          await _dio.get<Map<String, dynamic>>('/users/me/labels');
      final labels = (listResp.data?['labels'] as List<dynamic>? ?? [])
          .cast<Map<String, dynamic>>();
      final nameById = <String, String>{};
      for (final l in labels) {
        final id = l['id'] as String?;
        final name = l['name'] as String?;
        if (id != null && name != null) nameById[id] = name;
      }

      // Virtual folders have no real label — their id encodes their full path.
      String? nameFor(String id) => id.startsWith('__virtual__')
          ? id.substring('__virtual__'.length)
          : nameById[id];

      final oldName = nameFor(folderId);
      // The empty string is the root sentinel (as for createFolder): a
      // top-level label is just the leaf name, with no parent path to
      // prefix it with.
      final destName =
          newParentFolderId.isEmpty ? '' : nameFor(newParentFolderId);
      if (oldName == null || destName == null) {
        throw ServerException(message: 'Folder not found.');
      }
      final leaf = oldName.contains('/')
          ? oldName.substring(oldName.lastIndexOf('/') + 1)
          : oldName;
      final newName = destName.isEmpty ? leaf : '$destName/$leaf';

      // Rename the moved label (if it is a real one) and every descendant
      // label, replacing the old path prefix with the new one.
      for (final l in labels) {
        final id = l['id'] as String?;
        final name = l['name'] as String?;
        if (id == null || name == null) continue;
        if (name == oldName) {
          await _dio.patch<void>(
            '/users/me/labels/$id',
            data: {'name': newName},
          );
        } else if (name.startsWith('$oldName/')) {
          final renamed = '$newName${name.substring(oldName.length)}';
          await _dio.patch<void>(
            '/users/me/labels/$id',
            data: {'name': renamed},
          );
        }
      }

      // A real label keeps its id through a rename; a virtual folder's id
      // *is* its path, so moving it mints a different one.
      return folderId.startsWith('__virtual__')
          ? '__virtual__$newName'
          : folderId;
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<String> createServerDraft({
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) async {
    try {
      final fromEmail = await _getUserEmail();
      final encoded = await compute(_buildDraftRawBase64, _DraftMimeParams(
        fromAddress: fromEmail,
        fromDisplayName: displayName,
        toAddresses: toAddresses,
        ccAddresses: ccAddresses,
        bccAddresses: bccAddresses,
        subject: subject,
        body: body,
        isHtml: bodyType == EmailBodyType.html,
        attachments: newAttachments,
      ));
      final resp = await _dio.post<Map<String, dynamic>>(
        '/users/me/drafts',
        data: {'message': {'raw': encoded}},
      );
      final id = resp.data?['id'] as String?;
      if (id == null) throw const ServerException(message: 'No draft ID in response');
      return id;
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<String> updateServerDraft({
    required String draftId,
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) async {
    try {
      final fromEmail = await _getUserEmail();
      final encoded = await compute(_buildDraftRawBase64, _DraftMimeParams(
        fromAddress: fromEmail,
        fromDisplayName: displayName,
        toAddresses: toAddresses,
        ccAddresses: ccAddresses,
        bccAddresses: bccAddresses,
        subject: subject,
        body: body,
        isHtml: bodyType == EmailBodyType.html,
        attachments: newAttachments,
      ));

      // The Drafts folder email list returns message IDs, but the drafts
      // endpoint requires the draft ID (r…). Try the ID as-is; if Gmail
      // returns 404, look up the real draft ID from the drafts list.
      String resolvedId = draftId;
      try {
        await _dio.put<dynamic>(
          '/users/me/drafts/$draftId',
          data: {'message': {'raw': encoded}},
        );
        return draftId;
      } on DioException catch (e) {
        if (e.response?.statusCode != 404) rethrow;
        resolvedId = await _findDraftIdByMessageId(draftId) ?? draftId;
      }

      if (resolvedId != draftId) {
        await _dio.put<dynamic>(
          '/users/me/drafts/$resolvedId',
          data: {'message': {'raw': encoded}},
        );
        return resolvedId;
      }

      // Draft not found at all — create a new one as fallback.
      final resp = await _dio.post<Map<String, dynamic>>(
        '/users/me/drafts',
        data: {'message': {'raw': encoded}},
      );
      final id = resp.data?['id'] as String?;
      if (id == null) throw const ServerException(message: 'No draft ID in response');
      return id;
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  // Fetches up to 200 drafts and returns the draft ID whose embedded message
  // ID matches [messageId], or null if not found.
  Future<String?> _findDraftIdByMessageId(String messageId) async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/users/me/drafts',
      queryParameters: {'maxResults': 200},
    );
    final drafts = resp.data?['drafts'] as List<dynamic>? ?? [];
    for (final d in drafts) {
      final dMap = d as Map<String, dynamic>;
      if ((dMap['message'] as Map<String, dynamic>?)?['id'] == messageId) {
        return dMap['id'] as String;
      }
    }
    return null;
  }

  @override
  Future<void> deleteServerDraft({required String draftId}) async {
    try {
      await _dio.delete<void>('/users/me/drafts/$draftId');
    } on DioException catch (e) {
      // If the ID is a message ID rather than a draft ID, look up the real
      // draft ID and retry once. This happens when a draft is opened from the
      // Drafts folder (where we only have the message ID) and sent before the
      // first auto-save, which would have normalised the ID.
      if (e.response?.statusCode == 404) {
        final resolvedId = await _findDraftIdByMessageId(draftId);
        if (resolvedId != null) {
          try {
            await _dio.delete<void>('/users/me/drafts/$resolvedId');
            return;
          } on DioException catch (e2) {
            throw _mapException(e2);
          }
        }
      }
      throw _mapException(e);
    }
  }

  // ---------------------------------------------------------------------------
  // Incremental sync — users.history.list
  // ---------------------------------------------------------------------------

  /// History records per page, and how many pages one call will follow.
  ///
  /// 500 is Gmail's own maximum. The budget bounds a mailbox that has changed
  /// enormously since the last poll — a bulk archive, a filter run over an
  /// import — into a fixed number of sequential round trips, the same way the
  /// Graph delta path bounds an initial sync. Nothing is lost when it runs out:
  /// the cursor is left at the last record read, so the next poll carries on
  /// from there.
  static const _historyPageSize = 500;
  static const _historyPageBudget = 10;

  /// Messages one call will re-fetch before giving up on being incremental.
  ///
  /// A change set larger than this is not worth several hundred round trips, and
  /// truncating it is not an option — a change dropped while the cursor advances
  /// past it is invisible for ever, which is the whole class of bug this path
  /// exists to remove. Reported as a `ServerException` with no status instead,
  /// which the poller treats as fatal: it drops the cursor and re-bootstraps
  /// from the mailbox's current `historyId`.
  static const _historyUpsertBudget = 250;

  /// Messages fetched concurrently while resolving a change set. A steady-state
  /// poll has a handful; this only bites after a burst.
  static const _historyFetchConcurrency = 25;

  /// The label a cursor is scoped to.
  ///
  /// The poller addresses the Inbox by Graph's well-known folder name, so
  /// `inbox` in any case means Gmail's `INBOX` label. Resolving it here is what
  /// lets the cursor live under the same `(accountId, 'inbox')` key for both
  /// providers, with nothing in the poller having to know which one it is
  /// talking to. Anything else is already a label id.
  static String _deltaLabelId(String folderId) =>
      folderId.toUpperCase() == 'INBOX' ? 'INBOX' : folderId;

  @override
  Future<MailDeltaResult> syncMailDelta(
    String folderId, {
    String? deltaLink,
  }) async {
    final label = _deltaLabelId(folderId);

    try {
      if (deltaLink == null) {
        // Bootstrap: seed the cursor and fetch nothing. Unlike Graph's initial
        // delta call there is no page to walk — a history stream can only start
        // from a historyId, and the endpoint has no "as of now" form — so this
        // costs one request and reports no messages. The poller bumps
        // pollGeneration after a bootstrap, and that refresh is what pulls the
        // folder itself.
        return MailDeltaResult(
          upserted: const [],
          removedIds: const [],
          deltaLink: await _currentHistoryId(),
        );
      }

      // Pages are collected undecoded and folded together at the end, off the
      // UI isolate. Paging has to stay here: each page's token is only known
      // once that page has arrived.
      final rawPages = <String>[];
      String? pageToken;
      var truncated = false;

      for (var page = 0;; page++) {
        final resp = await _dio.get<String>(
          '/users/me/history',
          queryParameters: {
            'startHistoryId': deltaLink,
            // Everything that can change a folder's contents or a row's state.
            // labelAdded/labelRemoved are the important pair: a cross-folder
            // move, an archive, a read and a star are all label changes, and
            // none of them shifts the unread/total counts the poller used to
            // compare — two offsetting ones cancelled out and were invisible
            // for good.
            'historyTypes': const [
              'messageAdded',
              'messageDeleted',
              'labelAdded',
              'labelRemoved',
            ],
            'maxResults': _historyPageSize,
            'pageToken': ?pageToken,
          },
          options: Options(responseType: ResponseType.plain),
        );

        final raw = resp.data ?? '';
        if (raw.isNotEmpty) rawPages.add(raw);

        // Scanned out of the raw body rather than decoded, exactly as the
        // contacts fetchers do it: this one field is all the fetching isolate
        // needs, and decoding the page here would put back the cost of handing
        // it to compute() below.
        pageToken = raw.isEmpty ? null : googleNextPageToken(raw);
        if (pageToken == null) break;
        if (page + 1 >= _historyPageBudget) {
          truncated = true;
          break;
        }
      }

      // No labelId filter on the request, deliberately: a message that has just
      // *lost* the folder's label no longer matches it, so filtering
      // server-side would hide the moves and archives this path was added to
      // notice. The feed is mailbox-wide and the isolate reduces it to one
      // label's answer.
      final changes = await compute(
        parseGmailHistoryPages,
        GmailHistoryParseParams(rawPages: rawPages, folderLabelId: label),
      );

      // Where the next poll starts. The mailbox's current historyId is only the
      // right answer when every page was read — it means "now", not "the end of
      // what was applied", so storing it after a truncated walk would skip the
      // remainder for ever. A truncated walk resumes from the last record
      // instead, and a run that reported neither leaves the cursor where it
      // was: replaying a history range is idempotent, losing one is not.
      final cursor =
          (truncated ? changes.lastRecordId : changes.currentHistoryId) ??
              deltaLink;

      if (changes.upsertedIds.length > _historyUpsertBudget) {
        throw DeltaResyncRequiredException(
          message: '${changes.upsertedIds.length} messages changed since the '
              'last sync — re-bootstrapping instead of fetching them all',
        );
      }

      return MailDeltaResult(
        upserted: await _fetchHistoryMessages(changes.upsertedIds),
        removedIds: changes.removedIds,
        movedOutIds: changes.movedOutIds,
        deltaLink: cursor,
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        // Gmail's answer for a startHistoryId older than the week or so of
        // history it keeps. Rethrown with the status intact because that is
        // what the poller recognises as "drop the cursor and re-bootstrap".
        throw const ServerException(
          message: 'startHistoryId is no longer valid — history has expired',
          statusCode: 404,
        );
      }
      throw _mapException(e);
    }
  }

  /// The mailbox's current `historyId`, the only way to start a history stream.
  Future<String> _currentHistoryId() async {
    final historyId = (await _profile())['historyId']?.toString();
    if (historyId == null || historyId.isEmpty) {
      // Without a cursor there is no incremental sync at all: there is nothing
      // to continue from, so the poller is told to bootstrap again rather than
      // count this towards a streak against a token it never got.
      throw const DeltaResyncRequiredException(
          message: 'Gmail profile carried no historyId');
    }
    return historyId;
  }

  /// Re-fetches the messages a history walk named, and parses them all in one
  /// isolate call.
  ///
  /// A history record carries only ids and labels, so a row the folder can show
  /// has to be fetched. A fetch that fails yields null and is skipped rather
  /// than failing the sync: the usual cause is a message deleted between the
  /// history page and now, and that deletion carries a higher historyId than
  /// the cursor being stored, so the next poll reports it properly.
  Future<List<EmailModel>> _fetchHistoryMessages(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final rawBodies = await _fetchInChunks(
        ids, _historyFetchConcurrency, _fetchMessageMetadataRaw);
    // One compute() for the whole change set rather than one per message: each
    // call spawns an isolate, so per-message would cost more than the parse.
    return compute(parseGmailMetadataMessages, rawBodies);
  }

  // ─── Mail rules (filters) ────────────────────────────────────────────────

  static const _filtersPath = '/users/me/settings/filters';

  @override
  MailRuleCapabilities get mailRuleCapabilities => MailRuleCapabilities.gmail;

  @override
  Future<List<MailRule>> getMailRules() async {
    try {
      final response = await _dio.get<Map<String, dynamic>>(_filtersPath);
      // A mailbox with no filters answers `{}`, not an empty list.
      final filters = response.data?['filter'] as List? ?? const [];
      return [
        for (var i = 0; i < filters.length; i++)
          GmailFilterCodec.decode(
            filters[i] as Map<String, dynamic>,
            sequence: i,
          ),
      ];
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<void> createMailRule(MailRule rule) async {
    try {
      await _dio.post<Map<String, dynamic>>(
        _filtersPath,
        data: GmailFilterCodec.encode(rule),
      );
    } on DioException catch (e) {
      if (_isDuplicateFilter(e)) {
        throw const ServerException(
          message: 'A filter with exactly these settings already exists.',
          statusCode: 400,
        );
      }
      throw _mapException(e);
    }
  }

  /// Gmail has no filter update — `settings.filters` is create, get, list and
  /// delete. So the edited filter is created first and the old one deleted
  /// after: a create that fails leaves the original in place rather than
  /// losing the rule, at the cost of a moment where both exist.
  @override
  Future<void> updateMailRule(MailRule rule) async {
    try {
      try {
        await _dio.post<Map<String, dynamic>>(
          _filtersPath,
          data: GmailFilterCodec.encode(rule),
        );
      } on DioException catch (e) {
        // The old filter is still there, so an edit that lands back on its
        // exact settings collides with it. Nothing needs to change then.
        if (_isDuplicateFilter(e)) return;
        rethrow;
      }
      await _dio.delete<void>('$_filtersPath/${rule.id}');
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<void> deleteMailRule(String id) async {
    try {
      await _dio.delete<void>('$_filtersPath/$id');
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<void> setMailRuleEnabled(String id, bool enabled) =>
      throw UnsupportedError('Gmail filters cannot be switched off');

  @override
  Future<void> reorderMailRules(Map<String, int> sequences) =>
      throw UnsupportedError('Gmail filters have no order');

  /// At most this many `messages.list` pages (500 ids, 5 units each) per run.
  /// The search is bounded by the oldest loaded row, so a hit on this is a
  /// folder far larger than the list holds; failing beats a silent truncation.
  static const _maxRuleSearchPages = 10;

  @override
  Future<Set<String>> searchMailRuleMatches(
    MailRule rule, {
    required String folderId,
    required DateTime since,
  }) async {
    // `after:` takes a date (epoch seconds returned nothing when checked) in
    // the mailbox's own time zone, so start two days early; the caller only
    // ever acts on rows it holds.
    final day = since.subtract(const Duration(days: 2));
    final after =
        '${day.year}/${day.month.toString().padLeft(2, '0')}/'
        '${day.day.toString().padLeft(2, '0')}';
    // A filter with no criteria (only `excludeChats`, say) is an empty
    // search, which with `after:` alone would match every row in the folder.
    final criteria = GmailFilterCodec.searchQuery(rule);
    if (criteria.trim().isEmpty) {
      throw const ServerException(message: 'This filter has nothing to match.');
    }
    final q = '$criteria after:$after';
    final ids = <String>{};
    String? pageToken;
    try {
      for (var page = 0; page < _maxRuleSearchPages; page++) {
        final response = await _dio.get<Map<String, dynamic>>(
          '/users/me/messages',
          queryParameters: {
            'q': q,
            'labelIds': folderId,
            'maxResults': 500,
            'pageToken': ?pageToken,
          },
        );
        for (final m in response.data?['messages'] as List? ?? const []) {
          ids.add((m as Map<String, dynamic>)['id'] as String);
        }
        pageToken = response.data?['nextPageToken'] as String?;
        if (pageToken == null) return ids;
      }
    } on DioException catch (e) {
      throw _mapException(e);
    }
    throw const ServerException(
      message: 'Too many messages match to run this filter here.',
    );
  }

  /// Google answers a filter identical to an existing one with a 400 whose
  /// message is "Filter already exists".
  bool _isDuplicateFilter(DioException e) =>
      e.response?.statusCode == 400 &&
      (_extractGoogleErrorMessage(e) ?? '').toLowerCase().contains(
        'already exists',
      );

  // ─── Out of office (the vacation responder) ─────────────────────────────

  static const _vacationPath = '/users/me/settings/vacation';

  @override
  Future<OutOfOfficeSettings> getOutOfOffice() async {
    try {
      final response =
          await _dio.get<Map<String, dynamic>>(_vacationPath);
      return parseVacationSettings(response.data ?? const {});
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  @override
  Future<void> setOutOfOffice(OutOfOfficeSettings settings) async {
    try {
      // Read-modify-write. `updateVacation` is a PUT, so every field left out
      // is a field *cleared*: writing only the body and the dates would wipe
      // the reply subject and both restrict-to flags. Those are not ours to
      // throw away — see OutOfOfficeSettings.repliesRestricted.
      final current = (await _dio.get<Map<String, dynamic>>(_vacationPath))
              .data ??
          const <String, dynamic>{};

      final body = <String, dynamic>{
        ...current,
        'enableAutoReply': settings.enabled,
        'responseBodyHtml': settings.messageHtml,
        // Gmail sends whichever half the recipient can render, so the plain
        // alternative has to be kept in step rather than left on the last
        // message's text.
        'responseBodyPlainText': stripVacationHtml(settings.messageHtml),
        // Both flags are written from the one choice, never merged with what
        // is already there: a user who picks a labelled option has to get
        // exactly that option, and leaving the other flag where it was lands
        // them somewhere they never chose by a rule they cannot see.
        'restrictToDomain':
            settings.audience == OutOfOfficeAudience.organisationOnly,
        'restrictToContacts':
            settings.audience == OutOfOfficeAudience.contacts,
      };

      // Epoch **milliseconds**, and Google serialises int64 as a JSON string.
      // Sending a number works, but matching what the API returns keeps the
      // round trip symmetric.
      if (settings.start != null) {
        body['startTime'] = '${settings.start!.millisecondsSinceEpoch}';
      }
      if (settings.end != null) {
        body['endTime'] = '${settings.end!.millisecondsSinceEpoch}';
      }

      await _dio.put<Map<String, dynamic>>(_vacationPath, data: body);
    } on DioException catch (e) {
      throw _mapException(e);
    }
  }

  /// Visible for testing: the epoch-millisecond conversion is the half of this
  /// most likely to be wrong, and it cannot be seen from the outside.
  @visibleForTesting
  static OutOfOfficeSettings parseVacationSettings(Map<String, dynamic> data) {
    final html = data['responseBodyHtml'] as String? ?? '';
    final plain = data['responseBodyPlainText'] as String? ?? '';
    return OutOfOfficeSettings(
      enabled: data['enableAutoReply'] as bool? ?? false,
      start: _epochMillis(data['startTime']),
      end: _epochMillis(data['endTime']),
      // A responder configured from Gmail's own UI carries both; one written
      // as plain text only still has to show something in an HTML editor.
      messageHtml: html.isNotEmpty ? html : _plainToVacationHtml(plain),
      audience: _audienceFromVacation(data),
      // Gmail has one body, in two renderings — there is no internal/external
      // split to offer, and the screen does not show the option for it.
      useSeparateExternalMessage: false,
    );
  }

  /// Gmail composes the audience out of two independent booleans; this screen
  /// offers one three-way choice.
  ///
  /// A mailbox with *both* set (Workspace only, and only reachable from
  /// Gmail's own UI) replies to people who are in the domain **and** in the
  /// contacts. It reads back as the narrower-sounding of the two, which stays
  /// true of it; saving then widens it to the whole domain, because a labelled
  /// option has to mean exactly what it says once chosen.
  static OutOfOfficeAudience _audienceFromVacation(Map<String, dynamic> data) {
    if (data['restrictToDomain'] as bool? ?? false) {
      return OutOfOfficeAudience.organisationOnly;
    }
    if (data['restrictToContacts'] as bool? ?? false) {
      return OutOfOfficeAudience.contacts;
    }
    return OutOfOfficeAudience.everyone;
  }

  /// Gmail reports int64 fields as JSON strings; a client that happened to
  /// write numbers gets them back as numbers. Accept either.
  static DateTime? _epochMillis(Object? raw) {
    final ms = switch (raw) {
      final int v => v,
      final num v => v.toInt(),
      final String v => int.tryParse(v.trim()),
      _ => null,
    };
    // 0 is Gmail's "no bound", not 1 January 1970.
    if (ms == null || ms <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// A plain-text alternative for [html]. Deliberately a local copy of the
  /// compose editor's stripper rather than a call into it: this is the data
  /// layer, and `ComposeBodyBuilder` lives in presentation.
  @visibleForTesting
  static String stripVacationHtml(String html) => html
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</(p|div)>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();

  static String _plainToVacationHtml(String text) {
    if (text.isEmpty) return '';
    const escape = HtmlEscape();
    return text
        .split('\n')
        .map((line) {
          final escaped = escape.convert(line);
          return escaped.isEmpty ? '<div><br></div>' : '<div>$escaped</div>';
        })
        .join();
  }

  Exception _mapException(DioException e) {
    // AuthInterceptor.onRequest can throw AuthException directly (e.g. no
    // stored token, or a failed proactive refresh) before any HTTP request
    // is sent. Dio wraps that throw in a DioException with no response, so
    // it must be unwrapped here or it falls through to a generic
    // ServerException and the UI never learns re-authentication is needed.
    if (e.error is AuthException) return e.error as AuthException;
    // The same unwrap for a proactive refresh that never reached the token
    // endpoint: offline is neither a credential problem nor a server error, and
    // falling through would replace it with Dio's own boilerplate message.
    if (e.error is NetworkException) return e.error as NetworkException;

    final statusCode = e.response?.statusCode;
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout) {
      return NetworkException(message: e.message ?? 'Network error');
    }
    if (statusCode == 401) {
      return const AuthException(message: 'Authentication required');
    }
    // Deliberately not e.message: for a bad HTTP response Dio's message is its
    // own boilerplate ("...validateStatus was configured to throw... Read more
    // about status codes at https://developer.mozilla.org/..."), which is what
    // a failed send used to put in front of the user in place of Google's
    // reason ("Invalid To header", "Message too large"...).
    final msg = _extractGoogleErrorMessage(e) ??
        (statusCode != null ? 'Server error ($statusCode)' : e.message) ??
        'Unknown server error';
    return ServerException(message: msg, statusCode: statusCode);
  }

  /// Google's own explanation from an error body of the shape
  /// `{"error": {"code": 400, "message": "..."}}`. The message-fetch requests
  /// ask for `ResponseType.plain`, so their error bodies arrive as an undecoded
  /// String rather than a Map; both are handled.
  static String? _extractGoogleErrorMessage(DioException e) {
    try {
      var data = e.response?.data;
      if (data is String) {
        if (data.isEmpty) return null;
        data = jsonDecode(data);
      }
      if (data is Map) {
        final error = data['error'];
        if (error is Map) {
          final message = error['message'];
          if (message is String && message.isNotEmpty) return message;
        }
      }
    } catch (_) {}
    return null;
  }
}

/// Inputs for [_buildDraftRawBase64]. Kept as plain, isolate-transferable
/// data (no [MessageBuilder]/[MimeMessage] instances) since [compute] runs
/// the builder on a background isolate.
class _DraftMimeParams {
  const _DraftMimeParams({
    required this.fromAddress,
    this.fromDisplayName = '',
    required this.toAddresses,
    required this.ccAddresses,
    required this.bccAddresses,
    required this.subject,
    required this.body,
    required this.isHtml,
    required this.attachments,
  });

  final String fromAddress;
  final String fromDisplayName;
  final List<String> toAddresses;
  final List<String> ccAddresses;
  final List<String> bccAddresses;
  final String subject;
  final String body;
  final bool isHtml;
  final List<LocalAttachment> attachments;
}

/// Builds, renders and base64url-encodes a draft MIME message off the main
/// isolate.
///
/// Encoding a large HTML body (a long quoted reply can be hundreds of KB)
/// via [MessageBuilder.buildMimeMessage], [MimeMessage.renderMessage] and
/// then base64 is synchronous CPU work; running it on the main isolate
/// froze the compose UI every time the draft autosave timer fired.
/// [compute] moves it to a worker isolate so only the network request
/// touches the main isolate.
String _buildDraftRawBase64(_DraftMimeParams p) {
  final builder = MessageBuilder()
    ..from = p.fromAddress.isEmpty
        ? null
        : [
            MailAddress(
                p.fromDisplayName.isEmpty ? null : p.fromDisplayName,
                p.fromAddress)
          ]
    ..to = p.toAddresses.map(parseMailAddress).toList()
    ..cc = p.ccAddresses.map(parseMailAddress).toList()
    ..bcc = p.bccAddresses.map(parseMailAddress).toList()
    ..subject = p.subject;
  if (p.isHtml) {
    builder.addTextHtml(p.body);
  } else {
    builder.addTextPlain(p.body);
  }
  for (final att in p.attachments) {
    if (att.isInline && att.contentId != null) {
      final part = builder.addBinary(
        att.bytes,
        MediaType.fromText(att.mimeType),
        filename: att.name,
        disposition: ContentDispositionHeader.from(ContentDisposition.inline),
      );
      part.setHeader('Content-Id', '<${att.contentId}>');
    } else {
      builder.addBinary(
        att.bytes,
        MediaType.fromText(att.mimeType),
        filename: att.name,
      );
    }
  }
  final mime = builder.buildMimeMessage();
  return base64Url.encode(utf8.encode(mime.renderMessage())).replaceAll('=', '');
}
