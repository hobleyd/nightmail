import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:html_view/html_view.dart';
import 'package:flutter/material.dart';
import 'adaptive_alert_dialog.dart';
import 'cloud_drive_access_prompt.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:file_selector/file_selector.dart';
import 'package:open_file/open_file.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'html_body_view.dart';
import 'plain_text_body_view.dart';
import 'add_to_calendar_banner.dart';
import 'threat_warning_banner.dart';
import 'body_link_opener.dart';
import 'contact_hover_card.dart';
import 'forward_meeting_dialog.dart';
import 'cloud_document_preview_host.dart';
import 'invite_banner_parts.dart';
import 'report_junk_button.dart';
import 'report_phishing_consent.dart';
import 'date_time_fields.dart';
import 'event_edit_dialog.dart';

import '../../core/platform/touch_metrics.dart';
import '../../core/settings/app_settings.dart';
import '../../core/theme/app_colors.dart';
import '../../core/error/failures.dart';
import '../../core/utils/cloud_document_format.dart';
import '../../core/utils/ended_meeting_series.dart';
import '../../core/utils/latest_reply.dart';
import '../../core/utils/markdown_file.dart';
import '../../core/utils/meeting_conflicts.dart';
import '../../core/utils/junk_folder.dart';
import '../../core/utils/outgoing_folder.dart';
import '../../data/services/eml_parser.dart';
import '../../data/services/markdown_preview_service.dart';
import '../../data/services/office_preview_service.dart';
import '../../domain/entities/email.dart';
import '../../domain/entities/email_address.dart';
import '../../domain/entities/email_attachment.dart';
import '../../domain/entities/email_folder.dart';
import '../../domain/entities/meeting_invite.dart';
import '../../domain/entities/meeting_response.dart';
import '../../domain/usecases/check_sender_anomaly.dart';
import '../../domain/usecases/delete_email.dart';
import '../../domain/usecases/delete_superseded_meeting_invites.dart';
import '../../domain/usecases/download_attachment.dart';
import '../../domain/usecases/fetch_cloud_document.dart';
import '../../domain/usecases/cancel_meeting_from_email.dart';
import '../../domain/usecases/accept_proposed_time_from_email.dart';
import '../../domain/usecases/remove_cancelled_meeting.dart';
import '../../domain/entities/calendar_event.dart';
import '../../domain/entities/cloud_document.dart';
import '../../domain/usecases/get_calendar_events.dart';
import '../../domain/usecases/forward_meeting_from_email.dart';
import '../../domain/usecases/propose_new_time_from_email.dart';
import '../../domain/usecases/respond_to_meeting_invite.dart';
import '../../domain/usecases/send_email.dart';
import '../../domain/usecases/commitments/detect_commitments.dart';
import '../../domain/usecases/commitments/track_commitment.dart';
import 'commitments/track_commitment_dialog.dart';
import 'package:intl/intl.dart';
import '../../infrastructure/accounts/account.dart';
import '../../infrastructure/accounts/account_manager.dart';
import '../../injection_container.dart';
import '../blocs/calendar/calendar_bloc.dart';
import '../blocs/chat/chat_unread_cubit.dart';
import 'chat/share_email_to_chat_dialog.dart';
import '../blocs/calendar/calendar_event.dart';
import '../blocs/email_detail/email_detail_bloc.dart';
import '../blocs/email_detail/email_detail_event.dart';
import '../blocs/email_detail/email_detail_state.dart';
import '../blocs/email_list/email_list_bloc.dart';
import '../blocs/email_list/email_list_event.dart';
import '../blocs/email_list/email_list_state.dart';
import '../blocs/folder_list/folder_list_bloc.dart';
import '../blocs/folder_list/folder_list_event.dart';
import '../blocs/folder_list/folder_list_state.dart';
import '../blocs/home/home_cubit.dart';
import '../pages/compose_window.dart';
import 'email_date_formatter.dart';
import 'email_list_conversations.dart';
import 'email_selection.dart';

/// Attachment names can contain characters (e.g. `:` from a forwarded
/// subject line) that are illegal in Windows file paths. Strip them before
/// writing to disk so temp-file/save-as writes don't throw.
String _sanitizedFileName(String name) =>
    name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');

class ReadingPane extends StatelessWidget {
  const ReadingPane({super.key, this.onBack});

  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ColoredBox(
      color: c.surfaceReading,
      child: _OpenMessageListSync(child: _ThreadSwipeNavigator(onBack: onBack)),
    );
  }
}

/// What the pane should do about the message it is showing, given the folder
/// listing that has just arrived.
enum OpenMessageSyncAction { none, refresh, close }

/// Decides [OpenMessageSyncAction] for [open] against the folder listing in
/// [list]. [knownIds] is the same listing as the previous check saw it, or null
/// if there was no comparable previous one.
///
/// Kept pure and separate from the widget so the rules below can be tested
/// without a webview.
@visibleForTesting
OpenMessageSyncAction openMessageSyncAction({
  required Email open,
  required EmailListLoaded list,
  required Set<String>? knownIds,
}) {
  // Search results and a focused thread are not the folder's contents, so
  // nothing about them says whether the open message still exists.
  if (!list.isShowingFolder) return OpenMessageSyncAction.none;

  for (final row in list.emails) {
    if (row.id != open.id) continue;
    // Only the fields the pane and its toolbar act on. A stale isRead or
    // parentFolderId sends the wrong delta to the wrong folder's badge when
    // the message is deleted from here.
    final changed = row.isRead != open.isRead ||
        row.isFlagged != open.isFlagged ||
        row.parentFolderId != open.parentFolderId;
    return changed
        ? OpenMessageSyncAction.refresh
        : OpenMessageSyncAction.none;
  }

  // Absent from the folder it was listed in. That is not proof on its own:
  //  - a message opened from a task, from another folder, or parsed out of a
  //    .eml attachment was never in this listing at all, hence [knownIds];
  //  - a network refresh truncates the list back to its first page, so
  //    anything older than the oldest row left simply fell out of the loaded
  //    window rather than off the server.
  if (knownIds == null || !knownIds.contains(open.id)) {
    return OpenMessageSyncAction.none;
  }
  if (list.emails.isEmpty) return OpenMessageSyncAction.none;
  var oldest = list.emails.first.receivedDateTime;
  for (final e in list.emails) {
    if (e.receivedDateTime.isBefore(oldest)) oldest = e.receivedDateTime;
  }
  if (open.receivedDateTime.isBefore(oldest)) {
    return OpenMessageSyncAction.none;
  }
  return OpenMessageSyncAction.close;
}

/// Keeps the open message in step with the email list.
///
/// The pane is built from [EmailDetailBloc] alone, which never hears about a
/// poll — so a message read, flagged, moved or deleted on another machine left
/// it showing a stale copy, and after a remote delete Reply/Delete/Print acted
/// on a message that is no longer there. The list is what learns about all
/// four: the poller writes the folder's cache and the list repaints from it.
/// So watch the list rather than re-fetching the open message on a timer.
class _OpenMessageListSync extends StatefulWidget {
  const _OpenMessageListSync({required this.child});

  final Widget child;

  @override
  State<_OpenMessageListSync> createState() => _OpenMessageListSyncState();
}

class _OpenMessageListSyncState extends State<_OpenMessageListSync> {
  Set<String>? _knownIds;
  String? _knownFolderId;

  void _onListChanged(BuildContext context, EmailListState listState) {
    if (listState is! EmailListLoaded || !listState.isShowingFolder) {
      // Whatever is on screen now is not a folder listing this can be compared
      // against, so start again from the next one that is.
      _knownIds = null;
      return;
    }
    final knownIds =
        _knownFolderId == listState.currentFolderId ? _knownIds : null;
    _knownIds = {for (final e in listState.emails) e.id};
    _knownFolderId = listState.currentFolderId;

    final detail = context.read<EmailDetailBloc>().state;
    if (detail is! EmailDetailLoaded) return;
    final open = detail.email;

    switch (openMessageSyncAction(
      open: open,
      list: listState,
      knownIds: knownIds,
    )) {
      case OpenMessageSyncAction.none:
        break;
      case OpenMessageSyncAction.refresh:
        context
            .read<EmailDetailBloc>()
            .add(EmailDetailRefreshRequested(emailId: open.id));
      case OpenMessageSyncAction.close:
        context.read<EmailDetailBloc>().add(const EmailDetailCleared());
        context.read<HomeCubit>().clearEmail();
    }
  }

  @override
  Widget build(BuildContext context) {
    return BlocListener<EmailListBloc, EmailListState>(
      // Identity, not contents: every handler that changes the list emits a new
      // list instance, and the ones that don't (a spinner flipping) have
      // nothing here to react to.
      listenWhen: (prev, curr) {
        final p = prev is EmailListLoaded ? prev.emails : null;
        final c = curr is EmailListLoaded ? curr.emails : null;
        return !identical(p, c);
      },
      listener: _onListChanged,
      child: widget.child,
    );
  }
}

/// Renders [EmailDetailBloc]'s state (this pane's whole content, moved here
/// from [ReadingPane.build] so one widget can both read the swipe gesture and
/// drive the slide it triggers) and, on touch, swipes over the open message
/// move to the next/previous thread in whatever folder listing it came from:
/// right-to-left (a negative drag) goes forward, left-to-right goes back.
/// Never lands on a thread that is nothing but the user's own sent mail — see
/// [adjacentConversation].
///
/// Distance and velocity are both accepted as a trigger, the way a Dismissible
/// would: a slow deliberate drag released past the distance threshold with
/// little velocity, and a short flick released well short of it, should both
/// count as a swipe.
class _ThreadSwipeNavigator extends StatefulWidget {
  const _ThreadSwipeNavigator({this.onBack});

  final VoidCallback? onBack;

  @override
  State<_ThreadSwipeNavigator> createState() => _ThreadSwipeNavigatorState();
}

class _ThreadSwipeNavigatorState extends State<_ThreadSwipeNavigator> {
  static const _distanceThreshold = 80.0;
  static const _velocityThreshold = 300.0;
  static const _slideDuration = Duration(milliseconds: 450);

  /// The pointer a possible swipe is being tracked from, or null between
  /// gestures. A new down always takes over tracking (see [_onPointerDown])
  /// rather than only tracking the first pointer seen, so a stray up/cancel
  /// that never reaches this widget can't wedge it onto a dead id.
  int? _trackedPointer;
  double _dragTotalX = 0;
  double _dragTotalY = 0;
  VelocityTracker? _velocityTracker;

  /// +1 while the pending/last transition slides the incoming message in from
  /// the right (a forward swipe), -1 from the left (a backward swipe).
  int _direction = 1;

  /// True from the moment a swipe kicks off a load to the moment it settles
  /// into a real state (Loaded or Error). Two things read it: the builder
  /// below, to hold the outgoing message over the load's own transient
  /// `EmailDetailLoading` frame rather than flash it away early, and [build],
  /// to animate only the transition a swipe actually caused — a tap, a
  /// keyboard nav, a poll's refresh, all still switch instantly, as before.
  bool _swipeSettling = false;

  /// The last non-transient (Loaded/Error/Initial) child built and the key
  /// [AnimatedSwitcher] tracks it under, held over across a swipe's own
  /// `EmailDetailLoading` frame — see [_swipeSettling].
  Widget? _lastSettled;
  Key? _lastSettledKey;

  // A `Listener` rather than a `GestureDetector`: the message body scrolls
  // via a native WebView (see html_body_view.dart), which claims a drag that
  // starts on it only once no competing Flutter `GestureRecognizer` in the
  // arena wants it — that's what `WebViewWidget`'s default (empty)
  // `gestureRecognizers` means. A `HorizontalDragGestureRecognizer` here,
  // however narrowly scoped, still enters that same arena and holds up (or
  // outright wins) the platform view's own touches, which is what made
  // reading-pane scrolling stutter and misfire the moment this swipe gesture
  // was added — the compose editor hit the identical WebView-vs-ancestor-
  // recognizer conflict a day earlier (see html_email_editor.dart's
  // `EagerGestureRecognizer`), just from the other direction. A `Listener`
  // observes the same raw pointer stream without registering an arena
  // member, so the WebView's own scrolling is never contended for; the
  // horizontal-dominance check below is what keeps an ordinary vertical (or
  // diagonal) scroll from being misread as a swipe now that nothing is
  // stealing pixels from it to make that distinction moot.
  void _onPointerDown(PointerDownEvent event) {
    // Always starts fresh on the newest pointer rather than deferring to
    // whatever was tracked before: if a prior gesture's up/cancel never
    // reached us — plausible once a drag is inside a native platform view,
    // see the class doc — falling back to `??=` would leave `_trackedPointer`
    // wedged on a dead id and silently drop every swipe for the rest of the
    // session.
    _trackedPointer = event.pointer;
    _dragTotalX = 0;
    _dragTotalY = 0;
    _velocityTracker = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, event.position);
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (_trackedPointer != event.pointer) return;
    _dragTotalX += event.delta.dx;
    _dragTotalY += event.delta.dy;
    _velocityTracker?.addPosition(event.timeStamp, event.position);
  }

  void _onPointerUp(PointerUpEvent event) {
    if (_trackedPointer != event.pointer) return;
    _trackedPointer = null;
    final velocity = _velocityTracker?.getVelocity().pixelsPerSecond.dx ?? 0;
    _velocityTracker = null;
    final distanceX = _dragTotalX;
    final distanceY = _dragTotalY;
    // Never more horizontal intent than vertical — a scroll with some
    // sideways wobble must not be read as a swipe.
    if (distanceX.abs() <= distanceY.abs()) return;
    final isFlick = velocity.abs() > _velocityThreshold;
    final isDrag = distanceX.abs() > _distanceThreshold;
    if (!isFlick && !isDrag) return;
    final forward = isFlick ? velocity < 0 : distanceX < 0;
    _navigate(forward: forward);
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (_trackedPointer != event.pointer) return;
    _trackedPointer = null;
    _velocityTracker = null;
  }

  /// Reads the open message off the bloc rather than taking it as a
  /// constructor argument, since this widget's `BuildContext` has to survive
  /// the load `openEmailForReading` awaits on to mark the thread read.
  void _navigate({required bool forward}) {
    final detail = context.read<EmailDetailBloc>().state;
    if (detail is! EmailDetailLoaded) return;
    final current = detail.email;

    final listState = context.read<EmailListBloc>().state;
    // A search hit or a focused-thread view isn't the folder's own listing —
    // there is no "next in the folder" to swipe to from either.
    if (listState is! EmailListLoaded || !listState.isShowingFolder) return;

    final folder = _folderById(
        context.read<FolderListBloc>().state, listState.currentFolderId);
    // Must match the grouping the list itself drew its rows with, or this
    // walks a different order and (in Sent/Drafts/Outbox) rejects every
    // thread as "the user's own" — see [adjacentConversation].
    final anchorOnSelf = isOutgoingMailFolder(folder);

    final target = adjacentConversation(
      listState.emails,
      currentConversationId: current.conversationId ?? current.id,
      step: forward ? 1 : -1,
      selfAddress: sl<AccountManager>().activeAccount?.emailAddress,
      anchorOnSelf: anchorOnSelf,
    )?.anchor;
    if (target == null) return;

    setState(() {
      _direction = forward ? 1 : -1;
      _swipeSettling = true;
    });
    openEmailForReading(context, target, folder);
  }

  static EmailFolder? _folderById(FolderListState state, String? id) {
    if (id == null || state is! FolderListLoaded) return null;
    try {
      return state.folders.firstWhere((f) => f.id == id);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final gestureChild = BlocBuilder<EmailDetailBloc, EmailDetailState>(
      builder: (context, state) {
        // Whether *this* settle is the one a swipe caused — read before it's
        // cleared below, so the transition it triggers still animates even
        // though nothing here is "mid-swipe" by the time it lands.
        final animateThisChange = _swipeSettling;

        final Widget built;
        final Key key;
        if (_swipeSettling && state is EmailDetailLoading && _lastSettled != null) {
          // The load's own transient frame: hold the outgoing message rather
          // than let it flash away before the incoming one is ready to slide
          // in over it.
          built = _lastSettled!;
          key = _lastSettledKey!;
        } else {
          _swipeSettling = false;
          switch (state) {
            case EmailDetailInitial():
              built = const _EmptyState();
              key = const ValueKey('empty');
            case EmailDetailLoading():
              // On touch, the folder header's own spinner already
              // communicates loading; a second one here would just flash
              // blank/spin twice.
              built = isTouchPlatform
                  ? const SizedBox.shrink()
                  : Center(
                      child: CircularProgressIndicator(
                          color: AppColors.accent, strokeWidth: 2),
                    );
              key = const ValueKey('loading');
            case EmailDetailLoaded(:final email, :final senderAnomaly):
              built = _EmailView(
                key: ValueKey(email.id),
                email: email,
                senderAnomaly: senderAnomaly,
                onBack: widget.onBack,
                emlSource: state.emlSource,
              );
              key = ValueKey('email-${email.id}');
            case EmailDetailError(:final message):
              built = _ErrorState(message: message, onBack: widget.onBack);
              key = const ValueKey('error');
          }
          _lastSettled = built;
          _lastSettledKey = key;
        }

        return AnimatedSwitcher(
          duration: animateThisChange ? _slideDuration : Duration.zero,
          // Both sides need the *same* curve, and one symmetric about its
          // midpoint (`c(x) + c(1 - x) == 1`), or incoming and outgoing drift
          // out of lockstep — see the transitionBuilder comment below.
          switchInCurve: Curves.easeInOut,
          switchOutCurve: Curves.easeInOut,
          transitionBuilder: (child, animation) {
            final incoming = child.key == key;
            final dir = _direction.toDouble();
            // AnimatedSwitcher runs the *outgoing* entry's controller in
            // reverse, so its `animation` also counts down from 1 to 0 over
            // the transition — 1 (fully shown) at the instant it starts being
            // replaced, 0 (fully gone) once it's removed. Framed as "offscreen
            // at animation 0, home at animation 1" that is the same shape the
            // incoming entry already uses (0 = just-added and offscreen, 1 =
            // settled at home), so one Tween covers both roles; giving the
            // outgoing side `begin`/`end` the other way around (as this used
            // to) made it jump to offscreen the instant the swipe began and
            // drift back to home right as it was discarded — visually
            // indistinguishable from the incoming message sliding the
            // opposite way, which is what read as jumbled overlapping text.
            final offscreen = incoming ? Offset(dir, 0) : Offset(-dir, 0);
            return SlideTransition(
              position:
                  Tween<Offset>(begin: offscreen, end: Offset.zero).animate(animation),
              child: child,
            );
          },
          child: KeyedSubtree(key: key, child: built),
        );
      },
    );

    if (!isTouchPlatform) return gestureChild;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: gestureChild,
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.mark_email_read_outlined,
              size: 48, color: c.stateIcon),
          const SizedBox(height: 16),
          Text(
            'Select an email to read',
            style: TextStyle(color: c.stateText, fontSize: 14),
          ),
        ],
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.message, this.onBack});
  final String message;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (onBack != null)
          IconButton(
            icon: Icon(Icons.arrow_back_ios_new_rounded,
                size: touchIcon(16), color: c.textMuted),
            tooltip: 'Back',
            onPressed: onBack,
          ),
        Expanded(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.error_outline_rounded, color: c.textMuted, size: 36),
                  const SizedBox(height: 12),
                  Text(
                    message,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: c.textMuted, fontSize: 13),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// A `webFile` preview is anything loaded into the native webview via a file
// URL: a PDF, or a LibreOffice-produced PDF, or a generated office viewer.html.
enum _AttachmentPreviewKind { webFile, image, eml }

class _EmailView extends StatefulWidget {
  const _EmailView({
    super.key,
    required this.email,
    this.senderAnomaly,
    this.onBack,
    this.emlSource,
  });
  final Email email;
  final SenderAnomalyResult? senderAnomaly;
  final VoidCallback? onBack;

  /// See [EmailDetailLoaded.emlSource]. Non-null when this message was parsed
  /// from an `.eml` — a task attachment opened as mail — in which case its
  /// attachments are MIME paths and their bytes come back out of here.
  final Uint8List? emlSource;

  @override
  State<_EmailView> createState() => _EmailViewState();
}

class _EmailViewState extends State<_EmailView> {
  String? _previewPath;
  String? _previewName;
  String? _previewAttachmentId;

  /// The web address the previewed document came from, or null when it came
  /// from the message itself. A cloud document is still somebody's file on
  /// SharePoint or Drive — previewing it here must not be the only way to
  /// reach it — so the header's title opens this in the browser.
  String? _previewSourceUrl;
  _AttachmentPreviewKind? _previewKind;
  IconData _previewIcon = Icons.insert_drive_file_rounded;
  HtmlViewController? _bodyController;

  /// The bytes of one attachment of an `.eml`-sourced message, or null when
  /// this message came from a provider and its chips download normally.
  Future<List<int>?> Function(EmailAttachment)? get _emlBytesLoader {
    final source = widget.emlSource;
    if (source == null) return null;
    return (attachment) async {
      try {
        return await sl<EmlParser>()
            .attachmentBytes(source, attachmentId: attachment.id);
      } catch (_) {
        return null;
      }
    };
  }

  void _showPreview(_AttachmentPreviewKind kind, String path, String name,
      String attachmentId, IconData icon,
      {String? sourceUrl}) {
    setState(() {
      _previewKind = kind;
      _previewPath = path;
      _previewName = name;
      _previewAttachmentId = attachmentId;
      // Assigned on every path, not only the cloud one: an attachment shown
      // after a cloud document would otherwise inherit its link.
      _previewSourceUrl = sourceUrl;
      _previewIcon = icon;
      _bodyController = null; // HtmlBodyView leaves the tree
    });
  }

  void _closePreview() {
    setState(() {
      _previewKind = null;
      _previewPath = null;
      _previewName = null;
      _previewAttachmentId = null;
      _previewSourceUrl = null;
    });
  }

  // ---------------------------------------------------------------------------
  // Cloud document links (SharePoint/OneDrive, Google Drive)
  // ---------------------------------------------------------------------------

  /// The link currently being fetched, or null. Doubles as the "in flight"
  /// flag: a webview click is easy to land twice, and the second one must not
  /// start a second download of the same file.
  String? _fetchingCloudUrl;

  /// Fetches the document [link] names and shows it where an attachment
  /// preview would go.
  ///
  /// Returns false to mean "open it in the browser after all" — which is the
  /// answer for every case NightMail cannot improve on: no account can reach
  /// the file, the reader declined the permission, the file is not something
  /// this can draw. Only a genuine failure says anything on screen; the rest
  /// simply behave as the link did before.
  Future<bool> _previewCloudDocument(CloudDocumentLink link) async {
    // Desktop only, for the same reason an attachment chip on a phone opens in
    // the OS rather than previewing: the preview surfaces are built on the
    // native webview (`_WebFilePreview`), which mobile has no controller for.
    // The provider's own app or the browser handles it better there anyway.
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      return false;
    }
    if (_fetchingCloudUrl != null) {
      // Already fetching something. Swallow the click rather than opening a
      // browser tab on top of a preview that is about to appear.
      return true;
    }
    setState(() => _fetchingCloudUrl = link.url);
    try {
      var result = await sl<FetchCloudDocument>()(link);

      // The file scopes are asked for the first time a reader actually follows
      // a cloud link, not at sign-in — see AccountManager.requestCloudDriveAccess.
      final needsGrant = result.getLeft().toNullable();
      if (needsGrant is CloudDriveAccessNotGranted) {
        if (!mounted) return true;
        final granted = await _askForCloudDriveAccess(needsGrant);
        if (!granted || !mounted) return granted;
        result = await sl<FetchCloudDocument>()(link);
      }

      final document = result.toNullable();
      if (document == null) {
        final failure = result.getLeft().toNullable();
        debugPrint('[CloudPreview] fetch failed: ${failure.runtimeType}: '
            '${failure?.message}');
        // "Nothing here can open this" is not worth a message: the browser is
        // about to open it, which is what the reader asked for. A server or
        // network failure is, because the browser may not fare better.
        if (failure != null && failure is! CloudDriveFailure && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text('Could not preview document: ${failure.message}')));
        }
        return false;
      }
      if (!mounted) return true;
      return await _showCloudDocument(link, document);
    } finally {
      if (mounted) setState(() => _fetchingCloudUrl = null);
    }
  }

  /// Writes the fetched bytes to a temp file and routes them to the same three
  /// preview surfaces an attachment uses.
  Future<bool> _showCloudDocument(
      CloudDocumentLink link, CloudDocument document) async {
    // Read before the first await, so the markdown render below is not asking
    // a possibly-unmounted context what theme it is in.
    final dark = Theme.of(context).brightness == Brightness.dark;
    final dir = await getTemporaryDirectory();
    // A provider-converted document keeps its original title but is a PDF now,
    // and the webview decides what it is looking at by extension.
    final fileName = document.convertedToPdf
        ? '${_stem(document.name)}.pdf'
        : document.name;
    final file = File('${dir.path}/${_sanitizedFileName(fileName)}');
    await file.writeAsBytes(document.bytes);
    if (!mounted) return true;

    final format = document.convertedToPdf
        ? CloudDocumentFormat.pdf
        : cloudDocumentFormatFor(
            name: document.name, contentType: document.contentType);
    final icon = _AttachmentChipState._iconFor(document.contentType, fileName);
    debugPrint('[CloudPreview] fetched "${document.name}" '
        '(${document.contentType}, ${document.bytes.length} bytes) as '
        '${format?.name ?? 'unpreviewable'}');

    switch (format) {
      case CloudDocumentFormat.pdf:
      case CloudDocumentFormat.plainText:
        _showPreview(_AttachmentPreviewKind.webFile, file.path, document.name,
            link.url, icon,
            sourceUrl: link.url);
        return true;
      case CloudDocumentFormat.markdown:
        final rendered = await sl<MarkdownPreviewService>()
            .buildPreview(document.bytes, dark: dark);
        if (!mounted) return true;
        _showPreview(_AttachmentPreviewKind.webFile, rendered, document.name,
            link.url, icon,
            sourceUrl: link.url);
        return true;
      case CloudDocumentFormat.image:
        _showPreview(_AttachmentPreviewKind.image, file.path, document.name,
            link.url, icon,
            sourceUrl: link.url);
        return true;
      case CloudDocumentFormat.officeConvertible:
        // Only reached when the provider would not convert it — an uploaded
        // Office file in Drive, which Drive cannot render without write access.
        final path = await _officePreviewPath(file.path, document.name);
        if (path == null) {
          debugPrint('[CloudPreview] local Office conversion failed');
        }
        if (path == null || !mounted) return false;
        _showPreview(_AttachmentPreviewKind.webFile, path, document.name,
            link.url, icon,
            sourceUrl: link.url);
        return true;
      case null:
        return false;
    }
  }

  /// The local Office preview for a file the provider declined to convert:
  /// an ArtCraft CLI or LibreOffice → PDF when one is installed, else the
  /// bundled JS viewer for the three OOXML formats it can read. Null when none
  /// applies, which sends the link to the browser.
  Future<String?> _officePreviewPath(String docPath, String name) async {
    final svc = sl<OfficePreviewService>();
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    final jsFormat = switch (ext) {
      'docx' => OfficeFormat.docx,
      'xlsx' => OfficeFormat.xlsx,
      'pptx' => OfficeFormat.pptx,
      _ => null,
    };
    final pdf = await svc.convertWithArtCraft(docPath) ??
        await svc.convertToPdf(docPath);
    if (pdf != null) return pdf;
    if (jsFormat == null) return null;
    return svc.buildJsViewer(docPath, jsFormat);
  }

  static String _stem(String name) {
    final dot = name.lastIndexOf('.');
    return dot <= 0 ? name : name.substring(0, dot);
  }

  /// See [askForCloudDriveAccess].
  Future<bool> _askForCloudDriveAccess(CloudDriveAccessNotGranted failure) =>
      askForCloudDriveAccess(context, failure);

  Future<void> _doPrint(BuildContext context) async {
    final ctrl = _bodyController;
    if (ctrl != null) {
      try {
        await ctrl.printCurrent();
      } catch (_) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Print failed')),
        );
      }
      return;
    }

    // Fallback: plain text email, mobile, or preview-mode HTML.
    await Printing.layoutPdf(
      name: widget.email.subject,
      onLayout: (_) async => _buildPlainTextPdf(widget.email),
    );
  }

  static Future<Uint8List> _buildPlainTextPdf(Email email) async {
    final doc = pw.Document();
    doc.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        build: (ctx) => [
          pw.Text(
            email.subject,
            style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 16),
          ),
          pw.SizedBox(height: 6),
          pw.Text(
            'From: ${email.from.displayName} <${email.from.address}>',
            style: const pw.TextStyle(fontSize: 10),
          ),
          pw.Text(
            'Date: ${formatEmailDateLong(email.receivedDateTime)}',
            style: const pw.TextStyle(fontSize: 10),
          ),
          pw.SizedBox(height: 8),
          pw.Divider(),
          pw.SizedBox(height: 8),
          pw.Text(
            email.body,
            style: const pw.TextStyle(fontSize: 11),
          ),
        ],
      ),
    );
    return doc.save();
  }

  /// A plain (unbounded-height) child of the outer `Column`, [_EmailHeader]
  /// starves the body below it when a long To/Cc list wraps across enough
  /// lines: nothing here scrolls, so on a phone the header can eat the whole
  /// pane and leave the message unreachable — no drag over the header has
  /// anywhere to send its scroll. Touch-only, matching where a long
  /// recipient list is actually likely to exceed the available height;
  /// desktop's tall reading pane has never needed this and capping it there
  /// too would fight the header's `SelectionArea` (native Cmd+C selection)
  /// for no reason. [constraints] is this view's own — from the
  /// `LayoutBuilder` around the whole `Column` — not the screen's, so the
  /// cap tracks the pane's real height in the iPad/Split View desktop
  /// layout too.
  Widget _buildHeader(BoxConstraints constraints) {
    final header = _EmailHeader(
      email: widget.email,
      senderAnomaly: widget.senderAnomaly,
      onAttachmentPreview: _showPreview,
      activePreviewAttachmentId: _previewAttachmentId,
      bytesLoader: _emlBytesLoader,
    );
    if (!isTouchPlatform) return header;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: constraints.maxHeight * 0.4),
      child: SingleChildScrollView(child: header),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final calendarAvailable =
        sl<AccountManager>().calendarDatasource != null;
    final meetingType = widget.email.meetingInvite?.type;
    // CallbackShortcuts handles Cmd-P / Ctrl-P when the WKWebView overlay
    // does not hold native keyboard focus (plain text emails, or when focus
    // is on the email list / toolbar). For HTML emails where the WebView
    // HAS native focus, the NSEvent monitor in WebKitView.swift intercepts
    // instead (and consumes the event so this path never fires in that case).
    // Published for the body renderers: a SharePoint/OneDrive or Drive link in
    // the body previews here, into the same surface the attachment chips use.
    return CloudDocumentPreviewHost(
      onPreview: _previewCloudDocument,
      child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyP, meta: true):
            () => _doPrint(context),
        const SingleActivator(LogicalKeyboardKey.keyP, control: true):
            () => _doPrint(context),
      },
      child: LayoutBuilder(
        builder: (context, constraints) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
        _ReadingPaneToolbar(
          email: widget.email,
          onBack: widget.onBack,
          onPrint: () => _doPrint(context),
        ),
        Divider(height: 1, color: c.border),
        _buildHeader(constraints),
        Divider(height: 1, color: c.border),
        // Above any meeting banner: a phishing "invitation" must not lead with
        // an Accept button.
        if (ThreatWarningBanner.messageFor(widget.email.threatVerdict) != null)
          ThreatWarningBanner(email: widget.email),
        if (calendarAvailable && meetingType == MeetingEmailType.invitation) ...[
          _MeetingInviteBanner(email: widget.email),
          Divider(height: 1, color: c.border),
        ],
        if (calendarAvailable && meetingType == MeetingEmailType.cancellation) ...[
          _MeetingCancellationBanner(email: widget.email),
          Divider(height: 1, color: c.border),
        ],
        if (calendarAvailable && meetingType == MeetingEmailType.declineNotification) ...[
          _MeetingDeclineNotificationBanner(email: widget.email),
          Divider(height: 1, color: c.border),
        ],
        if (calendarAvailable && meetingType == MeetingEmailType.proposedNewTime) ...[
          _MeetingProposedTimeBanner(email: widget.email),
          Divider(height: 1, color: c.border),
        ],
        if (calendarAvailable && meetingType == MeetingEmailType.publishedEvent) ...[
          AddToCalendarBanner(email: widget.email),
          Divider(height: 1, color: c.border),
        ],
        // MeetingEmailType.responseNotification draws no banner on purpose: an
        // attendee's RSVP coming back to the organizer asks nothing of them.
        if (_fetchingCloudUrl != null) const _CloudDocumentLoadingBar(),
        Expanded(
          child: switch (_previewKind) {
            _AttachmentPreviewKind.webFile => _WebFilePreview(
                key: ValueKey(_previewPath),
                filePath: _previewPath!,
                fileName: _previewName!,
                icon: _previewIcon,
                sourceUrl: _previewSourceUrl,
                onClose: _closePreview,
              ),
            _AttachmentPreviewKind.image => _ImagePreview(
                key: ValueKey(_previewPath),
                filePath: _previewPath!,
                fileName: _previewName!,
                sourceUrl: _previewSourceUrl,
                onClose: _closePreview,
              ),
            _AttachmentPreviewKind.eml => _EmlPreview(
                key: ValueKey(_previewPath),
                filePath: _previewPath!,
                fileName: _previewName!,
                onClose: _closePreview,
                onAttachmentPreview: _showPreview,
                activePreviewAttachmentId: _previewAttachmentId,
              ),
            null => _EmailBody(
                email: widget.email,
                onControllerReady: (ctrl) {
                  if (mounted) setState(() => _bodyController = ctrl);
                },
              ),
          },
        ),
      ],
    ),
      ),
    ),
    );
  }
}

/// Shown while a linked cloud document is being fetched.
///
/// A body link has no chip to spin, unlike an attachment, and a click that does
/// nothing visible for two seconds reads as a click that missed.
class _CloudDocumentLoadingBar extends StatelessWidget {
  const _CloudDocumentLoadingBar();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      color: c.badgeBg,
      child: Row(
        children: [
          SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(
              strokeWidth: 1.5,
              color: AppColors.accent,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            'Opening document…',
            style: TextStyle(color: c.textTertiary, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _ReadingPaneToolbar extends StatelessWidget {
  const _ReadingPaneToolbar({required this.email, this.onBack, this.onPrint});
  final Email email;
  final VoidCallback? onBack;
  final VoidCallback? onPrint;

  Future<void> _openComposeWindow(BuildContext context, ComposeMode mode) async {
    // [onSent] is the phone's path only — there the compose screen runs in
    // this window. The desktop sub-window reports its send over
    // [MailSentChannel] instead and never calls back.
    final emailList = context.read<EmailListBloc>();
    await ComposeWindowApp.open(
      context,
      mode: mode,
      originalEmail: email,
      onSent: () {
        onBack?.call();
        emailList.add(EmailListMessageSent(
          conversationId: email.conversationId,
          sentAt: DateTime.now(),
        ));
      },
    );
  }

  Future<void> _confirmAndDelete(BuildContext context) async {
    final settings = sl<AppSettings>();
    final confirm = await settings.loadConfirmDeleteEmail();
    if (!context.mounted) return;

    if (confirm) {
      final account = sl<AccountManager>().activeAccount;
      final targetFolder =
          account is ImapAccount ? 'Trash' : 'Deleted Items';

      bool dontAskAgain = false;

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AdaptiveAlertDialog(
            title: const Text('Delete email', style: TextStyle(fontSize: 15)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Move this email to $targetFolder?',
                  style: const TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: Checkbox(
                        value: dontAskAgain,
                        onChanged: (val) => setDialogState(
                          () => dontAskAgain = val ?? false,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      "Don't ask again",
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Delete',
                    style: TextStyle(color: Colors.redAccent)),
              ),
            ],
          ),
        ),
      );

      if (dontAskAgain) {
        await settings.saveConfirmDeleteEmail(false);
      }

      if (confirmed != true || !context.mounted) return;
    }

    if (!context.mounted) return;

    final result =
        await sl<DeleteEmail>()(DeleteEmailParams(id: email.id));

    if (!context.mounted) return;

    result.fold(
      (f) => ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(f.message)),
      ),
      (_) {
        context.read<EmailDetailBloc>().add(const EmailDetailCleared());
        context.read<HomeCubit>().clearEmail();
        context.read<EmailListBloc>().add(
              EmailListGhostRemoved(emailId: email.id),
            );
        if (!email.isRead && email.parentFolderId != null) {
          context.read<FolderListBloc>().add(
                FolderListUnreadCountChanged(
                  folderId: email.parentFolderId!,
                  unreadCountDelta: -1,
                  totalCountDelta: -1,
                ),
              );
        } else if (email.parentFolderId != null) {
          context.read<FolderListBloc>().add(
                FolderListUnreadCountChanged(
                  folderId: email.parentFolderId!,
                  unreadCountDelta: 0,
                  totalCountDelta: -1,
                ),
              );
        }
      },
    );
  }

  /// Opens a new meeting with everyone on this email as its guests and the
  /// message as its notes — the "turn this thread into a meeting" step that
  /// otherwise means copying addresses across by hand.
  ///
  /// The guests are the sender plus every To/Cc recipient, minus this account
  /// (the form does not list the organizer among the guests) and minus
  /// duplicates. The notes are the newest message only, not the quoted
  /// history under it ([latestReplyText]); the title is the subject with its
  /// reply/forward prefixes taken off.
  Future<void> _openMeetingRequest(BuildContext context) async {
    final account = sl<AccountManager>().activeAccount;
    final self = account?.emailAddress.trim().toLowerCase();
    final seen = <String>{};
    final guests = <String>[];
    for (final a in [email.from, ...email.toRecipients, ...email.ccRecipients]) {
      final address = a.address.trim();
      if (address.isEmpty) continue;
      final key = address.toLowerCase();
      if (key == self || !seen.add(key)) continue;
      guests.add(address);
    }

    await EventEditDialog.show(
      context,
      accountId: account?.id,
      isO365Account: account is MicrosoftAccount,
      isGmailAccount: account is GmailAccount,
      isNightmailServerAccount:
          account is MicrosoftAccount && account.isNightmailServer,
      initialSubject: meetingTitleForSubject(email.subject),
      initialAttendees: guests,
      initialDescription: latestReplyText(email.body, email.bodyType),
    );
  }

  /// [Icons.add_comment_outlined]'s ink centre sits 6% of its size above
  /// the box's, measured against the reply, forward and calendar glyphs.
  static const _shareToChatNudge = 0.06;

  /// Whether the active account has a chat system to share to — its own
  /// chat or a connected Slack workspace ([ChatUnreadState.sources]).
  static bool _canShareToChat(BuildContext context) =>
      context.select<ChatUnreadCubit, bool>((c) => c.state.sources.isNotEmpty);

  /// Sends this message's newest part, edited first if the user likes, to
  /// chats, channels or people on one of the account's chat systems — see
  /// [showShareEmailToChatDialog].
  Future<void> _shareToChat(BuildContext context) async {
    final account = sl<AccountManager>().activeAccount;
    final chat = context.read<ChatUnreadCubit>().state;
    if (account == null || chat.sources.isEmpty) return;
    final sent = await showShareEmailToChatDialog(
      context,
      email: email,
      account: account,
      sources: chat.sources,
      initial: chat.chosen,
    );
    if (sent == null || sent.isEmpty || !context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Sent to ${sent.join(', ')}.'),
      duration: const Duration(seconds: 3),
    ));
  }

  /// Puts this message on the commitments ledger by hand — the fallback for
  /// a request the model did not pick up. The user chooses the kind and a
  /// due reading; `TrackCommitment` reads the rest off the message.
  Future<void> _trackCommitment(BuildContext context) async {
    final account = sl<AccountManager>().activeAccount;
    if (account == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Sign in to an account to track mail.')),
      );
      return;
    }
    final self = account.allAddresses;
    final outgoing = DetectCommitments.isFromSelf(email, self);
    final choice = await TrackCommitmentDialog.show(
      context,
      email: email,
      outgoing: outgoing,
    );
    if (choice == null || !context.mounted) return;

    final result = await sl<TrackCommitment>()(TrackCommitmentParams(
      accountId: account.id,
      selfAddresses: self,
      email: email,
      kind: choice.kind,
      due: choice.due,
      now: DateTime.now(),
    ));
    if (!context.mounted) return;
    result.fold(
      (f) => ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(f.message)),
      ),
      (c) => ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Tracking ${c.counterpart.displayName} under '
            '${commitmentSectionTitle(c.kind)} in Commitments.',
          ),
          duration: const Duration(seconds: 3),
        ),
      ),
    );
  }

  Future<void> _copyToClipboard(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: email.body));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Email body copied to clipboard'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  /// Whether the folder the list is showing is Junk, which turns the report
  /// button into *Not junk*. A search hit or a focused thread is no folder to
  /// be in, and reads as not-Junk — the same answer [isJunkMailFolder] gives
  /// the list header for an unscoped view.
  static bool _isShowingJunkFolder(BuildContext context) {
    final listState = context.read<EmailListBloc>().state;
    if (listState is! EmailListLoaded || !listState.isShowingFolder) {
      return false;
    }
    return isJunkMailFolder(_ThreadSwipeNavigatorState._folderById(
        context.read<FolderListBloc>().state, listState.currentFolderId));
  }

  /// Reports this message as junk or phishing and leaves it, the way the list
  /// header's button does for a selection: the list handler takes the row
  /// out (and puts it back, with a word, if the report fails), and this pane
  /// clears itself and settles the folder's counts at once.
  Future<void> _report(BuildContext context, {required bool phishing}) async {
    if (phishing && !await ensurePhishingReportAccess(context)) return;
    if (!context.mounted) return;
    _leaveFolder(context);
    context.read<EmailListBloc>().add(phishing
        ? EmailListPhishingReported(emailIds: [email.id])
        : EmailListJunkReported(emailIds: [email.id]));
  }

  void _notJunk(BuildContext context) {
    _leaveFolder(context);
    context
        .read<EmailListBloc>()
        .add(EmailListNotJunkReported(emailIds: [email.id]));
  }

  /// The pane's half of removing this message from its folder — what the
  /// success branch of [_confirmAndDelete] does, with the same count deltas.
  void _leaveFolder(BuildContext context) {
    context.read<EmailDetailBloc>().add(const EmailDetailCleared());
    context.read<HomeCubit>().clearEmail();
    final folderId = email.parentFolderId;
    if (folderId == null) return;
    context.read<FolderListBloc>().add(FolderListUnreadCountChanged(
          folderId: folderId,
          unreadCountDelta: email.isRead ? 0 : -1,
          totalCountDelta: -1,
        ));
  }

  /// The phone's row: Back, the three compose actions, Share to chat and
  /// Delete stay as icons, and everything else folds into a waffle menu at the right edge —
  /// nine touch-sized targets do not fit a phone's width. Only the phone's
  /// stacked layout passes [onBack], so its presence is what picks this row;
  /// an iPad keeps the desktop one.
  Widget _buildPhoneRow(BuildContext context) {
    final c = context.colors;
    final isJunkFolder = _isShowingJunkFolder(context);
    return Row(
      children: [
        _ToolbarButton(
          icon: Icons.arrow_back_ios_new_rounded,
          tooltip: 'Back',
          color: c.textMuted,
          onPressed: onBack!,
        ),
        const SizedBox(width: 4),
        _ToolbarButton(
          icon: Icons.reply_rounded,
          tooltip: 'Reply',
          color: c.textMuted,
          onPressed: () => _openComposeWindow(context, ComposeMode.reply),
        ),
        _ToolbarButton(
          icon: Icons.reply_all_rounded,
          tooltip: 'Reply All',
          color: c.textMuted,
          onPressed: () => _openComposeWindow(context, ComposeMode.replyAll),
        ),
        _ToolbarButton(
          icon: Icons.forward_to_inbox_rounded,
          tooltip: 'Forward',
          color: c.textMuted,
          onPressed: () => _openComposeWindow(context, ComposeMode.forward),
        ),
        if (_canShareToChat(context))
          _ToolbarButton(
            icon: Icons.add_comment_outlined,
            tooltip: 'Share to chat',
            nudgeDown: _shareToChatNudge,
            color: c.textMuted,
            onPressed: () => _shareToChat(context),
          ),
        const Spacer(),
        _ToolbarButton(
          icon: Icons.delete_outline_rounded,
          tooltip: 'Delete',
          color: c.textMuted,
          iconSize: 20,
          onPressed: () => _confirmAndDelete(context),
        ),
        PopupMenuButton<_MoreAction>(
          tooltip: 'More',
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 200),
          icon: Icon(Icons.apps_rounded, size: touchIcon(20), color: c.textMuted),
          onSelected: (action) => switch (action) {
            _MoreAction.meeting => _openMeetingRequest(context),
            _MoreAction.commitment => _trackCommitment(context),
            _MoreAction.reportJunk => _report(context, phishing: false),
            _MoreAction.reportPhishing => _report(context, phishing: true),
            _MoreAction.notJunk => _notJunk(context),
            _MoreAction.print => onPrint?.call(),
            _MoreAction.copyBody => _copyToClipboard(context),
          },
          itemBuilder: (_) => [
            const PopupMenuItem(
              value: _MoreAction.meeting,
              child: _MoreMenuRow(
                  icon: Icons.event_outlined, label: 'New meeting'),
            ),
            const PopupMenuItem(
              value: _MoreAction.commitment,
              child: _MoreMenuRow(
                  icon: Icons.handshake_outlined, label: 'Track as commitment'),
            ),
            const PopupMenuDivider(),
            // Inside Junk the only report is the reverse — see
            // [ReportJunkButton] for why phishing is not offered there.
            if (isJunkFolder)
              const PopupMenuItem(
                value: _MoreAction.notJunk,
                child: _MoreMenuRow(
                    icon: Icons.report_off_outlined, label: 'Not junk'),
              )
            else ...const [
              PopupMenuItem(
                value: _MoreAction.reportJunk,
                child: _MoreMenuRow(
                    icon: Icons.report_outlined, label: 'Report junk'),
              ),
              PopupMenuItem(
                value: _MoreAction.reportPhishing,
                child: _MoreMenuRow(
                    icon: Icons.phishing, label: 'Report phishing'),
              ),
            ],
            const PopupMenuDivider(),
            if (onPrint != null)
              const PopupMenuItem(
                value: _MoreAction.print,
                child: _MoreMenuRow(icon: Icons.print_outlined, label: 'Print'),
              ),
            const PopupMenuItem(
              value: _MoreAction.copyBody,
              child: _MoreMenuRow(
                  icon: Icons.content_copy_outlined,
                  label: 'Copy body (debug)'),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (onBack != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: _buildPhoneRow(context),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Row(
        children: [
          _ToolbarButton(
            icon: Icons.reply_rounded,
            tooltip: 'Reply',
            color: c.textMuted,
            onPressed: () => _openComposeWindow(context, ComposeMode.reply),
          ),
          _ToolbarButton(
            icon: Icons.reply_all_rounded,
            tooltip: 'Reply All',
            color: c.textMuted,
            onPressed: () => _openComposeWindow(context, ComposeMode.replyAll),
          ),
          _ToolbarButton(
            icon: Icons.forward_to_inbox_rounded,
            tooltip: 'Forward',
            color: c.textMuted,
            onPressed: () => _openComposeWindow(context, ComposeMode.forward),
          ),
          if (_canShareToChat(context))
            _ToolbarButton(
              icon: Icons.add_comment_outlined,
              tooltip: 'Share to chat',
              nudgeDown: _shareToChatNudge,
              color: c.textMuted,
              onPressed: () => _shareToChat(context),
            ),
          _ToolbarButton(
            icon: Icons.event_outlined,
            tooltip: 'New meeting from this email',
            color: c.textMuted,
            onPressed: () => _openMeetingRequest(context),
          ),
          _ToolbarButton(
            icon: Icons.handshake_outlined,
            tooltip: 'Track as a commitment',
            color: c.textMuted,
            onPressed: () => _trackCommitment(context),
          ),
          // Takes the place of a Spacer: `reverse` pins the group to the right
          // edge exactly as one would, but scrolls instead of overflowing when
          // seven touch-sized targets do not fit a narrow phone.
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              reverse: true,
              child: Row(
                children: [
                  ReportJunkButton(
                    isJunkFolder: _isShowingJunkFolder(context),
                    color: c.textMuted,
                    iconSize: 20,
                    onReportJunk: () => _report(context, phishing: false),
                    onReportPhishing: () => _report(context, phishing: true),
                    onNotJunk: () => _notJunk(context),
                  ),
                  _ToolbarButton(
                    icon: Icons.content_copy_outlined,
                    tooltip: 'Debug: copy body to clipboard',
                    color: c.textMuted,
                    onPressed: () => _copyToClipboard(context),
                  ),
                  if (onPrint != null)
                    _ToolbarButton(
                      icon: Icons.print_outlined,
                      tooltip: 'Print',
                      color: c.textMuted,
                      iconSize: 20,
                      onPressed: onPrint!,
                    ),
                  _ToolbarButton(
                    icon: Icons.delete_outline_rounded,
                    tooltip: 'Delete',
                    color: c.textMuted,
                    iconSize: 20,
                    onPressed: () => _confirmAndDelete(context),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _InviteState { idle, loading, done, error, proposing }

/// Tidies away the earlier invitations to a meeting the user has just
/// answered (or whose cancellation they have just processed) — see
/// [DeleteSupersededMeetingInvites] for what counts as the same meeting.
///
/// Takes the blocs rather than a [BuildContext]: by the time this runs the
/// answered message has been cleared from the pane and the banner that called
/// it may already be gone. Failures are swallowed — the RSVP has succeeded and
/// this is housekeeping, so nothing here may make it look otherwise.
Future<void> _deleteSupersededInvites({
  required Email answered,
  required EmailListBloc emailListBloc,
  required FolderListBloc folderListBloc,
}) async {
  final account = sl<AccountManager>().activeAccount;
  if (account == null) return;

  final result = await sl<DeleteSupersededMeetingInvites>()(
    DeleteSupersededMeetingInvitesParams(
      answered: answered,
      accountId: account.id,
    ),
  );
  result.fold((_) {}, (deleted) {
    for (final email in deleted) {
      emailListBloc.add(EmailListGhostRemoved(emailId: email.id));
      final folderId = email.parentFolderId;
      if (folderId != null) {
        folderListBloc.add(FolderListUnreadCountChanged(
          folderId: folderId,
          unreadCountDelta: email.isRead ? 0 : -1,
          totalCountDelta: -1,
        ));
      }
    }
  });
}

class _MeetingInviteBanner extends StatefulWidget {
  const _MeetingInviteBanner({required this.email});
  final Email email;

  @override
  State<_MeetingInviteBanner> createState() => _MeetingInviteBannerState();
}

class _MeetingInviteBannerState extends State<_MeetingInviteBanner> {
  _InviteState _state = _InviteState.idle;
  String? _errorMessage;
  MeetingInviteResponseType? _responded;
  MeetingResponseMode? _responseMode;
  bool _proposedNewTime = false;
  List<CalendarEvent> _conflicts = [];
  bool _addNote = false;
  final TextEditingController _noteController = TextEditingController();
  DateTime? _proposedStart;
  DateTime? _proposedEnd;

  /// Set when the calendar has no occurrence of this series coming up — see
  /// `ended_meeting_series.dart`. Only a [SeriesEndCheck.confirmed] end takes
  /// Accept/Decline away; an empty calendar ahead may just be a break.
  SeriesEndCheck? _seriesEnd;

  @override
  void initState() {
    super.initState();
    _checkConflicts();
    _checkSeriesEnded();
    final invite = widget.email.meetingInvite;
    _proposedStart = invite?.meetingStart;
    _proposedEnd = invite?.meetingEnd ??
        invite?.meetingStart?.add(const Duration(hours: 1));
  }

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  /// Two short listings rather than one long one: an ascending page that hit
  /// its cap would drop the upcoming occurrences, and their absence is what
  /// reads as "ended". The upcoming one goes first, since for a live series it
  /// settles the question alone.
  Future<void> _checkSeriesEnded() async {
    final invite = widget.email.meetingInvite;
    final uid = invite?.uid;
    final seriesStart = invite?.meetingStart;
    final lookahead = endedSeriesLookahead(invite?.recurrence);
    if (uid == null || seriesStart == null || lookahead == null) return;
    final now = DateTime.now();
    if (seriesStart.isAfter(now)) return;

    final getEvents = sl<GetCalendarEvents>();
    final upcomingUntil = now.add(lookahead);
    final upcoming = await getEvents(GetCalendarEventsParams(
      startDateTime: now,
      endDateTime: upcomingUntil,
    ));
    if (!mounted) return;
    final upcomingEvents = upcoming.getOrElse((_) => const []);
    if (upcoming.isLeft() ||
        upcomingEvents.any((e) => isSameMeetingUid(e.iCalUid, uid))) {
      return;
    }

    final recent = await getEvents(GetCalendarEventsParams(
      startDateTime: now.subtract(endedSeriesLookback),
      endDateTime: now,
    ));
    if (!mounted) return;
    final end = recent.fold(
      (_) => null,
      (events) => checkSeriesEnd(
        inviteUid: uid,
        upcoming: upcomingEvents,
        upcomingUntil: upcomingUntil,
        recent: events,
        now: now,
      ),
    );
    if (end != null) setState(() => _seriesEnd = end);
  }

  Future<void> _checkConflicts() async {
    final invite = widget.email.meetingInvite;
    final start = invite?.meetingStart;
    final end = invite?.meetingEnd ?? start?.add(const Duration(hours: 1));
    if (start == null) return;

    final result = await sl<GetCalendarEvents>()(GetCalendarEventsParams(
      startDateTime: start.subtract(const Duration(minutes: 1)),
      endDateTime: end!,
    ));
    if (!mounted) return;
    result.fold((_) {}, (events) {
      final conflicts = findMeetingConflicts(
        events: events,
        meetingStart: start,
        meetingEnd: end,
        inviteUid: invite?.uid,
      );
      if (conflicts.isNotEmpty) setState(() => _conflicts = conflicts);
    });
  }

  Future<void> _respond(MeetingInviteResponseType response) async {
    if (_state == _InviteState.loading) return;
    setState(() {
      _state = _InviteState.loading;
      _errorMessage = null;
    });

    final result = await sl<RespondToMeetingInvite>()(
      RespondToMeetingInviteParams(
        emailId: widget.email.id,
        response: response,
        icsData: widget.email.meetingInvite?.icsData,
        meetingStart: widget.email.meetingInvite?.meetingStart,
        message: _addNote ? _noteController.text.trim() : null,
      ),
    );

    if (!mounted) return;
    result.fold(
      (failure) => setState(() {
        _state = _InviteState.error;
        _errorMessage = failure.message;
      }),
      (mode) => setState(() {
        _state = _InviteState.done;
        _responded = response;
        _responseMode = mode;
      }),
    );

    if (result.isRight() && mounted) {
      final calendarState = context.read<CalendarBloc>().state;
      context.read<CalendarBloc>().add(
            CalendarWeekLoadRequested(weekStart: calendarState.weekStart),
          );

      // A forwarded invitation that was accepted stays in the mailbox. It is
      // somebody's message *about* the meeting — their note is the context —
      // and no earlier invitation to the same meeting is superseded by
      // answering it, because the organizer never sent one here. The banner
      // stays too: it is the one place that says the organizer was emailed
      // rather than told by the provider, which the user needs to know before
      // expecting updates. A decline expects no updates and keeps nothing on
      // the calendar, so it is deleted like any other declined invitation —
      // keeping a declined Bcc'd mail-out in the Inbox read as the decline
      // not having happened.
      if (_responseMode == MeetingResponseMode.emailedOrganizer &&
          response != MeetingInviteResponseType.decline) {
        return;
      }

      final email = widget.email;
      final emailListBloc = context.read<EmailListBloc>();
      final folderListBloc = context.read<FolderListBloc>();
      final deleteResult =
          await sl<DeleteEmail>()(DeleteEmailParams(id: email.id));
      if (mounted) {
        deleteResult.fold(
          (_) {},
          (_) {
            context.read<EmailDetailBloc>().add(const EmailDetailCleared());
            context.read<HomeCubit>().clearEmail();
            emailListBloc.add(EmailListGhostRemoved(emailId: email.id));
            if (email.parentFolderId != null) {
              folderListBloc.add(
                FolderListUnreadCountChanged(
                  folderId: email.parentFolderId!,
                  unreadCountDelta: email.isRead ? 0 : -1,
                  totalCountDelta: -1,
                ),
              );
            }
          },
        );
      }

      // Whatever became of the message just answered, the earlier invitations
      // to the same meeting are now superseded. After the delete above, so the
      // answered message's own delete is first in the outbox.
      await _deleteSupersededInvites(
        answered: email,
        emailListBloc: emailListBloc,
        folderListBloc: folderListBloc,
      );
    }
  }

  /// Forwards the meeting to somebody else.
  ///
  /// Unlike every other action on this banner, it deliberately leaves the
  /// invitation in the mailbox and the banner untouched: forwarding is not an
  /// answer to the invitation, and the user still has to accept or decline it
  /// themselves.
  Future<void> _forward() async {
    final invite = widget.email.meetingInvite;
    await ForwardMeetingDialog.show(
      context,
      meetingSubject: invite?.summary ?? widget.email.subject,
      meetingWhen: invite == null ? null : formatMeetingTime(invite),
      send: ({required List<String> toAddresses, String? comment}) =>
          sl<ForwardMeetingFromEmail>()(
        ForwardMeetingFromEmailParams(
          emailId: widget.email.id,
          toAddresses: toAddresses,
          icsData: invite?.icsData,
          meetingStart: invite?.meetingStart,
          comment: comment,
        ),
      ),
    );
  }

  Future<void> _sendProposal() async {
    final start = _proposedStart;
    final end = _proposedEnd;
    if (start == null || end == null) return;
    if (_state == _InviteState.loading) return;
    setState(() {
      _state = _InviteState.loading;
      _errorMessage = null;
    });

    final result = await sl<ProposeNewTimeFromEmail>()(
      ProposeNewTimeFromEmailParams(
        emailId: widget.email.id,
        newStart: start,
        newEnd: end,
        icsData: widget.email.meetingInvite?.icsData,
        meetingStart: widget.email.meetingInvite?.meetingStart,
        message: _addNote ? _noteController.text.trim() : null,
      ),
    );

    if (!mounted) return;
    result.fold(
      (failure) => setState(() {
        _state = _InviteState.error;
        _errorMessage = failure.message;
      }),
      (_) => setState(() {
        _state = _InviteState.done;
        _proposedNewTime = true;
      }),
    );

    if (result.isRight() && mounted) {
      final calendarState = context.read<CalendarBloc>().state;
      context.read<CalendarBloc>().add(
            CalendarWeekLoadRequested(weekStart: calendarState.weekStart),
          );

      final email = widget.email;
      final emailListBloc = context.read<EmailListBloc>();
      final folderListBloc = context.read<FolderListBloc>();
      final deleteResult =
          await sl<DeleteEmail>()(DeleteEmailParams(id: email.id));
      if (mounted) {
        deleteResult.fold(
          (_) {},
          (_) {
            context.read<EmailDetailBloc>().add(const EmailDetailCleared());
            context.read<HomeCubit>().clearEmail();
            emailListBloc.add(EmailListGhostRemoved(emailId: email.id));
            if (email.parentFolderId != null) {
              folderListBloc.add(
                FolderListUnreadCountChanged(
                  folderId: email.parentFolderId!,
                  unreadCountDelta: email.isRead ? 0 : -1,
                  totalCountDelta: -1,
                ),
              );
            }
          },
        );
      }

      // Whatever became of the message just answered, the earlier invitations
      // to the same meeting are now superseded. After the delete above, so the
      // answered message's own delete is first in the outbox.
      await _deleteSupersededInvites(
        answered: email,
        emailListBloc: emailListBloc,
        folderListBloc: folderListBloc,
      );
    }
  }

  /// Writes back a start/end edit, keeping [_proposedStart]/[_proposedEnd] in
  /// UTC while the fields work in local time.
  void _applyProposed({required bool isStart, required DateTime localValue}) {
    final utc = localValue.toUtc();
    setState(() {
      if (isStart) {
        final oldStart = _proposedStart;
        final oldEnd = _proposedEnd;
        // Preserve the meeting's current duration when the start moves.
        final duration = (oldStart != null && oldEnd != null)
            ? oldEnd.difference(oldStart)
            : const Duration(hours: 1);
        _proposedStart = utc;
        _proposedEnd = utc.add(duration);
      } else {
        _proposedEnd = utc;
      }
    });
  }

  Future<void> _pickDate({required bool isStart}) async {
    final base = (isStart ? _proposedStart : _proposedEnd)?.toLocal() ??
        DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: base,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return;
    _applyProposed(
      isStart: isStart,
      localValue:
          DateTime(date.year, date.month, date.day, base.hour, base.minute),
    );
  }

  void _pickTime({required bool isStart, required TimeOfDay time}) {
    final base = (isStart ? _proposedStart : _proposedEnd)?.toLocal() ??
        DateTime.now();
    _applyProposed(
      isStart: isStart,
      localValue:
          DateTime(base.year, base.month, base.day, time.hour, time.minute),
    );
  }

  static String _formatOccurrenceDay(DateTime start) =>
      DateFormat('EEE d MMM').format(start.toLocal());

  Widget _buildIdleState(AppColors c) {
    final invite = widget.email.meetingInvite;
    final timeStr = invite != null ? formatMeetingTime(invite) : '';
    final location = invite?.location;
    final repeats = invite == null ? null : describeInviteRecurrence(invite);
    final hasDetails =
        timeStr.isNotEmpty || location != null || repeats != null;
    final seriesEnd = _seriesEnd;
    final ended = seriesEnd?.confirmed ?? false;

    // A Wrap rather than a Row: the buttons keep their intrinsic width, so in a
    // narrow reading pane a Row would starve the details column instead of
    // giving way — the date then wraps one character per line.
    final buttons = Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        InviteResponseButton(
          label: 'Accept',
          icon: Icons.check_rounded,
          onPressed: () => _respond(MeetingInviteResponseType.accept),
        ),
        InviteResponseButton(
          label: 'Maybe',
          icon: Icons.help_outline_rounded,
          onPressed: () => _respond(MeetingInviteResponseType.tentative),
        ),
        InviteResponseButton(
          label: 'Decline',
          icon: Icons.close_rounded,
          onPressed: () => _respond(MeetingInviteResponseType.decline),
        ),
        InviteResponseButton(
          label: 'Propose New Time',
          icon: Icons.schedule_rounded,
          onPressed: () => setState(() => _state = _InviteState.proposing),
        ),
        InviteResponseButton(
          label: 'Forward',
          icon: Icons.forward_to_inbox_rounded,
          onPressed: _forward,
        ),
      ],
    );

    final details = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child:
              Icon(Icons.calendar_today_rounded, size: 14, color: c.textDimmed),
        ),
        const SizedBox(width: 8),
        if (hasDetails)
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (timeStr.isNotEmpty)
                  Text(timeStr,
                      style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 12,
                          fontWeight: FontWeight.w500)),
                if (repeats != null) ...[
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.repeat_rounded,
                          size: 12, color: c.textDimmed),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(repeats,
                            style:
                                TextStyle(color: c.textTertiary, fontSize: 11),
                            overflow: TextOverflow.ellipsis),
                      ),
                    ],
                  ),
                ],
                if (location != null) ...[
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.place_outlined,
                          size: 12, color: c.textDimmed),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(location,
                            style:
                                TextStyle(color: c.textTertiary, fontSize: 11),
                            overflow: TextOverflow.ellipsis),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          )
        else
          Text('Meeting invitation',
              style: TextStyle(color: c.textTertiary, fontSize: 12)),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [details, if (!ended) buttons],
        ),
        if (seriesEnd != null) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.event_busy_rounded, size: 12, color: c.textDimmed),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  ended
                      ? 'This series has ended — the last meeting was '
                          '${_formatOccurrenceDay(seriesEnd.lastOccurrence)}. '
                          'There is nothing to answer.'
                      : 'No further meetings of this series on your '
                          'calendar — the last was '
                          '${_formatOccurrenceDay(seriesEnd.lastOccurrence)}.',
                  style: TextStyle(color: c.textTertiary, fontSize: 11),
                ),
              ),
            ],
          ),
        ] else if (_conflicts.isNotEmpty) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.warning_amber_rounded,
                  size: 12, color: Colors.orange.shade700),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  'Conflicts with: ${_conflicts.map((e) => e.subject).join(', ')}',
                  style:
                      TextStyle(color: Colors.orange.shade700, fontSize: 11),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ],
        if (!ended) _buildNoteRow(c),
      ],
    );
  }

  Widget _buildProposingState(AppColors c) {
    final startLocal = _proposedStart?.toLocal() ?? DateTime.now();
    final endLocal = _proposedEnd?.toLocal() ??
        startLocal.add(const Duration(hours: 1));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.schedule_rounded, size: 14, color: c.textDimmed),
            const SizedBox(width: 8),
            Text('Propose new time',
                style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w500)),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            SizedBox(
              width: 36,
              child: Text('From',
                  style: TextStyle(color: c.textTertiary, fontSize: 11)),
            ),
            DateFieldButton(
              date: startLocal,
              onTap: () => _pickDate(isStart: true),
            ),
            const SizedBox(width: 6),
            TimeComboBox(
              time: TimeOfDay.fromDateTime(startLocal),
              onChanged: (t) => _pickTime(isStart: true, time: t),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            SizedBox(
              width: 36,
              child: Text('To',
                  style: TextStyle(color: c.textTertiary, fontSize: 11)),
            ),
            DateFieldButton(
              date: endLocal,
              onTap: () => _pickDate(isStart: false),
            ),
            const SizedBox(width: 6),
            TimeComboBox(
              time: TimeOfDay.fromDateTime(endLocal),
              onChanged: (t) => _pickTime(isStart: false, time: t),
            ),
            const Spacer(),
            InviteResponseButton(
              label: 'Send',
              icon: Icons.send_rounded,
              onPressed: _sendProposal,
            ),
            const SizedBox(width: 6),
            InviteResponseButton(
              label: 'Cancel',
              icon: Icons.close_rounded,
              onPressed: () => setState(() => _state = _InviteState.idle),
            ),
          ],
        ),
        _buildNoteRow(c),
      ],
    );
  }

  Widget _buildNoteRow(AppColors c) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 6),
        Row(
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: Checkbox(
                value: _addNote,
                onChanged: (v) => setState(() => _addNote = v ?? false),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
              ),
            ),
            const SizedBox(width: 6),
            Text('Add note',
                style: TextStyle(color: c.textTertiary, fontSize: 11)),
          ],
        ),
        if (_addNote) ...[
          const SizedBox(height: 4),
          TextField(
            controller: _noteController,
            style: TextStyle(color: c.textPrimary, fontSize: 12),
            maxLines: 3,
            minLines: 1,
            decoration: InputDecoration(
              hintText: 'Note to organiser…',
              hintStyle: TextStyle(color: c.textDimmed, fontSize: 12),
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(4),
                borderSide: BorderSide(color: c.border),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(4),
                borderSide: BorderSide(color: c.border),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(4),
                borderSide:
                    const BorderSide(color: AppColors.accent, width: 1.5),
              ),
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 10),
      color: c.surfacePanel,
      child: switch (_state) {
        _InviteState.loading => Row(
            children: [
              Icon(Icons.calendar_today_rounded, size: 14, color: c.textDimmed),
              const SizedBox(width: 8),
              Text(
                'Meeting invitation',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                    strokeWidth: 1.5, color: AppColors.accent),
              ),
            ],
          ),
        _InviteState.done => Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.check_circle_outline_rounded,
                    size: 14, color: AppColors.accent),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _proposedNewTime
                          ? 'Proposal sent'
                          : switch (_responded!) {
                              MeetingInviteResponseType.accept => 'Accepted',
                              MeetingInviteResponseType.tentative =>
                                'Tentatively accepted',
                              MeetingInviteResponseType.decline => 'Declined',
                            },
                      style: TextStyle(color: c.textTertiary, fontSize: 12),
                    ),
                    // Said here because it is the only place it can be: the
                    // organizer was emailed, not told by the provider, and
                    // until they add this account to the guest list a change
                    // to the meeting is not sent here.
                    if (_responseMode == MeetingResponseMode.emailedOrganizer)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          'You are not on this invitation\'s guest list, so '
                          'a copy was added to your calendar and your reply '
                          'emailed to the organiser. You will only receive '
                          'updates to the meeting once they add you to it.',
                          style: TextStyle(color: c.textDimmed, fontSize: 11),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        _InviteState.error => Row(
            children: [
              Icon(Icons.error_outline_rounded,
                  size: 14, color: Colors.redAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _errorMessage ?? 'Something went wrong',
                  style:
                      const TextStyle(color: Colors.redAccent, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              InviteResponseButton(
                label: 'Retry',
                icon: Icons.refresh_rounded,
                onPressed: () => setState(() => _state = _InviteState.idle),
              ),
            ],
          ),
        _InviteState.idle => _buildIdleState(c),
        _InviteState.proposing => _buildProposingState(c),
      },
    );
  }
}

class _MeetingCancellationBanner extends StatefulWidget {
  const _MeetingCancellationBanner({required this.email});
  final Email email;

  @override
  State<_MeetingCancellationBanner> createState() =>
      _MeetingCancellationBannerState();
}

class _MeetingCancellationBannerState
    extends State<_MeetingCancellationBanner> {
  _InviteState _state = _InviteState.idle;
  String? _errorMessage;

  Future<void> _remove() async {
    if (_state == _InviteState.loading) return;
    setState(() {
      _state = _InviteState.loading;
      _errorMessage = null;
    });

    final result = await sl<RemoveCancelledMeeting>()(
      RemoveCancelledMeetingParams(
        emailId: widget.email.id,
        icsData: widget.email.meetingInvite?.icsData,
        meetingStart: widget.email.meetingInvite?.meetingStart,
      ),
    );

    if (!mounted) return;
    result.fold(
      (failure) => setState(() {
        _state = _InviteState.error;
        _errorMessage = failure.message;
      }),
      (_) => setState(() => _state = _InviteState.done),
    );

    if (result.isRight() && mounted) {
      context.read<CalendarBloc>().add(
            CalendarWeekLoadRequested(
                weekStart: context.read<CalendarBloc>().state.weekStart),
          );

      final email = widget.email;
      final emailListBloc = context.read<EmailListBloc>();
      final folderListBloc = context.read<FolderListBloc>();
      final deleteResult =
          await sl<DeleteEmail>()(DeleteEmailParams(id: email.id));
      if (mounted) {
        deleteResult.fold(
          (_) {},
          (_) {
            context.read<EmailDetailBloc>().add(const EmailDetailCleared());
            context.read<HomeCubit>().clearEmail();
            emailListBloc.add(EmailListGhostRemoved(emailId: email.id));
            if (email.parentFolderId != null) {
              folderListBloc.add(
                FolderListUnreadCountChanged(
                  folderId: email.parentFolderId!,
                  unreadCountDelta: email.isRead ? 0 : -1,
                  totalCountDelta: -1,
                ),
              );
            }
          },
        );
      }

      // Whatever became of the message just answered, the earlier invitations
      // to the same meeting are now superseded. After the delete above, so the
      // answered message's own delete is first in the outbox.
      await _deleteSupersededInvites(
        answered: email,
        emailListBloc: emailListBloc,
        folderListBloc: folderListBloc,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 10),
      color: c.surfacePanel,
      child: switch (_state) {
        _InviteState.loading => Row(
            children: [
              Icon(Icons.event_busy_rounded, size: 14, color: c.textDimmed),
              const SizedBox(width: 8),
              Text(
                'Meeting cancelled',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                    strokeWidth: 1.5, color: AppColors.accent),
              ),
            ],
          ),
        _InviteState.done => Row(
            children: [
              Icon(Icons.check_circle_outline_rounded,
                  size: 14, color: AppColors.accent),
              const SizedBox(width: 8),
              Text(
                'Removed from calendar',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
            ],
          ),
        _InviteState.error => Row(
            children: [
              Icon(Icons.error_outline_rounded, size: 14, color: Colors.redAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _errorMessage ?? 'Something went wrong',
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              InviteResponseButton(
                label: 'Retry',
                icon: Icons.refresh_rounded,
                onPressed: () => setState(() => _state = _InviteState.idle),
              ),
            ],
          ),
        _InviteState.idle || _InviteState.proposing => Row(
            children: [
              Icon(Icons.event_busy_rounded, size: 14, color: c.textDimmed),
              const SizedBox(width: 8),
              Text(
                'Meeting cancelled',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              const Spacer(),
              InviteResponseButton(
                label: 'Remove from calendar',
                icon: Icons.delete_outline_rounded,
                onPressed: _remove,
              ),
            ],
          ),
      },
    );
  }
}

class _MeetingDeclineNotificationBanner extends StatefulWidget {
  const _MeetingDeclineNotificationBanner({required this.email});
  final Email email;

  @override
  State<_MeetingDeclineNotificationBanner> createState() =>
      _MeetingDeclineNotificationBannerState();
}

class _MeetingDeclineNotificationBannerState
    extends State<_MeetingDeclineNotificationBanner> {
  _InviteState _state = _InviteState.idle;
  String? _errorMessage;

  Future<void> _cancel() async {
    if (_state == _InviteState.loading) return;
    setState(() {
      _state = _InviteState.loading;
      _errorMessage = null;
    });

    final result = await sl<CancelMeetingFromEmail>()(
      CancelMeetingFromEmailParams(
        emailId: widget.email.id,
        meetingStart: widget.email.meetingInvite?.meetingStart,
      ),
    );

    if (!mounted) return;
    result.fold(
      (failure) => setState(() {
        _state = _InviteState.error;
        _errorMessage = failure.message;
      }),
      (_) => setState(() => _state = _InviteState.done),
    );

    if (result.isRight() && mounted) {
      context.read<CalendarBloc>().add(
            CalendarWeekLoadRequested(
                weekStart: context.read<CalendarBloc>().state.weekStart),
          );

      final email = widget.email;
      final deleteResult =
          await sl<DeleteEmail>()(DeleteEmailParams(id: email.id));
      if (!mounted) return;
      deleteResult.fold(
        (_) {},
        (_) {
          context.read<EmailDetailBloc>().add(const EmailDetailCleared());
          context.read<HomeCubit>().clearEmail();
          context
              .read<EmailListBloc>()
              .add(EmailListGhostRemoved(emailId: email.id));
          if (email.parentFolderId != null) {
            context.read<FolderListBloc>().add(
                  FolderListUnreadCountChanged(
                    folderId: email.parentFolderId!,
                    unreadCountDelta: email.isRead ? 0 : -1,
                    totalCountDelta: -1,
                  ),
                );
          }
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 10),
      color: c.surfacePanel,
      child: switch (_state) {
        _InviteState.loading => Row(
            children: [
              Icon(Icons.person_remove_outlined, size: 14, color: c.textDimmed),
              const SizedBox(width: 8),
              Text(
                'Meeting declined',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                    strokeWidth: 1.5, color: AppColors.accent),
              ),
            ],
          ),
        _InviteState.done => Row(
            children: [
              Icon(Icons.check_circle_outline_rounded,
                  size: 14, color: AppColors.accent),
              const SizedBox(width: 8),
              Text(
                'Meeting cancelled',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
            ],
          ),
        _InviteState.error => Row(
            children: [
              Icon(Icons.error_outline_rounded,
                  size: 14, color: Colors.redAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _errorMessage ?? 'Something went wrong',
                  style:
                      const TextStyle(color: Colors.redAccent, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              InviteResponseButton(
                label: 'Retry',
                icon: Icons.refresh_rounded,
                onPressed: () => setState(() => _state = _InviteState.idle),
              ),
            ],
          ),
        _InviteState.idle || _InviteState.proposing => Row(
            children: [
              Icon(Icons.person_remove_outlined, size: 14, color: c.textDimmed),
              const SizedBox(width: 8),
              Text(
                'Meeting declined',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              const Spacer(),
              InviteResponseButton(
                label: 'Cancel meeting',
                icon: Icons.cancel_outlined,
                onPressed: _cancel,
              ),
            ],
          ),
      },
    );
  }
}

/// Shown to the *organizer* when an attendee declined and proposed a different
/// time. Accepting moves the meeting and re-issues the invitation to everyone;
/// "Cancel meeting" is the same action the plain decline banner offers, for an
/// organizer who would rather drop the meeting than move it.
class _MeetingProposedTimeBanner extends StatefulWidget {
  const _MeetingProposedTimeBanner({required this.email});
  final Email email;

  @override
  State<_MeetingProposedTimeBanner> createState() =>
      _MeetingProposedTimeBannerState();
}

class _MeetingProposedTimeBannerState
    extends State<_MeetingProposedTimeBanner> {
  _InviteState _state = _InviteState.idle;
  String? _errorMessage;
  String _doneMessage = '';

  String _formatRange(DateTime start, DateTime? end) {
    final local = start.toLocal();
    final date = DateFormat('EEE d MMM yyyy').format(local);
    final from = DateFormat('h:mm a').format(local);
    if (end == null) return '$date  $from';
    return '$date  $from – ${DateFormat('h:mm a').format(end.toLocal())}';
  }

  Future<void> _accept() async {
    final invite = widget.email.meetingInvite;
    final start = invite?.proposedStart;
    if (start == null || _state == _InviteState.loading) return;
    // A proposal without an explicit end keeps the meeting's current length;
    // falling back to an hour only when that is unknown too.
    final end = invite?.proposedEnd ??
        (invite?.meetingStart != null && invite?.meetingEnd != null
            ? start.add(invite!.meetingEnd!.difference(invite.meetingStart!))
            : start.add(const Duration(hours: 1)));

    setState(() {
      _state = _InviteState.loading;
      _errorMessage = null;
    });

    final result = await sl<AcceptProposedTimeFromEmail>()(
      AcceptProposedTimeFromEmailParams(
        emailId: widget.email.id,
        newStart: start,
        newEnd: end,
        icsData: invite?.icsData,
        meetingStart: invite?.meetingStart,
      ),
    );

    if (!mounted) return;
    result.fold(
      (failure) => setState(() {
        _state = _InviteState.error;
        _errorMessage = failure.message;
      }),
      (_) => setState(() {
        _state = _InviteState.done;
        _doneMessage = 'Meeting moved to ${_formatRange(start, end)}';
      }),
    );

    if (result.isRight() && mounted) {
      context.read<CalendarBloc>().add(
            CalendarWeekLoadRequested(
                weekStart: context.read<CalendarBloc>().state.weekStart),
          );
    }
  }

  Future<void> _cancelMeeting() async {
    if (_state == _InviteState.loading) return;
    setState(() {
      _state = _InviteState.loading;
      _errorMessage = null;
    });

    final result = await sl<CancelMeetingFromEmail>()(
      CancelMeetingFromEmailParams(
        emailId: widget.email.id,
        meetingStart: widget.email.meetingInvite?.meetingStart,
      ),
    );

    if (!mounted) return;
    result.fold(
      (failure) => setState(() {
        _state = _InviteState.error;
        _errorMessage = failure.message;
      }),
      (_) => setState(() {
        _state = _InviteState.done;
        _doneMessage = 'Meeting cancelled';
      }),
    );

    if (result.isRight() && mounted) {
      context.read<CalendarBloc>().add(
            CalendarWeekLoadRequested(
                weekStart: context.read<CalendarBloc>().state.weekStart),
          );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final invite = widget.email.meetingInvite;
    final proposed = invite?.proposedStart;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 10),
      color: c.surfacePanel,
      child: switch (_state) {
        _InviteState.loading => Row(
            children: [
              Icon(Icons.schedule_rounded, size: 14, color: c.textDimmed),
              const SizedBox(width: 8),
              Text(
                'New time proposed',
                style: TextStyle(color: c.textTertiary, fontSize: 12),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                    strokeWidth: 1.5, color: AppColors.accent),
              ),
            ],
          ),
        _InviteState.done => Row(
            children: [
              Icon(Icons.check_circle_outline_rounded,
                  size: 14, color: AppColors.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _doneMessage,
                  style: TextStyle(color: c.textTertiary, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        // Locating the meeting can fail several ways and the message names
        // which, so let it wrap instead of ellipsising the useful half away.
        _InviteState.error => Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline_rounded,
                  size: 14, color: Colors.redAccent),
              const SizedBox(width: 8),
              Expanded(
                child: SelectableText(
                  _errorMessage ?? 'Something went wrong',
                  style:
                      const TextStyle(color: Colors.redAccent, fontSize: 12),
                  maxLines: 4,
                ),
              ),
              const SizedBox(width: 8),
              InviteResponseButton(
                label: 'Retry',
                icon: Icons.refresh_rounded,
                onPressed: () => setState(() => _state = _InviteState.idle),
              ),
            ],
          ),
        _InviteState.idle || _InviteState.proposing => Row(
            children: [
              Icon(Icons.schedule_rounded, size: 14, color: c.textDimmed),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  proposed == null
                      ? 'New time proposed'
                      : 'New time proposed: '
                          '${_formatRange(proposed, invite?.proposedEnd)}',
                  style: TextStyle(color: c.textTertiary, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 12),
              // Only offer Accept when there is a time to move the meeting to.
              if (proposed != null) ...[
                InviteResponseButton(
                  label: 'Accept',
                  icon: Icons.check_rounded,
                  onPressed: _accept,
                ),
                const SizedBox(width: 6),
              ],
              InviteResponseButton(
                label: 'Cancel meeting',
                icon: Icons.cancel_outlined,
                onPressed: _cancelMeeting,
              ),
            ],
          ),
      },
    );
  }
}


class _ToolbarButton extends StatelessWidget {
  const _ToolbarButton({
    required this.icon,
    required this.tooltip,
    required this.color,
    required this.onPressed,
    this.iconSize = 18,
    this.nudgeDown = 0,
  });

  final IconData icon;
  final String tooltip;
  final Color color;
  final VoidCallback onPressed;
  final double iconSize;

  /// Moves the glyph down by this fraction of its size, for one whose ink
  /// sits off its box's centre — a speech bubble's tail hangs below its
  /// body, so the body reads high beside the reply and forward arrows.
  final double nudgeDown;

  @override
  Widget build(BuildContext context) {
    final size = touchIcon(iconSize);
    final glyph = Icon(icon, size: size, color: color);
    return IconButton(
      icon: nudgeDown == 0
          ? glyph
          : Transform.translate(
              offset: Offset(0, size * nudgeDown), child: glyph),
      tooltip: tooltip,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints(
        minWidth: touchTarget(32),
        minHeight: touchTarget(32),
      ),
      onPressed: onPressed,
    );
  }
}

/// What the phone toolbar's waffle menu offers.
enum _MoreAction {
  meeting,
  commitment,
  reportJunk,
  reportPhishing,
  notJunk,
  print,
  copyBody,
}

class _MoreMenuRow extends StatelessWidget {
  const _MoreMenuRow({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        Icon(icon, size: 18, color: c.textMuted),
        const SizedBox(width: 12),
        Text(label, style: TextStyle(fontSize: 14, color: c.textPrimary)),
      ],
    );
  }
}

class _EmailHeader extends StatelessWidget {
  const _EmailHeader({
    required this.email,
    this.senderAnomaly,
    this.onAttachmentPreview,
    this.activePreviewAttachmentId,
    this.bytesLoader,
  });
  final Email email;
  final SenderAnomalyResult? senderAnomaly;
  final void Function(_AttachmentPreviewKind kind, String path, String name,
      String attachmentId, IconData icon)? onAttachmentPreview;
  final String? activePreviewAttachmentId;

  /// See [_AttachmentsSection.bytesLoader].
  final Future<List<int>?> Function(EmailAttachment attachment)? bytesLoader;

  static Color? _anomalyColor(double? score) {
    if (score == null) return null;
    final t = ((score - 0.75) / 0.25).clamp(0.0, 1.0);
    return Color.lerp(Colors.pink.shade100, Colors.red.shade700, t);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 24, 28, 20),
      child: SelectionArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              email.subject,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 20,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.5,
                height: 1.3,
              ),
            ),
            const SizedBox(height: 16),
            _AnomalousFromRow(
              email: email,
              highlightColor: _anomalyColor(senderAnomaly?.score),
              anomalyMatches: senderAnomaly?.matches,
            ),
            if (email.toRecipients.isNotEmpty) ...[
              const SizedBox(height: 6),
              _RecipientRow(
                icon: Icons.mail_outline_rounded,
                label: 'To',
                recipients: email.toRecipients,
              ),
            ],
            if (email.ccRecipients.isNotEmpty) ...[
              const SizedBox(height: 6),
              _RecipientRow(
                icon: Icons.people_outline_rounded,
                label: 'Cc',
                recipients: email.ccRecipients,
              ),
            ],
            if (email.bccRecipients.isNotEmpty) ...[
              const SizedBox(height: 6),
              _RecipientRow(
                icon: Icons.visibility_off_outlined,
                label: 'Bcc',
                recipients: email.bccRecipients,
              ),
            ],
            const SizedBox(height: 6),
            _MetaRow(
              icon: Icons.schedule_rounded,
              label: 'Date',
              value: formatEmailDateLong(email.receivedDateTime),
            ),
            if (email.attachments.isNotEmpty) ...[
              const SizedBox(height: 10),
              _AttachmentsSection(
                emailId: email.id,
                attachments: email.attachments,
                onAttachmentPreview: onAttachmentPreview,
                activePreviewAttachmentId: activePreviewAttachmentId,
                bytesLoader: bytesLoader,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _AnomalousFromRow extends StatelessWidget {
  const _AnomalousFromRow({
    required this.email,
    this.highlightColor,
    this.anomalyMatches,
  });

  final Email email;
  final Color? highlightColor;
  final List<({String address, String name})>? anomalyMatches;

  void _showMatchesMenu(BuildContext context, Offset position) {
    final matches = anomalyMatches;
    if (matches == null || matches.isEmpty) return;
    // Capture bloc before entering the overlay subtree — context.read won't
    // work inside PopupMenuItem because it's mounted outside the BlocProvider.
    final bloc = context.read<EmailDetailBloc>();
    final rect = RelativeRect.fromLTRB(
      position.dx,
      position.dy,
      position.dx,
      position.dy,
    );
    showMenu<void>(
      context: context,
      position: rect,
      items: [
        const PopupMenuItem<void>(
          enabled: false,
          height: 28,
          child: Text(
            'Previously seen addresses for this name:',
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
          ),
        ),
        ...matches.map(
          (m) => PopupMenuItem<void>(
            height: 52,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(m.address,
                          style: const TextStyle(fontSize: 12)),
                      Text(m.name,
                          style: const TextStyle(
                              fontSize: 11, color: Colors.grey)),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.merge_rounded, size: 16),
                  tooltip: 'Same person — don\'t warn again',
                  padding: EdgeInsets.zero,
                  constraints: BoxConstraints(
                    minWidth: touchTarget(32),
                    minHeight: touchTarget(32),
                  ),
                  onPressed: () {
                    Navigator.of(context, rootNavigator: true).pop();
                    bloc.add(EmailDetailMergeSenderRequested(
                        matchAddress: m.address));
                  },
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final from = email.from;
    final matches = anomalyMatches;
    final highlight = highlightColor;

    Widget sender = Text(
      '${from.displayName} <${from.address}>',
      style: TextStyle(color: c.textTertiary, fontSize: 12),
      overflow: TextOverflow.ellipsis,
    );

    if (highlight != null) {
      sender = DecoratedBox(
        decoration: BoxDecoration(
          color: highlight.withAlpha(60),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: sender,
        ),
      );

      if (matches != null && matches.isNotEmpty) {
        sender = GestureDetector(
          onSecondaryTapUp: (d) => _showMatchesMenu(context, d.globalPosition),
          onLongPressStart: isTouchPlatform
              ? (d) => _showMatchesMenu(context, d.globalPosition)
              : null,
          child: sender,
        );
      }
    }

    return Row(
      children: [
        Icon(Icons.person_outline_rounded, size: 14, color: c.textDimmed),
        const SizedBox(width: 6),
        SizedBox(
          width: 44,
          child: Text(
            'From',
            style: TextStyle(
              color: c.textDimmed,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        Flexible(child: _withContactCard(context, from, sender)),
      ],
    );
  }
}

/// Opens a new compose window addressed to [address].
void _composeTo(BuildContext context, EmailAddress address) {
  ComposeWindowApp.open(
    context,
    mode: ComposeMode.newEmail,
    draftEmail: Email(
      id: '',
      subject: '',
      from: const EmailAddress(address: '', name: null),
      toRecipients: [address],
      ccRecipients: const [],
      bodyPreview: '',
      body: '',
      bodyType: EmailBodyType.text,
      isRead: true,
      receivedDateTime: DateTime.now(),
      importance: EmailImportance.normal,
    ),
  );
}

/// The hover contact card, which is where the compose action now lives.
/// Shared by the From row and the recipient rows so every address in the
/// header behaves the same way. Only Gmail and Microsoft can fill the card
/// with directory details, but every account type gets one so the compose
/// button is always reachable.
Widget _withContactCard(BuildContext context, EmailAddress a, Widget child) {
  final account = sl<AccountManager>().activeAccount;
  if (account == null) return child;
  return ContactHoverTarget(
    address: a.address,
    accountId: account.id,
    onCompose: () => _composeTo(context, a),
    child: child,
  );
}

class _RecipientRow extends StatelessWidget {
  const _RecipientRow({
    required this.icon,
    required this.label,
    required this.recipients,
  });

  final IconData icon;
  final String label;
  final List<EmailAddress> recipients;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: c.textDimmed),
        const SizedBox(width: 6),
        SizedBox(
          width: 44,
          child: Text(
            label,
            style: TextStyle(
              color: c.textDimmed,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        Expanded(
          child: Wrap(
            children: [
              for (int i = 0; i < recipients.length; i++)
                _buildChip(context, recipients[i],
                    isLast: i == recipients.length - 1),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildChip(BuildContext context, EmailAddress r,
      {required bool isLast}) {
    final c = context.colors;
    final hasName = r.name?.isNotEmpty == true;
    // A pointer gets the address as a tooltip; a finger never sees tooltips,
    // so on touch the address follows the name in the line itself.
    Widget label = hasName && isTouchPlatform
        ? Text.rich(
            TextSpan(
              text: r.displayName,
              children: [
                TextSpan(
                  text: ' ${r.address}',
                  style: TextStyle(color: c.textMuted, fontSize: 11),
                ),
                if (!isLast) const TextSpan(text: ', '),
              ],
            ),
            style: TextStyle(color: c.textTertiary, fontSize: 12),
          )
        : Text(
            isLast ? r.displayName : '${r.displayName}, ',
            style: TextStyle(color: c.textTertiary, fontSize: 12),
          );

    if (hasName && !isTouchPlatform) {
      label = Tooltip(message: r.address, child: label);
    }

    return _withContactCard(context, r, label);
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: c.textDimmed),
        const SizedBox(width: 6),
        SizedBox(
          width: 44,
          child: Text(
            label,
            style: TextStyle(
              color: c.textDimmed,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              color: c.textTertiary,
              fontSize: 12,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

class _AttachmentsSection extends StatelessWidget {
  const _AttachmentsSection({
    required this.emailId,
    required this.attachments,
    this.onAttachmentPreview,
    this.activePreviewAttachmentId,
    this.bytesLoader,
  });
  final String emailId;
  final List<EmailAttachment> attachments;
  /// Where an attachment's bytes come from, when they do not come from the
  /// provider. Non-null exactly for the attachments *inside* a previewed
  /// `.eml`, whose parts have no server-side id to download by — the choice is
  /// made on this being set, never by inspecting the id, since a MIME path
  /// like `2` is a perfectly plausible provider id too.
  final Future<List<int>?> Function(EmailAttachment attachment)? bytesLoader;
  final void Function(_AttachmentPreviewKind kind, String path, String name,
      String attachmentId, IconData icon)? onAttachmentPreview;
  final String? activePreviewAttachmentId;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.attach_file_rounded, size: 14, color: c.textDimmed),
        const SizedBox(width: 6),
        SizedBox(
          width: 44,
          child: Text(
            'Files',
            style: TextStyle(
              color: c.textDimmed,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: attachments
                    .map((a) => _AttachmentChip(
                          emailId: emailId,
                          attachment: a,
                          onAttachmentPreview: onAttachmentPreview,
                          isActive: a.id == activePreviewAttachmentId,
                          bytesLoader: bytesLoader == null
                              ? null
                              : () => bytesLoader!(a),
                        ))
                    .toList(),
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: _SaveAllButton(
                  emailId: emailId,
                  attachments: attachments,
                  bytesLoader: bytesLoader,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SaveAllButton extends StatefulWidget {
  const _SaveAllButton({
    required this.emailId,
    required this.attachments,
    this.bytesLoader,
  });
  final String emailId;
  final List<EmailAttachment> attachments;

  /// See [_AttachmentsSection.bytesLoader].
  final Future<List<int>?> Function(EmailAttachment attachment)? bytesLoader;

  @override
  State<_SaveAllButton> createState() => _SaveAllButtonState();
}

class _SaveAllButtonState extends State<_SaveAllButton> {
  bool _isLoading = false;
  bool _isPressed = false;
  int _completed = 0;
  int _total = 0;

  bool get _isMobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  Future<void> _saveAll() async {
    if (_isLoading) return;
    setState(() {
      _isLoading = true;
      _completed = 0;
      _total = widget.attachments.length;
    });
    try {
      if (_isMobile) {
        await _saveAllMobile();
      } else {
        await _saveAllDesktop();
      }
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _completed = 0;
          _total = 0;
        });
      }
    }
  }

  /// This attachment's bytes, from the provider or from [widget.bytesLoader].
  /// Returns the bytes, or the reason there are none.
  Future<(List<int>?, String?)> _bytesFor(EmailAttachment attachment) async {
    final loader = widget.bytesLoader;
    if (loader != null) {
      final bytes = await loader(attachment);
      return (bytes, bytes == null ? 'could not be read' : null);
    }
    final result = await sl<DownloadAttachment>()(DownloadAttachmentParams(
      messageId: widget.emailId,
      attachmentId: attachment.id,
    ));
    return result.fold((f) => (null, f.message), (b) => (b, null));
  }

  /// `name`, `name (2)`, `name (3)` … so a message whose attachments share a
  /// name saves all of them.
  ///
  /// Several attachments on one message routinely have the same name — five
  /// `Undeliverable:` bounces off one send — and every one of them used to be
  /// written to the same path, so four of the five were silently lost behind
  /// a progress bar that counted all five.
  static String _uniqueName(String name, Set<String> taken) {
    final sanitized = _sanitizedFileName(name);
    if (taken.add(sanitized)) return sanitized;

    final dot = sanitized.lastIndexOf('.');
    final stem = dot <= 0 ? sanitized : sanitized.substring(0, dot);
    final ext = dot <= 0 ? '' : sanitized.substring(dot);
    for (var i = 2;; i++) {
      final candidate = '$stem ($i)$ext';
      if (taken.add(candidate)) return candidate;
    }
  }

  Future<void> _saveAllDesktop() async {
    final directory = await getDirectoryPath();
    if (directory == null || !mounted) return;

    final errors = <String>[];
    final used = <String>{};
    for (final attachment in widget.attachments) {
      final (bytes, error) = await _bytesFor(attachment);
      if (!mounted) return;
      if (bytes == null) {
        errors.add('${attachment.name}: $error');
      } else {
        try {
          await File('$directory/${_uniqueName(attachment.name, used)}')
              .writeAsBytes(bytes);
        } catch (e) {
          errors.add('${attachment.name}: $e');
        }
      }
      if (mounted) setState(() => _completed++);
    }

    if (!mounted) return;
    if (errors.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save:\n${errors.join('\n')}')),
      );
    }
  }

  Future<void> _saveAllMobile() async {
    // A bucket of this message's own, so a Save All on one previewed `.eml`
    // cannot overwrite the files a Save All on another just staged — the same
    // reason `_scratchFile` buckets, reached from the other direction. The
    // de-duplication below only spans one call.
    final temp = await getTemporaryDirectory();
    final dir = Directory('${temp.path}/nightmail_attachments/'
        '${widget.emailId.hashCode.toRadixString(16)}');
    await dir.create(recursive: true);

    final errors = <String>[];
    final xFiles = <XFile>[];
    final used = <String>{};
    for (final attachment in widget.attachments) {
      final (bytes, _) = await _bytesFor(attachment);
      if (!mounted) return;
      if (bytes == null) {
        errors.add(attachment.name);
      } else {
        final path = '${dir.path}/${_uniqueName(attachment.name, used)}';
        await File(path).writeAsBytes(bytes);
        xFiles.add(XFile(path, mimeType: attachment.contentType));
      }
      if (mounted) setState(() => _completed++);
    }

    if (!mounted) return;
    if (xFiles.isNotEmpty) {
      await SharePlus.instance.share(ShareParams(files: xFiles));
    }
    if (!mounted) return;
    if (errors.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to download: ${errors.join(', ')}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isMultipleFiles = _total > 1;
    final progress = _total > 0 ? _completed / _total : 0.0;

    final BoxDecoration decoration;
    if (_isLoading && isMultipleFiles) {
      decoration = BoxDecoration(
        gradient: LinearGradient(
          colors: [
            AppColors.accent.withAlpha(90),
            AppColors.accent.withAlpha(90),
            c.badgeBg,
            c.badgeBg,
          ],
          stops: [0.0, progress, progress, 1.0],
        ),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: AppColors.accent.withAlpha(80), width: 0.5),
      );
    } else {
      decoration = BoxDecoration(
        color: _isPressed ? AppColors.accent.withAlpha(70) : c.badgeBg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: AppColors.accent.withAlpha(80), width: 0.5),
      );
    }

    return GestureDetector(
      onTap: _saveAll,
      onTapDown: (_) => setState(() => _isPressed = true),
      onTapUp: (_) => setState(() => _isPressed = false),
      onTapCancel: () => setState(() => _isPressed = false),
      child: AnimatedScale(
        scale: _isPressed ? 0.93 : 1.0,
        duration: const Duration(milliseconds: 70),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: decoration,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_isLoading)
                SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.5,
                    color: AppColors.accent,
                  ),
                )
              else
                Icon(Icons.save_alt_rounded, size: 11, color: c.textTertiary),
              const SizedBox(width: 4),
              Text(
                'Save all',
                style: TextStyle(color: c.textTertiary, fontSize: 11),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AttachmentChip extends StatefulWidget {
  const _AttachmentChip({
    required this.emailId,
    required this.attachment,
    this.onAttachmentPreview,
    this.isActive = false,
    this.bytesLoader,
  });
  final String emailId;
  final EmailAttachment attachment;

  /// See [_AttachmentsSection.bytesLoader].
  final Future<List<int>?> Function()? bytesLoader;
  final void Function(_AttachmentPreviewKind kind, String path, String name,
      String attachmentId, IconData icon)? onAttachmentPreview;
  final bool isActive;

  @override
  State<_AttachmentChip> createState() => _AttachmentChipState();
}

class _AttachmentChipState extends State<_AttachmentChip> {
  static const _previewableImageExts = {
    'jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp'
  };

  bool _isLoading = false;

  bool get _isMobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  _AttachmentPreviewKind? get _previewKind {
    final ct = widget.attachment.contentType.toLowerCase();
    final ext = widget.attachment.name.contains('.')
        ? widget.attachment.name.split('.').last.toLowerCase()
        : '';
    if (ct.contains('pdf') || ext == 'pdf') return _AttachmentPreviewKind.webFile;
    if (ct.contains('rfc822') || ext == 'eml') return _AttachmentPreviewKind.eml;
    if ((ct.startsWith('image/') && !ct.contains('svg')) ||
        _previewableImageExts.contains(ext)) {
      return _AttachmentPreviewKind.image;
    }
    return null;
  }

  /// OOXML office format (docx/xlsx/pptx) this attachment can preview as, or
  /// null. Legacy binary .doc/.xls/.ppt are intentionally excluded — the JS
  /// libraries can't read them and they keep the open-externally behaviour.
  OfficeFormat? get _officeFormat {
    final ext = widget.attachment.name.contains('.')
        ? widget.attachment.name.split('.').last.toLowerCase()
        : '';
    switch (ext) {
      case 'docx':
        return OfficeFormat.docx;
      case 'xlsx':
        return OfficeFormat.xlsx;
      case 'pptx':
        return OfficeFormat.pptx;
      default:
        return null;
    }
  }

  bool get _isMarkdown => isMarkdownFile(
        name: widget.attachment.name,
        contentType: widget.attachment.contentType,
      );

  static IconData _iconFor(String contentType, String name) {
    final ct = contentType.toLowerCase();
    final ext =
        name.contains('.') ? name.split('.').last.toLowerCase() : '';
    if (ct.startsWith('image/')) { return Icons.image_rounded; }
    if (ct.contains('pdf') || ext == 'pdf') { return Icons.picture_as_pdf_rounded; }
    if (ct.contains('rfc822') || ext == 'eml') { return Icons.mail_outline_rounded; }
    if (isMarkdownFile(contentType: contentType, name: name)) {
      return Icons.article_rounded;
    }
    if (ct.contains('word') || ext == 'doc' || ext == 'docx') { return Icons.description_rounded; }
    if (ct.contains('excel') || ct.contains('spreadsheet') ||
        ext == 'xls' || ext == 'xlsx' || ext == 'csv') { return Icons.table_chart_rounded; }
    if (ct.contains('powerpoint') || ct.contains('presentation') ||
        ext == 'ppt' || ext == 'pptx') { return Icons.slideshow_rounded; }
    if (ct.contains('zip') || ct.contains('archive') ||
        ext == 'zip' || ext == 'rar' || ext == '7z') { return Icons.folder_zip_rounded; }
    if (ct.startsWith('audio/')) { return Icons.audio_file_rounded; }
    if (ct.startsWith('video/')) { return Icons.video_file_rounded; }
    return Icons.attach_file_rounded;
  }

  /// A scratch file for this attachment, under a directory of its own.
  ///
  /// Several attachments on one message routinely share a name — five
  /// `Undeliverable: …` bounces off one send, say — so the name alone is not a
  /// unique path, and every one of them landed on top of the last. Two bugs
  /// came out of that, and the second is the one that looks like nothing
  /// happened: the reading pane keys its preview on the *path*
  /// (`ValueKey(_previewPath)`), so an unchanged key reuses the existing State,
  /// `initState` never runs again, and picking a different attachment goes on
  /// showing the first one. Whichever State does read gets the wrong bytes
  /// anyway, since the write clobbered them.
  ///
  /// The directory carries the discriminator rather than the file name, so the
  /// name stays exactly what the sender called it — it is what the preview
  /// header shows, and what the mobile share sheet offers to save.
  Future<File> _scratchFile() async {
    final dir = await getTemporaryDirectory();
    final bucket = Directory('${dir.path}/nightmail_attachments/'
        '${widget.attachment.id.hashCode.toRadixString(16)}');
    await bucket.create(recursive: true);
    return File(
        '${bucket.path}/${_sanitizedFileName(widget.attachment.name)}');
  }

  Future<void> _withBytes(Future<void> Function(List<int> bytes) action) async {
    if (_isLoading) return;
    setState(() => _isLoading = true);
    try {
      final loader = widget.bytesLoader;
      if (loader != null) {
        final bytes = await loader();
        if (!mounted) return;
        if (bytes == null) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
                content: Text('Could not read that part of the message')),
          );
          return;
        }
        await action(bytes);
        return;
      }

      final result = await sl<DownloadAttachment>()(DownloadAttachmentParams(
        messageId: widget.emailId,
        attachmentId: widget.attachment.id,
      ));
      if (!mounted) return;
      await result.fold(
        (failure) async {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not download: ${failure.message}')),
          );
        },
        action,
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _open() => _withBytes((bytes) async {
        final file = await _scratchFile();
        await file.writeAsBytes(bytes);
        await OpenFile.open(file.path);
      });

  Future<void> _previewAttachment(_AttachmentPreviewKind kind) =>
      _withBytes((bytes) async {
        final file = await _scratchFile();
        await file.writeAsBytes(bytes);
        widget.onAttachmentPreview?.call(
          kind,
          file.path,
          widget.attachment.name,
          widget.attachment.id,
          _iconFor(widget.attachment.contentType, widget.attachment.name),
        );
      });

  /// Office (docx/xlsx/pptx) preview. Word and PowerPoint try their ArtCraft
  /// CLI → PDF first. After that, Word goes straight to the JS viewer, while
  /// Excel and PowerPoint use LibreOffice → PDF when available and fall back
  /// to the JS viewer otherwise. The download spinner (`_isLoading`) stays up
  /// across the whole download-and-render/convert wait.
  Future<void> _previewOffice(OfficeFormat fmt) => _withBytes((bytes) async {
        final docFile = await _scratchFile();
        await docFile.writeAsBytes(bytes);

        final svc = sl<OfficePreviewService>();
        final previewPath = await svc.convertWithArtCraft(docFile.path) ??
            (fmt == OfficeFormat.docx
                ? null
                : await svc.convertToPdf(docFile.path)) ??
            await svc.buildJsViewer(docFile.path, fmt);

        if (!mounted) return;
        widget.onAttachmentPreview?.call(
          _AttachmentPreviewKind.webFile,
          previewPath,
          widget.attachment.name,
          widget.attachment.id,
          _iconFor(widget.attachment.contentType, widget.attachment.name),
        );
      });

  /// Markdown preview: rendered to HTML here and shown on the same webview
  /// surface the PDF and Office previews use.
  ///
  /// It cannot go through [_previewKind] the way a PDF does, tempting as that
  /// is when `webFile` is where it ends up: that path writes the attachment's
  /// own bytes to disk and hands the path to the webview, which would render
  /// the markdown *source* as plain text. The build step is the whole point,
  /// so this branches like [_previewOffice] does.
  Future<void> _previewMarkdown() {
    // Read before the await: the app's own brightness, not the OS's, since
    // `prefers-color-scheme` would follow the system past the in-app toggle.
    final dark = Theme.of(context).brightness == Brightness.dark;
    return _withBytes((bytes) async {
      final path =
          await sl<MarkdownPreviewService>().buildPreview(bytes, dark: dark);
      if (!mounted) return;
      widget.onAttachmentPreview?.call(
        _AttachmentPreviewKind.webFile,
        path,
        widget.attachment.name,
        widget.attachment.id,
        _iconFor(widget.attachment.contentType, widget.attachment.name),
      );
    });
  }

  Future<void> _saveAs() => _withBytes((bytes) async {
        if (_isMobile) {
          // Mobile: share sheet lets the user pick Files / Downloads
          final tmp = await _scratchFile();
          await tmp.writeAsBytes(bytes);
          await SharePlus.instance.share(ShareParams(
            files: [XFile(tmp.path, mimeType: widget.attachment.contentType)],
          ));
        } else {
          // Desktop: native save-as dialog
          final location = await getSaveLocation(
            suggestedName: widget.attachment.name,
          );
          if (location != null) {
            await File(location.path).writeAsBytes(bytes);
          }
        }
      });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final previewKind = _previewKind;
    final officeFormat = _officeFormat;
    return GestureDetector(
      onTap: _isMobile
          ? _open
          : previewKind != null
              ? () => _previewAttachment(previewKind)
              : officeFormat != null
                  ? () => _previewOffice(officeFormat)
                  : _isMarkdown
                      ? _previewMarkdown
                      : null,
      onDoubleTap: _isMobile ? null : _open,
      onLongPress: _isMobile ? _saveAs : null,
      onSecondaryTap: _isMobile ? null : _saveAs,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        constraints: const BoxConstraints(maxWidth: 260),
        decoration: BoxDecoration(
          color: widget.isActive
              ? AppColors.accent.withValues(alpha: 0.12)
              : c.badgeBg,
          borderRadius: BorderRadius.circular(5),
          border: widget.isActive
              ? Border.all(color: AppColors.accent.withValues(alpha: 0.4), width: 1)
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_isLoading)
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 1.5,
                  color: AppColors.accent,
                ),
              )
            else
              Icon(
                _iconFor(widget.attachment.contentType, widget.attachment.name),
                size: 12,
                color: c.textMuted,
              ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                widget.attachment.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.textTertiary, fontSize: 11),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmailBody extends StatelessWidget {
  const _EmailBody({required this.email, this.onControllerReady});
  final Email email;
  final void Function(HtmlViewController)? onControllerReady;

  static String _senderDomain(String address) {
    final at = address.lastIndexOf('@');
    if (at == -1 || at == address.length - 1) return address.toLowerCase();
    return address.substring(at + 1).toLowerCase();
  }

  @override
  Widget build(BuildContext context) {
    if (email.bodyType == EmailBodyType.html) {
      return HtmlBodyView(
        html: email.body,
        inlineAttachments: email.inlineAttachments,
        senderDomain: _senderDomain(email.from.address),
        cacheKey: email.id,
        onControllerReady: onControllerReady,
      );
    }

    return PlainTextBodyView(text: email.body);
  }
}

class _WebFilePreview extends StatefulWidget {
  const _WebFilePreview({
    super.key,
    required this.filePath,
    required this.fileName,
    required this.icon,
    required this.onClose,
    this.sourceUrl,
  });
  final String filePath;
  final String fileName;
  final IconData icon;
  final VoidCallback onClose;

  /// Where the document came from, when it came from the web. See
  /// [_PreviewHeader.sourceUrl].
  final String? sourceUrl;

  @override
  State<_WebFilePreview> createState() => _WebFilePreviewState();
}

class _WebFilePreviewState extends State<_WebFilePreview> {
  HtmlViewController? _htmlController;
  StreamSubscription<String>? _linkSub;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _initHtmlView();
  }

  Future<void> _initHtmlView() async {
    final ctrl = HtmlViewController();
    await ctrl.initialize();
    if (_disposed) { unawaited(ctrl.dispose()); return; }
    // The native side cancels every http/https/mailto navigation and reports
    // it here, so without a listener a link in a previewed document is simply
    // dead — which a markdown README, being mostly links, makes obvious. It
    // goes to `openBodyLink` rather than `launchUrl` so a cloud-document link
    // still previews in place, exactly as it does from a message body; the
    // preview header's own title is the one that deliberately does not (see
    // [_PreviewHeader]).
    _linkSub = ctrl.onLinkOpened.listen((url) {
      if (mounted) unawaited(openBodyLink(context, url));
    });
    setState(() => _htmlController = ctrl);
    unawaited(ctrl.loadUrl(Uri.file(widget.filePath).toString()));
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_linkSub?.cancel());
    unawaited(_htmlController?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _htmlController;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PreviewHeader(
          icon: widget.icon,
          fileName: widget.fileName,
          sourceUrl: widget.sourceUrl,
          onClose: widget.onClose,
        ),
        Divider(height: 1, color: context.colors.border),
        Expanded(
          child: ctrl != null
              ? HtmlViewWidget(controller: ctrl)
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

/// Hands the document's own URL to the browser. Deliberately not
/// `openBodyLink`: see [_PreviewHeader].
void _openExternally(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return;
  unawaited(launchWebUrl(uri));
}

/// The bar above a preview: what is being shown, and the way out of it.
///
/// When [sourceUrl] is set the title is a link as well as a label. A cloud
/// document is drawn here *instead of* the browser tab the reader clicked, so
/// this is the only thing left offering them the file where it lives — to
/// comment on it, edit it, or share it on. It goes straight to [launchUrl]
/// rather than through `openBodyLink`, which would find the enclosing
/// [CloudDocumentPreviewHost] and fetch the document all over again.
class _PreviewHeader extends StatelessWidget {
  const _PreviewHeader({
    required this.icon,
    required this.fileName,
    required this.onClose,
    this.sourceUrl,
  });
  final IconData icon;
  final String fileName;
  final VoidCallback onClose;

  /// The document's own web address, or null for a preview of something that
  /// arrived with the message and has nowhere else to be opened.
  final String? sourceUrl;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Icon(icon, size: 14, color: c.textMuted),
          const SizedBox(width: 6),
          Expanded(
            child: sourceUrl == null
                ? Text(
                    fileName,
                    style: TextStyle(
                      color: c.textSecondary,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                    overflow: TextOverflow.ellipsis,
                  )
                // A Row rather than the bare link: the title must keep the
                // full width for its ellipsis while the *clickable* area stays
                // the text, not the empty bar beside it.
                : Row(
                    children: [
                      Flexible(
                        child: _PreviewSourceLink(
                          fileName: fileName,
                          url: sourceUrl!,
                        ),
                      ),
                    ],
                  ),
          ),
          if (sourceUrl != null) ...[
            const SizedBox(width: 8),
            // The always-visible half of the affordance. The title's underline
            // only appears under the pointer, and a reader who never happens to
            // hover the exact text would never learn the file can still be
            // opened where it lives.
            Tooltip(
              message: 'Open in browser',
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () => _openExternally(sourceUrl!),
                  child: Icon(Icons.open_in_new_rounded,
                      size: touchIcon(14), color: c.textMuted),
                ),
              ),
            ),
          ],
          const SizedBox(width: 8),
          GestureDetector(
            onTap: onClose,
            child: Icon(Icons.close_rounded,
                size: touchIcon(16), color: c.textMuted),
          ),
        ],
      ),
    );
  }
}

/// The preview title as a link. Hover-underlined rather than permanently
/// styled: it is the bar's label first, and a row of blue in the chrome above
/// every cloud preview would read as an alert.
class _PreviewSourceLink extends StatefulWidget {
  const _PreviewSourceLink({required this.fileName, required this.url});
  final String fileName;
  final String url;

  @override
  State<_PreviewSourceLink> createState() => _PreviewSourceLinkState();
}

class _PreviewSourceLinkState extends State<_PreviewSourceLink> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Tooltip(
      message: 'Open in browser',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          onTap: () => _openExternally(widget.url),
          child: Text(
            widget.fileName,
            style: TextStyle(
              color: _hovering ? AppColors.accent : c.textSecondary,
              fontSize: 12,
              fontWeight: FontWeight.w500,
              decoration: _hovering ? TextDecoration.underline : null,
              decorationColor: AppColors.accent,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

class _ImagePreview extends StatelessWidget {
  const _ImagePreview({
    super.key,
    required this.filePath,
    required this.fileName,
    required this.onClose,
    this.sourceUrl,
  });
  final String filePath;
  final String fileName;
  final VoidCallback onClose;

  /// Where the image came from, when it came from the web. See
  /// [_PreviewHeader.sourceUrl].
  final String? sourceUrl;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PreviewHeader(
          icon: Icons.image_rounded,
          fileName: fileName,
          sourceUrl: sourceUrl,
          onClose: onClose,
        ),
        Divider(height: 1, color: c.border),
        Expanded(
          child: ColoredBox(
            color: c.surfacePanel,
            child: InteractiveViewer(
              minScale: 0.1,
              maxScale: 6,
              child: Center(
                child: Image.file(
                  File(filePath),
                  errorBuilder: (context, error, stackTrace) => Text(
                    'Could not preview image',
                    style: TextStyle(color: c.textMuted, fontSize: 12),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _EmlPreview extends StatefulWidget {
  const _EmlPreview({
    super.key,
    required this.filePath,
    required this.fileName,
    required this.onClose,
    this.onAttachmentPreview,
    this.activePreviewAttachmentId,
  });
  final String filePath;
  final String fileName;
  final VoidCallback onClose;

  /// Previewing an attachment of the attached message replaces this preview
  /// with that one, on the same surface. Closing then returns to the message
  /// body rather than to the `.eml` — one surface, one back step, and a
  /// bounce chain stays walkable without a stack to reason about.
  final void Function(_AttachmentPreviewKind kind, String path, String name,
      String attachmentId, IconData icon)? onAttachmentPreview;
  final String? activePreviewAttachmentId;

  @override
  State<_EmlPreview> createState() => _EmlPreviewState();
}

class _EmlPreviewState extends State<_EmlPreview> {
  Email? _email;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final bytes = await File(widget.filePath).readAsBytes();
      final email = await sl<EmlParser>().parse(bytes, id: widget.filePath);
      if (!mounted) return;
      setState(() => _email = email);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Could not open email: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final email = _email;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PreviewHeader(
          icon: Icons.mail_outline_rounded,
          fileName: widget.fileName,
          onClose: widget.onClose,
        ),
        Divider(height: 1, color: c.border),
        Expanded(
          child: _error != null
              ? Center(
                  child: Text(
                    _error!,
                    style: TextStyle(color: c.textMuted, fontSize: 12),
                  ),
                )
              : email != null
                  ? _EmlBodyView(
                      email: email,
                      filePath: widget.filePath,
                      onAttachmentPreview: widget.onAttachmentPreview,
                      activePreviewAttachmentId:
                          widget.activePreviewAttachmentId,
                    )
                  : const Center(
                      child: CircularProgressIndicator(
                          strokeWidth: 1.5, color: AppColors.accent),
                    ),
        ),
      ],
    );
  }
}

class _EmlBodyView extends StatelessWidget {
  const _EmlBodyView({
    required this.email,
    required this.filePath,
    this.onAttachmentPreview,
    this.activePreviewAttachmentId,
  });
  final Email email;

  /// The `.eml` on disk. Its parts are re-read from here on demand rather than
  /// held in memory: a previewed message is opened far more often than its
  /// attachments are.
  final String filePath;

  final void Function(_AttachmentPreviewKind kind, String path, String name,
      String attachmentId, IconData icon)? onAttachmentPreview;
  final String? activePreviewAttachmentId;

  /// The bytes of one part of this message, for [_AttachmentsSection]. Null on
  /// any failure — the file has been moved or truncated, or the id names a
  /// part that is no longer there.
  Future<List<int>?> _partBytes(EmailAttachment attachment) async {
    try {
      final bytes = await File(filePath).readAsBytes();
      return await sl<EmlParser>()
          .attachmentBytes(bytes, attachmentId: attachment.id);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                email.subject,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '${email.from.displayName} <${email.from.address}>  ·  '
                '${formatEmailDateLong(email.receivedDateTime)}',
                style: TextStyle(color: c.textTertiary, fontSize: 11),
                overflow: TextOverflow.ellipsis,
              ),
              // Who else it went to. An attached message is usually being read
              // to work out who was told what, so the recipients are the point
              // of opening it and not incidental to the sender.
              if (email.toRecipients.isNotEmpty)
                _EmlRecipientLine(
                  label: 'To',
                  recipients: email.toRecipients,
                ),
              if (email.ccRecipients.isNotEmpty)
                _EmlRecipientLine(
                  label: 'Cc',
                  recipients: email.ccRecipients,
                ),
              if (email.bccRecipients.isNotEmpty)
                _EmlRecipientLine(
                  label: 'Bcc',
                  recipients: email.bccRecipients,
                ),
              if (email.attachments.isNotEmpty) ...[
                const SizedBox(height: 10),
                _AttachmentsSection(
                  emailId: email.id,
                  attachments: email.attachments,
                  onAttachmentPreview: onAttachmentPreview,
                  activePreviewAttachmentId: activePreviewAttachmentId,
                  bytesLoader: _partBytes,
                ),
              ],
            ],
          ),
        ),
        Divider(height: 1, color: c.border),
        Expanded(child: _EmailBody(email: email)),
      ],
    );
  }
}

/// One `To:`/`Cc:` line of a previewed `.eml`'s header.
///
/// Capped at two lines rather than one: a mailing list has more names than fit
/// across the pane, and truncating at the first is a way to be told there were
/// other recipients without being told who.
class _EmlRecipientLine extends StatelessWidget {
  const _EmlRecipientLine({required this.label, required this.recipients});

  final String label;
  final List<EmailAddress> recipients;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // [EmailAddress.displayName] already falls back to the address.
    final names = recipients.map((r) => r.displayName).join(', ');
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Text(
        '$label: $names',
        style: TextStyle(color: c.textTertiary, fontSize: 11),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}
