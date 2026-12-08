import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/utils/latest_reply.dart';
import '../../../domain/entities/chat.dart';
import '../../../domain/entities/email.dart';
import '../../../domain/repositories/chat_repository.dart';
import '../../../domain/usecases/search_contacts.dart';
import '../../../domain/usecases/share_to_chat.dart';
import '../../../infrastructure/accounts/account.dart';
import '../../../injection_container.dart';
import '../../blocs/chat/chat_conversation_cubit.dart';
import '../adaptive_alert_dialog.dart';
import 'chat_pane_search.dart' show matchChats;
import 'chat_source_picker.dart' show chatSourceIcon;

/// The reading pane's "Share to chat": the newest message of [email] — not
/// the quoted history under it ([latestReplyText]) — in an editable field,
/// sent as one message to each chat, channel or person picked in the "To"
/// field ([ShareToChat]).
///
/// [sources] are the active account's chat systems ([ChatUnreadState]),
/// [initial] the one the Chat pane shows. Picks belong to one system, so
/// switching system clears them.
///
/// Who can be picked follows the Chat pane's own search (`ChatPaneList`):
/// the email's people and the address book, only where
/// [ChatRepository.reachable] says a chat with them can exist, and every
/// listed chat and channel. A person is written to in their one-on-one,
/// started if there is none.
///
/// Returns the labels it went to, or null when cancelled; a recipient that
/// refused stays picked, with why, for another try.
Future<List<String>?> showShareEmailToChatDialog(
  BuildContext context, {
  required Email email,
  required Account account,
  required List<ChatSource> sources,
  ChatSource? initial,
}) =>
    showDialog<List<String>>(
      context: context,
      builder: (_) => _ShareEmailToChatDialog(
        email: email,
        account: account,
        sources: sources,
        initial: initial,
      ),
    );

class _ShareEmailToChatDialog extends StatefulWidget {
  const _ShareEmailToChatDialog({
    required this.email,
    required this.account,
    required this.sources,
    this.initial,
  });

  final Email email;
  final Account account;
  final List<ChatSource> sources;
  final ChatSource? initial;

  @override
  State<_ShareEmailToChatDialog> createState() =>
      _ShareEmailToChatDialogState();
}

class _ShareEmailToChatDialogState extends State<_ShareEmailToChatDialog> {
  static const _debounce = Duration(milliseconds: 200);

  final _repo = sl<ChatRepository>();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  late final _text = TextEditingController(
      text: latestReplyText(widget.email.body, widget.email.bodyType));

  late ChatSource _source = widget.initial ?? widget.sources.first;

  /// Null while it is asked; Slack is always [ChatAccess.full].
  ChatAccess? _access;
  bool _granting = false;

  List<ChatConversation> _all = const [];
  bool _loading = false;

  /// The email's people a chat can exist with, for [_source].
  List<ChatSharePerson> _onEmail = const [];

  /// The address book's answer for [_foundFor], already narrowed to those a
  /// chat can exist with.
  List<ChatSharePerson> _found = const [];
  String _foundFor = '';
  Timer? _timer;

  /// [ChatRepository.reachable]'s answers for [_source], per address.
  final _reachable = <String, bool>{};

  /// Bumped on every system switch, so a late answer for an older system
  /// is dropped.
  int _generation = 0;

  /// Bumped on every keystroke, so a late address-book answer for an older
  /// query is dropped.
  int _searchId = 0;

  final _picked = <ChatShareRecipient>[];
  bool _sending = false;
  List<String> _errors = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    _text.dispose();
    super.dispose();
  }

  bool get _usable =>
      _access == ChatAccess.chatsOnly || _access == ChatAccess.full;

  /// Asks [_source]'s access, then lists its chats and narrows the email's
  /// people to those it can reach.
  Future<void> _open() async {
    final gen = ++_generation;
    final id = _source.id;
    setState(() {
      _access = null;
      _all = const [];
      _onEmail = const [];
      _found = const [];
      _foundFor = '';
      _reachable.clear();
      _picked.clear();
      _errors = const [];
    });
    final access =
        _source.isSlack ? ChatAccess.full : await _repo.access(id);
    if (!mounted || gen != _generation) return;
    setState(() => _access = access);
    if (_usable && !_source.needsReconnect) await _load(gen);
  }

  Future<void> _load(int gen) async {
    final id = _source.id;
    setState(() => _loading = true);
    unawaited(_loadEmailPeople(gen));
    final cached = await _repo.cachedConversations(id);
    if (!mounted || gen != _generation) return;
    if (cached.isNotEmpty) setState(() => _all = cached);
    final listed = await _repo.conversations(id);
    if (!mounted || gen != _generation) return;
    setState(() {
      listed.match(
        (f) => debugPrint('[Chat] share: list unavailable: $f'),
        (l) => _all = l,
      );
      _loading = false;
    });
  }

  Future<void> _loadEmailPeople(int gen) async {
    final own = widget.account.allAddresses;
    final seen = <String>{};
    final people = [
      for (final a in [
        widget.email.from,
        ...widget.email.toRecipients,
        ...widget.email.ccRecipients,
      ])
        if (a.address.trim().isNotEmpty &&
            !own.contains(a.address.trim().toLowerCase()) &&
            seen.add(a.address.trim().toLowerCase()))
          ChatSharePerson(
              email: a.address.trim().toLowerCase(),
              name: (a.name ?? '').trim()),
    ];
    final ok = await _reachableOf(people);
    if (!mounted || gen != _generation) return;
    setState(() => _onEmail = ok);
  }

  /// [people] narrowed to those [_source] can chat with, asking
  /// [ChatRepository.reachable] only about addresses not yet asked.
  Future<List<ChatSharePerson>> _reachableOf(
      List<ChatSharePerson> people) async {
    final id = _source.id;
    final unknown = [
      for (final p in people)
        if (!_reachable.containsKey(p.email)) (email: p.email, name: p.name),
    ];
    if (unknown.isNotEmpty) {
      final ok = await _repo.reachable(id, unknown);
      if (id != _source.id) return const [];
      for (final p in unknown) {
        _reachable[p.email] = ok.contains(p.email);
      }
    }
    return [
      for (final p in people)
        if (_reachable[p.email] ?? false) p,
    ];
  }

  void _onChanged(String text) {
    _timer?.cancel();
    final q = text.trim();
    _searchId++;
    if (q.isEmpty) {
      _found = const [];
      _foundFor = '';
    } else {
      _timer = Timer(_debounce, () => _searchPeople(q));
    }
    setState(() {});
  }

  Future<void> _searchPeople(String q) async {
    final gen = _generation;
    final id = _searchId;
    final own = widget.account.allAddresses;
    try {
      final suggestions = await sl<SearchContacts>().call(
        query: q,
        accountId: widget.account.id,
        accountDomain: widget.account.emailAddress.split('@').lastOrNull,
      );
      final seen = <String>{};
      final people = [
        for (final s in suggestions)
          if (s.address.trim().isNotEmpty &&
              !own.contains(s.address.trim().toLowerCase()) &&
              seen.add(s.address.trim().toLowerCase()))
            ChatSharePerson(
                email: s.address.trim().toLowerCase(),
                name: (s.name ?? '').trim()),
      ];
      final ok = await _reachableOf(people);
      if (!mounted || gen != _generation || id != _searchId) return;
      setState(() {
        _found = ok;
        _foundFor = q;
      });
    } catch (e) {
      debugPrint('[Chat] share: people search failed: $e');
    }
  }

  Future<void> _grant() async {
    setState(() => _granting = true);
    final r = await _repo.requestAccess(_source.id);
    if (!mounted) return;
    setState(() => _granting = false);
    r.match(
      (f) => setState(() => _errors = [ChatConversationCubit.messageOf(f)]),
      (access) {
        setState(() {
          _access = access;
          _errors = const [];
        });
        if (_usable) unawaited(_load(_generation));
      },
    );
  }

  static bool _has(String? text, String q) =>
      text != null && text.toLowerCase().contains(q);

  /// What the list offers for [q]: with nothing typed, the email's people;
  /// otherwise those of them that match, then chats and channels, then the
  /// address book — last, since it lands after a debounce. A person whose
  /// one-on-one is among the chats shown is offered as that chat.
  List<ChatShareRecipient> _rows(String q) {
    // A person and their one-on-one are the same place: once either is
    // picked, the other is not offered, or the message would go twice.
    final pickedKeys = {for (final p in _picked) p.key};
    final pickedPeople = <String>{};
    final inPickedChats = <String>{};
    for (final p in _picked) {
      switch (p) {
        case ChatSharePerson(:final email):
          pickedPeople.add(email);
        case ChatShareConversation(:final conversation)
            when conversation.kind == ChatKind.oneOnOne:
          inPickedChats.addAll([
            for (final m in conversation.members)
              if (m.email != null) m.email!.toLowerCase(),
          ]);
        case ChatShareConversation():
          break;
      }
    }
    bool taken(ChatShareRecipient r) => switch (r) {
          ChatSharePerson(:final email) => pickedPeople.contains(email) ||
              inPickedChats.contains(email),
          ChatShareConversation(:final conversation) =>
            pickedKeys.contains(r.key) ||
                (conversation.kind == ChatKind.oneOnOne &&
                    conversation.members.any((m) =>
                        m.email != null &&
                        pickedPeople.contains(m.email!.toLowerCase()))),
        };
    if (q.isEmpty) {
      return [
        for (final p in _onEmail)
          if (!taken(p)) p,
      ];
    }
    final byActivity = [..._all]..sort((a, b) {
        final at = a.lastActivity, bt = b.lastActivity;
        if (at == null || bt == null) {
          return at == null ? (bt == null ? 0 : 1) : -1;
        }
        return bt.compareTo(at);
      });
    final chats = matchChats(byActivity, q, limit: 30);
    final seen = <String>{
      for (final ch in chats)
        if (ch.kind == ChatKind.oneOnOne)
          for (final m in ch.members)
            if (m.email != null) m.email!.toLowerCase(),
    };
    bool matches(ChatSharePerson p) =>
        (_has(p.name, q) || _has(p.email, q)) && seen.add(p.email);
    return [
      for (final p in _onEmail)
        if (matches(p)) p,
      for (final ch in chats) ChatShareConversation(ch),
      if (_foundFor.isNotEmpty)
        for (final p in _found)
          if (matches(p)) p,
    ].where((r) => !taken(r)).toList();
  }

  void _pick(ChatShareRecipient r) {
    setState(() {
      _picked.add(r);
      _errors = const [];
    });
    _search.clear();
    _onChanged('');
    _searchFocus.requestFocus();
  }

  Future<void> _send() async {
    if (_sending || _picked.isEmpty || _text.text.trim().isEmpty) return;
    setState(() {
      _sending = true;
      _errors = const [];
    });
    final r = await ShareToChat(_repo)(ShareToChatParams(
      accountId: _source.id,
      text: _text.text,
      recipients: List.of(_picked),
    ));
    if (!mounted) return;
    r.match(
      (f) => setState(() {
        _sending = false;
        _errors = [ChatConversationCubit.messageOf(f)];
      }),
      (done) {
        if (done.failed.isEmpty) {
          Navigator.of(context).pop([for (final s in done.sent) s.label]);
          return;
        }
        setState(() {
          _sending = false;
          // Only the ones that refused stay picked, for another try.
          _picked
            ..clear()
            ..addAll(done.failed.keys);
          _errors = [
            if (done.sent.isNotEmpty)
              'Sent to ${done.sent.map((s) => s.label).join(', ')}.',
            for (final e in done.failed.entries)
              '${e.key.label}: ${ChatConversationCubit.messageOf(e.value)}',
          ];
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final q = _search.text.trim().toLowerCase();
    final rows = _usable ? _rows(q) : const <ChatShareRecipient>[];
    final canSend = !_sending &&
        _usable &&
        _picked.isNotEmpty &&
        _text.text.trim().isNotEmpty;
    return AdaptiveAlertDialog(
      title: const Text('Share to chat'),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.sources.length > 1) ...[
                DropdownButtonFormField<String>(
                  initialValue: _source.id,
                  isDense: true,
                  decoration: const InputDecoration(
                      labelText: 'Chat', isDense: true),
                  items: [
                    for (final s in widget.sources)
                      DropdownMenuItem(
                        value: s.id,
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(chatSourceIcon(s.kind), size: 16),
                          const SizedBox(width: 8),
                          Text(s.label, style: const TextStyle(fontSize: 13)),
                        ]),
                      ),
                  ],
                  onChanged: _sending
                      ? null
                      : (id) {
                          final s = widget.sources
                              .where((s) => s.id == id)
                              .firstOrNull;
                          if (s == null || s.id == _source.id) return;
                          _source = s;
                          _search.clear();
                          unawaited(_open());
                        },
                ),
                const SizedBox(height: 10),
              ],
              ..._recipients(context, rows, q),
              const SizedBox(height: 12),
              TextField(
                controller: _text,
                enabled: !_sending,
                minLines: 4,
                maxLines: 12,
                style: const TextStyle(fontSize: 13),
                decoration: const InputDecoration(
                  labelText: 'Message',
                  alignLabelWithHint: true,
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) => setState(() {}),
              ),
              if (_errors.isNotEmpty) ...[
                const SizedBox(height: 10),
                for (final e in _errors)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(e,
                        style:
                            TextStyle(fontSize: 12, color: c.errorBannerText)),
                  ),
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
          onPressed: canSend ? _send : null,
          child: _sending
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(_picked.length > 1 ? 'Send to ${_picked.length}' : 'Send'),
        ),
      ],
    );
  }

  /// The "To" part: what the chosen system lets the user do — wait, grant
  /// access, reconnect — or the picks, the field and the matching rows.
  List<Widget> _recipients(
      BuildContext context, List<ChatShareRecipient> rows, String q) {
    final c = context.colors;
    Widget note(String text) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(text,
              style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
        );
    final access = _access;
    if (access == null) {
      return const [
        SizedBox(
          height: 48,
          child: Center(
            child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2)),
          ),
        ),
      ];
    }
    if (_source.needsReconnect) {
      return [
        note('${_source.label} needs reconnecting — open the Chat pane and '
            'choose Reconnect.'),
      ];
    }
    if (access == ChatAccess.unsupported) {
      return [note('${_source.label} cannot be reached from this account.')];
    }
    if (access == ChatAccess.needsConsent) {
      return [
        note('NightMail needs your permission to use ${_source.label}.'),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton(
            onPressed: _granting ? null : _grant,
            child: Text(_granting ? 'Waiting for permission…' : 'Allow chat'),
          ),
        ),
      ];
    }
    return [
      if (_picked.isNotEmpty) ...[
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final p in _picked)
              InputChip(
                avatar: Icon(_iconOf(p), size: 16),
                label: Text(p.label, style: const TextStyle(fontSize: 12.5)),
                visualDensity: VisualDensity.compact,
                onDeleted: _sending
                    ? null
                    : () => setState(() {
                          _picked.removeWhere((x) => x.key == p.key);
                          _errors = const [];
                        }),
              ),
          ],
        ),
        const SizedBox(height: 8),
      ],
      TextField(
        controller: _search,
        focusNode: _searchFocus,
        autofocus: true,
        enabled: !_sending,
        decoration: const InputDecoration(
          labelText: 'To',
          hintText: 'Find a person, chat or channel',
          prefixIcon: Icon(Icons.search, size: 18),
          isDense: true,
        ),
        onChanged: _onChanged,
        onSubmitted: (_) {
          if (rows.isNotEmpty) _pick(rows.first);
        },
      ),
      const SizedBox(height: 4),
      if (q.isEmpty && rows.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 4, left: 4),
          child: Text('On this email',
              style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: c.textMuted)),
        ),
      SizedBox(
        height: (MediaQuery.sizeOf(context).height * 0.25).clamp(96, 180),
        child: rows.isEmpty
            ? Center(
                child: _loading && q.isNotEmpty
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(
                        q.isEmpty
                            ? 'Type a name to find someone to send to.'
                            : 'No one matches.',
                        style: TextStyle(fontSize: 12, color: c.textMuted)),
              )
            : ListView.builder(
                itemCount: rows.length,
                itemBuilder: (_, i) {
                  final r = rows[i];
                  final sub = switch (r) {
                    ChatSharePerson(:final email) when r.label != email =>
                      email,
                    _ => null,
                  };
                  return ListTile(
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    leading: Icon(_iconOf(r), size: 16),
                    title: Text(r.label,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13)),
                    subtitle: sub == null
                        ? null
                        : Text(sub,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11.5, color: c.textTertiary)),
                    onTap: _sending ? null : () => _pick(r),
                  );
                },
              ),
      ),
    ];
  }

  static IconData _iconOf(ChatShareRecipient r) => switch (r) {
        ChatSharePerson() => Icons.person_add_alt_outlined,
        ChatShareConversation(:final conversation) =>
          switch (conversation.kind) {
            ChatKind.oneOnOne => Icons.person_outline,
            ChatKind.group => Icons.people_outline,
            ChatKind.meeting => Icons.event_outlined,
            ChatKind.channel => Icons.tag,
            ChatKind.space => Icons.workspaces_outline,
          },
      };
}
