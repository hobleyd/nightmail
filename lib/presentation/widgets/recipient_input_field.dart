import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:html_view/html_view.dart';

import '../../core/platform/touch_metrics.dart';
import '../../core/theme/app_colors.dart';
import '../../domain/entities/contact_suggestion.dart';
import '../../domain/repositories/system_contacts_repository.dart';
import '../../domain/usecases/resolve_recipient_names.dart';
import '../../domain/usecases/search_contacts.dart';
import '../../injection_container.dart';
import 'anchored_dropdown.dart';

typedef RecipientDropAccepted =
    void Function(String address, String fromFieldId);

typedef _RecipientDrag = ({String address, String sourceFieldId});

/// Kept in the input on a touch screen so Backspace has something to delete.
///
/// A soft keyboard sends no key event for Backspace — iOS never does, and most
/// Android keyboards don't either — and on an empty field it changes no text,
/// so the field never hears about it. Without this, a tapped chip highlighted
/// and then nothing on the keyboard could remove it. Deleting this invisible
/// character is how the field learns Backspace was pressed on an input that
/// looks empty.
const _kBackspaceSentinel = '\u200B';

/// The narrowest the input is drawn on a touch screen, so there is somewhere
/// to long-press for Paste once chips fill the line. Sized to its text, it is
/// a caret's width wide.
const double _kTouchInputMinWidth = 96;

/// Chip-based multi-recipient input with contact typeahead.
///
/// Provide [accountId] to enable full search (sender cache + system contacts).
/// Provide [fieldId] and [onDropAccepted] to enable drag-and-drop between fields.
class RecipientInputField extends StatefulWidget {
  const RecipientInputField({
    super.key,
    required this.label,
    required this.recipients,
    required this.onChanged,
    this.labelWidth = 52,
    this.hintText,
    this.accountId,
    this.accountDomain,
    this.showInput = true,
    this.fieldId,
    this.onDropAccepted,
    this.onTabToNext,
    this.onTabToPrevious,
    this.chipBadgeBuilder,
    this.leading,
    this.onLabelTap,
    this.readOnly = false,
  }) : assert(
         fieldId == null || onDropAccepted != null,
         'onDropAccepted is required when fieldId is set',
       );

  final String label;
  final double labelWidth;
  final List<String> recipients;
  final ValueChanged<List<String>> onChanged;
  final String? hintText;
  final String? accountId;
  final String? accountDomain;
  final bool showInput;
  final String? fieldId;
  final RecipientDropAccepted? onDropAccepted;

  /// Called when Tab is pressed in the input with no suggestion dropdown
  /// open, so the caller can move focus to the next field in a fixed order
  /// instead of relying on default focus traversal.
  final VoidCallback? onTabToNext;

  /// Shift+Tab's counterpart to [onTabToNext]: the previous field in the
  /// caller's order. Null leaves Shift+Tab to default focus traversal, which
  /// still has to see the Shift — [onTabToNext] must never answer it.
  final VoidCallback? onTabToPrevious;

  /// Optional per-chip trailing marker, rendered inside the chip after the
  /// label. Return null for no marker. Lets a caller annotate a chip with
  /// state it owns (e.g. a meeting guest's acceptance tick) without this
  /// widget knowing anything about that state.
  final Widget? Function(String address)? chipBadgeBuilder;

  /// Drawn before the label, inside the [labelWidth] column — an expander
  /// icon, or a blank box the same width so this row's label lines up with
  /// a sibling row that has one.
  final Widget? leading;

  /// Makes the whole label cell (leading and text) a tap target.
  final VoidCallback? onLabelTap;

  /// Shows the recipients without letting them be changed: no input, no chip
  /// selection or drag. A chip's context menu still works, so an address can
  /// be copied out of a meeting the user did not organise — which an
  /// `AbsorbPointer` around the field would have swallowed along with the
  /// edits.
  final bool readOnly;

  bool get _showsInput => showInput && !readOnly;

  /// How long a lookup may take before the dropdown stops waiting for it.
  ///
  /// The read path is indexed local SQL (see
  /// `lib/infrastructure/contacts/CLAUDE.md`), so anything near this is a
  /// fault, not a slow answer. It exists so that a lookup that never comes
  /// back is written to the diagnostic log instead of leaving a dropdown that
  /// silently never opens — which is all the 2026-10-01 dead-typeahead report
  /// had to go on, with nothing recording which of search, result or overlay
  /// had failed.
  static const Duration searchTimeout = Duration(seconds: 5);

  @override
  State<RecipientInputField> createState() => RecipientInputFieldState();
}

class RecipientInputFieldState extends State<RecipientInputField> {
  int? _selectedIndex;
  final _inputController = TextEditingController();
  final _inputFocus = FocusNode();
  final _chipKeyFocus = FocusNode();

  final _layerLink = LayerLink();

  /// On the [CompositedTransformTarget], so the dropdown can measure where the
  /// input has ended up in the wrap and shift itself off the window edge.
  final _targetKey = GlobalKey();
  final _overlayController = OverlayPortalController();
  List<ContactSuggestion> _suggestions = [];
  int _suggestionIndex = -1;
  Timer? _searchDebounce;

  /// Incremented per dispatched search; a result is only applied if its id is
  /// still the latest, so out-of-order responses are dropped.
  int _searchRequestId = 0;
  bool _suppressNextFocusLoss = false;

  /// Whether this field currently holds [HtmlViewOverlayGuard]. The dropdown is
  /// an [OverlayPortal], not a [ModalRoute], so nothing else tells the compose
  /// body's native WebView2 to get out of the way — and on Windows that HWND
  /// always paints over Flutter, swallowing the list.
  bool _guardAcquired = false;

  /// What the input held after the last user edit, without the sentinel —
  /// tells Backspace on an empty input apart from a select-all-and-delete.
  String _lastTyped = '';

  @override
  void initState() {
    super.initState();
    _inputFocus.addListener(_onInputFocusChanged);
    _inputController.addListener(_keepCaretAfterSentinel);
    if (_usesSentinel) _resetInput();
    if (widget._showsInput && widget.accountId != null) {
      sl<SystemContactsRepository>().warmUp().catchError(
        (e) => debugPrint('[NightMail] contacts warmUp: $e'),
      );
    }
  }

  @override
  void didUpdateWidget(RecipientInputField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_selectedIndex != null && _selectedIndex! >= widget.recipients.length) {
      _selectedIndex = null;
    }
    // The sentinel only goes in once there is a chip to act on: while it is
    // there the hint, which only shows on an empty field, cannot. Deferred,
    // since changing the controller rebuilds the TextField mid-build.
    if (oldWidget.recipients.isEmpty != widget.recipients.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncSentinel();
      });
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _releaseGuard();
    _inputController.removeListener(_keepCaretAfterSentinel);
    _inputController.dispose();
    _inputFocus.removeListener(_onInputFocusChanged);
    _inputFocus.dispose();
    _chipKeyFocus.dispose();
    super.dispose();
  }

  void _onInputFocusChanged() {
    if (_inputFocus.hasFocus) return;
    if (_suppressNextFocusLoss) {
      _suppressNextFocusLoss = false;
      return;
    }
    _flushInput();
    _clearSuggestions();
  }

  void flush() => _flushInput();

  /// Closes the suggestion list. It is an [OverlayPortal], so it would stay
  /// on screen when the field is hidden without losing focus (the compose
  /// header folding on a phone).
  void dismissSuggestions() => _clearSuggestions();

  void requestFocus() => _inputFocus.requestFocus();

  bool get _usesSentinel =>
      isTouchPlatform && widget._showsInput && widget.recipients.isNotEmpty;

  /// The input's text as the user sees it. `trim()` does not strip the
  /// sentinel — U+200B is not whitespace — so every read goes through here.
  String get _typedText =>
      _inputController.text.replaceAll(_kBackspaceSentinel, '');

  /// Empties the input — down to the sentinel, where it is in use.
  void _resetInput() {
    _lastTyped = '';
    _inputController.value = _usesSentinel
        ? const TextEditingValue(
            text: _kBackspaceSentinel,
            selection: TextSelection.collapsed(offset: 1),
          )
        : TextEditingValue.empty;
  }

  void _syncSentinel() {
    final typed = _typedText;
    final wanted = _usesSentinel ? '$_kBackspaceSentinel$typed' : typed;
    if (_inputController.text == wanted) return;
    _inputController.value = TextEditingValue(
      text: wanted,
      selection: TextSelection.collapsed(offset: wanted.length),
    );
  }

  /// A tap on an input that looks empty can land the caret either side of a
  /// zero-width character, and Backspace from in front of it deletes nothing.
  void _keepCaretAfterSentinel() {
    final value = _inputController.value;
    if (value.text != _kBackspaceSentinel) return;
    if (value.selection == const TextSelection.collapsed(offset: 1)) return;
    _inputController.selection = const TextSelection.collapsed(offset: 1);
  }

  void _flushInput() {
    final text = _typedText.trim().replaceAll(',', '').replaceAll(';', '');
    if (text.isEmpty) return;
    widget.onChanged(List.from(widget.recipients)..add(text));
    _resetInput();
  }

  void _selectChip(int index) {
    // Focus has to land on the *TextField*, not on a bare FocusNode. The body
    // editor is a native WKWebView sitting beside Flutter's view as a plain
    // NSView, and while it is the window's firstResponder the OS delivers
    // every keystroke to it. Nothing in Flutter's focus system makes the
    // window change firstResponder — except the text input plugin, which
    // reasserts itself when a text field takes focus (html_view's own
    // WebKitView.swift says as much, from the other side). So selecting a chip
    // used to highlight it while Delete went on editing the message body.
    //
    // With no input to focus there is nothing that can claim the keyboard, and
    // the bare node is the best available.
    _flushInput();
    _clearSuggestions();
    setState(() => _selectedIndex = index);
    if (widget._showsInput) {
      // Android's Back hides the keyboard but leaves the input focused, and
      // focusing a focused node does nothing — so ask for the keyboard, or a
      // highlighted chip would have no Backspace to delete it with.
      if (isTouchPlatform && _inputFocus.hasFocus) {
        unawaited(SystemChannels.textInput.invokeMethod('TextInput.show'));
      }
      _inputFocus.requestFocus();
    } else {
      _chipKeyFocus.requestFocus();
    }
  }

  void _deleteSelected() {
    final idx = _selectedIndex;
    if (idx == null) return;
    widget.onChanged(List.from(widget.recipients)..removeAt(idx));
    setState(() => _selectedIndex = null);
    if (widget._showsInput) _inputFocus.requestFocus();
  }

  /// Backspace with nothing typed: deletes the highlighted chip, or
  /// highlights the last one so a second Backspace deletes it.
  void _backspaceOnEmptyInput() {
    if (_selectedIndex != null) {
      _deleteSelected();
    } else if (widget.recipients.isNotEmpty) {
      _selectChip(widget.recipients.length - 1);
    }
  }

  void _onTextChanged(String rawVal) {
    // Ahead of everything else, and of clearing the selection in particular:
    // this is the soft keyboard's Backspace, and it is acting on a chip.
    if (_usesSentinel && !rawVal.startsWith(_kBackspaceSentinel)) {
      final wasEmpty = _lastTyped.isEmpty;
      _syncSentinel();
      _lastTyped = _typedText;
      if (wasEmpty && _lastTyped.isEmpty) {
        _backspaceOnEmptyInput();
        return;
      }
    }
    final val = _typedText;
    _lastTyped = val;
    // Typing is not acting on a chip.
    if (_selectedIndex != null) setState(() => _selectedIndex = null);
    if (val.endsWith(',') || val.endsWith(';')) {
      _flushInput();
      _clearSuggestions();
      return;
    }
    _searchDebounce?.cancel();
    if (val.trim().isEmpty) {
      _clearSuggestions();
      return;
    }
    _searchDebounce = Timer(const Duration(milliseconds: 200), () async {
      if (!mounted) return;
      final query = _typedText.trim();
      if (query.isEmpty) return;
      // Cancelling the debounce timer does not cancel a search already
      // awaiting, so tag each one: without this a slow lookup (the live
      // fallback before the contact cache has been populated) can land after a
      // newer, faster one and repopulate the dropdown with results for a query
      // the user has already typed past.
      final requestId = ++_searchRequestId;
      try {
        final results = await _search(query);
        if (mounted && requestId == _searchRequestId) _setSuggestions(results);
      } on TimeoutException {
        debugPrint(
          '[NightMail] recipient search timed out after '
          '${RecipientInputField.searchTimeout.inSeconds} s '
          '(account ${widget.accountId ?? 'none'}, ${query.length}-char query)',
        );
      } catch (e) {
        debugPrint('[NightMail] recipient search error: $e');
      }
    });
  }

  /// The local contact lookup behind both the dropdown and a pasted list:
  /// the merged sender/address-book search for an account, or the OS address
  /// book alone when the field has none.
  Future<List<ContactSuggestion>> _search(String query) {
    final accountId = widget.accountId;
    final lookup = accountId != null
        ? sl<SearchContacts>().call(
            query: query,
            accountId: accountId,
            accountDomain: widget.accountDomain,
          )
        : sl<SystemContactsRepository>().search(query);
    // Bounded, so a lookup that never answers is reported rather than leaving
    // a dropdown that silently never opens. A late answer is simply dropped.
    return lookup.timeout(RecipientInputField.searchTimeout);
  }

  /// Handles a paste of several lines — a list of names or addresses, one per
  /// line — by looking each one up in the directory and adding a chip per
  /// line. Returns false for anything else so the paste goes into the text
  /// field as usual.
  ///
  /// This has to intercept the paste itself rather than watch the text: the
  /// input is single-line, and `EditableText` strips newlines out of pasted
  /// text before any `TextInputFormatter` sees it, which is why pasting a
  /// column of names used to produce one chip reading "Alice MoretonBen
  /// Carter…".
  bool handlePastedText(String text) {
    final lines = ResolveRecipientNames.splitLines(text);
    if (lines.length < 2) return false;
    unawaited(_addPastedLines(lines));
    return true;
  }

  Future<void> _addPastedLines(List<String> lines) async {
    // Whatever was half-typed before the paste is committed ahead of the
    // pasted lines, in one onChanged with them: the parent only applies a new
    // list on its next build, so two calls in a row would lose the first.
    final typed = _typedText.trim().replaceAll(',', '').replaceAll(';', '');
    _resetInput();
    _clearSuggestions();

    List<RecipientResolution> resolved;
    try {
      resolved = await const ResolveRecipientNames()(
        lines: lines,
        search: _search,
      );
    } catch (e) {
      debugPrint('[NightMail] recipient list paste error: $e');
      resolved = [for (final l in lines) RecipientResolution(input: l)];
    }
    if (!mounted) return;

    final seen = {for (final r in widget.recipients) r.toLowerCase()};
    final added = <String>[
      if (typed.isNotEmpty && seen.add(typed.toLowerCase())) typed,
      for (final r in resolved)
        if (seen.add(r.recipient.toLowerCase())) r.recipient,
    ];
    if (added.isNotEmpty) {
      widget.onChanged(List.from(widget.recipients)..addAll(added));
    }
    _inputFocus.requestFocus();

    final missing = [
      for (final r in resolved)
        if (r.isUnresolved) r.input,
    ];
    if (missing.isEmpty) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final noun = missing.length == 1 ? 'name' : 'names';
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          '${missing.length} $noun not found in the directory: '
          '${missing.join(', ')}',
        ),
        duration: const Duration(seconds: 8),
      ),
    );
  }

  /// Held for as long as the dropdown is up, not per keystroke: both calls are
  /// idempotent, so a run of keystrokes keeps the count at one and the body
  /// editor doesn't flicker back and forth between letters.
  void _acquireGuard() {
    if (_guardAcquired) return;
    HtmlViewOverlayGuard.acquire();
    _guardAcquired = true;
  }

  void _releaseGuard() {
    if (!_guardAcquired) return;
    HtmlViewOverlayGuard.release();
    _guardAcquired = false;
  }

  void _clearSuggestions() {
    if (!mounted) return;
    _releaseGuard();
    if (_suggestions.isEmpty) return;
    setState(() {
      _suggestions = [];
      _suggestionIndex = -1;
    });
    if (_overlayController.isShowing) _overlayController.hide();
  }

  void _setSuggestions(List<ContactSuggestion> suggestions) {
    setState(() {
      _suggestions = suggestions;
      _suggestionIndex = -1;
    });
    if (suggestions.isNotEmpty) {
      _acquireGuard();
      if (!_overlayController.isShowing) _overlayController.show();
    } else {
      _releaseGuard();
      if (_overlayController.isShowing) _overlayController.hide();
    }
  }

  void _addSuggestion(ContactSuggestion s) {
    widget.onChanged(List.from(widget.recipients)..add(s.displayText));
    _resetInput();
    _clearSuggestions();
    _inputFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // Baseline, not a fixed top inset: the wrap reports its first run's text
    // baseline, so the label lines up with the hint, a chip's name and the
    // caret line alike, whatever the fonts on this platform measure.
    return Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        _buildLabel(c),
        Expanded(
          child: Focus(
            focusNode: _chipKeyFocus,
            onKeyEvent: (_, event) {
              if (event is! KeyDownEvent || _selectedIndex == null) {
                return KeyEventResult.ignored;
              }
              if (event.logicalKey == LogicalKeyboardKey.backspace ||
                  event.logicalKey == LogicalKeyboardKey.delete) {
                _deleteSelected();
                return KeyEventResult.handled;
              }
              if (event.logicalKey == LogicalKeyboardKey.escape) {
                setState(() => _selectedIndex = null);
                if (widget._showsInput) _inputFocus.requestFocus();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: _buildInputArea(c),
          ),
        ),
      ],
    );
  }

  Widget _buildLabel(AppColors c) {
    final text = Text(
      widget.label,
      style: TextStyle(
        color: c.textDimmed,
        fontSize: 12,
        fontWeight: FontWeight.w500,
      ),
    );
    final leading = widget.leading;
    // The inner Row still reports the text's baseline — an icon has none —
    // so the outer baseline alignment is unaffected by the leading widget.
    Widget cell = SizedBox(
      width: widget.labelWidth,
      child: leading == null
          ? text
          : Row(
              children: [
                leading,
                Expanded(child: text),
              ],
            ),
    );
    final onLabelTap = widget.onLabelTap;
    if (onLabelTap != null) {
      cell = MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onLabelTap,
          child: cell,
        ),
      );
    }
    return cell;
  }

  Widget _buildInputArea(AppColors c) {
    final fieldId = widget.fieldId;
    if (fieldId == null) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () {
          setState(() => _selectedIndex = null);
          if (widget._showsInput) _inputFocus.requestFocus();
        },
        child: Container(
          constraints: const BoxConstraints(minHeight: 28),
          child: _buildWrap(c, draggable: false),
        ),
      );
    }

    return DragTarget<_RecipientDrag>(
      onWillAcceptWithDetails: (details) =>
          details.data.sourceFieldId != fieldId,
      onAcceptWithDetails: (details) => widget.onDropAccepted!(
        details.data.address,
        details.data.sourceFieldId,
      ),
      builder: (context, candidateData, _) {
        final isHovering = candidateData.isNotEmpty;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () {
            setState(() => _selectedIndex = null);
            if (widget._showsInput) _inputFocus.requestFocus();
          },
          child: Container(
            constraints: const BoxConstraints(minHeight: 28),
            decoration: isHovering
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    color: AppColors.accent.withAlpha(20),
                    border: Border.all(color: AppColors.accent.withAlpha(60)),
                  )
                : null,
            child: _buildWrap(c, draggable: true),
          ),
        );
      },
    );
  }

  Widget _buildWrap(AppColors c, {required bool draggable}) {
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (int i = 0; i < widget.recipients.length; i++)
          _buildChip(i, c, draggable: draggable),
        if (widget._showsInput)
          IntrinsicWidth(
            child: Focus(
              onKeyEvent: (_, event) {
                if (event is! KeyDownEvent) return KeyEventResult.ignored;
                // A selected chip answers first: the input holds the keyboard
                // focus even while the selection is what the user is acting on,
                // so without this Backspace would fall through to the rule
                // below and merely re-select the last chip.
                if (_selectedIndex != null) {
                  if (event.logicalKey == LogicalKeyboardKey.backspace ||
                      event.logicalKey == LogicalKeyboardKey.delete) {
                    _deleteSelected();
                    return KeyEventResult.handled;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.escape) {
                    setState(() => _selectedIndex = null);
                    return KeyEventResult.handled;
                  }
                }
                if (_suggestions.isNotEmpty) {
                  if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
                    setState(
                      () => _suggestionIndex = (_suggestionIndex + 1).clamp(
                        0,
                        _suggestions.length - 1,
                      ),
                    );
                    return KeyEventResult.handled;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
                    setState(
                      () => _suggestionIndex = (_suggestionIndex - 1).clamp(
                        -1,
                        _suggestions.length - 1,
                      ),
                    );
                    return KeyEventResult.handled;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.escape) {
                    _clearSuggestions();
                    return KeyEventResult.handled;
                  }
                  // Enter and Tab both take the highlighted suggestion, or the
                  // first one when nothing has been arrowed to. Enter must be
                  // handled here rather than left to onSubmitted, which would
                  // add the half-typed text as a bare address instead.
                  if (event.logicalKey == LogicalKeyboardKey.enter ||
                      event.logicalKey == LogicalKeyboardKey.numpadEnter ||
                      event.logicalKey == LogicalKeyboardKey.tab) {
                    _addSuggestion(
                      _suggestions[_suggestionIndex >= 0
                          ? _suggestionIndex
                          : 0],
                    );
                    return KeyEventResult.handled;
                  }
                }
                if (event.logicalKey == LogicalKeyboardKey.backspace &&
                    _typedText.isEmpty &&
                    widget.recipients.isNotEmpty) {
                  _selectChip(widget.recipients.length - 1);
                  return KeyEventResult.handled;
                }
                // Shift+Tab goes back a field, as Tab goes forward. Both
                // commit what was typed first, so leaving the field in either
                // direction keeps the address.
                if (event.logicalKey == LogicalKeyboardKey.tab) {
                  final back = HardwareKeyboard.instance.isShiftPressed;
                  final move =
                      back ? widget.onTabToPrevious : widget.onTabToNext;
                  _flushInput();
                  if (move == null) return KeyEventResult.ignored;
                  move();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: OverlayPortal(
                controller: _overlayController,
                overlayChildBuilder: (ctx) => AnchoredDropdown(
                  link: _layerLink,
                  targetKey: _targetKey,
                  preferredWidth: _kSuggestionDropdownWidth,
                  onPointerDown: () => _suppressNextFocusLoss = true,
                  builder: (_, maxWidth) => _SuggestionDropdown(
                    suggestions: _suggestions,
                    selectedIndex: _suggestionIndex,
                    onSelect: _addSuggestion,
                    maxWidth: maxWidth,
                  ),
                ),
                child: CompositedTransformTarget(
                  key: _targetKey,
                  link: _layerLink,
                  // Putting the caret back in the text is not acting on a chip
                  // either. This cannot ride on the input taking focus, since
                  // it now holds focus throughout a selection, nor on the
                  // field's own tap, which never sees a tap the TextField took.
                  child: Listener(
                    onPointerDown: (_) {
                      if (_selectedIndex != null) {
                        setState(() => _selectedIndex = null);
                      }
                    },
                    // EditableText registers its paste action as overridable,
                    // so an Actions ancestor with the same intent type takes
                    // the keyboard shortcut and gets the default handler back
                    // as `callingAction` for the single-line case.
                    child: Actions(
                      actions: {
                        PasteTextIntent: _RecipientListPasteAction(this),
                      },
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minWidth: isTouchPlatform ? _kTouchInputMinWidth : 0,
                        ),
                        child: TextField(
                          controller: _inputController,
                          focusNode: _inputFocus,
                          contextMenuBuilder: _buildContextMenu,
                          style: TextStyle(color: c.textPrimary, fontSize: 13),
                          onSubmitted: (_) => _flushInput(),
                          onChanged: _onTextChanged,
                          decoration: InputDecoration(
                            hintText: widget.recipients.isEmpty
                                ? widget.hintText
                                : null,
                            hintStyle: TextStyle(
                              color: c.textMuted,
                              fontSize: 13,
                            ),
                            border: InputBorder.none,
                            contentPadding: EdgeInsets.zero,
                            isDense: true,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// The text field's own menu, with Paste routed through [handlePastedText]
  /// so a pasted list becomes a chip per line here too. The Flutter-drawn
  /// toolbar (Android) calls `pasteText` directly, never reaching the
  /// [PasteTextIntent] override that does this for the keyboard shortcut.
  ///
  /// iOS keeps its native menu, which pastes through the text input plugin
  /// and so cannot be intercepted: a single address pastes as usual, but a
  /// pasted list arrives with its lines already joined.
  Widget _buildContextMenu(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    if (SystemContextMenu.isSupportedByField(editableTextState)) {
      return SystemContextMenu.editableText(
        editableTextState: editableTextState,
      );
    }
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: [
        for (final item in editableTextState.contextMenuButtonItems)
          item.type == ContextMenuButtonType.paste
              ? item.copyWith(
                  onPressed: () => _pasteFromToolbar(editableTextState),
                )
              : item,
      ],
    );
  }

  Future<void> _pasteFromToolbar(EditableTextState editableTextState) async {
    editableTextState.hideToolbar();
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (!mounted) return;
    if (text != null && handlePastedText(text)) return;
    await editableTextState.pasteText(SelectionChangedCause.toolbar);
  }

  Widget _buildChip(int index, AppColors c, {required bool draggable}) {
    final address = widget.recipients[index];
    final isSelected = _selectedIndex == index;
    final badge = widget.chipBadgeBuilder?.call(address);

    // Selection is taken on pointer *down*, through a Listener rather than a
    // tap. A chip is a Draggable, and `ImmediateMultiDragGestureRecognizer`
    // hard-codes its hit slop to one logical pixel for a mouse
    // (`kPrecisePointerHitSlop`) — so a click that drifts, which a trackpad
    // click nearly always does, wins the arena and the tap never fires. The
    // chip was then never selected and Delete had nothing to act on, while a
    // perfectly still click worked: the bug that looked intermittent.
    //
    // A Listener sits outside the arena, so nothing can take the press from
    // it. Selecting on press is also what a desktop list does anyway.
    //
    // The tap handler still has to be here as well, doing the same thing. It
    // is not for selecting — the Listener has already done that — but to keep
    // the *field's* own tap, which clears the selection, from winning the
    // arena and undoing it on the way back up. That is what the chip's tap
    // was quietly doing before.
    //
    // The secondary tap opens the chip's context menu, read-only or not.
    //
    // None of that is for a fingertip. On a touch screen a chip is not
    // draggable, so nothing contests its tap, and selecting on press would
    // highlight a chip — and raise the keyboard — under every scroll that
    // happened to start on one, and under a long press as well. There the tap
    // selects and a long press copies, which is what stands in for the
    // right-click menu, and also works read-only.
    final readOnly = widget.readOnly;
    final touch = isTouchPlatform;
    final Widget chip = Listener(
      onPointerDown: readOnly || touch ? null : (_) => _selectChip(index),
      child: GestureDetector(
        onTap: readOnly ? null : () => _selectChip(index),
        onLongPress: touch ? () => _copyFromLongPress(address) : null,
        onSecondaryTapUp: (details) =>
            _showChipMenu(address, details.globalPosition),
        child: _RecipientChip(
          address: address,
          isSelected: isSelected,
          badge: badge,
        ),
      ),
    );

    // Dragging between fields stays a pointer feature: on touch it would take
    // the long press, and a scroll that started on a chip.
    if (!draggable || readOnly || touch) return chip;

    return Draggable<_RecipientDrag>(
      data: (address: address, sourceFieldId: widget.fieldId!),
      // A drag that lands somewhere takes this chip out of the list, and the
      // index would then name whichever recipient shuffled up into its place.
      // A drag that is dropped nowhere leaves the list alone, so that one
      // keeps its selection — it was a click as far as the user is concerned.
      onDragCompleted: () {
        if (mounted) setState(() => _selectedIndex = null);
      },
      feedback: Material(
        color: Colors.transparent,
        child: _RecipientChip(
          address: address,
          isSelected: true,
          opacity: 0.85,
          badge: badge,
        ),
      ),
      childWhenDragging: _RecipientChip(
        address: address,
        isSelected: isSelected,
        opacity: 0.35,
        badge: badge,
      ),
      child: chip,
    );
  }

  static final _angleAddressRe = RegExp(r'<([^>]+)>\s*$');

  /// The bare address of a `Name <address>` recipient, or the recipient
  /// itself when it is already just an address.
  static String _bareAddress(String recipient) =>
      _angleAddressRe.firstMatch(recipient)?.group(1)?.trim() ??
      recipient.trim();

  Future<void> _showChipMenu(String recipient, Offset position) async {
    final address = _bareAddress(recipient);
    // A name the directory did not resolve has no address to copy.
    if (!address.contains('@')) return;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final copy = await showMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(
        position & const Size(40, 40),
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem(
          value: true,
          child: Row(
            children: [
              Icon(Icons.copy_rounded, size: 16),
              SizedBox(width: 8),
              Flexible(
                child: Text(
                  'Copy Email Address',
                  style: TextStyle(fontSize: 13),
                ),
              ),
            ],
          ),
        ),
      ],
    );
    if (copy != true) return;
    await _copyAddress(address);
  }

  Future<void> _copyFromLongPress(String recipient) async {
    final address = _bareAddress(recipient);
    if (!address.contains('@')) return;
    unawaited(Feedback.forLongPress(context));
    await _copyAddress(address);
  }

  Future<void> _copyAddress(String address) async {
    await Clipboard.setData(ClipboardData(text: address));
    if (!mounted) return;
    // A meeting window is its own engine; don't assume it has a messenger.
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('Copied to clipboard'),
        duration: Duration(milliseconds: 1200),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Paste
// ---------------------------------------------------------------------------

/// Reads the clipboard on paste and hands a multi-line list to the field;
/// anything else falls through to `EditableText`'s own paste.
///
/// [callingAction] is only set for the duration of [invoke], so the default is
/// captured before the clipboard read and invoked after it. It does not depend
/// on being called inside that window, and it ignores the context argument,
/// so none is carried across the gap.
class _RecipientListPasteAction extends ContextAction<PasteTextIntent> {
  _RecipientListPasteAction(this.state);

  final RecipientInputFieldState state;

  @override
  Object? invoke(PasteTextIntent intent, [BuildContext? context]) {
    final defaultPaste = callingAction;
    return Clipboard.getData(Clipboard.kTextPlain).then((data) {
      if (!state.mounted) return;
      final text = data?.text;
      if (text != null && state.handlePastedText(text)) return;
      defaultPaste?.invoke(intent);
    });
  }
}

// ---------------------------------------------------------------------------
// Suggestion dropdown
// ---------------------------------------------------------------------------

/// Width the suggestion panel is drawn at when the window has room for it.
const double _kSuggestionDropdownWidth = 400;

class _SuggestionDropdown extends StatelessWidget {
  const _SuggestionDropdown({
    required this.suggestions,
    required this.selectedIndex,
    required this.onSelect,
    required this.maxWidth,
  });

  final List<ContactSuggestion> suggestions;
  final int selectedIndex;
  final ValueChanged<ContactSuggestion> onSelect;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.surfacePanel,
      elevation: 8,
      borderRadius: BorderRadius.circular(6),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: 248),
        child: ListView.separated(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          itemCount: suggestions.length,
          separatorBuilder: (_, _) => Divider(height: 1, color: c.border),
          itemBuilder: (ctx, i) {
            final s = suggestions[i];
            final hasName = s.name != null && s.name!.isNotEmpty;
            return ListTile(
              dense: true,
              selected: i == selectedIndex,
              selectedTileColor: AppColors.accent.withAlpha(40),
              hoverColor: AppColors.accent.withAlpha(20),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 0,
              ),
              visualDensity: VisualDensity.compact,
              title: Text(
                hasName ? s.name! : s.address,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 13,
                  fontWeight: hasName ? FontWeight.w500 : FontWeight.normal,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: hasName
                  ? Text(
                      s.address,
                      style: TextStyle(color: c.textMuted, fontSize: 11),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    )
                  : null,
              onTap: () => onSelect(s),
            );
          },
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Recipient chip
// ---------------------------------------------------------------------------

class _RecipientChip extends StatelessWidget {
  const _RecipientChip({
    required this.address,
    required this.isSelected,
    this.opacity = 1.0,
    this.badge,
  });

  final String address;
  final bool isSelected;
  final double opacity;
  final Widget? badge;

  static final _nameRe = RegExp(r'^(.+?)\s*<[^>]+>\s*$');

  String get _label {
    final m = _nameRe.firstMatch(address);
    return m != null ? m.group(1)!.trim() : address;
  }

  /// A chip with no `@` cannot be delivered to. It is usually a name from a
  /// pasted list that the directory did not recognise, and since a resolved
  /// chip shows only its name too, this is the one thing that tells the two
  /// apart.
  bool get _isDeliverable => address.contains('@');

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final undeliverable = !_isDeliverable;
    final Widget chip = Opacity(
      opacity: opacity,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: isSelected
              ? AppColors.accent.withAlpha(30)
              : undeliverable
              ? c.errorBannerBg
              : c.separator,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected
                ? AppColors.accent
                : undeliverable
                ? c.errorBannerBorder
                : c.separatorStrong,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _label,
              style: TextStyle(
                color: isSelected
                    ? AppColors.accent
                    : undeliverable
                    ? c.errorBannerText
                    : c.textSecondary,
                fontSize: 12,
              ),
            ),
            if (badge != null) ...[const SizedBox(width: 4), badge!],
          ],
        ),
      ),
    );
    if (!undeliverable) return chip;
    return Tooltip(
      message: 'No email address — not found in the directory',
      child: chip,
    );
  }
}
