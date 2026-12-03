import 'package:equatable/equatable.dart';

sealed class EmailListEvent extends Equatable {
  const EmailListEvent();

  @override
  List<Object?> get props => [];
}

final class EmailListLoadRequested extends EmailListEvent {
  const EmailListLoadRequested({this.folderId, this.folderDisplayName});
  final String? folderId;
  final String? folderDisplayName;

  @override
  List<Object?> get props => [folderId, folderDisplayName];
}

final class EmailListLoadMoreRequested extends EmailListEvent {
  const EmailListLoadMoreRequested();
}

final class EmailListRefreshRequested extends EmailListEvent {
  const EmailListRefreshRequested({this.folderId});
  final String? folderId;

  @override
  List<Object?> get props => [folderId];
}

/// A message has just been sent from the active account — a reply or forward
/// from the compose window, or a new message. The listing is re-read so the
/// message's Sent copy joins its thread; see `EmailListBloc._onMessageSent`
/// for why the poll cannot do that and when it is read a second time.
final class EmailListMessageSent extends EmailListEvent {
  const EmailListMessageSent({this.conversationId, required this.sentAt});

  /// The thread the message answered, or null for a new message — which has
  /// no thread on screen to join, so nothing is waited for.
  final String? conversationId;

  /// When the send was acknowledged, by this machine's clock.
  final DateTime sentAt;

  @override
  List<Object?> get props => [conversationId, sentAt];
}

/// Re-reads the current folder from the local cache only — no network call.
/// Dispatched when something else (background poll, delta sync) has already
/// written fresh data into the cache, so the list can repaint instantly.
final class EmailListCacheRefreshRequested extends EmailListEvent {
  const EmailListCacheRefreshRequested();
}

final class EmailListMarkReadRequested extends EmailListEvent {
  const EmailListMarkReadRequested({required this.emailId, required this.isRead});
  final String emailId;
  final bool isRead;

  @override
  List<Object?> get props => [emailId, isRead];
}

/// Marks every listed email read/unread in one shot. Used when opening a
/// conversation thread so *all* its unread messages flip, not just the one
/// shown in the reading pane.
final class EmailListMarkThreadReadRequested extends EmailListEvent {
  const EmailListMarkThreadReadRequested({
    required this.emailIds,
    required this.isRead,
  });
  final List<String> emailIds;
  final bool isRead;

  @override
  List<Object?> get props => [emailIds, isRead];
}

final class EmailListToggleConversation extends EmailListEvent {
  const EmailListToggleConversation({required this.conversationId});
  final String conversationId;

  @override
  List<Object?> get props => [conversationId];
}

/// The user deleted [emailId] from the list: removes the row *and* deletes the
/// message. A caller that has already deleted it through the repository (the
/// reading pane) raises [EmailListGhostRemoved] instead — a second delete
/// finds the message in the trash, and there it is a delete out of the trash.
final class EmailListEmailDeleted extends EmailListEvent {
  const EmailListEmailDeleted({required this.emailId});
  final String emailId;

  @override
  List<Object?> get props => [emailId];
}

/// A row the user just tried to open turned out to 404 — its message is
/// already gone server-side (a cross-folder conversation expansion cached a
/// copy of an autosave draft, or a since-deleted message, that its own home
/// folder never told this one about). The cache row is gone by the time this
/// fires (see [EmailRepositoryImpl.getEmail]); this only drops it from the
/// list already on screen, so the ghost doesn't sit there until the next
/// navigation repaints from cache. No network call — there is nothing left to
/// delete.
///
/// Also raised for a message something else has already deleted through the
/// repository — the superseded invitations the reading pane tidies away after
/// an RSVP — for the same reason: the row is the only thing left to remove.
final class EmailListGhostRemoved extends EmailListEvent {
  const EmailListGhostRemoved({required this.emailId});
  final String emailId;

  @override
  List<Object?> get props => [emailId];
}

final class EmailListEmailsBulkDeleted extends EmailListEvent {
  const EmailListEmailsBulkDeleted({required this.emailIds});
  final List<String> emailIds;

  @override
  List<Object?> get props => [emailIds];
}

/// Deletes an entire conversation thread. Only messages physically in the
/// folder currently being viewed are deleted — messages the thread has
/// already been filed into other folders (surfaced here by cross-folder
/// thread augmentation on Graph/Gmail) are left untouched. The whole thread
/// is removed from the current view regardless, since it only appears here on
/// the strength of its in-folder members.
final class EmailListConversationDeleted extends EmailListEvent {
  const EmailListConversationDeleted({required this.conversationId});
  final String conversationId;

  @override
  List<Object?> get props => [conversationId];
}

final class EmailListEmailsMoved extends EmailListEvent {
  const EmailListEmailsMoved({
    required this.emailIds,
    required this.destinationFolderId,
    this.conversationId,
  });
  final List<String> emailIds;
  final String destinationFolderId;
  final String? conversationId;

  @override
  List<Object?> get props => [emailIds, destinationFolderId, conversationId];
}

final class EmailListFolderEmptied extends EmailListEvent {
  const EmailListFolderEmptied({
    required this.folderId,
    this.permanentDelete = false,
    this.folderDisplayName,
  });
  final String folderId;
  final bool permanentDelete;

  /// What to call the folder when reporting a failure. The folder emptied is
  /// routinely not the one on screen — it is chosen from the panel, with any
  /// folder still showing in the list — so the state's own
  /// `currentFolderName` names the wrong one, and a raw id (`Label_12`) names
  /// nothing a reader recognises.
  final String? folderDisplayName;

  @override
  List<Object?> get props => [folderId, permanentDelete, folderDisplayName];
}

final class EmailListJunkReported extends EmailListEvent {
  const EmailListJunkReported({required this.emailIds});
  final List<String> emailIds;

  @override
  List<Object?> get props => [emailIds];
}

/// [EmailListJunkReported] with a report to the provider first: each of
/// [emailIds] is submitted as phishing where the account can (Microsoft), then
/// filed as junk. See `EmailRepository.reportPhishing`.
final class EmailListPhishingReported extends EmailListEvent {
  const EmailListPhishingReported({required this.emailIds});
  final List<String> emailIds;

  @override
  List<Object?> get props => [emailIds];
}

/// The Junk-folder counterpart to [EmailListJunkReported]: reports each of
/// [emailIds] as not junk, moving it back to the inbox.
final class EmailListNotJunkReported extends EmailListEvent {
  const EmailListNotJunkReported({required this.emailIds});
  final List<String> emailIds;

  @override
  List<Object?> get props => [emailIds];
}

final class EmailListCleared extends EmailListEvent {
  const EmailListCleared();
}

final class EmailListSearchModeActivated extends EmailListEvent {
  const EmailListSearchModeActivated();
}

final class EmailListSearchRequested extends EmailListEvent {
  const EmailListSearchRequested({required this.query});
  final String query;

  @override
  List<Object?> get props => [query];
}

final class EmailListSearchCleared extends EmailListEvent {
  const EmailListSearchCleared();
}

/// Replaces the list with just the conversation thread that [emailId] belongs
/// to. Used when opening an email from outside the list (e.g. a task's
/// "View source email" link), where the message may live in a folder other
/// than the one on screen — showing its thread gives the reading pane context
/// the folder listing wouldn't.
final class EmailListThreadFocusRequested extends EmailListEvent {
  const EmailListThreadFocusRequested({required this.emailId});
  final String emailId;

  @override
  List<Object?> get props => [emailId];
}

/// Leaves thread-focus mode and reloads the folder that was on screen.
final class EmailListThreadFocusCleared extends EmailListEvent {
  const EmailListThreadFocusCleared();
}

/// A set of emails defined by a query rather than by a folder — what one of the
/// AI assistant's `search_emails` / `list_emails` calls found, or the emails
/// its `show_emails` picked out. Held as the query (or the ids), not the
/// emails, so it is re-run the way a search is: on show, and on every refresh
/// while it is up.
final class EmailListResultSet extends Equatable {
  const EmailListResultSet({
    required this.title,
    required this.accountId,
    this.query,
    this.ids,
    this.folderId,
    this.top = 50,
    this.unreadOnly = false,
  });

  /// What the banner calls the set (the search query, or what was listed).
  final String title;

  /// The account the AI turn ran against. A folder id means nothing to any
  /// other account, so the set is refused once the active account differs.
  final String? accountId;

  /// The search query; null for a plain listing of [folderId].
  final String? query;

  /// The emails the assistant picked, read back one by one; when set, [query],
  /// [folderId] and [top] play no part.
  final List<String>? ids;

  final String? folderId;
  final int top;

  /// For a listing only: just the unread mail.
  final bool unreadOnly;

  @override
  List<Object?> get props =>
      [title, accountId, query, ids, folderId, top, unreadOnly];
}

/// Replaces the list with [results] under a banner, the way
/// [EmailListThreadFocusRequested] does with a thread — used by the AI
/// assistant's "Show in list" on a search card.
final class EmailListResultsFocusRequested extends EmailListEvent {
  const EmailListResultsFocusRequested({required this.results});
  final EmailListResultSet results;

  @override
  List<Object?> get props => [results];
}

/// Leaves a result set and reloads the folder that was on screen.
final class EmailListResultsFocusCleared extends EmailListEvent {
  const EmailListResultsFocusCleared();
}
