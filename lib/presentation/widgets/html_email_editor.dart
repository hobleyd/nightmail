import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show Factory, kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:html_view/html_view.dart';
import 'package:webview_flutter/webview_flutter.dart';
import '../../core/platform/platform.dart';

/// Which item of the toolbar's attach menu was chosen.
enum AttachSource {
  /// A file from this computer, through the system file picker.
  computer,

  /// A file from a cloud drive, downloaded and attached.
  cloudAttach,

  /// A file from a cloud drive, put in the body as a link.
  cloudLink;

  /// The value `editor.html`'s attach menu posts with `onAttachRequest`. An
  /// empty or unknown value is the plain paperclip: a file from the computer.
  static AttachSource fromPageValue(String value) => switch (value) {
        'cloudAttach' => cloudAttach,
        'cloudLink' => cloudLink,
        _ => computer,
      };
}

class HtmlEmailEditor extends StatefulWidget {
  const HtmlEmailEditor({
    super.key,
    required this.initialHtml,
    required this.onContentChanged,
    required this.onLinkRequested,
    required this.onAttachRequested,
    this.onImagePasted,
    this.onClickFocus,
    this.onOverscroll,
    this.onEditorFocus,
    this.onCaretMoved,
    this.onFocusPrevious,
    this.enableScrollHandoff = false,
    this.autofocus = false,
    this.readOnly = false,
    this.signatureHtml = '',
    this.signatureQuoteProbe = '',
  });

  final String initialHtml;
  final ValueChanged<String> onContentChanged;
  /// Called when the user taps the link button in the editor toolbar.
  /// The caller should prompt for a URL and call [insertLink].
  final VoidCallback onLinkRequested;
  /// Called when the user picks an item from the toolbar's attach menu. The
  /// caller opens the matching picker; a cloud link goes back in through
  /// [insertCloudLink].
  final ValueChanged<AttachSource> onAttachRequested;
  /// Called when the user pastes an image into the editor. The argument is a
  /// `data:` URL of the pasted image; the caller should register it as an
  /// inline attachment and insert it via [insertImage].
  final ValueChanged<String>? onImagePasted;
  /// Called when a raw click forces native OS focus onto the editor. The
  /// caller should drop focus from whatever Flutter field currently has it
  /// (e.g. `FocusManager.instance.primaryFocus?.unfocus()`), since a native
  /// focus steal doesn't otherwise reach Flutter's own FocusNode tree.
  final VoidCallback? onClickFocus;
  /// Raised while a finger drag inside the editor's own scrollable content
  /// hits the top or bottom of it and keeps moving the same way — the editor
  /// has nowhere further to scroll, so the value is the drag's pixel delta
  /// (positive: finger moved down) for the caller to apply to whatever
  /// scroll view hosts this editor instead. Mobile-only; the desktop backend
  /// never raises it. Only fires when [enableScrollHandoff] is true.
  final ValueChanged<double>? onOverscroll;
  /// Raised when the editable area takes focus in the page. A phone's webview
  /// has no native focus signal of its own the way [onClickFocus] does on the
  /// desktop. Mobile-only; only fires when [enableScrollHandoff] is true.
  final VoidCallback? onEditorFocus;
  /// Shift+Tab in the body outside a list or table: the caller moves focus to
  /// the field before the editor, calling [HtmlEmailEditorState.releaseFocus]
  /// first so the OS's keyboard focus follows. Null leaves Shift+Tab doing
  /// nothing there, as before.
  final VoidCallback? onFocusPrevious;
  /// Raised after typing, with the caret's top and bottom in the webview's own
  /// logical pixels (the page is laid out at `device-width`, so a CSS pixel is
  /// a Flutter one). The page has already scrolled its own content to keep
  /// the caret inside it. The caller scrolls whatever hosts this editor so
  /// that line is not left under the keyboard. Mobile-only; only fires when
  /// [enableScrollHandoff] is true.
  final void Function(double top, double bottom)? onCaretMoved;
  /// Lets the page's own touchmove handler take over a drag once it reaches
  /// either end of the editor's content, rather than letting the drag simply
  /// stop there. Only the caller that embeds this editor inside another
  /// scroll view (the mobile compose layout) knows there is somewhere for
  /// that drag to go — the signature editors in Settings and Out of Office
  /// don't, and default to leaving the boundary alone.
  final bool enableScrollHandoff;
  /// Focuses the editor as soon as its content finishes loading. The webview
  /// loads asynchronously, so this can't be done with a synchronous
  /// `requestFocus()` call from the parent the way the plain-text body works.
  final bool autofocus;
  /// Hides the toolbar and stops the body taking input — `setReadOnly` in
  /// `assets/editor/editor.html`. Settings' signature editor sits in this
  /// state until the account's Edit button is pressed.
  final bool readOnly;
  /// The account's signature, which the toolbar's signature button adds to or
  /// takes out of what the user is writing — `toggleSignature` in
  /// `assets/editor/editor.html`. Empty (the Settings and Out of Office
  /// signature editors): no button.
  final String signatureHtml;
  /// The start of the quoted original's text while this is a reply or forward
  /// built here: with no quote boundary left but that text still present, the
  /// signature button stays out of the body's end.
  final String signatureQuoteProbe;

  @override
  State<HtmlEmailEditor> createState() => HtmlEmailEditorState();
}

class HtmlEmailEditorState extends State<HtmlEmailEditor> with WidgetsBindingObserver {
  late final _EditorHost _host;

  String _pendingHtml = '';
  bool   _disposed    = false;
  bool   _keyboardVisible = false;

  /// The desktop editor is `html_view`'s native webview, a sibling view laid
  /// over the Flutter surface and positioned by hand; a phone gets
  /// `webview_flutter`'s platform view instead, which is composited into the
  /// Flutter tree like any other widget — the same split as `HtmlBodyView`.
  /// The overlay cannot work on mobile: it is placed once, from a position
  /// read mid page-transition, and sits above every dialog and sheet.
  static bool get _isDesktop =>
      Platform.isLinux || Platform.isMacOS || Platform.isWindows;

  /// The web build takes `html_view` too, whose web implementation is an
  /// iframe composited like any other widget. webview_flutter has no web
  /// implementation, so its controller threw there: every page holding an
  /// editor (settings' accounts, out of office, compose) failed to build.
  static bool get _usesHtmlView => kIsWeb || _isDesktop;

  @override
  void initState() {
    super.initState();
    _pendingHtml = widget.initialHtml;
    _host = _usesHtmlView
        ? _NativeOverlayHost(onEvent: _onHostEvent)
        : _PlatformViewHost(onEvent: _onHostEvent);
    _host.load('assets/editor/editor.html');
    WidgetsBinding.instance.addObserver(this);
  }

  // WKWebView freezes `#editor-scroll`'s own touch-driven scrolling for as
  // long as the on-screen keyboard is up and this page holds the caret —
  // measured directly: dragging inside the editor with the keyboard open
  // never moves its `scrollTop` off 0, no matter how far the drag goes, while
  // the identical drag scrolls normally the moment the keyboard is dismissed.
  // `editor.html`'s touchmove handler drives the scroll itself via JS while
  // the keyboard is visible rather than relying on the browser's own (here,
  // inert) touch-scroll physics for that state.
  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final visible = View.of(context).viewInsets.bottom > 0;
    if (visible == _keyboardVisible) return;
    _keyboardVisible = visible;
    unawaited(_host.run('setKeyboardVisible($visible)'));
  }

  /// Every event either backend can raise, named as the page raises them —
  /// `editor.html`'s `_flutterNotify(name, value)` posts to `window[name]`.
  void _onHostEvent(String type, String value) {
    if (_disposed || !mounted) return;
    switch (type) {
      case 'onContentChanged':
        widget.onContentChanged(value);
      case 'onLinkRequest':
        widget.onLinkRequested();
      case 'onAttachRequest':
        widget.onAttachRequested(AttachSource.fromPageValue(value));
      case 'onImagePasted':
        widget.onImagePasted?.call(value);
      case 'onOverscroll':
        widget.onOverscroll?.call(double.tryParse(value) ?? 0);
      case 'onEditorFocus':
        widget.onEditorFocus?.call();
      case 'onFocusPrevious':
        widget.onFocusPrevious?.call();
      case 'onCaretMoved':
        final parts = value.split(',');
        if (parts.length != 2) return;
        final top = double.tryParse(parts[0]);
        final bottom = double.tryParse(parts[1]);
        if (top != null && bottom != null) {
          widget.onCaretMoved?.call(top, bottom);
        }
      case 'onClickFocus':
        // Unfocus the Flutter side first — calling focus() (native
        // makeFirstResponder) before this can otherwise be undone when
        // Flutter's text input plugin reasserts itself as firstResponder
        // while resigning the old field.
        widget.onClickFocus?.call();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) focus();
        });
      case 'pageLoaded':
        unawaited(_onPageLoaded());
    }
  }

  @override
  void didUpdateWidget(HtmlEmailEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.readOnly != oldWidget.readOnly) {
      unawaited(_host.run('setReadOnly(${widget.readOnly})'));
    }
    if (widget.signatureHtml != oldWidget.signatureHtml ||
        widget.signatureQuoteProbe != oldWidget.signatureQuoteProbe) {
      unawaited(_pushSignature());
    }
  }

  Future<void> _pushSignature() => _host.run(
      'setSignature(${jsonEncode(widget.signatureHtml)}, '
      '${jsonEncode(widget.signatureQuoteProbe)})');

  Future<void> _onPageLoaded() async {
    if (widget.readOnly) {
      await _host.run('setReadOnly(true)');
    }
    if (_pendingHtml.isNotEmpty) {
      await _host.run('setContent(${jsonEncode(_pendingHtml)})');
    }
    if (widget.signatureHtml.isNotEmpty) await _pushSignature();
    if (widget.enableScrollHandoff) {
      await _host.run('setScrollHandoffEnabled(true)');
    }
    // `didChangeMetrics` only reports a *transition*, so if the keyboard is
    // already up when this page finishes loading — the user was in the
    // Subject field and tapped straight into the body — no transition ever
    // fires and the page never learns the keyboard is visible. Read the
    // current state directly instead of waiting for one.
    if (mounted) {
      _keyboardVisible = View.of(context).viewInsets.bottom > 0;
      if (_keyboardVisible) {
        await _host.run('setKeyboardVisible(true)');
      }
    }
    if (widget.autofocus && !_disposed) {
      await focus();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _host.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // Public API (called by compose_dialog.dart)
  // -------------------------------------------------------------------------

  Future<void> hide() => _host.setVisible(false);
  Future<void> show() => _host.setVisible(true);

  Future<void> setContent(String html) async {
    _pendingHtml = html;
    await _host.run('setContent(${jsonEncode(html)})');
  }

  Future<String> getContent() async {
    final raw = await _host.evalString('getContent()');
    if (raw == null || raw == 'null') return _pendingHtml;
    // The desktop bridge and Android hand a string back JSON-encoded
    // ("\"<div>…\"") and WKWebView hands it back bare, so decode when that
    // works and take it as it is when it doesn't.
    try {
      final decoded = jsonDecode(raw);
      return decoded is String ? decoded : raw;
    } catch (_) {
      return raw;
    }
  }

  /// What the user wrote above the quoted message, less the signature when
  /// its text is [signatureText] — see `getComposition` in
  /// `assets/editor/editor.html`. Null if the page could not be asked.
  Future<EditorComposition?> getComposition(String signatureText) async {
    final result = _decodeObject(await _host
        .evalString('getComposition(${jsonEncode(signatureText)})'));
    if (result == null) return null;
    return EditorComposition(
      text: result['text'] as String? ?? '',
      foundBoundary: result['found'] == true,
      foundSignature: result['signature'] == true,
      imageCount: (result['images'] as num?)?.toInt() ?? 0,
    );
  }

  /// Replaces what [getComposition] reads with [html], leaving signature and
  /// quote in place. Returns null on success, or why it was refused:
  /// `boundary` (no quote found where [requireBoundary] needs one), `images`
  /// (the composition holds pictures), or `unavailable`.
  Future<String?> replaceComposition(
    String html,
    String signatureText, {
    required bool requireBoundary,
  }) async {
    final result = _decodeObject(await _host.evalString(
        'replaceComposition(${jsonEncode(html)}, ${jsonEncode(signatureText)}, '
        '$requireBoundary)'));
    if (result == null) return 'unavailable';
    return result['ok'] == true ? null : (result['reason'] as String? ?? '');
  }

  /// A page function's `JSON.stringify` result: bare from WKWebView, quoted
  /// once more by the desktop bridges and Android — see [getContent].
  static Map<String, dynamic>? _decodeObject(String? raw) {
    if (raw == null || raw == 'null') return null;
    try {
      var decoded = jsonDecode(raw);
      if (decoded is String) decoded = jsonDecode(decoded);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> insertImage(String dataUri, String contentId) async {
    await _host.run(
        'insertImage(${jsonEncode(dataUri)}, ${jsonEncode(contentId)})');
  }

  /// Puts a link to a cloud file at the caret the attach menu was opened
  /// from, titled [name] — or, when text was selected, links that text.
  Future<void> insertCloudLink(String url, String name) async {
    await _host.run('insertCloudLink(${jsonEncode(url)}, ${jsonEncode(name)})');
  }

  Future<void> insertLink(String url) async {
    await _host.run('insertLink(${jsonEncode(url)})');
  }

  Future<void> saveSelection() async {
    await _host.run('saveSelection()');
  }

  Future<void> insertAtCursor(String text) async {
    await _host.run('insertAtSaved(${jsonEncode(text)})');
  }

  Future<void> focus() async {
    // OS focus first (so the WebView2 HWND actually receives keystrokes),
    // then the DOM-level focus that places the caret in the editor.
    await _host.focus();
    await _host.run('focusEditor()');
  }

  /// Hands the OS's keyboard focus back to the Flutter view, for a caller
  /// about to focus one of its own fields: on Windows and Linux focusing a
  /// Flutter field does not take it from the webview by itself.
  Future<void> releaseFocus() => _host.releaseFocus();

  // -------------------------------------------------------------------------
  // Build
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) => _host.build(context);
}

// ---------------------------------------------------------------------------
// Backends
// ---------------------------------------------------------------------------

typedef _HostEvent = void Function(String type, String value);

/// What the editor needs from whichever webview is drawing it.
abstract class _EditorHost {
  /// Loads the editor page. Events, including `pageLoaded`, arrive through
  /// the callback the host was built with.
  void load(String assetKey);

  /// Runs [js] for its effect.
  Future<void> run(String js);

  /// Runs [js] and returns what it evaluated to, as the backend spells it.
  Future<String?> evalString(String js);

  /// Gives the webview OS-level keyboard focus, where that is a separate step
  /// from focusing an element in the page.
  Future<void> focus();

  /// [focus]'s reverse: OS-level keyboard focus back to the Flutter view.
  Future<void> releaseFocus();

  /// Hides the webview while something Flutter draws has to appear above it.
  /// A no-op where the webview is composited into the Flutter tree.
  Future<void> setVisible(bool visible);

  Widget build(BuildContext context);
  void dispose();
}

/// Desktop: `html_view`'s native webview, laid over the Flutter surface. On
/// the web, `html_view`'s iframe.
class _NativeOverlayHost implements _EditorHost {
  _NativeOverlayHost({required this.onEvent});

  final _HostEvent onEvent;
  final HtmlViewController _controller = HtmlViewController();
  final List<StreamSubscription<dynamic>> _subs = [];
  bool _disposed = false;

  @override
  void load(String assetKey) {
    _controller.initialize().then((_) {
      if (_disposed) return;
      _subs.addAll([
        _controller.onContentChanged
            .listen((html) => onEvent('onContentChanged', html)),
        _controller.onLinkRequest.listen((_) => onEvent('onLinkRequest', '')),
        _controller.onAttachRequested
            .listen((value) => onEvent('onAttachRequest', value)),
        _controller.onImagePasted
            .listen((uri) => onEvent('onImagePasted', uri)),
        _controller.onClickFocus.listen((_) => onEvent('onClickFocus', '')),
        _controller.onFocusPrevious
            .listen((_) => onEvent('onFocusPrevious', '')),
        _controller.onPageLoaded.listen((_) => onEvent('pageLoaded', '')),
      ]);
      _controller.loadAsset(assetKey);
    });
  }

  @override
  Future<void> run(String js) async {
    await _controller.eval(js);
  }

  @override
  Future<String?> evalString(String js) => _controller.eval(js);

  @override
  Future<void> focus() => _controller.focus();

  @override
  Future<void> releaseFocus() => _controller.releaseFocus();

  @override
  Future<void> setVisible(bool visible) => _controller.setVisible(visible);

  @override
  Widget build(BuildContext context) =>
      HtmlViewWidget(controller: _controller);

  @override
  void dispose() {
    _disposed = true;
    for (final sub in _subs) {
      sub.cancel();
    }
    _controller.dispose();
  }
}

/// Android and iOS: `webview_flutter`'s platform view.
///
/// The page is unchanged between backends because `addJavaScriptChannel`
/// defines exactly the `window[name].postMessage` objects the desktop bridge
/// injects by hand.
class _PlatformViewHost implements _EditorHost {
  _PlatformViewHost({required this.onEvent}) {
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) => onEvent('pageLoaded', ''),
        // A link tapped inside the message being written must not navigate
        // the editor away from itself.
        onNavigationRequest: (request) {
          final scheme =
              Uri.tryParse(request.url)?.scheme.toLowerCase() ?? '';
          return scheme == 'http' || scheme == 'https' || scheme == 'mailto'
              ? NavigationDecision.prevent
              : NavigationDecision.navigate;
        },
      ));
    for (final name in const [
      'onContentChanged',
      'onLinkRequest',
      'onAttachRequest',
      'onImagePasted',
      'onOverscroll',
      'onEditorFocus',
      'onCaretMoved',
      'onFocusPrevious',
    ]) {
      _controller.addJavaScriptChannel(
        name,
        onMessageReceived: (message) => onEvent(name, message.message),
      );
    }
  }

  final _HostEvent onEvent;
  late final WebViewController _controller;
  final ValueNotifier<bool> _visible = ValueNotifier<bool>(true);

  @override
  void load(String assetKey) {
    unawaited(_controller.loadFlutterAsset(assetKey));
  }

  @override
  Future<void> run(String js) async {
    // Not `runJavaScriptReturningResult`: WKWebView reports a statement that
    // evaluates to `undefined` as an error there.
    try {
      await _controller.runJavaScript(js);
    } catch (_) {}
  }

  @override
  Future<String?> evalString(String js) async {
    try {
      final result = await _controller.runJavaScriptReturningResult(js);
      return result.toString();
    } catch (_) {
      return null;
    }
  }

  /// A tap in the page is what raises the keyboard on a phone; there is no
  /// separate OS focus to take, and iOS will not show the keyboard for a
  /// programmatic focus anyway.
  @override
  Future<void> focus() async {}

  /// The platform view takes no OS focus of its own to give back.
  @override
  Future<void> releaseFocus() async {}

  /// The platform view is part of the Flutter tree, so an *ordinary* dialog
  /// or sheet pushed above it simply draws on top — true for anything Flutter
  /// paints itself. It is not true for a `BackdropFilter`-blurred surface
  /// (the native-style iOS alert, `AdaptiveAlertDialog`'s Cupertino branch):
  /// the blur samples the *composited* scene, and a hybrid-composition
  /// platform view is composited by the OS outside Flutter's own layer, so
  /// the filter cannot reliably read it — visible on a phone as a patch of
  /// wrong colour behind the alert exactly where the webview sits, but only
  /// while the keyboard has it scrolled into that area. `Offstage` drops the
  /// native view's layer for the frame without disposing the `WebViewController`,
  /// so the alert blurs whatever is *behind* the editor instead (the compose
  /// page, or — inside a modal — the opaque backdrop `AdaptiveAlertDialog`
  /// paints behind the Cupertino surface) and the edited HTML survives the
  /// round trip untouched.
  @override
  Future<void> setVisible(bool visible) async {
    _visible.value = visible;
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: _visible,
        builder: (context, visible, child) =>
            Offstage(offstage: !visible, child: child),
        // `WebViewWidget`'s default `gestureRecognizers` (empty) only lets the
        // platform view handle pointer events the Flutter side hasn't already
        // claimed — and on the mobile compose layout this view sits inside a
        // `SingleChildScrollView`, whose own vertical drag recognizer can win
        // that arena partway through a drag. Measured directly: a drag over
        // the editor only delivered its first handful of `touchmove`s to the
        // page before falling silent for hundreds of ms, independent of any
        // work this page's own handler did — the rest of the gesture had gone
        // to the ancestor scrollable instead, which is what read as "the
        // editor and the page scrolling are interacting". `EagerGestureRecognizer`
        // claims the arena immediately so every drag starting on the editor
        // stays with it for the whole gesture; the editor's own touchmove
        // handler is what forwards a drag to the outer scroll view once it
        // has nowhere further to go (`onOverscroll`), so the outer view isn't
        // losing a way to be scrolled from here — it gains a well-defined one.
        child: WebViewWidget(
          controller: _controller,
          gestureRecognizers: {
            Factory<EagerGestureRecognizer>(() => EagerGestureRecognizer()),
          },
        ),
      );

  @override
  void dispose() {
    _visible.dispose();
  }
}

/// The result of [HtmlEmailEditorState.getComposition].
class EditorComposition {
  const EditorComposition({
    required this.text,
    required this.foundBoundary,
    required this.foundSignature,
    required this.imageCount,
  });

  /// The composition as plain text.
  final String text;

  /// A quoted reply or forwarded message was found below it.
  final bool foundBoundary;

  /// The signature was found unedited and left out of [text].
  final bool foundSignature;

  final int imageCount;
}
