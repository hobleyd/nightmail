import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:fpdart/fpdart.dart';
import 'package:intl/intl.dart';

import '../../core/error/failures.dart';
import '../../core/usecases/usecase.dart';
import '../../core/utils/latest_reply.dart' show htmlToPlainText;
import '../entities/chat.dart';
import '../repositories/chat_repository.dart';

/// Forwards a chat message to another conversation of the same account (or
/// Slack workspace): its words as a new message under a "Forwarded from"
/// line, then each of its pictures and files re-sent as a message of its
/// own, as a drop sends them. No provider NightMail talks to documents a
/// forward of its own that all three can do, so this is built from
/// [ChatRepository.sendMessage] alone — see `docs/claude/chat.md`,
/// "Forwarding a message".
///
/// Nobody is tagged again: mentions in the original go as their plain
/// `@Name` text, and `mentions` is always empty.
class ForwardChatMessage
    implements UseCase<ChatForwardResult, ForwardChatMessageParams> {
  const ForwardChatMessage(this._repository);

  final ChatRepository _repository;

  @override
  Future<Either<Failure, ChatForwardResult>> call(
      ForwardChatMessageParams params) async {
    final account = params.accountId;
    final target = params.target;
    final m = params.message;
    final plan = ChatForwardPlan.of(m);
    // Only a video, or only a card: a bare "Forwarded from" line says nothing.
    if (plan.isEmpty) {
      return const Left(UnsupportedFailure(
          message: 'This message has nothing that can be forwarded.'));
    }
    final sent = <ChatMessage>[];
    final skipped = <String>[...plan.left];

    // The words first (with the note above them), so what follows reads as
    // belonging to them. A message that is only a picture still says who
    // it is from.
    final text = forwardText(m, plan.text, note: params.note);
    final first = await _repository.sendMessage(account, target, text);
    if (first case Left(value: final f)) return Left(f);
    sent.add((first as Right<Failure, ChatMessage>).value);

    final pictures = _repository.canSendImage(account, target);
    final anyFile = _repository.canSendAnyFile(account, target);
    for (final item in plan._items) {
      final bytes = switch (item) {
        _Picture(:final src) => await _repository.image(account, src),
        _File(:final src) =>
          (await _repository.file(account, src)).toNullable(),
      };
      if (bytes == null) {
        skipped.add(item.name);
        continue;
      }
      final info = sniffPicture(bytes);
      final mimeType = info?.mimeType ?? item.mimeType ?? _octet;
      final file = ChatOutgoingFile(
        bytes: bytes,
        mimeType: mimeType,
        name: _named(item.name, mimeType),
        width: info?.width,
        height: info?.height,
      );
      if (!(file.isPicture ? pictures : anyFile)) {
        skipped.add(item.name);
        continue;
      }
      final r = await _repository.sendMessage(account, target, '', file: file);
      r.match((_) => skipped.add(item.name), sent.add);
    }
    return Right(ChatForwardResult(sent: sent, notSent: skipped));
  }

  static const _octet = 'application/octet-stream';

  /// [name] with the picture's extension when it has none ("picture 1" →
  /// "picture 1.png"), so the provider shows it as what it is.
  static String _named(String name, String mimeType) {
    final ext = switch (mimeType) {
      'image/png' => 'png',
      'image/jpeg' => 'jpg',
      'image/gif' => 'gif',
      _ => null,
    };
    if (ext == null || RegExp(r'\.[A-Za-z0-9]{2,5}$').hasMatch(name)) {
      return name;
    }
    return '$name.$ext';
  }

  /// What goes as the forward's text: [note] (when given), a blank line,
  /// then "Forwarded from {sender}, {when}:" over [words]. Plain text, the
  /// same on every provider — Teams sends text as typed, so a quote marker
  /// or `*bold*` would show as written there.
  static String forwardText(ChatMessage m, String words,
      {String note = '', DateFormat? format}) {
    final who = m.senderName.trim().isEmpty ? 'Unknown' : m.senderName.trim();
    final when =
        (format ?? DateFormat('d MMM y, h:mm a')).format(m.createdAt.toLocal());
    return [
      if (note.trim().isNotEmpty) ...[note.trim(), ''],
      'Forwarded from $who, $when:',
      if (words.isNotEmpty) words,
    ].join('\n');
  }

  /// The type and size of a PNG, GIF or JPEG from its header; null for
  /// anything else. Teams draws a picture at the size its `<img>` gives.
  static ({String mimeType, int? width, int? height})? sniffPicture(
      Uint8List b) {
    if (b.length >= 24 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47) {
      final d = ByteData.sublistView(b);
      return (
        mimeType: 'image/png',
        width: d.getUint32(16),
        height: d.getUint32(20)
      );
    }
    if (b.length >= 10 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
      final d = ByteData.sublistView(b);
      return (
        mimeType: 'image/gif',
        width: d.getUint16(6, Endian.little),
        height: d.getUint16(8, Endian.little)
      );
    }
    if (b.length >= 4 && b[0] == 0xFF && b[1] == 0xD8) {
      // Walk the segments to the frame header (SOF0–SOF15 bar DHT, JPG,
      // DAC), which carries the size.
      var i = 2;
      while (i + 9 < b.length) {
        if (b[i] != 0xFF) break;
        final marker = b[i + 1];
        if (marker == 0xFF) {
          i++;
          continue;
        }
        final len = (b[i + 2] << 8) | b[i + 3];
        final sof = marker >= 0xC0 &&
            marker <= 0xCF &&
            marker != 0xC4 &&
            marker != 0xC8 &&
            marker != 0xCC;
        if (sof) {
          return (
            mimeType: 'image/jpeg',
            height: (b[i + 5] << 8) | b[i + 6],
            width: (b[i + 7] << 8) | b[i + 8],
          );
        }
        i += 2 + len;
      }
      return (mimeType: 'image/jpeg', width: null, height: null);
    }
    return null;
  }
}

class ForwardChatMessageParams extends Equatable {
  const ForwardChatMessageParams({
    required this.accountId,
    required this.target,
    required this.message,
    this.note = '',
  });

  /// The account (or `slack:{team}` source) the message was read through;
  /// [target] is one of its conversations.
  final String accountId;
  final ChatConversation target;
  final ChatMessage message;

  /// What the user wrote to go above the forward.
  final String note;

  @override
  List<Object?> get props => [accountId, target, message, note];
}

/// What a forward sent, oldest first, and the names of what it could not.
class ChatForwardResult extends Equatable {
  const ChatForwardResult({required this.sent, this.notSent = const []});

  final List<ChatMessage> sent;
  final List<String> notSent;

  @override
  List<Object?> get props => [sent, notSent];
}

/// One picture or file a forward re-sends.
sealed class _Item {
  const _Item(this.name, this.src, this.mimeType);
  final String name;
  final String src;
  final String? mimeType;
}

class _Picture extends _Item {
  const _Picture(String name, String src) : super(name, src, null);
}

class _File extends _Item {
  const _File(super.name, super.src, super.mimeType);
}

/// What forwarding a message carries, worked out before anything is sent —
/// the dialog shows it, and names what stays behind.
class ChatForwardPlan {
  const ChatForwardPlan._(this.text, this._items, this.left);

  /// The message's words as plain text: an emoji's character, a link's
  /// address beside its label, everything else as `htmlToPlainText` reads it.
  final String text;

  final List<_Item> _items;

  /// Names of what a forward cannot carry: videos, and attachments the
  /// provider listed by name only (cards, quoted replies).
  final List<String> left;

  /// The names of the pictures and files that go after the text.
  List<String> get attachments => [for (final i in _items) i.name];

  /// Whether there is anything at all to forward.
  bool get isEmpty => text.isEmpty && _items.isEmpty;

  static final _img = RegExp(r'<img\b[^>]*>', caseSensitive: false);
  static final _emoji = RegExp(r'<emoji\b[^>]*>', caseSensitive: false);
  static final _video =
      RegExp(r'<video\b[^>]*>.*?</video>', caseSensitive: false, dotAll: true);
  static final _link = RegExp(r'<a\b[^>]*\bhref="([^"]*)"[^>]*>(.*?)</a>',
      caseSensitive: false, dotAll: true);

  static final _table =
      RegExp(r'<table\b[^>]*>.*?</table>', caseSensitive: false, dotAll: true);
  static final _row =
      RegExp(r'<tr\b[^>]*>(.*?)</tr>', caseSensitive: false, dotAll: true);
  static final _cell = RegExp(r'<t[hd]\b[^>]*>(.*?)</t[hd]>',
      caseSensitive: false, dotAll: true);

  static String _bare(String url) => url
      .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
      .replaceFirst(RegExp(r'/$'), '');

  // Back into HTML, so the final `htmlToPlainText` decodes it only once.
  static String _escape(String s) =>
      s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

  static String? _attr(String tag, String name) =>
      RegExp('(?:^|\\s)$name="([^"]*)"', caseSensitive: false)
          .firstMatch(tag)
          ?.group(1);

  static String _unescape(String s) => s
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');

  factory ChatForwardPlan.of(ChatMessage m) {
    final items = <_Item>[];
    final left = <String>[];
    var html = m.bodyHtml.replaceAllMapped(_video, (v) {
      final title = _attr(v.group(0)!, 'title');
      left.add(title == null || title.isEmpty ? 'a video' : _unescape(title));
      return '';
    });
    var pictures = 0;
    html = html.replaceAllMapped(_img, (t) {
      final tag = t.group(0)!;
      final alt = _unescape(_attr(tag, 'alt') ?? '');
      // An emoji drawn as a picture (Slack's custom ones) stays words.
      if (_attr(tag, 'data-emoji') != null) return alt;
      final src = _unescape(_attr(tag, 'data-full-src') ?? _attr(tag, 'src') ?? '');
      if (src.isNotEmpty) {
        pictures++;
        final name = alt.isEmpty || alt == 'image' || alt == 'GIF'
            ? 'picture $pictures'
            : alt;
        items.add(_Picture(name, src));
      }
      return '';
    });
    // Teams' `<emoji alt="😀">` would otherwise vanish with its tag.
    html = html.replaceAllMapped(
        _emoji, (e) => _unescape(_attr(e.group(0)!, 'alt') ?? ''));
    html = html.replaceAllMapped(_link, (a) {
      final href = _unescape(a.group(1)!);
      final label = htmlToPlainText(a.group(2)!).trim();
      if (label.isEmpty || href.startsWith('mailto:')) {
        return label.isEmpty ? href : label;
      }
      // Slack shows a bare address without its scheme: one copy is enough.
      if (_bare(label) == _bare(href)) return href;
      return '$label ($href)';
    });
    // A table's cells would otherwise run together ("TechnologyAlexNo"):
    // a row a line, its cells between " | ".
    html = html.replaceAllMapped(_table, (t) {
      final rows = [
        for (final r in _row.allMatches(t.group(0)!))
          [
            for (final c in _cell.allMatches(r.group(1)!))
              htmlToPlainText(c.group(1)!).replaceAll(RegExp(r'\s+'), ' '),
          ].join(' | '),
      ];
      return '<div>${rows.map(_escape).join('<br>')}</div>';
    });
    for (final f in m.files) {
      items.add(_File(f.name, f.src, f.mimeType));
    }
    left.addAll(m.attachmentNames);
    return ChatForwardPlan._(htmlToPlainText(html).trim(), items, left);
  }
}
