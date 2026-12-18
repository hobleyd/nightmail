import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/utils/chat_markup.dart';

/// A chat composer's text with its `*bold*`, `_italic_`, `~strike~` and
/// `` `code` `` drawn as they will be sent, the markers dimmed. The text
/// itself is untouched — drafts, mentions and edits see what was typed.
class ChatMarkupController extends TextEditingController {
  ChatMarkupController({super.text});

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final composing = value.composing;
    // An IME mid-word draws its own underline; leave it be.
    if (withComposing && composing.isValid && !composing.isCollapsed) {
      return super.buildTextSpan(
          context: context, style: style, withComposing: withComposing);
    }
    final text = this.text;
    final spans = chatMarkupSpans(text);
    if (spans.isEmpty) {
      return super.buildTextSpan(
          context: context, style: style, withComposing: withComposing);
    }
    final muted = context.colors.textMuted;
    final cuts = <int>{0, text.length};
    for (final s in spans) {
      cuts.addAll([s.start, s.innerStart, s.innerEnd, s.end]);
    }
    final sorted = cuts.toList()..sort();
    final children = <TextSpan>[];
    for (var i = 0; i + 1 < sorted.length; i++) {
      final a = sorted[i], b = sorted[i + 1];
      if (a == b) continue;
      var st = const TextStyle();
      var marker = false;
      for (final s in spans) {
        if (a == s.start || a == s.innerEnd) marker = true;
        if (a < s.innerStart || a >= s.innerEnd) continue;
        st = switch (s.kind) {
          ChatMarkup.bold => st.copyWith(fontWeight: FontWeight.w700),
          ChatMarkup.italic => st.copyWith(fontStyle: FontStyle.italic),
          ChatMarkup.strike => st.copyWith(
              decoration: TextDecoration.combine([
              if (st.decoration != null) st.decoration!,
              TextDecoration.lineThrough,
            ])),
          ChatMarkup.code => st.copyWith(fontFamily: _mono),
        };
      }
      if (marker) st = st.copyWith(color: muted);
      children.add(TextSpan(text: text.substring(a, b), style: st));
    }
    return TextSpan(style: style, children: children);
  }

  static String get _mono => switch (defaultTargetPlatform) {
        TargetPlatform.macOS || TargetPlatform.iOS => 'Menlo',
        TargetPlatform.windows => 'Consolas',
        _ => 'monospace',
      };
}

/// Cmd+B / I / Shift+X / Shift+C on Apple platforms, Ctrl elsewhere — the
/// combos Slack and Teams use for bold, italic, strikethrough and code.
Map<ShortcutActivator, VoidCallback> chatMarkupShortcuts(
    TextEditingController controller) {
  final apple = defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.iOS;
  SingleActivator combo(LogicalKeyboardKey key, {bool shift = false}) =>
      SingleActivator(key, meta: apple, control: !apple, shift: shift);
  void toggle(ChatMarkup kind) =>
      controller.value = toggleChatMarkup(controller.value, kind);
  return {
    combo(LogicalKeyboardKey.keyB): () => toggle(ChatMarkup.bold),
    combo(LogicalKeyboardKey.keyI): () => toggle(ChatMarkup.italic),
    combo(LogicalKeyboardKey.keyX, shift: true): () =>
        toggle(ChatMarkup.strike),
    combo(LogicalKeyboardKey.keyC, shift: true): () => toggle(ChatMarkup.code),
  };
}
