import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/presentation/widgets/app_text_shortcuts.dart';

void main() {
  Future<TextEditingController> pumpField(WidgetTester tester) async {
    final controller = TextEditingController();
    await tester.pumpWidget(MaterialApp(
      shortcuts: appShortcuts,
      home: Scaffold(body: TextField(
          controller: controller, autofocus: true, maxLines: null)),
    ));
    await tester.pump();
    return controller;
  }

  Future<void> ctrlU(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyU);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  testWidgets('Ctrl+U deletes back to the start of the line', (tester) async {
    final controller = await pumpField(tester);
    controller.value = const TextEditingValue(
      text: 'first line\nsecond line',
      selection: TextSelection.collapsed(offset: 18), // after "second "
    );
    await tester.pump();

    await ctrlU(tester);

    expect(controller.text, 'first line\nline');
    expect(controller.selection, const TextSelection.collapsed(offset: 11));
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('keeps Flutter\'s default shortcuts', (tester) async {
    for (final entry in WidgetsApp.defaultShortcuts.entries) {
      expect(appShortcuts[entry.key], entry.value);
    }
  });
}
