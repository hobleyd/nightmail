import 'dart:convert';
import 'dart:io' hide Platform;

import 'package:flutter/material.dart';
import 'package:screen_retriever/screen_retriever.dart';

import '../../core/platform/app_data_directory.dart';
import '../platform/platform.dart';

/// Returned by [WindowBoundsService.loadValidatedBounds].
class WindowRestoreState {
  const WindowRestoreState({
    this.bounds,
    this.fullScreen = false,
    this.maximized = false,
    this.displayBounds,
  });

  /// Saved window rect. Null when [fullScreen] or [maximized] is true.
  final Rect? bounds;

  /// Window was in macOS full-screen (Space) mode when last saved.
  final bool fullScreen;

  /// Window was in zoomed/maximized state when last saved.
  final bool maximized;

  /// Visible rect of the display this state was saved on. Set for the
  /// [fullScreen] and [maximized] cases (where [bounds] is null) so the
  /// caller can move the window onto the correct monitor before
  /// maximizing / going full-screen — otherwise the OS applies those
  /// states on whichever default monitor it placed the window at launch.
  final Rect? displayBounds;
}

/// The compose window's saved geometry: one instance shared by `main()`, which
/// restores it as a compose window opens, and the window itself, which records
/// it — so the reader and the writer cannot drift onto different files.
const composeWindowBounds = WindowBoundsService.forWindowKind('compose');

/// The meeting/event edit window's saved geometry, shared between `main()` and
/// the window the same way [composeWindowBounds] is.
const eventEditWindowBounds = WindowBoundsService.forWindowKind('event_edit');

/// The detached Commitments window's saved geometry, shared between `main()`
/// and the window the same way [composeWindowBounds] is. It opens sized to
/// the screen it was launched from until the user has left it somewhere.
const commitmentsWindowBounds =
    WindowBoundsService.forWindowKind('commitments');

/// The Calendar, Tasks and Chat windows' saved geometry, shared between
/// `main()` and `SubWindowGeometry` the same way. Like Commitments, these are
/// reopened at launch where they were left (`SubWindowSession`).
const calendarWindowBounds = WindowBoundsService.forWindowKind('calendar');
const tasksWindowBounds = WindowBoundsService.forWindowKind('tasks');
const chatWindowBounds = WindowBoundsService.forWindowKind('chat');

class WindowBoundsService {
  /// The main window's geometry.
  const WindowBoundsService() : _boundsFile = 'window_bounds.json';

  /// The geometry of a *kind* of sub-window (`'compose'`, …) — one file per
  /// kind rather than one namespace inside the main window's, so a sub-window
  /// and the main window saving at the same moment cannot read each other's
  /// half-written file. Two windows of the same kind still share a file, which
  /// is the intent: the last one moved is the one the next one should open at.
  const WindowBoundsService.forWindowKind(String kind)
      : _boundsFile = 'window_bounds_$kind.json';

  final String _boundsFile;

  static const double _minTitleBarOverlap = 100.0;
  static const double _titleBarHeight = 40.0;

  Future<File> _file() async {
    final dir = await appDataDirectory();
    return File('${dir.path}/$_boundsFile');
  }

  // ── Public API ───────────────────────────────────────────────────────────

  /// Returns the best restore state given currently connected displays, or
  /// null to let the platform use its default position/size.
  ///
  /// Selection priority: most recently saved entry first (falling back to
  /// external-before-built-in only to break exact-timestamp ties), so a
  /// stale save from a display that hasn't been used in months can't
  /// outrank the position the window was actually last closed at.
  /// The first candidate (in that order) whose state is restorable wins:
  ///   - fullScreen / maximized entries: pass if the display is connected.
  ///   - Normal entries: pass if the title bar is reachable on-screen.
  Future<WindowRestoreState?> loadValidatedBounds() async {
    try {
      final displays = await screenRetriever.getAllDisplays();
      final saved = await _loadMap();

      // Build candidates: per display, try exact key first then resolution
      // fallback. The fallback handles the case where the OS-assigned device
      // path (e.g. \\.\DISPLAY2 on Windows) changes between sessions due to
      // docking-station re-enumeration or a monitor being reconnected.
      final candidates = <(Display, _DisplayEntry)>[];
      final usedEntries = <_DisplayEntry>{};
      for (final display in displays) {
        // 1. Exact key match.
        final exactEntry = saved[_displayKey(display)];
        if (exactEntry != null && !usedEntries.contains(exactEntry)) {
          candidates.add((display, exactEntry));
          usedEntries.add(exactEntry);
          continue;
        }
        // 2. Resolution-based fallback (newest saves at the end of the map,
        //    iterate in reverse so the most-recent save wins).
        final sizeKey = _sizeKey(display);
        for (final e in saved.entries.toList().reversed) {
          if (usedEntries.contains(e.value)) continue;
          if (!e.key.endsWith('_$sizeKey')) continue;
          // Validate the saved bounds are actually visible in the current
          // display layout before accepting the fallback match.
          final b = e.value.bounds;
          if (b != null && !_isTitleBarReachable(b, displays)) continue;
          candidates.add((display, e.value));
          usedEntries.add(e.value);
          break;
        }
      }

      if (candidates.isEmpty) return null;

      // Most recently saved entry wins — this reflects whichever display the
      // window actually last lived on. Ties (e.g. legacy entries with no
      // timestamp) fall back to external-before-built-in.
      candidates.sort((a, b) {
        final byRecency = b.$2.savedAt.compareTo(a.$2.savedAt);
        if (byRecency != 0) return byRecency;
        return (_isLikelyBuiltIn(a.$1) ? 1 : 0) -
            (_isLikelyBuiltIn(b.$1) ? 1 : 0);
      });

      for (final (display, entry) in candidates) {
        if (entry.fullScreen) {
          return WindowRestoreState(
            fullScreen: true,
            displayBounds: _visibleRect(display),
          );
        }
        if (entry.maximized) {
          return WindowRestoreState(
            maximized: true,
            displayBounds: _visibleRect(display),
          );
        }
        if (entry.bounds != null &&
            _isTitleBarReachable(entry.bounds!, displays)) {
          return WindowRestoreState(bounds: entry.bounds!);
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Saves the window state keyed to the display the window centre falls on.
  ///
  /// [bounds] must always be supplied (even in special states) so the correct
  /// display key can be derived. The bounds are only persisted when the window
  /// is in normal (non-maximized, non-fullscreen) state.
  Future<void> saveBounds(
    Rect bounds, {
    bool fullScreen = false,
    bool maximized = false,
  }) async {
    try {
      final displays = await screenRetriever.getAllDisplays();
      final display = _displayForBounds(bounds, displays);
      if (display == null) return;

      final saved = await _loadMap();
      saved[_displayKey(display)] = _DisplayEntry(
        bounds: (fullScreen || maximized) ? null : bounds,
        fullScreen: fullScreen,
        maximized: maximized,
        savedAt: DateTime.now().millisecondsSinceEpoch,
      );
      await _saveMap(saved);
    } catch (_) {}
  }

  // ── Storage ──────────────────────────────────────────────────────────────

  Future<Map<String, _DisplayEntry>> _loadMap() async {
    try {
      final file = await _file();
      if (!await file.exists()) return {};
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map<String, dynamic>) return {};
      final result = <String, _DisplayEntry>{};
      for (final entry in raw.entries) {
        final v = entry.value;
        if (v is! Map<String, dynamic>) continue;
        Rect? bounds;
        if (v['x'] != null) {
          bounds = Rect.fromLTWH(
            (v['x'] as num).toDouble(),
            (v['y'] as num).toDouble(),
            (v['width'] as num).toDouble(),
            (v['height'] as num).toDouble(),
          );
        }
        result[entry.key] = _DisplayEntry(
          bounds: bounds,
          fullScreen: v['fullScreen'] as bool? ?? false,
          maximized: v['maximized'] as bool? ?? false,
          savedAt: (v['savedAt'] as num?)?.toInt() ?? 0,
        );
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveMap(Map<String, _DisplayEntry> map) async {
    try {
      final file = await _file();
      await file.writeAsString(jsonEncode({
        for (final e in map.entries)
          e.key: {
            if (e.value.bounds != null) ...{
              'x': e.value.bounds!.left,
              'y': e.value.bounds!.top,
              'width': e.value.bounds!.width,
              'height': e.value.bounds!.height,
            },
            'fullScreen': e.value.fullScreen,
            'maximized': e.value.maximized,
            'savedAt': e.value.savedAt,
          },
      }));
    } catch (_) {}
  }

  // ── Display helpers ──────────────────────────────────────────────────────

  /// Stable per-display key: identifier + (optional position) + native resolution.
  ///
  /// macOS:   name = NSScreen.localizedName (stable, descriptive)
  /// Linux:   id   = "" always; name = EDID model from gdk_monitor_get_model
  /// Windows: screen_retriever returns the VOLATILE device path (e.g.
  ///          "\\.\DISPLAY2") as display.name and the STABLE hardware
  ///          DeviceID (PnP instance path) as display.id.  On Windows we
  ///          therefore prefer id over name.
  ///
  /// When two displays share the same identifier and resolution (identical
  /// monitors), their visiblePosition is appended to disambiguate them.
  /// The fallback lookup in [loadValidatedBounds] uses `endsWith('_WxH')`
  /// which still matches both the legacy format (name_WxH) and the new
  /// format (name_PxPy_WxH).
  static String _displayKey(Display display) {
    final String identifier;
    if (Platform.isWindows) {
      identifier = display.id.isNotEmpty ? display.id : (display.name ?? '');
    } else {
      identifier =
          (display.name?.isNotEmpty == true) ? display.name! : display.id;
    }
    final sizeKey = _sizeKey(display);
    final pos = display.visiblePosition;
    if (pos != null) {
      final px = pos.dx.toInt();
      final py = pos.dy.toInt();
      return '${identifier}_${px}x${py}_$sizeKey';
    }
    return '${identifier}_$sizeKey';
  }

  /// Resolution-only portion of the key ("WxH").  Used by the fallback
  /// lookup in [loadValidatedBounds] when the full key doesn't match.
  static String _sizeKey(Display display) {
    final w = display.size.width.toInt();
    final h = display.size.height.toInt();
    return '${w}x$h';
  }

  /// Returns the display whose visible area contains the window centre.
  /// Falls back to the display with the largest overlap.
  static Display? _displayForBounds(Rect bounds, List<Display> displays) {
    final center = bounds.center;
    for (final display in displays) {
      if (_visibleRect(display).contains(center)) return display;
    }
    Display? best;
    double bestArea = 0;
    for (final display in displays) {
      final overlap = bounds.intersect(_visibleRect(display));
      final area = overlap.isEmpty ? 0.0 : overlap.width * overlap.height;
      if (area > bestArea) {
        bestArea = area;
        best = display;
      }
    }
    return best;
  }

  static bool _isTitleBarReachable(Rect bounds, List<Display> displays) {
    final titleBar = Rect.fromLTWH(
      bounds.left,
      bounds.top,
      bounds.width,
      _titleBarHeight,
    );
    for (final display in displays) {
      final overlap = titleBar.intersect(_visibleRect(display));
      if (!overlap.isEmpty && overlap.width >= _minTitleBarOverlap) return true;
    }
    return false;
  }

  /// Heuristic: true for built-in laptop/desktop panels.
  ///
  /// macOS:   localizedName is "Built-in Retina Display" or "Color LCD".
  /// Linux:   EDID name heuristic only — connector names (eDP-1) are not
  ///          exposed by screen_retriever_linux so detection is best-effort.
  /// Windows: friendly name heuristic only.
  static bool _isLikelyBuiltIn(Display display) {
    final name = (display.name ?? '').toLowerCase();
    final id = display.id.toLowerCase();
    return name.contains('built-in') ||
        name.contains('built in') ||
        name.contains('color lcd') ||
        name.contains('internal') ||
        id.contains('edp') ||
        id.startsWith('dsi');
  }

  static Rect _visibleRect(Display display) => Rect.fromLTWH(
        display.visiblePosition?.dx ?? 0,
        display.visiblePosition?.dy ?? 0,
        display.visibleSize?.width ?? display.size.width,
        display.visibleSize?.height ?? display.size.height,
      );
}

class _DisplayEntry {
  const _DisplayEntry({
    required this.bounds,
    required this.fullScreen,
    required this.maximized,
    this.savedAt = 0,
  });
  final Rect? bounds;
  final bool fullScreen;
  final bool maximized;

  /// Epoch millis when this entry was written. Used to pick the most
  /// recently used display when multiple have saved state (e.g. a stale
  /// entry from a monitor that hasn't been connected in months shouldn't
  /// outrank one from the session that just closed). 0 for legacy entries
  /// saved before this field existed.
  final int savedAt;
}
