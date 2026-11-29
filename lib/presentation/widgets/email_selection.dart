import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../domain/entities/email.dart';
import '../../domain/entities/email_folder.dart';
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
import '../blocs/mail_poller/mail_poller_cubit.dart';

/// The blocs opening a message touches, resolved before anything is
/// dispatched: a detached window holds only some of them, and the row or card
/// that was tapped can be gone by the time the message has loaded.
class _ReadingBlocs {
  _ReadingBlocs.of(BuildContext context)
      : home = context.read<HomeCubit>(),
        detail = context.read<EmailDetailBloc>(),
        list = context.read<EmailListBloc>(),
        folders = context.read<FolderListBloc>(),
        poller = context.read<MailPollerCubit>();

  final HomeCubit home;
  final EmailDetailBloc detail;
  final EmailListBloc list;
  final FolderListBloc folders;
  final MailPollerCubit poller;

  List<EmailFolder> get loadedFolders {
    final state = folders.state;
    return state is FolderListLoaded ? state.folders : const [];
  }

  EmailFolder? get inbox => loadedFolders
      .where((f) => f.displayName.toLowerCase() == 'inbox')
      .firstOrNull;
}

/// Opens [email] in the reading pane: selects it, loads its full content, and
/// marks its thread read once that content actually finishes loading.
///
/// The one place a tapped row, or an adjacent thread reached by a reading-pane
/// swipe, becomes the message on screen — see [_markThreadReadOnceLoaded] for
/// why marking waits.
void openEmailForReading(
  BuildContext context,
  Email email,
  EmailFolder? selectedFolder,
) {
  final blocs = _ReadingBlocs.of(context);
  blocs.home.selectEmail(email.id);
  blocs.detail.add(EmailDetailLoadRequested(emailId: email.id));
  // Marking is thread-wide: opening a conversation flips every unread
  // message in it, not just the one shown in the reading pane. This also
  // covers the case where the newest message is already read but an
  // older one in the thread is still unread.
  final unreadIds = _unreadThreadEmailIds(blocs, email);
  if (unreadIds.isNotEmpty) {
    _markThreadReadOnceLoaded(blocs, email, unreadIds, selectedFolder);
  }
}

/// Opens the message a notification tap named, with the same mark-as-read a
/// tapped row gets (see [openEmailForReading]).
///
/// Only the id is known here, and the list may not hold the message at all: a
/// tap that launched the app arrives before the list has loaded. So what is
/// unread is worked out from the loaded message rather than from a row.
void openNotifiedEmailForReading(BuildContext context, String emailId) {
  final blocs = _ReadingBlocs.of(context);
  blocs.detail.add(EmailDetailLoadRequested(emailId: emailId));
  blocs.home.openEmailFromNotification(emailId);
  _whenLoaded(blocs, emailId, (email) {
    final unreadIds = _unreadThreadEmailIds(blocs, email);
    if (unreadIds.isEmpty) return;
    // Notifications are raised for Inbox mail only, whatever folder the list
    // is showing, so the Inbox is the folder whose count moves.
    final inbox = blocs.inbox;
    final inboxReads = _inboxMessageCount(blocs, email, unreadIds, inbox);
    _markThreadRead(
      blocs,
      unreadIds,
      folderReads: {if (inbox != null) inbox.id: inboxReads},
      inboxReads: inboxReads,
    );
  });
}

/// Opens the message a task or a commitment links to, narrows the list to its
/// thread so it arrives with its context, and marks it read once loaded.
///
/// Throws, having dispatched nothing, where there is no reading pane (a
/// detached window): the caller shows its hint. Not for a phone, where the
/// thread list is what comes on screen and the message is opened from there.
void openLinkedEmailForReading(BuildContext context, String emailId) {
  final blocs = _ReadingBlocs.of(context);
  blocs.detail.add(EmailDetailLoadRequested(emailId: emailId));
  blocs.list.add(EmailListThreadFocusRequested(emailId: emailId));
  blocs.home.selectEmail(emailId);
  _whenLoaded(blocs, emailId, (email) {
    final unreadIds = _unreadThreadEmailIds(blocs, email);
    if (unreadIds.isEmpty) return;
    // Linked mail can be filed anywhere, so each message moves the count of
    // the folders it says it is in. One that does not say moves none.
    final byId = _knownEmails(blocs, email);
    final folderReads = <String, int>{};
    for (final folder in blocs.loadedFolders) {
      final reads = unreadIds
          .map((id) => byId[id])
          .nonNulls
          .where((e) => !_isUnplaced(e) && e.isInFolder(folder.id))
          .length;
      if (reads > 0) folderReads[folder.id] = reads;
    }
    _markThreadRead(
      blocs,
      unreadIds,
      folderReads: folderReads,
      inboxReads: folderReads[blocs.inbox?.id] ?? 0,
    );
  });
}

/// Ids of every unread message that belongs to [email]'s conversation thread
/// (falling back to just [email] itself when it isn't part of a thread or the
/// list state is unavailable). Grouping mirrors the email list panel: messages
/// share a thread when their `conversationId` (or, absent one, their own id)
/// matches.
List<String> _unreadThreadEmailIds(_ReadingBlocs blocs, Email email) {
  final listState = blocs.list.state;
  final threadKey = email.conversationId ?? email.id;
  if (listState is! EmailListLoaded) {
    return email.isRead ? const [] : [email.id];
  }
  return [
    for (final e in listState.emails)
      if ((e.conversationId ?? e.id) == threadKey && !e.isRead) e.id,
    // A message opened from a notification may not be listed (yet). A listed
    // one is taken at its row's word above.
    if (!email.isRead && !listState.emails.any((e) => e.id == email.id))
      email.id,
  ];
}

/// Marks [unreadIds] read only once [email]'s content actually finishes
/// loading, not the instant it's opened. Firing the mark-read/unread-count
/// side effects eagerly meant an unread email that fails to open offline
/// (never cached with a full body, no network to fall back to) got marked
/// read anyway — the user could no longer tell it was still unseen once they
/// went back online, even though they'd never actually read it.
void _markThreadReadOnceLoaded(
  _ReadingBlocs blocs,
  Email email,
  List<String> unreadIds,
  EmailFolder? selectedFolder,
) {
  // Counted now, while the rows are still unread, not once the load lands.
  final inboxReads =
      _inboxMessageCount(blocs, email, unreadIds, selectedFolder);
  _whenLoaded(
    blocs,
    email.id,
    (_) => _markThreadRead(
      blocs,
      unreadIds,
      folderReads: {
        if (selectedFolder != null) selectedFolder.id: unreadIds.length,
      },
      inboxReads: inboxReads,
    ),
  );
}

/// Runs [onLoaded] when the load just requested brings [emailId] on screen;
/// never if it fails or another message gets there first.
void _whenLoaded(
  _ReadingBlocs blocs,
  String emailId,
  void Function(Email email) onLoaded,
) {
  blocs.detail.stream
      .firstWhere((s) => s is EmailDetailLoaded || s is EmailDetailError)
      .then((state) {
    if (state is! EmailDetailLoaded || state.email.id != emailId) return;
    if (blocs.list.isClosed || blocs.folders.isClosed) return;
    onLoaded(state.email);
  });
}

void _markThreadRead(
  _ReadingBlocs blocs,
  List<String> unreadIds, {
  required Map<String, int> folderReads,
  required int inboxReads,
}) {
  blocs.list.add(
    EmailListMarkThreadReadRequested(emailIds: unreadIds, isRead: true),
  );
  for (final MapEntry(key: folderId, value: reads) in folderReads.entries) {
    if (reads == 0) continue;
    blocs.folders.add(
      FolderListUnreadCountChanged(
        folderId: folderId,
        unreadCountDelta: -reads,
      ),
    );
  }
  // The poller's count is the *Inbox's* unread count — it is what the dock
  // badge and the header envelope show — so only the thread's Inbox
  // messages move it, the same rule the delete and move paths apply. It
  // used to decrement once per message read in any folder, and the poller
  // now re-applies a decrement over the next server count it matches, so
  // an Archive read would otherwise hold the Inbox badge one too low.
  for (var i = 0; i < inboxReads; i++) {
    blocs.poller.decrementUnreadCount();
  }
}

/// How many of [unreadIds] are messages that live in the Inbox.
///
/// A folder listing carries a thread's other-folder messages too (the copies
/// in Sent, already-filed replies), and the user may be reading from any
/// folder, so membership is per message: [Email.isInFolder] against the
/// Inbox's id where the folder list knows it. A row with no folder
/// information at all came straight from the listed folder, so it is in the
/// Inbox exactly when that is the folder being read.
int _inboxMessageCount(
  _ReadingBlocs blocs,
  Email email,
  List<String> unreadIds,
  EmailFolder? selectedFolder,
) {
  final readingInbox = selectedFolder?.displayName.toLowerCase() == 'inbox';
  final inboxId = blocs.inbox?.id;
  final byId = _knownEmails(blocs, email);
  var count = 0;
  for (final id in unreadIds) {
    final e = byId[id];
    if (e == null) continue;
    final inInbox =
        inboxId == null || _isUnplaced(e) ? readingInbox : e.isInFolder(inboxId);
    if (inInbox) count++;
  }
  return count;
}

Map<String, Email> _knownEmails(_ReadingBlocs blocs, Email email) {
  final listState = blocs.list.state;
  return {
    if (listState is EmailListLoaded)
      for (final e in listState.emails) e.id: e,
    email.id: email,
  };
}

/// Carries no folder information at all.
bool _isUnplaced(Email e) => e.folderIds.isEmpty && e.parentFolderId == null;
