import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Left;
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/presentation/widgets/chat/chat_message_body.dart';
import 'package:nightmail/presentation/widgets/chat/chat_video_player.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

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

  group('right-clicking a link', () {
    late List<String> copied;
    setUp(() {
      copied = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
    });
    tearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    Future<void> rightClick(WidgetTester tester, String html, String on) async {
      // Inside a SelectionArea, as the conversation renders it: the link
      // must claim the right button before the selection toolbar does.
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SelectionArea(
            child: ChatMessageBody(html: html, style: const TextStyle()),
          ),
        ),
      ));
      await tester.tapOnText(find.textRange.ofSubstring(on),
          buttons: kSecondaryButton);
      await tester.pumpAndSettle();
    }

    testWidgets('offers Open Link and Copy Link, which copies the URL',
        (tester) async {
      await rightClick(tester,
          '<p>see <a href="https://example.com/a?b=1">the doc</a></p>', 'the doc');
      expect(find.text('Open Link'), findsOneWidget);
      await tester.tap(find.text('Copy Link'));
      await tester.pumpAndSettle();
      expect(copied, ['https://example.com/a?b=1']);
    });

    testWidgets('on a mailto: link copies the address alone', (tester) async {
      await rightClick(tester,
          '<a href="mailto:bob%40example.com">Bob</a>', 'Bob');
      await tester.tap(find.text('Copy Email Address'));
      await tester.pumpAndSettle();
      expect(copied, ['bob@example.com']);
    });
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

  group('a <video>', () {
    late Directory temp;
    setUp(() {
      temp = Directory.systemTemp.createTempSync('chat_video_test');
      PathProviderPlatform.instance = _Paths(temp.path);
    });
    tearDown(() => temp.deleteSync(recursive: true));

    Future<void> pumpBody(WidgetTester tester, String html,
        {ChatVideoLoader? loadVideo}) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ChatMessageBody(
            html: html,
            style: const TextStyle(),
            loadImage: (_) async => _png,
            loadVideo: loadVideo,
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('with a poster is the poster with a play badge',
        (tester) async {
      await pumpBody(
          tester,
          '<video src="https://files.slack.com/clip.mp4" title="clip.mp4" '
          'poster="https://files.slack.com/thumb.jpg" width="1280" '
          'height="720"></video>',
          loadVideo: (src, {required dir, onProgress, cancelled}) async =>
              const Left(ServerFailure(message: 'x')));
      final image = tester.widget<ChatImage>(find.byType(ChatImage));
      expect(image.src, 'https://files.slack.com/thumb.jpg');
      expect(image.onPlay, isNotNull);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    });

    testWidgets('without one is a tile with its name', (tester) async {
      await pumpBody(
          tester, '<video src="gchat-media:R" title="clip.mp4"></video>',
          loadVideo: (src, {required dir, onProgress, cancelled}) async =>
              const Left(ServerFailure(message: 'x')));
      expect(find.byType(ChatVideoTile), findsOneWidget);
      expect(find.text('clip.mp4'), findsOneWidget);
    });

    testWidgets('with nothing to play and nowhere to go reads [video: name]',
        (tester) async {
      await pumpBody(
          tester, '<video src="gchat-media:R" title="clip.mp4"></video>');
      expect(find.byType(ChatVideoTile), findsNothing);
      final text = tester.widget<Text>(find.byType(Text).first);
      expect(text.textSpan!.toPlainText(), contains('[video: clip.mp4]'));
    });

    testWidgets('a tap opens the player, which asks for it in a directory '
        'of its own and offers the original when it cannot', (tester) async {
      final asked = <(String, String)>[];
      await pumpBody(
          tester,
          '<video src="https://files.slack.com/clip.mp4" title="clip.mp4" '
          'data-href="https://x.slack.com/files/U1/F1/clip.mp4"></video>',
          loadVideo: (src, {required dir, onProgress, cancelled}) async {
        asked.add((src, dir));
        expect(Directory(dir).existsSync(), isTrue);
        return const Left(ServerFailure(message: 'The video is gone'));
      });
      // Real file I/O: let it run, then let its callbacks land, in turn.
      Future<void> settleIo() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
      }

      await tester.tap(find.byType(ChatVideoTile));
      await settleIo();
      expect(find.byType(ChatVideoPlayer), findsOneWidget);
      expect(asked.single.$1, 'https://files.slack.com/clip.mp4');
      expect(asked.single.$2,
          startsWith('${temp.path}/${ChatVideoPlayer.tempFolder}/'));
      expect(find.text('The video is gone'), findsOneWidget);
      expect(find.text('Open the original'), findsOneWidget);

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      await settleIo();
      expect(find.byType(ChatVideoPlayer), findsNothing);
      expect(Directory(asked.single.$2).existsSync(), isFalse,
          reason: 'the player removes its directory on close');
    });
  });

  test('the player opens at the video\'s size, or fitted to the window', () {
    expect(fitVideo(const Size(640, 360), const Size(1000, 800)),
        const Size(640, 360));
    final big = fitVideo(const Size(3840, 2160), const Size(1000, 800));
    expect(big.width, closeTo(1000, 0.01));
    expect(big.height, closeTo(562.5, 0.01));
    expect(fitVideo(null, const Size(2000, 2000)), const Size(960, 540));
  });

  test('the player page escapes its source and plays with controls', () {
    final html = playerHtml('a"b.mp4');
    expect(html, contains('<video src="a&quot;b.mp4" controls'));
    expect(html, isNot(contains('Open the original')));
    expect(playerHtml('v.mp4', canOpenOriginal: true),
        contains('Open the original'));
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

  testWidgets('a table wider than the bubble shows a scrollbar to drag',
      (tester) async {
    final wide = [for (var i = 0; i < 12; i++) '<td>Column number $i</td>'];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 300,
          child: ChatMessageBody(
            html: '<table><tr>${wide.join()}</tr></table>',
            style: const TextStyle(),
          ),
        ),
      ),
    ));
    // The thumb fades in once the table knows it overflows.
    await tester.pumpAndSettle();
    final bar = tester.widget<Scrollbar>(find.byType(Scrollbar));
    expect(bar.thumbVisibility, isTrue);
    final scroll = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView));
    expect(scroll.controller!.position.maxScrollExtent, greaterThan(0));
    expect(scroll.padding, const EdgeInsets.only(bottom: 12));
    // Dragging the thumb with a mouse reveals the columns past the edge.
    final box = tester.getRect(find.byType(SingleChildScrollView));
    await tester.dragFrom(Offset(box.left + 10, box.bottom - 3),
        const Offset(100, 0), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(scroll.controller!.offset, greaterThan(0));
  }, variant: const TargetPlatformVariant(
      {TargetPlatform.macOS, TargetPlatform.android}));
}

/// A 1×1 transparent PNG.
final _png = Uint8List.fromList(base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.temp);
  final String temp;

  @override
  Future<String?> getTemporaryPath() async => temp;
}
