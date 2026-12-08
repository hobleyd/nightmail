import 'package:flutter/services.dart';

const _channel = MethodChannel('au.com.sharpblue.nightmail/clipboard');

/// The HTML version of what is on the clipboard (the fragment that was
/// copied), or null when there is none or the platform cannot say. Flutter's
/// `Clipboard` reads plain text only. Answered by `readHtml` on the channel
/// `readClipboardImage` uses: `MainFlutterWindow.swift`,
/// `windows/runner/clipboard_channel.cpp` (`HTML Format`) and
/// `linux/runner/clipboard_channel.cc` (`text/html`). Mobile has no handler.
Future<String?> readClipboardHtml() async {
  try {
    final html = await _channel.invokeMethod<String>('readHtml');
    return html == null || html.isEmpty ? null : html;
  } catch (_) {
    return null;
  }
}
