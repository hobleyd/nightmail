// Web-specific HtmlViewWidget.
// Uses HtmlElementView to embed the iframe registered in HtmlViewController.
// Conditionally exported by lib/html_view.dart when dart.library.js_interop is
// present.

import 'package:flutter/widgets.dart';

import 'html_view_controller_web.dart';
import 'html_view_overlay_guard.dart';

class HtmlViewWidget extends StatefulWidget {
  const HtmlViewWidget({
    required this.controller,
    this.scaleFactor,
    super.key,
  });

  final HtmlViewController controller;
  // Ignored on web — Flutter's layout engine handles sizing.
  final double? scaleFactor;

  @override
  State<HtmlViewWidget> createState() => _HtmlViewWidgetState();
}

class _HtmlViewWidgetState extends State<HtmlViewWidget> {
  // Flutter web draws a dialog over the iframe correctly but cannot take
  // clicks back from it: the canvas holding the dialog lets pointer events
  // through to the iframe underneath, so the dialog's buttons and checkboxes
  // never see a click. The same two signals the native widget hides its
  // webview on — a ModalRoute above this widget's route, or a non-route
  // overlay holding HtmlViewOverlayGuard — make the iframe click-through
  // instead. It stays visible, behind the barrier, as Flutter content would.
  bool _isModalCurrent = true;

  @override
  void initState() {
    super.initState();
    HtmlViewOverlayGuard.activeCount.addListener(_applyInteractive);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Depends on _ModalScopeStatus, so this reruns when a route is pushed or
    // popped above this widget.
    final isCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (isCurrent != _isModalCurrent) {
      _isModalCurrent = isCurrent;
      _applyInteractive();
    }
  }

  @override
  void didUpdateWidget(HtmlViewWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) _applyInteractive();
  }

  void _applyInteractive() {
    widget.controller.setInteractive(
      _isModalCurrent && HtmlViewOverlayGuard.activeCount.value == 0,
    );
  }

  @override
  void dispose() {
    HtmlViewOverlayGuard.activeCount.removeListener(_applyInteractive);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.controller.viewId;
    if (id == null) return const SizedBox.shrink();
    return HtmlElementView(viewType: 'html_view_$id');
  }
}
