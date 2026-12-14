import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../pages/compose_window.dart';
import '../../../core/platform/clipboard_image.dart';
import '../../../core/utils/html_entities.dart';
import 'chat_attachment_menu.dart';
import 'chat_video_player.dart';

/// A chat message's HTML as styled text — no webview.
///
/// Chat bodies are a small dialect: Teams sends `<p>`, `<b>`/`<strong>`,
/// `<i>`/`<em>`, `<u>`, `<s>`, `<code>`, `<pre>`, `<a>`, `<at>` mentions,
/// lists, `<blockquote>`, `<table>` and `<img>` (emoji, inline images); Nightware's
/// rendering of Talk's Markdown is the same subset (ADR 0009 D4). One
/// webview per message would not scale to a scrolling history, and a text
/// rendering cannot run script. An emoji keeps its `alt`; any other image is
/// fetched through [loadImage] — the datasource decides what may be fetched
/// and with which credentials — and reads "[image]" without one.
class ChatMessageBody extends StatefulWidget {
  const ChatMessageBody({
    super.key,
    required this.html,
    required this.style,
    this.loadImage,
    this.loadVideo,
  });

  final String html;
  final TextStyle style;
  final Future<Uint8List?> Function(String src)? loadImage;

  /// Plays a `<video>` in NightMail's player; without one a video opens its
  /// provider's page (`data-href`).
  final ChatVideoLoader? loadVideo;

  @override
  State<ChatMessageBody> createState() => _ChatMessageBodyState();
}

class _ChatMessageBodyState extends State<ChatMessageBody> {
  final _recognizers = <TapGestureRecognizer>[];
  InlineSpan? _span;
  String? _builtFor;
  Brightness? _builtBrightness;

  @override
  void dispose() {
    for (final r in _recognizers) {
      r.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    if (_span == null ||
        _builtFor != widget.html ||
        _builtBrightness != brightness) {
      for (final r in _recognizers) {
        r.dispose();
      }
      _recognizers.clear();
      _span = _ChatHtml(
        base: widget.style,
        accent: Theme.of(context).colorScheme.primary,
        codeBg: Theme.of(context).colorScheme.onSurface.withAlpha(20),
        rule: Theme.of(context).colorScheme.onSurface.withAlpha(50),
        onRecognizer: _recognizers.add,
        onLink: _open,
        onLinkMenu: _linkMenu,
        loadImage: widget.loadImage,
        loadVideo: widget.loadVideo,
      ).render(widget.html);
      _builtFor = widget.html;
      _builtBrightness = brightness;
    }
    // Selection comes from the SelectionArea the conversation view wraps
    // its history in; plain Text.rich keeps the link recognizers working.
    return Text.rich(TextSpan(children: [_span!]));
  }

  /// A `mailto:` composes in NightMail's own window, as one in a mail body
  /// does (`openBodyLink`): this is the mail application, and handing the URI
  /// to the OS shows its handler picker, or another client, instead.
  void _open(String href) {
    final uri = Uri.tryParse(href);
    if (uri == null) return;
    if (uri.isScheme('mailto')) {
      if (mounted) ComposeWindowApp.openMailto(context, uri);
      return;
    }
    launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  /// A link's right-click menu: Open Link, and Copy Link — or, for a
  /// `mailto:`, Copy Email Address, which copies the address alone.
  Future<void> _linkMenu(String href, Offset at) async {
    final uri = Uri.tryParse(href);
    final mailto = uri != null && uri.isScheme('mailto');
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    PopupMenuItem<bool> item(bool copy, IconData icon, String label) =>
        PopupMenuItem(
          value: copy,
          height: 36,
          child: Row(children: [
            Icon(icon, size: 18),
            const SizedBox(width: 10),
            Flexible(child: Text(label, overflow: TextOverflow.ellipsis)),
          ]),
        );
    final copy = await showMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(
          at & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        item(false, Icons.open_in_new_rounded, 'Open Link'),
        item(true, Icons.copy_rounded,
            mailto ? 'Copy Email Address' : 'Copy Link'),
      ],
    );
    if (copy == null || !mounted) return;
    if (!copy) {
      _open(href);
      return;
    }
    await Clipboard.setData(
        ClipboardData(text: mailto ? Uri.decodeComponent(uri.path) : href));
  }
}

/// A link's recognizer: a tap opens it, and a right-click is claimed as it
/// lands — the conversation's `SelectionArea` tracks the secondary button
/// too and, on Windows and Linux, opened its Copy / Select All toolbar on
/// the press, under the link's menu (see [ChatSecondaryClick]).
class ChatLinkRecognizer extends TapGestureRecognizer {
  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    if (event.buttons == kSecondaryButton) {
      resolve(GestureDisposition.accepted);
    }
  }
}

class _ChatHtml {
  _ChatHtml({
    required this.base,
    required this.accent,
    required this.codeBg,
    required this.rule,
    required this.onRecognizer,
    required this.onLink,
    required this.onLinkMenu,
    this.loadImage,
    this.loadVideo,
  });

  final TextStyle base;
  final Color accent;
  final Color codeBg;
  final Color rule;
  final void Function(TapGestureRecognizer) onRecognizer;
  final void Function(String href) onLink;
  final void Function(String href, Offset globalPosition) onLinkMenu;
  final Future<Uint8List?> Function(String src)? loadImage;
  final ChatVideoLoader? loadVideo;

  static final _token = RegExp(r'<(/?)([a-zA-Z0-9]+)([^>]*)>|([^<]+)');
  static final _tableEnd = RegExp(r'</table\s*>', caseSensitive: false);
  static final _row =
      RegExp(r'<tr\b[^>]*>(.*?)(?=<tr\b|</table|$)', caseSensitive: false, dotAll: true);
  static final _cell = RegExp(r'<(td|th)\b[^>]*>(.*?)(?=<t[dh]\b|</tr|$)',
      caseSensitive: false, dotAll: true);
  static final _attr = RegExp(r'''([a-zA-Z-]+)\s*=\s*("([^"]*)"|'([^']*)')''');

  InlineSpan render(String html) {
    final out = <InlineSpan>[];
    final styles = <TextStyle>[base];
    final tags = <String>[];
    final hrefs = <String?>[];
    final listCounters = <int?>[];
    var atLineStart = true;
    var skipTo = 0;

    void text(String s) {
      if (s.isEmpty) return;
      final href = hrefs.lastWhere((h) => h != null, orElse: () => null);
      TapGestureRecognizer? tap;
      if (href != null) {
        tap = ChatLinkRecognizer()
          ..onTap = (() => onLink(href))
          ..onSecondaryTapUp = ((d) => onLinkMenu(href, d.globalPosition));
        onRecognizer(tap);
      }
      out.add(TextSpan(text: s, style: styles.last, recognizer: tap));
      atLineStart = s.endsWith('\n');
    }

    void newline() {
      if (!atLineStart && out.isNotEmpty) text('\n');
    }

    void push(String tag, TextStyle style) {
      tags.add(tag);
      styles.add(style);
    }

    void pop(String tag) {
      final i = tags.lastIndexOf(tag);
      if (i < 0) return;
      tags.removeRange(i, tags.length);
      styles.removeRange(i + 1, styles.length);
    }

    final source = html.replaceAll(
      RegExp(r'<(style|script)[^>]*>.*?</\1>', caseSensitive: false, dotAll: true),
      '',
    );
    for (final m in _token.allMatches(source)) {
      if (m.start < skipTo) continue;
      final raw = m.group(4);
      if (raw != null) {
        final decoded = _decode(raw.replaceAll(RegExp(r'\s*\n\s*'), ' '));
        text(atLineStart ? decoded.trimLeft() : decoded);
        continue;
      }
      final closing = m.group(1) == '/';
      final tag = m.group(2)!.toLowerCase();
      final attrs = _attrs(m.group(3) ?? '');
      final cur = styles.last;
      if (closing) {
        switch (tag) {
          case 'p' || 'div' || 'blockquote' || 'pre' || 'li':
            newline();
          case 'ul' || 'ol':
            if (listCounters.isNotEmpty) listCounters.removeLast();
            newline();
          case 'a':
            if (hrefs.isNotEmpty) hrefs.removeLast();
        }
        pop(tag);
        continue;
      }
      switch (tag) {
        case 'table':
          // A table is a widget of its own, each cell rendered like a body.
          final end = _tableEnd.firstMatch(source.substring(m.end));
          final inner = end == null
              ? source.substring(m.end)
              : source.substring(m.end, m.end + end.start);
          skipTo = end == null ? source.length : m.end + end.end;
          final table = _table(inner);
          if (table != null) {
            newline();
            out.add(WidgetSpan(child: table));
            atLineStart = false;
          }
        case 'br':
          text('\n');
        case 'p' || 'div':
          newline();
        case 'b' || 'strong' || 'h1' || 'h2' || 'h3' || 'h4':
          push(tag, cur.copyWith(fontWeight: FontWeight.w700));
        case 'i' || 'em':
          push(tag, cur.copyWith(fontStyle: FontStyle.italic));
        case 'u':
          push(tag, cur.copyWith(decoration: TextDecoration.underline));
        case 's' || 'strike' || 'del':
          push(tag, cur.copyWith(decoration: TextDecoration.lineThrough));
        case 'code' || 'pre':
          if (tag == 'pre') newline();
          push(tag,
              cur.copyWith(fontFamily: 'Menlo', backgroundColor: codeBg));
        case 'blockquote':
          newline();
          push(tag, cur.copyWith(color: cur.color?.withAlpha(170)));
          text('▍ ');
        case 'at':
          push(tag, cur.copyWith(color: accent, fontWeight: FontWeight.w600));
          text('@');
        case 'a':
          final href = attrs['href'];
          hrefs.add(_safeHref(href));
          push(tag, cur.copyWith(
            color: accent,
            decoration: TextDecoration.underline,
          ));
        case 'ul':
          newline();
          listCounters.add(null);
        case 'ol':
          newline();
          listCounters.add(0);
        case 'li':
          newline();
          final n = listCounters.isEmpty ? null : listCounters.last;
          if (n == null) {
            text('•  ');
          } else {
            listCounters[listCounters.length - 1] = n + 1;
            text('${n + 1}.  ');
          }
        case 'video':
          // A video the datasource wrote (`src` is its own reference, only
          // ever handed back to it): its poster with a play badge, or a tile.
          final src = attrs['src'] ?? '';
          final title = attrs['title'] ?? '';
          final href = _safeHref(attrs['data-href']);
          final poster = attrs['poster'] ?? '';
          final width = double.tryParse(attrs['width'] ?? '');
          final height = double.tryParse(attrs['height'] ?? '');
          final playable = src.isNotEmpty && loadVideo != null;
          if (!playable && href == null) {
            text(title.isEmpty ? '[video]' : '[video: $title]');
            continue;
          }
          void play(BuildContext context) => playChatVideo(
                context,
                src: playable ? src : '',
                title: title.isEmpty ? 'Video' : title,
                href: href,
                size: width != null && height != null
                    ? Size(width, height)
                    : null,
                load: loadVideo,
              );
          final load = loadImage;
          newline();
          out.add(WidgetSpan(
            alignment: PlaceholderAlignment.bottom,
            child: poster.isNotEmpty && load != null
                ? ChatImage(
                    src: poster,
                    load: load,
                    alt: title,
                    width: width,
                    height: height,
                    videoHref: href,
                    onPlay: play,
                  )
                : ChatVideoTile(title: title, onPlay: play),
          ));
          atLineStart = false;
        case 'img' when attrs.containsKey('data-emoji'):
          // A workspace's own emoji (Slack): a picture the size of the text.
          final src = attrs['src'] ?? '';
          final load = loadImage;
          final alt = attrs['alt'] ?? '';
          if (load == null || src.isEmpty) {
            text(alt);
          } else {
            out.add(WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: ChatEmojiImage(
                src: src,
                load: load,
                alt: alt,
                size: (styles.last.fontSize ?? 13) * 1.35,
              ),
            ));
            atLineStart = false;
          }
        case 'img':
          final alt = attrs['alt'] ?? '';
          // An emoji's alt is the character itself; a GIF's can be as
          // short ("GIF", "lol") but is words, so it stays a picture.
          final isEmoji = (attrs['itemtype'] ?? '').contains('Emoji') ||
              (alt.isNotEmpty &&
                  alt.runes.length <= 3 &&
                  !alt.contains(RegExp(r'[A-Za-z0-9]')));
          final src = attrs['src'] ?? '';
          final load = loadImage;
          if (isEmoji) {
            text(alt);
          } else if (load == null || src.isEmpty) {
            text('[image]');
          } else {
            out.add(WidgetSpan(
              alignment: PlaceholderAlignment.bottom,
              child: ChatImage(
                src: src,
                load: load,
                alt: alt,
                width: double.tryParse(attrs['width'] ?? ''),
                height: double.tryParse(attrs['height'] ?? ''),
                videoHref: _safeHref(attrs['data-video-href']),
                fullSrc: attrs['data-full-src'],
              ),
            ));
            atLineStart = false;
          }
        case 'emoji':
          text(attrs['alt'] ?? '');
      }
    }
    while (out.isNotEmpty &&
        out.last is TextSpan &&
        ((out.last as TextSpan).text ?? '').trim().isEmpty) {
      out.removeLast();
    }
    if (out.isNotEmpty && out.last is TextSpan) {
      final last = out.removeLast() as TextSpan;
      out.add(TextSpan(
        text: last.text?.trimRight(),
        style: last.style,
        recognizer: last.recognizer,
      ));
    }
    return TextSpan(children: out);
  }

  /// The rows and cells of a `<table>`'s inside — `<thead>`/`<tbody>` and
  /// unclosed cells tolerated — laid out in a bordered grid that scrolls
  /// sideways when wider than the bubble. A header cell is bold on a tint.
  Widget? _table(String inner) {
    final rows = [
      for (final r in _row.allMatches(inner))
        [
          for (final c in _cell.allMatches(r.group(1)!))
            (header: c.group(1)!.toLowerCase() == 'th', html: c.group(2)!),
        ],
    ].where((r) => r.isNotEmpty).toList();
    if (rows.isEmpty) return null;
    final columns = rows.map((r) => r.length).reduce((a, b) => a > b ? a : b);
    TableCell cell(({bool header, String html})? c) {
      final style = c != null && c.header
          ? base.copyWith(fontWeight: FontWeight.w700)
          : base;
      final span = c == null
          ? const TextSpan()
          : _ChatHtml(
              base: style,
              accent: accent,
              codeBg: codeBg,
              rule: rule,
              onRecognizer: onRecognizer,
              onLink: onLink,
              onLinkMenu: onLinkMenu,
              loadImage: loadImage,
            ).render(c.html.replaceAll(_tableEnd, ''));
      return TableCell(
        child: Container(
          color: c != null && c.header ? codeBg : null,
          constraints: const BoxConstraints(maxWidth: 280),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Text.rich(TextSpan(children: [span])),
        ),
      );
    }

    return _ChatTable(
      table: Table(
        defaultColumnWidth: const IntrinsicColumnWidth(),
        border: TableBorder.all(color: rule),
        children: [
          for (final r in rows)
            TableRow(children: [
              for (var i = 0; i < columns; i++) cell(r.elementAtOrNull(i)),
            ]),
        ],
      ),
    );
  }

  static Map<String, String> _attrs(String s) => {
        for (final m in _attr.allMatches(s))
          m.group(1)!.toLowerCase(): _decode(m.group(3) ?? m.group(4) ?? ''),
      };

  /// Only links a person would follow on purpose; anything else is text.
  static String? _safeHref(String? href) {
    final uri = href == null ? null : Uri.tryParse(href.trim());
    if (uri == null) return null;
    return const {'http', 'https', 'mailto'}.contains(uri.scheme)
        ? uri.toString()
        : null;
  }

  /// `&#160;` is a plain space here, as `&nbsp;` is; every other reference
  /// (`&rsquo;` from a Word paste included) goes through the shared decoder.
  static String _decode(String s) =>
      decodeHtmlEntities(s.replaceAll('&#160;', ' '));
}

/// A table wider than the bubble scrolls sideways under a scrollbar that is
/// always shown. The platform's own scrollbar only appears once you are
/// already scrolling, and on desktop a mouse drag selects text (the list is
/// a `SelectionArea`) rather than scrolling. Without a visible thumb to drag,
/// a mouse with no horizontal wheel could not reach the hidden columns.
/// A table that fits draws no scrollbar.
class _ChatTable extends StatefulWidget {
  const _ChatTable({required this.table});

  final Widget table;

  @override
  State<_ChatTable> createState() => _ChatTableState();
}

class _ChatTableState extends State<_ChatTable> {
  final _controller = ScrollController();

  /// Whether the table is wider than the bubble, so the thumb is drawn.
  bool _overflows = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Scrollbar(
        controller: _controller,
        thumbVisibility: true,
        // Material's Android scrollbar is display-only unless asked.
        interactive: true,
        child: ScrollConfiguration(
          // This Scrollbar replaces the platform's, rather than adding a second.
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (n) {
              final overflows = n.metrics.maxScrollExtent > 0;
              if (overflows != _overflows) {
                setState(() => _overflows = overflows);
              }
              return false;
            },
            child: SingleChildScrollView(
              controller: _controller,
              scrollDirection: Axis.horizontal,
              // Room under the last row so the thumb never covers it.
              padding: EdgeInsets.only(bottom: _overflows ? 12 : 0),
              child: widget.table,
            ),
          ),
        ),
      ),
    );
  }
}

/// A workspace's own emoji: [size] square, inline with the text, its `:name:`
/// as the tooltip — and as the text while it loads or when it cannot be.
class ChatEmojiImage extends StatefulWidget {
  const ChatEmojiImage({
    super.key,
    required this.src,
    required this.load,
    required this.alt,
    required this.size,
  });

  final String src;
  final Future<Uint8List?> Function(String src) load;
  final String alt;
  final double size;

  @override
  State<ChatEmojiImage> createState() => _ChatEmojiImageState();
}

class _ChatEmojiImageState extends State<ChatEmojiImage> {
  late Future<Uint8List?> _bytes = widget.load(widget.src);

  @override
  void didUpdateWidget(ChatEmojiImage old) {
    super.didUpdateWidget(old);
    if (old.src != widget.src) _bytes = widget.load(widget.src);
  }

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.alt,
      child: FutureBuilder<Uint8List?>(
        future: _bytes,
        builder: (context, snap) {
          final bytes = snap.data;
          if (bytes == null) {
            return snap.connectionState == ConnectionState.done
                ? Text(widget.alt)
                : SizedBox.square(dimension: widget.size);
          }
          return Image.memory(
            bytes,
            width: widget.size,
            height: widget.size,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            semanticLabel: widget.alt,
            errorBuilder: (_, _, _) => Text(widget.alt),
          );
        },
      ),
    );
  }
}

/// A picture in a message, at most [maxWidth] × [maxHeight]; tapping it opens
/// it full size — [fullSrc] when the provider shows a thumbnail inline (Slack)
/// — at its own size, or fitted to the window when it is bigger. Sized from the tag's own width and height while it loads, so
/// the history does not jump; "[image]" when it cannot be fetched.
///
/// With [videoHref] it is a video's poster frame (`data-video-href`): it
/// wears a play badge and a tap opens [videoHref] — the provider's own page
/// plays it — instead of the picture.
class ChatImage extends StatefulWidget {
  const ChatImage({
    super.key,
    required this.src,
    required this.load,
    this.alt = '',
    this.width,
    this.height,
    this.videoHref,
    this.fullSrc,
    this.onPlay,
  });

  final String src;
  final Future<Uint8List?> Function(String src) load;
  final String alt;
  final double? width;
  final double? height;
  final String? videoHref;

  /// The original picture (`data-full-src`) when [src] is a thumbnail.
  final String? fullSrc;

  /// Makes this a video's poster that plays in NightMail's player on a tap,
  /// rather than opening [videoHref].
  final void Function(BuildContext context)? onPlay;

  static const maxWidth = 320.0;
  static const maxHeight = 260.0;

  @override
  State<ChatImage> createState() => _ChatImageState();
}

class _ChatImageState extends State<ChatImage> {
  late Future<Uint8List?> _bytes = widget.load(widget.src);

  @override
  void didUpdateWidget(ChatImage old) {
    super.didUpdateWidget(old);
    if (old.src != widget.src) _bytes = widget.load(widget.src);
  }

  /// The tag's size scaled into the bounds, or a modest box when it has none.
  Size get _placeholder {
    final w = widget.width, h = widget.height;
    if (w == null || h == null || w <= 0 || h <= 0) return const Size(160, 120);
    final scale = [1.0, ChatImage.maxWidth / w, ChatImage.maxHeight / h]
        .reduce((a, b) => a < b ? a : b);
    return Size(w * scale, h * scale);
  }

  void _open(Uint8List bytes) {
    final w = widget.width, h = widget.height;
    final full = widget.fullSrc;
    final hasFull = full != null && full.isNotEmpty;
    showDialog<void>(
      context: context,
      builder: (context) => ChatImageViewer(
        preview: bytes,
        alt: widget.alt,
        full: hasFull ? widget.load(full) : null,
        // Beside a full-size source the tag's size is the original's (Slack's
        // `original_w`/`_h`); otherwise it may be a display size, so the
        // decoded image decides.
        size: hasFull && w != null && h != null && w > 0 && h > 0
            ? Size(w, h)
            : null,
      ),
    );
  }

  /// The original when the message shows a thumbnail ([ChatImage.fullSrc],
  /// Slack), else [shown] — what Copy and Save hand on.
  Future<Uint8List> _original(Uint8List shown) async {
    final full = widget.fullSrc;
    if (full == null || full.isEmpty) return shown;
    return await widget.load(full) ?? shown;
  }

  Future<void> _menu(Offset at, Uint8List shown) async {
    final choice = await showChatAttachmentMenu(
      context,
      at,
      openLabel: 'Open Image',
      copyLabel: 'Copy Image',
      saveLabel: 'Save Image As…',
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case ChatAttachmentAction.open:
        _open(shown);
      case ChatAttachmentAction.copy:
        final original = await _original(shown);
        if (mounted) await copyChatImage(context, original, fallback: shown);
      case ChatAttachmentAction.save:
        final original = await _original(shown);
        if (mounted) await saveChatImage(context, original, widget.alt);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: FutureBuilder<Uint8List?>(
        future: _bytes,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) {
            final size = _placeholder;
            return Container(
              width: size.width,
              height: size.height,
              decoration: BoxDecoration(
                color: scheme.onSurface.withAlpha(15),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Center(
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          }
          final bytes = snap.data;
          final video = widget.videoHref;
          final onPlay = widget.onPlay;
          final isVideo = video != null || onPlay != null;
          final kind = isVideo ? 'video' : 'image';
          final missing = Text(
            widget.alt.isNotEmpty ? '[$kind: ${widget.alt}]' : '[$kind]',
            style: TextStyle(fontSize: 12, color: scheme.onSurface.withAlpha(140)),
          );
          void play() => onPlay != null
              ? onPlay(context)
              : launchUrl(Uri.parse(video!),
                  mode: LaunchMode.externalApplication);
          if (bytes == null) {
            if (!isVideo) return missing;
            // No poster, but the video can still be opened.
            return MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(onTap: play, child: missing),
            );
          }
          final picture = ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: ChatImage.maxWidth,
              maxHeight: ChatImage.maxHeight,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.memory(
                bytes,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => missing,
              ),
            ),
          );
          if (isVideo) {
            return Tooltip(
              message: 'Play${widget.alt.isNotEmpty ? ' ${widget.alt}' : ''}',
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: play,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      picture,
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: const BoxDecoration(
                          color: Color(0x99000000),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.play_arrow_rounded,
                            size: 32, color: Colors.white),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }
          return MouseRegion(
            cursor: SystemMouseCursors.zoomIn,
            child: GestureDetector(
              onTap: () => _open(bytes),
              // Right-click: Open, Copy Image, Save Image As… (desktop; a
              // phone has no secondary tap, and its long-press is the
              // message's reactions).
              child: ChatSecondaryClick(
                onSecondaryTapUp: canWriteClipboardAttachments
                    ? (at) => _menu(at, bytes)
                    : null,
                child: picture,
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Puts [bytes] on the clipboard as a picture. A runner decodes with the
/// platform's codecs (GDI+ and gdk-pixbuf have no WebP or HEIC), so a
/// refusal is retried as a PNG Flutter re-encodes, then with [fallback] (the
/// thumbnail already showing); only then is a failure said.
Future<void> copyChatImage(BuildContext context, Uint8List bytes,
    {Uint8List? fallback}) async {
  if (await writeClipboardImage(bytes)) return;
  final png = await _asPng(bytes);
  if (png != null && await writeClipboardImage(png)) return;
  if (fallback != null &&
      !identical(fallback, bytes) &&
      await writeClipboardImage(fallback)) {
    return;
  }
  if (context.mounted) {
    showChatAttachmentNote(context, 'Could not copy the image');
  }
}

Future<Uint8List?> _asPng(Uint8List bytes) async {
  try {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
    frame.image.dispose();
    codec.dispose();
    return data?.buffer.asUint8List();
  } catch (e) {
    debugPrint('[ChatImage] re-encode ${e.runtimeType}');
    return null;
  }
}

/// Save Image As…: [bytes] to where the save panel says, named from [alt].
Future<void> saveChatImage(
    BuildContext context, Uint8List bytes, String alt) async {
  try {
    final location =
        await getSaveLocation(suggestedName: chatImageFileName(alt, bytes));
    if (location == null) return;
    await File(location.path).writeAsBytes(bytes);
  } catch (e) {
    debugPrint('[ChatImage] save ${e.runtimeType}');
    if (context.mounted) {
      showChatAttachmentNote(context, 'Could not save the image');
    }
  }
}

/// The name Save Image As… suggests: the picture's [alt] when it is a file
/// name (Slack's and Google's uploads carry one), else "image", with the
/// extension its [bytes] say it is.
@visibleForTesting
String chatImageFileName(String alt, Uint8List bytes) {
  bool starts(List<int> sig) =>
      bytes.length >= sig.length &&
      [for (var i = 0; i < sig.length; i++) bytes[i] == sig[i]].every((b) => b);
  final ext = starts(const [0x89, 0x50, 0x4E, 0x47])
      ? 'png'
      : starts(const [0xFF, 0xD8, 0xFF])
          ? 'jpg'
          : starts(const [0x47, 0x49, 0x46])
              ? 'gif'
              : bytes.length >= 12 &&
                      starts(const [0x52, 0x49, 0x46, 0x46]) &&
                      String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP'
                  ? 'webp'
                  : 'png';
  final safe = alt.trim().replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
  final stem = safe.contains('.')
      ? safe.substring(0, safe.lastIndexOf('.'))
      : '';
  return '${stem.isEmpty ? 'image' : stem}.$ext';
}

/// A tapped picture: [preview] (the bytes already shown) until [full] arrives,
/// at the picture's own size — [size] when the message gives it, else the
/// decoded image's — shrunk to fit the window when it is bigger.
class ChatImageViewer extends StatelessWidget {
  const ChatImageViewer({
    super.key,
    required this.preview,
    this.full,
    this.size,
    this.alt = '',
  });

  final Uint8List preview;
  final Future<Uint8List?>? full;
  final Size? size;

  /// The picture's alt, which names a saved copy ([chatImageFileName]).
  final String alt;

  /// Right-click: Copy Image and Save Image As… of [bytes] — the original
  /// once it has arrived.
  Future<void> _menu(BuildContext context, Offset at, Uint8List bytes) async {
    final choice = await showChatAttachmentMenu(
      context,
      at,
      copyLabel: 'Copy Image',
      saveLabel: 'Save Image As…',
    );
    if (!context.mounted) return;
    switch (choice) {
      case ChatAttachmentAction.copy:
        await copyChatImage(context, bytes, fallback: preview);
      case ChatAttachmentAction.save:
        await saveChatImage(context, bytes, alt);
      case ChatAttachmentAction.open || null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      clipBehavior: Clip.antiAlias,
      child: FutureBuilder<Uint8List?>(
        future: full,
        builder: (context, snap) {
          final loading =
              full != null && snap.connectionState != ConnectionState.done;
          final bytes = snap.data ?? preview;
          final size = this.size;
          // Without a known size the image lays itself out at its own pixel
          // size, keeping its aspect ratio inside the window. With one, the
          // thumbnail stands in at the final size so nothing jumps.
          final picture = Image.memory(
            bytes,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            // An original Flutter cannot decode (HEIC on some platforms)
            // falls back to the thumbnail that was already showing.
            errorBuilder: (_, _, _) =>
                Image.memory(preview, fit: BoxFit.contain),
          );
          Widget image = picture;
          if (size != null) {
            image = LayoutBuilder(builder: (context, box) {
              final scale = [
                1.0,
                box.maxWidth / size.width,
                box.maxHeight / size.height,
              ].reduce((a, b) => a < b ? a : b);
              return SizedBox(
                width: size.width * scale,
                height: size.height * scale,
                child: picture,
              );
            });
          }
          return Stack(
            alignment: Alignment.center,
            children: [
              InteractiveViewer(
                maxScale: 6,
                child: ChatSecondaryClick(
                  onSecondaryTapUp: canWriteClipboardAttachments
                      ? (at) => _menu(context, at, bytes)
                      : null,
                  child: image,
                ),
              ),
              if (loading)
                const Positioned(
                  left: 10,
                  top: 10,
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              Positioned(
                top: 4,
                right: 4,
                child: IconButton.filledTonal(
                  icon: const Icon(Icons.close, size: 18),
                  tooltip: 'Close',
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// A video with no poster: a play icon and its name, played on a tap.
class ChatVideoTile extends StatelessWidget {
  const ChatVideoTile({super.key, required this.title, required this.onPlay});

  final String title;
  final void Function(BuildContext context) onPlay;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Tooltip(
        message: 'Play${title.isNotEmpty ? ' $title' : ''}',
        child: Material(
          color: scheme.onSurface.withAlpha(15),
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => onPlay(context),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: ChatImage.maxWidth),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 14, 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(6),
                      decoration: const BoxDecoration(
                        color: Color(0x99000000),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.play_arrow_rounded,
                          size: 22, color: Colors.white),
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        title.isEmpty ? 'Video' : title,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
