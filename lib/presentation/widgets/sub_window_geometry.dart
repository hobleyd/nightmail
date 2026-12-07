import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

import '../../core/settings/window_bounds_service.dart';

/// Records where a one-of-a-kind sub-window (Calendar, Tasks, Chat,
/// Commitments) is left, in that kind's own file, so `main()` opens the next
/// one there — including the one reopened at launch (`SubWindowSession`).
///
/// The geometry is saved once as the window opens; a move or resize is saved
/// half a second after it settles (Linux fires the events continuously);
/// maximising or going full-screen saves at once. There
/// is no save at close: closing tears the engine down, and the window was
/// already saved when it last moved.
class SubWindowGeometry extends StatefulWidget {
  const SubWindowGeometry({
    super.key,
    required this.bounds,
    required this.child,
  });

  final WindowBoundsService bounds;
  final Widget child;

  @override
  State<SubWindowGeometry> createState() => _SubWindowGeometryState();
}

class _SubWindowGeometryState extends State<SubWindowGeometry>
    with WindowListener {
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    try {
      windowManager.addListener(this);
    } catch (_) {}
    // Once as it opens, so a window never moved still reopens where it was.
    WidgetsBinding.instance.addPostFrameCallback((_) => _saveState());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    try {
      windowManager.removeListener(this);
    } catch (_) {}
    super.dispose();
  }

  void _scheduleSave() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), () async {
      try {
        if (await windowManager.isMaximized()) return;
        if (await windowManager.isFullScreen()) return;
        await widget.bounds.saveBounds(await windowManager.getBounds());
      } catch (_) {}
    });
  }

  Future<void> _saveState() async {
    try {
      final fullScreen = await windowManager.isFullScreen();
      final maximized = await windowManager.isMaximized();
      await widget.bounds.saveBounds(
        await windowManager.getBounds(),
        fullScreen: fullScreen,
        maximized: maximized,
      );
    } catch (_) {}
  }

  @override
  void onWindowResized() => _scheduleSave();

  @override
  void onWindowMoved() => _scheduleSave();

  @override
  void onWindowResize() => _scheduleSave();

  @override
  void onWindowMove() => _scheduleSave();

  @override
  void onWindowMaximize() => _saveState();

  @override
  void onWindowEnterFullScreen() => _saveState();

  @override
  Widget build(BuildContext context) => widget.child;
}
