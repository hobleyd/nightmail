import 'package:flutter/material.dart';

import '../../../core/theme/app_colors.dart';
import '../../../domain/entities/chat.dart';
import '../../../domain/usecases/forward_chat_message.dart';
import '../adaptive_alert_dialog.dart';
import 'chat_pane_search.dart' show matchChats;

/// Picks one of the account's chats or channels to forward [message] to,
/// with an optional note above it, and sends it through [forward]. Shows
/// what will go — the words, then each picture and file — and names what
/// cannot. On success the dialog says where it went (the message lands
/// somewhere the user is not looking) and what stayed behind; a refusal is
/// shown under the list, with the dialog left open to try again.
///
/// [targets] answers the cache on disk with `cached: true`, then the
/// server's list; the second replaces the first when it lands.
Future<void> showChatForwardDialog(
  BuildContext context, {
  required ChatMessage message,
  required Future<List<ChatConversation>> Function({bool cached}) targets,
  required Future<({ChatForwardResult? result, String? error})> Function(
          ChatMessage m, ChatConversation target, {String note})
      forward,
}) =>
    showDialog<void>(
      context: context,
      builder: (_) => _ChatForwardDialog(
          message: message, targets: targets, forward: forward),
    );

class _ChatForwardDialog extends StatefulWidget {
  const _ChatForwardDialog({
    required this.message,
    required this.targets,
    required this.forward,
  });

  final ChatMessage message;
  final Future<List<ChatConversation>> Function({bool cached}) targets;
  final Future<({ChatForwardResult? result, String? error})> Function(
      ChatMessage m, ChatConversation target, {String note}) forward;

  @override
  State<_ChatForwardDialog> createState() => _ChatForwardDialogState();
}

class _ChatForwardDialogState extends State<_ChatForwardDialog> {
  final _search = TextEditingController();
  final _note = TextEditingController();
  late final ChatForwardPlan _plan = ChatForwardPlan.of(widget.message);

  List<ChatConversation> _all = const [];
  bool _loading = true;
  ChatConversation? _target;
  bool _sending = false;
  String? _error;
  ChatForwardResult? _done;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cached = await widget.targets(cached: true);
    if (!mounted) return;
    if (cached.isNotEmpty) setState(() => _all = cached);
    final fresh = await widget.targets();
    if (!mounted) return;
    setState(() {
      if (fresh.isNotEmpty) _all = fresh;
      _loading = false;
    });
  }

  @override
  void dispose() {
    _search.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final target = _target;
    if (target == null || _sending) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    final r = await widget.forward(widget.message, target, note: _note.text);
    if (!mounted) return;
    setState(() {
      _sending = false;
      _error = r.error;
      _done = r.result;
    });
  }

  String _label(ChatConversation ch) {
    final title = ch.title.trim().isEmpty ? 'Untitled chat' : ch.title.trim();
    return ch.isChannel && ch.teamName != null
        ? '${ch.teamName} › $title'
        : title;
  }

  @override
  Widget build(BuildContext context) {
    final done = _done;
    if (done != null) return _confirmation(context, done);
    final c = context.colors;
    final q = _search.text.trim().toLowerCase();
    final shown = (q.isEmpty ? _all : matchChats(_all, q)).take(60).toList();
    final m = widget.message;
    final who = m.senderName.trim().isEmpty ? 'Unknown' : m.senderName.trim();
    return AdaptiveAlertDialog(
      title: const Text('Forward message'),
      // Scrolls as a whole in a short window (a phone on its side, a small
      // chat window) rather than overflowing.
      content: SingleChildScrollView(
        child: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // What will go.
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.selectionBg,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(who,
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary)),
                  if (_plan.text.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(_plan.text,
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, color: c.textBody)),
                  ],
                  for (final name in _plan.attachments)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Row(children: [
                        Icon(Icons.attach_file,
                            size: 13, color: c.textTertiary),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(name,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: c.textSecondary)),
                        ),
                      ]),
                    ),
                  if (_plan.left.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text('Not forwarded: ${_plan.left.join(', ')}',
                        style: TextStyle(
                            fontSize: 11.5,
                            fontStyle: FontStyle.italic,
                            color: c.textMuted)),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _search,
              autofocus: true,
              enabled: !_sending,
              decoration: const InputDecoration(
                labelText: 'To',
                hintText: 'Search chats and channels',
                prefixIcon: Icon(Icons.search, size: 18),
                isDense: true,
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                if (shown.isNotEmpty) setState(() => _target = shown.first);
              },
            ),
            const SizedBox(height: 6),
            SizedBox(
              height:
                  (MediaQuery.sizeOf(context).height * 0.3).clamp(120, 220),
              child: shown.isEmpty
                  ? Center(
                      child: _loading
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child:
                                  CircularProgressIndicator(strokeWidth: 2))
                          : Text(
                              q.isEmpty
                                  ? 'No chats to forward to.'
                                  : 'No chat or channel matches.',
                              style: TextStyle(
                                  fontSize: 12, color: c.textMuted)),
                    )
                  : ListView.builder(
                      itemCount: shown.length,
                      itemBuilder: (_, i) {
                        final ch = shown[i];
                        final picked = _target?.key == ch.key;
                        return ListTile(
                          dense: true,
                          visualDensity: VisualDensity.compact,
                          selected: picked,
                          selectedTileColor: c.selectionBg,
                          leading: Icon(
                              switch (ch.kind) {
                                ChatKind.oneOnOne => Icons.person_outline,
                                ChatKind.group => Icons.people_outline,
                                ChatKind.meeting => Icons.event_outlined,
                                ChatKind.channel => Icons.tag,
                                ChatKind.space => Icons.workspaces_outline,
                              },
                              size: 16),
                          title: Text(_label(ch),
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13)),
                          trailing: picked
                              ? const Icon(Icons.check_rounded,
                                  size: 16, color: AppColors.accent)
                              : null,
                          onTap: _sending
                              ? null
                              : () => setState(() => _target = ch),
                        );
                      },
                    ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _note,
              enabled: !_sending,
              minLines: 1,
              maxLines: 4,
              decoration: const InputDecoration(
                labelText: 'Add a message (optional)',
                isDense: true,
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!,
                  style: TextStyle(fontSize: 12, color: c.errorBannerText)),
            ],
          ],
        ),
      ),
      ),
      actions: [
        TextButton(
          onPressed: _sending ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed:
              _sending || _target == null || _plan.isEmpty ? null : _send,
          child: _sending
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(_target == null
                  ? 'Forward'
                  : 'Forward to ${_label(_target!)}'),
        ),
      ],
    );
  }

  Widget _confirmation(BuildContext context, ChatForwardResult done) {
    final c = context.colors;
    final to = _target == null ? 'the chat' : _label(_target!);
    return AdaptiveAlertDialog(
      title: const Row(children: [
        Icon(Icons.check_circle_rounded, size: 20, color: AppColors.accent),
        SizedBox(width: 8),
        Text('Forwarded'),
      ]),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Sent to $to.'),
            if (done.notSent.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text('Not forwarded: ${done.notSent.join(', ')}',
                  style: TextStyle(fontSize: 12, color: c.textSecondary)),
            ],
          ],
        ),
      ),
      actions: [
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Done'),
        ),
      ],
    );
  }
}
