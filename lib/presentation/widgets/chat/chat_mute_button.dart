import 'dart:async';

import 'package:flutter/material.dart';

import '../../../injection_container.dart';
import '../../../infrastructure/notifications/chat_notifier.dart';
import '../../../core/theme/app_colors.dart';

/// The bell beside a conversation's name: mutes or unmutes its
/// notifications ([ChatMutes]). A muted one shows a struck-through bell in
/// the accent colour, so it reads as a state, not just a button.
class ChatMuteButton extends StatefulWidget {
  const ChatMuteButton({
    super.key,
    required this.sourceId,
    required this.conversationKey,
    this.size = 15,
    this.compact = false,
  });

  final String sourceId;
  final String conversationKey;
  final double size;
  final bool compact;

  @override
  State<ChatMuteButton> createState() => _ChatMuteButtonState();
}

class _ChatMuteButtonState extends State<ChatMuteButton> {
  late final ChatMutes _mutes = sl<ChatMutes>();

  @override
  void initState() {
    super.initState();
    // The other window may have changed it since this one last looked.
    unawaited(_mutes.reload());
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListenableBuilder(
      listenable: _mutes,
      builder: (context, _) {
        final muted =
            _mutes.isMuted(widget.sourceId, widget.conversationKey);
        return IconButton(
          icon: Icon(
            muted
                ? Icons.notifications_off_outlined
                : Icons.notifications_none_outlined,
            size: widget.size,
            color: muted ? AppColors.accent : c.textMuted,
          ),
          tooltip: muted ? 'Unmute notifications' : 'Mute notifications',
          visualDensity: widget.compact ? VisualDensity.compact : null,
          onPressed: () => unawaited(_mutes.setMuted(
              widget.sourceId, widget.conversationKey, !muted)),
        );
      },
    );
  }
}
