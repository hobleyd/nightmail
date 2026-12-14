import WebKit
import FlutterMacOS

// JS bridge injected before any page scripts.
// editor.html's _flutterNotify() falls back to window[name].postMessage(),
// which our injected objects forward via the webkit message handler.
private let kJsBridge = """
(function() {
  function makeChannel(name) {
    return { postMessage: function(v) {
      window.webkit.messageHandlers.HtmlView.postMessage(
        name + '\\x00' + (v !== undefined ? String(v) : '')
      );
    }};
  }
  window['onContentChanged']  = makeChannel('onContentChanged');
  window['onLinkRequest']     = makeChannel('onLinkRequest');
  window['onAttachRequest']   = makeChannel('onAttachRequest');
  window['onImageDoubleClicked'] = makeChannel('onImageDoubleClicked');
  window['onImagePasted']     = makeChannel('onImagePasted');
  window['onFocusPrevious']   = makeChannel('onFocusPrevious');
  window['onLinkHovered']     = makeChannel('onLinkHovered');
  document.addEventListener('dblclick', function(e) {
    var t = e.target;
    if (t && t.tagName === 'IMG') {
      var src = t.currentSrc || t.src;
      if (src) window['onImageDoubleClicked'].postMessage(src);
    }
  }, true);
  // Report the link under the pointer (empty when there is none) so the host
  // can offer to copy it — nothing Flutter draws can sit on top of this native
  // view. closest() so a hover over a nested element still reports the anchor;
  // only changes are posted, as mouseover fires for every element crossed.
  var hoveredLink = '';
  document.addEventListener('mouseover', function(e) {
    var t = e.target;
    var a = (t && t.closest) ? t.closest('a[href]') : null;
    var href = a ? a.href : '';
    if (href === hoveredLink) return;
    hoveredLink = href;
    window['onLinkHovered'].postMessage(href);
  }, true);
  document.addEventListener('DOMContentLoaded', function() {
    window.webkit.messageHandlers.HtmlView.postMessage('pageLoaded\\x00');
  });
})();
"""

// WKWebView is added here as a plain sibling NSView (not a Flutter platform
// view), so nothing in Flutter's focus system ever calls makeFirstResponder
// on it, and WKWebView's own mouseDown handling doesn't reliably claim first
// responder either — clicking it left whatever Flutter text field (e.g. the
// To: field) was previously focused still as firstResponder (confirmed
// empirically: unchanged before/after super.mouseDown).
//
// Forcing makeFirstResponder directly from mouseDown raced with Flutter:
// unfocusing the Flutter field (needed so its cursor stops showing) also
// makes Flutter's text input plugin reassert itself as firstResponder,
// which can clobber our forced focus if that round trip lands after it.
// So mouseDown only *signals* the click via onClickFocus; the Dart side
// unfocuses its own field first, then calls back to focus() (same native
// makeFirstResponder + DOM focus path Tab already uses) — guaranteeing our
// focus grab is always the last word.
//
// The signal is only sent when this view does *not* already hold first
// responder, because that round trip is not free: handing first responder to
// Flutter's text input plugin and taking it back collapses WebKit's DOM
// selection to the start of the text node it was in. Measured in a bare
// WKWebView over this very asset — caret at offset 5, away to an NSTextField
// and back, caret at offset 0; asking for first responder while already
// holding it leaves it at 5. Since mouseDown fires for every click in the
// page, the compose toolbar sits inside it: pressing Bold or Italic after
// typing a word sent the caret back to the start of the line. There is
// nothing to steal focus from when we already have it, so the cheapest fix is
// not to ask.
private class FocusableWebView: WKWebView {
  var onClickFocus: (() -> Void)?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    if !isFirstResponder { onClickFocus?() }
    super.mouseDown(with: event)
  }

  /// True when this view, or something inside it, is the window's first
  /// responder. AppKit reports the WKWebView itself today, but a field editor
  /// or a future internal content view would be a descendant.
  private var isFirstResponder: Bool {
    var responder = window?.firstResponder as? NSView
    while let view = responder {
      if view === self { return true }
      responder = view.superview
    }
    return false
  }
}

class WebKitView: NSObject, WKScriptMessageHandler, FlutterStreamHandler, WKNavigationDelegate {

  private let id: Int64
  private let webView: FocusableWebView
  private weak var parentView: NSView?
  private let channel: FlutterMethodChannel
  private let eventChannel: FlutterEventChannel
  private var eventSink: FlutterEventSink?
  private var printKeyMonitor: Any?
  private var windowCloseObserver: NSObjectProtocol?
  private var disposed = false
  /// Set by HtmlViewPlugin: drops this view from its registry once the hosting
  /// window has closed, so the WKWebView (and its WebContent process) go with
  /// the window instead of outliving it inside a shut-down engine.
  var onWindowClosed: (() -> Void)?

  // Logical-pixel position/size from Dart (AppKit uses points = logical pixels).
  private var posX: CGFloat = 0
  private var posY: CGFloat = 0
  private var width: CGFloat = 0
  private var height: CGFloat = 0

  init(id: Int64, parentView: NSView, messenger: FlutterBinaryMessenger) {
    self.id = id
    self.parentView = parentView

    let config = WKWebViewConfiguration()
    let contentController = WKUserContentController()

    let script = WKUserScript(source: kJsBridge,
                               injectionTime: .atDocumentStart,
                               forMainFrameOnly: true)
    contentController.addUserScript(script)
    config.userContentController = contentController

    webView = FocusableWebView(frame: .zero, configuration: config)
    webView.isHidden = false

    channel = FlutterMethodChannel(name: "html_view/\(id)",
                                   binaryMessenger: messenger)
    eventChannel = FlutterEventChannel(name: "html_view/\(id)_events",
                                       binaryMessenger: messenger)

    super.init()

    webView.navigationDelegate = self
    contentController.add(self, name: "HtmlView")
    parentView.addSubview(webView)
    // FlutterView paints through a CALayer it adds to its own layer on the
    // first frame it commits, and this WKWebView's backing layer becomes a
    // sibling of that layer the moment it is added as a subview. Both sit at
    // zPosition 0, so whichever arrives later is drawn on top. A webview
    // created while the window's first frame is still being rasterised — the
    // compose editor of a reply, mounted in the first build — can therefore
    // end up underneath Flutter's surface and show nothing at all, toolbar
    // included, while its page loads and lays out normally. Measured in the
    // compose sub-window: FlutterView.layer.sublayers is [CALayer, WEBVIEW],
    // both z=0, order decided by timing. Lifting the webview above Flutter's
    // surfaces (zIndex 0 and, with platform views, small integers) makes the
    // order deterministic; Flutter content that must appear over the webview
    // already asks for it to be hidden (HtmlViewOverlayGuard, ModalRoute).
    webView.wantsLayer = true
    webView.layer?.zPosition = 1000
    // A secondary window's engine is shut down when the window closes
    // (MainFlutterWindow.tearDownEngineWhenClosed), so the Dart side never gets
    // to call destroyView for the views it held — and a shut-down engine keeps
    // its plugins, so this object would keep the WKWebView and its WebContent
    // process alive indefinitely. The window closing is the signal to go.
    if let window = parentView.window {
      windowCloseObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: window, queue: .main
      ) { [weak self] _ in
        self?.onWindowClosed?()
      }
    }

    webView.onClickFocus = { [weak self] in
      self?.emitEvent(type: "onClickFocus", value: "")
    }

    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethod(call, result: result)
    }
    eventChannel.setStreamHandler(self)

    // Intercept Cmd-P when this webview is visible in the key window,
    // even when the WKWebView itself has native keyboard focus.
    printKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self = self,
            !self.webView.isHidden,
            let win = self.webView.window,
            win == NSApplication.shared.keyWindow,
            event.modifierFlags.contains(.command),
            event.charactersIgnoringModifiers == "p" else { return event }
      if #available(macOS 11.0, *) {
        let op = self.webView.printOperation(with: NSPrintInfo.shared)
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        op.runModal(for: win, delegate: nil, didRun: nil, contextInfo: nil)
      }
      return nil // consume — prevents double-firing with Flutter shortcuts
    }
  }

  // MARK: - WKNavigationDelegate

  func webView(_ webView: WKWebView,
               decidePolicyFor navigationAction: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    if let url = navigationAction.request.url {
      let scheme = url.scheme?.lowercased() ?? ""
      if scheme == "http" || scheme == "https" || scheme == "mailto" {
        emitEvent(type: "onLinkOpened", value: url.absoluteString)
        decisionHandler(.cancel)
        return
      }
    }
    decisionHandler(.allow)
  }

  // MARK: - WKScriptMessageHandler

  func userContentController(_ userContentController: WKUserContentController,
                             didReceive message: WKScriptMessage) {
    guard let body = message.body as? String else { return }
    guard let sep = body.firstIndex(of: "\0") else { return }
    let type  = String(body[body.startIndex..<sep])
    let value = String(body[body.index(after: sep)...])
    emitEvent(type: type, value: value)
  }

  // MARK: - FlutterStreamHandler

  func onListen(withArguments arguments: Any?,
                eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  // MARK: - Method handling

  private func handleMethod(_ call: FlutterMethodCall,
                             result: @escaping FlutterResult) {
    switch call.method {
    case "loadHtml":
      guard let html = call.arguments as? String else {
        result(FlutterError(code: "bad_args", message: nil, details: nil)); return
      }
      webView.loadHTMLString(html, baseURL: nil)
      result(nil)

    case "loadUrl":
      guard let urlStr = call.arguments as? String,
            let url = URL(string: urlStr) else {
        result(FlutterError(code: "bad_args", message: nil, details: nil)); return
      }
      if url.isFileURL {
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
      } else {
        webView.load(URLRequest(url: url))
      }
      result(nil)

    case "loadAsset":
      guard let key = call.arguments as? String else {
        result(FlutterError(code: "bad_args", message: nil, details: nil)); return
      }
      loadAsset(key: key, result: result)

    case "eval":
      guard let js = call.arguments as? String else {
        result(FlutterError(code: "bad_args", message: nil, details: nil)); return
      }
      webView.evaluateJavaScript(js) { value, error in
        if let error = error {
          result(FlutterError(code: "eval_failed", message: error.localizedDescription,
                              details: nil))
        } else {
          result(value.map { "\($0)" } ?? "null")
        }
      }

    case "setPosition":
      guard let list = call.arguments as? [Double], list.count == 3 else {
        result(FlutterError(code: "bad_args", message: nil, details: nil)); return
      }
      // macOS AppKit uses logical points (no DPR multiply needed).
      posX = CGFloat(list[0])
      posY = CGFloat(list[1])
      updateFrame()
      result(nil)

    case "setSize":
      guard let list = call.arguments as? [Double], list.count == 3 else {
        result(FlutterError(code: "bad_args", message: nil, details: nil)); return
      }
      width  = CGFloat(list[0])
      height = CGFloat(list[1])
      updateFrame()
      result(nil)

    case "setVisible":
      guard let visible = call.arguments as? Bool else {
        result(FlutterError(code: "bad_args", message: nil, details: nil)); return
      }
      webView.isHidden = !visible
      result(nil)

    case "printCurrent":
      if #available(macOS 11.0, *), let win = webView.window {
        let op = webView.printOperation(with: NSPrintInfo.shared)
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        op.runModal(for: win, delegate: nil, didRun: nil, contextInfo: nil)
      }
      result(nil)

    case "focus":
      webView.window?.makeFirstResponder(webView)
      result(nil)

    case "releaseFocus":
      // Back to the Flutter view, and only if the webview (or something in
      // it) holds first responder — never steal it from anything else.
      if let window = webView.window, let parent = parentView {
        var responder = window.firstResponder as? NSView
        while let view = responder, view !== webView {
          responder = view.superview
        }
        if responder != nil { window.makeFirstResponder(parent) }
      }
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func loadAsset(key: String, result: @escaping FlutterResult) {
    // Flutter assets are bundled inside App.framework/Resources/flutter_assets/,
    // not in the main bundle's Resources. Search all loaded frameworks first,
    // then fall back to the main bundle for other build configurations.
    let searchBundles: [Bundle] = Bundle.allFrameworks.filter {
      $0.bundlePath.hasSuffix("App.framework")
    } + [Bundle.main]

    for bundle in searchBundles {
      guard let resPath = bundle.resourcePath else { continue }
      let fullPath = "\(resPath)/flutter_assets/\(key)"
      if FileManager.default.fileExists(atPath: fullPath) {
        let fileURL = URL(fileURLWithPath: fullPath)
        let accessURL = URL(fileURLWithPath: "\(resPath)/flutter_assets")
        webView.loadFileURL(fileURL, allowingReadAccessTo: accessURL)
        result(nil)
        return
      }
    }
    result(FlutterError(code: "not_found", message: "Asset not found: \(key)", details: nil))
  }

  // MARK: - Layout

  private func updateFrame() {
    guard let parent = parentView else { return }
    let h = parent.bounds.height
    // AppKit default: origin at bottom-left; convert Flutter top-left Y.
    let y: CGFloat = parent.isFlipped ? posY : (h - posY - height)
    webView.frame = NSRect(x: posX, y: y, width: max(1, width), height: max(1, height))
  }

  // MARK: - Events

  private func emitEvent(type: String, value: String) {
    eventSink?(["type": type, "value": value])
  }

  // The Dart side's destroyView never arrives once the window's engine has been
  // shut down (MainFlutterWindow.tearDownEngineWhenClosed), so the key monitor —
  // which NSEvent holds for as long as it is registered — is released here too.
  deinit { dispose() }

  func dispose() {
    if disposed { return }
    disposed = true
    if let observer = windowCloseObserver {
      NotificationCenter.default.removeObserver(observer)
      windowCloseObserver = nil
    }
    if let monitor = printKeyMonitor {
      NSEvent.removeMonitor(monitor)
      printKeyMonitor = nil
    }
    channel.setMethodCallHandler(nil)
    eventChannel.setStreamHandler(nil)
    webView.configuration.userContentController.removeScriptMessageHandler(forName: "HtmlView")
    webView.removeFromSuperview()
  }
}
