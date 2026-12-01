import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/infrastructure/notifications/chat_notifier.dart';

void main() {
  const teams =
      ChatSource(id: 'acct', kind: ChatSourceKind.teams, label: 'Teams');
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
  late Map<String, Object?> record;
  late ChatMutes mutes;
  late List<ChatNotice> shown;
  late bool enabled;
  late Set<String> viewing;
  late DateTime now;

  /// A notifier over the shared fakes — a second one is another process
  /// (the phone's background job) reading the same files.
  ChatNotifier make({bool seedsFirstPoll = true}) => ChatNotifier(
        notify: (n) async => shown.add(n),
        enabled: () async => enabled,
        mutes: mutes,
        load: () async => record,
        save: (r) async => record = r,
        seedsFirstPoll: seedsFirstPoll,
        viewing: () async => viewing,
        clock: () => now,
      );

  late ChatNotifier notifier;

  Future<void> poll(ChatSource s, List<ChatConversation> unread,
          [ChatNotifier? n]) =>
      (n ?? notifier).poll([(s, unread)]);

  Iterable<String?> ids() => shown.map((n) => n.conversation?.id);

  setUp(() {
    stored = {};
    record = {};
    mutes = ChatMutes(
      load: () async => {...stored},
      save: (s) async => stored = {...s},
    );
    shown = [];
    enabled = true;
    viewing = {};
    now = t0;
    notifier = make();
  });

  test('the first poll of a system only records what is already unread',
      () async {
    await poll(teams, [chat('a', t0), chat('b', t0)]);
    expect(shown, isEmpty);
  });

  test('a new message after the first poll notifies, once', () async {
    await poll(teams, [chat('a', t0)]);
    final later = t0.add(const Duration(minutes: 1));
    await poll(teams, [chat('a', t0), chat('b', later)]);
    await poll(teams, [chat('a', t0), chat('b', later)]);
    expect(ids(), ['b']);
  });

  test('a follow-up in an already-unread chat notifies again', () async {
    await poll(teams, [chat('a', t0)]);
    await poll(teams, [chat('a', t0.add(const Duration(minutes: 1)))]);
    expect(ids(), ['a']);
  });

  test('a chat that drops out of a poll (offline, read) is not re-notified',
      () async {
    await poll(teams, []);
    final at = t0.add(const Duration(minutes: 1));
    await poll(teams, [chat('a', at)]);
    await poll(teams, []);
    await poll(teams, [chat('a', at)]);
    expect(shown, hasLength(1));
  });

  test('a first poll that failed does not flood with old unread chats',
      () async {
    await poll(teams, []); // failed: nothing listed
    now = t0.add(const Duration(minutes: 1));
    await poll(teams, [
      chat('old', t0.subtract(const Duration(hours: 3))),
      chat('new', t0.add(const Duration(seconds: 30))),
    ]);
    expect(ids(), ['new']);
  });

  test('each system is seeded on its own first poll', () async {
    await poll(teams, []);
    await notifier.poll([(teams, []), (slack, [chat('s', t0)])]);
    expect(shown, isEmpty);
  });

  test('a system back after a poll without it is seeded afresh', () async {
    await poll(teams, []);
    await notifier.poll([]); // switched to another account
    now = t0.add(const Duration(hours: 1));
    await poll(teams, [chat('a', t0.add(const Duration(minutes: 30)))]);
    expect(shown, isEmpty);
    await poll(teams, [
      chat('a', t0.add(const Duration(minutes: 30))),
      chat('b', now),
    ]);
    expect(ids(), ['b']);
  });

  group('the phone\'s background job', () {
    test('notifies from the record the foreground left, without seeding',
        () async {
      await poll(teams, [chat('a', t0)]); // foreground seeded, then suspended
      final background = make(seedsFirstPoll: false);
      final at = t0.add(const Duration(minutes: 20));
      await poll(teams, [chat('a', t0), chat('b', at)], background);
      expect(ids(), ['b']);
    });

    test('each wake is a fresh process; the record stops a repeat', () async {
      await poll(teams, [], make(seedsFirstPoll: false)); // seeds: no record
      final at = t0.add(const Duration(minutes: 20));
      await poll(teams, [chat('b', at)], make(seedsFirstPoll: false));
      await poll(teams, [chat('b', at)], make(seedsFirstPoll: false));
      expect(ids(), ['b']);
    });

    test('opening the app does not announce it again', () async {
      await poll(teams, [], make(seedsFirstPoll: false));
      final at = t0.add(const Duration(minutes: 20));
      await poll(teams, [chat('b', at)], make(seedsFirstPoll: false));
      // The app opens: a new foreground notifier, and something newer.
      final foreground = make();
      await poll(teams, [chat('b', at)], foreground);
      await poll(teams, [chat('b', at), chat('c', at)], foreground);
      expect(ids(), ['b', 'c']);
    });

    test('a system with nothing on record is seeded, not announced',
        () async {
      await poll(slack, [chat('s', t0)], make(seedsFirstPoll: false));
      expect(shown, isEmpty);
    });
  });

  test('seen messages older than keepSeen are dropped from the record',
      () async {
    await poll(teams, [chat('a', t0)]);
    now = t0.add(ChatNotifier.keepSeen + const Duration(days: 1));
    await poll(teams, []);
    expect((record['seen'] as Map), isEmpty);
    // Listed again, it is older than the seeding and stays quiet.
    await poll(teams, [chat('a', t0)]);
    expect(shown, isEmpty);
  });

  test('a muted chat is silent; unmuting it lets the next message through',
      () async {
    await poll(slack, []);
    final key = chat('C1', t0, kind: ChatKind.channel).key;
    await mutes.setMuted(slack.id, key, true);
    expect(stored, {'slack:T1|$key'});
    await poll(slack, [chat('C1', t0, kind: ChatKind.channel)]);
    expect(shown, isEmpty);

    await mutes.setMuted(slack.id, key, false);
    await poll(slack, [
      chat('C1', t0.add(const Duration(minutes: 1)), kind: ChatKind.channel)
    ]);
    expect(shown, hasLength(1));
  });

  test('a mute written by the other window holds on the next poll', () async {
    await poll(teams, []);
    stored = {'acct|a'}; // the chat window's isolate wrote the file
    await poll(teams, [chat('a', t0)]);
    expect(shown, isEmpty);
    expect(mutes.isMuted('acct', 'a'), isTrue);
  });

  test('the chat on screen does not notify', () async {
    await poll(teams, []);
    viewing = {'acct|a'};
    await poll(teams, [chat('a', t0), chat('b', t0)]);
    expect(ids(), ['b']);
  });

  test('more than maxSingles at once is one summary', () async {
    await poll(teams, []);
    await poll(teams, [
      for (var i = 0; i <= ChatNotifier.maxSingles; i++) chat('c$i', t0),
    ]);
    expect(shown, hasLength(1));
    expect(shown.single.conversation, isNull);
    expect(shown.single.count, ChatNotifier.maxSingles + 1);
  });

  test('turned off in Settings, nothing notifies', () async {
    await poll(teams, []);
    enabled = false;
    await poll(teams, [chat('a', t0)]);
    expect(shown, isEmpty);
  });

  group('chatNotificationContent', () {
    test('a chat: its name and preview; a tap opens it', () {
      final c = chat('a', t0, preview: 'Lunch?');
      final content =
          chatNotificationContent(ChatNotice(source: teams, conversation: c));
      expect(content.id, 'acct|a');
      expect(content.title, 'Chat a');
      expect(content.body, 'Lunch?');
      expect(content.target['source'], 'acct');
      expect((content.target['conversation'] as Map)['id'], 'a');
    });

    test('a Slack channel names its workspace', () {
      final content = chatNotificationContent(ChatNotice(
          source: slack,
          conversation: chat('C1', t0, kind: ChatKind.channel)));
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
