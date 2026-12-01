import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/presentation/blocs/chat/chat_notifier.dart';
import 'package:nightmail/presentation/widgets/chat/chat_notification.dart';

void main() {
  const teams = ChatSource(
      id: 'acct', kind: ChatSourceKind.teams, label: 'Teams');
  const slack = ChatSource(
      id: 'slack:T1', kind: ChatSourceKind.slack, label: 'Slack · Acme');
  final t0 = DateTime.utc(2026, 12, 1, 9);

  ChatConversation chat(String id, DateTime at,
          {ChatKind kind = ChatKind.oneOnOne, String? preview}) =>
      ChatConversation(
        id: id,
        kind: kind,
        title: 'Chat $id',
        lastActivity: at,
        lastMessagePreview: preview,
        unread: true,
      );

  late Set<String> stored;
  late ChatMutes mutes;
  late List<ChatNotice> shown;
  late bool enabled;
  late Set<String> viewing;
  late DateTime now;
  late ChatNotifier notifier;

  setUp(() {
    stored = {};
    mutes = ChatMutes(
      load: () async => {...stored},
      save: (s) async => stored = {...s},
    );
    shown = [];
    enabled = true;
    viewing = {};
    now = t0;
    notifier = ChatNotifier(
      notify: (n) async => shown.add(n),
      enabled: () async => enabled,
      mutes: mutes,
      viewing: () async => viewing,
      clock: () => now,
    );
  });

  test('the first poll of a system only records what is already unread',
      () async {
    await notifier.check(teams, [chat('a', t0), chat('b', t0)]);
    expect(shown, isEmpty);
  });

  test('a new message after the first poll notifies, once', () async {
    await notifier.check(teams, [chat('a', t0)]);
    final later = t0.add(const Duration(minutes: 1));
    await notifier.check(teams, [chat('a', t0), chat('b', later)]);
    await notifier.check(teams, [chat('a', t0), chat('b', later)]);
    expect(shown.map((n) => n.conversation?.id), ['b']);
  });

  test('a follow-up in an already-unread chat notifies again', () async {
    await notifier.check(teams, [chat('a', t0)]);
    await notifier.check(
        teams, [chat('a', t0.add(const Duration(minutes: 1)))]);
    expect(shown.map((n) => n.conversation?.id), ['a']);
  });

  test('a chat that drops out of a poll (offline, read) is not re-notified',
      () async {
    await notifier.check(teams, []);
    final at = t0.add(const Duration(minutes: 1));
    await notifier.check(teams, [chat('a', at)]);
    await notifier.check(teams, []);
    await notifier.check(teams, [chat('a', at)]);
    expect(shown, hasLength(1));
  });

  test('a first poll that failed does not flood with old unread chats',
      () async {
    await notifier.check(teams, []); // failed: nothing listed
    now = t0.add(const Duration(minutes: 1));
    await notifier.check(teams, [
      chat('old', t0.subtract(const Duration(hours: 3))),
      chat('new', t0.add(const Duration(seconds: 30))),
    ]);
    expect(shown.map((n) => n.conversation?.id), ['new']);
  });

  test('each system is seeded on its own first poll', () async {
    await notifier.check(teams, []);
    await notifier.check(slack, [chat('s', t0)]);
    expect(shown, isEmpty);
  });

  test('a muted chat is silent; unmuting it lets the next message through',
      () async {
    await notifier.check(slack, []);
    final key = chat('C1', t0, kind: ChatKind.channel).key;
    await mutes.setMuted(slack.id, key, true);
    expect(stored, {'slack:T1|$key'});
    await notifier.check(
        slack, [chat('C1', t0, kind: ChatKind.channel)]);
    expect(shown, isEmpty);

    await mutes.setMuted(slack.id, key, false);
    await notifier.check(slack, [
      chat('C1', t0.add(const Duration(minutes: 1)), kind: ChatKind.channel)
    ]);
    expect(shown, hasLength(1));
  });

  test('a mute written by the other window holds on the next poll', () async {
    await notifier.check(teams, []);
    stored = {'acct|a'}; // the chat window's isolate wrote the file
    await notifier.check(teams, [chat('a', t0)]);
    expect(shown, isEmpty);
    expect(mutes.isMuted('acct', 'a'), isTrue);
  });

  test('the chat being read in the pane does not notify', () async {
    await notifier.check(teams, []);
    viewing = {'acct|a'};
    await notifier.check(teams, [chat('a', t0), chat('b', t0)]);
    expect(shown.map((n) => n.conversation?.id), ['b']);
  });

  test('more than maxSingles at once is one summary', () async {
    await notifier.check(teams, []);
    await notifier.check(teams, [
      for (var i = 0; i <= ChatNotifier.maxSingles; i++) chat('c$i', t0),
    ]);
    expect(shown, hasLength(1));
    expect(shown.single.conversation, isNull);
    expect(shown.single.count, ChatNotifier.maxSingles + 1);
  });

  test('a system back after a poll without it is seeded afresh', () async {
    notifier.polling(['acct']);
    await notifier.check(teams, []);
    notifier.polling([]); // switched to another account
    now = t0.add(const Duration(hours: 1));
    notifier.polling(['acct']); // and back
    await notifier.check(
        teams, [chat('a', t0.add(const Duration(minutes: 30)))]);
    expect(shown, isEmpty);
    await notifier.check(teams, [
      chat('a', t0.add(const Duration(minutes: 30))),
      chat('b', now),
    ]);
    expect(shown.map((n) => n.conversation?.id), ['b']);
  });

  test('turned off in Settings, nothing notifies', () async {
    await notifier.check(teams, []);
    enabled = false;
    await notifier.check(teams, [chat('a', t0)]);
    expect(shown, isEmpty);
  });

  group('chatNotificationContent', () {
    test('a chat: its name and preview; a tap opens it', () {
      final c = chat('a', t0, preview: 'Lunch?');
      final content = chatNotificationContent(
          ChatNotice(source: teams, conversation: c));
      expect(content.id, 'acct|a');
      expect(content.title, 'Chat a');
      expect(content.body, 'Lunch?');
      expect(content.target['source'], 'acct');
      expect((content.target['conversation'] as Map)['id'], 'a');
    });

    test('a Slack channel names its workspace', () {
      final content = chatNotificationContent(ChatNotice(
          source: slack, conversation: chat('C1', t0, kind: ChatKind.channel)));
      expect(content.title, 'Chat C1 · Slack · Acme');
      expect(content.body, 'New message');
    });

    test('a summary opens the system', () {
      final content =
          chatNotificationContent(const ChatNotice(source: teams, count: 5));
      expect(content.body, '5 chats have new messages');
      expect(content.target, {'source': 'acct'});
    });
  });
}
