import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/presentation/widgets/chat/chat_panel.dart';

void main() {
  Future<void> pump(WidgetTester tester, {required bool phone}) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatPaneColumn(
          phone: phone,
          list: const SizedBox(
              height: 200, child: TextField(key: Key('search'))),
          handle: const SizedBox(height: 8, child: Text('handle')),
          bar: const Text('bar'),
          separator: const Divider(height: 1),
          conversation: Column(
            children: [
              Expanded(
                child: ListView(
                  key: const Key('history'),
                  children: [
                    for (var i = 0; i < 60; i++) Text('message $i'),
                  ],
                ),
              ),
              const TextField(key: Key('composer')),
            ],
          ),
        ),
      ),
    ));
  }

  void keyboard(WidgetTester tester, {required bool up}) {
    tester.view.viewInsets =
        up ? const FakeViewPadding(bottom: 300) : FakeViewPadding.zero;
  }

  bool listShown(WidgetTester tester) =>
      find.byKey(const Key('search')).hitTestable().evaluate().isNotEmpty;

  bool composerFocused(WidgetTester tester) => tester
      .widget<EditableText>(find.descendant(
          of: find.byKey(const Key('composer')),
          matching: find.byType(EditableText)))
      .focusNode
      .hasFocus;

  tearDown(() {
    TestWidgetsFlutterBinding.instance.platformDispatcher.views.first
        .resetViewInsets();
  });

  testWidgets('on a phone the list steps aside while the keyboard is up for '
      'the conversation, and a drag of the messages brings it back',
      (tester) async {
    await pump(tester, phone: true);
    expect(listShown(tester), isTrue);

    await tester.tap(find.byKey(const Key('composer')));
    keyboard(tester, up: true);
    await tester.pumpAndSettle();
    expect(composerFocused(tester), isTrue);
    expect(listShown(tester), isFalse);
    expect(find.text('bar'), findsOneWidget);

    // The drag lets go of the box; the system then lowers the keyboard.
    await tester.drag(find.byKey(const Key('history')), const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(composerFocused(tester), isFalse);
    expect(listShown(tester), isTrue,
        reason: 'not composing any more, so the list is back at once');
    keyboard(tester, up: false);
    await tester.pumpAndSettle();
    expect(listShown(tester), isTrue);
  });

  testWidgets('on a phone the keyboard for the list\'s own search leaves the '
      'list where it is', (tester) async {
    await pump(tester, phone: true);
    await tester.tap(find.byKey(const Key('search')));
    keyboard(tester, up: true);
    await tester.pumpAndSettle();
    expect(listShown(tester), isTrue);
  });

  testWidgets('beside a hardware keyboard the list stays', (tester) async {
    await pump(tester, phone: false);
    await tester.tap(find.byKey(const Key('composer')));
    keyboard(tester, up: true);
    await tester.pumpAndSettle();
    expect(listShown(tester), isTrue);
  });
}
