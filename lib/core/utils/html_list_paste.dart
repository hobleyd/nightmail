import 'html_entities.dart';

/// The text a chat paste gives for the clipboard's [html] when it holds a
/// list, or null when it holds none, so the paste takes the plain text as
/// usual.
///
/// Browsers write the plain-text version of a list item that wraps a
/// paragraph (`<li><p>…</p></li>`, as Google Docs and most web pages copy)
/// as the paragraph followed by a blank line, with no number or bullet. In a
/// chat box that becomes a blank line under every item. Here:
///  - each item is one line: `1. ` in an `<ol>` (counting from its
///    `start`), `• ` in a `<ul>` or under no list at all (Chrome drops the
///    `<ol>`/`<ul>` when the selection lies inside the list);
///  - a nested list is indented two spaces per level;
///  - a paragraph inside an item is a line of its own, with no blank line;
///    paragraphs and lists outside items are separated by one blank line.
String? listPasteText(String html) {
  final body = html
      .replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '')
      .replaceAll(
          RegExp(r'<(head|style|script|title)\b[^>]*>.*?</\1\s*>',
              caseSensitive: false, dotAll: true),
          '');
  if (!RegExp(r'<li\b', caseSensitive: false).hasMatch(body)) return null;

  final out = StringBuffer();
  final lists = <_List>[];
  var itemDepth = 0; // open <li>s
  var lineStarted = false; // text written on the current line
  var pendingBreak = 0; // 0 none, 1 new line, 2 blank line
  var preDepth = 0; // inside <pre>: whitespace kept
  String? pendingPrefix;

  void requestBreak(int level) {
    if (level > pendingBreak) pendingBreak = level;
  }

  void write(String text) {
    if (out.isNotEmpty && pendingBreak > 0) {
      out.write('\n' * pendingBreak);
      lineStarted = false;
    }
    pendingBreak = 0;
    if (!lineStarted) {
      if (pendingPrefix != null) {
        out.write(pendingPrefix);
        pendingPrefix = null;
      } else if (itemDepth > 0) {
        // A further paragraph of an item sits under its text.
        out.write('  ' * lists.length.clamp(1, 99) + ' ');
      }
      lineStarted = true;
    }
    out.write(text);
  }

  final token = RegExp(r'<(/?)([a-zA-Z][a-zA-Z0-9]*)([^>]*)>|([^<]+)');
  for (final m in token.allMatches(body)) {
    final rawText = m.group(4);
    if (rawText != null) {
      var text =
          decodeHtmlEntities(rawText).replaceAll(String.fromCharCode(0xa0), ' ');
      if (preDepth > 0) {
        text = text.replaceAll('\r\n', '\n');
        if (text.isEmpty) continue;
        write(text);
        lineStarted = !text.endsWith('\n');
        continue;
      }
      text = text.replaceAll(RegExp(r'\s+'), ' ');
      if (!lineStarted || pendingBreak > 0) text = text.trimLeft();
      if (text.isEmpty) continue;
      write(text);
      continue;
    }
    final closing = m.group(1) == '/';
    final tag = m.group(2)!.toLowerCase();
    final inItem = itemDepth > 0;
    switch (tag) {
      case 'ol' || 'ul':
        // Google Docs nests a list beside its parent item
        // (`<ol><li>a</li><ol>…</ol>`), not inside it.
        if (closing) {
          if (lists.isNotEmpty) lists.removeLast();
          requestBreak(itemDepth > 0 || lists.isNotEmpty ? 1 : 2);
        } else {
          final start = RegExp(r'''start\s*=\s*["']?(-?\d+)''',
                  caseSensitive: false)
              .firstMatch(m.group(3)!);
          lists.add(_List(
              ordered: tag == 'ol',
              next: start == null ? 1 : int.parse(start.group(1)!)));
          requestBreak(inItem || lists.length > 1 ? 1 : 2);
        }
      case 'li':
        if (closing) {
          if (itemDepth > 0) itemDepth--;
          pendingPrefix = null;
          requestBreak(1);
        } else {
          itemDepth++;
          requestBreak(1);
          final list = lists.isEmpty ? null : lists.last;
          final indent = '  ' * (lists.length - 1).clamp(0, 99);
          if (list != null && list.ordered) {
            pendingPrefix = '$indent${list.next++}. ';
          } else {
            pendingPrefix = '$indent• ';
          }
          lineStarted = false;
        }
      case 'br':
        if (out.isNotEmpty || lineStarted) {
          out.write('\n');
          lineStarted = false;
        }
      case 'td' || 'th':
        if (!closing && lineStarted && pendingBreak == 0) out.write('  ');
      case 'pre':
        preDepth = closing ? (preDepth - 1).clamp(0, 99) : preDepth + 1;
        requestBreak(inItem ? 1 : 2);
      case 'p' ||
            'div' ||
            'h1' ||
            'h2' ||
            'h3' ||
            'h4' ||
            'h5' ||
            'h6' ||
            'blockquote' ||
            'table' ||
            'tr':
        requestBreak(inItem ? 1 : 2);
    }
  }
  final text = out
      .toString()
      .split('\n')
      .map((l) => l.trimRight())
      .join('\n')
      .trim();
  return text.isEmpty ? null : text;
}

class _List {
  _List({required this.ordered, required this.next});
  final bool ordered;
  int next;
}
