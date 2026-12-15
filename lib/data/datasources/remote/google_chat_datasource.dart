import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import '../../../core/error/exceptions.dart';
import '../../../domain/entities/chat.dart';
import '../../../domain/entities/chat_video.dart';
import '../../../domain/entities/chat_mentions.dart';
import 'chat_remote_datasource.dart';
import 'chat_images.dart';
import 'chat_message_preview.dart';
import 'chat_videos.dart';

/// Google Chat (`chat.googleapis.com/v1`) as the signed-in Workspace user.
///
/// Spaces map onto chats: `DIRECT_MESSAGE` is a one-on-one, `GROUP_CHAT` a
/// group, a named `SPACE` its own kind — threaded when its
/// `spaceThreadingState` says so, which is when posts and replies apply.
/// Google has no message search a user can call (`spaces.search` is for
/// administrators), so [searchesOnServer] is false. See `docs/claude/chat.md`.
class GoogleChatDatasource implements ChatRemoteDatasource {
  GoogleChatDatasource({required this._dio, required this.ownEmail});

  final Dio _dio;
  final String ownEmail;

  /// Names of direct messages and unnamed group chats, by space — a space's
  /// members do not change its title often enough to ask on every listing.
  static final _titles = <String, String>{};

  /// The signed-in user's `users/{id}`, by address: what tells "me" apart
  /// from the other person in a direct message's members.
  static final _ownIds = <String, String>{};

  /// How many direct messages and group chats get their members looked up
  /// per listing — the most recent ones; the rest keep a placeholder title
  /// until they are among them.
  static const _titledPerListing = 60;

  @override
  bool get searchesOnServer => false;

  @override
  bool get findsOneOnOneDirectly => true;

  @override
  Future<List<ChatConversation>> listChats() async {
    final raw = <Map<String, dynamic>>[];
    String? token;
    for (var page = 0; page < 3; page++) {
      final data = await _get('/spaces', query: {
        'pageSize': 1000,
        'pageToken': ?token,
      });
      raw.addAll(_list(data['spaces']));
      token = data['nextPageToken'] as String?;
      if (token == null || token.isEmpty) break;
    }
    raw.sort((a, b) => (b['lastActiveTime'] as String? ?? '')
        .compareTo(a['lastActiveTime'] as String? ?? ''));

    final untitled = raw
        .where((s) =>
            (s['spaceType'] == 'DIRECT_MESSAGE' ||
                (s['displayName'] as String? ?? '').isEmpty) &&
            !_titles.containsKey(s['name']))
        .take(_titledPerListing)
        .toList();
    if (untitled.isNotEmpty) {
      final own = await _ownUserId(untitled.first['name'] as String);
      for (var i = 0; i < untitled.length; i += 4) {
        await Future.wait(untitled.skip(i).take(4).map((s) async {
          try {
            _titles[s['name'] as String] =
                await _titleFromMembers(s['name'] as String, own);
          } on ServerException {
            // Untitled is better than no list.
          }
        }));
      }
    }
    return [for (final s in raw) ?_parseSpace(s)];
  }

  /// Whether each space was unread when it was last asked, by
  /// `ownEmail|space`, with the `lastActiveTime` it was asked at — a poll
  /// asks Google again only about a space something has happened in. `read`
  /// is the user's `lastReadTime` then, for [ChatConversation.readUpTo].
  /// `preview` is the newest message's text when it was read (an unread
  /// space's), for the notice and the pane's unread row.
  static final _readStates = <String,
      ({String active, bool unread, DateTime? read, String? preview})>{};

  /// How many of the most recently active spaces the unread poll checks.
  static const _unreadChecked = 20;

  @visibleForTesting
  static void forgetIdentities() {
    _readStates.clear();
    _ownIds.clear();
  }

  /// The most recent spaces with their unread state. Google's `spaces.list`
  /// carries no read state, so a space that moved since the last poll costs
  /// its `spaceReadState` and, when that is behind, its newest message — to
  /// tell someone else's message from the user's own. A quiet poll is the one
  /// listing.
  @override
  Future<List<ChatConversation>> listRecentChats() async {
    final data = await _get('/spaces', query: {'pageSize': 1000});
    final raw = _list(data['spaces'])
      ..sort((a, b) => (b['lastActiveTime'] as String? ?? '')
          .compareTo(a['lastActiveTime'] as String? ?? ''));
    final recent = raw
        .where((s) => s['name'] is String && s['lastActiveTime'] is String)
        .take(_unreadChecked)
        .toList();
    if (recent.isEmpty) return const [];
    final own = await _ownUserId(recent.first['name'] as String);
    if (own == null) return const [];

    final unread =
        <String, ({bool unread, DateTime? read, String? preview})>{};
    for (var i = 0; i < recent.length; i += 4) {
      await Future.wait(recent.skip(i).take(4).map((s) async {
        final name = s['name'] as String;
        final active = s['lastActiveTime'] as String;
        final key = '${ownEmail.toLowerCase()}|$name';
        final known = _readStates[key];
        if (known != null && known.active == active) {
          unread[name] = (
            unread: known.unread,
            read: known.read,
            preview: known.preview,
          );
          return;
        }
        try {
          final value = await _isUnread(name, active, own,
              direct: s['spaceType'] == 'DIRECT_MESSAGE');
          _readStates[key] = (
            active: active,
            unread: value.unread,
            read: value.read,
            preview: value.preview,
          );
          unread[name] = value;
        } on ServerException {
          // One space that cannot be asked leaves the rest counted.
        }
      }));
    }
    return [
      for (final s in recent)
        if (_parseSpace(s) case final c?)
          c.copyWith(
              unread: unread[c.id]?.unread ?? false,
              readUpTo: unread[c.id]?.read,
              lastMessagePreview: unread[c.id]?.preview),
    ];
  }

  /// A direct message has no name of its own; when its newest message is
  /// the other person's, that names it ([direct]).
  Future<({bool unread, DateTime? read, String? preview})> _isUnread(
      String space, String active, String own,
      {bool direct = false}) async {
    final state = await _get('/users/me/$space/spaceReadState');
    final read = _date(state['lastReadTime']);
    final last = _date(active);
    if (last == null || (read != null && !last.isAfter(read))) {
      return (unread: false, read: read, preview: null);
    }
    final newest = _list((await _get('/$space/messages', query: {
      'pageSize': 1,
      'orderBy': 'createTime DESC',
    }))['messages']);
    final sender = newest.firstOrNull?['sender'];
    final from = sender is Map ? sender['name'] as String? : null;
    final senderName =
        sender is Map ? (sender['displayName'] as String?)?.trim() : null;
    if (direct &&
        from != null &&
        from != own &&
        senderName != null &&
        senderName.isNotEmpty) {
      _titles.putIfAbsent(space, () => senderName);
    }
    final text = newest.isEmpty
        ? ''
        : chatMessagePreview(_parseMessage(newest.first));
    return (
      unread: from != null && from != own,
      read: read,
      preview: text.isEmpty ? null : text,
    );
  }

  /// Google coerces a later time to the newest message's, so "now" marks
  /// every top-level message read (a thread's replies keep their own state).
  @override
  Future<void> markRead(ChatConversation chat) async {
    await _patch(
      '/users/me/${chat.id}/spaceReadState',
      {'lastReadTime': DateTime.now().toUtc().toIso8601String()},
      query: {'updateMask': 'lastReadTime'},
    );
    final key = '${ownEmail.toLowerCase()}|${chat.id}';
    final known = _readStates[key];
    if (known != null) {
      _readStates[key] = (
        active: known.active,
        unread: false,
        read: DateTime.now(),
        preview: known.preview,
      );
    }
  }

  @override
  Future<String?> ownUserId(ChatConversation? conversation) async =>
      _ownIds[ownEmail.toLowerCase()] ??
      (conversation == null || conversation.id.isEmpty
          ? null
          : await _ownUserId(conversation.id));

  @override
  Future<List<ChatConversation>> listChannels() async => const [];

  /// `spaces.list` carries a space's `lastActiveTime` but never its newest
  /// message, so the row's preview is that message, read on its own — a
  /// thread reply when one is newest (`messages.list` lists replies too).
  /// The listed activity stands when it is later (the newest was deleted).
  @override
  Future<ChatConversation> channelActivity(ChatConversation channel) async {
    final newest = _list((await _get('/${channel.id}/messages', query: {
      'pageSize': 1,
      'orderBy': 'createTime DESC',
    }))['messages']);
    if (newest.isEmpty) return channel;
    final m = _parseMessage(newest.first);
    final preview = chatMessagePreview(m);
    final listed = channel.lastActivity;
    return channel.copyWith(
      lastActivity:
          listed != null && listed.isAfter(m.createdAt) ? listed : m.createdAt,
      // Empty rather than null: copyWith would keep the old preview.
      lastMessagePreview: preview,
    );
  }

  @override
  Future<ChatConversation?> findOneOnOne(String email) async {
    try {
      final data = await _get('/spaces:findDirectMessage',
          query: {'name': 'users/$email'});
      final space = _parseSpace(data);
      return space == null
          ? null
          : ChatConversation(
              id: space.id,
              kind: ChatKind.oneOnOne,
              title: _titles[space.id] ?? email,
              lastActivity: space.lastActivity,
            );
    } on ServerException catch (e) {
      // Google's answer for "there is no direct message with them yet".
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// A threaded space's page is posts and replies together, newest first, so
  /// one busy thread can fill it with replies alone. Pages are read on until
  /// there are this many posts (or [_maxThreadedPages] pages) — an empty
  /// history with older posts behind it would read as an empty space.
  static const _minPosts = 10;
  static const _maxThreadedPages = 4;

  @override
  Future<ChatMessagePage> messages(
    ChatConversation conversation, {
    String? cursor,
  }) async {
    final rawMessages = <Map<String, dynamic>>[];
    String? next = cursor;
    for (var page = 0; page < _maxThreadedPages; page++) {
      final data = await _get('/${conversation.id}/messages', query: {
        'pageSize': 50,
        // Google's reference: ordering is `ASC`/`DESC` on createTime, whose
        // default it writes as "createTime ASC".
        'orderBy': 'createTime DESC',
        'showDeleted': true,
        'pageToken': ?next,
      });
      rawMessages.addAll(_list(data['messages']));
      final token = data['nextPageToken'] as String?;
      next = token == null || token.isEmpty ? null : token;
      if (next == null || !conversation.hasThreads) break;
      final posts =
          rawMessages.where((m) => m['threadReply'] != true).length;
      if (posts >= _minPosts) break;
    }
    final all = rawMessages.map(_parseMessage).toList();

    final List<ChatMessage> messages;
    if (!conversation.hasThreads) {
      messages = all;
    } else {
      // A threaded space lists posts and replies together: the replies on
      // this page are attached to their post, the posts are the history.
      final replies = <String, List<ChatMessage>>{};
      final rawById = {for (final m in rawMessages) m['name'] as String?: m};
      for (final m in all) {
        if (rawById[m.id]?['threadReply'] == true && m.threadId != null) {
          replies.putIfAbsent(m.threadId!, () => []).add(m);
        }
      }
      messages = [
        for (final m in all)
          if (rawById[m.id]?['threadReply'] != true)
            _withReplies(m, [...?replies[m.threadId]]
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt))),
      ];
    }
    messages.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return ChatMessagePage(messages: messages, nextLink: next);
  }

  /// Messages created since [since] (`filter=createTime > …`). Edits and
  /// reactions do not show, so the repository still reads a full page now
  /// and then. A threaded space lists replies as messages of their own,
  /// which belong under posts this cannot see: null, a full page.
  @override
  Future<ChatMessageDelta?> messagesSince(
      ChatConversation conversation, DateTime since) async {
    if (conversation.hasThreads) return null;
    final data = await _get('/${conversation.id}/messages', query: {
      'pageSize': 50,
      'orderBy': 'createTime DESC',
      'filter': 'createTime > "${since.toUtc().toIso8601String()}"',
    });
    // A full page may have more behind it: not a delta to trust.
    final token = data['nextPageToken'] as String?;
    if (token != null && token.isNotEmpty) return null;
    final messages = _list(data['messages']).map(_parseMessage).toList();
    return ChatMessageDelta(
      messages: messages,
      watermark: messages
          .map((m) => m.createdAt)
          .fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a),
    );
  }

  @override
  bool canThread(ChatConversation conversation) => conversation.hasThreads;

  @override
  Future<List<ChatMessage>> replies(
    ChatConversation conversation,
    ChatMessage post,
  ) async {
    final thread = post.threadId;
    if (thread == null) return const [];
    final data = await _get('/${conversation.id}/messages', query: {
      'pageSize': 1000,
      'orderBy': 'createTime ASC',
      // Unquoted, as in Google's own example; only timestamps are quoted.
      'filter': 'thread.name = $thread',
    });
    return [
      for (final m in _list(data['messages']))
        if (m['name'] != post.id) _parseMessage(m),
    ];
  }

  @override
  Future<ChatMessage> send(
    ChatConversation conversation,
    String text, {
    ChatMessage? replyTo,
    ChatOutgoingFile? file,
    List<ChatMember> mentions = const [],
  }) async {
    final thread = replyTo?.threadId;
    final ref = file == null ? null : await _upload(conversation, file);
    final data = await _post(
      '/${conversation.id}/messages',
      {
        if (text.isNotEmpty) 'text': mentionText(text, mentions),
        if (thread != null) 'thread': {'name': thread},
        if (ref != null)
          'attachment': [
            {'attachmentDataRef': ref},
          ],
      },
      query: {
        if (thread != null)
          'messageReplyOption': 'REPLY_MESSAGE_FALLBACK_TO_NEW_THREAD',
      },
    );
    return _parseMessage(data);
  }

  /// [text] with each of [mentions] as Chat's `<users/{id}>`, which Google
  /// turns into the mention (and its `USER_MENTION` annotation). The rest is
  /// sent as typed, as always.
  @visibleForTesting
  static String mentionText(String text, List<ChatMember> mentions) => [
        for (final part in splitMentions(text, mentions))
          switch (part) {
            ChatTextRun(:final text) => text,
            ChatMentionRun(:final member) => '<${member.userId}>',
          },
      ].join();

  /// The space's human members (`chat.memberships.readonly`), as
  /// `users/{id}`. With user auth a membership may carry no `displayName`
  /// (what [_titleFromMembers] falls over on), so those are named from the
  /// People directory — the `directory.readonly` [photo] already reads —
  /// and anyone still nameless is left out.
  @override
  Future<List<ChatMember>> mentionable(ChatConversation conversation) async {
    final members = <String, String>{};
    String? token;
    for (var page = 0; page < 5; page++) {
      final data = await _get('/${conversation.id}/members', query: {
        'pageSize': 200,
        'pageToken': ?token,
      });
      for (final m in _list(data['memberships'])) {
        final member = m['member'];
        if (member is! Map || member['type'] != 'HUMAN') continue;
        final id = member['name'] as String?;
        if (id == null || !id.startsWith('users/')) continue;
        members[id] = (member['displayName'] as String? ?? '').trim();
      }
      token = data['nextPageToken'] as String?;
      if (token == null || token.isEmpty) break;
    }
    final unnamed = [
      for (final e in members.entries)
        if (e.value.isEmpty) e.key,
    ];
    for (var i = 0; i < unnamed.length && i < 200; i += 50) {
      try {
        final r = await _dio.get<Map<String, dynamic>>(
          'https://people.googleapis.com/v1/people:batchGet',
          queryParameters: {
            'resourceNames': [
              for (final id in unnamed.skip(i).take(50))
                'people/${id.substring(6)}',
            ],
            'personFields': 'names',
          },
        );
        for (final res in _list(r.data?['responses'])) {
          final person = res['person'];
          final name = res['requestedResourceName'] as String? ??
              (person is Map ? person['resourceName'] as String? : null);
          if (name == null || person is! Map) continue;
          final names = person['names'];
          final display = names is List && names.isNotEmpty
              ? ((names.first as Map)['displayName'] as String? ?? '').trim()
              : '';
          if (display.isNotEmpty) {
            members['users/${name.replaceFirst('people/', '')}'] = display;
          }
        }
      } catch (_) {
        break; // Names are a nicety; the senders still come.
      }
    }
    return [
      for (final e in members.entries)
        if (e.value.isNotEmpty) ChatMember(displayName: e.value, userId: e.key),
    ];
  }

  /// `media.upload` takes the `chat.messages` NightMail already holds.
  @override
  bool canSendImage(ChatConversation conversation) => true;

  /// `media.upload` takes any file up to 200 MB.
  @override
  bool canSendAnyFile(ChatConversation conversation) => true;

  /// Uploads [file] into [conversation] (`media.upload`, one multipart
  /// request: the file name, then the bytes) and returns the
  /// `attachmentDataRef` a message attaches it by. A whole URL: the upload
  /// lives under `/upload/v1`, beside the client's `/v1` base.
  Future<Map<String, dynamic>> _upload(
    ChatConversation conversation,
    ChatOutgoingFile file,
  ) async {
    final base = Uri.parse(_dio.options.baseUrl);
    final url = base.replace(
        path: '/upload${base.path}/${conversation.id}/attachments:upload');
    final boundary = 'nightmail-${DateTime.now().microsecondsSinceEpoch}';
    final body = BytesBuilder(copy: false)
      ..add(utf8.encode('--$boundary\r\n'
          'Content-Type: application/json; charset=UTF-8\r\n\r\n'
          '${jsonEncode({'filename': file.name})}\r\n'
          '--$boundary\r\n'
          'Content-Type: ${file.mimeType}\r\n\r\n'))
      ..add(file.bytes)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));
    final bytes = body.takeBytes();
    try {
      final r = await _dio.post<Map<String, dynamic>>(
        url.toString(),
        // Bytes, not a stream: a 401 retry sends the request again.
        data: bytes,
        queryParameters: {'uploadType': 'multipart'},
        options: Options(
          headers: {
            Headers.contentTypeHeader: 'multipart/related; boundary=$boundary',
            Headers.contentLengthHeader: bytes.length,
          },
          // Dio's clock starts at `close()`, while the rest of a dropped
          // file (up to 100 MB) may still be going out.
          receiveTimeout: const Duration(minutes: 10),
        ),
      );
      final ref = r.data?['attachmentDataRef'];
      if (ref is! Map<String, dynamic>) {
        throw const ServerException(
            message: 'Google Chat did not accept the file.');
      }
      return ref;
    } on DioException catch (e) {
      throw _map(e);
    }
  }

  @override
  bool canEdit(ChatConversation conversation) => true;

  /// `spaces.patch` wants `chat.spaces`, which `GmailAuthService.chatScopes`
  /// leaves out on purpose (`chat.spaces.create` starts a DM without power
  /// to rename or delete spaces).
  @override
  bool canRename(ChatConversation conversation) => false;

  @override
  Future<ChatConversation> rename(
          ChatConversation conversation, String title) =>
      throw UnsupportedError('Google Chat spaces are not renamed here');

  /// A named space or a group chat, never a DM (its two people). Adding and
  /// removing want `chat.memberships` — sensitive, asked for from the
  /// members dialog (`memberConsent`); the roster reads under the
  /// `chat.memberships.readonly` Chat already holds.
  @override
  bool canManageMembers(ChatConversation conversation) =>
      conversation.kind == ChatKind.space ||
      conversation.kind == ChatKind.group;

  /// The humans [mentionable] names, each under its membership name
  /// (`spaces/{space}/members/{user id}`, what `spaces.members.delete`
  /// takes).
  @override
  Future<ChatRoster> members(ChatConversation conversation) async {
    final own = await ownUserId(conversation);
    return ChatRoster(members: [
      for (final m in await mentionable(conversation))
        ChatMembership(
          id: '${conversation.id}/members/${m.userId!.substring(6)}',
          member: m,
          isYou: m.userId == own,
        ),
    ]);
  }

  /// `spaces.members.create` with `users/{email}` — Google takes an address
  /// in place of the user id.
  /// Google decides what a new member sees.
  @override
  bool canChooseMemberHistory(ChatConversation conversation) => false;

  @override
  Future<ChatMembership> addMember(ChatConversation conversation, String email,
      {bool shareHistory = false}) async {
    final address = email.trim().toLowerCase();
    final data = await _post('/${conversation.id}/members', {
      'member': {'name': 'users/$address', 'type': 'HUMAN'},
    });
    final member = data['member'];
    final name = member is Map ? member['name'] as String? : null;
    final display = member is Map ? member['displayName'] as String? : null;
    return ChatMembership(
      id: data['name'] as String? ?? '${conversation.id}/members/$address',
      member: ChatMember(
        displayName:
            display != null && display.trim().isNotEmpty ? display : address,
        userId: name,
        email: address,
      ),
    );
  }

  @override
  Future<void> removeMember(
          ChatConversation conversation, ChatMembership membership) =>
      _delete('/${membership.id}');

  /// `spaces.members.delete` of the user's own membership, under the same
  /// `chat.memberships` as removing anyone.
  @override
  Future<void> leave(ChatConversation conversation, ChatMembership you) =>
      removeMember(conversation, you);

  /// `messages.patch` of the text alone; pictures and the thread stay.
  @override
  Future<ChatMessage> edit(
    ChatConversation conversation,
    ChatMessage message,
    String text,
  ) async {
    final data = await _patch(
      '/${message.id}',
      {'text': text},
      query: {'updateMask': 'text'},
    );
    final echoed = data['name'] is String ? _parseMessage(data) : null;
    return message.withEdit(
      bodyHtml: echoed?.bodyHtml ?? chatTextToHtml(text),
      editableText: text,
      editedAt: echoed?.editedAt ?? DateTime.now(),
    );
  }

  /// `messages.delete` under `chat.messages`, which lets the user delete
  /// their own.
  @override
  bool canDelete(ChatConversation conversation) => true;

  @override
  Future<void> delete(ChatConversation conversation, ChatMessage message) =>
      _delete('/${message.id}');

  /// `reactions.create`, under the `chat.messages` NightMail already holds.
  @override
  bool canReact(ChatConversation conversation) => true;

  /// A repeat is taken to answer 409 (`ALREADY_EXISTS`): the reaction is
  /// there, just not a new one — the summaries Google lists name no one, so
  /// the server is the only one who can tell. Google does not document the
  /// repeat; should it answer 200 instead, the count shows one high until
  /// the next read of the page.
  @override
  Future<bool> react(
    ChatConversation conversation,
    ChatMessage message,
    String emoji,
  ) async {
    try {
      await _post('/${message.id}/reactions', {
        'emoji': {'unicode': emoji},
      });
      return true;
    } on ServerException catch (e) {
      if (e.statusCode == 409) return false;
      rethrow;
    }
  }

  /// Google deletes a reaction by its name, which only a listing gives: the
  /// user's own [emoji] reactions on [message] (`reactions.list` filtered by
  /// emoji and user, under `chat.messages`), each deleted.
  @override
  Future<bool> unreact(
    ChatConversation conversation,
    ChatMessage message,
    String emoji,
  ) async {
    final own = await ownUserId(conversation);
    if (own == null) {
      throw const ServerException(
          message: 'Google Chat did not say who you are in this space.');
    }
    final data = await _get('/${message.id}/reactions', query: {
      'filter': 'emoji.unicode = "$emoji" AND user.name = "$own"',
    });
    final names = [
      for (final r in _list(data['reactions']))
        if (r['name'] is String) r['name'] as String,
    ];
    for (final name in names) {
      await _delete('/$name');
    }
    return names.isNotEmpty;
  }

  /// The summaries a message carries say only how many: `reactions.list`
  /// filtered by emoji (`chat.messages`), at most 1,000 people.
  @override
  Future<List<String>?> reactors(
    ChatConversation conversation,
    ChatMessage message,
    String emoji,
  ) async {
    final ids = <String>{};
    String? token;
    for (var page = 0; page < 5; page++) {
      final data = await _get('/${message.id}/reactions', query: {
        'filter': 'emoji.unicode = "$emoji"',
        'pageSize': 200,
        'pageToken': ?token,
      });
      for (final r in _list(data['reactions'])) {
        final user = r['user'];
        if (user is Map && user['name'] is String) {
          ids.add(user['name'] as String);
        }
      }
      token = data['nextPageToken'] as String?;
      if (token == null || token.isEmpty) break;
    }
    return ids.toList();
  }

  /// `spaces.setup` returns the existing direct message when there is one.
  @override
  Future<ChatConversation> createOneOnOne({
    required String ownEmail,
    required String email,
    required String displayName,
  }) async {
    final data = await _post('/spaces:setup', {
      'space': {'spaceType': 'DIRECT_MESSAGE', 'singleUserBotDm': false},
      'memberships': [
        {
          'member': {'name': 'users/$email', 'type': 'HUMAN'},
        },
      ],
    });
    final id = data['name'] as String? ?? '';
    final title = displayName.isNotEmpty ? displayName : email;
    _titles[id] = title;
    return ChatConversation(
      id: id,
      kind: ChatKind.oneOnOne,
      title: title,
      lastActivity: DateTime.now(),
    );
  }

  @override
  Future<Set<String>?> directoryMembers(List<String> emails) async => null;

  @override
  Future<List<ChatSearchHit>> search(String query) =>
      throw UnsupportedError('Google Chat has no user message search');

  // ---- parsing ------------------------------------------------------------

  ChatConversation? _parseSpace(Map<String, dynamic> raw) {
    final id = raw['name'] as String?;
    if (id == null) return null;
    final type = raw['spaceType'] as String? ??
        (raw['singleUserBotDm'] == true ? 'DIRECT_MESSAGE' : 'SPACE');
    final kind = switch (type) {
      'DIRECT_MESSAGE' => ChatKind.oneOnOne,
      'GROUP_CHAT' => ChatKind.group,
      _ => ChatKind.space,
    };
    final named = (raw['displayName'] as String? ?? '').trim();
    final threading = raw['spaceThreadingState'] as String?;
    return ChatConversation(
      id: id,
      kind: kind,
      title: named.isNotEmpty
          ? named
          : _titles[id] ??
              (kind == ChatKind.oneOnOne ? 'Direct message' : 'Group chat'),
      untitled: named.isEmpty && _titles[id] == null,
      lastActivity: _date(raw['lastActiveTime']) ?? _date(raw['createTime']),
      // "Timestamp of the last message in the space": none, no messages.
      noMessages: raw['lastActiveTime'] == null,
      threaded: kind == ChatKind.space &&
          (threading == 'THREADED_MESSAGES' || threading == 'GROUPED_MESSAGES'),
    );
  }

  ChatMessage _parseMessage(Map<String, dynamic> raw) {
    final sender = raw['sender'];
    final thread = raw['thread'];
    return ChatMessage(
      id: raw['name'] as String? ?? '',
      createdAt: _date(raw['createTime']) ?? DateTime.now(),
      senderName:
          (sender is Map ? sender['displayName'] as String? : null) ?? '',
      senderUserId: sender is Map ? sender['name'] as String? : null,
      senderIsApp: sender is Map && sender['type'] == 'BOT',
      bodyHtml: chatTextToHtml(raw['text'] as String? ?? '') +
          _imagesHtml(raw['attachment']) +
          _videosHtml(raw['attachment']) +
          _driveLinksHtml(raw['attachment']) +
          _gifsHtml(raw['attachedGifs']),
      editedAt: _date(raw['lastUpdateTime']),
      isDeleted: raw['deleteTime'] != null,
      threadId: thread is Map ? thread['name'] as String? : null,
      editableText: editableTextOf(raw),
      reactions: [
        for (final r in _list(raw['emojiReactionSummaries']))
          if (r['emoji'] is Map &&
              ((r['emoji'] as Map)['unicode'] as String?)?.isNotEmpty == true)
            ChatReaction(
              emoji: (r['emoji'] as Map)['unicode'] as String,
              count: (r['reactionCount'] as num?)?.toInt() ?? 1,
            ),
      ],
      attachmentNames: [
        for (final a in _list(raw['attachment']))
          if ((a['contentName'] as String?)?.isNotEmpty == true &&
              _mediaRef(a) == null &&
              _mediaRef(a, kind: 'video/') == null &&
              _fileRef(a) == null &&
              _driveId(a) == null)
            a['contentName'] as String,
      ],
      files: [
        for (final a in _list(raw['attachment']))
          if (_fileRef(a) case final String ref)
            ChatFile(
              name: (a['contentName'] as String?)?.isNotEmpty == true
                  ? a['contentName'] as String
                  : 'file',
              src: '$mediaScheme:${Uri.encodeComponent(ref)}',
              mimeType: a['contentType'] as String?,
            ),
      ],
    );
  }

  /// Any other uploaded file (a PDF, a document): its resource name, which
  /// [file] downloads as [image] does. Null for a picture or video (drawn in
  /// the body) and for a Drive file (a link, [_driveLinksHtml]).
  static String? _fileRef(Map<String, dynamic> a) {
    final type = a['contentType'] as String? ?? '';
    if (type.startsWith('image/') || type.startsWith('video/')) return null;
    return _mediaRef(a, kind: '');
  }

  /// A Drive file's id, when it is one Drive could name in a URL.
  static String? _driveId(Map<String, dynamic> a) {
    final ref = a['driveDataRef'];
    final id = ref is Map ? ref['driveFileId'] : null;
    return id is String && RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id)
        ? id
        : null;
  }

  /// Drive attachments, after the text, as links to the file in Drive:
  /// reading its content needs a Drive scope the Chat token does not carry,
  /// and Drive's own page shows (and downloads) it for whoever may see it.
  static String _driveLinksHtml(Object? attachments) {
    final out = StringBuffer();
    for (final a in _list(attachments)) {
      final id = _driveId(a);
      if (id == null) continue;
      final name = (a['contentName'] as String?)?.isNotEmpty == true
          ? a['contentName'] as String
          : 'Drive file';
      final label = name
          .replaceAll('&', '&amp;')
          .replaceAll('<', '&lt;')
          .replaceAll('>', '&gt;');
      out.write('<p><a href="https://drive.google.com/open?id=$id">'
          '$label</a></p>');
    }
    return out.toString();
  }

  /// The scheme of an `<img src>` this datasource writes for an uploaded
  /// picture: the attachment's `attachmentDataRef.resourceName`, which only
  /// `media/{resourceName}?alt=media` downloads, with the user's token.
  static const mediaScheme = 'gchat-media';

  /// An uploaded image attachment's resource name; null for anything else,
  /// including a Drive file (which stays a named attachment).
  static String? _mediaRef(Map<String, dynamic> a, {String kind = 'image/'}) {
    final type = a['contentType'] as String? ?? '';
    final ref = a['attachmentDataRef'];
    if (!type.startsWith(kind) || ref is! Map) return null;
    final name = ref['resourceName'] as String?;
    return name == null || name.isEmpty ? null : name;
  }

  /// Uploaded pictures, after the text, as images the renderer loads through
  /// [image].
  static String _imagesHtml(Object? attachments) {
    final out = StringBuffer();
    for (final a in _list(attachments)) {
      final ref = _mediaRef(a);
      if (ref == null) continue;
      final alt = (a['contentName'] as String? ?? '')
          .replaceAll('&', '&amp;')
          .replaceAll('"', '&quot;')
          .replaceAll('<', '&lt;');
      out.write('<p><img src="$mediaScheme:${Uri.encodeComponent(ref)}" '
          'alt="$alt"></p>');
    }
    return out.toString();
  }

  /// Uploaded videos, after the text, as `<video>` tiles the renderer plays
  /// through [video]. Chat's own thumbnail and page need a browser session,
  /// so there is no poster and nothing to open instead; a Drive video stays
  /// a named attachment.
  static String _videosHtml(Object? attachments) {
    final out = StringBuffer();
    for (final a in _list(attachments)) {
      final ref = _mediaRef(a, kind: 'video/');
      if (ref == null) continue;
      final title = (a['contentName'] as String? ?? '')
          .replaceAll('&', '&amp;')
          .replaceAll('"', '&quot;')
          .replaceAll('<', '&lt;');
      out.write('<p><video src="$mediaScheme:${Uri.encodeComponent(ref)}" '
          'title="$title"></video></p>');
    }
    return out.toString();
  }

  /// GIFs picked in Chat's own GIF search: `attachedGifs`, each a public
  /// URL on Google's image host, fetched with no token.
  static String _gifsHtml(Object? gifs) {
    final out = StringBuffer();
    for (final g in _list(gifs)) {
      final uri = g['uri'];
      if (uri is! String || !uri.startsWith('https://')) continue;
      final src = uri.replaceAll('&', '&amp;').replaceAll('"', '&quot;');
      out.write('<p><img src="$src" alt="GIF"></p>');
    }
    return out.toString();
  }

  static ChatMessage _withReplies(ChatMessage m, List<ChatMessage> replies) =>
      ChatMessage(
        id: m.id,
        createdAt: m.createdAt,
        senderName: m.senderName,
        senderUserId: m.senderUserId,
        bodyHtml: m.bodyHtml,
        editedAt: m.editedAt,
        isDeleted: m.isDeleted,
        reactions: m.reactions,
        attachmentNames: m.attachmentNames,
        files: m.files,
        threadId: m.threadId,
        replies: replies,
      );

  /// The largest file [file] fetches into memory to open or save.
  static const maxFileBytes = 200 * 1024 * 1024;

  /// An uploaded file ([ChatMessage.files]): `gchat-media:{resourceName}`,
  /// from `media/{resourceName}?alt=media` with the token, as [image] does.
  /// Such a file was once only a grey name that could not be opened or
  /// saved. An HTML answer is an error page, not the file.
  @override
  Future<Uint8List?> file(String src) async {
    if (!src.startsWith('$mediaScheme:')) return null;
    final ref = Uri.decodeComponent(src.substring(mediaScheme.length + 1));
    final Response<List<int>> r;
    try {
      // A whole URL, as in [image]: a resource name can hold `//`.
      r = await _dio.get<List<int>>('${_dio.options.baseUrl}/media/$ref',
          queryParameters: {'alt': 'media'},
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(minutes: 2),
            headers: {'Accept': '*/*'},
          ));
    } on DioException catch (e) {
      debugPrint('[GoogleChat] file ${e.response?.statusCode ?? e.type.name}');
      final mapped = _map(e);
      if (mapped is AuthException || mapped is NetworkException) throw mapped;
      throw ServerException(
          message: 'Google Chat would not send the file',
          statusCode: e.response?.statusCode);
    }
    final type = r.headers.value(Headers.contentTypeHeader) ?? '';
    final data = r.data;
    if (data == null || type.startsWith('text/html')) {
      debugPrint('[GoogleChat] file ${r.statusCode} "$type": not the file');
      throw ServerException(
          message: 'Google Chat would not send the file',
          statusCode: r.statusCode);
    }
    if (data.length > maxFileBytes) {
      throw ServerException(message: 'The file is too large to open here');
    }
    return data is Uint8List ? data : Uint8List.fromList(data);
  }

  @override
  Future<Uint8List?> image(String src) async {
    if (src.startsWith('$mediaScheme:')) {
      final ref = Uri.decodeComponent(src.substring(mediaScheme.length + 1));
      // A whole URL, not a path: Dio folds `//` in a relative path to `/`,
      // and a resource name is base64 that can contain it.
      return fetchImageBytes(_dio, '${_dio.options.baseUrl}/media/$ref',
          query: {'alt': 'media'});
    }
    final uri = Uri.tryParse(src);
    if (uri == null || uri.scheme != 'https') return null;
    return fetchImageBytes(publicImageClient, src);
  }

  /// An uploaded video: `gchat-media:{resourceName}`, from
  /// `media/{resourceName}?alt=media` with the token, as [image] does —
  /// streamed when Google answers ranges, else downloaded.
  @override
  Future<ChatVideo?> video(
    String src, {
    required String dir,
    ChatVideoProgress? onProgress,
    Future<void>? cancelled,
  }) async {
    if (!src.startsWith('$mediaScheme:')) return null;
    final ref = Uri.decodeComponent(src.substring(mediaScheme.length + 1));
    return streamOrDownloadChatVideo(
        () async => _dio, '${_dio.options.baseUrl}/media/$ref',
        query: {'alt': 'media'},
        dir: dir,
        onProgress: onProgress,
        cancelled: cancelled);
  }

  /// A Chat user's `users/{id}` is their People API id, so the photo comes
  /// from `people/{id}` (the Workspace directory, `directory.readonly`) —
  /// asked with the same token, then fetched from Google's image host with
  /// none. Google's generated letter avatar (`default`) is skipped: the
  /// pane draws its own initials.
  @override
  ChatCalling get calling => ChatCalling.meet;

  /// Google Meet's REST API — `meetings.space.created`
  /// (`GmailAuthService.meetScope`), asked for before the first call.
  static const meetSpacesUrl = 'https://meet.googleapis.com/v2/spaces';

  /// What Google Chat's own call button does, done by hand, since no link
  /// starts a Chat call: a new Meet meeting (`POST v2/spaces`), its link
  /// posted into the direct message with [person] so they are told, and the
  /// meeting's `meetingUri` back for the user to join. Meet has no voice-only
  /// meeting; [video] changes nothing.
  ///
  /// In that order, so nothing is sent for a meeting that could not be made,
  /// and a link that could not be posted fails the call rather than opening
  /// a meeting nobody was told about. The DM is the open conversation when
  /// it is that DM, else `spaces:findDirectMessage`, and failing that
  /// `spaces:setup` — the user asked to call this person.
  @override
  Future<String> callLink(
    ChatConversation conversation,
    ChatMember person, {
    required bool video,
  }) async {
    final id = person.userId;
    if (id == null || id.isEmpty || id == 'users/app') {
      throw ServerException(
          message: '${person.displayName} cannot be called from here.');
    }
    final user = id.startsWith('users/') ? id : 'users/$id';
    final meeting = await _createMeeting();
    final dm = conversation.kind == ChatKind.oneOnOne
        ? conversation.id
        : await _directMessageWith(user);
    await _post('/$dm/messages',
        {'text': 'Join me on Google Meet: $meeting'});
    return meeting;
  }

  Future<String> _createMeeting() async {
    final Map<String, dynamic> data;
    try {
      final r = await _dio.post<Map<String, dynamic>>(meetSpacesUrl,
          data: const <String, dynamic>{});
      data = r.data ?? const {};
    } on DioException catch (e) {
      final mapped = _map(e);
      if (mapped is ServerException && mapped.statusCode == 403) {
        final m = mapped.message;
        // Google's words for an API the Cloud project has not turned on.
        if (m.contains('has not been used') || m.contains('is disabled')) {
          throw const ServerException(
              message: 'Google Meet is not set up for NightMail yet: the '
                  'Google Cloud project needs the Meet API enabled.',
              statusCode: 403);
        }
        throw const ServerException(
            message: 'NightMail is not allowed to create Google Meet '
                'meetings for this account.',
            statusCode: 403);
      }
      throw mapped;
    }
    final link = data['meetingUri'];
    final uri = link is String ? Uri.tryParse(link) : null;
    if (uri == null || !uri.isScheme('https') || uri.host.isEmpty) {
      throw const ServerException(message: 'Google Meet sent no meeting link.');
    }
    return link as String;
  }

  /// The DM with [user] (`users/{id}`), set up when there is none yet.
  Future<String> _directMessageWith(String user) async {
    Map<String, dynamic> space;
    try {
      space = await _get('/spaces:findDirectMessage', query: {'name': user});
    } on ServerException catch (e) {
      if (e.statusCode != 404) rethrow;
      space = await _post('/spaces:setup', {
        'space': {'spaceType': 'DIRECT_MESSAGE', 'singleUserBotDm': false},
        'memberships': [
          {
            'member': {'name': user, 'type': 'HUMAN'},
          },
        ],
      });
    }
    final name = space['name'] as String? ?? '';
    if (!name.startsWith('spaces/')) {
      throw const ServerException(message: 'Google Chat sent no conversation.');
    }
    return name;
  }

  @override
  Future<Uint8List?> photo(String userId) async {
    final id = userId.startsWith('users/') ? userId.substring(6) : userId;
    if (id.isEmpty || id == 'app') return null;
    try {
      final r = await _dio.get<Map<String, dynamic>>(
        'https://people.googleapis.com/v1/people/${Uri.encodeComponent(id)}',
        queryParameters: {'personFields': 'photos'},
      );
      final photos = _list(r.data?['photos']);
      final chosen = photos.where((p) => p['default'] != true).firstOrNull;
      final url = chosen?['url'] as String?;
      final uri = url == null ? null : Uri.tryParse(url);
      if (uri == null ||
          uri.scheme != 'https' ||
          !uri.host.endsWith('.googleusercontent.com')) {
        return null;
      }
      // Google's photo URLs end in a size directive; ask for 64 pixels.
      final sized = url!.replaceFirst(RegExp(r'=s\d+(-c)?$'), '=s64-c');
      return await fetchImageBytes(publicImageClient, sized);
    } catch (_) {
      return null;
    }
  }

  /// A message's `text` to edit, or null when plain text would lose part of
  /// it: an annotation (a read mention is `@Name` in `text` with a
  /// `USER_MENTION` annotation over it; a Drive chip or custom emoji is one
  /// too), a card, or Chat's `<users/…>`/`<url|label>` markup the edit box
  /// would show raw.
  @visibleForTesting
  static String? editableTextOf(Map<String, dynamic> raw) {
    final text = raw['text'] as String? ?? '';
    if (text.trim().isEmpty ||
        _list(raw['annotations']).isNotEmpty ||
        _list(raw['cardsV2']).isNotEmpty ||
        _list(raw['attachedGifs']).isNotEmpty ||
        _list(raw['cards']).isNotEmpty ||
        RegExp(r'<[^<>\s]+>').hasMatch(text)) {
      return null;
    }
    return text;
  }

  /// Google Chat's plain `text` as the HTML the chat renderer reads: escaped,
  /// line breaks kept, and Chat's own markup — `*bold*`, `_italic_`,
  /// `~strike~`, `` `code` `` — and bare links styled.
  static String chatTextToHtml(String text) {
    var html = text
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;');
    html = html.replaceAllMapped(
        RegExp(r'`([^`\n]+)`'), (m) => '<code>${m[1]}</code>');
    html = html.replaceAllMapped(RegExp(r'(?<![\w*])\*([^*\n]+)\*(?![\w*])'),
        (m) => '<b>${m[1]}</b>');
    html = html.replaceAllMapped(
        RegExp(r'(?<![\w_])_([^_\n]+)_(?![\w_])'), (m) => '<i>${m[1]}</i>');
    html = html.replaceAllMapped(
        RegExp(r'(?<![\w~])~([^~\n]+)~(?![\w~])'), (m) => '<s>${m[1]}</s>');
    html = html.replaceAllMapped(RegExp(r'https?://[^\s<]+'),
        (m) => '<a href="${m[0]}">${m[0]}</a>');
    return html.replaceAll('\n', '<br>');
  }

  Future<String?> _ownUserId(String anySpace) async {
    final cached = _ownIds[ownEmail.toLowerCase()];
    if (cached != null) return cached;
    try {
      // With user auth a membership can be named by the member's address.
      final data = await _get('/$anySpace/members/$ownEmail');
      final member = data['member'];
      final id = member is Map ? member['name'] as String? : null;
      if (id != null) _ownIds[ownEmail.toLowerCase()] = id;
      return id;
    } on ServerException {
      return null;
    }
  }

  Future<String> _titleFromMembers(String space, String? ownId) async {
    final data = await _get('/$space/members', query: {'pageSize': 20});
    final names = [
      for (final m in _list(data['memberships']))
        if (m['member'] is Map &&
            (m['member'] as Map)['type'] == 'HUMAN' &&
            (m['member'] as Map)['name'] != ownId)
          ((m['member'] as Map)['displayName'] as String? ?? '').trim(),
    ].where((n) => n.isNotEmpty).toList();
    if (names.isEmpty) throw const ServerException(message: 'No members');
    return names.join(', ');
  }

  static DateTime? _date(Object? v) =>
      v is String ? DateTime.tryParse(v)?.toLocal() : null;

  static List<Map<String, dynamic>> _list(Object? v) => v is List
      ? v.whereType<Map<String, dynamic>>().toList()
      : const [];

  // ---- transport ----------------------------------------------------------

  Future<Map<String, dynamic>> _get(
    String path, {
    Map<String, dynamic>? query,
  }) async {
    try {
      final r =
          await _dio.get<Map<String, dynamic>>(path, queryParameters: query);
      return r.data ?? const {};
    } on DioException catch (e) {
      throw _map(e);
    }
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    Map<String, dynamic>? query,
  }) async {
    try {
      final r = await _dio.post<Map<String, dynamic>>(path,
          data: body, queryParameters: query);
      return r.data ?? const {};
    } on DioException catch (e) {
      throw _map(e);
    }
  }

  Future<Map<String, dynamic>> _patch(
    String path,
    Map<String, dynamic> body, {
    Map<String, dynamic>? query,
  }) async {
    try {
      final r = await _dio.patch<Map<String, dynamic>>(path,
          data: body, queryParameters: query);
      return r.data ?? const {};
    } on DioException catch (e) {
      throw _map(e);
    }
  }

  Future<void> _delete(String path) async {
    try {
      await _dio.delete<Object?>(path);
    } on DioException catch (e) {
      throw _map(e);
    }
  }

  static Exception _map(DioException e) {
    if (e.error is AuthException) return e.error as AuthException;
    if (e.error is NetworkException) return e.error as NetworkException;
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout) {
      return NetworkException(message: e.message ?? 'Network error');
    }
    final status = e.response?.statusCode;
    final data = e.response?.data;
    var message = data is Map && data['error'] is Map
        ? (data['error'] as Map)['message'] as String?
        : null;
    if (status == 401) {
      return AuthException(message: message ?? 'Authentication required');
    }
    // The Chat API answers every call with this until the Cloud project has
    // a Chat app configured — a setup step, not something the user did.
    if (message != null && message.contains('Chat app not found')) {
      message = 'Google Chat is not set up for NightMail yet: the Google '
          'Cloud project needs the Chat API enabled and a Chat app '
          'configured.';
    }
    return ServerException(
      message: message ??
          (status != null ? 'Server error ($status)' : 'Unknown server error'),
      statusCode: status,
    );
  }
}
