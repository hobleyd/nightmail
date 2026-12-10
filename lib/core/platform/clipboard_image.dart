import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('au.com.sharpblue.nightmail/clipboard');

/// A picture on the clipboard, as [readClipboardImage] finds it.
typedef ClipboardImage = ({
  Uint8List bytes,
  String mimeType,
  String name,
  int? width,
  int? height,
});

/// The picture on the clipboard, or null when a paste there is text (or
/// nothing). The runner decides — `MainFlutterWindow.swift`,
/// `windows/runner/clipboard_image.cpp`, `linux/runner/clipboard_image.cc`
/// — so a copied paragraph from Word, which carries a picture of itself
/// too, still pastes as text. Mobile has no handler: a paste there is
/// always text.
Future<ClipboardImage?> readClipboardImage() async {
  try {
    final r = await _channel.invokeMethod<Map<dynamic, dynamic>>('readImage');
    final bytes = r?['bytes'];
    if (r == null || bytes is! Uint8List || bytes.isEmpty) return null;
    return (
      bytes: bytes,
      mimeType: r['mimeType'] as String? ?? 'image/png',
      name: r['name'] as String? ?? 'image.png',
      width: (r['width'] as num?)?.toInt(),
      height: (r['height'] as num?)?.toInt(),
    );
  } catch (_) {
    return null;
  }
}

/// Whether this platform's runner can put pictures and files on the
/// clipboard ([writeClipboardImage], [writeClipboardFiles]): the desktops.
/// Mobile has no handler.
bool get canWriteClipboardAttachments => switch (defaultTargetPlatform) {
      TargetPlatform.macOS ||
      TargetPlatform.windows ||
      TargetPlatform.linux =>
        !kIsWeb,
      _ => false,
    };

/// Puts the picture in [bytes] (PNG, JPEG, GIF — anything the platform
/// decodes) on the clipboard as a picture, so a paste into another app (or
/// a NightMail composer) gives the image. False when the runner could not
/// decode it or has no handler.
Future<bool> writeClipboardImage(Uint8List bytes) async {
  try {
    return await _channel
            .invokeMethod<bool>('writeImage', {'bytes': bytes}) ??
        false;
  } catch (e) {
    debugPrint('[Clipboard] writeImage ${e.runtimeType}');
    return false;
  }
}

/// Puts the files at [paths] on the clipboard as files, as Finder's or
/// Explorer's Copy does: a paste into a folder copies them, a paste into a
/// mail or chat attaches them.
Future<bool> writeClipboardFiles(List<String> paths) async {
  if (paths.isEmpty) return false;
  try {
    return await _channel
            .invokeMethod<bool>('writeFiles', {'paths': paths}) ??
        false;
  } catch (e) {
    debugPrint('[Clipboard] writeFiles ${e.runtimeType}');
    return false;
  }
}
