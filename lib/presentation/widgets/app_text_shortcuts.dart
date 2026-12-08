import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// The shortcuts every window's `MaterialApp` is given: Flutter's defaults
/// plus the Unix line-editing keys a text field is expected to honour.
///
/// **Ctrl+U deletes back to the start of the line**, as it does in a shell,
/// on every platform. No platform's text system binds it in a plain field —
/// macOS's emacs-style set has Ctrl+K but not Ctrl+U — so nothing is
/// displaced. It is the same intent as Cmd+Backspace on macOS, so undo and
/// selection behave as they do for that. A Shortcuts entry with no enabled
/// action under the focus (nothing is being typed into) is ignored, so the key
/// still reaches whatever else wants it.
///
/// The compose editor is a webview and never sees these; it binds Ctrl+U
/// itself in `assets/editor/editor.html`.
///
/// Every window has its own `MaterialApp`, so each passes this as `shortcuts:`
/// — a window that forgets loses the binding in its fields only.
final Map<ShortcutActivator, Intent> appShortcuts = <ShortcutActivator, Intent>{
  ...WidgetsApp.defaultShortcuts,
  const SingleActivator(LogicalKeyboardKey.keyU, control: true):
      const DeleteToLineBreakIntent(forward: false),
};
