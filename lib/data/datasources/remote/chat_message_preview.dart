import '../../../core/utils/latest_reply.dart' show htmlToPlainText;
import '../../../domain/entities/chat.dart';

/// What a conversation's row says of [m] when it is the last message: its
/// words, or the first file's (or video's) name when it has none. Empty when
/// there is nothing to say.
String chatMessagePreview(ChatMessage m) {
  if (m.isDeleted) return 'Deleted message';
  final text = htmlToPlainText(m.bodyHtml).trim();
  if (text.isNotEmpty) return text;
  return m.attachmentNames.firstOrNull ??
      m.files.firstOrNull?.name ??
      videoTitleIn(m.bodyHtml) ??
      '';
}

final _videoTitle = RegExp(r'<video\b[^>]*\btitle="([^"]*)"');

/// The name of the first `<video>` a datasource wrote into [html]: a video
/// is not in `attachmentNames`, so a message that is only a video would
/// otherwise preview as nothing.
String? videoTitleIn(String html) {
  final title = _videoTitle
      .firstMatch(html)
      ?.group(1)
      ?.replaceAll('&quot;', '"')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');
  return title == null || title.isEmpty ? null : title;
}
