import 'package:flutter/material.dart';

import '../../../core/theme/app_colors.dart';
import '../../../domain/entities/chat.dart';
import '../../../infrastructure/accounts/account_manager.dart';
import '../../../injection_container.dart';
import '../adaptive_alert_dialog.dart';
import '../recipient_input_field.dart';

typedef ChatMembersLoad =
    Future<({ChatRoster? roster, String? error})> Function();
typedef ChatMemberConsentCheck = Future<ChatMemberConsent> Function();
typedef ChatMemberConsentRequest = Future<String?> Function();
typedef ChatMemberAdd =
    Future<({ChatMembership? added, String? error})> Function(
      String email, {
      bool shareHistory,
    });
typedef ChatMemberRemove = Future<String?> Function(ChatMembership membership);

/// How the members dialog ended: nothing changed, people were added or
/// removed, or the user left the conversation (which the caller then closes).
enum ChatMembersOutcome { unchanged, changed, left }

/// Who is in [conversation], with a Remove beside each person who can be
/// taken out and a field to add people by address (the compose typeahead).
/// [load], [add] and [remove] answer with why not when they fail, shown in
/// the dialog, which stays open. Where a change still needs a permission
/// ([consent] — Microsoft 365, Google), it is explained and asked for
/// ([grant]) before the change goes. Beside the user's own row is Leave
/// ([leave]), which closes the dialog once they are out.
Future<ChatMembersOutcome> showChatMembersDialog(
  BuildContext context, {
  required ChatConversation conversation,
  required ChatMembersLoad load,
  required ChatMemberAdd add,
  required ChatMemberRemove remove,
  required ChatMemberRemove leave,
  required ChatMemberConsentCheck consent,
  required ChatMemberConsentRequest grant,
  bool historyChoice = false,
}) async =>
    await showDialog<ChatMembersOutcome>(
      context: context,
      builder: (_) => ChatMembersDialog(
        conversation: conversation,
        load: load,
        add: add,
        remove: remove,
        leave: leave,
        consent: consent,
        grant: grant,
        historyChoice: historyChoice,
      ),
    ) ??
    ChatMembersOutcome.unchanged;

class ChatMembersDialog extends StatefulWidget {
  const ChatMembersDialog({
    super.key,
    required this.conversation,
    required this.load,
    required this.add,
    required this.remove,
    required this.leave,
    required this.consent,
    required this.grant,
    this.historyChoice = false,
    this.useTypeahead = true,
  });

  final ChatConversation conversation;
  final ChatMembersLoad load;
  final ChatMemberAdd add;
  final ChatMemberRemove remove;

  /// Takes the user — their own membership — out; null when they are.
  final ChatMemberRemove leave;
  final ChatMemberConsentCheck consent;
  final ChatMemberConsentRequest grant;

  /// Offers "Show them the earlier messages" beside Add (a Microsoft 365
  /// group chat, where a new member otherwise sees only what comes after).
  final bool historyChoice;

  /// False in tests: a plain field instead of [RecipientInputField], which
  /// reaches for the service locator.
  final bool useTypeahead;

  @override
  State<ChatMembersDialog> createState() => _ChatMembersDialogState();
}

class _ChatMembersDialogState extends State<ChatMembersDialog> {
  List<ChatMembership>? _members;
  String? _error;
  bool _busy = false;
  bool _changed = false;
  List<String> _picked = const [];
  final _plain = TextEditingController();
  final _field = GlobalKey<RecipientInputFieldState>();

  String? _accountId;
  String? _domain;

  /// What still needs a permission; null until asked.
  ChatMemberConsent? _consent;

  /// A standard channel's members are its team's, as the roster says.
  bool _team = false;

  /// Whether people added now see the earlier messages. Off, as Teams
  /// starts it.
  bool _shareHistory = false;

  @override
  void initState() {
    super.initState();
    // Suggestions come from the active email account's contacts, as in
    // compose — also for a Slack channel, whose people are found by address.
    if (widget.useTypeahead) {
      final account = sl<AccountManager>().activeAccount;
      _accountId = account?.id;
      _domain = account?.emailAddress.split('@').lastOrNull;
    }
    _start();
  }

  Future<void> _start() async {
    final consent = await widget.consent();
    if (!mounted) return;
    setState(() => _consent = consent);
    // A roster that needs the permission waits for it (Microsoft 365
    // channels); asking for it is the user's choice, from the button.
    if (!consent.list) await _reload();
  }

  bool get _channel => widget.conversation.isChannel;

  /// Explains the permission and asks for it in the browser. True once
  /// granted; otherwise why not is shown.
  Future<bool> _ensure(bool needed) async {
    final consent = _consent;
    if (!needed || consent == null) return true;
    final what = _channel ? 'channels' : 'chats';
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AdaptiveAlertDialog(
        title: const Text('Allow NightMail to change members?'),
        content: Text(consent.needsAdmin
            ? 'Microsoft will ask, in your browser, to let NightMail add and '
                'remove people in Teams $what. Your organisation\'s '
                'administrator may have to approve this permission; if they '
                'have not, Microsoft will say so and nothing changes.'
            : 'Google will ask, in your browser, to let NightMail add and '
                'remove people in Google Chat spaces and group chats. You are '
                'asked once.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return false;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.grant();
    if (!mounted) return false;
    final after = error == null ? await widget.consent() : consent;
    if (!mounted) return false;
    setState(() {
      _busy = false;
      _error = error;
      _consent = after;
    });
    if (error == null && _members == null) await _reload();
    return error == null;
  }

  @override
  void dispose() {
    _plain.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    final r = await widget.load();
    if (!mounted) return;
    setState(() {
      _members = r.roster?.members ?? _members;
      _team = r.roster?.teamWide ?? _team;
      _error = r.error;
    });
  }

  List<String> get _toAdd => widget.useTypeahead
      ? _picked
      : [
          for (final a in _plain.text.split(RegExp(r'[,;\s]+')))
            if (a.trim().isNotEmpty) a.trim(),
        ];

  Future<void> _add() async {
    // An address typed but not yet a chip counts: Add commits it first.
    _field.currentState?.flush();
    final addresses = _toAdd;
    if (_busy || addresses.isEmpty) return;
    if (!await _ensure(_consent?.add ?? false) || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final failed = <String>[];
    String? why;
    for (final address in addresses) {
      final r = await widget.add(address,
          shareHistory: widget.historyChoice && _shareHistory);
      if (!mounted) return;
      if (r.added != null) {
        _changed = true;
      } else {
        failed.add(address);
        why ??= r.error;
      }
    }
    // Re-read, so the list shows the server's names and roles.
    if (_changed) await _reload();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _picked = failed;
      if (!widget.useTypeahead) _plain.text = failed.join(', ');
      _error = why;
    });
  }

  Future<void> _remove(ChatMembership m) async {
    if (_busy) return;
    final name = m.member.displayName;
    final where = _team
        ? 'the ${widget.conversation.teamName ?? 'team'} team and every '
              'channel in it'
        : widget.conversation.title;
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AdaptiveAlertDialog(
        title: Text('Remove $name?'),
        content: Text('$name will be taken out of $where.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    if (!await _ensure(_consent?.remove ?? false) || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.remove(m);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
      if (error == null) {
        _changed = true;
        _members = [...?_members]..remove(m);
      }
    });
  }

  /// Leaves the conversation after confirming; the dialog closes once out.
  Future<void> _leave(ChatMembership you) async {
    if (_busy) return;
    final conversation = widget.conversation;
    final team = conversation.teamName ?? 'team';
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AdaptiveAlertDialog(
        title: Text(_team
            ? 'Leave the $team team?'
            : 'Leave ${conversation.title}?'),
        content: Text(_team
            ? 'A channel\'s members are its team\'s: you will leave every '
                'channel in $team. Someone in the team will have to add you '
                'back.'
            : 'It will no longer be listed here, and someone in it will '
                'have to add you back.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    if (!await _ensure(_consent?.remove ?? false) || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.leave(you);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop(ChatMembersOutcome.left);
      return;
    }
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  ChatMembersOutcome get _outcome =>
      _changed ? ChatMembersOutcome.changed : ChatMembersOutcome.unchanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final members = _members;
    final consent = _consent;
    final title = _team
        ? 'Members of ${widget.conversation.teamName ?? widget.conversation.title}'
        : 'Members of ${widget.conversation.title}';
    return AdaptiveAlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_team)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  'A channel\'s members are its team\'s: whoever is added '
                  'here joins every channel in the team.',
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: widget.useTypeahead
                      ? RecipientInputField(
                          key: _field,
                          label: 'Add',
                          labelWidth: 36,
                          recipients: _picked,
                          onChanged: (r) => setState(() => _picked = r),
                          accountId: _accountId,
                          accountDomain: _domain,
                          hintText: 'Name or email address',
                          readOnly: _busy,
                        )
                      : TextField(
                          key: const ValueKey('chat-members-add-field'),
                          controller: _plain,
                          enabled: !_busy,
                          decoration: const InputDecoration(
                            hintText: 'Name or email address',
                          ),
                          onChanged: (_) => setState(() {}),
                          onSubmitted: (_) => _add(),
                        ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  // With the typeahead, text not yet a chip may be waiting.
                  onPressed: _busy ||
                          consent == null ||
                          (consent.list && members == null) ||
                          (!widget.useTypeahead && _toAdd.isEmpty)
                      ? null
                      : _add,
                  child: const Text('Add'),
                ),
              ],
            ),
            if (widget.historyChoice)
              CheckboxListTile(
                key: const ValueKey('chat-members-share-history'),
                value: _shareHistory,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _shareHistory = v ?? false),
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  'Show them the chat history',
                  style: TextStyle(fontSize: 13, color: c.textPrimary),
                ),
                subtitle: Text(
                  'Otherwise they see only messages sent after they join.',
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: TextStyle(fontSize: 12, color: c.errorBannerText),
              ),
            ],
            const SizedBox(height: 12),
            Divider(height: 1, color: c.separator),
            // Shrinks with a short window rather than overflowing it.
            Flexible(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 320),
                child: members == null && (consent?.list ?? false)
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'Seeing and changing who is in a Teams channel '
                              'needs a permission your organisation\'s '
                              'administrator may have to approve.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  fontSize: 12, color: c.textTertiary),
                            ),
                            const SizedBox(height: 10),
                            FilledButton(
                              onPressed: _busy ? null : () => _ensure(true),
                              child: const Text('Grant access'),
                            ),
                          ],
                        ),
                      )
                    : members == null
                    ? Padding(
                        padding: const EdgeInsets.all(16),
                        child: Center(
                          child: _error == null
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const SizedBox.shrink(),
                        ),
                      )
                    : ListView(
                        shrinkWrap: true,
                        children: [for (final m in members) _row(c, m)],
                      ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(_outcome),
          child: const Text('Done'),
        ),
      ],
    );
  }

  Widget _row(AppColors c, ChatMembership m) {
    final note = [if (m.isYou) 'you', if (m.isOwner) 'owner'].join(', ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  note.isEmpty
                      ? m.member.displayName
                      : '${m.member.displayName} ($note)',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: c.textPrimary),
                ),
                if (m.member.email case final email?
                    when email != m.member.displayName.toLowerCase())
                  Text(
                    email,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
              ],
            ),
          ),
          if (m.isYou)
            TextButton.icon(
              key: const ValueKey('chat-members-leave'),
              icon: Icon(Icons.logout, size: 16, color: c.textMuted),
              label: Text(_team ? 'Leave team' : 'Leave'),
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: _busy ? null : () => _leave(m),
            )
          else if (!m.isOwner)
            IconButton(
              icon: Icon(
                Icons.person_remove_outlined,
                size: 16,
                color: c.textMuted,
              ),
              tooltip: 'Remove ${m.member.displayName}',
              visualDensity: VisualDensity.compact,
              onPressed: _busy ? null : () => _remove(m),
            ),
        ],
      ),
    );
  }
}
