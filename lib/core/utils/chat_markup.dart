import 'package:flutter/services.dart';

/// The inline formatting a chat composer types as markers — the markup Slack
/// (mrkdwn) and Google Chat read natively, and NightMail turns into html for
/// Teams (`chatMarkupToHtml`). Cmd/Ctrl+B, I, Shift+X and Shift+C put them
/// round a selection (`toggleChatMarkup`).
enum ChatMarkup {
  bold('*'),
  italic('_'),
  strike('~'),
  code('`');

  const ChatMarkup(this.marker);

  final String marker;
}

/// One formatted run in a composer's text: [start] is its opening marker,
/// [end] just past its closing one.
class ChatMarkupSpan {
  const ChatMarkupSpan(this.kind, this.start, this.end);

  final ChatMarkup kind;
  final int start;
  final int end;

  int get innerStart => start + 1;
  int get innerEnd => end - 1;

  @override
  bool operator ==(Object other) =>
      other is ChatMarkupSpan &&
      other.kind == kind &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(kind, start, end);

  @override
  String toString() => 'ChatMarkupSpan($kind, $start, $end)';
}

final _code = RegExp(r'`([^`\n]+)`');
final _link = RegExp(r'https?://[^\s<>]+');

/// A run of [marker]: opening at a word's start, closing at a word's end,
/// with no space just inside either marker — so `snake_case`, `2*3*4` and
/// `*.dart and *.md` stay text. Another style's marker is not a word
/// (`_*bold italic*_` nests either way round); a private-use character
/// (`chatMarkupToHtml`'s placeholders) is not one either.
RegExp _run(String marker) {
  final m = RegExp.escape(marker);
  return RegExp(
    '(?<![\\p{L}\\p{N}$m])$m(?=[^$m\\s])[^$m\\n]*?[^$m\\s]$m(?![\\p{L}\\p{N}$m])',
    unicode: true,
  );
}

final _runs = {
  for (final k in [ChatMarkup.bold, ChatMarkup.italic, ChatMarkup.strike])
    k: _run(k.marker),
};

/// The formatted runs in [text], by start. Code comes first and nothing
/// inside it is formatted; a link is never formatted inside either (an
/// underscore in a URL is the URL's). A run that crosses one already found,
/// rather than nesting in it or round it, is text.
List<ChatMarkupSpan> chatMarkupSpans(String text) =>
    _spans(text).where((s) => s.kind != null).map((s) => s.span!).toList();

/// [_Span.kind] null is a link: kept out of formatting, linked in html.
class _Span {
  const _Span(this.kind, this.start, this.end);

  final ChatMarkup? kind;
  final int start;
  final int end;

  ChatMarkupSpan? get span =>
      kind == null ? null : ChatMarkupSpan(kind!, start, end);

  bool crosses(_Span o) =>
      start < o.end &&
      o.start < end &&
      !(start <= o.start && o.end <= end) &&
      !(o.start <= start && end <= o.end);
}

List<_Span> _spans(String text) {
  if (text.isEmpty) return const [];
  final found = <_Span>[];
  final opaque = <_Span>[];
  for (final m in _code.allMatches(text)) {
    final s = _Span(ChatMarkup.code, m.start, m.end);
    found.add(s);
    opaque.add(s);
  }
  for (final m in _link.allMatches(text)) {
    final s = _Span(null, m.start, _trimLink(text, m.start, m.end));
    if (opaque.any((o) => o.start < s.end && s.start < o.end)) continue;
    found.add(s);
    opaque.add(s);
  }
  for (final e in _runs.entries) {
    for (final m in e.value.allMatches(text)) {
      final s = _Span(e.key, m.start, m.end);
      // A link or code may sit inside a run, never across its markers.
      if (opaque.any((o) =>
          o.start < s.end &&
          s.start < o.end &&
          !(s.start < o.start && o.end < s.end))) {
        continue;
      }
      if (found.any((f) => f.crosses(s))) continue;
      found.add(s);
    }
  }
  found.sort((a, b) =>
      a.start != b.start ? a.start.compareTo(b.start) : b.end.compareTo(a.end));
  return found;
}

/// A link's end less trailing punctuation that closes the sentence or a run
/// round it (`*see https://x.y*`, `(https://x.y).`).
int _trimLink(String text, int start, int end) {
  while (end > start && '.,;:!?)*_~\'"'.contains(text[end - 1])) {
    end--;
  }
  return end;
}

/// Whether [text] has anything `chatMarkupToHtml` would format or link.
bool hasChatMarkup(String text) => _spans(text).isNotEmpty;

/// [text] as html: escaped, line breaks as `<br>`, each run as `<b>`, `<i>`,
/// `<s>` or `<code>` without its markers, and bare links linked. Text from
/// [placeholders] (a private-use stand-in mapped to html of its own, such as
/// a Teams `<at>` tag) is put back after.
String chatMarkupToHtml(String text, {Map<String, String> placeholders = const {}}) {
  final spans = _spans(text);
  final opens = <int, List<_Span>>{};
  final closes = <int, List<_Span>>{};
  for (final s in spans) {
    (opens[s.start] ??= []).add(s);
    (closes[s.end] ??= []).add(s);
  }
  final out = StringBuffer();
  final open = <_Span>[];
  for (var i = 0; i <= text.length; i++) {
    // Innermost first: a span that closes here was opened last.
    for (final s in (closes[i] ?? const <_Span>[]).reversed) {
      out.write(_close(s));
      open.remove(s);
    }
    if (i == text.length) break;
    for (final s in opens[i] ?? const <_Span>[]) {
      out.write(_open(s, text));
      open.add(s);
    }
    final marker = spans.any((s) =>
        s.kind != null && (i == s.start || i == s.end - 1));
    if (marker) continue;
    out.write(_escapeChar(text[i]));
  }
  var html = out.toString();
  for (final e in placeholders.entries) {
    html = html.replaceAll(e.key, e.value);
  }
  return html;
}

String _open(_Span s, String text) => switch (s.kind) {
      null => '<a href="${_attr(text.substring(s.start, s.end))}">',
      ChatMarkup.bold => '<b>',
      ChatMarkup.italic => '<i>',
      ChatMarkup.strike => '<s>',
      ChatMarkup.code => '<code>',
    };

String _close(_Span s) => switch (s.kind) {
      null => '</a>',
      ChatMarkup.bold => '</b>',
      ChatMarkup.italic => '</i>',
      ChatMarkup.strike => '</s>',
      ChatMarkup.code => '</code>',
    };

String _escapeChar(String c) => switch (c) {
      '&' => '&amp;',
      '<' => '&lt;',
      '>' => '&gt;',
      '\n' => '<br>',
      _ => c,
    };

String _attr(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('"', '&quot;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

/// The tags `chatMarkupToHtml` writes for a run, and the ones Teams' own
/// editor uses for the same, as the marker that types them.
const chatMarkupTags = {
  'b': ChatMarkup.bold,
  'strong': ChatMarkup.bold,
  'i': ChatMarkup.italic,
  'em': ChatMarkup.italic,
  's': ChatMarkup.strike,
  'strike': ChatMarkup.strike,
  'del': ChatMarkup.strike,
  'code': ChatMarkup.code,
};

/// [value] with [kind] put round its selection, or taken off it when the
/// selection already is (or is just inside) such a run — what Cmd+B and the
/// like do. The selection is trimmed of spaces and each line wrapped on its
/// own (no provider formats across a line break or inside padded markers);
/// a caret gets an empty pair with the caret inside, and a caret inside an
/// empty pair takes it away again. The result selects what was wrapped, so
/// a second combo nests (`*_x_*`) and the same one undoes it.
TextEditingValue toggleChatMarkup(TextEditingValue value, ChatMarkup kind) {
  final sel = value.selection;
  final text = value.text;
  final m = kind.marker;
  if (!sel.isValid || sel.start < 0 || sel.end > text.length) return value;
  if (sel.isCollapsed) {
    final c = sel.start;
    if (c > 0 && c < text.length && text[c - 1] == m && text[c] == m) {
      return TextEditingValue(
        text: text.replaceRange(c - 1, c + 1, ''),
        selection: TextSelection.collapsed(offset: c - 1),
      );
    }
    return TextEditingValue(
      text: text.replaceRange(c, c, '$m$m'),
      selection: TextSelection.collapsed(offset: c + 1),
    );
  }

  // The selected lines' non-blank parts.
  final segments = <(int, int)>[];
  var lineStart = sel.start;
  for (var i = sel.start; i <= sel.end; i++) {
    if (i == sel.end || text[i] == '\n') {
      var s = lineStart, e = i;
      while (s < e && _isSpace(text[s])) {
        s++;
      }
      while (e > s && _isSpace(text[e - 1])) {
        e--;
      }
      if (e > s) segments.add((s, e));
      lineStart = i + 1;
    }
  }
  if (segments.isEmpty) return value;

  final spans = chatMarkupSpans(text).where((s) => s.kind == kind).toList();
  // Only other styles' markers between [a] and [b]: `*_x_*` with `x`
  // selected is still inside the bold.
  bool onlyMarkers(int a, int b) {
    for (var i = a; i < b; i++) {
      if (text[i] == m || !'*_~`'.contains(text[i])) return false;
    }
    return true;
  }

  // The run each segment is in: its markers selected, or just inside them
  // (past any other style's markers). The selection a wrap of several lines
  // leaves takes in the inner markers, so either end may be at a marker.
  (ChatMarkupSpan, int, int)? runOf((int, int) seg) {
    final (s0, e0) = seg;
    for (final span in spans) {
      final s = s0 == span.start ? span.innerStart : s0;
      final e = e0 == span.end ? span.innerEnd : e0;
      if (span.innerStart <= s &&
          e <= span.innerEnd &&
          s < e &&
          onlyMarkers(span.innerStart, s) &&
          onlyMarkers(e, span.innerEnd)) {
        return (span, s, e);
      }
    }
    return null;
  }

  final runs = segments.map(runOf).toList();
  final buf = StringBuffer();
  var at = 0;
  int? first, last;
  if (runs.every((r) => r != null)) {
    // Each run loses its two markers; what was selected stays selected.
    for (final r in runs) {
      final (span, s, e) = r!;
      buf
        ..write(text.substring(at, span.start))
        ..write(text.substring(span.innerStart, span.innerEnd));
      final innerAt = buf.length - (span.innerEnd - span.innerStart);
      first ??= innerAt + (s - span.innerStart);
      last = innerAt + (e - span.innerStart);
      at = span.end;
    }
  } else {
    for (final (i, (s, e)) in segments.indexed) {
      if (runs[i] case (final span, final rs, final re)?) {
        // Already so: left as it is, and still selected.
        buf.write(text.substring(at, span.end));
        final spanAt = buf.length - (span.end - span.start);
        first ??= spanAt + (rs - span.start);
        last = spanAt + (re - span.start);
        at = span.end;
        continue;
      }
      buf
        ..write(text.substring(at, s))
        ..write(m);
      first ??= buf.length;
      buf.write(text.substring(s, e));
      last = buf.length;
      buf.write(m);
      at = e;
    }
  }
  buf.write(text.substring(at));
  return TextEditingValue(
    text: buf.toString(),
    selection: TextSelection(baseOffset: first!, extentOffset: last!),
  );
}

bool _isSpace(String c) => c == ' ' || c == '\t' || c == '\r' || c == ' ';
