import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../core/theme/app_colors.dart';
import '../../../domain/entities/chat.dart';

/// A conversation's or message's time: the hour today, the weekday this
/// week, otherwise the date.
String chatWhen(DateTime? at) {
  if (at == null) return '';
  final now = DateTime.now();
  if (at.year == now.year && at.month == now.month && at.day == now.day) {
    return DateFormat.jm().format(at);
  }
  if (now.difference(at).inDays < 7) return DateFormat.E().format(at);
  return DateFormat(at.year == now.year ? 'd MMM' : 'd/M/yy').format(at);
}

/// A message's time in its header: the hour today; before that the date
/// too ("Yesterday 3:04 PM", "Mon 24 Nov 3:04 PM", "24 Nov 2025 3:04 PM") —
/// a long day's messages, or a thread opened beside the list, can sit far
/// from the day separator above them.
String chatMessageWhen(DateTime at, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  final day = DateTime(at.year, at.month, at.day);
  final time = DateFormat.jm().format(at);
  if (day == today) return time;
  if (day == today.subtract(const Duration(days: 1))) return 'Yesterday $time';
  final date = DateFormat(at.year == n.year ? 'EEE d MMM' : 'd MMM y')
      .format(at);
  return '$date $time';
}

/// One chat or channel in a list: kind icon, title (bold with a dot while
/// unread), time, and the newest message's preview. The chat window's list
/// and the Chat pane's unread list.
class ChatConversationRow extends StatelessWidget {
  const ChatConversationRow({
    super.key,
    required this.conversation,
    required this.selected,
    required this.onTap,
    this.indent = false,
  });

  final ChatConversation conversation;
  final bool selected;
  final bool indent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final icon = switch (conversation.kind) {
      ChatKind.oneOnOne => Icons.person_outline,
      ChatKind.group => Icons.people_outline,
      ChatKind.meeting => Icons.event_outlined,
      ChatKind.channel => Icons.tag,
      ChatKind.space => Icons.workspaces_outline,
    };
    final unread = conversation.unread && !selected;
    return Material(
      color: selected ? c.selectionBg : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.fromLTRB(indent ? 30 : 12, 7, 12, 7),
          child: Row(
            children: [
              Icon(icon, size: 16, color: c.textTertiary),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            conversation.title,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              // Bold is "unread", as in the mail list.
                              fontWeight: unread
                                  ? FontWeight.w700
                                  : FontWeight.w400,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        if (unread) ...[
                          Container(
                            width: 7,
                            height: 7,
                            decoration: const BoxDecoration(
                              color: AppColors.accent,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Text(chatWhen(conversation.lastActivity),
                            style: TextStyle(
                                fontSize: 11,
                                color: unread ? c.textPrimary : c.textMuted,
                                fontWeight: unread
                                    ? FontWeight.w600
                                    : FontWeight.w400)),
                      ],
                    ),
                    if ((conversation.lastMessagePreview ?? '').isNotEmpty)
                      Text(
                        // One line: a message's line breaks run on, and
                        // what does not fit ends in an ellipsis.
                        conversation.lastMessagePreview!
                            .replaceAll(RegExp(r'\s+'), ' ')
                            .trim(),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
