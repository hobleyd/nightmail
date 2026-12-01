import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/presentation/widgets/chat/chat_message_body.dart';

/// Chat bodies are rendered as text, not in a webview: markup becomes style,
/// images are fetched only through the loader the conversation gives (never
/// by the renderer itself), and only http(s)/mailto links are tappable.
void main() {
  Future<TextSpan> render(WidgetTester tester, String html) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(html: html, style: const TextStyle()),
      ),
    ));
    final text = tester.widget<Text>(find.byType(Text));
    return text.textSpan! as TextSpan;
  }

  List<TextSpan> leaves(InlineSpan span) {
    final out = <TextSpan>[];
    span.visitChildren((s) {
      if (s is TextSpan && s.text != null) out.add(s);
      return true;
    });
    return out;
  }

  testWidgets('bold, mentions and entities', (tester) async {
    final span = await render(
        tester, '<p>Hi <at id="0">Bob</at>, <b>ship</b> it &amp; go</p>');
    final parts = leaves(span);
    expect(parts.map((p) => p.text).join(), 'Hi @Bob, ship it & go');
    final bold = parts.firstWhere((p) => p.text == 'ship');
    expect(bold.style?.fontWeight, FontWeight.w700);
  });

  testWidgets('without a loader images are not fetched; emoji keep their alt', (tester) async {
    final span = await render(tester,
        'a<img src="https://tracker.example/x.png">b<img alt="😀" src="x">');
    expect(leaves(span).map((p) => p.text).join(), 'a[image]b😀');
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('only http(s) and mailto links are tappable', (tester) async {
    final span = await render(tester,
        '<a href="https://example.com">ok</a> <a href="javascript:x()">bad</a>');
    final parts = leaves(span);
    expect(parts.firstWhere((p) => p.text == 'ok').recognizer,
        isA<TapGestureRecognizer>());
    expect(parts.firstWhere((p) => p.text == 'bad').recognizer, isNull);
  });

  testWidgets('script and style contents are dropped', (tester) async {
    final span = await render(
        tester, '<style>p{}</style><script>alert(1)</script><p>text</p>');
    expect(leaves(span).map((p) => p.text).join(), 'text');
  });

  testWidgets('with a loader an image is fetched by its src and shown',
      (tester) async {
    final asked = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<p>look<img src="https://graph/x/\$value" width="400" '
              'height="200"><img alt="😀" itemtype="http://schema.skype.com/Emoji" src="e"></p>',
          style: const TextStyle(),
          loadImage: (src) async {
            asked.add(src);
            return _png;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(asked, ['https://graph/x/\$value']);
    expect(find.byType(ChatImage), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('a GIF with a short alt is still a picture, not an emoji',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://media.giphy.com/x.gif" alt="GIF">'
              '<img src="https://media.giphy.com/y.gif" alt="lol">',
          style: const TextStyle(),
          loadImage: (_) async => _png,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(ChatImage), findsNWidgets(2));
  });

  testWidgets('an image the loader cannot fetch reads [image]',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://x/y" alt="chart.png">',
          style: const TextStyle(),
          loadImage: (_) async => null,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('[image: chart.png]'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('a video is its poster with a play badge, opening its page',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://files.slack.com/poster.jpg" alt="clip.mp4" '
              'data-video-href="https://x.slack.com/files/U1/F1/clip.mp4" '
              'width="1280" height="720">',
          style: const TextStyle(),
          loadImage: (_) async => _png,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final image = tester.widget<ChatImage>(find.byType(ChatImage));
    expect(image.videoHref, 'https://x.slack.com/files/U1/F1/clip.mp4');
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byTooltip('Play clip.mp4'), findsOneWidget);
  });

  testWidgets('tapping a thumbnail opens the original, fitted to the window',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final loaded = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://files.slack.com/thumb.png" alt="big.png" '
              'data-full-src="https://files.slack.com/big.png" '
              'width="4000" height="2000">',
          style: const TextStyle(),
          loadImage: (src) async {
            loaded.add(src);
            return _png;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(loaded, ['https://files.slack.com/thumb.png']);
    await tester.tap(find.byType(ChatImage));
    await tester.pumpAndSettle();
    expect(loaded.last, 'https://files.slack.com/big.png');
    final viewer = find.byType(ChatImageViewer);
    final shown = tester.getSize(find.descendant(
        of: viewer, matching: find.byType(Image)));
    // 4000×2000 into 1000×800 less the 16px inset: as wide as the window.
    expect(shown, const Size(968, 484));
  });

  testWidgets('a smaller original opens at its own size', (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://files.slack.com/thumb.png" alt="s.png" '
              'data-full-src="https://files.slack.com/s.png" '
              'width="600" height="400">',
          style: const TextStyle(),
          loadImage: (_) async => _png,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ChatImage));
    await tester.pumpAndSettle();
    expect(
        tester.getSize(find.descendant(
            of: find.byType(ChatImageViewer), matching: find.byType(Image))),
        const Size(600, 400));
  });

  testWidgets('a video link that is not http(s) is just a picture',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://x/p.jpg" alt="v" '
              'data-video-href="javascript:alert(1)">',
          style: const TextStyle(),
          loadImage: (_) async => _png,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.widget<ChatImage>(find.byType(ChatImage)).videoHref, isNull);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
  });

  testWidgets('a video whose poster will not load reads [video: name]',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img src="https://x/p.jpg" alt="clip.mp4" '
              'data-video-href="https://x.slack.com/files/F1">',
          style: const TextStyle(),
          loadImage: (_) async => null,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('[video: clip.mp4]'), findsOneWidget);
  });

  testWidgets('a workspace emoji is a picture the size of the text',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: 'yes <img data-emoji="1" src="https://e/p.gif" alt=":pp:">',
          style: const TextStyle(fontSize: 20),
          loadImage: (_) async => _png,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final emoji = tester.widget<ChatEmojiImage>(find.byType(ChatEmojiImage));
    expect(emoji.size, 27, reason: '1.35 × the text');
    expect(find.byType(ChatImage), findsNothing,
        reason: 'not a picture to open full size');
    expect(tester.getSize(find.byType(Image)), const Size(27, 27));
  });

  testWidgets('a workspace emoji that will not load reads its :name:',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<img data-emoji="1" src="https://e/p.gif" alt=":pp:">',
          style: const TextStyle(),
          loadImage: (_) async => null,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text(':pp:'), findsOneWidget);
  });

  _tables();
}

void _tables() {
  testWidgets('a table is a grid of cells, header bold, text around it kept',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: ChatMessageBody(
          html: '<div>Before</div><table><tbody><tr><th>Name</th><th>Qty</th>'
              '</tr><tr><td><b>Jake</b></td><td>3</td></tr>'
              '<tr><td>Only one</tr></tbody></table><div>After</div>',
          style: TextStyle(),
        ),
      ),
    ));
    final table = tester.widget<Table>(find.byType(Table));
    expect(table.children, hasLength(3));
    // A short row is padded so every row has the same cells.
    expect(table.children.every((r) => r.children.length == 2), isTrue);
    expect(find.text('Name', findRichText: true), findsOneWidget);
    expect(find.text('Only one', findRichText: true), findsOneWidget);
    final outer = tester.widget<Text>(find.byType(Text).first);
    final all = outer.textSpan!.toPlainText();
    expect(all, contains('Before'));
    expect(all, contains('After'));
    expect(all, isNot(contains('Name')));
  });
}

/// A 1×1 transparent PNG.
final _png = Uint8List.fromList(base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
