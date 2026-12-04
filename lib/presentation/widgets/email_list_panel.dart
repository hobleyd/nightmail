import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:fpdart/fpdart.dart' show Left, Right;

import '../../core/platform/touch_metrics.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/business_days.dart';
import '../../core/utils/junk_folder.dart';
import '../../core/utils/outgoing_folder.dart';
import '../../domain/entities/email.dart';
import '../../domain/entities/email_address.dart';
import '../../domain/entities/local_attachment.dart';
import '../../domain/entities/task_email_link.dart';
import 'email_drag_data.dart';
import 'email_task_flag.dart';
import 'email_folder_label.dart';
import 'email_move_counts.dart';
import 'forward_as_attachment.dart';
import 'move_to_folder_sheet.dart';
import '../../domain/entities/email_folder.dart';
import '../../infrastructure/accounts/account_manager.dart';
import '../../injection_container.dart';
import '../pages/compose_window.dart';
import '../pages/settings/mail_rules_page.dart';
import '../../domain/usecases/get_raw_email_bytes.dart';
import '../../domain/usecases/send_email.dart';
import '../blocs/email_detail/email_detail_bloc.dart';
import '../blocs/email_detail/email_detail_event.dart';
import '../blocs/email_list/email_list_bloc.dart';
import '../blocs/email_list/email_list_event.dart';
import '../blocs/email_list/email_list_state.dart';
import '../blocs/folder_list/folder_list_bloc.dart';
import '../blocs/folder_list/folder_list_event.dart';
import '../blocs/folder_list/folder_list_state.dart';
import '../blocs/home/home_cubit.dart';
import '../blocs/mail_poller/mail_poller_cubit.dart';
import '../blocs/tasks/overdue_tasks_cubit.dart';
import '../blocs/tasks/tasks_bloc.dart';
import '../blocs/tasks/tasks_event.dart';
import '../blocs/tasks/tasks_state.dart';
import 'error_snack_bar.dart';
import 'email_date_formatter.dart';
import 'view_shortcut_buttons.dart';
import 'email_list_conversations.dart';
import 'email_list_correspondent.dart';
import 'email_list_item.dart';
import 'email_list_selection.dart';
import 'flag_icon_button.dart';
import 'report_junk_button.dart';
import 'report_phishing_consent.dart';

/// Opens a compose screen — [ComposeWindowApp.open], narrowed to what the
/// list asks of it.
typedef ComposeOpener = Future<void> Function(
  BuildContext context, {
  required ComposeMode mode,
  String? initialSubject,
  List<LocalAttachment> initialAttachments,
  List<ForwardedMessage> forwardAsAttachments,
});

class EmailListPanel extends StatefulWidget {
  const EmailListPanel({
    super.key,
    required this.folderName,
    required this.selectedEmailId,
    required this.onEmailSelected,
    this.folder,
    this.onEmailDoubleTapped,
    this.onBack,
    this.onCalendarTapped,
    this.onTasksTapped,
    this.onAiTapped,
    this.onCommitmentsTapped,
    this.onChatTapped,
    @visibleForTesting this.composeOpener = ComposeWindowApp.open,
  });

  final String folderName;
  final EmailFolder? folder;
  final String? selectedEmailId;
  final ValueChanged<Email> onEmailSelected;
  final ValueChanged<Email>? onEmailDoubleTapped;
  final VoidCallback? onBack;

  /// Set together, on a phone only, to put the Calendar / Tasks / AI buttons
  /// in the footer beside the counts: the phone opens on this list, so the
  /// three views need a way in that does not go back through the folders. The
  /// desktop leaves them null — its folder panel is always on screen.
  final VoidCallback? onCalendarTapped;
  final VoidCallback? onTasksTapped;
  final VoidCallback? onAiTapped;
  final VoidCallback? onCommitmentsTapped;
  final VoidCallback? onChatTapped;

  /// How Compose and a selection's Forward open their screen. Only a test
  /// passes one: the real [ComposeWindowApp.open] decides in-place route
  /// (phone or browser) or desktop sub-window from the platform, which is
  /// always the host under test, and its route opens on the HTML editor's
  /// webview.
  final ComposeOpener composeOpener;

  bool get _hasViewShortcuts =>
      onCalendarTapped != null &&
      onTasksTapped != null &&
      onAiTapped != null &&
      onCommitmentsTapped != null &&
      onChatTapped != null;

  @override
  State<EmailListPanel> createState() => _EmailListPanelState();
}

class _EmailListPanelState extends State<EmailListPanel> {
  final _scrollController = ScrollController();
  final _searchController = TextEditingController();

  Set<String> _selectedEmailIds = {};

  /// Folder id to display name, for the bracketed folder each row shows.
  ///
  /// Held as state and refreshed only when a *name* changes, rather than
  /// watched: [EmailFolder.props] carries the unread counts the poller rewrites
  /// on every cycle, so watching the bloc would rebuild every row in the list
  /// each time a count moved.
  Map<String, String> _folderNames = const {};
  bool _isMultiSelectMode = false;

  /// Where a Shift-click or Shift-arrow range is measured from, and what was
  /// already picked when it was set — see [rangeSelection]. Only consulted
  /// while [_selectedEmailIds] is non-empty; otherwise the open message is the
  /// anchor, which keeps a reading-pane swipe or notification tap from leaving
  /// a stale one behind.
  String? _anchorId;
  Set<String> _rangeBase = const {};

  /// The row the arrow keys move from while a multi-selection is up. It is not
  /// the open message: extending a selection never opens what it passes over
  /// (opening marks a message read). See [_cursorIn].
  String? _cursorId;

  /// Rows that are built, by email id, so a keyboard move can scroll the row it
  /// landed on into view — see [_revealRow].
  final _rowContexts = <String, BuildContext>{};

  /// While the selection's `.eml` files are being fetched for a forward.
  bool _isForwarding = false;

  /// Android or iOS. Long-press multi-select and the checkboxes that go with
  /// it are for touch, where there is no Shift or Cmd to range-select with.
  late final bool _isTouch;
  late final bool _isDesktop;
  late final bool _isMac;

  final _listFocusNode = FocusNode();
  final _flagFocusNode = FocusNode(skipTraversal: true);
  final _ruleFocusNode = FocusNode(skipTraversal: true);

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _folderNames = _folderNamesOf(context.read<FolderListBloc>().state);
    final platform = defaultTargetPlatform;
    _isTouch = platform == TargetPlatform.android ||
        platform == TargetPlatform.iOS;
    _isMac = platform == TargetPlatform.macOS;
    _isDesktop = platform == TargetPlatform.macOS ||
        platform == TargetPlatform.windows ||
        platform == TargetPlatform.linux;

    _listFocusNode.onKeyEvent = (node, event) {
      if (event is KeyUpEvent) return KeyEventResult.ignored;
      switch (event.logicalKey) {
        case LogicalKeyboardKey.arrowDown:
          _onArrow(1);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowUp:
          _onArrow(-1);
          return KeyEventResult.handled;
        // Both only while the list itself has focus: a row's flag and rule
        // buttons sit inside this node, and Space is what activates them.
        case LogicalKeyboardKey.space when node.hasPrimaryFocus:
          // Plain Space as well as Cmd/Ctrl-Space: Ctrl-Space is the input
          // source switch on a Mac and Cmd-Space is Spotlight, so neither
          // reaches the app there.
          if (event is KeyDownEvent) _toggleCursorRow();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.escape
            when node.hasPrimaryFocus && _selectedEmailIds.isNotEmpty:
          _clearSelection();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowRight:
          if (widget.selectedEmailId != null) _flagFocusNode.requestFocus();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.keyA when _modifierPressed && !_shiftPressed:
          // Cmd-A / Ctrl-A. Handled here rather than in a CallbackShortcuts
          // around the panel so the search field above the list keeps the
          // text-editing select-all it gets from the app.
          if (event is KeyDownEvent) _selectAll();
          return KeyEventResult.handled;
        default:
          return KeyEventResult.ignored;
      }
    };

    _listFocusNode.addListener(_onListFocusChanged);

    _flagFocusNode.onKeyEvent = (node, event) {
      if (event is KeyUpEvent) return KeyEventResult.ignored;
      switch (event.logicalKey) {
        case LogicalKeyboardKey.arrowUp:
          _openAdjacentRow(-1);
          _listFocusNode.requestFocus();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowDown:
          _ruleFocusNode.requestFocus();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowLeft:
          _listFocusNode.requestFocus();
          return KeyEventResult.handled;
        default:
          return KeyEventResult.ignored;
      }
    };

    _ruleFocusNode.onKeyEvent = (node, event) {
      if (event is KeyUpEvent) return KeyEventResult.ignored;
      switch (event.logicalKey) {
        case LogicalKeyboardKey.arrowUp:
          _flagFocusNode.requestFocus();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowDown:
          _openAdjacentRow(1);
          _listFocusNode.requestFocus();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.arrowLeft:
          _listFocusNode.requestFocus();
          return KeyEventResult.handled;
        default:
          return KeyEventResult.ignored;
      }
    };
  }

  void _onListFocusChanged() {
    // Tabbing into an idle list opens its first row. A multi-selection is not
    // idle: a Cmd-click that gave the list focus must not be undone by it.
    if (_listFocusNode.hasFocus &&
        widget.selectedEmailId == null &&
        _selectedEmailIds.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // Asked again: a click on a row also takes focus, and the row it
        // opened has landed by now — opening the first row over it would
        // throw the click away.
        if (!mounted ||
            widget.selectedEmailId != null ||
            _selectedEmailIds.isNotEmpty) {
          return;
        }
        final rows = _currentRows();
        if (rows.isNotEmpty) _openRow(rows.first);
      });
    }
  }

  /// Up/Down opens the next row; with Shift it extends the selection instead,
  /// and with Cmd (Ctrl elsewhere) it moves the cursor without changing the
  /// selection, for Space to pick from — the Explorer/Outlook convention.
  void _onArrow(int step) {
    if (_shiftPressed) {
      _extendSelection(step);
    } else if (_modifierPressed) {
      _moveCursor(step);
    } else {
      _openAdjacentRow(step);
    }
  }

  /// The row the arrow keys move from: the cursor while a multi-selection is
  /// up, the open message otherwise.
  /// A cursor whose row has gone (deleted, or dropped by a refresh) falls back
  /// to the open message.
  String? _cursorIn(List<String> rowIds) {
    final cursor = _cursorId;
    if (_selectedEmailIds.isNotEmpty &&
        cursor != null &&
        rowIds.contains(cursor)) {
      return cursor;
    }
    return widget.selectedEmailId;
  }

  void _openAdjacentRow(int step) {
    final rows = _currentRows();
    final rowIds = _idsOf(rows);
    final next = stepRow(rowIds, _cursorIn(rowIds), step);
    if (next == null) return;
    _openRow(rows.firstWhere((e) => e.id == next));
    _revealRow(next);
  }

  /// Opens [email] in the reading pane as the whole selection: any
  /// multi-selection is dropped and the range anchor moves to it.
  void _openRow(Email email) {
    if (_selectedEmailIds.isNotEmpty || _isMultiSelectMode) {
      setState(() {
        _selectedEmailIds = {};
        _isMultiSelectMode = false;
      });
    }
    _anchorId = email.id;
    _cursorId = email.id;
    _rangeBase = const {};
    widget.onEmailSelected(email);
  }

  /// Shift-arrow: moves the cursor and selects from the anchor to it. Nothing
  /// is opened on the way — see [_cursorId].
  void _extendSelection(int step) {
    final rowIds = _idsOf(_currentRows());
    final multi = _selectedEmailIds.isNotEmpty;
    final anchor = (multi ? _anchorId : null) ?? widget.selectedEmailId;
    if (anchor == null) {
      _openAdjacentRow(step);
      return;
    }
    final next = stepRow(rowIds, _cursorIn(rowIds), step);
    if (next == null) return;
    final base = multi ? _rangeBase : const <String>{};
    setState(() {
      _anchorId = anchor;
      _rangeBase = base;
      _cursorId = next;
      _selectedEmailIds = rangeSelection(rowIds,
          anchorId: anchor, cursorId: next, base: base);
      _isMultiSelectMode = true;
    });
    _revealRow(next);
  }

  /// Cmd/Ctrl-arrow: moves the cursor and leaves the selection as it is. The
  /// open message becomes the selection first, so there is something for the
  /// cursor to be away from.
  void _moveCursor(int step) {
    final rowIds = _idsOf(_currentRows());
    final picked = _selectionOrOpen(rowIds);
    if (picked.isEmpty) {
      _openAdjacentRow(step);
      return;
    }
    final next = stepRow(rowIds, _cursorIn(rowIds), step);
    if (next == null) return;
    setState(() {
      if (_selectedEmailIds.isEmpty) {
        _anchorId = widget.selectedEmailId;
        _rangeBase = const {};
      }
      _selectedEmailIds = picked;
      _cursorId = next;
      _isMultiSelectMode = true;
    });
    _revealRow(next);
  }

  /// Space: adds the cursor row to the selection or takes it out — the
  /// keyboard's Cmd-click.
  void _toggleCursorRow() {
    final rowIds = _idsOf(_currentRows());
    final cursor = _cursorIn(rowIds);
    if (cursor == null || !rowIds.contains(cursor)) return;
    _toggleRow(cursor, rowIds);
  }

  /// Cmd-click and Space. The toggled row becomes the anchor, and everything
  /// picked so far becomes the base a following Shift range is added to.
  void _toggleRow(String id, List<String> rowIds) {
    final ids = _selectionOrOpen(rowIds);
    if (!ids.remove(id)) ids.add(id);
    setState(() {
      _selectedEmailIds = ids;
      _anchorId = id;
      _cursorId = id;
      _rangeBase = Set.of(ids);
      _isMultiSelectMode = _isMultiSelectMode && ids.isNotEmpty;
    });
  }

  /// The multi-selection, or — when there is none yet — the open message, so a
  /// Cmd-click or Cmd-arrow adds to what the user is looking at rather than
  /// starting from nothing and quietly leaving it out of a delete.
  Set<String> _selectionOrOpen(List<String> rowIds) {
    if (_selectedEmailIds.isNotEmpty) return Set.of(_selectedEmailIds);
    final open = widget.selectedEmailId;
    return {if (open != null && rowIds.contains(open)) open};
  }

  /// Scrolls the list just far enough to show [id]'s row, after the frame that
  /// draws the move. A row that is not built — the user scrolled far away
  /// with the wheel, then pressed an arrow — is first brought near by an
  /// estimate from its position in the list, since rows vary in height.
  void _revealRow(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final built = _rowContexts[id];
      if (built != null && built.mounted) {
        built.findRenderObject()?.showOnScreen();
        return;
      }
      if (!_scrollController.hasClients) return;
      final items = _currentFlatItems();
      final index = _rowIndexOfEmail(items, id);
      if (index == -1) return;
      final position = _scrollController.position;
      final total = position.maxScrollExtent + position.viewportDimension;
      position.jumpTo((index / items.length * total -
              position.viewportDimension / 2)
          .clamp(position.minScrollExtent, position.maxScrollExtent));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final row = _rowContexts[id];
        if (row != null && row.mounted) row.findRenderObject()?.showOnScreen();
      });
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _searchController.dispose();
    _listFocusNode.removeListener(_onListFocusChanged);
    _listFocusNode.dispose();
    _flagFocusNode.dispose();
    _ruleFocusNode.dispose();
    super.dispose();
  }

  Future<void> _openComposeWindow() async {
    await widget.composeOpener(context, mode: ComposeMode.newEmail);
  }

  void _submitSearch(String query) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    context.read<EmailListBloc>().add(EmailListSearchRequested(query: trimmed));
  }

  void _clearSearch() {
    _searchController.clear();
    _clearSelection();
    context.read<EmailListBloc>().add(const EmailListSearchCleared());
  }

  void _onScroll() {
    if (_isNearBottom) {
      context.read<EmailListBloc>().add(const EmailListLoadMoreRequested());
    }
  }

  bool get _isNearBottom {
    if (!_scrollController.hasClients) return false;
    final max = _scrollController.position.maxScrollExtent;
    final current = _scrollController.offset;
    return current >= max - 300;
  }

  /// Pull-to-refresh: the same refresh the header button runs, held open
  /// until the fresh list has landed so the indicator means something. A
  /// refresh the bloc declines (a load already running) emits nothing, hence
  /// the timeout rather than a spinner that never goes away.
  Future<void> _refreshAndSettle() async {
    final bloc = context.read<EmailListBloc>();
    bloc.add(const EmailListRefreshRequested());
    context.read<FolderListBloc>().add(const FolderListLoadRequested());
    try {
      await bloc.stream
          .firstWhere((s) =>
              (s is EmailListLoaded && !s.isLoadingFresh) ||
              s is EmailListError)
          .timeout(const Duration(seconds: 8));
    } catch (_) {}
  }

  /// Wraps a non-scrolling view (the empty state) so it can still be pulled
  /// to refresh on touch; on the desktop it is returned untouched.
  Widget _pullToRefresh(Widget child) {
    if (!_isTouch) return child;
    return RefreshIndicator.noSpinner(
      onRefresh: _refreshAndSettle,
      child: LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: SizedBox(
            height: constraints.maxHeight,
            width: constraints.maxWidth,
            child: child,
          ),
        ),
      ),
    );
  }

  bool get _showCheckboxes => _isTouch && _isMultiSelectMode;

  bool get _shiftPressed => HardwareKeyboard.instance.logicalKeysPressed
      .any((k) => k == LogicalKeyboardKey.shiftLeft || k == LogicalKeyboardKey.shiftRight);

  bool get _modifierPressed {
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    if (_isMac) {
      return keys.any((k) => k == LogicalKeyboardKey.metaLeft || k == LogicalKeyboardKey.metaRight);
    }
    return keys.any((k) => k == LogicalKeyboardKey.controlLeft || k == LogicalKeyboardKey.controlRight);
  }

  /// The account's own address, for telling the user's messages in a thread
  /// from everyone else's. The list only ever shows one account at a time, so
  /// the active one is the right answer for every row on screen.
  String? get _selfAddress => sl<AccountManager>().activeAccount?.emailAddress;

  /// Whether this folder's rows should be headed by the user's own message
  /// rather than the correspondent's — true in Sent, Drafts and Outbox. See
  /// [groupIntoConversations].
  bool get _anchorOnSelf => isOutgoingMailFolder(widget.folder);

  List<_ListItem> _currentFlatItems() {
    final state = context.read<EmailListBloc>().state;
    if (state is EmailListLoaded) {
      return _buildListItems(
        state.emails,
        state.expandedConversationIds,
        selfAddress: _selfAddress,
        anchorOnSelf: _anchorOnSelf,
      );
    }
    return [];
  }

  /// The messages of the rows a selection can land on, in list order — see
  /// [_isNavigable].
  List<Email> _currentRows() => [
        for (final item in _currentFlatItems())
          if (_isNavigable(item)) _emailOfItem(item),
      ];

  static List<String> _idsOf(List<Email> rows) =>
      [for (final e in rows) e.id];

  void _handleEmailTap(Email email, int index) {
    // A row is a GestureDetector, so a click leaves keyboard focus wherever
    // it was; take it for the list so the arrow keys and Cmd-A that follow a
    // click reach the handlers above. Touch keeps its focus for the
    // checkboxes' sake: the focus listener would open a row it has no
    // business opening once the last checkbox is cleared.
    if (_isDesktop) _listFocusNode.requestFocus();

    // Touch multi-select mode: tap toggles selection
    if (_isTouch && _isMultiSelectMode) {
      setState(() {
        final ids = Set.of(_selectedEmailIds);
        if (ids.contains(email.id)) {
          ids.remove(email.id);
          if (ids.isEmpty) _isMultiSelectMode = false;
        } else {
          ids.add(email.id);
        }
        _selectedEmailIds = ids;
        _anchorId = email.id;
        _cursorId = email.id;
      });
      return;
    }

    // Desktop Shift+Click: select from the anchor to here, replacing the last
    // range rather than adding to it, so the anchor stays put across several
    // Shift-clicks. Cmd+Shift+Click adds the range to what is selected.
    if (_isDesktop && _shiftPressed) {
      final multi = _selectedEmailIds.isNotEmpty;
      final anchor = (multi ? _anchorId : null) ?? widget.selectedEmailId;
      if (anchor != null) {
        final rowIds = _idsOf(_currentRows());
        final base = _modifierPressed
            ? _selectionOrOpen(rowIds)
            : multi
                ? _rangeBase
                : const <String>{};
        setState(() {
          _anchorId = anchor;
          _rangeBase = base;
          _cursorId = email.id;
          _selectedEmailIds = rangeSelection(rowIds,
              anchorId: anchor, cursorId: email.id, base: base);
        });
        return;
      }
    }

    // Desktop Ctrl/Cmd+Click: toggle individual selection
    if (_isDesktop && _modifierPressed) {
      _toggleRow(email.id, _idsOf(_currentRows()));
      return;
    }

    // Normal tap: clear multi-selection and open email in reading pane
    _openRow(email);
  }

  void _handleEmailLongPress(Email email, int index) {
    if (!_isTouch) return;
    HapticFeedback.selectionClick();
    setState(() {
      _isMultiSelectMode = true;
      _selectedEmailIds = {email.id};
      _anchorId = email.id;
      _cursorId = email.id;
    });
  }

  /// Selects every row on screen: each single message and, for a thread, the
  /// message its header row shows — the same rows a Shift-click over the whole
  /// list would take, so delete, move and junk resolve them the same way.
  void _selectAll() {
    final items = _currentFlatItems();
    if (items.isEmpty) return;
    final ids = <String>{};
    for (final item in items) {
      if (item is _SingleEmailItem) ids.add(item.email.id);
      if (item is _ConversationHeaderItem) ids.add(item.anchorEmail.id);
    }
    setState(() {
      _selectedEmailIds = ids;
      // Shows the checkboxes when a touch device has a hardware keyboard.
      _isMultiSelectMode = true;
    });
  }

  void _clearSelection() {
    setState(() {
      _selectedEmailIds = {};
      _isMultiSelectMode = false;
      _anchorId = null;
      _cursorId = null;
      _rangeBase = const {};
    });
  }

  List<Email> _emailsById(Iterable<String> ids) {
    final state = context.read<EmailListBloc>().state;
    if (state is! EmailListLoaded) return [];
    final idSet = ids.toSet();
    return state.emails.where((e) => idSet.contains(e.id)).toList();
  }

  bool get _isInboxFolder =>
      widget.folder?.displayName.toLowerCase() == 'inbox';

  bool get _isJunkFolder => isJunkMailFolder(widget.folder);

  /// Applies the folder-panel and badge deltas for emails leaving
  /// [widget.folder] (delete, bulk delete, report/not junk).
  void _applyRemovalCountChange(List<Email> removed) {
    if (removed.isEmpty || widget.folder == null) return;
    final unreadRemoved = removed.where((e) => !e.isRead).length;
    context.read<FolderListBloc>().add(FolderListUnreadCountChanged(
      folderId: widget.folder!.id,
      unreadCountDelta: -unreadRemoved,
      totalCountDelta: -removed.length,
    ));
    if (_isInboxFolder) {
      for (var i = 0; i < unreadRemoved; i++) {
        context.read<MailPollerCubit>().decrementUnreadCount();
      }
    }
  }

  DeleteTargets _resolveDeleteTargets(List<String> ids) {
    final state = context.read<EmailListBloc>().state;
    return resolveDeleteTargets(
      emails: state is EmailListLoaded ? state.emails : const [],
      selectedIds: ids,
      currentFolderId: state is EmailListLoaded ? state.currentFolderId : null,
      selfAddress: _selfAddress,
      anchorOnSelf: _anchorOnSelf,
    );
  }

  void _dispatchDeletes(DeleteTargets targets) {
    final bloc = context.read<EmailListBloc>();
    for (final conversationId in targets.conversationIds) {
      bloc.add(EmailListConversationDeleted(conversationId: conversationId));
    }
    if (targets.emailIds.isNotEmpty) {
      bloc.add(EmailListEmailsBulkDeleted(emailIds: targets.emailIds));
    }
    _applyRemovalCountChange(targets.removed);
  }

  void _deleteSelected() {
    final ids = List.of(_selectedEmailIds);
    final targets = _resolveDeleteTargets(ids);
    if (widget.selectedEmailId != null && ids.contains(widget.selectedEmailId)) {
      context.read<EmailDetailBloc>().add(const EmailDetailCleared());
      context.read<HomeCubit>().clearEmail();
    }
    _dispatchDeletes(targets);
    _clearSelection();
  }

  void _deleteSelection() {
    if (_selectedEmailIds.isNotEmpty) {
      _deleteSelected();
    } else if (widget.selectedEmailId != null) {
      final deletedId = widget.selectedEmailId!;
      final targets = _resolveDeleteTargets([deletedId]);
      final nextEmail = _findNextEmail(_currentFlatItems(), deletedId);
      if (nextEmail != null) {
        widget.onEmailSelected(nextEmail);
      } else {
        context.read<EmailDetailBloc>().add(const EmailDetailCleared());
        context.read<HomeCubit>().clearEmail();
      }
      _dispatchDeletes(targets);
    }
  }

  void _toggleJunkSelection() {
    final ids = _selectedEmailIds.isNotEmpty
        ? List.of(_selectedEmailIds)
        : [if (widget.selectedEmailId != null) widget.selectedEmailId!];
    if (ids.isEmpty) return;
    final removed = _emailsById(ids);
    if (ids.contains(widget.selectedEmailId)) {
      context.read<EmailDetailBloc>().add(const EmailDetailCleared());
      context.read<HomeCubit>().clearEmail();
    }
    context.read<EmailListBloc>().add(
          _isJunkFolder
              ? EmailListNotJunkReported(emailIds: ids)
              : EmailListJunkReported(emailIds: ids),
        );
    _applyRemovalCountChange(removed);
    _clearSelection();
  }

  /// [_toggleJunkSelection]'s phishing counterpart. The ids are taken before
  /// the consent prompt so a selection the user changes while the dialog is
  /// up still reports what they clicked on; nothing moves until it answers.
  Future<void> _reportPhishingSelection() async {
    final ids = _selectedEmailIds.isNotEmpty
        ? List.of(_selectedEmailIds)
        : [if (widget.selectedEmailId != null) widget.selectedEmailId!];
    if (ids.isEmpty) return;
    if (!await ensurePhishingReportAccess(context) || !mounted) return;
    final removed = _emailsById(ids);
    if (ids.contains(widget.selectedEmailId)) {
      context.read<EmailDetailBloc>().add(const EmailDetailCleared());
      context.read<HomeCubit>().clearEmail();
    }
    context
        .read<EmailListBloc>()
        .add(EmailListPhishingReported(emailIds: ids));
    _applyRemovalCountChange(removed);
    _clearSelection();
  }

  void _markUnreadSelection() {
    final ids = _selectedEmailIds.isNotEmpty
        ? Set.of(_selectedEmailIds)
        : {if (widget.selectedEmailId != null) widget.selectedEmailId!};
    if (ids.isEmpty) return;
    final listState = context.read<EmailListBloc>().state;
    final readIds = listState is EmailListLoaded
        ? ids.where((id) => listState.emails.any((e) => e.id == id && e.isRead)).toList()
        : ids.toList();
    for (final id in readIds) {
      context.read<EmailListBloc>().add(EmailListMarkReadRequested(emailId: id, isRead: false));
    }
    if (readIds.isNotEmpty && widget.folder != null) {
      context.read<FolderListBloc>().add(FolderListUnreadCountChanged(
        folderId: widget.folder!.id,
        unreadCountDelta: readIds.length,
      ));
      // Inbox only, like _applyRemovalCountChange: the poller's count is the
      // Inbox's, and it now holds an increment over the next server count
      // that matches it, so one from another folder would stick.
      if (_isInboxFolder) {
        for (var i = 0; i < readIds.length; i++) {
          context.read<MailPollerCubit>().incrementUnreadCount();
        }
      }
    }
    _clearSelection();
  }

  /// The touch selection's Forward: opens a new message with each selected
  /// message attached as an `.eml` — see [gatherForwardAttachments].
  ///
  /// A thread row's selection is its anchor message, so a thread forwards as
  /// that one message.
  Future<void> _forwardSelectedAsAttachments() async {
    if (_isForwarding) return;
    final emails = _emailsById(_selectedEmailIds);
    if (emails.isEmpty) return;
    setState(() => _isForwarding = true);
    final result = await gatherForwardAttachments(
        _forwardedMessages(emails), sl<GetRawEmailBytes>().call);
    if (!mounted) return;
    setState(() => _isForwarding = false);

    switch (result) {
      case Left(value: final failure):
        showErrorSnackBar(
          context,
          emails.length == 1
              ? "Couldn't attach the message: $failure"
              : "Couldn't attach the messages: $failure",
        );
      case Right(value: final draft):
        _clearSelection();
        await widget.composeOpener(
          context,
          mode: ComposeMode.newEmail,
          initialSubject: draft.subject,
          initialAttachments: draft.attachments,
        );
    }
  }

  /// The desktop selection's Forward: opens a compose window with the
  /// selection to attach as `.eml` files, which the window fetches itself —
  /// the bytes cannot ride along in its JSON arguments, and nothing has to be
  /// downloaded before the window can appear. The selection is kept: the
  /// list stays as the user left it beside the new window.
  Future<void> _forwardSelectionInComposeWindow() async {
    final messages = _forwardedMessages(_emailsById(_selectedEmailIds));
    if (messages.isEmpty) return;
    await widget.composeOpener(
      context,
      mode: ComposeMode.newEmail,
      initialSubject: forwardSelectionSubject(messages),
      forwardAsAttachments: messages,
    );
  }

  static List<ForwardedMessage> _forwardedMessages(List<Email> emails) =>
      [for (final e in emails) (id: e.id, subject: e.subject)];

  /// The touch selection's Move: asks for a destination and files the
  /// selection there.
  ///
  /// The selection is resolved the way Delete resolves it, not the way a
  /// multi-select drag does: a selected thread row holds only its anchor's id,
  /// and moving that one message left the row on screen headed by the next,
  /// as though Move had done nothing. Each thread goes as a single header-row
  /// drag would send it — every message of it plus its conversation id, which
  /// the bloc narrows to what this folder holds — and the rest as messages.
  Future<void> _moveSelected() async {
    final ids = List.of(_selectedEmailIds);
    if (ids.isEmpty) return;
    final folderState = context.read<FolderListBloc>().state;
    if (folderState is! FolderListLoaded) return;
    final listState = context.read<EmailListBloc>().state;
    final sourceFolderId =
        listState is EmailListLoaded ? listState.currentFolderId : null;

    final destination = await showMoveToFolderSheet(
      context,
      folders: folderState.folders,
      currentFolderId: sourceFolderId,
    );
    if (destination == null || !mounted) return;

    final targets = _resolveDeleteTargets(ids);
    if (ids.contains(widget.selectedEmailId)) {
      context.read<EmailDetailBloc>().add(const EmailDetailCleared());
      context.read<HomeCubit>().clearEmail();
    }
    final bloc = context.read<EmailListBloc>();
    final emails = listState is EmailListLoaded ? listState.emails : const <Email>[];
    for (final conversationId in targets.conversationIds) {
      bloc.add(EmailListEmailsMoved(
        emailIds: [
          for (final e in emails)
            if ((e.conversationId ?? e.id) == conversationId) e.id,
        ],
        destinationFolderId: destination.id,
        conversationId: conversationId,
      ));
    }
    if (targets.emailIds.isNotEmpty) {
      bloc.add(EmailListEmailsMoved(
        emailIds: targets.emailIds,
        destinationFolderId: destination.id,
      ));
    }
    applyEmailMoveCounts(
      context,
      moved: targets.removed,
      sourceFolderId: sourceFolderId,
      destination: destination,
    );
    _clearSelection();
  }

  static Map<String, String> _folderNamesOf(FolderListState state) => {
        if (state is FolderListLoaded)
          for (final f in state.folders) f.id: f.displayName,
      };

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ColoredBox(
      color: c.surfaceBase,
      child: MultiBlocListener(
        listeners: [
          BlocListener<FolderListBloc, FolderListState>(
            listener: (context, state) {
              final names = _folderNamesOf(state);
              if (!mapEquals(names, _folderNames)) {
                setState(() => _folderNames = names);
              }
            },
          ),
          BlocListener<EmailListBloc, EmailListState>(
            listenWhen: (prev, curr) {
              // Clear selection when the folder changes
              final prevId =
                  prev is EmailListLoaded ? prev.currentFolderId : null;
              final currId =
                  curr is EmailListLoaded ? curr.currentFolderId : null;
              return currId != null && prevId != currId;
            },
            listener: (context, state) => _clearSelection(),
          ),
          // An action that failed while the folder is still on screen — the
          // list itself is fine, so this is a snack bar rather than
          // [EmailListError]. Compared on the whole value, not just the text:
          // the sequence is what makes the same failure twice in a row two
          // reports (see [EmailListActionFailure]).
          BlocListener<EmailListBloc, EmailListState>(
            listenWhen: (prev, curr) {
              final p = prev is EmailListLoaded ? prev.actionFailure : null;
              final c = curr is EmailListLoaded ? curr.actionFailure : null;
              return c != null && c != p;
            },
            listener: (context, state) {
              final failure = (state as EmailListLoaded).actionFailure!;
              showErrorSnackBar(context, failure.message);
            },
          ),
        ],
        child: Column(
          children: [
            BlocBuilder<EmailListBloc, EmailListState>(
              buildWhen: (prev, curr) {
                final p = prev is EmailListLoaded ? prev : null;
                final c = curr is EmailListLoaded ? curr : null;
                return p?.isLoadingFresh != c?.isLoadingFresh ||
                    p?.isSearchMode != c?.isSearchMode ||
                    p?.activeSearchQuery != c?.activeSearchQuery;
              },
              builder: (context, state) {
                final isLoadingFresh =
                    state is EmailListLoaded && state.isLoadingFresh;
                final isSearchMode =
                    state is EmailListLoaded && state.isSearchMode;
                final hasSelection = !isSearchMode &&
                    (_selectedEmailIds.isNotEmpty ||
                        widget.selectedEmailId != null);
                // Only touch's long-press selection trades Compose for these:
                // [hasSelection] is also true with a message merely open.
                final isTouchSelecting = _isTouch &&
                    _isMultiSelectMode &&
                    _selectedEmailIds.isNotEmpty;
                // A desktop Cmd/Shift-click selection adds Forward beside
                // Compose; Move is the drag onto the folder panel.
                final isDesktopSelecting =
                    _isDesktop && _selectedEmailIds.isNotEmpty;
                return _ListHeader(
                  folderName: widget.folderName,
                  isLoadingFresh: isLoadingFresh,
                  isSearchMode: isSearchMode,
                  searchController: _searchController,
                  onSearchSubmit: _submitSearch,
                  onSearchClear: _clearSearch,
                  onCompose: _openComposeWindow,
                  showCompose: !isTouchSelecting,
                  onForward: isTouchSelecting
                      ? _forwardSelectedAsAttachments
                      : isDesktopSelecting
                          ? _forwardSelectionInComposeWindow
                          : null,
                  isForwarding: _isForwarding,
                  onMove: isTouchSelecting ? _moveSelected : null,
                  onBack: widget.onBack,
                  onRefresh: () {
                    context
                        .read<EmailListBloc>()
                        .add(const EmailListRefreshRequested());
                    context
                        .read<FolderListBloc>()
                        .add(const FolderListLoadRequested());
                  },
                  onDelete: hasSelection ? _deleteSelection : null,
                  onReportJunk: hasSelection ? _toggleJunkSelection : null,
                  onReportPhishing:
                      hasSelection ? _reportPhishingSelection : null,
                  isJunkFolder: _isJunkFolder,
                  onMarkUnread: hasSelection ? _markUnreadSelection : null,
                );
              },
            ),
            const _FocusBanner(),
            Divider(height: 1, color: c.separator),
            Expanded(
              child: Focus(
                focusNode: _listFocusNode,
                child: BlocBuilder<EmailListBloc, EmailListState>(
                  builder: (context, state) {
                    return switch (state) {
                      EmailListInitial() => const _EmptyStateView(
                          message: 'Select a folder to view emails',
                        ),
                      EmailListLoading() => Center(
                          child: CircularProgressIndicator(
                            color: AppColors.accent,
                            strokeWidth: 2,
                          ),
                        ),
                      EmailListLoaded(
                        :final emails,
                        :final isShowingFolder,
                        :final isLoadingMore,
                        :final expandedConversationIds,
                        :final spamEmailIds,
                        :final activeSearchQuery,
                        :final focusedResults,
                      ) =>
                        emails.isEmpty
                            ? _pullToRefresh(_EmptyStateView(
                                message: activeSearchQuery != null ||
                                        focusedResults != null
                                    ? 'No results found'
                                    : 'No emails here',
                              ))
                            : _EmailListView(
                                emails: emails,
                                folderNames: _folderNames,
                                // Only a folder listing may suppress the
                                // label for its own folder. Search results and
                                // a focused thread are drawn from across the
                                // mailbox, so every row there names its folder
                                // — a hit from Archive would otherwise be
                                // silently taken for one in whatever folder is
                                // still selected in the panel behind it.
                                currentFolder:
                                    isShowingFolder ? widget.folder : null,
                                selfAddress: _selfAddress,
                                anchorOnSelf: _anchorOnSelf,
                                isLoadingMore: isLoadingMore,
                                onRefresh: _isTouch ? _refreshAndSettle : null,
                                selectedEmailId: widget.selectedEmailId,
                                selectedEmailIds: _selectedEmailIds,
                                cursorEmailId: _selectedEmailIds.isNotEmpty
                                    ? _cursorId
                                    : null,
                                rowContexts: _rowContexts,
                                showCheckboxes: _showCheckboxes,
                                scrollController: _scrollController,
                                onEmailTapped: _handleEmailTap,
                                onEmailLongPressed: _handleEmailLongPress,
                                onEmailDoubleTapped: widget.onEmailDoubleTapped,
                                expandedConversationIds: expandedConversationIds,
                                spamEmailIds: spamEmailIds,
                                isDesktop: _isDesktop,
                                flagFocusNode: _flagFocusNode,
                                ruleFocusNode: _ruleFocusNode,
                                onToggleConversation: (id) => context
                                    .read<EmailListBloc>()
                                    .add(EmailListToggleConversation(conversationId: id)),
                                onAutoSelectEmail: widget.onEmailSelected,
                              ),
                      EmailListError(:final message) =>
                        _ErrorView(message: message),
                    };
                  },
                ),
              ),
            ),
            // The counts need a folder; the shortcuts are wanted before one
            // has loaded too, so the footer stays for as long as either does.
            if (widget.folder != null || widget._hasViewShortcuts) ...[
              Divider(height: 1, color: c.separator),
              _FolderCountFooter(
                folder: widget.folder,
                shortcuts: widget._hasViewShortcuts
                    ? ViewShortcutButtons(
                        onCalendarTapped: widget.onCalendarTapped!,
                        onTasksTapped: widget.onTasksTapped!,
                        onAiTapped: widget.onAiTapped!,
                        onCommitmentsTapped: widget.onCommitmentsTapped!,
                        onChatTapped: widget.onChatTapped!,
                      )
                    : null,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Shown in place of the folder listing when the list has been narrowed to a
/// single conversation — e.g. after following a task's "View source email"
/// link — or to an AI assistant's result set. Without it there is nothing to
/// explain why the folder looks different, and no way back.
class _FocusBanner extends StatelessWidget {
  const _FocusBanner();

  /// (icon, title, the event that dismisses it), or null for a folder listing.
  static (IconData, String, EmailListEvent)? _focusOf(EmailListState s) {
    if (s is! EmailListLoaded) return null;
    if (s.focusedThreadSubject case final subject?) {
      return (
        Icons.forum_outlined,
        subject.isEmpty ? 'Conversation' : subject,
        const EmailListThreadFocusCleared(),
      );
    }
    if (s.focusedResults case final results?) {
      return (
        Icons.auto_awesome_outlined,
        'AI: ${results.title}',
        const EmailListResultsFocusCleared(),
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<EmailListBloc, EmailListState>(
      buildWhen: (prev, curr) => _focusOf(prev) != _focusOf(curr),
      builder: (context, state) {
        final focus = _focusOf(state);
        if (focus == null) return const SizedBox.shrink();
        final (icon, title, clear) = focus;

        final c = context.colors;
        return Container(
          color: AppColors.accent.withValues(alpha: 0.12),
          padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
          child: Row(
            children: [
              Icon(icon, size: touchIcon(14), color: AppColors.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(Icons.close, size: touchIcon(14), color: c.textMuted),
                tooltip: 'Back to folder',
                padding: EdgeInsets.zero,
                constraints: BoxConstraints(
                  minWidth: touchTarget(24),
                  minHeight: touchTarget(24),
                ),
                onPressed: () => context.read<EmailListBloc>().add(clear),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Flat list item types
// ---------------------------------------------------------------------------

sealed class _ListItem {}

class _SingleEmailItem extends _ListItem {
  _SingleEmailItem({
    required this.email,
    this.isChild = false,
    this.isDuplicate = false,
  });
  final Email email;
  final bool isChild;

  /// True for the child row that repeats the thread header's own message, so it
  /// can be drawn as the echo it is. It carries the header's id, so it is the
  /// same message for every purpose but drawing — see [_isNavigable].
  final bool isDuplicate;
}

class _ConversationHeaderItem extends _ListItem {
  _ConversationHeaderItem({
    required this.conversationId,
    required this.anchorEmail,
    required this.allEmailIds,
    required this.totalCount,
    required this.isExpanded,
    required this.hasUnread,
  });
  final String conversationId;

  /// The message the row shows — see [EmailConversation.anchor].
  final Email anchorEmail;
  final List<String> allEmailIds;
  final int totalCount;
  final bool isExpanded;
  final bool hasUnread;
}

List<_ListItem> _buildListItems(
  List<Email> emails,
  Set<String> expandedIds, {
  String? selfAddress,
  bool anchorOnSelf = false,
}) {
  final conversations = groupIntoConversations(
    emails,
    selfAddress: selfAddress,
    anchorOnSelf: anchorOnSelf,
  );
  final items = <_ListItem>[];

  for (final conv in conversations) {
    if (conv.emails.length == 1) {
      items.add(_SingleEmailItem(email: conv.emails.first));
    } else {
      final isExpanded = expandedIds.contains(conv.id);
      items.add(_ConversationHeaderItem(
        conversationId: conv.id,
        anchorEmail: conv.anchor,
        allEmailIds: conv.emails.map((e) => e.id).toList(),
        totalCount: conv.emails.length,
        isExpanded: isExpanded,
        hasUnread: conv.hasUnread,
      ));
      if (isExpanded) {
        for (final email in conv.expandedEmails) {
          items.add(_SingleEmailItem(
            email: email,
            isChild: true,
            isDuplicate: conv.isAnchor(email),
          ));
        }
      }
    }
  }

  return items;
}

/// Whether a row is one the selection may land *on*.
///
/// A thread's repeat of its own anchor is not: it holds the same id as the
/// header, so stepping onto it would select what is already selected and then
/// bounce straight back to the header on the next press.
bool _isNavigable(_ListItem item) =>
    item is! _SingleEmailItem || !item.isDuplicate;

/// The next navigable index [step] away from [from], or -1 if the list runs out.
int _stepIndex(List<_ListItem> items, int from, int step) {
  for (var i = from + step; i >= 0 && i < items.length; i += step) {
    if (_isNavigable(items[i])) return i;
  }
  return -1;
}

int _rowIndexOfEmail(List<_ListItem> items, String emailId) =>
    items.indexWhere((item) => switch (item) {
          _SingleEmailItem(:final email, :final isDuplicate) =>
            !isDuplicate && email.id == emailId,
          _ConversationHeaderItem(:final anchorEmail) =>
            anchorEmail.id == emailId,
        });

Email _emailOfItem(_ListItem item) => switch (item) {
      _SingleEmailItem(email: final e) => e,
      _ConversationHeaderItem(anchorEmail: final e) => e,
    };

Email? _findNextEmail(List<_ListItem> items, String emailId) {
  final index = _rowIndexOfEmail(items, emailId);
  if (index == -1) return null;
  var nextIndex = _stepIndex(items, index, 1);
  if (nextIndex == -1) nextIndex = _stepIndex(items, index, -1);
  if (nextIndex == -1) return null;
  return _emailOfItem(items[nextIndex]);
}

// ---------------------------------------------------------------------------
// Widgets
// ---------------------------------------------------------------------------

/// Records a built row's context under its email id in [registry] for as long
/// as the row is built — the list builds rows lazily, so this is the only way
/// to find one to scroll to.
class _RowContext extends StatefulWidget {
  const _RowContext({
    required this.id,
    required this.registry,
    required this.child,
  });

  final String id;
  final Map<String, BuildContext> registry;
  final Widget child;

  @override
  State<_RowContext> createState() => _RowContextState();
}

class _RowContextState extends State<_RowContext> {
  @override
  void initState() {
    super.initState();
    widget.registry[widget.id] = context;
  }

  @override
  void didUpdateWidget(_RowContext oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id) {
      _unregister(oldWidget.id);
      widget.registry[widget.id] = context;
    }
  }

  @override
  void dispose() {
    _unregister(widget.id);
    super.dispose();
  }

  // Only if it is still ours: a row rebuilt under a new key registers before
  // the old one is disposed.
  void _unregister(String id) {
    if (widget.registry[id] == context) widget.registry.remove(id);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _ListHeader extends StatelessWidget {
  const _ListHeader({
    required this.folderName,
    required this.onRefresh,
    required this.isLoadingFresh,
    required this.isSearchMode,
    required this.searchController,
    required this.onSearchSubmit,
    required this.onSearchClear,
    required this.onCompose,
    this.showCompose = true,
    this.onForward,
    this.isForwarding = false,
    this.onMove,
    this.onBack,
    this.onDelete,
    this.onReportJunk,
    this.onReportPhishing,
    this.isJunkFolder = false,
    this.onMarkUnread,
  });

  final String folderName;
  final VoidCallback onRefresh;
  final bool isLoadingFresh;
  final bool isSearchMode;
  final TextEditingController searchController;
  final ValueChanged<String> onSearchSubmit;
  final VoidCallback onSearchClear;
  final VoidCallback onCompose;

  /// False while selecting on touch, where [onForward] and [onMove] take
  /// Compose's place.
  final bool showCompose;

  /// Forwards the selection as `.eml` attachments — on touch or the desktop,
  /// whenever rows are selected.
  final VoidCallback? onForward;
  final bool isForwarding;
  final VoidCallback? onMove;
  final VoidCallback? onBack;
  final VoidCallback? onDelete;
  /// Reports the selection as junk — or, in the Junk folder, as not junk.
  final VoidCallback? onReportJunk;

  /// Reports the selection as phishing. Offered from the same button's
  /// dropdown on desktop; see [ReportJunkButton].
  final VoidCallback? onReportPhishing;
  final bool isJunkFolder;
  final VoidCallback? onMarkUnread;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (isSearchMode) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 13, 8, 13),
        child: Row(
          children: [
            Icon(Icons.search, size: touchIcon(16), color: c.textMuted),
            const SizedBox(width: 6),
            Expanded(
              child: TextField(
                controller: searchController,
                autofocus: true,
                onSubmitted: onSearchSubmit,
                style: TextStyle(fontSize: 14, color: c.textPrimary),
                decoration: InputDecoration(
                  hintText: 'Search mail — from: to: subject: body: has:attachment',
                  hintStyle: TextStyle(fontSize: 13, color: c.textMuted),
                  border: InputBorder.none,
                  isDense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
            ),
            if (isLoadingFresh) ...[
              const SizedBox(width: 4),
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 1.5,
                  color: c.textMuted,
                ),
              ),
              const SizedBox(width: 4),
            ],
            TextButton(
              onPressed: onSearchClear,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: Size(0, touchTarget(0)),
                tapTargetSize: isTouchPlatform
                    ? MaterialTapTargetSize.padded
                    : MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                'Cancel',
                style: TextStyle(fontSize: 13, color: c.textMuted),
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      // Tighter side gutters on touch: the 48 px targets already carry their own
      // breathing room, and with six of them plus a refresh spinner this row has
      // barely 320 px to work with.
      padding: EdgeInsets.all(isTouchPlatform ? 4 : 8),
      child: Row(
        children: [
          if (onBack != null)
            IconButton(
              icon: Icon(Icons.arrow_back_ios_new_rounded,
                  size: touchIcon(18), color: c.textMuted),
              tooltip: 'Back',
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: touchTarget(32),
                minHeight: touchTarget(32),
              ),
              onPressed: onBack,
            ),
          // The folder name yields before the buttons do: with six 48 px touch
          // targets in this row a long name is what would otherwise push the
          // trailing actions off a narrow phone.
          Expanded(
            // Stack rather than a flex sibling: the spinner then centres on
            // the whole title area regardless of the folder name's width,
            // instead of splitting flex space with the text and drifting off
            // to whichever side has room.
            child: Stack(
              alignment: Alignment.center,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Padding(
                        padding: EdgeInsets.only(left: onBack != null ? 0 : 8),
                        child: Text(
                          folderName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: isTouchPlatform ? 18 : 15,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.3,
                          ),
                        ),
                      ),
                    ),
                    if (!isTouchPlatform)
                      IconButton(
                        icon: Icon(Icons.refresh_rounded,
                            size: touchIcon(20), color: c.textMuted),
                        tooltip: 'Refresh',
                        padding: EdgeInsets.zero,
                        constraints: BoxConstraints(
                          minWidth: touchTarget(32),
                          minHeight: touchTarget(32),
                        ),
                        onPressed: onRefresh,
                      ),
                  ],
                ),
                if (isLoadingFresh)
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.5,
                      color: c.textMuted,
                    ),
                  ),
              ],
            ),
          ),
          if (showCompose)
            IconButton(
              icon: Icon(Icons.edit_square,
                  size: touchIcon(20), color: c.textMuted),
              tooltip: 'Compose',
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: touchTarget(32),
                minHeight: touchTarget(32),
              ),
              onPressed: onCompose,
            ),
          if (onForward != null)
            IconButton(
              icon: isForwarding
                  ? SizedBox(
                      width: touchIcon(16),
                      height: touchIcon(16),
                      child: CircularProgressIndicator(
                        strokeWidth: 1.5,
                        color: c.textMuted,
                      ),
                    )
                  : Icon(Icons.forward_rounded,
                      size: touchIcon(20), color: c.textMuted),
              tooltip: 'Forward as attachment',
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: touchTarget(32),
                minHeight: touchTarget(32),
              ),
              onPressed: isForwarding ? null : onForward,
            ),
          if (onMove != null)
            IconButton(
              icon: Icon(Icons.drive_file_move_outlined,
                  size: touchIcon(20), color: c.textMuted),
              tooltip: 'Move to folder',
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: touchTarget(32),
                minHeight: touchTarget(32),
              ),
              onPressed: onMove,
            ),
          if (onMarkUnread != null)
            IconButton(
              icon: Icon(Icons.mark_email_unread_outlined,
                  size: touchIcon(20), color: c.textMuted),
              tooltip: 'Mark as unread',
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: touchTarget(32),
                minHeight: touchTarget(32),
              ),
              onPressed: onMarkUnread,
            ),
          if (onReportJunk != null)
            ReportJunkButton(
              isJunkFolder: isJunkFolder,
              color: c.textMuted,
              onReportJunk: onReportJunk!,
              onNotJunk: onReportJunk!,
              onReportPhishing: onReportPhishing ?? onReportJunk!,
            ),
          if (onDelete != null)
            IconButton(
              icon: Icon(Icons.delete_outline_rounded,
                  size: touchIcon(20), color: c.textMuted),
              tooltip: 'Delete selected',
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: touchTarget(32),
                minHeight: touchTarget(32),
              ),
              onPressed: onDelete,
            ),
        ],
      ),
    );
  }
}

void _createTaskFromEmail(BuildContext context, Email email, {DateTime? dueDate}) {
  final tasksState = context.read<TasksBloc>().state;
  if (tasksState is! TasksLoaded) return;
  final title = email.subject.isNotEmpty ? email.subject : email.from.displayName;
  // Fold the conversation-link marker straight into the notes at creation
  // time. NightMail intercepts it to reopen the source email's thread; every
  // provider stores it verbatim, so no follow-up patch is needed.
  final header = _emailNotesHeader(email);
  final marker = TaskEmailLink.marker(email.id);
  final notes = header.isEmpty ? marker : '$header\n\n$marker';
  context.read<TasksBloc>().add(TaskCreationRequested(
    listId: tasksState.selectedListId,
    title: title,
    body: notes,
    dueDate: dueDate ?? addBusinessDays(DateTime.now(), 3),
    emailId: email.id,
    emailSubject: email.subject,
  ));
}

/// Correspondents for the top of a task's notes. Written at creation time so
/// they sit above the email link/attachment marker appended afterwards.
String _emailNotesHeader(Email email) {
  final lines = <String>[];
  final from = _formatAddress(email.from);
  if (from.isNotEmpty) lines.add('From: $from');
  final to = email.toRecipients
      .map(_formatAddress)
      .where((a) => a.isNotEmpty)
      .join(', ');
  if (to.isNotEmpty) lines.add('To: $to');
  return lines.join('\n');
}

String _formatAddress(EmailAddress a) {
  final name = a.name?.trim() ?? '';
  final address = a.address.trim();
  // Notes lead with names only; fall back to the address when no distinct
  // display name is available.
  if (name.isNotEmpty && name != address) return name;
  return address;
}

class _EmailListView extends StatelessWidget {
  const _EmailListView({
    required this.emails,
    required this.selfAddress,
    required this.anchorOnSelf,
    required this.isLoadingMore,
    required this.selectedEmailId,
    required this.selectedEmailIds,
    required this.showCheckboxes,
    required this.scrollController,
    required this.rowContexts,
    required this.onEmailTapped,
    required this.expandedConversationIds,
    required this.onToggleConversation,
    required this.isDesktop,
    this.folderNames = const {},
    this.currentFolder,
    this.spamEmailIds = const {},
    this.onEmailLongPressed,
    this.onEmailDoubleTapped,
    this.onAutoSelectEmail,
    this.flagFocusNode,
    this.ruleFocusNode,
    this.onRefresh,
    this.cursorEmailId,
  });

  final List<Email> emails;

  /// Set on touch platforms: the list can be pulled down to refresh.
  final Future<void> Function()? onRefresh;

  /// The account's own address — see [_EmailListPanelState._selfAddress].
  final String? selfAddress;

  /// See [_EmailListPanelState._anchorOnSelf].
  final bool anchorOnSelf;

  /// Folder id to display name, for the bracketed folder each row carries.
  /// See [emailFolderLabel].
  final Map<String, String> folderNames;

  /// The folder being listed, which answers for every row that really is in it
  /// — including the ones the folder tree has no entry for.
  final EmailFolder? currentFolder;
  final bool isLoadingMore;
  final String? selectedEmailId;
  final Set<String> selectedEmailIds;

  /// The keyboard cursor's row while a multi-selection is up; it takes the
  /// selection border from the open message's row. See
  /// [_EmailListPanelState._cursorId].
  final String? cursorEmailId;

  /// Filled with every built row, for [_EmailListPanelState._revealRow].
  final Map<String, BuildContext> rowContexts;
  final bool showCheckboxes;
  final bool isDesktop;
  final ScrollController scrollController;
  final void Function(Email email, int index) onEmailTapped;
  final void Function(Email email, int index)? onEmailLongPressed;
  final ValueChanged<Email>? onEmailDoubleTapped;
  final Set<String> expandedConversationIds;
  final Set<String> spamEmailIds;
  final FocusNode? flagFocusNode;
  final FocusNode? ruleFocusNode;
  final ValueChanged<String> onToggleConversation;
  final ValueChanged<Email>? onAutoSelectEmail;

  @override
  Widget build(BuildContext context) {
    final tasksState = context.watch<TasksBloc>().state;
    // Not read — watched so a flag turns red when its task goes overdue at the
    // day boundary: the overdue count moves then, and nothing in TasksBloc does.
    context.watch<OverdueTasksCubit>();
    final taskFlags = tasksState is TasksLoaded
        ? emailTaskFlags(tasksState.tasks)
        : const <String, EmailTaskFlag>{};
    final items = _buildListItems(
      emails,
      expandedConversationIds,
      selfAddress: selfAddress,
      anchorOnSelf: anchorOnSelf,
    );
    final list = ListView.builder(
      controller: scrollController,
      // Always scrollable so a short list can still be pulled to refresh.
      physics: onRefresh != null
          ? const AlwaysScrollableScrollPhysics()
          : null,
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: items.length + (isLoadingMore ? 1 : 0),
      itemBuilder: (context, i) {
        if (i == items.length) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Center(
              child: CircularProgressIndicator(
                  color: AppColors.accent, strokeWidth: 2),
            ),
          );
        }
        final item = items[i];
        if (item is _SingleEmailItem) {
          final email = item.email;
          final isChild = item.isChild;
          void onDelete() {
            if (email.id == selectedEmailId) {
              final nextEmail = _findNextEmail(items, email.id);
              if (nextEmail != null) {
                onAutoSelectEmail?.call(nextEmail);
              } else {
                context.read<EmailDetailBloc>().add(const EmailDetailCleared());
                context.read<HomeCubit>().clearEmail();
              }
            }
            context.read<EmailListBloc>().add(EmailListEmailDeleted(emailId: email.id));
          }
          void onFlag(DateTime? date) => _createTaskFromEmail(context, email, dueDate: date);
          final isSelected = email.id == selectedEmailId;
          final isDuplicate = item.isDuplicate;
          final row = EmailListItem(
            // The echo of the header's own message shares that message's id, so
            // it needs a key of its own or the two rows collide.
            key: ValueKey(isDuplicate ? 'echo_${email.id}' : 'item_${email.id}'),
            email: email,
            isDesktop: isDesktop,
            isDuplicate: isDuplicate,
            showRecipients: showsRecipients(
              email,
              outgoingFolder: anchorOnSelf,
              selfAddress: selfAddress,
            ),
            isSelected: isSelected,
            isCursor: cursorEmailId == null ? null : email.id == cursorEmailId,
            isMultiSelected: selectedEmailIds.contains(email.id),
            showCheckbox: showCheckboxes,
            indent: isChild ? 20.0 : 0.0,
            isSpam: spamEmailIds.contains(email.id),
            folderLabel: emailFolderLabel(
              email,
              folderNames: folderNames,
              currentFolder: currentFolder,
            ),
            onTap: () => onEmailTapped(email, i),
            onDoubleTap: onEmailDoubleTapped != null ? () => onEmailDoubleTapped!(email) : null,
            onLongPress: () => onEmailLongPressed?.call(email, i),
            onCreateRule: () => showNewRuleForEmail(
              context,
              email,
              list: context.read<EmailListBloc>(),
            ),
            onFlag: onFlag,
            taskFlag: EmailTaskFlag.of(email.id, taskFlags),
            // Withheld from the echo along with the buttons they drive: one
            // FocusNode cannot be attached to two widgets at once, and the
            // header row is already holding these.
            flagFocusNode: isSelected && !isDuplicate ? flagFocusNode : null,
            ruleFocusNode: isSelected && !isDuplicate ? ruleFocusNode : null,
          );
          // The echo stays out of the registry: it carries the header's id.
          final child = isDuplicate
              ? row
              : _RowContext(id: email.id, registry: rowContexts, child: row);
          // The echo is a marker of where the header's message sits in the
          // order, not a second copy to act on — dragging or swiping it would
          // be acting on the row above.
          if (isDuplicate) return child;
          if (isDesktop) {
            return _DraggableEmailItem(
              key: ValueKey('drag_${email.id}'),
              emailIds: [email.id],
              // A *top-level* single row is a one-message thread, so the drag is
              // thread-scoped like the conversation header's — which is what
              // lets a move fall back to the thread-level removal when the
              // message turns out not to be in this folder (see
              // [EmailListBloc._onEmailsMoved]). A **child** row must not carry
              // one: it is an individual message inside an expanded thread, and
              // dragging the thread's copy in Sent out of the Inbox has to stay
              // the no-op it is rather than filing the whole thread away.
              conversationId: isChild ? null : email.conversationId,
              selectedEmailIds: selectedEmailIds,
              dragLabel: email.subject.isNotEmpty ? email.subject : email.from.displayName,
              child: child,
            );
          }
          return _SwipeableEmailItem(
            key: ValueKey('swipe_${email.id}'),
            onDelete: onDelete,
            onFlag: onFlag,
            onMarkUnread: () => context.read<EmailListBloc>().add(
                  EmailListMarkReadRequested(emailId: email.id, isRead: false),
                ),
            isJunkFolder: isJunkMailFolder(currentFolder),
            onMarkJunk: () => context.read<EmailListBloc>().add(
                  isJunkMailFolder(currentFolder)
                      ? EmailListNotJunkReported(emailIds: [email.id])
                      : EmailListJunkReported(emailIds: [email.id]),
                ),
            onReportPhishing: isJunkMailFolder(currentFolder)
                ? null
                : () => _reportPhishingFromSwipe(context, [email.id]),
            child: child,
          );
        }
        // _ConversationHeaderItem
        final conv = item as _ConversationHeaderItem;
        void onConvDelete() {
          if (conv.anchorEmail.id == selectedEmailId) {
            final nextEmail = _findNextEmail(items, conv.anchorEmail.id);
            if (nextEmail != null) {
              onAutoSelectEmail?.call(nextEmail);
            } else {
              context.read<EmailDetailBloc>().add(const EmailDetailCleared());
              context.read<HomeCubit>().clearEmail();
            }
          }
          context.read<EmailListBloc>().add(
                EmailListConversationDeleted(
                    conversationId: conv.conversationId),
              );
        }
        void onConvFlag(DateTime? date) =>
            _createTaskFromEmail(context, conv.anchorEmail, dueDate: date);
        final isConvSelected = conv.anchorEmail.id == selectedEmailId;
        final convRow = _ConversationHeader(
          key: ValueKey('conv_${conv.conversationId}'),
          anchorEmail: conv.anchorEmail,
          totalCount: conv.totalCount,
          isExpanded: conv.isExpanded,
          hasUnread: conv.hasUnread,
          showRecipients: showsRecipients(
            conv.anchorEmail,
            outgoingFolder: anchorOnSelf,
            selfAddress: selfAddress,
          ),
          isDesktop: isDesktop,
          isSelected: isConvSelected,
          isCursor: cursorEmailId == null
              ? null
              : conv.anchorEmail.id == cursorEmailId,
          isMultiSelected: selectedEmailIds.contains(conv.anchorEmail.id),
          showCheckbox: showCheckboxes,
          folderLabel: emailFolderLabel(
            conv.anchorEmail,
            folderNames: folderNames,
            currentFolder: currentFolder,
          ),
          onTap: () => onEmailTapped(conv.anchorEmail, i),
          onLongPress: () => onEmailLongPressed?.call(conv.anchorEmail, i),
          onToggleExpand: () => onToggleConversation(conv.conversationId),
          onCreateRule: () => showNewRuleForEmail(
            context,
            conv.anchorEmail,
            list: context.read<EmailListBloc>(),
          ),
          onFlag: onConvFlag,
          taskFlag: EmailTaskFlag.ofAll(conv.allEmailIds, taskFlags),
          flagFocusNode: isConvSelected ? flagFocusNode : null,
          ruleFocusNode: isConvSelected ? ruleFocusNode : null,
        );
        final convChild = _RowContext(
          id: conv.anchorEmail.id,
          registry: rowContexts,
          child: convRow,
        );
        if (isDesktop) {
          return _DraggableEmailItem(
            key: ValueKey('drag_conv_${conv.conversationId}'),
            emailIds: conv.allEmailIds,
            conversationId: conv.conversationId,
            selectedEmailIds: selectedEmailIds,
            dragLabel: '${conv.totalCount} emails – ${conv.anchorEmail.subject}',
            child: convChild,
          );
        }
        return _SwipeableEmailItem(
          key: ValueKey('swipe_conv_${conv.conversationId}'),
          onDelete: onConvDelete,
          onFlag: onConvFlag,
          onMarkUnread: () => context.read<EmailListBloc>().add(
                EmailListMarkReadRequested(
                    emailId: conv.anchorEmail.id, isRead: false),
              ),
          isJunkFolder: isJunkMailFolder(currentFolder),
          onMarkJunk: () => context.read<EmailListBloc>().add(
                isJunkMailFolder(currentFolder)
                    ? EmailListNotJunkReported(emailIds: conv.allEmailIds)
                    : EmailListJunkReported(emailIds: conv.allEmailIds),
              ),
          onReportPhishing: isJunkMailFolder(currentFolder)
              ? null
              : () => _reportPhishingFromSwipe(context, conv.allEmailIds),
          child: convChild,
        );
      },
    );
    final refresh = onRefresh;
    if (refresh == null) return list;
    // No visible spinner: the gesture still drives the refresh, but progress
    // is shown by the folder header's spinner rather than a second one
    // overlaying the top email.
    return RefreshIndicator.noSpinner(
      onRefresh: refresh,
      child: list,
    );
  }
}

class _ConversationHeader extends StatefulWidget {
  const _ConversationHeader({
    super.key,
    required this.anchorEmail,
    required this.totalCount,
    required this.isExpanded,
    required this.hasUnread,
    required this.isSelected,
    required this.onTap,
    required this.onToggleExpand,
    this.isCursor,
    required this.onCreateRule,
    required this.onFlag,
    this.isDesktop = true,
    this.isMultiSelected = false,
    this.showCheckbox = false,
    this.showRecipients = false,
    this.folderLabel,
    this.onLongPress,
    this.flagFocusNode,
    this.ruleFocusNode,
    this.taskFlag = EmailTaskFlag.none,
  });

  /// The message the row stands for — the thread's newest that the user did not
  /// send, not necessarily its newest. See [EmailConversation.anchor].
  final Email anchorEmail;
  final int totalCount;
  final bool isExpanded;
  final bool hasUnread;
  final bool isSelected;

  /// See [EmailListItem.isCursor].
  final bool? isCursor;
  final bool isMultiSelected;
  final bool showCheckbox;
  final bool isDesktop;

  /// See [EmailListItem.showRecipients].
  final bool showRecipients;

  /// The folder the anchor message lives in — see [emailFolderLabel].
  final String? folderLabel;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback onToggleExpand;

  /// Opens a new mail rule filled in from [anchorEmail].
  final VoidCallback onCreateRule;
  final void Function(DateTime? dueDate) onFlag;
  final FocusNode? flagFocusNode;
  final FocusNode? ruleFocusNode;

  /// The most urgent follow-up task open on any message in the thread.
  final EmailTaskFlag taskFlag;

  @override
  State<_ConversationHeader> createState() => _ConversationHeaderState();
}

class _ConversationHeaderState extends State<_ConversationHeader> {
  bool _isHovered = false;
  late final FocusNode _localFlagFn = FocusNode(skipTraversal: true);
  late final FocusNode _localRuleFn = FocusNode(skipTraversal: true);

  @override
  void dispose() {
    _localFlagFn.dispose();
    _localRuleFn.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final highlighted = widget.isSelected || widget.isMultiSelected;
    // Use a Stack so the chevron floats over the left margin without shifting
    // the email content — conversation rows stay pixel-aligned with single emails.
    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: Stack(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
              // Left padding is the gutter the expand chevron floats in, so it
              // grows with the chevron's touch target. EmailListItem matches it
              // to keep single emails aligned with conversation rows.
              padding: EdgeInsets.fromLTRB(touchIcon(12), 8, 12, 8),
              decoration: BoxDecoration(
                color: highlighted
                    ? c.selectionEmailBg
                    : _isHovered
                        ? c.hoverEmailBg
                        : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
                border: widget.isCursor ?? widget.isSelected
                    ? Border.all(color: c.selectionBorder)
                    : null,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AnimatedSize(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOut,
                    child: widget.showCheckbox
                        ? Padding(
                            padding: const EdgeInsets.only(right: 8, top: 2),
                            child: Icon(
                              widget.isMultiSelected
                                  ? Icons.check_circle_rounded
                                  : Icons.radio_button_unchecked_rounded,
                              size: touchIcon(18),
                              color:
                                  widget.isMultiSelected ? AppColors.accent : c.textMuted,
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                  // Unread dot
                  Padding(
                    padding: const EdgeInsets.only(top: 6, right: 8),
                    child: AnimatedOpacity(
                      opacity: widget.hasUnread ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 300),
                      child: Container(
                        width: 7,
                        height: 7,
                        decoration: const BoxDecoration(
                          color: AppColors.accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // See [EmailListItem]'s copy of this row for why the
                        // folder label needs the row's own width.
                        LayoutBuilder(builder: (context, constraints) {
                          return Row(
                            children: [
                              Expanded(
                                child: Text(
                                  emailListCorrespondent(widget.anchorEmail,
                                      showRecipients: widget.showRecipients),
                                  style: TextStyle(
                                    color: c.textPrimary,
                                    fontSize: 13,
                                    fontWeight: widget.hasUnread ? FontWeight.w600 : FontWeight.w400,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(
                                  color: c.badgeBg,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  '${widget.totalCount}',
                                  style: TextStyle(
                                    color: AppColors.accent,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              if (widget.folderLabel != null) ...[
                                const SizedBox(width: 4),
                                // Capped and non-flex for the same reason as
                                // [EmailListItem]'s: the sender is the row's only
                                // Expanded, and a long folder name laid out at its
                                // natural size would crowd it out.
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                      maxWidth: folderLabelMaxWidth(
                                          constraints.maxWidth)),
                                  child: Text(
                                    '[${widget.folderLabel}]',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: c.textTertiary,
                                      fontSize: 11,
                                      fontWeight: widget.hasUnread
                                          ? FontWeight.w500
                                          : FontWeight.w400,
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(width: 4),
                              Text(
                                formatEmailDate(widget.anchorEmail.receivedDateTime),
                                style: TextStyle(
                                  color: c.textTertiary,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                            ],
                          );
                        }),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                widget.anchorEmail.subject,
                                style: TextStyle(
                                  color: c.textSecondary,
                                  fontSize: 12,
                                  fontWeight: widget.hasUnread ? FontWeight.w500 : FontWeight.w400,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (widget.anchorEmail.hasAttachments)
                              Padding(
                                padding: const EdgeInsets.only(left: 4),
                                child: Icon(
                                  Icons.attach_file_rounded,
                                  size: touchIcon(12),
                                  color: c.textMuted,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          widget.anchorEmail.bodyPreview,
                          style: TextStyle(
                            color: c.textTertiary,
                            fontSize: 11,
                            height: 1.3,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  if (widget.isDesktop) ...[
                    const SizedBox(width: 4),
                    Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        FlagIconButton(
                          focusNode: widget.flagFocusNode ?? _localFlagFn,
                          color: widget.taskFlag.color(c.textMuted),
                          filled: widget.taskFlag != EmailTaskFlag.none,
                          onTap: () => widget.onFlag(null),
                          onSchedule: (date) => widget.onFlag(date),
                        ),
                        const SizedBox(height: 2),
                        _ActionIcon(
                          icon: Icons.rule_rounded,
                          tooltip: 'Create a rule',
                          color: c.textMuted,
                          focusNode: widget.ruleFocusNode ?? _localRuleFn,
                          onTap: widget.onCreateRule,
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          // Chevron sits inside the highlight's left padding, aligned with the highlight edge
          Positioned(
            left: 8,
            top: 0,
            bottom: 0,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onToggleExpand,
              child: SizedBox(
                // A finger needs the whole strip; a pointer only the glyph.
                width: touchTarget(12),
                child: Center(
                  child: Icon(
                    widget.isExpanded
                        ? Icons.expand_more_rounded
                        : Icons.chevron_right_rounded,
                    size: touchIcon(12),
                    color: c.textMuted,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}


class _EmptyStateView extends StatelessWidget {
  const _EmptyStateView({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Text(
        message,
        style: TextStyle(color: c.textDimmed, fontSize: 13),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline_rounded, color: c.textMuted, size: 32),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: c.textMuted, fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionIcon extends StatelessWidget {
  const _ActionIcon({
    required this.icon,
    required this.color,
    required this.onTap,
    this.tooltip,
    this.focusNode,
  });

  final IconData icon;
  final String? tooltip;
  final Color color;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      focusNode: focusNode,
      icon: Icon(icon, size: 15, color: color),
      tooltip: tooltip,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
      onPressed: onTap,
    );
  }
}

class _DraggableEmailItem extends StatelessWidget {
  const _DraggableEmailItem({
    super.key,
    required this.emailIds,
    required this.dragLabel,
    required this.child,
    this.selectedEmailIds = const {},
    this.conversationId,
  });

  final List<String> emailIds;
  final Set<String> selectedEmailIds;
  final String dragLabel;
  final Widget child;
  final String? conversationId;

  EmailDragData get _effectiveDragData {
    if (selectedEmailIds.isNotEmpty && emailIds.any(selectedEmailIds.contains)) {
      // Multi-select drag — user chose specific emails, ignore conversationId
      return EmailDragData(emailIds: List.of(selectedEmailIds));
    }
    return EmailDragData(emailIds: emailIds, conversationId: conversationId);
  }

  @override
  Widget build(BuildContext context) {
    final dragData = _effectiveDragData;
    return Draggable<EmailDragData>(
      data: dragData,
      feedback: _DragFeedback(count: dragData.emailIds.length),
      childWhenDragging: Opacity(opacity: 0.4, child: child),
      child: child,
    );
  }
}

class _DragFeedback extends StatelessWidget {
  const _DragFeedback({required this.count});
  final int count;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: AppColors.accent,
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: AppColors.accent.withValues(alpha: 0.4),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.mail_outline_rounded, size: 13, color: Colors.white),
            const SizedBox(width: 5),
            Text(
              count == 1 ? 'Move 1 email' : 'Move $count emails',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The swipe's *Report phishing*: the consent [ensurePhishingReportAccess]
/// asks for first, then the same list event the toolbar's menu sends.
Future<void> _reportPhishingFromSwipe(
    BuildContext context, List<String> emailIds) async {
  if (!await ensurePhishingReportAccess(context) || !context.mounted) return;
  context
      .read<EmailListBloc>()
      .add(EmailListPhishingReported(emailIds: emailIds));
}

class _SwipeableEmailItem extends StatefulWidget {
  const _SwipeableEmailItem({
    super.key,
    required this.child,
    required this.onDelete,
    required this.onFlag,
    required this.onMarkUnread,
    required this.onMarkJunk,
    this.onReportPhishing,
    this.isJunkFolder = false,
  });

  final Widget child;
  final VoidCallback onDelete;
  final void Function(DateTime?) onFlag;
  final VoidCallback onMarkUnread;
  final VoidCallback onMarkJunk;

  /// Null in the Junk folder, where the tray offers *Not junk* and no
  /// phishing cell — for the reason [ReportJunkButton] gives.
  final VoidCallback? onReportPhishing;
  final bool isJunkFolder;

  @override
  State<_SwipeableEmailItem> createState() => _SwipeableEmailItemState();
}

class _SwipeableEmailItemState extends State<_SwipeableEmailItem>
    with SingleTickerProviderStateMixin {
  /// Four or five equal action cells (five when *Report phishing* is
  /// offered). Wide enough on a touch screen to seat a doubled glyph in each
  /// without cramping it.
  double get _actionWidth =>
      (widget.onReportPhishing == null ? 4 : 5) *
      (isTouchPlatform ? kTouchTargetSize : 40.0);

  /// The leading tray holds one cell.
  double get _leadingWidth => isTouchPlatform ? 2 * kTouchTargetSize : 80.0;

  /// Positive: the trailing tray is showing and the row has moved left.
  /// Negative: the leading tray is showing and the row has moved right.
  double _offset = 0.0;
  double _width = 0.0;
  bool _hapticFired = false;
  late AnimationController _snapController;
  late Animation<double> _snapAnim;

  /// How far a leading swipe has to travel to commit its action outright, as
  /// iOS Mail's does. Only the leading side commits: its one action is
  /// reversible. The trailing side, which carries Delete, always stops at the
  /// tray and waits for a tap — a full swipe there would be a destructive act
  /// with no undo behind it.
  double get _commitOffset => _width * 0.55;

  @override
  void initState() {
    super.initState();
    _snapController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
    )..addListener(() => setState(() => _offset = _snapAnim.value));
  }

  @override
  void dispose() {
    _snapController.dispose();
    super.dispose();
  }

  void _onDragUpdate(DragUpdateDetails d) {
    _snapController.stop();
    final next = (_offset - d.delta.dx).clamp(-_commitOffset, _actionWidth);
    // One tick as the leading swipe crosses into commit territory, so the
    // thumb knows the release will act rather than reveal.
    final inCommit = next <= -_commitOffset + 1;
    if (inCommit && !_hapticFired) {
      _hapticFired = true;
      HapticFeedback.mediumImpact();
    } else if (!inCommit) {
      _hapticFired = false;
    }
    setState(() => _offset = next);
  }

  void _onDragEnd(DragEndDetails d) {
    final velocity = -(d.primaryVelocity ?? 0);
    if (_offset <= -_commitOffset + 1) {
      widget.onMarkUnread();
      _snapTo(0);
      return;
    }
    final double target;
    if (_offset < 0) {
      target = (velocity < -300 || _offset < -_leadingWidth / 2)
          ? -_leadingWidth
          : 0.0;
    } else {
      target =
          (velocity > 300 || _offset > _actionWidth / 2) ? _actionWidth : 0.0;
    }
    if (target != 0 && isTouchPlatform) HapticFeedback.selectionClick();
    _snapTo(target);
  }

  void _snapTo(double target) {
    _hapticFired = false;
    _snapAnim = Tween<double>(begin: _offset, end: target)
        .animate(CurvedAnimation(parent: _snapController, curve: Curves.easeOut));
    _snapController
      ..reset()
      ..forward();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onHorizontalDragUpdate: _onDragUpdate,
      onHorizontalDragEnd: _onDragEnd,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          _width = w;
          return Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              Transform.translate(
                offset: Offset(-_offset, 0),
                child: SizedBox(width: w, child: widget.child),
              ),
              if (_offset > 0)
                Positioned(
                  left: w - _offset,
                  top: 0,
                  bottom: 0,
                  width: _actionWidth,
                  child: _buildActions(context),
                ),
              if (_offset < 0)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  // Stretches with the swipe past the tray, so the cell reads
                  // as the thing about to happen rather than a fixed button.
                  width: math.max(_leadingWidth, -_offset),
                  child: _buildLeadingAction(context),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildLeadingAction(BuildContext context) {
    final committing = _offset <= -_commitOffset + 1;
    return GestureDetector(
      onTap: () {
        widget.onMarkUnread();
        _snapTo(0);
      },
      child: Container(
        color: committing ? Colors.blue.shade800 : Colors.blue.shade600,
        alignment: Alignment.centerRight,
        padding: EdgeInsets.symmetric(horizontal: (_leadingWidth - touchIcon(22)) / 2),
        child: Icon(Icons.mark_email_unread_outlined,
            color: Colors.white, size: touchIcon(22)),
      ),
    );
  }

  Widget _buildActions(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: GestureDetector(
            onTap: () {
              widget.onMarkUnread();
              _snapTo(0);
            },
            child: Container(
              color: Colors.blue.shade600,
              alignment: Alignment.center,
              child: Icon(Icons.mark_email_unread_outlined,
                  color: Colors.white, size: touchIcon(22)),
            ),
          ),
        ),
        Expanded(
          child: GestureDetector(
            onTap: () {
              widget.onMarkJunk();
              _snapTo(0);
            },
            child: Container(
              color: Colors.orange.shade700,
              alignment: Alignment.center,
              child: Icon(
                  widget.isJunkFolder
                      ? Icons.report_off_outlined
                      : Icons.report_outlined,
                  color: Colors.white,
                  size: touchIcon(22)),
            ),
          ),
        ),
        if (widget.onReportPhishing case final onReportPhishing?)
          Expanded(
            child: GestureDetector(
              onTap: () {
                onReportPhishing();
                _snapTo(0);
              },
              child: Container(
                color: Colors.purple.shade600,
                alignment: Alignment.center,
                child: Icon(Icons.phishing,
                    color: Colors.white, size: touchIcon(22)),
              ),
            ),
          ),
        Expanded(
          child: GestureDetector(
            onTap: () {
              widget.onFlag(null);
              _snapTo(0);
            },
            child: Container(
              color: AppColors.accent,
              alignment: Alignment.center,
              child: Icon(Icons.flag_rounded,
                  color: Colors.white, size: touchIcon(22)),
            ),
          ),
        ),
        Expanded(
          child: GestureDetector(
            onTap: () {
              widget.onDelete();
              _snapTo(0);
            },
            child: Container(
              color: Colors.red.shade600,
              alignment: Alignment.center,
              child: Icon(Icons.delete_outline_rounded,
                  color: Colors.white, size: touchIcon(22)),
            ),
          ),
        ),
      ],
    );
  }
}

class _FolderCountFooter extends StatelessWidget {
  const _FolderCountFooter({required this.folder, this.shortcuts});

  /// Null until the folder has loaded, when only [shortcuts] draw.
  final EmailFolder? folder;

  /// The Calendar / Tasks / AI buttons, leading, on a phone.
  final Widget? shortcuts;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final folder = this.folder;
    final label = folder == null
        ? ''
        : folder.unreadItemCount > 0
            ? '${folder.unreadItemCount} unread · ${folder.totalItemCount} total'
            : '${folder.totalItemCount} total';
    final counts = Text(
      label,
      style: TextStyle(
        color: c.textBody,
        fontSize: 11,
      ),
    );
    final shortcuts = this.shortcuts;
    if (shortcuts == null) {
      return SizedBox(
        height: 28,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Center(child: counts),
        ),
      );
    }
    // The buttons lead, and the counts keep the centre of what is left so the
    // footer still reads as the count line it was, with the buttons alongside.
    return SizedBox(
      height: touchRowHeight(28),
      child: Padding(
        padding: const EdgeInsets.only(left: 8, right: 16),
        child: Row(
          children: [
            shortcuts,
            Expanded(child: Center(child: counts)),
          ],
        ),
      ),
    );
  }
}
