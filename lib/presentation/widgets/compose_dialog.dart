import 'dart:async';
import 'dart:convert';
import 'dart:io' hide Platform;
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'adaptive_alert_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../injection_container.dart';
import '../../core/error/failures.dart';
import '../../core/platform/dropped_file.dart';
import '../../core/platform/touch_metrics.dart';
import '../../core/settings/app_settings.dart';
import '../../core/signature/signature_merge_engine.dart';
import '../../core/error/failures.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/consumer_email_domain.dart';
import '../../core/utils/subject_prefixes.dart';
import '../../infrastructure/accounts/account.dart';
import '../../domain/entities/action_limit.dart';
import '../../domain/entities/ai/compose_draft_snapshot.dart';
import '../../domain/entities/cloud_file.dart';
import '../../domain/entities/email.dart';
import '../../domain/entities/email_attachment.dart';
import '../../domain/entities/inline_attachment.dart';
import '../../domain/entities/local_attachment.dart';
import '../../domain/usecases/ai/agent/compose_agent_tools.dart';
import '../../domain/usecases/ai/run_compose_assistant.dart';
import '../../domain/usecases/cloud_files.dart';
import '../../domain/usecases/delete_server_draft.dart';
import '../../domain/usecases/download_attachment.dart';
import '../../domain/usecases/get_raw_email_bytes.dart';
import '../../domain/usecases/save_server_draft.dart';
import '../../domain/usecases/send_email.dart';
import '../blocs/account/account_cubit.dart';
import '../blocs/ai/ai_folder_chat_state.dart';
import '../blocs/ai/compose_assistant_cubit.dart';
import '../blocs/compose/compose_bloc.dart';
import '../blocs/compose/compose_event.dart';
import '../blocs/compose/compose_state.dart';
import 'ai/agent_chat_panel.dart';
import 'ai/draft_proposal_card.dart';
import 'ai/tool_call_card.dart';
import 'cloud_file_picker_dialog.dart';
import 'compose_body_builder.dart';
import 'compose_cloud_links.dart';
import 'compose_composition.dart';
import 'forward_as_attachment.dart';
import 'html_email_editor.dart';
import 'insert_link_dialog.dart';
import 'recipient_input_field.dart';
import '../../core/platform/platform.dart';

class ComposeDialog extends StatelessWidget {
  const ComposeDialog({
    super.key,
    required this.mode,
    this.originalEmail,
    this.draftEmail,
    required this.fromAddress,
    this.accountId,
    this.accountDomain,
    this.accounts = const [],
    required this.defaultComposeFormat,
    this.signatureHtml = '',
    this.hideSignatureForInternalReplies = false,
  });

  final ComposeMode mode;
  final Email? originalEmail;
  final Email? draftEmail;
  final String fromAddress;
  final String? accountId;
  final String? accountDomain;
  final List<Account> accounts;
  final EmailBodyType defaultComposeFormat;
  final String signatureHtml;
  final bool hideSignatureForInternalReplies;

  static Future<void> show(
    BuildContext context, {
    required ComposeMode mode,
    Email? originalEmail,
    Email? draftEmail,
  }) async {
    final accountState = context.read<AccountCubit>().state;
    final fromAddress = accountState is AccountsLoaded
        ? () {
            final account = accountState.activeAccount;
            final name = account.senderName;
            final email = account.emailAddress;
            return name.isNotEmpty ? '$name <$email>' : email;
          }()
        : '';
    final accountId =
        accountState is AccountsLoaded ? accountState.activeAccount.id : null;
    final accountDomain = accountState is AccountsLoaded
        ? _domainOf(accountState.activeAccount.emailAddress)
        : null;
    final accounts =
        accountState is AccountsLoaded ? accountState.accounts : const <Account>[];
    final defaultFormat = await sl<AppSettings>().loadDefaultComposeFormat();
    final hideSignatureForInternalReplies =
        await sl<AppSettings>().loadHideSignatureForInternalReplies();
    final signatureHtml = accountState is AccountsLoaded
        ? SignatureMergeEngine.merge(
            accountState.activeAccount.signatureHtml, accountState.activeAccount)
        : '';
    if (!context.mounted) return;
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => BlocProvider(
        create: (_) => ComposeBloc(sendEmail: sl<SendEmail>()),
        child: ComposeDialog(
          mode: mode,
          originalEmail: originalEmail,
          draftEmail: draftEmail,
          fromAddress: fromAddress,
          accountId: accountId,
          accountDomain: accountDomain,
          accounts: accounts,
          defaultComposeFormat: defaultFormat,
          signatureHtml: signatureHtml,
          hideSignatureForInternalReplies: hideSignatureForInternalReplies,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    void close() => Navigator.of(context).pop();
    return BlocListener<ComposeBloc, ComposeState>(
      listener: (listenerContext, state) {
        if (state is ComposeSent) {
          Navigator.of(listenerContext).pop();
          ScaffoldMessenger.of(listenerContext).showSnackBar(
            const SnackBar(
              content: Text('Email sent'),
              duration: Duration(seconds: 2),
            ),
          );
        }
        // [ComposeError] is the form's own to show — see
        // [ComposeFormState._notice].
      },
      child: Dialog(
        backgroundColor: context.colors.surfacePanel,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        child: ComposeForm(
          mode: mode,
          originalEmail: originalEmail,
          draftEmail: draftEmail,
          onClose: close,
          fromAddress: fromAddress,
          accountId: accountId,
          accountDomain: accountDomain,
          accounts: accounts,
          defaultComposeFormat: defaultComposeFormat,
          signatureHtml: signatureHtml,
          hideSignatureForInternalReplies: hideSignatureForInternalReplies,
        ),
      ),
    );
  }

  static String? _domainOf(String email) {
    final at = email.lastIndexOf('@');
    if (at < 0 || at == email.length - 1) return null;
    return email.substring(at + 1).toLowerCase();
  }
}

class ComposeForm extends StatefulWidget {
  const ComposeForm({
    super.key,
    required this.mode,
    this.originalEmail,
    this.draftEmail,
    required this.onClose,
    required this.fromAddress,
    this.accountId,
    this.accountDomain,
    this.accounts = const [],
    this.scrollable = false,
    this.existingDraftId,
    this.onTitleChanged,
    required this.defaultComposeFormat,
    this.signatureHtml = '',
    this.hideSignatureForInternalReplies = false,
    this.initialSubject,
    this.initialAttachments = const [],
    this.forwardAsAttachments = const [],
  });

  final ComposeMode mode;
  final Email? originalEmail;
  final Email? draftEmail;
  final VoidCallback onClose;
  final String fromAddress;
  final String? accountId;
  final String? accountDomain;
  final List<Account> accounts;
  final bool scrollable;
  final String? existingDraftId;
  final ValueChanged<String>? onTitleChanged;
  final EmailBodyType defaultComposeFormat;
  final String signatureHtml;

  /// Leave [signatureHtml] out of a reply or reply-all with anyone on the
  /// account's own domain among its recipients — see
  /// [ComposeFormState._initialSignatureHtml]. The editor toolbar's
  /// signature toggle (or, for plain text, the footer) puts it back.
  final bool hideSignatureForInternalReplies;

  /// Seeds a new message's subject when there is no draft or original to take
  /// one from — a forward of list rows as `.eml` attachments.
  final String? initialSubject;

  /// Files the message starts out with, already read into memory, such as the
  /// `.eml` of each message forwarded from a list selection.
  final List<LocalAttachment> initialAttachments;

  /// Messages to attach as `.eml` files, fetched by the form itself once it
  /// opens. The desktop list's Forward hands over only these ids: the compose
  /// window is a separate engine built from JSON arguments, which is no way to
  /// carry whole messages. See [gatherForwardAttachments].
  final List<ForwardedMessage> forwardAsAttachments;

  @override
  State<ComposeForm> createState() => ComposeFormState();
}

class ComposeFormState extends State<ComposeForm> with WidgetsBindingObserver {
  late List<String> _toRecipients;
  late List<String> _ccRecipients;
  late List<String> _bccRecipients;

  /// Every address that is "me" for the account this message is from — its
  /// primary and aliases ([Account.allAddresses]) plus the bare From address,
  /// which is all a caller without the account list supplies. A reply-all
  /// drops these from its recipients. Comparing against the one From string
  /// alone kept the user in their own Reply All whenever the account had no
  /// address on record (a Gmail account added before 1.37.4 learned it on
  /// add, and never re-signed-in since) or the mail had come to an alias.
  late final Set<String> _ownAddresses;

  /// Whether the user has opened the Bcc row. The row is also forced open
  /// while it holds recipients — see [_bccVisible] — so a list that will be
  /// sent to can never be out of sight.
  bool _showBcc = false;
  final _toFieldKey = GlobalKey<RecipientInputFieldState>();
  final _ccFieldKey = GlobalKey<RecipientInputFieldState>();
  final _bccFieldKey = GlobalKey<RecipientInputFieldState>();
  late String? _selectedAccountId;
  late final TextEditingController _subjectController;
  late final TextEditingController _bodyController;
  final FocusNode _subjectFocus = FocusNode();
  final FocusNode _bodyFocus = FocusNode();
  List<String> _excludedAttachmentIds = [];
  List<LocalAttachment> _localAttachments = [];

  /// Links "Link from Cloud" put in the body, by URL, so Send can check that
  /// the recipients can open them — see [prepareCloudLinksForSend]. In memory
  /// only: a draft reopened later sends its links unchecked.
  final Map<String, CloudFile> _cloudLinks = {};

  /// "Attach from Cloud" downloads still running. Send waits for them, so a
  /// message never goes without the file the sender just picked.
  final Set<Future<void>> _cloudDownloads = {};
  // cid: references the quoted body arrived with that nothing can resolve.
  // See [_hasOrphanedInlineImages].
  Set<String> _inheritedOrphanCids = const {};
  bool _isDragOver = false;

  late EmailBodyType _bodyType;
  // Tracks the latest HTML from the WebView (updated on every change event).
  String _htmlBodyCache = '';
  final _htmlEditorKey = GlobalKey<HtmlEmailEditorState>();

  // ── Touch-platform body scrolling ────────────────────────────────────────
  //
  // On a phone the fields, attachments and body editor all sit inside one
  // scroll view (see `_buildContent`) so the keyboard doesn't just crush the
  // editor into whatever space is left. The webview editor is a real platform
  // view with no Flutter focus node of its own though, so — unlike the
  // recipient/subject fields and the plain-text `TextField`, which Flutter
  // already scrolls into view on focus — nothing brings it above the keyboard
  // on its own. `_scrollEditorIntoView` does that by hand, on the signal the
  // page posts when the editor takes focus (`onEditorFocus`; the desktop's
  // `onClickFocus` is raised natively and never reaches a phone) and, for a
  // reply, on the keyboard actually opening — the HTML editor autofocuses
  // itself once its content finishes loading, with no Flutter-side focus
  // event to hook.
  final _editorAreaKey = GlobalKey();
  final _mobileBodyScrollController = ScrollController();
  double _lastBottomInset = 0;
  bool _awaitingAutoFocusScroll = false;

  // ── Touch-platform header ────────────────────────────────────────────────
  //
  // From, To, Cc, Subject and the attachment chips take most of a phone's
  // height once the keyboard is up, which left the body editor a sliver. On a
  // phone they fold into one summary (`_CollapsedFieldsSummary`) that expands
  // on a tap. A message that already has recipients (a reply) starts folded.
  // A new message starts open, because the first thing to do is address it.
  // The fields fold as soon as the body takes focus.
  //
  // Folded fields stay mounted (`Visibility(maintainState: true)`). The
  // recipient fields are reached through GlobalKeys for Tab order and
  // `flush()`, and an address typed but not yet a chip lives in their state.
  late bool _headerExpanded;

  void _setHeaderExpanded(bool expanded) {
    if (expanded == _headerExpanded) return;
    if (!expanded) {
      // The summary is drawn from the recipient lists, so text still in an
      // input has to become a chip first to be shown there.
      for (final field in [_toFieldKey, _ccFieldKey, _bccFieldKey]) {
        field.currentState
          ?..flush()
          ..dismissSuggestions();
      }
    }
    setState(() => _headerExpanded = expanded);
  }

  void _onEditorFocus() {
    _setHeaderExpanded(false);
    // A tap with the keyboard down raises it after this. Scroll again once it
    // is up, against the viewport that is left.
    if (View.of(context).viewInsets.bottom == 0) {
      _awaitingAutoFocusScroll = true;
    }
    _scrollEditorIntoView();
  }

  // The caret's top and bottom in the editor webview's own coordinates, from
  // `editor.html`'s `onCaretMoved`. The page keeps the caret inside its own
  // scroller, but with the header open the webview is taller than what is
  // left above the keyboard (its height is floored against the keyboard-less
  // screen, see `_buildContent`), so the line just typed can be inside the
  // page and still clipped by this scroll view. This scrolls the line back
  // into sight.
  void _revealEditorCaret(double top, double bottom) {
    if (!_mobileBodyScrollController.hasClients) return;
    final editorContext = _editorAreaKey.currentContext;
    final editorBox = editorContext?.findRenderObject() as RenderBox?;
    final viewportBox = editorContext == null
        ? null
        : Scrollable.maybeOf(editorContext)?.context.findRenderObject()
            as RenderBox?;
    if (editorBox == null ||
        viewportBox == null ||
        !editorBox.attached ||
        !viewportBox.attached) {
      return;
    }
    const margin = 12.0;
    final editorTop =
        editorBox.localToGlobal(Offset.zero, ancestor: viewportBox).dy;
    final position = _mobileBodyScrollController.position;
    final caretTop = editorTop + top - margin;
    final caretBottom = editorTop + bottom + margin;
    double delta = 0;
    if (caretBottom > position.viewportDimension) {
      delta = caretBottom - position.viewportDimension;
    } else if (caretTop < 0) {
      delta = caretTop;
    }
    if (delta == 0) return;
    final target = (position.pixels + delta)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if (target == position.pixels) return;
    unawaited(_mobileBodyScrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
    ));
  }

  void _scrollEditorIntoView() {
    if (!isTouchPlatform) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final editorContext = _editorAreaKey.currentContext;
      if (editorContext == null) return;
      unawaited(Scrollable.ensureVisible(
        editorContext,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
        alignment: 0.05,
      ));
    });
  }

  // Fires once when a drag runs off the top or bottom of the editor's own
  // scrollable content (`onOverscroll` on `HtmlEmailEditor`, from
  // `editor.html`'s touchmove handler), so that drag continues into the
  // fields/attachments above or the space below instead of just stopping.
  // `deltaY`'s sign is the only thing used — positive means the crossing was
  // at the top (nowhere left to scroll up), negative the bottom — because
  // this runs one fixed-duration `animateTo` rather than tracking the finger
  // 1:1 the way the editor's own scroll does. Re-driving this scroll view
  // from JS every frame (a `jumpTo` per touchmove) still read as laggy once
  // the in-editor scroll itself was smooth, because `jumpTo` repaints the
  // whole scroll view — recipient fields, chips, the editor's platform view —
  // on every call, on the same UI thread the WebView draws on. One animation
  // driven entirely here is smooth by construction instead of re-triggered
  // from across the JS↔Dart bridge each frame.
  //
  // Moves by a fraction of the viewport rather than jumping straight to
  // `minScrollExtent`/`maxScrollExtent` — animating the full distance in one
  // 200ms step from a single boundary crossing read as a much bigger jump
  // than the drag that triggered it. A second swipe past the boundary
  // triggers another step, same as this one.
  void _applyEditorOverscroll(double deltaY) {
    if (!_mobileBodyScrollController.hasClients) return;
    final position = _mobileBodyScrollController.position;
    final step = position.viewportDimension * 0.4;
    final target = (deltaY > 0 ? position.pixels - step : position.pixels + step)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    unawaited(_mobileBodyScrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    ));
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!isTouchPlatform || !mounted) return;
    final bottomInset = View.of(context).viewInsets.bottom;
    if (bottomInset > 0 && _lastBottomInset == 0 && _awaitingAutoFocusScroll) {
      _awaitingAutoFocusScroll = false;
      _scrollEditorIntoView();
    }
    _lastBottomInset = bottomInset;
  }

  // The AI side pane — see "The AI Pane Edits Only the Composition" in
  // docs/claude/webviews.md. The cubit is made the first time the pane opens
  // and kept while the window lives, so closing and reopening the pane keeps
  // the conversation.
  ComposeAssistantCubit? _assistantCubit;
  bool _assistantOpen = false;
  // On a phone the pane takes the bottom half of the compose screen, under
  // the message, until Back; the header's fold state is put back after.
  bool _assistantSplit = false;
  bool _headerExpandedBeforeSplit = false;
  // One per propose_draft call, keyed by its transcript id — see
  // [_proposalFor]. Applied one after another, in the order they arrive.
  final Map<String, DraftProposal> _proposals = {};
  // Proposals whose tool result has been read: applied, or refused.
  final Set<String> _settledProposals = {};
  StreamSubscription<AiFolderChatState>? _assistantSub;
  Future<void> _proposalChain = Future<void>.value();

  String? _serverDraftId;
  String? _pendingOldDraftId;
  Timer? _draftTimer;
  DateTime? _lastDraftSavedAt;
  bool _sent = false;
  // The notice strip above the footer. Errors in this form are never shown as
  // a [SnackBar]: on the desktop the body editor is html_view's native overlay,
  // which paints over everything Flutter draws in the window, so a snack bar
  // at the bottom of the Scaffold ends up underneath the message body. The
  // strip is part of the form's own layout, so it shrinks the editor rather
  // than being hidden by it, and stays until dismissed or the next Send.
  String? _notice;
  // The signature was left out of the initial body (an internal reply), so
  // a plain-text body's footer offers to insert it. Cleared once it has been.
  bool _signatureHeldBack = false;
  // The plain-text body as built, which is all quote when the signature was
  // held back: where [_insertSignature] puts it, for as long as the user
  // leaves the quote alone.
  String _plainQuoteTail = '';
  // The fetch of [ComposeForm.forwardAsAttachments], resolving to its failure
  // message or null. Send waits on it — see [_awaitForwardedAttachments].
  Future<String?>? _forwardFetch;
  bool _forwardFetchDone = true;
  // The message is gone: the send came back [ComposeSent]. Unlike [_sent] —
  // which only means Send was pressed — there is nothing left worth keeping, so
  // closing must not offer to save what has already been sent as a draft.
  bool _sendSucceeded = false;
  // The tail of the autosave chain: the save on the wire, or the one queued
  // behind it. Saves are serialised because two overlapping *creates* each
  // mint a draft and only the second is remembered — the first sits in Drafts
  // for good, and Send deletes the wrong one. A save that lands while another
  // is in flight waits for it, so it sees the id the first one produced and
  // updates that draft instead. Anything that decides what to delete
  // (`_submit`, discard, the dispose flush) waits on this first.
  Future<String?>? _saveInFlight;
  // A save is already queued behind the in-flight one. It reads the fields
  // when it runs, so a third would only upload the same thing again.
  bool _saveWaiting = false;

  static const _kDraftsRefreshChannel =
      MethodChannel('au.com.sharpblue.nightmail/drafts_refresh');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _selectedAccountId = widget.accountId ??
        (widget.accounts.isNotEmpty ? widget.accounts.first.id : null);
    final bareFrom = _bareAddress(widget.fromAddress).toLowerCase();
    _ownAddresses = {
      ...?_selectedAccount?.allAddresses,
      if (bareFrom.isNotEmpty) bareFrom,
    };
    _toRecipients = _parseAddresses(_initialTo());
    _ccRecipients = _parseAddresses(_initialCc());
    _bccRecipients = _parseAddresses(_initialBcc());
    _subjectController = TextEditingController(text: _initialSubject());
    _headerExpanded = _toRecipients.isEmpty &&
        _ccRecipients.isEmpty &&
        _bccRecipients.isEmpty;

    _bodyType = _determineInitialBodyType();
    // A draft's body comes back as it was saved, signature or not, so only a
    // freshly built one can have had it held back.
    _signatureHeldBack = !_isSavedDraft &&
        widget.signatureHtml.isNotEmpty &&
        _initialSignatureHtml().isEmpty;
    _awaitingAutoFocusScroll = isTouchPlatform &&
        _bodyType == EmailBodyType.html &&
        (widget.mode == ComposeMode.reply ||
            widget.mode == ComposeMode.replyAll);
    if (_bodyType == EmailBodyType.html) {
      _htmlBodyCache = _buildInitialHtmlBody();
      _localAttachments = _sourceInlineAttachments();
      _inheritedOrphanCids = _unresolvedCids(_htmlBodyCache);
      _bodyController = TextEditingController();
    } else {
      _bodyController = TextEditingController(text: _buildInitialPlainBody());
      if (_signatureHeldBack) _plainQuoteTail = _bodyController.text;
    }
    // After the HTML branch, which replaces the list with the source's inline
    // images.
    _localAttachments = [..._localAttachments, ...widget.initialAttachments];
    if (widget.forwardAsAttachments.isNotEmpty) {
      _forwardFetchDone = false;
      _forwardFetch = _attachForwardedMessages();
    }

    _subjectFocus.onKeyEvent = (_, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.tab) {
        if (HardwareKeyboard.instance.isShiftPressed) {
          _focusBeforeSubject();
        } else {
          _focusBodyEditor();
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };

    _subjectController.addListener(_onSubjectChanged);
    _bodyController.addListener(_scheduleDraftSave);

    _serverDraftId = widget.existingDraftId;
    _pendingOldDraftId = widget.existingDraftId;

    if (widget.existingDraftId != null &&
        widget.draftEmail != null &&
        widget.draftEmail!.attachments.isNotEmpty) {
      _loadDraftAttachments(
          widget.existingDraftId!, widget.draftEmail!.attachments);
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final isReply = widget.mode == ComposeMode.reply ||
          widget.mode == ComposeMode.replyAll;
      // Leading quoted text and/or a signature put the cursor's natural home
      // at the very start of the body, not wherever the controller defaults to.
      if (_bodyType == EmailBodyType.text && _bodyController.text.isNotEmpty) {
        _bodyController.selection = const TextSelection.collapsed(offset: 0);
      }
      if (isReply) {
        if (_bodyType == EmailBodyType.text) {
          _bodyFocus.requestFocus();
        }
        // Else: the HTML editor autofocuses itself once its content finishes
        // loading (see HtmlEmailEditor.autofocus in _buildBodyEditor).
      } else {
        _toFieldKey.currentState?.requestFocus();
      }
      widget.onTitleChanged?.call(_title);
    });
  }

  @override
  void didUpdateWidget(ComposeForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    // If the parent resolved the initial account after first build (e.g.
    // account email backfill), push the updated default — but only if the
    // user hasn't already picked a different account themselves.
    if (widget.accountId != oldWidget.accountId &&
        _selectedAccountId == oldWidget.accountId) {
      _selectedAccountId = widget.accountId;
    }
  }

  void _focusBodyEditor() {
    if (_bodyType == EmailBodyType.html) {
      FocusManager.instance.primaryFocus?.unfocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _htmlEditorKey.currentState?.focus();
      });
    } else {
      _bodyFocus.requestFocus();
    }
  }

  /// Whether [ComposeForm.draftEmail] is a draft reopened from the server
  /// rather than a prefill for a new message. Only the Drafts folder reopens
  /// one, and it always passes the draft's id; Email Attendees, a contact
  /// card, a `mailto:` link and the share sheet pass a [ComposeForm.draftEmail]
  /// with no id, and those open like any new message — signature included.
  bool get _isSavedDraft =>
      widget.draftEmail != null && widget.existingDraftId != null;

  EmailBodyType _determineInitialBodyType() {
    final draft = widget.draftEmail;
    if (draft != null &&
        (_isSavedDraft || draft.bodyType == EmailBodyType.html)) {
      return draft.bodyType;
    }
    if (widget.originalEmail != null) return widget.originalEmail!.bodyType;
    return widget.defaultComposeFormat;
  }

  String _buildInitialPlainBody() => ComposeBodyBuilder.buildInitialPlainBody(
        originalEmail: widget.originalEmail,
        draftEmail: widget.draftEmail,
        mode: widget.mode,
        signature: ComposeBodyBuilder.stripHtml(_initialSignatureHtml()),
        draftIsSaved: _isSavedDraft,
      );

  String _buildInitialHtmlBody() => ComposeBodyBuilder.buildInitialHtmlBody(
        originalEmail: widget.originalEmail,
        draftEmail: widget.draftEmail,
        mode: widget.mode,
        signature: _initialSignatureHtml(),
        draftIsSaved: _isSavedDraft,
      );

  /// The signature the initial body carries. A reply or reply-all with anyone
  /// on the account's own domain in To or Cc goes without it when
  /// [ComposeForm.hideSignatureForInternalReplies] is set, outside recipients
  /// alongside notwithstanding. Read once, from the recipients [initState]
  /// has just seeded — changing them later doesn't put it back; the editor
  /// toolbar's signature toggle does, or for plain text the footer's
  /// Signature button ([_insertSignature]).
  String _initialSignatureHtml() {
    final isReply = widget.mode == ComposeMode.reply ||
        widget.mode == ComposeMode.replyAll;
    if (!widget.hideSignatureForInternalReplies || !isReply) {
      return widget.signatureHtml;
    }
    final accountAddress =
        _selectedAccount?.emailAddress ?? widget.fromAddress;
    final recipients = [..._toRecipients, ..._ccRecipients];
    return recipients.any((r) => isInternalAddress(r, accountAddress))
        ? ''
        : widget.signatureHtml;
  }

  /// The footer's Signature button is the plain-text body's: a rich-text
  /// body has the toolbar's signature toggle instead, which also takes it
  /// out again.
  bool get _plainSignatureHeldBack =>
      _signatureHeldBack && _bodyType == EmailBodyType.text;

  /// Puts back the signature [_initialSignatureHtml] held back from a
  /// plain-text body, where the body would have carried it: above the quoted
  /// message, or at the end if the quote has gone. A rich-text body has the
  /// editor toolbar's signature toggle instead.
  void _insertSignature() {
    final text = _bodyController.text;
    final quote =
        _plainQuoteTail.isEmpty ? -1 : text.lastIndexOf(_plainQuoteTail);
    final at = quote < 0 ? text.length : quote;
    final selection = _bodyController.selection;
    _bodyController.value = TextEditingValue(
      text: text.replaceRange(at, at,
          '\n\n${ComposeBodyBuilder.stripHtml(widget.signatureHtml)}'),
      selection: selection.isValid && selection.end <= at
          ? selection
          : const TextSelection.collapsed(offset: 0),
    );
    setState(() => _signatureHeldBack = false);
  }

  /// Whether [address] is on the same domain as [accountAddress]. A personal
  /// Google or Microsoft domain has no organisation behind it, so nobody on
  /// `@gmail.com` or `@outlook.com` is internal to anyone else there.
  @visibleForTesting
  static bool isInternalAddress(String address, String accountAddress) {
    final account = _domainOfAddress(accountAddress);
    if (account == null || isConsumerEmailAddress(accountAddress)) return false;
    return _domainOfAddress(address) == account;
  }

  static String? _domainOfAddress(String address) {
    final bare = RegExp(r'<([^>]+)>').firstMatch(address)?.group(1) ?? address;
    final at = bare.lastIndexOf('@');
    if (at < 0 || at == bare.trim().length - 1) return null;
    return bare.substring(at + 1).trim().toLowerCase();
  }

  /// The inline images carried by whichever message supplied the initial body
  /// — the same precedence [ComposeBodyBuilder.buildInitialHtmlBody] uses.
  ///
  /// `buildInitialHtmlBody` has already swapped their `cid:` references for
  /// `data:` URLs so the editor can show them; registering them here is the
  /// other half, so that [_submit] re-attaches the parts and the quoted images
  /// reach the recipient (and survive a draft round-trip) instead of arriving
  /// as broken-image icons. [_attachmentsForBody] drops any the user deletes
  /// along with the quoted text.
  List<LocalAttachment> _sourceInlineAttachments() {
    final source = widget.draftEmail ?? widget.originalEmail;
    final inline = source?.inlineAttachments ?? const <InlineAttachment>[];
    final out = <LocalAttachment>[];
    final seen = <String>{};
    for (final attachment in inline) {
      final cid = ComposeBodyBuilder.bareContentId(attachment.contentId);
      if (cid.isEmpty || !seen.add(cid)) continue;
      out.add(LocalAttachment(
        name: _inlineFileName(cid, attachment.contentType, out.length),
        mimeType: attachment.contentType,
        bytes: attachment.contentBytes,
        isInline: true,
        contentId: cid,
      ));
    }
    return out;
  }

  /// Inline parts have a Content-Id but no name of their own. Outlook's cids
  /// are the original filename plus a domain (`image001.png@01DD…`), so the
  /// local part is usually the name already; otherwise synthesise one, since
  /// every send path types the part from its filename.
  static String _inlineFileName(String cid, String mimeType, int index) {
    final at = cid.indexOf('@');
    final localPart = at > 0 ? cid.substring(0, at) : cid;
    final safe = localPart.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (safe.contains('.') && !safe.endsWith('.')) return safe;
    final subtype = mimeType.split('/').last.split(';').first.trim();
    return '${safe.isEmpty ? 'inline$index' : safe}'
        '.${subtype.isEmpty ? 'bin' : subtype}';
  }

  /// [_localAttachments] minus the inline images [html] no longer references —
  /// deleting the quoted text should not still ship its images as invisible
  /// parts.
  List<LocalAttachment> _attachmentsForBody(String html) {
    final referenced = RegExp(r'''\bsrc\s*=\s*(["'])\s*cid:([^"']+?)\s*\1''',
            caseSensitive: false)
        .allMatches(html)
        .map((m) => m.group(2)!)
        .toSet();
    return _localAttachments
        .where((a) =>
            !a.isInline ||
            (a.contentId != null && referenced.contains(a.contentId)))
        .toList();
  }

  List<String> _parseAddresses(String text) {
    if (text.trim().isEmpty) return [];
    return text.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  }

  String _bareAddress(String address) {
    final match = RegExp(r'<([^>]+)>').firstMatch(address);
    return (match?.group(1) ?? address).trim();
  }

  bool _isOwnAddress(String address) =>
      _ownAddresses.contains(address.trim().toLowerCase());

  Account? get _selectedAccount => widget.accounts
      .cast<Account?>()
      .firstWhere((a) => a?.id == _selectedAccountId, orElse: () => null);

  String? get _selectedAccountDomain {
    final email = _selectedAccount?.emailAddress;
    if (email == null) return widget.accountDomain;
    final at = email.lastIndexOf('@');
    if (at < 0 || at == email.length - 1) return widget.accountDomain;
    return email.substring(at + 1).toLowerCase();
  }

  static List<String> _dedupAddresses(List<String> addresses) {
    final seen = <String>{};
    return addresses.where((a) => seen.add(a.toLowerCase())).toList();
  }

  String _initialTo() {
    if (widget.draftEmail != null) {
      return widget.draftEmail!.toRecipients.map((r) => r.address).join(', ');
    }
    final email = widget.originalEmail;
    if (email == null) return '';
    return switch (widget.mode) {
      ComposeMode.reply => email.from.address,
      ComposeMode.replyAll => _dedupAddresses([
          email.from.address,
          ...email.toRecipients.map((r) => r.address),
        ].where((a) => !_isOwnAddress(a)).toList()).join(', '),
      ComposeMode.forward => '',
      ComposeMode.newEmail => '',
    };
  }

  String _initialCc() {
    if (widget.draftEmail != null) {
      return widget.draftEmail!.ccRecipients.map((r) => r.address).join(', ');
    }
    final email = widget.originalEmail;
    if (email == null) return '';
    return switch (widget.mode) {
      ComposeMode.replyAll => () {
          final toSet = {
            email.from.address.toLowerCase(),
            ...email.toRecipients.map((r) => r.address.toLowerCase()),
          };
          return _dedupAddresses(
            email.ccRecipients
                .map((r) => r.address)
                .where((a) => !_isOwnAddress(a) && !toSet.contains(a.toLowerCase()))
                .toList(),
          ).join(', ');
        }(),
      _ => '',
    };
  }

  bool get _bccVisible => _showBcc || _bccRecipients.isNotEmpty;

  void _toggleBcc() {
    if (_bccRecipients.isNotEmpty) {
      // Cannot be hidden while it has recipients; the tap lands in the
      // field instead so it never reads as a dead control.
      _bccFieldKey.currentState?.requestFocus();
      return;
    }
    setState(() => _showBcc = !_showBcc);
    if (_showBcc) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => _bccFieldKey.currentState?.requestFocus());
    }
  }

  /// Shift+Tab out of the HTML body: back to Subject, the reverse of Tab from
  /// Subject into the body. The webview gives up the OS's keyboard focus
  /// first, or on Windows and Linux Subject would take Flutter's focus while
  /// keystrokes kept going to the body.
  Future<void> _focusSubjectFromBody() async {
    await _htmlEditorKey.currentState?.releaseFocus();
    if (mounted) _subjectFocus.requestFocus();
  }

  /// Shift+Tab from Subject: Bcc when it is showing, otherwise Cc.
  void _focusBeforeSubject() {
    if (_bccVisible) {
      _bccFieldKey.currentState?.requestFocus();
    } else {
      _ccFieldKey.currentState?.requestFocus();
    }
  }

  void _focusAfterCc() {
    if (_bccVisible) {
      _bccFieldKey.currentState?.requestFocus();
    } else {
      _subjectFocus.requestFocus();
    }
  }

  /// Only a draft can bring a Bcc list in: a reply-all never copies one,
  /// since the original's Bcc header was stripped before it reached us.
  String _initialBcc() {
    final draft = widget.draftEmail;
    if (draft == null) return '';
    return draft.bccRecipients.map((r) => r.address).join(', ');
  }

  String _initialSubject() {
    if (widget.draftEmail != null) return widget.draftEmail!.subject;
    final email = widget.originalEmail;
    if (email == null) return widget.initialSubject ?? '';
    final subject = email.subject;
    return switch (widget.mode) {
      ComposeMode.reply || ComposeMode.replyAll => replySubjectFor(subject),
      ComposeMode.forward => forwardSubjectFor(subject),
      ComposeMode.newEmail => '',
    };
  }

  @override
  void dispose() {
    // Never resurrect a draft for a message that has already gone out. The
    // editor's change notification is debounced 300 ms in JS, so a keystroke
    // just before Send lands *after* _submit() cancelled the timer and
    // reschedules it; without this guard the flush below re-uploads the body
    // as a fresh draft once the send completes and the window tears down.
    final hasPendingSave = !_sent && _draftTimer?.isActive == true;
    final to = List<String>.from(_toRecipients);
    final cc = List<String>.from(_ccRecipients);
    final bcc = List<String>.from(_bccRecipients);
    final subject = _subjectController.text;
    final body = _bodyType == EmailBodyType.html
        ? _substituteInlineImageSrcs(_htmlBodyCache)
        : _bodyController.text;
    final bodyType = _bodyType;
    final attachments = _attachmentsForBody(body);

    _draftTimer?.cancel();
    _subjectController.removeListener(_onSubjectChanged);
    _bodyController.removeListener(_scheduleDraftSave);
    final assistant = _assistantCubit;
    unawaited(_assistantSub?.cancel());
    if (assistant != null) unawaited(assistant.close());
    for (final proposal in _proposals.values) {
      proposal.dispose();
    }
    _subjectController.dispose();
    _bodyController.dispose();
    _subjectFocus.dispose();
    _bodyFocus.dispose();
    _mobileBodyScrollController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();

    if (hasPendingSave) {
      // A create still on the wire is about to mint the id this flush has to
      // update, so wait for it — the ids are read once it has landed, not
      // now. The fields survive dispose; only the widget tree is gone.
      final settled = _saveInFlight ?? Future<String?>.value();
      settled.then((_) {
        final draftId = _serverDraftId;
        final oldDraftId = _pendingOldDraftId;
        return sl<SaveServerDraft>()(SaveServerDraftParams(
          existingDraftId: draftId,
          toAddresses: to,
          ccAddresses: cc,
          bccAddresses: bcc,
          subject: subject,
          body: body,
          bodyType: bodyType,
          newAttachments: attachments,
        )).then((result) {
          result.fold((_) {}, (newId) {
            if (oldDraftId != null && newId != oldDraftId) {
              sl<DeleteServerDraft>()(oldDraftId).ignore();
            }
          });
        });
      }).ignore();
    }
  }

  void _onSubjectChanged() {
    setState(() {});
    widget.onTitleChanged?.call(_title);
    _scheduleDraftSave();
  }

  void _scheduleDraftSave() {
    // Late change notifications keep arriving after Send (the webview debounces
    // them, and setState-driven callbacks still fire while the send is in
    // flight). Restarting the timer here would outlive _submit()'s cancel.
    if (_sent) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 1500), _saveDraft);
  }

  /// Saves the form to the server as a draft, behind any save already in
  /// flight. Resolves to an error message, or null when the save landed.
  Future<String?> _saveDraft() {
    if (_sent) return Future<String?>.value();
    final previous = _saveInFlight;
    if (previous != null && _saveWaiting) return previous;
    final completer = Completer<String?>();
    _saveInFlight = completer.future;
    _runDraftSave(previous, completer);
    return completer.future;
  }

  Future<void> _runDraftSave(
      Future<String?>? previous, Completer<String?> completer) async {
    try {
      if (previous != null) {
        _saveWaiting = true;
        await previous;
        _saveWaiting = false;
      }
      // Send may have been pressed while this was queued; _submit() is
      // waiting on the chain and will delete whatever the earlier saves made.
      if (_sent) {
        completer.complete(null);
        return;
      }
      final oldDraftId = _pendingOldDraftId;
      // Read the fields now rather than when the save was scheduled, so a
      // queued save uploads what is on screen when it finally runs.
      // cid: rather than the editor's data: URLs, so the bytes are stored once
      // as attachment parts instead of being re-uploaded base64-inflated
      // inside the body on every autosave.
      final body = _bodyType == EmailBodyType.html
          ? _substituteInlineImageSrcs(_htmlBodyCache)
          : _bodyController.text;
      final result = await sl<SaveServerDraft>()(SaveServerDraftParams(
        existingDraftId: _serverDraftId,
        toAddresses: _toRecipients,
        ccAddresses: _ccRecipients,
        bccAddresses: _bccRecipients,
        subject: _subjectController.text,
        body: body,
        bodyType: _bodyType,
        newAttachments: _attachmentsForBody(body),
      ));
      result.fold(
        (failure) => completer.complete(failure.message),
        (newId) {
          // Recorded even after Send was pressed: it is what _submit() deletes.
          _serverDraftId = newId;
          if (!_sent && mounted) {
            setState(() => _lastDraftSavedAt = DateTime.now());
          }
          if (oldDraftId != null) {
            _pendingOldDraftId = null;
            if (newId != oldDraftId) {
              sl<DeleteServerDraft>()(oldDraftId).ignore();
            }
          }
          completer.complete(null);
        },
      );
    } catch (e) {
      if (!completer.isCompleted) completer.complete('$e');
    } finally {
      _saveWaiting = false;
      if (identical(_saveInFlight, completer.future)) _saveInFlight = null;
    }
  }

  /// Waits for every autosave on the wire or queued behind one, so
  /// [_serverDraftId] names what is actually on the server.
  Future<void> _settleDraftSaves() async {
    while (true) {
      final pending = _saveInFlight;
      if (pending == null) return;
      await pending;
    }
  }

  Future<void> _loadDraftAttachments(
      String draftId, List<EmailAttachment> attachments) async {
    final loaded = <LocalAttachment>[];
    for (final att in attachments) {
      final result = await sl<DownloadAttachment>()(
        DownloadAttachmentParams(messageId: draftId, attachmentId: att.id),
      );
      result.fold(
        (_) {},
        (bytes) => loaded.add(LocalAttachment(
          name: att.name,
          mimeType: att.contentType,
          bytes: bytes,
        )),
      );
    }
    if (mounted && loaded.isNotEmpty) {
      setState(() => _localAttachments = [..._localAttachments, ...loaded]);
    }
  }

  Future<void> _deleteDraft() async {
    // A create still in flight has no id to delete yet; let it land first or
    // the draft arrives a moment after the user discarded it.
    await _settleDraftSaves();
    final id = _serverDraftId;
    if (id == null) return;
    _serverDraftId = null;
    await sl<DeleteServerDraft>()(id);
  }

  bool get _hasContent {
    final htmlEmpty = _htmlBodyCache.isEmpty ||
        _htmlBodyCache == '<br>' ||
        _htmlBodyCache == '<div><br></div>';
    return _serverDraftId != null ||
        _toRecipients.isNotEmpty ||
        _ccRecipients.isNotEmpty ||
        _bccRecipients.isNotEmpty ||
        _subjectController.text.isNotEmpty ||
        (_bodyType == EmailBodyType.html
            ? !htmlEmpty
            : _bodyController.text.isNotEmpty) ||
        _localAttachments.where((a) => !a.isInline).isNotEmpty;
  }

  /// Runs the same save-or-discard flow as the Cancel button.
  ///
  /// The compose sub-window calls this from `onWindowClose` so the title-bar
  /// close button can't drop a draft on the floor. Re-entrant calls (clicking
  /// the native close button again while the prompt is up) are ignored rather
  /// than stacking a second dialog.
  Future<void> requestClose() => _requestClose(context);

  bool _closePromptOpen = false;

  Future<void> _requestClose(BuildContext context) async {
    if (_closePromptOpen) return;
    // The fields still hold the message that just went out, so [_hasContent] is
    // true and the prompt would offer to save a sent message to Drafts.
    if (_sendSucceeded || !_hasContent) {
      widget.onClose();
      return;
    }

    final editorState = _htmlEditorKey.currentState;
    if (editorState != null) await editorState.hide();
    if (!context.mounted) return;

    _closePromptOpen = true;
    final action = await showDialog<_CloseAction>(
      context: context,
      barrierDismissible: true,
      builder: (_) => const _CloseDraftDialog(),
    );
    _closePromptOpen = false;

    if (!mounted) return;
    switch (action) {
      case _CloseAction.saveToDrafts:
        _draftTimer?.cancel();
        final error = await _saveDraft();
        if (!mounted) return;
        if (error == null) {
          widget.onClose();
        } else {
          if (editorState != null) await editorState.show();
          showNotice('Failed to save draft: $error');
        }
      case _CloseAction.delete:
        // Cancel before deleting: a pending autosave would otherwise re-upload
        // the draft the user just discarded — either when the timer fires or
        // via the flush in dispose(), which reads `_draftTimer.isActive`.
        _draftTimer?.cancel();
        await _deleteDraft();
        unawaited(_kDraftsRefreshChannel
            .invokeMethod<void>('notifyDraftChanged')
            .catchError((_) {}));
        if (mounted) widget.onClose();
      case null:
        if (editorState != null) await editorState.show();
        break;
    }
  }

  // Switch from HTML to plain text — asks for confirmation because it's lossy.
  Future<void> _switchToPlainText(BuildContext context) async {
    final editorState = _htmlEditorKey.currentState;
    if (editorState != null) await editorState.hide();
    if (!context.mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AdaptiveAlertDialog(
        backgroundColor: context.colors.surfacePanel,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        title: Text(
          'Switch to Plain Text?',
          style: TextStyle(
            color: context.colors.textPrimary,
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Text(
          'Switching to plain text will remove all formatting and inline images. '
          'This cannot be undone.',
          style: TextStyle(color: context.colors.textSecondary, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(
              'Keep HTML',
              style: TextStyle(color: context.colors.textMuted, fontSize: 13),
            ),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: Colors.red.shade600,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('Switch to Plain Text', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      if (mounted && editorState != null) await editorState.show();
      return;
    }
    if (!mounted) return;
    // confirmed — the HTML editor will be replaced by a plain text field,
    // so there's no need to un-hide it.

    final plainText = _stripHtml(_htmlBodyCache);
    // Remove inline attachments — they don't apply in plain text mode.
    setState(() {
      // The toolbar's toggle may have put the signature in, or taken it out.
      // Looked for above the quote only — the quote may carry an earlier
      // copy — and without spaces, since this conversion and the
      // signature's own lay lines out differently.
      final above = PlainComposition.locate(plainText, _signatureText);
      String key(String t) => t.replaceAll(RegExp(r'\s+'), '');
      _signatureHeldBack = widget.signatureHtml.isNotEmpty &&
          !above.foundSignature &&
          !key(plainText.substring(0, above.end))
              .endsWith(key(_signatureText));
      _bodyType = EmailBodyType.text;
      _localAttachments = _localAttachments.where((a) => !a.isInline).toList();
    });
    _bodyController.text = plainText;
    _scheduleDraftSave();
  }

  void _switchToHtml() {
    final plainText = _bodyController.text;
    final html = _plainToHtml(plainText);
    setState(() {
      _bodyType = EmailBodyType.html;
      _htmlBodyCache = html;
    });
    _htmlEditorKey.currentState?.setContent(html);
    _scheduleDraftSave();
  }

  // ---------------------------------------------------------------------------
  // AI side pane
  // ---------------------------------------------------------------------------

  /// Below this a phone splits the screen with the pane instead of docking it.
  static const double _assistantMinDockWidth = 720;

  /// The width the form and pane share, as last laid out.
  double? _assistantHostWidth;

  /// Docked beside the form, except on a touch screen too narrow to share,
  /// where it goes under the message instead. The desktop always docks.
  bool _dockAssistant(BuildContext context) =>
      !isTouchPlatform ||
      (_assistantHostWidth ?? MediaQuery.sizeOf(context).width) >=
          _assistantMinDockWidth;

  bool get _isReply =>
      widget.mode == ComposeMode.reply || widget.mode == ComposeMode.replyAll;
  bool get _isForward => widget.mode == ComposeMode.forward;

  /// The signature as the body carries it, for the editor to recognise and
  /// leave alone.
  String get _signatureText =>
      ComposeBodyBuilder.stripHtml(widget.signatureHtml);

  /// A reply or forward built here opens with the quoted message in the
  /// body, so not finding where it begins is a reason to stop — not to treat
  /// somebody else's mail as what the user wrote.
  bool get _requiresQuoteBoundary =>
      widget.draftEmail == null &&
      widget.originalEmail != null &&
      (_isReply || _isForward);

  /// Whether a body in which no quote boundary was found must still have
  /// one: only while the quoted message's text is still in it. Trimming the
  /// quote away is routine, and then all that is left is the user's.
  bool _quoteStillRequired(String compositionText) {
    final probe = _quoteProbe;
    return probe != null && _fold(compositionText).contains(probe);
  }

  /// The first 60 characters of the quoted original's text, whitespace
  /// folded — what [_quoteStillRequired] looks for. Null when this is not a
  /// reply or forward built here, or the original has no text. Computed once:
  /// the original never changes, and the editor is rebuilt on every keystroke
  /// of the header fields.
  late final String? _quoteProbe = () {
    if (!_requiresQuoteBoundary) return null;
    final original = widget.originalEmail!;
    final quoted = _fold(original.bodyType == EmailBodyType.html
        ? _stripHtml(original.body)
        : original.body);
    return quoted.isEmpty
        ? null
        : quoted.substring(0, math.min(60, quoted.length));
  }();

  static String _fold(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  ComposeAssistantCubit _ensureAssistantCubit() {
    final existing = _assistantCubit;
    if (existing != null) return existing;
    final cubit = ComposeAssistantCubit(
      runAssistant: sl<RunComposeAssistant>(),
      snapshot: _readDraftSnapshot,
    );
    // Proposals are applied from here, not from their cards, so a pane that
    // is closed — or a card the chat kit never builds — still gets them.
    _assistantSub = cubit.stream.listen((state) {
      for (final item in state.messages) {
        if (item is AiToolItem && item.name == ProposeDraftTool.toolName) {
          _settleProposal(item);
        }
      }
    });
    return _assistantCubit = cubit;
  }

  /// The proposal for a propose_draft call — one per call, for the card and
  /// the listener alike. It waits as "Putting it in…" until [_settleProposal]
  /// has read the call's result.
  DraftProposal _proposalFor(AiToolItem item) =>
      _proposals.putIfAbsent(item.id, () {
        final text = item.args['text'];
        return DraftProposal(text is String ? text.trim() : '', _applyProposal);
      });

  /// Puts a proposal into the message once its tool result says it passed
  /// ([ProposeDraftTool.wasApplied]) — never on a result without that
  /// verdict, and not when the tool refused it (a fact the user never gave, a header line; see
  /// [ProposeDraftTool]), when the card says why and offers it anyway. Each
  /// call is settled once. What the AI writes goes straight into the
  /// message; its card in the chat keeps Undo.
  void _settleProposal(AiToolItem item) {
    final proposal = _proposalFor(item);
    if (item.output == null || !_settledProposals.add(item.id)) return;
    final refusal = ProposeDraftTool.refusalIn(item.output);
    if (proposal.text.isEmpty) {
      proposal.refuse('The AI sent an empty message, so nothing was changed.');
    } else if (refusal != null) {
      proposal.refuse(_factRefusalText(refusal), overridable: true);
    } else if (!ProposeDraftTool.wasApplied(item.output)) {
      // Not this tool's verdict — the loop skipped the call (per-round
      // limit) or failed it — so the check never ran. Fail closed.
      proposal.refuse(
        'This version wasn\'t checked, so nothing was changed.',
        overridable: true,
      );
    } else {
      _proposalChain = _proposalChain.then((_) async {
        if (mounted) await proposal.apply();
      });
    }
  }

  static String _factRefusalText(DraftRefusal refusal) {
    final facts = refusal.introducedFacts;
    if (facts.isNotEmpty) {
      final list = facts.length > 4
          ? '${facts.take(4).join(', ')} and ${facts.length - 4} more'
          : facts.join(', ');
      return 'This version adds $list, which isn\'t in your message, what '
          'you asked for or the email you\'re answering — so nothing was '
          'changed. The AI was asked to try again without it.';
    }
    if (refusal.headerLine != null) {
      return 'This version has a "${refusal.headerLine}" line in the body, '
          'so nothing was changed.';
    }
    return 'This version contains hidden characters, so nothing was changed.';
  }

  void _toggleAssistant(BuildContext context) {
    _ensureAssistantCubit();
    if (!_dockAssistant(context)) {
      _headerExpandedBeforeSplit = _headerExpanded;
      _setHeaderExpanded(false);
      setState(() => _assistantSplit = true);
      return;
    }
    setState(() => _assistantOpen = !_assistantOpen);
  }

  void _closeAssistantSplit() {
    setState(() => _assistantSplit = false);
    if (_headerExpandedBeforeSplit) _setHeaderExpanded(true);
  }

  /// The form with the pane docked to its right. The form stays the Row's
  /// first child whether or not the pane is open, so opening it resizes the
  /// editor rather than remounting it — the desktop overlay re-reads its
  /// frame on layout.
  Widget _withAssistantPane(
      BuildContext context, AppColors c, Widget content) {
    if (!widget.scrollable) return content;
    return LayoutBuilder(builder: (context, constraints) {
      _assistantHostWidth = constraints.maxWidth;
      final cubit = _assistantCubit;
      final open = _assistantOpen && cubit != null && _dockAssistant(context);
      final paneWidth = (constraints.maxWidth * 0.4).clamp(280.0, 400.0);
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: content),
          if (open) ...[
            VerticalDivider(width: 1, thickness: 1, color: c.border),
            SizedBox(
              width: paneWidth,
              child: _buildAssistantPanel(
                cubit,
                onClose: () => setState(() => _assistantOpen = false),
              ),
            ),
          ],
        ],
      );
    });
  }

  Widget _buildAssistantPanel(
    ComposeAssistantCubit cubit, {
    required VoidCallback onClose,
    bool backNavigation = false,
  }) {
    return AgentChatPanel(
      cubit: cubit,
      onClose: onClose,
      useBackNavigation: backNavigation,
      welcomeTitle: _isReply || _isForward
          ? 'Ask me to write your message, review it, or change it. I only '
              'work on what you write above the quoted message.'
          : 'Ask me to write this message, review it, or change it.',
      hintText: 'Ask about this message…',
      onSend: (instruction) => unawaited(cubit.send(instruction)),
      toolCardBuilder: (item) => item.name == ProposeDraftTool.toolName
          ? DraftProposalCard(proposal: _proposalFor(item))
          : ToolCallCard(item: item),
      failureText: _assistantFailureText,
    );
  }

  /// Never a provider's raw error body (L12) — `failure.message` can carry
  /// one verbatim. Failures this app words itself are shown; anything from
  /// the wire is logged and replaced by a fixed message.
  static String _assistantFailureText(Failure failure) {
    switch (failure) {
      case NoProviderConfigured():
        return 'No AI provider is set up for composing. Choose one in '
            'Settings.';
      case UnsupportedFailure(:final message)
          when message == ComposeAssistantCubit.unreadableDraftMessage:
        return message;
      default:
        debugPrint('Compose AI turn failed: ${failure.message}');
        return "Couldn't get an answer from the AI. Please try again.";
    }
  }

  /// The message as it stands, for one assistant turn: what the user wrote
  /// above the quote (signature taken out when it is there unedited), the
  /// header fields, and the message being answered. Null when the quote's
  /// start can't be found in a body that should have one.
  Future<ComposeDraftSnapshot?> _readDraftSnapshot() async {
    final String draft;
    final bool signatureSeparated;
    if (_bodyType == EmailBodyType.html) {
      final composition =
          await _htmlEditorKey.currentState?.getComposition(_signatureText);
      if (composition == null) return null;
      if (!composition.foundBoundary &&
          _quoteStillRequired(composition.text)) {
        return null;
      }
      draft = composition.text;
      signatureSeparated = composition.foundSignature;
    } else {
      final body = _bodyController.text;
      final composition = PlainComposition.locate(body, _signatureText);
      if (!composition.foundBoundary &&
          _quoteStillRequired(composition.text(body))) {
        return null;
      }
      draft = composition.text(body);
      signatureSeparated = composition.foundSignature;
    }
    if (!mounted) return null;
    final original = widget.originalEmail;
    return ComposeDraftSnapshot(
      draft: draft,
      subject: _subjectController.text,
      to: List<String>.of(_toRecipients),
      cc: List<String>.of(_ccRecipients),
      isReply: _isReply,
      isForward: _isForward,
      signatureSeparated: signatureSeparated,
      originalMessage: original == null
          ? null
          : (original.bodyType == EmailBodyType.html
              ? _stripHtml(original.body)
              : original.body),
    );
  }

  /// Puts a proposal in place of what the user wrote, leaving the signature
  /// and the quoted message as they are. A refusal is shown on the proposal
  /// card itself, next to the button that was pressed.
  Future<DraftApplyOutcome> _applyProposal(String text) async {
    if (_bodyType == EmailBodyType.html) {
      final editor = _htmlEditorKey.currentState;
      if (editor == null) {
        return DraftApplyOutcome.refused(_proposalRefusal(''));
      }
      final before = await editor.getContent();
      final composition = await editor.getComposition(_signatureText);
      final requireBoundary = composition == null ||
          composition.foundBoundary ||
          _quoteStillRequired(composition.text);
      final refused = await editor.replaceComposition(
        _plainToHtml(text.trim()),
        _signatureText,
        requireBoundary: requireBoundary,
      );
      if (refused != null) {
        return DraftApplyOutcome.refused(_proposalRefusal(refused));
      }
      if (!mounted) return DraftApplyOutcome.refused(_proposalRefusal(''));
      _htmlBodyCache = await editor.getContent();
      _scheduleDraftSave();
      return DraftApplyOutcome.applied(() async {
        final current = _htmlEditorKey.currentState;
        if (current == null || !mounted) return;
        await current.setContent(before);
        _htmlBodyCache = before;
        _scheduleDraftSave();
      });
    }

    final body = _bodyController.text;
    final composition = PlainComposition.locate(body, _signatureText);
    if (!composition.foundBoundary &&
        _quoteStillRequired(composition.text(body))) {
      return DraftApplyOutcome.refused(_proposalRefusal('boundary'));
    }
    // The controller's listener schedules the draft save.
    _bodyController.text = composition.replace(body, text);
    return DraftApplyOutcome.applied(() async {
      if (mounted) _bodyController.text = body;
    });
  }

  static String _proposalRefusal(String reason) => switch (reason) {
        'boundary' => "Couldn't tell where your message ends and the quoted "
            'message begins, so nothing was changed. Copy it in instead.',
        'images' => 'Your message has pictures in it, which applying this '
            'would remove. Copy it in instead.',
        _ => "Couldn't update the message. Copy it in instead.",
      };

  void _addDroppedFiles(DropDoneDetails details) {
    Future.wait(details.files.map((f) async {
      try {
        String name;
        Uint8List bytes;
        if (await FileSystemEntity.isDirectory(f.path)) {
          (name, bytes) = await _readDroppedDirectory(f.path, f.name);
        } else {
          name = f.name;
          bytes = await readDroppedFileBytes(f);
        }
        return LocalAttachment(
          path: f.path,
          name: name,
          mimeType: LocalAttachment.mimeTypeFromName(name),
          bytes: bytes,
        );
      } catch (e, st) {
        debugPrint('Could not attach "${f.name}": $e\n$st');
        return null;
      }
    })).then((results) {
      final added = results.whereType<LocalAttachment>().toList();
      final failCount = results.length - added.length;
      if (!mounted) return;
      if (failCount > 0) {
        showNotice(failCount == 1
            ? 'Could not attach file: Windows denied access. Try copying it to your Desktop first.'
            : '$failCount files could not be attached: Windows denied access.');
      }
      if (added.isEmpty) return;

      if (_bodyType == EmailBodyType.html) {
        // In HTML mode, route image files inline into the editor body.
        final images = added.where((a) => a.mimeType.startsWith('image/')).toList();
        final nonImages = added.where((a) => !a.mimeType.startsWith('image/')).toList();

        for (final img in images) {
          _insertInlineImage(img);
        }
        if (nonImages.isNotEmpty) {
          setState(() => _localAttachments = [..._localAttachments, ...nonImages]);
          _scheduleDraftSave();
        }
      } else {
        setState(() => _localAttachments = [..._localAttachments, ...added]);
        _scheduleDraftSave();
      }
    });
  }

  // Handles an image pasted into the HTML editor. The editor sends the image
  // as a `data:<mime>;base64,<data>` URL; decode it into a real inline
  // attachment so the send-time cid: substitution embeds it properly (a raw
  // data: URI left in the body would be stripped by many mail servers).
  void _onImagePasted(String dataUri) {
    if (_bodyType != EmailBodyType.html) return;
    final comma = dataUri.indexOf(',');
    if (!dataUri.startsWith('data:') || comma < 0) return;
    final header = dataUri.substring(5, comma); // e.g. "image/png;base64"
    if (!header.contains('base64')) return;
    final mimeType = header.split(';').first;
    if (!mimeType.startsWith('image/')) return;

    Uint8List bytes;
    try {
      bytes = base64.decode(dataUri.substring(comma + 1));
    } catch (_) {
      return;
    }
    if (bytes.isEmpty) return;

    final ext = mimeType.split('/').last.split('+').first;
    final name =
        'pasted_image_${DateTime.now().millisecondsSinceEpoch}.$ext';
    _insertInlineImage(LocalAttachment(
      name: name,
      mimeType: mimeType,
      bytes: bytes,
    ));
  }

  void _insertInlineImage(LocalAttachment att) {
    final contentId =
        '${DateTime.now().millisecondsSinceEpoch}_${att.name.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_')}@nightmail';
    final inlineAtt = LocalAttachment(
      path: att.path,
      name: att.name,
      mimeType: att.mimeType,
      bytes: att.bytes,
      isInline: true,
      contentId: contentId,
    );
    setState(() => _localAttachments = [..._localAttachments, inlineAtt]);
    final dataUri = 'data:${att.mimeType};base64,${base64.encode(att.bytes)}';
    _htmlEditorKey.currentState?.insertImage(dataUri, contentId);
    _scheduleDraftSave();
  }

  Future<(String, Uint8List)> _readDroppedDirectory(
      String path, String displayName) async {
    if (Platform.isWindows) {
      final extPath = r'\\?\' + path.replaceAll('/', r'\');
      final extEscaped = extPath.replaceAll("'", "''");
      final plainEscaped = path.replaceAll('/', r'\').replaceAll("'", "''");

      final psResult = await Process.run('powershell', [
        '-NoProfile', '-NonInteractive', '-Command',
        "\$p = '$extEscaped'; \$plain = '$plainEscaped';"
            r" $zip = $p.TrimEnd('\') + '.zip';"
            r" if ([IO.File]::Exists($zip)) {"
            r"   Add-Type -AssemblyName System.IO.Compression.FileSystem;"
            r"   $arc = [IO.Compression.ZipFile]::OpenRead($zip);"
            r"   $entry = $arc.Entries|Sort-Object Length -Descending|Select-Object -First 1;"
            r"   if ($entry) {"
            r"     $ms = New-Object IO.MemoryStream; $s = $entry.Open();"
            r"     $s.CopyTo($ms); $s.Close(); $arc.Dispose();"
            r"     Write-Output 'COMPANION'; [Convert]::ToBase64String($ms.ToArray())"
            r"   } else { $arc.Dispose() }"
            r" } else {"
            r"   $tmp = [IO.Path]::Combine([IO.Path]::GetTempPath(),"
            r"           [IO.Path]::GetRandomFileName() + '.zip');"
            r"   Compress-Archive -LiteralPath $plain -DestinationPath $tmp -Force;"
            r"   Write-Output 'ZIPPED';"
            r"   [Convert]::ToBase64String([IO.File]::ReadAllBytes($tmp));"
            r"   Remove-Item $tmp -Force"
            r" }",
      ]);

      if (psResult.exitCode == 0) {
        final lines = (psResult.stdout as String).trimRight().split('\n');
        if (lines.length >= 2) {
          final marker = lines[0].trim();
          final b64 = lines.sublist(1).join('').trim();
          if (b64.isNotEmpty) {
            final bytes = base64Decode(b64);
            return marker == 'COMPANION'
                ? (displayName, bytes)
                : ('$displayName.zip', bytes);
          }
        }
      }
    } else {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final tempZip = '${Directory.systemTemp.path}/nm_$stamp.zip';
      final result = await Process.run(
        'zip', ['-r', tempZip, displayName],
        workingDirectory: Directory(path).parent.path,
      );
      if (result.exitCode == 0) {
        final bytes = await File(tempZip).readAsBytes();
        File(tempZip).delete().ignore();
        return ('$displayName.zip', bytes);
      }
    }

    throw Exception('Could not read directory: $path');
  }

  String get _baseTitle => switch (widget.mode) {
        ComposeMode.newEmail => 'New Email',
        ComposeMode.reply => 'Reply',
        ComposeMode.replyAll => 'Reply All',
        ComposeMode.forward => 'Forward',
      };

  String get _title {
    final subject = _subjectController.text.trim();
    return subject.isNotEmpty ? subject : _baseTitle;
  }

  List<String> _recipientsOf(String fieldId) => switch (fieldId) {
        'to' => _toRecipients,
        'cc' => _ccRecipients,
        _ => _bccRecipients,
      };

  void _setRecipientsOf(String fieldId, List<String> recipients) {
    switch (fieldId) {
      case 'to':
        _toRecipients = recipients;
      case 'cc':
        _ccRecipients = recipients;
      default:
        _bccRecipients = recipients;
    }
  }

  void _handleDrop(String address, String fromFieldId, String toFieldId) {
    if (fromFieldId == toFieldId) return;
    setState(() {
      _setRecipientsOf(
          fromFieldId, List.from(_recipientsOf(fromFieldId))..remove(address));
      final target = _recipientsOf(toFieldId);
      if (!target.contains(address)) {
        _setRecipientsOf(toFieldId, List.from(target)..add(address));
      }
    });
  }

  /// Fetches [ComposeForm.forwardAsAttachments] and adds them as attachments,
  /// or says in the notice strip why none could be. All or nothing, as on the
  /// phone. Resolves to the failure message, or null once they are attached.
  Future<String?> _attachForwardedMessages() async {
    final messages = widget.forwardAsAttachments;
    final result = await gatherForwardAttachments(
        messages, sl<GetRawEmailBytes>().call);
    if (!mounted) return null;
    final failure = result.fold<String?>(
      (message) => messages.length == 1
          ? "Couldn't attach the forwarded message: $message"
          : "Couldn't attach the forwarded messages: $message",
      (draft) {
        _localAttachments = [..._localAttachments, ...draft.attachments];
        return null;
      },
    );
    setState(() => _forwardFetchDone = true);
    if (failure != null) showNotice(failure);
    return failure;
  }

  /// Holds a send until the forwarded messages have been fetched, so it can
  /// never go without them. Answers false when the send must stop: the fetch
  /// failed *while Send was waiting*, so the user has not yet seen why the
  /// attachments are missing. A failure they were already shown is theirs to
  /// send past.
  Future<bool> _awaitForwardedAttachments() async {
    final pending = _forwardFetch;
    if (pending == null || _forwardFetchDone) return true;
    final failure = await pending;
    if (failure == null || !mounted) return mounted;
    setState(() => _sent = false);
    showNotice(failure);
    return false;
  }

  /// Shows [message] in the notice strip above the footer, replacing whatever
  /// it held. See [_notice] for why this is not a snack bar.
  void showNotice(String message) {
    if (!mounted) return;
    setState(() => _notice = message);
  }

  Future<void> _submit(BuildContext context) async {
    // Flips the Send button to its "Sending…" state immediately on tap, before
    // the async prep below (HTML extraction, draft-delete network calls) has a
    // chance to run — otherwise the button looks unresponsive for that gap.
    // A notice left over from the last attempt would otherwise read as the
    // result of this one.
    setState(() {
      _sent = true;
      _notice = null;
    });
    _draftTimer?.cancel();
    _toFieldKey.currentState?.flush();
    _ccFieldKey.currentState?.flush();
    _bccFieldKey.currentState?.flush();
    final to = _toRecipients;
    final cc = _ccRecipients;
    final bcc = _bccRecipients;
    final subject = _subjectController.text.trim();

    // Any recipient will do: To is optional in RFC 5322, and every provider
    // path delivers a Cc-only or Bcc-only message.
    if ((widget.mode == ComposeMode.newEmail ||
            widget.mode == ComposeMode.forward) &&
        to.isEmpty &&
        cc.isEmpty &&
        bcc.isEmpty) {
      setState(() {
        _sent = false;
        _headerExpanded = true;
      });
      showNotice('Please enter at least one recipient');
      return;
    }

    if (!context.mounted || !await _clearedByLimits(context)) return;
    if (!await _awaitForwardedAttachments()) return;
    if (!await _awaitCloudDownloads()) return;

    final String effectiveBody;
    final EmailBodyType effectiveBodyType;

    if (_bodyType == EmailBodyType.html) {
      final freshHtml = await _htmlEditorKey.currentState?.getContent();
      if (freshHtml != null) _htmlBodyCache = freshHtml;
      final html = _substituteInlineImageSrcs(_htmlBodyCache);
      effectiveBodyType = EmailBodyType.html;

      if (_hasOrphanedInlineImages(html)) {
        setState(() => _sent = false);
        if (!mounted) return;
        final editorState = _htmlEditorKey.currentState;
        if (editorState != null) await editorState.hide();
        if (!context.mounted) return;
        final sendAnyway = await _confirmSendWithBrokenImages(context);
        if (mounted && editorState != null) await editorState.show();
        if (sendAnyway != true) return;
        setState(() => _sent = true);
      }

      if (!context.mounted) return;
      final prepared = await prepareCloudLinksForSend(
        context: context,
        html: html,
        links: _cloudLinks,
        recipients: [...to, ...cc, ...bcc],
        showOverEditor: _overEditor,
        showNotice: showNotice,
      );
      if (prepared == null) {
        if (mounted) setState(() => _sent = false);
        return;
      }
      effectiveBody = prepared;
    } else {
      effectiveBody = _bodyController.text.trim();
      effectiveBodyType = EmailBodyType.text;
    }

    // The compose window is a separate process; windowManager.close() will kill
    // it as soon as ComposeSent fires. Delete the draft HERE, with await, so the
    // deletion completes before we dispatch (and before the process can be torn down).
    //
    // A save still on the wire (timer already fired, HTTP pending) — or queued
    // behind one — has to land first: until it does, _serverDraftId does not
    // yet name the draft it is about to create.
    await _settleDraftSaves();
    final draftId = _serverDraftId;
    _serverDraftId = null;
    if (draftId != null) {
      try {
        await sl<DeleteServerDraft>()(draftId);
      } catch (_) {}
      unawaited(_kDraftsRefreshChannel
          .invokeMethod<void>('notifyDraftChanged')
          .catchError((_) {}));
    }

    if (!context.mounted) return;
    context.read<ComposeBloc>().add(ComposeSubmitted(
          mode: widget.mode,
          originalMessageId: widget.originalEmail?.id,
          toAddresses: to,
          ccAddresses: cc,
          bccAddresses: bcc,
          subject: subject,
          body: effectiveBody,
          // The attachments themselves, not just their ids: Gmail mints a new
          // attachmentId on every fetch, so the forward matches on name + size.
          excludedAttachments: widget.mode == ComposeMode.forward
              ? (widget.originalEmail?.attachments ?? const <EmailAttachment>[])
                  .where((a) => _excludedAttachmentIds.contains(a.id))
                  .toList()
              : const [],
          bodyType: effectiveBodyType,
          newAttachments: _attachmentsForBody(effectiveBody),
          fromAccountId: _selectedAccountId,
        ));
  }

  static final _cidSrcPattern = RegExp(
      r'''<img\b[^>]*\bsrc\s*=\s*(["'])\s*cid:([^"']+?)\s*\1''',
      caseSensitive: false);

  // cid: references in [html] with no matching local attachment to supply the
  // bytes — they render as a broken-image icon wherever the message lands.
  Set<String> _unresolvedCids(String html) {
    final knownCids = _localAttachments
        .where((a) => a.isInline && a.contentId != null)
        .map((a) => a.contentId!)
        .toSet();
    return _cidSrcPattern
        .allMatches(html)
        .map((m) => m.group(2)!)
        .where((cid) => !knownCids.contains(cid))
        .toSet();
  }

  // True if the user's own editing introduced a broken inline image — e.g.
  // HTML pasted from another mail client that kept the source's cid reference
  // without the image bytes. Sending as-is bakes a permanently broken image
  // into the message.
  //
  // References the quoted original arrived with are excluded via
  // [_inheritedOrphanCids]: a long Outlook thread quotes cids from messages
  // several replies back without re-attaching the parts, so they are already
  // broken in the received message and the user cannot fix them. Warning on
  // every reply in such a thread would only train the dialog away.
  bool _hasOrphanedInlineImages(String html) =>
      _unresolvedCids(html).difference(_inheritedOrphanCids).isNotEmpty;

  Future<bool?> _confirmSendWithBrokenImages(BuildContext context) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AdaptiveAlertDialog(
        backgroundColor: context.colors.surfacePanel,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        title: Text(
          'Broken Image in Message',
          style: TextStyle(
            color: context.colors.textPrimary,
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Text(
          'This message references an inline image that isn\'t attached — likely '
          'from content pasted in from another app. The recipient (and you, when '
          'viewing this later) will see a broken image icon instead.',
          style: TextStyle(color: context.colors.textSecondary, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(
              'Go Back',
              style: TextStyle(color: context.colors.textMuted, fontSize: 13),
            ),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: Colors.red.shade600,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('Send Anyway', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
  }

  /// Checks the user's own send limits ("No email on weekends", Settings >
  /// General), read fresh because Settings is another window. A limit
  /// catches a slip, so the dialog names it; Send Anyway stays the user's
  /// call — it is their message, and the AI never presses Send.
  Future<bool> _clearedByLimits(BuildContext context) async {
    final texts = sl.isRegistered<AppSettings>()
        ? await sl<AppSettings>().loadActionLimits()
        : const <String>[];
    final limit =
        ActionLimit.blockingSend(ActionLimit.parseAll(texts), DateTime.now());
    if (limit == null) return true;
    if (!mounted) return false;
    setState(() => _sent = false);
    // The HTML editor is a platform view and would draw over the dialog.
    final editorState =
        _bodyType == EmailBodyType.html ? _htmlEditorKey.currentState : null;
    if (editorState != null) await editorState.hide();
    if (!context.mounted) return false;
    final sendAnyway = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AdaptiveAlertDialog(
        backgroundColor: context.colors.surfacePanel,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        title: Text(
          'Your Limit Says Not Now',
          style: TextStyle(
            color: context.colors.textPrimary,
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Text(
          '“${limit.text}” — ${limit.describe()} Change it in Settings › '
          'General.',
          style: TextStyle(color: context.colors.textSecondary, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(
              'Go Back',
              style: TextStyle(color: context.colors.textMuted, fontSize: 13),
            ),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('Send Anyway', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
    if (mounted && editorState != null) await editorState.show();
    if (sendAnyway != true || !mounted) return false;
    setState(() => _sent = true);
    return true;
  }

  // Replace data: URI src attrs with cid: references for inline images.
  String _substituteInlineImageSrcs(String html) {
    return html.replaceAllMapped(
      RegExp(r'<img\b[^>]*>', caseSensitive: false),
      (match) {
        final tag = match.group(0)!;
        final cidMatch =
            RegExp(r'data-cid="([^"]*)"').firstMatch(tag);
        if (cidMatch == null) return tag;
        final contentId = cidMatch.group(1)!;
        return tag.replaceFirst(
          RegExp(r'src="data:[^"]*"'),
          'src="cid:$contentId"',
        );
      },
    );
  }

  Future<void> _pickAttachments() async {
    final picked = await openFiles();
    if (!mounted || picked.isEmpty) return;
    final attachments = await Future.wait(
      picked.map((f) async => LocalAttachment(
        path: f.path,
        name: f.name,
        mimeType: LocalAttachment.mimeTypeFromName(f.name),
        bytes: await f.readAsBytes(),
      )),
    );
    setState(() => _localAttachments = [..._localAttachments, ...attachments]);
    _scheduleDraftSave();
  }

  Future<void> _onAttachRequested(
      BuildContext context, AttachSource source) async {
    switch (source) {
      case AttachSource.computer:
        await _pickAttachments();
      case AttachSource.cloudAttach:
        final files = await _overEditor(() => showCloudFilePicker(context,
            purpose: CloudFilePickerPurpose.attach,
            preferredAccountId: _selectedAccountId));
        if (files != null && files.isNotEmpty) _attachCloudFiles(files);
      case AttachSource.cloudLink:
        final files = await _overEditor(() => showCloudFilePicker(context,
            purpose: CloudFilePickerPurpose.link,
            preferredAccountId: _selectedAccountId));
        if (files != null && files.isNotEmpty) await _linkCloudFiles(files);
    }
  }

  /// Runs [dialog] with the editor webview hidden: on the desktop it is a
  /// native view laid over Flutter, so anything Flutter draws on top of it
  /// would be underneath it instead (docs/claude/webviews.md).
  Future<T?> _overEditor<T>(Future<T?> Function() dialog) async {
    final editorState = _htmlEditorKey.currentState;
    if (editorState != null) await editorState.hide();
    try {
      return await dialog();
    } finally {
      if (mounted && editorState != null) await editorState.show();
    }
  }

  /// Downloads each picked cloud file and adds it as an attachment once it
  /// lands. Runs in the background so the sender can keep writing; the notice
  /// strip says what is happening and what failed.
  void _attachCloudFiles(List<CloudFile> files) {
    showNotice(files.length == 1
        ? 'Downloading ${files.single.name}…'
        : 'Downloading ${files.length} files…');
    late final Future<void> download;
    download = () async {
      final failures = <String>[];
      for (final file in files) {
        final result = await sl<DownloadCloudFile>()(file);
        if (!mounted) return;
        result.match(
          (failure) => failures.add(failure is NetworkFailure
              ? "Couldn't download ${file.name}: you're offline"
              : "Couldn't attach ${file.name}: ${failure.message}"),
          (doc) {
            setState(() => _localAttachments = [
                  ..._localAttachments,
                  LocalAttachment(
                    name: doc.name,
                    mimeType: doc.contentType == 'application/octet-stream'
                        ? LocalAttachment.mimeTypeFromName(doc.name)
                        : doc.contentType,
                    bytes: doc.bytes,
                  ),
                ]);
            _scheduleDraftSave();
          },
        );
      }
      if (!mounted) return;
      setState(() {
        _cloudDownloads.remove(download);
        _notice = failures.isEmpty ? null : failures.join('\n');
      });
    }();
    _cloudDownloads.add(download);
  }

  /// Waits for [_attachCloudFiles] downloads still running. False when one
  /// failed (its notice is already showing): the sender decides whether to
  /// send without it.
  Future<bool> _awaitCloudDownloads() async {
    if (_cloudDownloads.isEmpty) return true;
    await Future.wait(_cloudDownloads.toList());
    if (!mounted) return false;
    if (_notice != null) {
      setState(() => _sent = false);
      return false;
    }
    return true;
  }

  /// Puts a link to each picked cloud file in the body at the caret, and
  /// remembers it so Send can check that the recipients can open it.
  Future<void> _linkCloudFiles(List<CloudFile> files) async {
    final editor = _htmlEditorKey.currentState;
    if (editor == null) return;
    final unlinkable = <String>[];
    for (final file in files) {
      final url = file.webUrl;
      if (url == null || url.isEmpty) {
        unlinkable.add(file.name);
        continue;
      }
      _cloudLinks[url] = file;
      await editor.insertCloudLink(url, file.name);
    }
    if (unlinkable.isNotEmpty) {
      showNotice('No link is available for ${unlinkable.join(', ')}');
    }
  }

  Future<void> _onLinkRequested(BuildContext context) async {
    final editorState = _htmlEditorKey.currentState;
    if (editorState != null) await editorState.hide();
    if (!context.mounted) return;

    final url = await showInsertLinkDialog(context);

    if (mounted && editorState != null) await editorState.show();
    if (url != null && url.isNotEmpty) {
      _htmlEditorKey.currentState?.insertLink(url);
    }
  }

  List<Widget> _buildFields(AppColors c, {Widget? fromTrailing}) => [
        _FromFieldRow(
          accounts: widget.accounts,
          selectedAccountId: _selectedAccountId,
          fallbackText: widget.fromAddress,
          onChanged: (id) => setState(() => _selectedAccountId = id),
          trailing: fromTrailing,
        ),
        const SizedBox(height: 8),
        RecipientInputField(
          key: _toFieldKey,
          label: 'To',
          labelWidth: composeLabelWidth(context),
          leading: const SizedBox(width: composeLabelGutter),
          fieldId: 'to',
          recipients: _toRecipients,
          onChanged: (r) {
            setState(() => _toRecipients = r);
            _scheduleDraftSave();
          },
          onDropAccepted: (address, fromFieldId) =>
              _handleDrop(address, fromFieldId, 'to'),
          showInput: true,
          hintText: 'recipient@example.com',
          accountId: _selectedAccountId,
          accountDomain: _selectedAccountDomain,
          onTabToNext: () => _ccFieldKey.currentState?.requestFocus(),
        ),
        const SizedBox(height: 8),
        RecipientInputField(
          key: _ccFieldKey,
          label: 'Cc',
          labelWidth: composeLabelWidth(context),
          leading: _BccExpander(expanded: _bccVisible),
          onLabelTap: _toggleBcc,
          fieldId: 'cc',
          recipients: _ccRecipients,
          onChanged: (r) {
            setState(() => _ccRecipients = r);
            _scheduleDraftSave();
          },
          onDropAccepted: (address, fromFieldId) =>
              _handleDrop(address, fromFieldId, 'cc'),
          showInput: true,
          hintText: 'cc@example.com',
          accountId: _selectedAccountId,
          accountDomain: _selectedAccountDomain,
          onTabToNext: _focusAfterCc,
          onTabToPrevious: () => _toFieldKey.currentState?.requestFocus(),
        ),
        if (_bccVisible) ...[
          const SizedBox(height: 8),
          RecipientInputField(
            key: _bccFieldKey,
            label: 'Bcc',
            labelWidth: composeLabelWidth(context),
            leading: const SizedBox(width: composeLabelGutter),
            fieldId: 'bcc',
            recipients: _bccRecipients,
            onChanged: (r) {
              setState(() => _bccRecipients = r);
              _scheduleDraftSave();
            },
            onDropAccepted: (address, fromFieldId) =>
                _handleDrop(address, fromFieldId, 'bcc'),
            showInput: true,
            hintText: 'bcc@example.com',
            accountId: _selectedAccountId,
            accountDomain: _selectedAccountDomain,
            onTabToNext: () => _subjectFocus.requestFocus(),
            onTabToPrevious: () => _ccFieldKey.currentState?.requestFocus(),
          ),
        ],
        const SizedBox(height: 8),
        _FieldRow(
          label: 'Subject',
          controller: _subjectController,
          enabled: true,
          hintText: 'Subject',
          focusNode: _subjectFocus,
        ),
        const SizedBox(height: 12),
        Divider(height: 1, color: c.border),
        const SizedBox(height: 12),
      ];

  Widget _buildBodyEditor(AppColors c) {
    if (_bodyType == EmailBodyType.html) {
      return HtmlEmailEditor(
        key: _htmlEditorKey,
        initialHtml: _htmlBodyCache,
        onFocusPrevious: _focusSubjectFromBody,
        autofocus: widget.mode == ComposeMode.reply ||
            widget.mode == ComposeMode.replyAll,
        onContentChanged: (html) {
          _htmlBodyCache = html;
          _scheduleDraftSave();
        },
        onLinkRequested: () => _onLinkRequested(context),
        onAttachRequested: (source) => _onAttachRequested(context, source),
        onImagePasted: _onImagePasted,
        onClickFocus: () {
          FocusManager.instance.primaryFocus?.unfocus();
          _scrollEditorIntoView();
        },
        onOverscroll: isTouchPlatform ? _applyEditorOverscroll : null,
        onEditorFocus: isTouchPlatform ? _onEditorFocus : null,
        onCaretMoved: isTouchPlatform ? _revealEditorCaret : null,
        enableScrollHandoff: isTouchPlatform,
        signatureHtml: widget.signatureHtml,
        signatureQuoteProbe: _quoteProbe ?? '',
      );
    }

    return TextField(
      controller: _bodyController,
      focusNode: _bodyFocus,
      maxLines: null,
      expands: true,
      textAlignVertical: TextAlignVertical.top,
      style: TextStyle(
        color: c.textPrimary,
        fontSize: 13,
        height: 1.5,
      ),
      decoration: InputDecoration(
        hintText: 'Write your message here…',
        hintStyle: TextStyle(color: c.textMuted, fontSize: 13),
        border: InputBorder.none,
        contentPadding: EdgeInsets.zero,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;

    return BlocListener<ComposeBloc, ComposeState>(
      listenWhen: (_, curr) => curr is ComposeSent || curr is ComposeError,
      listener: (_, state) {
        if (state is ComposeSent) {
          _sendSucceeded = true;
          _deleteDraft();
          return;
        }
        // A failed send has to hand the form back. [_sent] is what the footer
        // draws its "Sending…" shimmer from, so leaving it set strands the
        // window looking mid-send for good — the notice is the only sign
        // anything went wrong, and there is no way back to a live Send button.
        setState(() {
          _sent = false;
          _notice = (state as ComposeError).message;
        });
      },
      child: DropTarget(
        onDragDone: _addDroppedFiles,
        onDragEntered: (_) => setState(() => _isDragOver = true),
        onDragExited: (_) => setState(() => _isDragOver = false),
        child: _withAssistantPane(context, c, _buildContent(context, c)),
      ),
    );
  }

  Widget _buildContent(BuildContext context, AppColors c) {
    final forwardEmail =
        widget.mode == ComposeMode.forward ? widget.originalEmail : null;
    final visibleAttachments =
        _localAttachments.where((a) => !a.isInline).toList();

    if (widget.scrollable) {
      final footer = _Footer(
        onSend: () => _submit(context),
        onClose: () => _requestClose(context),
        isSubmitting: _sent,
        draftSavedAt: _lastDraftSavedAt,
        bodyType: _bodyType,
        onBodyTypeChanged: (val) {
          if (val == EmailBodyType.text) {
            _switchToPlainText(context);
          } else {
            _switchToHtml();
          }
        },
        onAiCompose: () => _toggleAssistant(context),
        aiActive: _assistantOpen,
        onInsertSignature:
            _plainSignatureHeldBack ? _insertSignature : null,
      );

      if (isTouchPlatform) {
        // On the desktop, below, the body editor keeps its own fixed
        // `Expanded` area because it's html_view's native overlay — a
        // platform view whose screen position is only recalculated on
        // layout, so nested in a scroll view it visually detaches as soon as
        // the page scrolls (the same split out_of_office_page.dart and
        // settings_page.dart make for their own editors). On a phone the
        // editor is webview_flutter's WebViewWidget, a real
        // platform view composited into the tree, so it scrolls with
        // everything else instead: fields, attachment chips and the editor
        // are all one scroll view, which is what leaves room to type once the
        // keyboard is up — the fixed layout below just handed the keyboard
        // whatever was left after the fields, which on a phone was often
        // nothing.
        //
        // With the header open, the editor's height is floored against the
        // *keyboard-less* screen height (`MediaQuery.sizeOf`, not
        // `viewInsets`), so it does not itself shrink when the keyboard
        // opens — the scroll viewport does, and the content becomes taller
        // than it, which is what lets the fields scroll away. With the header
        // folded there are no tall fields to scroll away: the summary sits
        // outside the scroll view and the editor fills exactly what is left
        // above the keyboard, toolbar included, so the page's own caret
        // reveal (`onCaretMoved`) has the whole of its scroller in sight.
        // `_scrollEditorIntoView` brings the editor back above the keyboard
        // in either case rather than leaving the user to find it by hand.
        //
        // Folding only adds or removes siblings *before* the `Expanded`, the
        // same as `_notice` after it, so the editor below is never reparented.
        const scrollPadding = EdgeInsets.fromLTRB(16, 16, 16, 8);
        const editorGap = 8.0;
        final foldedPadding = scrollPadding.copyWith(top: 0);
        //
        // With the AI pane open the screen splits: the message on top, the
        // pane below it in place of the footer, both added or removed as
        // siblings *after* the editor's `Expanded`, for the same reason. Back
        // closes the pane rather than the message.
        final split = _assistantSplit && _assistantCubit != null;
        return PopScope(
          canPop: !split,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && split) _closeAssistantSplit();
          },
          child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _TitleBar(title: _title, onClose: () => _requestClose(context)),
            Divider(height: 1, color: c.border),
            if (!_headerExpanded && !split) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
                child: _CollapsedFieldsSummary(
                  to: _toRecipients,
                  cc: _ccRecipients,
                  bcc: _bccRecipients,
                  subject: _subjectController.text,
                  attachmentCount: visibleAttachments.length +
                      (forwardEmail?.attachments
                              .where((a) =>
                                  !_excludedAttachmentIds.contains(a.id))
                              .length ??
                          0),
                  onExpand: () => _setHeaderExpanded(true),
                ),
              ),
              Divider(height: 1, color: c.border),
            ],
            Expanded(
              child: LayoutBuilder(builder: (context, constraints) {
                final editorHeight = _headerExpanded
                    ? math.max(260.0, MediaQuery.sizeOf(context).height * 0.42)
                    : math.max(
                        200.0,
                        constraints.maxHeight -
                            foldedPadding.vertical -
                            editorGap);
                return Stack(
                  children: [
                    SingleChildScrollView(
                      controller: _mobileBodyScrollController,
                      padding: _headerExpanded ? scrollPadding : foldedPadding,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Visibility(
                            visible: _headerExpanded,
                            maintainState: true,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                ..._buildFields(
                                  c,
                                  fromTrailing: _HeaderCollapseButton(
                                    onPressed: () =>
                                        _setHeaderExpanded(false),
                                  ),
                                ),
                                if (forwardEmail != null &&
                                    forwardEmail.attachments.isNotEmpty)
                                  _ForwardAttachmentChips(
                                    attachments: forwardEmail.attachments,
                                    excludedIds: _excludedAttachmentIds,
                                    onRemove: (id) => setState(
                                        () => _excludedAttachmentIds = [
                                              ..._excludedAttachmentIds,
                                              id
                                            ]),
                                  ),
                                if (visibleAttachments.isNotEmpty || !_forwardFetchDone)
                                  _LocalAttachmentChips(
                                    attachments: visibleAttachments,
                                    pendingCount: _forwardFetchDone
                                        ? 0
                                        : widget.forwardAsAttachments.length,
                                    onRemove: (att) => setState(() =>
                                        _localAttachments = _localAttachments
                                            .where((a) => a != att)
                                            .toList()),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(height: editorGap),
                          SizedBox(
                            key: _editorAreaKey,
                            height: editorHeight,
                            child: _buildBodyEditor(c),
                          ),
                        ],
                      ),
                    ),
                    if (_isDragOver)
                      const Positioned.fill(child: _DropOverlay()),
                  ],
                );
              }),
            ),
            if (_notice != null)
              _ComposeNotice(
                message: _notice!,
                onDismiss: () => setState(() => _notice = null),
              ),
            Divider(height: 1, color: c.border),
            if (split)
              Expanded(
                child: _buildAssistantPanel(
                  _assistantCubit!,
                  onClose: _closeAssistantSplit,
                  backNavigation: true,
                ),
              )
            else
              footer,
          ],
          ),
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TitleBar(title: _title, onClose: () => _requestClose(context)),
          Divider(height: 1, color: c.border),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: _buildFields(c),
            ),
          ),
          Expanded(
            child: Stack(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (forwardEmail != null &&
                          forwardEmail.attachments.isNotEmpty)
                        _ForwardAttachmentChips(
                          attachments: forwardEmail.attachments,
                          excludedIds: _excludedAttachmentIds,
                          onRemove: (id) => setState(
                              () => _excludedAttachmentIds = [
                                    ..._excludedAttachmentIds,
                                    id
                                  ]),
                        ),
                      if (visibleAttachments.isNotEmpty || !_forwardFetchDone)
                        _LocalAttachmentChips(
                          attachments: visibleAttachments,
                          pendingCount: _forwardFetchDone
                              ? 0
                              : widget.forwardAsAttachments.length,
                          onRemove: (att) => setState(() => _localAttachments =
                              _localAttachments.where((a) => a != att).toList()),
                        ),
                      Expanded(
                        flex: 2,
                        child: _buildBodyEditor(c),
                      ),
                      const SizedBox(height: 8),
                    ],
                  ),
                ),
                if (_isDragOver) const Positioned.fill(child: _DropOverlay()),
              ],
            ),
          ),
          if (_notice != null)
            _ComposeNotice(
              message: _notice!,
              onDismiss: () => setState(() => _notice = null),
            ),
          Divider(height: 1, color: c.border),
          footer,
        ],
      );
    }

    return SizedBox(
      width: 600,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TitleBar(title: _title, onClose: () => _requestClose(context)),
          Divider(height: 1, color: c.border),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ..._buildFields(c),
                if (forwardEmail != null && forwardEmail.attachments.isNotEmpty)
                  _ForwardAttachmentChips(
                    attachments: forwardEmail.attachments,
                    excludedIds: _excludedAttachmentIds,
                    onRemove: (id) => setState(
                        () => _excludedAttachmentIds = [..._excludedAttachmentIds, id]),
                  ),
                if (visibleAttachments.isNotEmpty || !_forwardFetchDone)
                  _LocalAttachmentChips(
                    attachments: visibleAttachments,
                    pendingCount: _forwardFetchDone
                        ? 0
                        : widget.forwardAsAttachments.length,
                    onRemove: (att) => setState(() => _localAttachments =
                        _localAttachments.where((a) => a != att).toList()),
                  ),
                Stack(
                  children: [
                    SizedBox(
                      height: forwardEmail != null ? 150 : 240,
                      child: _buildBodyEditor(c),
                    ),
                    if (_isDragOver) const Positioned.fill(child: _DropOverlay()),
                  ],
                ),
              ],
            ),
          ),
          if (_notice != null)
            _ComposeNotice(
              message: _notice!,
              onDismiss: () => setState(() => _notice = null),
            ),
          Divider(height: 1, color: c.border),
          _Footer(
            onSend: () => _submit(context),
            onClose: () => _requestClose(context),
            isSubmitting: _sent,
            draftSavedAt: _lastDraftSavedAt,
            bodyType: _bodyType,
            onBodyTypeChanged: (val) {
              if (val == EmailBodyType.text) {
                _switchToPlainText(context);
              } else {
                _switchToHtml();
              }
            },
            // [ComposeDialog] has no room for the side pane; nothing opens it.
            onAiCompose: null,
            onInsertSignature:
            _plainSignatureHeldBack ? _insertSignature : null,
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// The style every compose field label ("From", "To", "Cc", "Bcc",
/// "Subject") is drawn in; the colour is added where it is drawn.
const composeLabelStyle = TextStyle(fontSize: 12, fontWeight: FontWeight.w500);

/// Room before every label for the Cc row's Bcc expander, so the labels stay
/// in one column whether or not a row has one.
const composeLabelGutter = 18.0;

/// The width of the label column beside every compose field: the widest label
/// as this device will actually draw it, plus the gap to the field and the
/// [composeLabelGutter] before it.
///
/// A fixed 52 fit "Subject" at 12px in the desktop fonts at scale 1.0 and
/// nowhere else: on a phone, with its own font and a larger system text size
/// or the app's font scale up, the label wrapped to "Subje / ct". Measuring
/// keeps the fields aligned with one another at every size.
double composeLabelWidth(BuildContext context) {
  final style = DefaultTextStyle.of(context).style.merge(composeLabelStyle);
  final scaler = MediaQuery.textScalerOf(context);
  var widest = 0.0;
  for (final label in const ['From', 'To', 'Cc', 'Bcc', 'Subject']) {
    final painter = TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    )..layout();
    if (painter.width > widest) widest = painter.width;
    painter.dispose();
  }
  return composeLabelGutter + widest + 8;
}

String _stripHtml(String html) {
  return html
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<p[^>]*>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<div[^>]*>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</div>', caseSensitive: false), '')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
}

String _plainToHtml(String text) {
  if (text.isEmpty) return '';
  final escape = const HtmlEscape();
  return text.split('\n').map((line) {
    final escaped = escape.convert(line);
    return escaped.isEmpty ? '<div><br></div>' : '<div>$escaped</div>';
  }).join('');
}

// ---------------------------------------------------------------------------
// Supporting widgets
// ---------------------------------------------------------------------------

class _TitleBar extends StatelessWidget {
  const _TitleBar({required this.title, required this.onClose});
  final String title;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // The AI pane's header height, so the two dividers meet when it is open.
    return SizedBox(
      height: AgentChatPanel.headerHeight,
      child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          IconButton(
            icon: Icon(Icons.close, size: touchIcon(16), color: c.textMuted),
            padding: EdgeInsets.zero,
            constraints: BoxConstraints(
              minWidth: touchTarget(32),
              minHeight: touchTarget(32),
            ),
            onPressed: onClose,
          ),
        ],
      ),
      ),
    );
  }
}

class _FromFieldRow extends StatelessWidget {
  const _FromFieldRow({
    required this.accounts,
    required this.selectedAccountId,
    required this.fallbackText,
    required this.onChanged,
    this.trailing,
  });

  final List<Account> accounts;
  final String? selectedAccountId;
  final String fallbackText;
  final ValueChanged<String?> onChanged;

  /// Drawn at the end of the row; the phone layout's fold-up chevron.
  final Widget? trailing;

  static String _labelFor(Account a) => a.senderName.isNotEmpty
      ? '${a.senderName} <${a.emailAddress}>'
      : a.emailAddress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final label = SizedBox(
      width: composeLabelWidth(context),
      child: Padding(
        padding: const EdgeInsets.only(left: composeLabelGutter),
        child: Text(
          'From',
          style: TextStyle(
            color: c.textDimmed,
            fontSize: 12,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );

    if (accounts.length <= 1) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          label,
          Expanded(
            child: Text(
              accounts.isNotEmpty ? _labelFor(accounts.first) : fallbackText,
              style: TextStyle(color: c.textTertiary, fontSize: 13),
            ),
          ),
          ?trailing,
        ],
      );
    }

    final value =
        accounts.any((a) => a.id == selectedAccountId) ? selectedAccountId : accounts.first.id;

    // The dense dropdown centres its text in a 24px button; the label rides
    // on that text's baseline rather than the button's top edge, the same as
    // every other field row.
    return Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        label,
        Expanded(
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              value: value,
              isDense: true,
              isExpanded: true,
              dropdownColor: c.surfacePanel,
              style: TextStyle(color: c.textPrimary, fontSize: 13),
              items: accounts
                  .map((a) => DropdownMenuItem(
                        value: a.id,
                        child: Text(_labelFor(a), overflow: TextOverflow.ellipsis),
                      ))
                  .toList(),
              onChanged: onChanged,
            ),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// The phone layout's header, folded: who the message is to and what it is
/// about, on two lines, with a tap anywhere opening the full fields.
///
/// Cc and Bcc are counted at the end of the first line rather than listed
/// after the To names, where a long To list would ellipsize them away — a
/// recipient this message will go to is never out of sight (see `_showBcc`).
class _CollapsedFieldsSummary extends StatelessWidget {
  const _CollapsedFieldsSummary({
    required this.to,
    required this.cc,
    required this.bcc,
    required this.subject,
    required this.attachmentCount,
    required this.onExpand,
  });

  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final int attachmentCount;
  final VoidCallback onExpand;

  /// `Jane Doe <jane@example.com>` → `Jane Doe`; a bare address as it is.
  static String _shortName(String recipient) {
    final match = RegExp(r'^\s*"?([^"<]+?)"?\s*<').firstMatch(recipient);
    return match?.group(1)?.trim() ?? recipient.trim();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final labelStyle = composeLabelStyle.copyWith(color: c.textDimmed);
    final valueStyle = TextStyle(color: c.textPrimary, fontSize: 13);
    final mutedStyle = TextStyle(color: c.textMuted, fontSize: 13);
    final extras = [
      if (cc.isNotEmpty) 'Cc ${cc.length}',
      if (bcc.isNotEmpty) 'Bcc ${bcc.length}',
    ].join(' · ');

    return Semantics(
      button: true,
      label: 'Show all fields',
      child: InkWell(
        onTap: onExpand,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Text('To  ', style: labelStyle),
                        Expanded(
                          child: Text(
                            to.isEmpty
                                ? 'No recipients'
                                : to.map(_shortName).join(', '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: to.isEmpty ? mutedStyle : valueStyle,
                          ),
                        ),
                        if (extras.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: Text(extras, style: labelStyle),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subject.trim().isEmpty ? 'No subject' : subject,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: subject.trim().isEmpty
                          ? mutedStyle
                          : valueStyle.copyWith(fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              ),
              if (attachmentCount > 0) ...[
                const SizedBox(width: 8),
                Icon(Icons.attach_file, size: 16, color: c.textMuted),
                Text('$attachmentCount', style: labelStyle),
              ],
              const SizedBox(width: 4),
              Icon(Icons.expand_more, size: 24, color: c.textMuted),
            ],
          ),
        ),
      ),
    );
  }
}

/// Folds the phone layout's header back into [_CollapsedFieldsSummary].
class _HeaderCollapseButton extends StatelessWidget {
  const _HeaderCollapseButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: 'Hide fields',
      icon: Icon(Icons.expand_less, size: 24, color: context.colors.textMuted),
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 36, minHeight: 32),
      onPressed: onPressed,
    );
  }
}

/// The chevron before "Cc" that shows or hides the Bcc row. The tap itself
/// is handled by the row's label cell, so the icon is purely the indicator.
class _BccExpander extends StatelessWidget {
  const _BccExpander({required this.expanded});

  final bool expanded;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: expanded ? 'Hide Bcc' : 'Show Bcc',
      child: SizedBox(
        width: composeLabelGutter,
        child: Icon(
          expanded ? Icons.expand_more : Icons.chevron_right,
          size: 14,
          color: context.colors.textDimmed,
        ),
      ),
    );
  }
}

class _FieldRow extends StatelessWidget {
  const _FieldRow({
    required this.label,
    required this.controller,
    required this.enabled,
    required this.hintText,
    this.focusNode,
  });

  final String label;
  final TextEditingController controller;
  final bool enabled;
  final String hintText;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        SizedBox(
          width: composeLabelWidth(context),
          child: Padding(
            padding: const EdgeInsets.only(left: composeLabelGutter),
            child: Text(
              label,
              style: TextStyle(
                color: c.textDimmed,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ),
        Expanded(
          child: TextField(
            controller: controller,
            enabled: enabled,
            focusNode: focusNode,
            maxLines: null,
            style: TextStyle(
              color: enabled ? c.textPrimary : c.textTertiary,
              fontSize: 13,
            ),
            decoration: InputDecoration(
              hintText: enabled ? hintText : null,
              hintStyle: TextStyle(color: c.textMuted, fontSize: 13),
              border: InputBorder.none,
              contentPadding: EdgeInsets.zero,
              isDense: true,
            ),
          ),
        ),
      ],
    );
  }
}

class _ForwardAttachmentChips extends StatelessWidget {
  const _ForwardAttachmentChips({
    required this.attachments,
    required this.excludedIds,
    required this.onRemove,
  });

  final List<EmailAttachment> attachments;
  final List<String> excludedIds;
  final ValueChanged<String> onRemove;

  @override
  Widget build(BuildContext context) {
    final visible =
        attachments.where((a) => !excludedIds.contains(a.id)).toList();
    if (visible.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: visible
            .map((att) => _AttachmentChip(
                  attachment: att,
                  onRemove: () => onRemove(att.id),
                ))
            .toList(),
      ),
    );
  }
}

class _AttachmentChip extends StatelessWidget {
  const _AttachmentChip({required this.attachment, required this.onRemove});

  final EmailAttachment attachment;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(
        color: c.surfaceBase,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(14),
      ),
      padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.attach_file, size: 12, color: c.textMuted),
          const SizedBox(width: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: Text(
              attachment.name,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: c.textPrimary),
            ),
          ),
          const SizedBox(width: 2),
          InkWell(
            onTap: onRemove,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(Icons.close, size: 12, color: c.textMuted),
            ),
          ),
        ],
      ),
    );
  }
}

enum _CloseAction { saveToDrafts, delete }

class _CloseDraftDialog extends StatelessWidget {
  const _CloseDraftDialog();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AdaptiveAlertDialog(
      backgroundColor: c.surfacePanel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      title: Text(
        'Save draft?',
        style: TextStyle(
          color: c.textPrimary,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
      ),
      content: Text(
        'Would you like to save this email as a draft or discard it?',
        style: TextStyle(color: c.textSecondary, fontSize: 13),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(_CloseAction.delete),
          child: Text(
            'Delete',
            style: TextStyle(color: Colors.red.shade400, fontSize: 13),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            'Keep editing',
            style: TextStyle(color: c.textMuted, fontSize: 13),
          ),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.of(context).pop(_CloseAction.saveToDrafts),
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.accent,
            padding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text('Save to Drafts', style: TextStyle(fontSize: 13)),
        ),
      ],
    );
  }
}

class _LocalAttachmentChips extends StatelessWidget {
  const _LocalAttachmentChips({
    required this.attachments,
    required this.onRemove,
    this.pendingCount = 0,
  });

  final List<LocalAttachment> attachments;
  final ValueChanged<LocalAttachment> onRemove;

  /// Forwarded messages still being fetched, drawn as one chip with a spinner
  /// until they arrive as attachments of their own.
  final int pendingCount;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (pendingCount > 0)
            Container(
              decoration: BoxDecoration(
                color: c.surfaceBase,
                border: Border.all(color: c.border),
                borderRadius: BorderRadius.circular(14),
              ),
              padding: const EdgeInsets.fromLTRB(8, 5, 10, 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 10,
                    height: 10,
                    child: CircularProgressIndicator(
                        strokeWidth: 1.5, color: c.textMuted),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    pendingCount == 1
                        ? 'Attaching message…'
                        : 'Attaching $pendingCount messages…',
                    style: TextStyle(fontSize: 12, color: c.textMuted),
                  ),
                ],
              ),
            ),
          ...attachments.map((att) => Container(
                  decoration: BoxDecoration(
                    color: c.surfaceBase,
                    border: Border.all(color: c.border),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.attach_file, size: 12, color: c.textMuted),
                      const SizedBox(width: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 200),
                        child: Text(
                          att.name,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: c.textPrimary),
                        ),
                      ),
                      const SizedBox(width: 2),
                      InkWell(
                        onTap: () => onRemove(att),
                        borderRadius: BorderRadius.circular(10),
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child:
                              Icon(Icons.close, size: 12, color: c.textMuted),
                        ),
                      ),
                    ],
                  ),
                )),
        ],
      ),
    );
  }
}

class _DropOverlay extends StatelessWidget {
  const _DropOverlay();

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.accent.withValues(alpha: 0.08),
        border: Border.all(color: AppColors.accent, width: 2),
        borderRadius: BorderRadius.circular(8),
      ),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.attach_file_rounded, size: 40, color: AppColors.accent),
            SizedBox(height: 8),
            Text(
              'Drop files to attach',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: AppColors.accent,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Footer extends StatefulWidget {
  const _Footer({
    required this.onSend,
    required this.onClose,
    required this.isSubmitting,
    this.draftSavedAt,
    required this.bodyType,
    required this.onBodyTypeChanged,
    this.onAiCompose,
    this.aiActive = false,
    this.onInsertSignature,
  });
  final VoidCallback onSend;
  final VoidCallback onClose;
  // True from the moment Send is tapped, ahead of ComposeSending: the Bloc
  // event isn't dispatched until async prep (HTML extraction, draft-delete
  // calls) finishes, so waiting for the Bloc state alone leaves the button
  // looking unresponsive for that gap.
  final bool isSubmitting;
  final DateTime? draftSavedAt;
  final EmailBodyType bodyType;
  final ValueChanged<EmailBodyType> onBodyTypeChanged;
  // Opens or closes the AI side pane.
  final VoidCallback? onAiCompose;
  // The pane is open; the button is drawn pressed.
  final bool aiActive;
  // Puts back a signature an internal reply opened without. Null — and no
  // button — when there is none held back.
  final VoidCallback? onInsertSignature;

  @override
  State<_Footer> createState() => _FooterState();
}

class _FooterState extends State<_Footer> with SingleTickerProviderStateMixin {
  late final AnimationController _shimmer;
  StreamSubscription<ComposeState>? _sub;

  @override
  void initState() {
    super.initState();
    _shimmer = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sub?.cancel();
    final bloc = context.read<ComposeBloc>();
    _syncShimmer(bloc.state);
    _sub = bloc.stream.listen(_syncShimmer);
  }

  @override
  void didUpdateWidget(_Footer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isSubmitting != widget.isSubmitting) {
      _syncShimmer(context.read<ComposeBloc>().state);
    }
  }

  void _syncShimmer(ComposeState state) {
    if (_isSending(state)) {
      _shimmer.repeat();
    } else {
      _shimmer.stop();
      _shimmer.reset();
    }
  }

  // [isSubmitting] stays true for the rest of the form's life once Send is
  // pressed — nothing resets it on the way out, because the window is expected
  // to close. [ComposeSent] therefore has to win over it: a window that
  // outlives its own close request must say the message went, not go on
  // animating a send that finished.
  bool _isSending(ComposeState state) =>
      state is! ComposeSent &&
      (state is ComposeSending || widget.isSubmitting);

  @override
  void dispose() {
    _sub?.cancel();
    _shimmer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return BlocBuilder<ComposeBloc, ComposeState>(
      builder: (context, state) {
        final isSending = _isSending(state);
        final isSent = state is ComposeSent;
        // Editing controls are dead either side of the send; Cancel is not —
        // once the message has gone, closing the window is the one thing left
        // to do, and it is the only way out if the window failed to close
        // itself.
        final isLocked = isSending || isSent;
        final format = Container(
          height: touchRowHeight(26),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: c.surfaceBase,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: c.border),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<EmailBodyType>(
              value: widget.bodyType,
              isDense: true,
              dropdownColor: c.surfacePanel,
              style: TextStyle(color: c.textSecondary, fontSize: 11),
              items: const [
                DropdownMenuItem(
                  value: EmailBodyType.html,
                  child: Text('Rich Text'),
                ),
                DropdownMenuItem(
                  value: EmailBodyType.text,
                  child: Text('Plain Text'),
                ),
              ],
              onChanged: isLocked
                  ? null
                  : (val) {
                      if (val != null) widget.onBodyTypeChanged(val);
                    },
            ),
          ),
        );
        final draftSaved = <Widget>[
          if (widget.draftSavedAt != null) ...[
            const SizedBox(width: 8),
            Text(
              'Draft saved',
              style: TextStyle(color: c.textMuted, fontSize: 11),
            ),
          ],
        ];
        final actions = <Widget>[
          if (widget.onInsertSignature != null) ...[
            Tooltip(
              message: 'Insert signature',
              child: TextButton.icon(
                onPressed: isLocked ? null : widget.onInsertSignature,
                icon: const Icon(Icons.draw_outlined, size: 16),
                label: const Text('Signature', style: TextStyle(fontSize: 13)),
                style: TextButton.styleFrom(
                  foregroundColor: c.textSecondary,
                  padding: EdgeInsets.symmetric(
                      horizontal: 10, vertical: isTouchPlatform ? 8 : 6),
                  minimumSize: Size(0, touchTarget(0)),
                  tapTargetSize: isTouchPlatform
                      ? MaterialTapTargetSize.padded
                      : MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          TextButton.icon(
            onPressed: isLocked ? null : widget.onAiCompose,
            icon: const Icon(Icons.auto_awesome_rounded, size: 16),
            label: const Text('AI', style: TextStyle(fontSize: 13)),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.accent,
              backgroundColor: widget.aiActive
                  ? AppColors.accent.withValues(alpha: 0.14)
                  : null,
              padding: EdgeInsets.symmetric(
                  horizontal: 10, vertical: isTouchPlatform ? 8 : 6),
              minimumSize: Size(0, touchTarget(0)),
              tapTargetSize: isTouchPlatform
                  ? MaterialTapTargetSize.padded
                  : MaterialTapTargetSize.shrinkWrap,
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: isSending ? null : widget.onClose,
            style: isTouchPlatform
                ? null
                : TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
            child: Text(
              'Cancel',
              style: TextStyle(color: c.textMuted, fontSize: 13),
            ),
          ),
          const SizedBox(width: 8),
          if (isSending)
            AnimatedBuilder(
              animation: _shimmer,
              builder: (context, child) {
                final t = _shimmer.value;
                return Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 8),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment(-2 + t * 4, 0),
                      end: Alignment(-1 + t * 4, 0),
                      colors: [
                        AppColors.accent,
                        Colors.white.withValues(alpha: 0.30),
                        AppColors.accent,
                      ],
                    ),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: child,
                );
              },
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.send_rounded, size: 14, color: Colors.white),
                  SizedBox(width: 8),
                  Text(
                    'Sending…',
                    style: TextStyle(fontSize: 13, color: Colors.white),
                  ),
                ],
              ),
            )
          // Normally never seen: the window closes, or the dialog pops,
          // within a frame of the send landing. It is what is left on
          // screen when that close doesn't happen, and it has to read as
          // "gone", never as a send still in progress.
          else if (isSent)
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              decoration: BoxDecoration(
                color: AppColors.accent.withValues(alpha: 0.20),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.check_rounded,
                      size: 14, color: AppColors.accent),
                  const SizedBox(width: 8),
                  Text(
                    'Sent',
                    style: TextStyle(fontSize: 13, color: c.textSecondary),
                  ),
                ],
              ),
            )
          else
            FilledButton.icon(
              onPressed: widget.onSend,
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.accent,
                padding: EdgeInsets.symmetric(
                    horizontal: 16, vertical: isTouchPlatform ? 8 : 6),
                minimumSize: Size(0, touchTarget(0)),
                tapTargetSize: isTouchPlatform
                    ? MaterialTapTargetSize.padded
                    : MaterialTapTargetSize.shrinkWrap,
              ),
              icon: const Icon(Icons.send_rounded, size: 14),
              label: const Text(
                'Send',
                style: TextStyle(fontSize: 13),
              ),
            ),
        ];
        // On the desktop the one-line footer is the AI pane's input strip's
        // height less the divider above it, so that divider meets the top of
        // the pane's input box.
        final compact = !isTouchPlatform;
        return Padding(
          padding: EdgeInsets.symmetric(
              horizontal: 16, vertical: compact ? 0 : 10),
          child: LayoutBuilder(
            builder: (context, constraints) {
              // The desktop compose window is 600 wide and holds all of this
              // on one line. A phone does not — at a larger text size the
              // buttons alone are wider than the screen, and the Row used to
              // overflow with Send half off the right edge — so there the
              // actions take a line of their own, right-aligned.
              final oneLine = constraints.maxWidth >=
                  MediaQuery.textScalerOf(context).scale(460);
              if (oneLine) {
                final row = Row(
                  children: [format, ...draftSaved, const Spacer(), ...actions],
                );
                return compact
                    ? SizedBox(
                        height: AgentChatPanel.compactInputBarHeight - 1,
                        child: row,
                      )
                    : row;
              }
              final column = Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [format, ...draftSaved, const Spacer()]),
                  const SizedBox(height: 8),
                  Row(children: [const Spacer(), ...actions]),
                ],
              );
              return compact
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: column,
                    )
                  : column;
            },
          ),
        );
      },
    );
  }
}

/// The form's error strip: an error that stays until dismissed, with a copy
/// button for the long server/protocol messages a failed send comes back with.
/// Lives in the form's layout rather than a snack bar because on the desktop
/// the body editor is a native overlay that would paint over one — see
/// [ComposeFormState._notice].
class _ComposeNotice extends StatelessWidget {
  const _ComposeNotice({required this.message, required this.onDismiss});

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        decoration: BoxDecoration(
          color: c.errorBannerBg,
          border: Border.all(color: c.errorBannerBorder),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2, right: 8),
              child:
                  Icon(Icons.error_outline, size: 18, color: c.errorBannerText),
            ),
            Expanded(
              child: SelectableText(
                message,
                style: TextStyle(fontSize: 13, color: c.errorBannerText),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.copy, size: 16),
              color: c.errorBannerText,
              tooltip: 'Copy error',
              visualDensity: VisualDensity.compact,
              onPressed: () => Clipboard.setData(ClipboardData(text: message)),
            ),
            IconButton(
              icon: const Icon(Icons.close, size: 16),
              color: c.errorBannerText,
              tooltip: 'Dismiss',
              visualDensity: VisualDensity.compact,
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}
