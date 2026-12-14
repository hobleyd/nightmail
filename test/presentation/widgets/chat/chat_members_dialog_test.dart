import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/presentation/widgets/chat/chat_members_dialog.dart';

void main() {
  const channel = ChatConversation(
    id: 'c1',
    kind: ChatKind.channel,
    title: 'General',
    teamId: 't',
    teamName: 'Launch',
  );
  ChatMembership m(
    String id,
    String name, {
    bool owner = false,
    bool you = false,
  }) => ChatMembership(
    id: id,
    member: ChatMember(displayName: name, email: '$id@example.com'),
    isOwner: owner,
    isYou: you,
  );

  late List<ChatMembership> server;
  late List<String> added;
  late List<String> removed;
  late List<String> left;
  String? leaveError;
  String? addError;
  late ChatMemberConsent consent;
  late List<bool> shared;
  var historyChoice = false;
  late int granted;

  setUp(() {
    server = [
      m('me', 'Me', you: true),
      m('olive', 'Olive', owner: true),
      m('ann', 'Ann'),
    ];
    added = [];
    removed = [];
    left = [];
    leaveError = null;
    addError = null;
    consent = ChatMemberConsent.none;
    granted = 0;
    shared = [];
    historyChoice = false;
  });

  Future<String?> leave(ChatMembership x) async {
    left.add(x.id);
    return leaveError;
  }

  Future<void> pump(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ChatMembersDialog(
          conversation: channel,
          leave: leave,
          useTypeahead: false,
          load: () async => (
            roster: ChatRoster(members: [...server], teamWide: true),
            error: null,
          ),
          consent: () async => consent,
          historyChoice: historyChoice,
          grant: () async {
            granted++;
            consent = ChatMemberConsent.none;
            return null;
          },
          add: (email, {shareHistory = false}) async {
            added.add(email);
            shared.add(shareHistory);
            if (addError != null) return (added: null, error: addError);
            final x = m(email.split('@').first, email);
            server.add(x);
            return (added: x, error: null);
          },
          remove: (x) async {
            removed.add(x.id);
            server.remove(x);
            return null;
          },
        ),
      ),
    ),
  );

  testWidgets('a channel names its team and says members are the team\'s', (
    tester,
  ) async {
    await pump(tester);
    await tester.pumpAndSettle();
    expect(find.text('Members of Launch'), findsOneWidget);
    expect(find.textContaining('joins every channel'), findsOneWidget);
    expect(find.text('Me (you)'), findsOneWidget);
    expect(find.text('Olive (owner)'), findsOneWidget);
    // Neither the user nor an owner can be removed here.
    expect(find.byIcon(Icons.person_remove_outlined), findsOneWidget);
    expect(find.byTooltip('Remove Ann'), findsOneWidget);
  });

  testWidgets('adds people by address and lists them', (tester) async {
    await pump(tester);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('chat-members-add-field')),
      'bob@example.com',
    );
    await tester.pump();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(added, ['bob@example.com']);
    expect(find.text('bob@example.com'), findsWidgets);
  });

  testWidgets('a refused add is shown and the address kept', (tester) async {
    addError = 'Could not add zed@example.com: no such user';
    await pump(tester);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('chat-members-add-field')),
      'zed@example.com',
    );
    await tester.pump();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.textContaining('no such user'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(
            find.byKey(const ValueKey('chat-members-add-field')),
          )
          .controller!
          .text,
      'zed@example.com',
    );
  });

  testWidgets('removes after confirming', (tester) async {
    await pump(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove Ann'));
    await tester.pumpAndSettle();
    expect(find.textContaining('every channel in it'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pumpAndSettle();
    expect(removed, ['ann']);
    expect(find.text('Ann'), findsNothing);
  });

  testWidgets('a channel roster that needs a permission waits for it, '
      'explained before the browser opens', (tester) async {
    consent = const ChatMemberConsent(
        list: true, add: true, remove: true, needsAdmin: true);
    await pump(tester);
    await tester.pumpAndSettle();
    expect(find.text('Ann'), findsNothing);
    await tester.tap(find.text('Grant access'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Microsoft will ask, in your browser'), findsOneWidget);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(granted, 1);
    expect(find.text('Ann'), findsOneWidget);
  });

  testWidgets('a removal that needs a permission asks for it first',
      (tester) async {
    consent = const ChatMemberConsent(remove: true, needsAdmin: true);
    await pump(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove Ann'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pumpAndSettle();
    // Declined: nothing is removed.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(granted, 0);
    expect(removed, isEmpty);
    await tester.tap(find.byTooltip('Remove Ann'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(granted, 1);
    expect(removed, ['ann']);
  });

  testWidgets('the history choice shows only where offered, off at first, '
      'and goes with each add', (tester) async {
    await pump(tester);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-members-share-history')),
        findsNothing);

    historyChoice = true;
    await pump(tester);
    await tester.pumpAndSettle();
    final box = find.byKey(const ValueKey('chat-members-share-history'));
    expect(tester.widget<CheckboxListTile>(box).value, isFalse);
    await tester.enterText(
        find.byKey(const ValueKey('chat-members-add-field')), 'a@example.com');
    await tester.pump();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    await tester.tap(box);
    await tester.pump();
    await tester.enterText(
        find.byKey(const ValueKey('chat-members-add-field')), 'b@example.com');
    await tester.pump();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(shared, [false, true]);
  });

  group('leaving', () {
    ChatMembersOutcome? outcome;

    Future<void> open(WidgetTester tester, ChatConversation conversation,
        {bool teamWide = false}) async {
      outcome = null;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => outcome =
                  await showDialog<ChatMembersOutcome>(
                context: context,
                builder: (_) => ChatMembersDialog(
                useTypeahead: false,
                conversation: conversation,
                load: () async => (
                  roster: ChatRoster(members: [...server], teamWide: teamWide),
                  error: null,
                ),
                add: (_, {shareHistory = false}) async =>
                    (added: null, error: null),
                remove: (_) async => null,
                leave: leave,
                consent: () async => consent,
                grant: () async {
                  granted++;
                  consent = ChatMemberConsent.none;
                  return null;
                },
              )),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    const group = ChatConversation(
        id: 'g1', kind: ChatKind.group, title: 'Planning');

    testWidgets('the user\'s own row offers Leave, which closes the dialog '
        'once out', (tester) async {
      await open(tester, group);
      expect(find.byKey(const ValueKey('chat-members-leave')), findsOneWidget);
      expect(find.byTooltip('Remove Me'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('chat-members-leave')));
      await tester.pumpAndSettle();
      expect(find.text('Leave Planning?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Leave'));
      await tester.pumpAndSettle();
      expect(left, ['me']);
      expect(outcome, ChatMembersOutcome.left);
      expect(find.text('Members of Planning'), findsNothing);
    });

    testWidgets('cancelled, nothing is left', (tester) async {
      await open(tester, group);
      await tester.tap(find.byKey(const ValueKey('chat-members-leave')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(left, isEmpty);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(outcome, ChatMembersOutcome.unchanged);
    });

    testWidgets('a refusal is shown and the dialog stays', (tester) async {
      leaveError = 'Nobody can leave the workspace\'s general channel.';
      await open(tester, group);
      await tester.tap(find.byKey(const ValueKey('chat-members-leave')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Leave'));
      await tester.pumpAndSettle();
      expect(find.textContaining('general channel'), findsOneWidget);
      expect(find.text('Members of Planning'), findsOneWidget);
      expect(outcome, isNull);
    });

    testWidgets('a standard channel says the whole team is left',
        (tester) async {
      await open(tester, channel, teamWide: true);
      expect(find.text('Leave team'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('chat-members-leave')));
      await tester.pumpAndSettle();
      expect(find.text('Leave the Launch team?'), findsOneWidget);
      expect(find.textContaining('every channel in Launch'), findsOneWidget);
    });

    testWidgets('leaving that needs a permission asks for it first',
        (tester) async {
      consent = const ChatMemberConsent(remove: true, needsAdmin: true);
      await open(tester, group);
      await tester.tap(find.byKey(const ValueKey('chat-members-leave')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Leave'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Microsoft will ask'), findsOneWidget);
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(granted, 1);
      expect(left, ['me']);
    });
  });
}
