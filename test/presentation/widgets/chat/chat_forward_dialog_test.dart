import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/domain/usecases/forward_chat_message.dart';
import 'package:nightmail/presentation/widgets/chat/chat_forward_dialog.dart';

void main() {
  final m = ChatMessage(
    id: 'm1',
    createdAt: DateTime(2026, 12, 7, 10),
    senderName: 'Ann',
    bodyHtml: 'the plan<video src="v" title="clip.mp4"></video>',
  );
  const ops = ChatConversation(id: 'c1', kind: ChatKind.group, title: 'Ops');
  const bob =
      ChatConversation(id: 'c2', kind: ChatKind.oneOnOne, title: 'Bob Day');

  testWidgets('pick a chat, add a note, and it says where it went',
      (tester) async {
    final forwarded = <(String, String)>[];
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => showChatForwardDialog(
            context,
            message: m,
            targets: ({bool cached = false}) async => [ops, bob],
            forward: (msg, target, {String note = ''}) async {
              forwarded.add((target.id, note));
              return (
                result: const ChatForwardResult(sent: [], notSent: ['x.pdf']),
                error: null,
              );
            },
          ),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('the plan'), findsOneWidget);
    expect(find.text('Not forwarded: clip.mp4'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'To'), 'bob');
    await tester.pump();
    expect(find.text('Ops'), findsNothing);
    await tester.tap(find.text('Bob Day'));
    await tester.pump();
    await tester.enterText(
        find.widgetWithText(TextField, 'Add a message (optional)'), 'FYI');
    await tester.tap(find.text('Forward to Bob Day'));
    await tester.pumpAndSettle();

    expect(forwarded, [('c2', 'FYI')]);
    expect(find.text('Sent to Bob Day.'), findsOneWidget);
    expect(find.text('Not forwarded: x.pdf'), findsOneWidget);
  });
}
