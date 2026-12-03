import 'dart:collection';
import 'dart:typed_data';

import '../../../core/utils/special_folder_kind.dart';
import '../../../domain/entities/email.dart';
import '../../../domain/entities/email_attachment.dart';
import '../../../domain/entities/local_attachment.dart';
import '../../models/email_folder_model.dart';
import '../../models/email_model.dart';

abstract interface class EmailRemoteDatasource {
  /// A page of [folderId]'s listing, newest first, with the cross-folder copies
  /// of each thread on it (Graph, Gmail).
  ///
  /// With [olderThan] the listing is the folder's messages dated at or before
  /// that instant — inclusive, so a page boundary between two messages of the
  /// same second loses neither (the caller drops the repeats) — and [skip]
  /// is an offset *within* that listing. The caller keeps [olderThan] fixed
  /// while it pages: re-deriving it from each page would stall on Gmail, whose
  /// listing dates a thread by its latest message, so a long thread with an
  /// old message re-appears at the head of every "older than" query.
  Future<List<EmailModel>> getEmails({
    String? folderId,
    int top = 25,
    int skip = 0,
    String? filter,
    String orderBy = 'receivedDateTime desc',
    DateTime? olderThan,
  });

  Future<EmailModel> getEmail(String id);

  Future<EmailModel> updateEmailReadStatus({
    required String id,
    required bool isRead,
  });

  Future<List<EmailFolderModel>> getMailFolders();

  Future<List<EmailFolderModel>> getChildFolders(String parentFolderId);

  Future<void> sendEmail({
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  });

  /// [subject] is what the compose window shows; an empty or null value
  /// means "derive it from the original" ("Re: " plus the subject with every
  /// stacked Re:/Fwd: prefix stripped, see `replySubjectFor`).
  Future<void> replyToEmail({
    required String messageId,
    required String comment,
    String? subject,
    bool replyAll = false,
    List<String> toAddresses = const [],
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  });

  /// [subject] as for [replyToEmail]; the fallback is `forwardSubjectFor`.
  Future<void> forwardEmail({
    required String messageId,
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String comment,
    String? subject,
    List<EmailAttachment> excludedAttachments = const [],
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  });

  /// Moves [id] to [destinationFolderId]. Returns the message's new id when
  /// the server assigns one (Graph and IMAP both mint a new id/UID on a
  /// folder move; Gmail's ids are stable across label changes so it may
  /// return the same id), or null if the server response doesn't include it
  /// — callers that need to keep referencing this message afterward (e.g.
  /// the outbox drain engine) must treat a non-null differing id as a rename.
  Future<String?> moveEmail(String id, String destinationFolderId);

  /// Reports [id] as junk (moves it to the junk folder). Same new-id
  /// semantics as [moveEmail].
  Future<String?> reportJunk(String id);

  /// Reports [id] as not junk (moves it back to the inbox). Same new-id
  /// semantics as [moveEmail].
  Future<String?> notJunk(String id);

  /// Deletes [id] — a move to the trash on every provider — and answers the id
  /// it now has there, with [moveEmail]'s semantics: Graph mints a new one,
  /// Gmail keeps it, null when unknown (IMAP).
  Future<String?> deleteEmail(String id);

  /// Empties all emails from [folderId].
  /// If [permanentDelete] is true, messages are irrecoverably deleted;
  /// otherwise they are moved to the trash/deleted-items folder.
  Future<void> emptyFolder(String folderId, {bool permanentDelete = false});

  Future<Uint8List> downloadAttachment(String messageId, String attachmentId);

  /// Returns the raw RFC 822 MIME bytes for [id].
  Future<Uint8List> getRawEmailBytes(String id);

  /// Creates a new child folder under [parentFolderId] with [displayName]
  /// and returns its id. If a folder with that name already exists under
  /// the parent, returns the existing folder's id rather than erroring —
  /// callers (notably account migration, which calls this on every resume)
  /// must be able to treat "already exists" as success.
  Future<String> createFolder({
    required String parentFolderId,
    required String displayName,
  });

  /// Resolves this account's special-use folders (inbox/sent/trash/junk/
  /// archive) to their folder ids. A kind this provider has no distinct
  /// folder for (e.g. Gmail has no separate Archive) is omitted from the map
  /// rather than guessed at.
  Future<Map<SpecialFolderKind, String>> getSpecialFolderIds();

  /// Inserts a complete RFC 822 message ([rawBytes]) into [folderId] without
  /// sending it — used by account migration to copy mail history rather than
  /// replaying it through drafts/send. [receivedAt] and [isRead] are applied
  /// where the provider allows; a provider whose "create message" API takes
  /// structured fields rather than raw MIME (Graph) parses [rawBytes] itself
  /// to recover them, keeping that translation a data-layer concern rather
  /// than something callers need to know about. Returns the new message's id.
  ///
  /// Byte-exactness is a per-provider property, not a guarantee of this
  /// interface: IMAP and Gmail write [rawBytes] unchanged. Graph cannot —
  /// there is no raw-MIME create endpoint — so it is rebuilt from the parsed
  /// fields, and its structured `from` is dropped rather than the whole
  /// insert failing when the signed-in account has no SendAs right over the
  /// original sender (the copy still lands, just attributed to whoever is
  /// signed in).
  Future<String> insertRawMessage({
    required String folderId,
    required Uint8List rawBytes,
    required DateTime receivedAt,
    required bool isRead,
  });

  /// Renames [folderId] to [newDisplayName].
  ///
  /// Returns the folder's id **after** the rename, as [moveFolder] does: an
  /// IMAP mailbox's id is its path, so the rename mints a new one and every
  /// descendant's id changes with it. Graph folders and Gmail labels keep
  /// theirs.
  Future<String> renameFolder({
    required String folderId,
    required String newDisplayName,
  });

  /// Deletes [folderId], and any folders inside it.
  ///
  /// What becomes of the messages is the provider's business and differs: a
  /// Gmail label is a tag, so deleting one leaves every message it was on
  /// where it is, while Graph and IMAP delete a container and take its
  /// contents with it. Callers that tell the user what is about to happen
  /// have to say which.
  Future<void> deleteFolder({required String folderId});

  /// Reparents [folderId] under [newParentFolderId] — or to the top level of
  /// the mailbox when that is the empty string, the same root sentinel
  /// [createFolder] takes. Any sub-folders of [folderId] move with it.
  ///
  /// Returns the folder's id **after** the move — which is not always the one that went in: an id
  /// that encodes a path (IMAP mailbox, Gmail virtual folder) changes with the
  /// path. Graph and real Gmail labels keep theirs.
  Future<String> moveFolder({
    required String folderId,
    required String newParentFolderId,
  });

  /// Searches [folderId] (and its immediate children where supported) for
  /// emails matching [query]. Free text matches message bodies as well as
  /// headers; `from:`, `to:`, `subject:`, `body:`, `has:attachment` and
  /// quoted phrases are translated per provider (see `mail_search_query.dart`).
  /// Results are NOT cached.
  Future<List<EmailModel>> searchEmails({
    String? folderId,
    required String query,
    int top = 50,
  });

  /// Returns every message belonging to [conversationId], across all folders
  /// where the provider supports it. Results are NOT cached.
  ///
  /// [folderId] is only a hint for providers whose thread lookup is inherently
  /// folder-scoped (IMAP, which has no thread API and matches on the
  /// normalized subject). Graph and Gmail have real conversation/thread
  /// endpoints and search the whole mailbox regardless.
  Future<List<EmailModel>> getConversationMessages(
    String conversationId, {
    String? folderId,
  });

  /// Creates a server-side draft and returns its server-assigned draft ID.
  Future<String> createServerDraft({
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  });

  /// Updates an existing draft. Returns the (possibly new) draft ID.
  Future<String> updateServerDraft({
    required String draftId,
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  });

  /// Permanently deletes a server draft by [draftId].
  Future<void> deleteServerDraft({required String draftId});
}

/// A folder page that says how many items the server *listed* — messages on
/// Graph and IMAP, threads on Gmail — as distinct from how many rows it parsed
/// to (the cross-folder expansion adds rows; a thread whose every message is in
/// Trash parses to none).
///
/// Only the listed count can say a page was short, i.e. that the folder ends
/// inside it. Guessing that from the rows got it wrong in the dangerous
/// direction: a short-looking page is taken as the bottom of the folder, and
/// every cached row older than it is dropped.
class ListedPage extends ListBase<EmailModel> {
  ListedPage(this._rows, {required this.listedCount});

  final List<EmailModel> _rows;
  final int listedCount;

  @override
  int get length => _rows.length;

  @override
  set length(int value) => _rows.length = value;

  @override
  EmailModel operator [](int index) => _rows[index];

  @override
  void operator []=(int index, EmailModel value) => _rows[index] = value;

  @override
  void add(EmailModel element) => _rows.add(element);
}

/// The server's listed count for [page], when the datasource reported one.
int? listedCountOf(List<Object?> page) =>
    page is ListedPage ? page.listedCount : null;
