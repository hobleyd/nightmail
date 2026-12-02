import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:fpdart/fpdart.dart' show Either;
import 'package:html_view/html_view.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../../core/error/failures.dart';
import '../../../domain/entities/chat_video.dart';
import '../cloud_drive_access_prompt.dart';

/// Fetches a message's `<video src>` for the player — the conversation
/// cubit's `video`, which asks the provider's datasource.
typedef ChatVideoLoader = Future<Either<Failure, ChatVideo>> Function(
  String src, {
  required String dir,
  ChatVideoProgress? onProgress,
  Future<void>? cancelled,
});

/// Plays a chat video in NightMail's own player, or — on the web, which has
/// no file system to download to, or without a [load]er — opens [href], the
/// provider's own page for it.
Future<void> playChatVideo(
  BuildContext context, {
  required String src,
  required String title,
  String? href,
  Size? size,
  ChatVideoLoader? load,
}) async {
  if (load == null || kIsWeb || src.isEmpty) {
    await _openExternally(href);
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (_) => ChatVideoPlayer(
      src: src,
      title: title,
      href: href,
      size: size,
      load: load,
    ),
  );
}

Future<void> _openExternally(String? href) async {
  final uri = href == null ? null : Uri.tryParse(href);
  if (uri == null || !(uri.scheme == 'https' || uri.scheme == 'http')) return;
  await launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// A chat video, played by the platform's own web engine (`<video>` in the
/// webview NightMail already ships) — no video plugin, nothing new to run in
/// a sub-window, and the engine's own controls.
///
/// The bytes come through [load]: a file downloaded beside the player page
/// (Slack, Google — their URLs need the token, which a `<video>` cannot
/// send), or a pre-authenticated stream (Teams). The page and the file share
/// one temporary directory, because WebKit's `loadFileURL` only grants read
/// access to the page's own directory; it is deleted when the player closes.
///
/// The header sits *above* the webview, never over it: a native view paints
/// over Flutter, so a button drawn on top of the video could not be pressed.
class ChatVideoPlayer extends StatefulWidget {
  const ChatVideoPlayer({
    super.key,
    required this.src,
    required this.title,
    required this.load,
    this.href,
    this.size,
  });

  final String src;
  final String title;
  final ChatVideoLoader load;

  /// The provider's own page for the video, offered as the way out.
  final String? href;

  /// The video's size when the message says (a Slack poster's), so the
  /// player opens at it — or fitted to the window when that is smaller.
  final Size? size;

  /// The parent of each player's temporary directory.
  static const tempFolder = 'nightmail_chat_video';

  @override
  State<ChatVideoPlayer> createState() => _ChatVideoPlayerState();
}

class _ChatVideoPlayerState extends State<ChatVideoPlayer> {
  final _closed = Completer<void>();
  final _progress = ValueNotifier<(int, int?)>((0, null));
  Directory? _dir;
  String? _error;
  HtmlViewController? _desktop;
  WebViewController? _mobile;

  static bool get _isDesktop =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final parent = Directory(
          '${(await getTemporaryDirectory()).path}/${ChatVideoPlayer.tempFolder}');
      await parent.create(recursive: true);
      unawaited(_sweep(parent));
      final dir = _dir = await parent.createTemp('v');
      if (_closed.isCompleted) return;

      var result = await _fetch(dir);
      if (!mounted) return;
      final failure = result.getLeft().toNullable();
      if (failure is CloudDriveAccessNotGranted) {
        final granted = await askForCloudDriveAccess(
          context,
          failure,
          title: 'Play Teams videos?',
          purpose: 'play this video',
          declinedNotice: 'Access was not granted',
        );
        if (!mounted) return;
        if (!granted) {
          // As the prompt says: declined, the link opens as it always did.
          Navigator.of(context).pop();
          unawaited(_openExternally(widget.href));
          return;
        }
        result = await _fetch(dir);
        if (!mounted) return;
      }
      await result.match(
        (f) async {
          debugPrint('[ChatVideo] ${f.runtimeType}: ${f.message}');
          if (mounted) setState(() => _error = f.message);
        },
        (video) => _show(dir, video),
      );
    } catch (e) {
      debugPrint('[ChatVideo] $e');
      if (mounted) setState(() => _error = 'The video could not be opened');
    }
  }

  Future<Either<Failure, ChatVideo>> _fetch(Directory dir) => widget.load(
        widget.src,
        dir: dir.path,
        onProgress: (received, total) {
          // A late chunk after the player closed lands on a disposed notifier.
          if (!_closed.isCompleted) _progress.value = (received, total);
        },
        cancelled: _closed.future,
      );

  /// Leftovers from a player whose directory could not be deleted on close
  /// (Windows keeps a file the webview had open locked).
  static Future<void> _sweep(Directory parent) async {
    final stale = DateTime.now().subtract(const Duration(hours: 6));
    try {
      await for (final e in parent.list()) {
        if ((await e.stat()).modified.isBefore(stale)) {
          await e.delete(recursive: true);
        }
      }
    } catch (_) {}
  }

  Future<void> _show(Directory dir, ChatVideo video) async {
    final file = video.filePath;
    final source = file != null
        ? Uri.encodeComponent(file.substring(file.lastIndexOf('/') + 1))
        : video.streamUrl!;
    final page = File('${dir.path}/player.html');
    await page.writeAsString(
        playerHtml(source, canOpenOriginal: widget.href != null));
    if (!mounted) return;
    if (_isDesktop) {
      final ctrl = HtmlViewController();
      await ctrl.initialize();
      if (!mounted) {
        unawaited(ctrl.dispose());
        return;
      }
      setState(() => _desktop = ctrl);
      unawaited(ctrl.loadUrl(Uri.file(page.path).toString()));
    } else {
      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(Colors.black);
      setState(() => _mobile = ctrl);
      unawaited(ctrl.loadFile(page.path));
    }
  }

  @override
  void dispose() {
    if (!_closed.isCompleted) _closed.complete();
    _progress.dispose();
    final desktop = _desktop;
    final dir = _dir;
    unawaited(() async {
      await desktop?.dispose();
      try {
        await dir?.delete(recursive: true);
      } catch (_) {
        // Swept by the next player.
      }
    }());
    super.dispose();
  }

  static const _headerHeight = 44.0;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      clipBehavior: Clip.antiAlias,
      backgroundColor: Colors.black,
      child: LayoutBuilder(builder: (context, box) {
        final area = fitVideo(
          widget.size,
          Size(box.maxWidth, box.maxHeight - _headerHeight),
        );
        return SizedBox(
          width: area.width,
          height: area.height + _headerHeight,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Material(
                color: scheme.surfaceContainerHigh,
                child: SizedBox(
                  height: _headerHeight,
                  child: Row(
                    children: [
                      const SizedBox(width: 12),
                      Icon(Icons.movie_outlined,
                          size: 18, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          widget.title,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (widget.href != null)
                        IconButton(
                          icon: const Icon(Icons.open_in_new, size: 18),
                          tooltip: 'Open the original',
                          onPressed: () => _openExternally(widget.href),
                        ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        tooltip: 'Close',
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                      const SizedBox(width: 4),
                    ],
                  ),
                ),
              ),
              Expanded(child: _body()),
            ],
          ),
        );
      }),
    );
  }

  Widget _body() {
    final desktop = _desktop, mobile = _mobile;
    if (desktop != null) return HtmlViewWidget(controller: desktop);
    if (mobile != null) return WebViewWidget(controller: mobile);
    final error = _error;
    const muted = TextStyle(color: Colors.white70, fontSize: 13);
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.videocam_off_outlined,
                  color: Colors.white54, size: 36),
              const SizedBox(height: 12),
              Text(error, style: muted, textAlign: TextAlign.center),
              if (widget.href != null) ...[
                const SizedBox(height: 12),
                TextButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    unawaited(_openExternally(widget.href));
                  },
                  child: const Text('Open the original'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Center(
      child: ValueListenableBuilder<(int, int?)>(
        valueListenable: _progress,
        builder: (context, p, _) {
          final (received, total) = p;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 200,
                child: LinearProgressIndicator(
                  value: total == null || total == 0 ? null : received / total,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                received == 0
                    ? 'Loading…'
                    : total == null
                        ? 'Downloading… ${_mb(received)}'
                        : 'Downloading… ${_mb(received)} of ${_mb(total)}',
                style: muted,
              ),
            ],
          );
        },
      ),
    );
  }

  static String _mb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(bytes < 10 * 1024 * 1024 ? 1 : 0)} MB';
}

/// The player's video area: [video]'s own size, or shrunk to fit [room]
/// keeping its shape; 16:9 up to 960 wide when the size is unknown. Never
/// narrower than leaves the header usable.
@visibleForTesting
Size fitVideo(Size? video, Size room) {
  final v = video == null || video.width <= 0 || video.height <= 0
      ? const Size(960, 540)
      : video;
  final scale = [1.0, room.width / v.width, room.height / v.height]
      .reduce((a, b) => a < b ? a : b);
  final w = v.width * scale, h = v.height * scale;
  return Size(w < 320 && room.width >= 320 ? 320 : w, h);
}

/// The page the webview loads: one `<video>` with the engine's own controls,
/// and a line in place of the picture when the engine cannot decode it (the
/// header's "Open the original" is then the way to watch it).
@visibleForTesting
String playerHtml(String source, {bool canOpenOriginal = false}) {
  final src = source
      .replaceAll('&', '&amp;')
      .replaceAll('"', '&quot;')
      .replaceAll('<', '&lt;');
  return '''<!doctype html>
<html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
html,body{margin:0;height:100%;background:#000;overflow:hidden}
video{display:block;width:100%;height:100%;object-fit:contain;background:#000}
#e{display:none;position:absolute;inset:0;align-items:center;justify-content:center;
color:#bbb;font:14px -apple-system,system-ui,sans-serif;text-align:center;padding:24px}
</style></head>
<body><video src="$src" controls autoplay playsinline></video>
<div id="e">This video's format can't be played here.${canOpenOriginal ? '<br>Use "Open the original" above.' : ''}</div>
<script>
var v=document.querySelector('video');
v.addEventListener('error',function(){v.style.display='none';document.getElementById('e').style.display='flex';});
</script></body></html>
''';
}
