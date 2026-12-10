import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/data/datasources/remote/slack_chat_datasource.dart';
import 'package:nightmail/data/repositories/chat_repository_impl.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/domain/repositories/contact_cache_repository.dart';
import 'package:nightmail/infrastructure/accounts/account_manager.dart';
import 'package:nightmail/infrastructure/slack/slack_workspaces.dart';

import '../../fakes/memory_chat_local_datasource.dart';
import '../../fakes/memory_secure_storage.dart';

/// Slack's unread answer survives a restart. The poll asks about 8 of a
/// user's channels a minute, so a new run that started from nothing showed
/// none of the unread ones Slack still bolded until the rotation came round
/// to each — 20 minutes for 80 channels. What the last run found is kept in
/// the chat cache and asked about first.
void main() {
  const chatId = 'slack:T1';
  late MemorySecureStorage storage;
  late MemoryChatLocalDatasource local;
  late Set<String> unreadIds;
  late bool slackDown;
  late List<String> asked;

  Dio stub() => Dio(BaseOptions(baseUrl: SlackWorkspaces.apiBase))
    ..httpClientAdapter = _StubAdapter((o) async {
      final method = o.uri.pathSegments.last;
      Object? body;
      if (slackDown) {
        body = {'ok': false, 'error': 'fatal_error'};
      } else if (method == 'users.conversations') {
        body = {
          'ok': true,
          'channels': [
            for (var i = 0; i < 30; i++)
              {'id': 'C$i', 'is_channel': true, 'name': 'c$i'},
          ],
        };
      } else if (method == 'conversations.info') {
        final id = o.queryParameters['channel'] as String;
        asked.add(id);
        body = {
          'ok': true,
          'channel': {
            'id': id,
            'is_channel': true,
            'last_read': unreadIds.contains(id) ? '1.0' : '99.0',
          },
        };
      } else if (method == 'conversations.history') {
        body = {
          'ok': true,
          'messages': [
            {'ts': '2.${o.queryParameters['channel']!.substring(1)}',
              'user': 'UANN'},
          ],
        };
      } else {
        body = {'ok': false, 'error': 'unknown_method'};
      }
      return ResponseBody.fromString(jsonEncode(body), 200, headers: const {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });
    });

  /// A new run of the app: a fresh isolate's poll, the same disk.
  ChatRepositoryImpl restart({bool main = true}) {
    SlackChatDatasource.forgetAll();
    return ChatRepositoryImpl(
      accountManager: _NoAccounts(),
      contacts: _NoContacts(),
      slack: SlackWorkspaces(storage: storage),
      local: local,
      slackDio: stub(),
      remembersUnread: main,
    );
  }

  Future<Set<String>> unread(ChatRepositoryImpl repo) async =>
      {for (final c in await repo.unreadConversations(chatId)) c.id};

  setUp(() async {
    storage = MemorySecureStorage();
    await storage.write(
        key: 'slack_workspaces',
        value: jsonEncode([
          const SlackWorkspace(
            teamId: 'T1',
            teamName: 'Acme',
            userId: 'UME',
            clientId: '1.2',
            accessToken: 'xoxp-1',
          ).toJson(),
        ]));
    local = MemoryChatLocalDatasource();
    unreadIds = {'C27', 'C29'};
    slackDown = false;
    asked = [];
  });

  test('a restart shows what was unread at once, asking about it first',
      () async {
    var repo = restart();
    var polls = 0;
    while (!(await unread(repo)).containsAll(unreadIds)) {
      expect(++polls, lessThan(10));
    }
    expect(polls, greaterThan(1), reason: 'the rotation took a while');

    repo = restart();
    asked.clear();
    expect(await unread(repo), unreadIds, reason: 'the first poll');
    expect(asked.take(2).toSet(), unreadIds);
  });

  test('one read in Slack while closed clears, and the disk follows',
      () async {
    await _found(restart, unread, unreadIds);
    unreadIds.remove('C27');
    final repo = restart();
    expect(await unread(repo), {'C29'});
    expect(local.unreadLists[chatId]!.map((c) => c.id), ['C29']);
  });

  test('the chat window reads what was remembered but never writes it',
      () async {
    await _found(restart, unread, unreadIds);
    unreadIds.remove('C27');
    final window = restart(main: false);
    expect(await unread(window), {'C29'});
    expect(local.unreadLists[chatId]!.map((c) => c.id).toSet(),
        {'C27', 'C29'},
        reason: 'its rotation lags main\'s; main writes');
  });

  test('a failed poll leaves what was remembered', () async {
    await _found(restart, unread, unreadIds);
    slackDown = true;
    final repo = restart();
    expect(await unread(repo), isEmpty);
    expect(local.unreadLists[chatId]!.map((c) => c.id).toSet(), unreadIds);
  });

  test('a locked Keychain is no answer: the seed is read once it opens',
      () async {
    await _found(restart, unread, unreadIds);
    local.unreadUnreadable = true;
    slackDown = true; // the token is in the same Keychain
    final repo = restart();
    expect(await unread(repo), isEmpty);
    expect(local.unreadLists[chatId]!.map((c) => c.id).toSet(), unreadIds,
        reason: 'nothing written while blind');

    local.unreadUnreadable = false;
    slackDown = false;
    asked.clear();
    expect(await unread(repo), unreadIds, reason: 'the next poll');
  });
}

/// What a run that polled until it had found [ids] left on disk.
Future<List<ChatConversation>> _found(
  ChatRepositoryImpl Function() restart,
  Future<Set<String>> Function(ChatRepositoryImpl) unread,
  Set<String> ids,
) async {
  final repo = restart();
  for (var i = 0; i < 10 && !(await unread(repo)).containsAll(ids); i++) {}
  final memory = SlackChatDatasource.rememberedUnread('T1');
  expect(memory.map((c) => c.id).toSet(), ids);
  return memory;
}

class _NoAccounts extends Fake implements AccountManager {}

class _NoContacts extends Fake implements ContactCacheRepository {}

class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this._respond);

  final Future<ResponseBody> Function(RequestOptions) _respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _respond(options);

  @override
  void close({bool force = false}) {}
}
