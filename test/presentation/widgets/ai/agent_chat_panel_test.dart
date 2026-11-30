import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/presentation/blocs/ai/agent_chat_cubit.dart';
import 'package:nightmail/presentation/blocs/ai/ai_folder_chat_state.dart';
import 'package:nightmail/presentation/widgets/ai/agent_chat_panel.dart';

class _TestCubit extends AgentChatCubit {
  void show(AiFolderChatState state) => emit(state);
}

void main() {
  testWidgets('an assistant reply can be selected and copied', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    final cubit = _TestCubit();
    addTearDown(cubit.close);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 400,
          height: 600,
          child: AgentChatPanel(
            cubit: cubit,
            onSend: (_) {},
            onClose: () {},
            toolCardBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    ));
    await tester.pump();

    const reply = 'Copyable reply';
    cubit.show(const AiFolderChatState(messages: [
      AiTextMessage(id: 'u1', isUser: true, text: 'Hello'),
      AiTextMessage(id: 'a1', isUser: false, text: reply),
    ]));
    // Let the kit's word-by-word reveal finish.
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    final text = find.textContaining(reply, findRichText: true).last;
    expect(text, findsOneWidget);
    expect(
      find.ancestor(of: text, matching: find.byType(SelectionArea)),
      findsOneWidget,
    );

    // Drag across the reply, then Cmd/Ctrl+C.
    final rect = tester.getRect(text);
    final gesture = await tester.startGesture(
      rect.centerLeft + const Offset(1, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await gesture.moveTo(rect.centerRight - const Offset(1, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump();

    final isApple = defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS;
    final modifier =
        isApple ? LogicalKeyboardKey.meta : LogicalKeyboardKey.control;
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(modifier);
    await tester.pump();

    expect(copied, isNotNull);
    expect(copied, contains('Copyable'));
  });
}
