import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/domain/repositories/chat_repository.dart';
import 'package:nightmail/presentation/blocs/chat/chat_list_cubit.dart';

/// The chat window's list: bold only where something is unread, which only
/// the unread poll knows, and newest first or by name.
void main() {
  ChatConversation chat(String id, String title, int day, {bool? unread}) =>
      ChatConversation(
        id: id,
        kind: ChatKind.group,
        title: title,
        lastActivity: DateTime.utc(2026, 11, day),
        unread: unread ?? false,
      );

  late _Repo repo;
  late ChatListCubit cubit;

  setUp(() {
    repo = _Repo();
    cubit = ChatListCubit(repository: repo);
  });

  tearDown(() => cubit.close());

  Map<String, bool> unread() =>
      {for (final c in cubit.state.conversations) c.id: c.unread};

  test('only what the unread poll names is unread', () async {
    // Graph's listing says unread from its own viewpoint, Slack's never
    // does; the poll (marks made here included) decides for both.
    repo.list = [chat('a', 'Ann', 3, unread: true), chat('b', 'Bob', 2)];
    repo.unread = [chat('b', 'Bob', 2, unread: true)];
    await cubit.load('acct');
    await pumpEventQueue();
    expect(unread(), {'a': false, 'b': true});
  });

  test('opening an unread chat un-bolds it at once', () async {
    repo.list = [chat('b', 'Bob', 2)];
    repo.unread = [chat('b', 'Bob', 2, unread: true)];
    await cubit.load('acct');
    await pumpEventQueue();
    cubit.select('b');
    expect(unread(), {'b': false});
  });

  test('the window keeps a chat it listed as unread once it is read',
      () async {
    // Only the Chat pane lets read ones go; the window's unread sections
    // hold them while it is open, across switches to another system.
    repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8), chat('c', 'Cy', 7)];
    repo.unread = [chat('a', 'Ann', 9, unread: true)];
    await cubit.load('slack:T1');
    await pumpEventQueue();
    cubit.select('a');
    repo.readEvents.add((accountId: 'slack:T1', key: 'a', here: false));
    await pumpEventQueue();
    cubit.select(null);
    final s = cubit.state;
    expect(s.unreadOnly(s.chats).map((c) => c.id), ['a']);
    expect(unread()['a'], isFalse);

    // Off to another system and back: still listed.
    repo.unread = const [];
    await cubit.load('google-acct');
    await pumpEventQueue();
    expect(cubit.state.keptKeys, isEmpty, reason: 'kept by system');
    await cubit.load('slack:T1');
    await pumpEventQueue();
    final t = cubit.state;
    expect(t.unreadOnly(t.chats).map((c) => c.id), ['a']);
  });

  test('focus lets go of kept chats last unread or open before today',
      () async {
    // A window left open overnight started the day on yesterday's chats.
    var now = DateTime(2026, 12, 17, 16);
    await cubit.close();
    cubit = ChatListCubit(repository: repo, clock: () => now);
    repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8), chat('c', 'Cy', 7)];
    repo.unread = [
      chat('a', 'Ann', 9, unread: true),
      chat('b', 'Bob', 8, unread: true),
    ];
    await cubit.load('slack:T1');
    await pumpEventQueue();
    cubit.select('a');
    cubit.select('b');
    repo.readEvents
      ..add((accountId: 'slack:T1', key: 'a', here: false))
      ..add((accountId: 'slack:T1', key: 'b', here: false));
    await pumpEventQueue();
    List<String> shown() =>
        [for (final c in cubit.state.unreadOnly(cubit.state.chats)) c.id];
    cubit.windowBlurred();
    cubit.windowFocused();
    expect(shown(), ['b', 'a'], reason: 'still today: kept');

    // The next morning: the open one stays, the other goes.
    cubit.windowBlurred();
    now = DateTime(2026, 12, 18, 8);
    cubit.windowFocused();
    expect(shown(), ['b']);
    expect(cubit.state.keptKeys, {'b'});

    // One opened today is kept through the day.
    cubit.select('c');
    expect(shown(), ['b', 'c']);
    now = DateTime(2026, 12, 18, 17);
    cubit.windowFocused();
    expect(shown(), ['b', 'c']);
  });

  test('a read chat holds its place in the unread group until blur',
      () async {
    // Reading the second of two unread chats once dropped the first to the
    // read ones, moving the row under the pointer.
    repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8), chat('c', 'Cy', 7)];
    repo.unread = [
      chat('b', 'Bob', 8, unread: true),
      chat('c', 'Cy', 7, unread: true),
    ];
    await cubit.load('slack:T1');
    await pumpEventQueue();
    List<String> order() => [for (final c in cubit.state.chats) c.id];
    expect(order(), ['b', 'c', 'a']);
    cubit.select('b');
    cubit.select('c');
    expect(order(), ['b', 'c', 'a']);
    expect(unread(), {'a': false, 'b': false, 'c': false});

    cubit.windowBlurred();
    expect(order(), ['c', 'a', 'b'], reason: 're-sorted: only the open one');

    // Unfocused, only the open one ranks; focused again, each is held.
    cubit.select('a');
    expect(order(), ['a', 'b', 'c']);
    cubit.windowFocused();
    cubit.select('c');
    cubit.select('a');
    expect(order(), ['a', 'c', 'b']);
  });

  test('opening a held channel does not reorder the unread group', () async {
    // Opening a Slack channel reads its thread replies; one newer than the
    // activity looked up at load moved the third unread channel up to
    // second, under the pointer.
    repo.list = [
      chat('a', 'Ann', 9),
      chat('b', 'Bob', 8),
      chat('c', 'Cy', 7),
      chat('d', 'Di', 6),
    ];
    repo.unread = [
      chat('a', 'Ann', 9, unread: true),
      chat('b', 'Bob', 8, unread: true),
      chat('c', 'Cy', 7, unread: true),
    ];
    await cubit.load('slack:T1');
    await pumpEventQueue();
    List<String> order() => [for (final c in cubit.state.chats) c.id];
    expect(order(), ['a', 'b', 'c', 'd']);
    cubit.select('b');
    cubit.select('c');
    // The open channel's newest reply is newer than the two above it.
    repo.list = [
      chat('c', 'Cy', 10),
      chat('a', 'Ann', 9),
      chat('b', 'Bob', 8),
      chat('d', 'Di', 6),
    ];
    await cubit.refresh();
    await pumpEventQueue();
    expect(order(), ['a', 'b', 'c', 'd']);

    // A newly unread one joins by activity.
    repo.list = [chat('d', 'Di', 11), ...repo.list.take(3)];
    repo.unread = [chat('d', 'Di', 11, unread: true)];
    await cubit.refresh();
    await pumpEventQueue();
    expect(order(), ['d', 'a', 'b', 'c']);

    cubit.windowBlurred();
    expect(order(), ['d', 'c', 'a', 'b'], reason: 'unread and open, by activity');
  });

  test('another system holds nothing of the last one', () async {
    repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8)];
    await cubit.load('slack:T1');
    cubit.select('b');
    cubit.select(null);
    expect(cubit.state.heldKeys, {'b'});
    await cubit.load('google-acct');
    expect(cubit.state.heldKeys, isEmpty);
  });

  test('sections sort by name when asked', () async {
    // Newest first, as the repository lists them.
    repo.list = [chat('z', 'zed', 9), chat('m', 'Mia', 5), chat('a', 'Ann', 1)];
    await cubit.load('acct');
    expect(cubit.state.chats.map((c) => c.title), ['zed', 'Mia', 'Ann']);
    cubit.setSortByName(true);
    expect(cubit.state.chats.map((c) => c.title), ['Ann', 'Mia', 'zed']);
    cubit.setSortByName(false);
    expect(cubit.state.chats.map((c) => c.title), ['zed', 'Mia', 'Ann']);
  });

  test('a chat read in the other window un-bolds here at once', () async {
    repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8)];
    repo.unread = [chat('a', 'Ann', 9, unread: true)];
    await cubit.load('slack:T1');
    await pumpEventQueue();
    expect(unread(), {'a': true, 'b': false});
    repo.readEvents.add((accountId: 'other', key: 'a', here: false));
    await pumpEventQueue();
    expect(unread()['a'], isTrue, reason: 'another system');
    repo.readEvents.add((accountId: 'slack:T1', key: 'a', here: false));
    await pumpEventQueue();
    expect(unread(), {'a': false, 'b': false});
  });

  test('a Slack lookup that fails is asked again next poll, once done never',
      () async {
    const dm = ChatConversation(id: 'D1', kind: ChatKind.oneOnOne, title: 'Akash');
    repo.list = [dm];
    repo.refuse.add('D1');
    await cubit.load('slack:T1');
    await pumpEventQueue();
    expect(repo.looked, ['D1']);
    await cubit.refresh();
    await pumpEventQueue();
    expect(repo.looked, ['D1', 'D1']);
    await cubit.refresh();
    await pumpEventQueue();
    expect(repo.looked, ['D1', 'D1']);
  });

  test('a chat listed with activity but no preview (Google) has its newest '
      'message read, and read again only once its activity moves', () async {
    final quiet = chat('s', 'Space', 2);
    final previewed = chat('p', 'Previewed', 3).copyWith(
        lastMessagePreview: 'hi');
    repo.list = [previewed, quiet];
    await cubit.load('acct');
    await pumpEventQueue();
    expect(repo.looked, ['s']);
    await cubit.refresh();
    await pumpEventQueue();
    expect(repo.looked, ['s']);
    repo.list = [chat('s', 'Space', 4), previewed];
    await cubit.refresh();
    await pumpEventQueue();
    expect(repo.looked, ['s', 's']);
  });

  test('a Teams channel is read again once five minutes have passed',
      () async {
    var now = DateTime.utc(2026, 12, 4, 9);
    await cubit.close();
    cubit = ChatListCubit(repository: repo, clock: () => now);
    const channel = ChatConversation(
        id: '19:abc@thread.tacv2',
        kind: ChatKind.channel,
        title: 'General',
        teamId: 't1');
    repo.list = [channel];
    await cubit.load('acct');
    await pumpEventQueue();
    expect(repo.looked, [channel.key]);
    now = now.add(const Duration(minutes: 4));
    await cubit.refresh();
    await pumpEventQueue();
    expect(repo.looked, [channel.key]);
    now = now.add(const Duration(minutes: 1));
    await cubit.refresh();
    await pumpEventQueue();
    expect(repo.looked, [channel.key, channel.key]);
  });

  test('quiet after a week or when not known, unless unread or open', () {
    final now = DateTime.utc(2026, 11, 25);
    const state = ChatListState(selectedKey: 'open');
    expect(state.isQuiet(chat('new', 'New', 20), now), isFalse);
    expect(state.isQuiet(chat('old', 'Old', 10), now), isTrue);
    expect(state.isQuiet(chat('u', 'Unread', 10, unread: true), now), isFalse);
    expect(state.isQuiet(chat('open', 'Open', 10), now), isFalse);
    // Made yesterday, never written in.
    expect(
        state.isQuiet(
            const ChatConversation(id: 'e', kind: ChatKind.meeting,
                    title: 'Sync', noMessages: true)
                .copyWith(),
            now),
        isTrue);
    // Its first message ends that.
    expect(
        const ChatConversation(
                id: 'e', kind: ChatKind.meeting, title: 'Sync',
                noMessages: true)
            .copyWith(lastMessagePreview: 'hi')
            .noMessages,
        isFalse);
    expect(
        state.isQuiet(
            const ChatConversation(
                id: 'ch', kind: ChatKind.channel, title: 'General',
                teamId: 't'),
            now),
        isTrue);
  });

  group('the main window\'s unread', () {
    test('stands for its systems over this window\'s own poll', () async {
      // The window's Slack poll has reached one of the two unread channels;
      // the main window's, running since launch, knows both.
      repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8), chat('c', 'Cy', 7)];
      repo.unread = [chat('a', 'Ann', 9, unread: true)];
      final marker = DateTime.utc(2026, 11, 7, 9);
      cubit.relayedUnread({
        'slack:T1': {'b': marker, 'c': null},
      });
      await cubit.load('slack:T1');
      await pumpEventQueue();
      expect(unread(), {'a': false, 'b': true, 'c': true});
      expect(
          cubit.state.conversations.firstWhere((c) => c.id == 'b').readUpTo,
          marker,
          reason: 'opens at the first new message');
      expect(cubit.state.unreadKnown, isTrue);
    });

    test('counts each system\'s unread for the picker, less reads here',
        () async {
      repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8)];
      cubit.relayedUnread({
        'slack:T1': {'a': null, 'b': null},
        'acct': {'x': null},
      });
      expect(cubit.state.unreadBySource, {'slack:T1': 2, 'acct': 1},
          reason: 'known before any system is shown');
      await cubit.load('slack:T1');
      await pumpEventQueue();
      cubit.select('a');
      expect(cubit.state.unreadIn('slack:T1'), 1);
      expect(cubit.state.unreadIn('acct'), 1);
      cubit.relayedUnread({
        'slack:T1': {'b': null},
        'acct': {'x': null, 'y': null},
      });
      expect(cubit.state.unreadIn('acct'), 2,
          reason: 'another system\'s push reaches the picker');
    });

    test('a push changes the bold rows at once', () async {
      repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8)];
      await cubit.load('slack:T1');
      await pumpEventQueue();
      cubit.relayedUnread({
        'slack:T1': {'a': null},
      });
      expect(unread(), {'a': true, 'b': false});
      cubit.relayedUnread({
        'slack:T1': {'b': null},
      });
      expect(unread(), {'a': false, 'b': true});
    });

    test('a system it does not poll keeps this window\'s own answer',
        () async {
      repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8)];
      repo.unread = [chat('a', 'Ann', 9, unread: true)];
      cubit.relayedUnread({
        'slack:T1': {'b': null},
      });
      await cubit.load('other-account');
      await pumpEventQueue();
      expect(unread(), {'a': true, 'b': false});
    });

    test('a read here is not bolded again by a list sent before it',
        () async {
      repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8)];
      cubit.relayedUnread({
        'slack:T1': {'a': null, 'b': null},
      });
      await cubit.load('slack:T1');
      await pumpEventQueue();
      cubit.select('a');
      // Sent before the main window had the read.
      cubit.relayedUnread({
        'slack:T1': {'a': null, 'b': null},
      });
      expect(unread(), {'a': false, 'b': true});
      // The main window drops it; a new message later lights it again.
      cubit.relayedUnread({
        'slack:T1': {'b': null},
      });
      cubit.relayedUnread({
        'slack:T1': {'a': null, 'b': null},
      });
      expect(unread()['a'], isTrue);
    });

    test('a read still unread on the server comes back once its hold '
        'expires, though the main window sends nothing new', () async {
      var now = DateTime.utc(2026, 12, 7, 11);
      await cubit.close();
      cubit = ChatListCubit(repository: repo, clock: () => now);
      repo.list = [chat('a', 'Ann', 9), chat('b', 'Bob', 8)];
      cubit.relayedUnread({
        'slack:T1': {'a': null, 'b': null},
      });
      await cubit.load('slack:T1');
      await pumpEventQueue();
      cubit.select('a');
      expect(unread()['a'], isFalse);
      // The main window's list never changes again (a Slack thread reply
      // keeps the channel unread after its mark), so nothing is pushed.
      now = now.add(const Duration(minutes: 1));
      await cubit.refresh();
      await pumpEventQueue();
      expect(unread()['a'], isFalse, reason: 'still within its hold');
      now = now.add(const Duration(minutes: 2));
      await cubit.refresh();
      await pumpEventQueue();
      expect(unread(), {'a': true, 'b': true});
    });

    test('nothing unread is only known once someone has said', () async {
      repo.list = [chat('a', 'Ann', 9)];
      final loading = cubit.load('acct');
      expect(cubit.state.unreadKnown, isFalse);
      await loading;
      await pumpEventQueue();
      expect(cubit.state.unreadKnown, isTrue);
    });
  });

  test('a section collapsed to unread keeps the open conversation', () {
    final state = ChatListState(
      selectedKey: 'open',
      conversations: [
        chat('u', 'Unread', 9, unread: true),
        chat('r', 'Read', 8),
        chat('open', 'Open', 7),
      ],
    );
    expect(state.unreadOnly(state.chats).map((c) => c.id), ['u', 'open']);
  });

  group('unread first', () {
    final list = [
      chat('a', 'Alpha', 9),
      chat('b', 'Bravo', 8, unread: true),
      chat('c', 'Charlie', 7),
      chat('d', 'Delta', 6, unread: true),
    ];

    test('newest first within the unread, then the read', () {
      final state = ChatListState(conversations: list);
      expect(state.chats.map((c) => c.id), ['b', 'd', 'a', 'c']);
    });

    test('by name within each group', () {
      final state = ChatListState(conversations: [
        chat('z', 'Zulu', 9, unread: true),
        ...list,
      ], sortByName: true);
      expect(state.chats.map((c) => c.id), ['b', 'd', 'z', 'a', 'c']);
    });

    test('the open one stays with the unread once read', () {
      final state = ChatListState(conversations: list, selectedKey: 'c');
      expect(state.chats.map((c) => c.id), ['b', 'c', 'd', 'a']);
    });

    test('channels unread first, and teams with an unread channel first', () {
      ChatConversation channel(String id, String team, int day,
              {bool unread = false}) =>
          ChatConversation(
            id: id,
            kind: ChatKind.channel,
            title: id,
            teamId: team,
            teamName: team,
            lastActivity: DateTime.utc(2026, 11, day),
            unread: unread,
          );
      final state = ChatListState(conversations: [
        channel('x1', 'X', 9),
        channel('y1', 'Y', 8),
        channel('y2', 'Y', 7, unread: true),
      ]);
      expect(
          state.teams.map((t) => '${t.$1}: ${t.$2.map((c) => c.id).join(',')}'),
          ['Y: y2,y1', 'X: x1']);
    });
  });
}

class _Repo implements ChatRepository {
  List<ChatConversation> list = const [];
  List<ChatConversation> unread = const [];

  @override
  Future<List<ChatConversation>> cachedConversations(String accountId) async =>
      const [];

  @override
  Future<ChatAccess> access(String accountId) async => ChatAccess.chatsOnly;

  @override
  Future<Either<Failure, List<ChatConversation>>> conversations(
    String accountId, {
    bool refresh = false,
  }) async =>
      Right(list);

  @override
  Future<List<ChatConversation>> unreadConversations(String accountId) async =>
      unread;

  final readEvents =
      StreamController<({String accountId, String key, bool here})>.broadcast();

  @override
  Stream<({String accountId, String key, bool here})> get readKeys =>
      readEvents.stream;

  /// Each lookup's key, and whether the next one of each is refused.
  final looked = <String>[];
  final refuse = <String>{};

  @override
  Future<Either<Failure, ChatConversation>> channelActivity(
      String accountId, ChatConversation conversation) async {
    looked.add(conversation.key);
    if (refuse.remove(conversation.key)) {
      return const Left(ServerFailure(message: 'ratelimited'));
    }
    return Right(conversation);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}
