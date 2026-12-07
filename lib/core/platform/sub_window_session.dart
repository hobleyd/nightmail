import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';

import 'app_data_directory.dart';
import 'window_utils.dart';

/// Which of the one-of-a-kind sub-windows were open when NightMail quit, so
/// the next launch opens them again — each where it was left, from its own
/// `WindowBoundsService.forWindowKind` file.
///
/// The main window records the list as it shuts down (both Cmd-Q and its
/// close button go through `_prepareForShutdown`), asking the plugin's
/// registry rather than keeping a list: a sub-window closes on its own and
/// its isolate dies untold. Compose, email-view, event-edit and the
/// reminders window are left out — they belong to one message or moment.
class SubWindowSession {
  const SubWindowSession({
    Future<List<String>> Function()? openTypes,
    Future<void> Function(String type)? open,
  })  : _openTypes = openTypes ?? _registryTypes,
        _open = open ?? _showOrCreate;

  /// The kinds reopened at launch, in the order they are opened.
  static const restorable = ['calendar', 'tasks', 'chat', 'commitments'];

  static const _fileName = 'open_sub_windows';

  final Future<List<String>> Function() _openTypes;
  final Future<void> Function(String type) _open;

  static bool _reopened = false;

  @visibleForTesting
  static void resetForTest() => _reopened = false;

  static Future<List<String>> _registryTypes() async => [
        for (final w in await WindowController.getAll())
          ?subWindowTypeOf(w.arguments),
      ];

  static Future<void> _showOrCreate(String type) async {
    await showOrCreateSubWindow(type);
  }

  Future<File> _file() async {
    final dir = await appDataDirectory();
    return File('${dir.path}/$_fileName');
  }

  /// Writes the restorable sub-windows open now. Best effort: quitting must
  /// never wait on this failing.
  Future<void> record() async {
    try {
      final open = (await _openTypes()).toSet();
      final types = [
        for (final t in restorable)
          if (open.contains(t)) t,
      ];
      debugPrint('[Window] open at quit: ${types.isEmpty ? 'none' : types.join(', ')}');
      await (await _file()).writeAsString(types.join('\n'));
    } catch (e) {
      debugPrint('[Window] open sub-windows not recorded: $e');
    }
  }

  /// Opens what [record] last wrote, once per process: `HomePage.build` runs
  /// on every rebuild, and a window the user closed since must stay closed.
  Future<void> reopen() async {
    if (_reopened) return;
    _reopened = true;
    final List<String> types;
    try {
      final file = await _file();
      if (!await file.exists()) return;
      types = [
        for (final line in await file.readAsLines())
          if (restorable.contains(line.trim())) line.trim(),
      ];
    } catch (_) {
      return;
    }
    // One at a time: each create builds an engine synchronously on the
    // platform's main thread.
    for (final type in types) {
      try {
        debugPrint('[Window] reopening $type');
        await _open(type);
      } catch (e) {
        debugPrint('[Window] $type not reopened: $e');
      }
    }
  }
}
