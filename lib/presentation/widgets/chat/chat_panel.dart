import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../core/platform/touch_metrics.dart';
import '../../../core/settings/app_settings.dart';
import '../../../core/platform/window_utils.dart';
import '../../../core/theme/app_colors.dart';
import '../../../domain/entities/chat.dart';
import '../../../domain/entities/email.dart';
import '../../../domain/repositories/chat_repository.dart';
import '../../../infrastructure/accounts/account.dart';
import '../../../injection_container.dart';
import '../../blocs/account/account_cubit.dart';
import '../../blocs/chat/chat_conversation_cubit.dart';
import '../../blocs/chat/chat_unread_cubit.dart';
import '../../blocs/email_detail/email_detail_bloc.dart';
import '../../blocs/email_detail/email_detail_state.dart';
import 'chat_conversation_view.dart';
import 'chat_mute_button.dart';
import 'chat_pane_search.dart';
import 'chat_members_dialog.dart';
import 'chat_rename_dialog.dart';
import 'chat_source_picker.dart';
import 'chat_window_target.dart';
import '../marquee_text.dart';
import '../../../core/platform/platform.dart';

/// The Chat pane beside the reading pane: a one-on-one with the selected
/// email's sender, or — found in the pane's search — with anyone else on it
/// who is in the account's organisation or already has a one-on-one with
/// the account. Other outsiders are left out: whether Teams or Google Chat would let a chat
/// be started with them can't be known without trying
/// ([ChatRepository.reachable]).
///
/// Follows the selection: a new email points the pane at its sender, unless
/// the person already chosen is on that email too. Never creates a chat by
/// being opened; see [ChatPerson].
///
/// Chats on the system picked in the pane's header
/// ([ChatUnreadState.chosen]): the account's own chat, or a Slack workspace —
/// where the people on offer are the ones Slack finds by address.
///
/// Laid out top to bottom: the system (a dropdown when there is more than
/// one, [ChatSourcePicker]); its unread chats and channels, newest first, in
/// the top 30% ([ChatUnreadState.unreadChats]), with a field at its foot that
/// finds anyone on the email or in the address book, or any chat or channel
/// ([ChatPaneList]) — a chat clicked stays open across emails, a person not
/// on the email until another email is selected; then the conversation's
/// name ([MarqueeText]) and Rename; and the conversation.
/// The Chat pane's list: the unread chats, newest first; below them those
/// read in the last `ChatUnreadCubit.readLinger` (a follow-up is a click
/// away) and the one the pane shows ([shown]), also newest first.
@visibleForTesting
List<ChatConversation> chatPaneRows({
  required List<ChatConversation> unread,
  required List<ChatConversation> recentlyRead,
  ChatConversation? shown,
}) {
  int newestFirst(ChatConversation a, ChatConversation b) {
    final at = a.lastActivity, bt = b.lastActivity;
    if (at == null || bt == null) return at == null ? (bt == null ? 0 : 1) : -1;
    return bt.compareTo(at);
  }

  final top = [...unread]..sort(newestFirst);
  final read = <ChatConversation>[];
  bool listed(ChatConversation c) =>
      top.any((u) => u.key == c.key) || read.any((r) => r.key == c.key);
  for (final r in recentlyRead) {
    if (!listed(r)) read.add(r);
  }
  if (shown != null && !listed(shown)) read.add(shown);
  read.sort(newestFirst);
  return [...top, ...read];
}

class ChatPanel extends StatelessWidget {
  const ChatPanel({
    super.key,
    required this.onClose,
    this.useBackNavigation = false,
  });

  final VoidCallback onClose;
  final bool useBackNavigation;

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) => sl<ChatConversationCubit>(),
      child: _ChatPanelBody(
        onClose: onClose,
        useBackNavigation: useBackNavigation,
      ),
    );
  }
}

class _ChatPanelBody extends StatefulWidget {
  const _ChatPanelBody({
    required this.onClose,
    required this.useBackNavigation,
  });

  final VoidCallback onClose;
  final bool useBackNavigation;

  @override
  State<_ChatPanelBody> createState() => _ChatPanelBodyState();
}

class _ChatPanelBodyState extends State<_ChatPanelBody> {
  String? _accountId;
  ChatAccess? _access;
  String? _consentError;

  /// The person on the email picked in the search, kept across emails while
  /// they are on them.
  String? _chosen;

  /// A chat picked from the list or search, or a person not on the email
  /// found in the search, and the email it was picked on: a new email lets
  /// the person go (a chat is [_held]).
  ChatConversation? _chat;
  ChatPerson? _picked;
  String? _chatEmailId;

  /// The pick just made was found in the search: its composer takes the
  /// focus when it opens ([ChatConversationCubit.composerFocus]).
  bool _focusPick = false;

  /// The phone shell on a touch screen — not a narrow desktop window, which
  /// has a hardware keyboard and no on-screen one to make room for. Nothing
  /// opened here takes the caret (the keyboard it raises would cover what
  /// was just opened); the box waits for a tap.
  bool get _phone => widget.useBackNavigation && isTouchPlatform;

  /// The unread list's share of the pane under the header, dragged at the
  /// divider; [AppSettings.loadChatPaneSplit] across launches, and held here
  /// so a pane reopened this session needs no read.
  static double? _savedSplit;
  double _split = _savedSplit ?? AppSettings.defaultChatPaneSplit;

  /// What the pane had open when it was last closed — switching to
  /// Meetings and back disposes it — so it reopens on the same chat or
  /// channel. [build]'s usual rules then apply: a different chat system, or
  /// (unless it came from the unread list) a different email, lets it go.
  static ({
    ChatConversation? chat,
    ChatPerson? picked,
    bool held,
    String? emailId,
    String? sourceId,
    String? chosen,
  })? _lastOpen;

  late final ChatUnreadCubit _unreadCubit = context.read<ChatUnreadCubit>();

  /// A notification tap's request arrived: rebuild, which takes it.
  void _onOpenRequest() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _unreadCubit.openRequest.addListener(_onOpenRequest);
    if (_lastOpen case final last?) {
      _chat = last.chat;
      _picked = last.picked;
      _held = last.held;
      _chatEmailId = last.emailId;
      _chatSourceId = last.sourceId;
      _chosen = last.chosen;
    }
    if (_savedSplit == null && sl.isRegistered<AppSettings>()) {
      sl<AppSettings>().loadChatPaneSplit().then((v) {
        _savedSplit ??= v;
        if (mounted) setState(() => _split = _savedSplit!);
      });
    }
  }

  @override
  void dispose() {
    _unreadCubit.openRequest.removeListener(_onOpenRequest);
    _lastOpen = (
      chat: _chat,
      picked: _picked,
      held: _held,
      emailId: _chatEmailId,
      sourceId: _chatSourceId,
      chosen: _chosen,
    );
    super.dispose();
  }

  void _saveSplit() {
    _savedSplit = _split;
    if (sl.isRegistered<AppSettings>()) {
      unawaited(sl<AppSettings>().saveChatPaneSplit(_split));
    }
  }

  /// [_chat] came from the unread list: it stays open across emails until
  /// something else is picked or the system changes.
  bool _held = false;

  /// What the conversation cubit was last pointed at: `account|address`.
  String? _openedKey;

  /// Which of the current email's people can be chatted with, for
  /// `account|email` [_colleaguesKey]; null while that is being looked up.
  Set<String>? _colleagues;
  String? _colleaguesKey;

  void _checkColleagues(String accountId, String key, List<ChatPerson> all) {
    _colleaguesKey = key;
    _colleagues = null;
    unawaited(sl<ChatRepository>()
        .reachable(accountId, [
          for (final p in all) (email: p.email, name: p.name),
        ])
        .then((found) {
      if (mounted && _colleaguesKey == key) {
        setState(() => _colleagues = found);
      }
    }));
  }

  static bool get _isDesktop =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  /// Everyone on [email] but the account itself: the sender first, then To
  /// and Cc, each address once.
  static List<ChatPerson> candidatesFor(Email? email, Account account) {
    if (email == null) return const [];
    final own = account.allAddresses;
    final seen = <String>{};
    return [
      for (final a in [
        email.from,
        ...email.toRecipients,
        ...email.ccRecipients,
      ])
        if (a.address.trim().isNotEmpty &&
            !own.contains(a.address.trim().toLowerCase()) &&
            seen.add(a.address.trim().toLowerCase()))
          ChatPerson(
            email: a.address.trim().toLowerCase(),
            name: (a.name ?? '').trim(),
          ),
    ];
  }

  /// The chat window, on this pane's system and — when one is open — its
  /// conversation (a person with no chat yet opens just the system).
  void _openWindow() {
    final state = context.read<ChatConversationCubit>().state;
    final sourceId = state.accountId ?? _accountId;
    if (sourceId == null) {
      unawaited(showOrCreateSubWindow(ChatWindowTarget.windowType));
      return;
    }
    unawaited(openChatWindow(ChatWindowTarget(
        sourceId: sourceId, conversation: state.conversation)));
  }

  /// Renames the open conversation; the bar's name follows.
  Future<void> _rename() async {
    final cubit = context.read<ChatConversationCubit>();
    final conversation = cubit.state.conversation;
    if (conversation == null) return;
    final renamed = await showChatRenameDialog(context,
        conversation: conversation, rename: cubit.rename);
    final now = cubit.state.conversation;
    if (!renamed || !mounted || now == null) return;
    if (_chat?.key == now.key) setState(() => _chat = now);
  }

  /// Who is in the open conversation, to add or remove people.
  Future<void> _members() async {
    final cubit = context.read<ChatConversationCubit>();
    final conversation = cubit.state.conversation;
    if (conversation == null) return;
    final unread = context.read<ChatUnreadCubit>();
    final outcome = await showChatMembersDialog(context,
        conversation: conversation,
        load: () => cubit.loadMembers(conversation),
        add: (recipient, {shareHistory = false}) => cubit.addMember(
            conversation, recipient,
            shareHistory: shareHistory),
        remove: (membership) => cubit.removeMember(conversation, membership),
        leave: (you) => cubit.leave(conversation, you),
        consent: () => cubit.memberConsent(conversation),
        grant: () => cubit.requestMemberConsent(conversation),
        historyChoice: cubit.canChooseMemberHistory(conversation));
    if (outcome == ChatMembersOutcome.left) {
      // Let go of it, and the unread list drops it on its re-read.
      if (mounted && _chat?.key == conversation.key) {
        setState(() {
          _chat = null;
          _held = false;
        });
      }
      unawaited(unread.refresh());
      return;
    }
    // A group chat's members name an untitled one; the bar follows.
    if (outcome != ChatMembersOutcome.changed || conversation.isChannel) {
      return;
    }
    final fresh = await cubit.refreshConversation(conversation);
    if (fresh != null && mounted && _chat?.key == fresh.key) {
      setState(() => _chat = fresh);
    }
  }

  Future<void> _sync(
      String accountId, ChatPerson? person, ChatConversation? chat) async {
    final cubit = context.read<ChatConversationCubit>();
    if (accountId != _accountId) {
      _accountId = accountId;
      _access = null;
      _openedKey = null;
      final access = await cubit.checkAccess(accountId);
      if (!mounted || _accountId != accountId) return;
      setState(() => _access = access);
    }
    final access = _access;
    if (access == null ||
        access == ChatAccess.unsupported ||
        access == ChatAccess.needsConsent) {
      return;
    }
    final key = chat != null
        ? '$accountId|chat:${chat.key}'
        : person == null
            ? null
            : '$accountId|${person.email}';
    final focus = _focusPick && key != null;
    _focusPick = false;
    if (key == _openedKey) {
      if (focus) cubit.focusComposer();
      return;
    }
    _openedKey = key;
    if (chat != null) {
      unawaited(cubit.open(accountId, chat));
    } else if (person == null) {
      cubit.clear();
    } else {
      unawaited(cubit.openPerson(accountId, person));
    }
    // After the open, which lowers it.
    if (focus) cubit.focusComposer();
  }

  /// The chat system [_chat] or [_picked] was picked on.
  String? _chatSourceId;

  Future<void> _grant() async {
    final accountId = _accountId;
    if (accountId == null) return;
    final unread = context.read<ChatUnreadCubit>();
    setState(() => _consentError = null);
    final access = await context
        .read<ChatConversationCubit>()
        .requestAccess(accountId);
    if (!mounted) return;
    if (access == null) {
      setState(() => _consentError =
          context.read<ChatConversationCubit>().state.error ??
              'Chat was not allowed.');
      return;
    }
    setState(() {
      _access = access;
      _openedKey = null;
    });
    // A reconnected Slack workspace drops its "Reconnect" in the dropdown.
    unawaited(unread.refresh());
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final accountState = context.watch<AccountCubit>().state;
    final account =
        accountState is AccountsLoaded ? accountState.activeAccount : null;
    final detail = context.watch<EmailDetailBloc>().state;
    final email = detail is EmailDetailLoaded ? detail.email : null;

    // The chat system: what the header's dropdown chose, or — before the
    // systems are known, or for an account with none — the account itself,
    // whose access check then explains what is missing.
    final unreadState = context.watch<ChatUnreadCubit>().state;
    final source = unreadState.chosen;
    final chatId = source?.id ?? account?.id;
    // A notification tap: open its chat, held like an unread pick, once its
    // system is the one shown (an account switch lands a refresh later).
    final request = _unreadCubit.openRequest.value;
    if (request != null && source?.id == request.sourceId) {
      final asked = request.conversation;
      _chat = asked == null
          ? null
          : _unreadCubit.liveRow(request.sourceId, asked);
      _picked = null;
      _held = asked != null;
      _chatSourceId = request.sourceId;
      _chatEmailId = email?.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_unreadCubit.openRequest.value == request) {
          _unreadCubit.openRequest.value = null;
        }
      });
    }
    final everyone =
        account == null ? const <ChatPerson>[] : candidatesFor(email, account);
    if (chatId != null) {
      final key = '$chatId|${email?.id}';
      if (key != _colleaguesKey) _checkColleagues(chatId, key, everyone);
    }
    final colleagues = _colleagues;
    final candidates = colleagues == null
        ? const <ChatPerson>[]
        : everyone.where((p) => colleagues.contains(p.email)).toList();
    // A chat or person picked on another email, or on another chat system,
    // is let go.
    if ((_chat != null || _picked != null) &&
        (_chatSourceId != chatId || (!_held && _chatEmailId != email?.id))) {
      _chat = null;
      _picked = null;
      _held = false;
    }
    final chat = _chat;
    final picked = _picked;
    final person = picked ??
        candidates.where((p) => p.email == _chosen).firstOrNull ??
        candidates.firstOrNull;

    // What the conversation below shows, listed and highlighted however it
    // was opened: a chat with someone on the email is no pick, and once its
    // `readLinger` ran out it left the list while it — and a thread open in
    // it — still filled the pane.
    final open = context.select<ChatConversationCubit, ChatConversation?>(
        (c) => c.state.accountId == chatId ? c.state.conversation : null);
    final showsConversation = chat != null ||
        picked != null ||
        (person != null && !(everyone.isNotEmpty && colleagues == null));
    final shown = chat ?? (showsConversation ? open : null);
    final unreadChats = chatPaneRows(
      unread: unreadState.unreadChats[chatId] ?? const [],
      recentlyRead: unreadState.recentlyRead[chatId] ?? const [],
      shown: shown,
    );
    if (chatId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _sync(chatId, person, chat);
      });
    }

    final Widget body;
    if (account == null || _access == null) {
      body = const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(
              strokeWidth: 2, color: AppColors.accent),
        ),
      );
    } else if (_access == ChatAccess.unsupported) {
      body = _PaneNotice(
        text: account is GmailAccount
            ? 'Google Chat is available for Google Workspace accounts, not '
                'personal Gmail.'
            : 'Chat is available for Microsoft 365, NightMail Server and '
                'Google Workspace accounts, and for Slack once a workspace is '
                'connected in Settings > General.',
      );
    } else if (_access == ChatAccess.needsConsent) {
      body = ChatConsentPrompt(
        onGrant: _grant,
        error: _consentError,
        google: account is GmailAccount,
        slackWorkspace: source != null && source.isSlack && source.id == chatId
            ? source.label.replaceFirst('Slack · ', '')
            : null,
      );
    } else if (chat != null || picked != null) {
      body = ChatConversationView(focusOpenedThread: !_phone);
    } else if (everyone.isNotEmpty && colleagues == null) {
      body = const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(
              strokeWidth: 2, color: AppColors.accent),
        ),
      );
    } else if (person == null) {
      body = _PaneNotice(
          text: everyone.isEmpty
              ? 'Select an email to chat with the people on it, or find '
                  'anyone above.'
              : source != null && source.isSlack
                  ? 'Nobody on this email is in ${source.label}.'
                  : 'Nobody on this email is in your organisation or has '
                      'chatted with you.');
    } else {
      body = ChatConversationView(focusOpenedThread: !_phone);
    }

    final hasChat =
        _access == ChatAccess.chatsOnly || _access == ChatAccess.full;
    final ready = hasChat && chatId != null && account != null;

    return ColoredBox(
      color: c.surfacePanel,
      child: Column(
        children: [
          SizedBox(
            height: touchRowHeight(48),
            child: Padding(
              padding: widget.useBackNavigation
                  ? const EdgeInsets.fromLTRB(4, 0, 8, 0)
                  : const EdgeInsets.fromLTRB(16, 0, 8, 0),
              child: Row(
                children: [
                  if (widget.useBackNavigation) ...[
                    IconButton(
                      icon: Icon(Icons.arrow_back_ios_new_rounded,
                          size: touchIcon(16), color: c.textMuted),
                      tooltip: 'Back',
                      onPressed: widget.onClose,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: ChatSourcePicker(
                        sources: unreadState.sources,
                        chosen: source,
                        unreadIn: unreadState.unreadIn,
                        onChoose: context.read<ChatUnreadCubit>().choose,
                      ),
                    ),
                  ),
                  if (_isDesktop)
                    IconButton(
                      icon: Icon(Icons.open_in_new_rounded,
                          size: touchIcon(15), color: c.textMuted),
                      tooltip: 'Open chat window',
                      onPressed: _openWindow,
                    ),
                  if (!widget.useBackNavigation)
                    IconButton(
                      icon: Icon(Icons.close,
                          size: touchIcon(16), color: c.textMuted),
                      tooltip: 'Close',
                      onPressed: widget.onClose,
                    ),
                ],
              ),
            ),
          ),
          Divider(height: 1, color: c.separatorStrong),
          Expanded(
            child: !ready
                ? body
                : LayoutBuilder(
                    builder: (context, box) {
                      // At least a row of the list; the conversation keeps
                      // room for its bar, a message and the composer.
                      final hi = math.max(
                          _minUnread, box.maxHeight - _minConversation);
                      final top =
                          (box.maxHeight * _split).clamp(_minUnread, hi);
                      return ChatPaneColumn(
                        phone: _phone,
                        list: SizedBox(
                          height: top,
                          child: ChatPaneList(
                            key: ValueKey(chatId),
                            chatId: chatId,
                            account: account,
                            people: candidates,
                            chats: unreadChats,
                            selected: shown,
                            onPerson: (p) => setState(() {
                              _chat = null;
                              _held = false;
                              if (candidates.any((c) => c.email == p.email)) {
                                _chosen = p.email;
                                _picked = null;
                              } else {
                                _picked = p;
                                _chatEmailId = email?.id;
                                _chatSourceId = chatId;
                              }
                            }),
                            onChat: (u) => setState(() {
                              _chat = u;
                              _picked = null;
                              _held = true;
                              _chatEmailId = email?.id;
                              _chatSourceId = chatId;
                            }),
                            onFound: _phone
                                ? null
                                : () => _focusPick = true,
                          ),
                        ),
                        handle: _SplitHandle(
                          onDrag: (dy) => setState(() => _split =
                              ((top + dy).clamp(_minUnread, hi)) /
                                  box.maxHeight),
                          onEnd: _saveSplit,
                        ),
                        bar: _conversationBar(c: c, person: person, chat: chat),
                        separator: Divider(height: 1, color: c.separator),
                        conversation: body,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  /// Above the conversation: who or what it is, in bold — scrolling to and
  /// fro when it is too long to fit ([MarqueeText]) — and Rename.
  Widget _conversationBar({
    required AppColors c,
    required ChatPerson? person,
    required ChatConversation? chat,
  }) {
    final label = chat?.title ?? person?.label;
    return SizedBox(
      height: touchRowHeight(36),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
        child: Row(
          children: [
            Expanded(
              child: MarqueeText(
                label ?? 'Chat',
                style: TextStyle(
                  color: label == null ? c.textSecondary : c.textPrimary,
                  fontSize: 14,
                  fontWeight:
                      label == null ? FontWeight.w400 : FontWeight.w600,
                  letterSpacing: -0.2,
                ),
              ),
            ),
            BlocBuilder<ChatConversationCubit, ChatConversationState>(
              buildWhen: (a, b) =>
                  a.accountId != b.accountId ||
                  a.conversation?.key != b.conversation?.key,
              builder: (context, state) {
                final accountId = state.accountId;
                final open = state.conversation;
                return accountId == null || open == null
                    ? const SizedBox.shrink()
                    : ChatMuteButton(
                        key: ValueKey('$accountId|${open.key}'),
                        sourceId: accountId,
                        conversationKey: open.key,
                        size: touchIcon(15),
                      );
              },
            ),
            BlocBuilder<ChatConversationCubit, ChatConversationState>(
              buildWhen: (a, b) =>
                  a.accountId != b.accountId ||
                  a.conversation != b.conversation,
              builder: (context, _) {
                final cubit = context.read<ChatConversationCubit>();
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (cubit.canManageMembers)
                      IconButton(
                        icon: Icon(Icons.group_add_outlined,
                            size: touchIcon(15), color: c.textMuted),
                        tooltip: 'Add or remove people',
                        onPressed: _members,
                      ),
                    if (cubit.canRename)
                      IconButton(
                        icon: Icon(Icons.edit_outlined,
                            size: touchIcon(15), color: c.textMuted),
                        tooltip: 'Rename',
                        onPressed: _rename,
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

const double _minUnread = 100;

/// The pane under its header: the unread/channel [list], its drag [handle],
/// then the open [conversation] under its [bar].
///
/// On a [phone], while the keyboard is up for the conversation (the caret in
/// a composer, not the list's search), the keyboard leaves too little height
/// to share: the list and handle step aside — offstage, so the list keeps
/// its scroll and search — and the messages get it all. A touch outside the
/// box does not let go of it on a phone, nor has the iPhone's keyboard a key
/// to put it away, so dragging the messages does, and the list comes back.
@visibleForTesting
class ChatPaneColumn extends StatefulWidget {
  const ChatPaneColumn({
    super.key,
    required this.phone,
    required this.list,
    required this.handle,
    required this.bar,
    required this.separator,
    required this.conversation,
  });

  final bool phone;
  final Widget list;
  final Widget handle;
  final Widget bar;
  final Widget separator;
  final Widget conversation;

  @override
  State<ChatPaneColumn> createState() => _ChatPaneColumnState();
}

class _ChatPaneColumnState extends State<ChatPaneColumn>
    with WidgetsBindingObserver {
  bool _composing = false;
  bool _keyboard = false;

  /// Read off the view, not MediaQuery: the Scaffold this sits in strips the
  /// bottom inset from its body's MediaQuery.
  bool _keyboardUp() => View.of(context).viewInsets.bottom > 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _keyboard = _keyboardUp();
  }

  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final up = _keyboardUp();
    if (up != _keyboard) setState(() => _keyboard = up);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final aside = widget.phone && _composing && _keyboard;
    return Column(
      children: [
        Offstage(offstage: aside, child: widget.list),
        Offstage(offstage: aside, child: widget.handle),
        widget.bar,
        widget.separator,
        Expanded(
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onFocusChange: (has) {
              if (has != _composing) setState(() => _composing = has);
            },
            child: !widget.phone
                ? widget.conversation
                // A drag at either end of the messages overscrolls rather
                // than scrolls; it counts the same.
                : NotificationListener<ScrollNotification>(
                    onNotification: (n) {
                      final dragged = switch (n) {
                        ScrollUpdateNotification(:final dragDetails) ||
                        OverscrollNotification(:final dragDetails) =>
                          dragDetails != null,
                        _ => false,
                      };
                      if (dragged && _composing) {
                        FocusManager.instance.primaryFocus?.unfocus();
                      }
                      return false;
                    },
                    child: widget.conversation,
                  ),
          ),
        ),
      ],
    );
  }
}
const double _minConversation = 180;

/// The divider between the unread list and the conversation: drag it up or
/// down (mouse or touch); the split is saved when the drag ends.
class _SplitHandle extends StatefulWidget {
  const _SplitHandle({required this.onDrag, required this.onEnd});

  final ValueChanged<double> onDrag;
  final VoidCallback onEnd;

  @override
  State<_SplitHandle> createState() => _SplitHandleState();
}

class _SplitHandleState extends State<_SplitHandle> {
  bool _hovered = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final active = _hovered || _dragging;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeRow,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragStart: (_) => setState(() => _dragging = true),
        onVerticalDragUpdate: (d) => widget.onDrag(d.delta.dy),
        onVerticalDragEnd: (_) {
          setState(() => _dragging = false);
          widget.onEnd();
        },
        onVerticalDragCancel: () => setState(() => _dragging = false),
        child: SizedBox(
          height: isTouchPlatform ? 20 : 8,
          child: Center(
            child: Container(
              height: active ? 2 : 1,
              color: active ? c.textDimmed : c.separatorStrong,
            ),
          ),
        ),
      ),
    );
  }
}

class _PaneNotice extends StatelessWidget {
  const _PaneNotice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(text,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: c.textTertiary)),
      ),
    );
  }
}
