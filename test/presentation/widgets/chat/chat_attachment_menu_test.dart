import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/presentation/widgets/chat/chat_file_row.dart';
import 'package:nightmail/presentation/widgets/chat/chat_message_body.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _Temp extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Temp(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

/// A chat picture's and a chat file's right-click menus: Open, Copy, Save
/// As… — Copy hands the picture (the original, not Slack's thumbnail) or
/// the written file to the runner's clipboard channel.
void main() {
  const channel = MethodChannel('au.com.sharpblue.nightmail/clipboard');
  final calls = <MethodCall>[];

  final desktop = TargetPlatformVariant.only(TargetPlatform.macOS);
  final desktops = TargetPlatformVariant(
      {TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux});

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  /// Lets the picture decode (real async work), or it lays out at 0×0.
  Future<void> decoded(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
  }

  Future<void> rightClick(WidgetTester tester, Finder target,
      {int hold = 150}) async {
    final gesture = await tester.startGesture(tester.getCenter(target),
        kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    // Held past the tap-down deadline, as a real click often is.
    await tester.pump(Duration(milliseconds: hold));
    await gesture.up();
    await tester.pumpAndSettle();
  }

  testWidgets('right-click on a picture inside a SelectionArea offers its '
      'own menu; Copy Image copies the original', (tester) async {
    final asked = <String>[];
    final big = Uint8List.fromList([..._png, 0]);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SelectionArea(
          child: ChatMessageBody(
            html: '<p>look<img src="https://files.slack.com/thumb.png" '
                'data-full-src="https://files.slack.com/big.png" '
                'alt="cat.png" width="40" height="40"></p>',
            style: const TextStyle(),
            loadImage: (src) async {
              asked.add(src);
              return src.contains('big') ? big : _png;
            },
          ),
        ),
      ),
    ));
    await decoded(tester);
    await rightClick(tester, find.byType(Image));

    expect(find.text('Open Image'), findsOneWidget);
    expect(find.text('Copy Image'), findsOneWidget);
    expect(find.text('Save Image As…'), findsOneWidget);
    // The SelectionArea's own Copy / Select All toolbar stayed shut.
    expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);

    await tester.tap(find.text('Copy Image'));
    await tester.pumpAndSettle();
    expect(asked, contains('https://files.slack.com/big.png'));
    expect(calls.single.method, 'writeImage');
    expect((calls.single.arguments as Map)['bytes'], big);
  }, variant: desktops);

  testWidgets('right-click in the full-size viewer copies the original; no '
      'Open there', (tester) async {
    final big = Uint8List.fromList([..._png, 1]);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://files.slack.com/thumb.png" '
              'data-full-src="https://files.slack.com/big.png" '
              'width="40" height="40">',
          style: const TextStyle(),
          loadImage: (src) async => src.contains('big') ? big : _png,
        ),
      ),
    ));
    await decoded(tester);
    await tester.tap(find.byType(Image));
    await decoded(tester);
    final viewer = find.descendant(
        of: find.byType(ChatImageViewer), matching: find.byType(Image));
    await rightClick(tester, viewer.first);
    expect(find.text('Open Image'), findsNothing);
    await tester.tap(find.text('Copy Image'));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'writeImage');
    expect((calls.single.arguments as Map)['bytes'], big);
  }, variant: desktop);

  testWidgets('a refused picture is retried as a PNG, then as the thumbnail',
      (tester) async {
    final answers = [false, true];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return answers.removeAt(0);
    });
    final original = Uint8List.fromList([1, 2, 3]); // nothing decodes it
    await tester.pumpWidget(MaterialApp(home: Builder(
      builder: (context) => TextButton(
        onPressed: () => copyChatImage(context, original, fallback: _png),
        child: const Text('go'),
      ),
    )));
    await tester.runAsync(() async {
      await tester.tap(find.text('go'));
      for (var i = 0; i < 50 && calls.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    // Flutter could not re-encode garbage either, so: original, thumbnail.
    expect([for (final c in calls) (c.arguments as Map)['bytes']],
        [original, _png]);
  }, variant: desktop);

  testWidgets('right-click on a file offers Open, Copy and Save As…; Copy '
      'puts the written file on the clipboard', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('chat_attachment_menu');
    addTearDown(() => tmp.deleteSync(recursive: true));
    PathProviderPlatform.instance = _Temp(tmp.path);
    const file = ChatFile(
      name: 'brief.pdf',
      src: 'https://files.slack.com/files-pri/T1-F1/download/brief.pdf',
      mimeType: 'application/pdf',
    );
    final copied = <List<String>>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SelectionArea(
          child: ChatFileRow(
          file: file,
          load: (_) async =>
              Right<Failure, Uint8List>(Uint8List.fromList([37, 80, 68, 70])),
          copyFiles: (paths) async {
            copied.add(paths);
            return true;
          },
        ),
        ),
      ),
    ));
    await rightClick(tester, find.text('brief.pdf'));
    expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);
    expect(find.text('Open'), findsOneWidget);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Save As…'), findsOneWidget);

    await tester.tap(find.text('Copy'));
    // The menu closes, then the file is written (real I/O) and copied.
    for (var i = 0; i < 50 && copied.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    expect(copied, hasLength(1));
    expect(copied.single.single, endsWith('/brief.pdf'));
    expect(File(copied.single.single).readAsBytesSync(), [37, 80, 68, 70]);
  }, variant: desktops);

  testWidgets('Linux copies too; a phone has no right-click menu',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://x/y.png" width="40" height="40">',
          style: const TextStyle(),
          loadImage: (_) async => _png,
        ),
      ),
    ));
    await decoded(tester);
    await rightClick(tester, find.byType(Image));
    expect(find.text('Copy Image'), findsOneWidget);
    await tester.tapAt(Offset.zero);
    await tester.pumpAndSettle();

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatFileRow(
          file: const ChatFile(name: 'a.pdf', src: 's'),
          load: (_) async => Right<Failure, Uint8List>(Uint8List(0)),
        ),
      ),
    ));
    // A phone long-presses to save through the share sheet; there is no
    // right-click menu at all.
    await rightClick(tester, find.text('a.pdf'));
    expect(find.text('Copy'), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  test('Save Image As… names the picture from its alt and its bytes', () {
    expect(chatImageFileName('cat.png', _png), 'cat.png');
    expect(chatImageFileName('Screenshot 3.14.05 pm.jpeg', _png),
        'Screenshot 3.14.05 pm.png');
    expect(chatImageFileName('lol', Uint8List.fromList([0x47, 0x49, 0x46, 0x38])),
        'image.gif');
    expect(chatImageFileName('', Uint8List.fromList([0xFF, 0xD8, 0xFF, 0])),
        'image.jpg');
    expect(chatImageFileName('a/b.png', _png), 'a_b.png');
  });
}
