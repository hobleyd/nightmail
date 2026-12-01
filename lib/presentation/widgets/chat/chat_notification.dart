import '../../../infrastructure/notifications/notification_service.dart';
import '../../blocs/chat/chat_notifier.dart';
import 'chat_window_target.dart';

/// What a [ChatNotice] says, and where a tap on it goes (the chat window's
/// target JSON — the same shape the pane's "Open chat window" passes).
({String id, String title, String body, Map<String, Object?> target})
    chatNotificationContent(ChatNotice notice) {
  final source = notice.source;
  final c = notice.conversation;
  // The account's own chat is the default; a Slack workspace is named, since
  // the same person can be in both.
  String withSource(String s) => source.isSlack ? '$s · ${source.label}' : s;
  if (c == null) {
    return (
      id: '${source.id}|*',
      title: withSource('New chat messages'),
      body: '${notice.count} chats have new messages',
      target: ChatWindowTarget(sourceId: source.id).toJson(),
    );
  }
  final name = c.isChannel && c.teamName != null
      ? '${c.teamName} › ${c.title}'
      : c.title;
  final preview = c.lastMessagePreview?.trim() ?? '';
  return (
    id: ChatMutes.keyOf(source.id, c.key),
    title: withSource(name.trim().isEmpty ? 'Chat' : name),
    body: preview.isEmpty ? 'New message' : preview,
    target: ChatWindowTarget(sourceId: source.id, conversation: c).toJson(),
  );
}

Future<void> showChatNotice(
    NotificationService service, ChatNotice notice) async {
  final content = chatNotificationContent(notice);
  await service.showChatNotification(
    id: content.id,
    group: notice.source.id,
    title: content.title,
    body: content.body,
    target: content.target,
  );
}

