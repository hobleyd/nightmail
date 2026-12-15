import 'dart:typed_data';

import '../../../domain/entities/chat_video.dart';
import '../../../domain/entities/chat.dart';

/// One provider's chat: Graph (Microsoft 365 and NightMail Server,
/// `GraphChatDatasource`) or Google Chat (`GoogleChatDatasource`).
///
/// Always the signed-in user's own chats. Built fresh per call by
/// `AccountManager.chatDatasourceForAccount`, so it holds nothing an account
/// switch could leave pointing at the wrong mailbox.
abstract interface class ChatRemoteDatasource {
  /// Whether [search] asks the server. False means the provider has no
  /// message search the user can call, and the repository scans recent
  /// history instead.
  bool get searchesOnServer;

  /// Whether [findOneOnOne] asks the server. False means the repository finds
  /// the one-on-one by scanning [listChats].
  bool get findsOneOnOneDirectly;

  /// Chats (and, on Google, spaces), in any order.
  Future<List<ChatConversation>> listChats();

  /// The most recent chats (one page, no members), only for their
  /// [ChatConversation.unread] — the cheap listing the unread dot polls.
  /// Empty where the provider has no read state NightMail can see.
  Future<List<ChatConversation>> listRecentChats();

  /// Tells the server the user has read [chat] up to its newest message.
  /// Chats only; a no-op where the provider has no read state.
  Future<void> markRead(ChatConversation chat);

  /// The signed-in user's id as a [ChatMessage.senderUserId] carries it, or
  /// null when it cannot be told. Google names it per space, so it asks
  /// [conversation]'s members.
  Future<String?> ownUserId(ChatConversation? conversation);

  /// Teams channels; empty where the provider has none.
  Future<List<ChatConversation>> listChannels();

  /// [channel] with its newest activity filled in.
  Future<ChatConversation> channelActivity(ChatConversation channel);

  /// The one-on-one with [email], or null when there is none. Only when
  /// [findsOneOnOneDirectly].
  Future<ChatConversation?> findOneOnOne(String email);

  /// Newest first. [cursor] is a previous page's [ChatMessagePage.nextLink],
  /// opaque to everyone but the datasource that issued it.
  Future<ChatMessagePage> messages(
    ChatConversation conversation, {
    String? cursor,
  });

  /// What changed in [conversation] since [since] — a previous
  /// [ChatMessageDelta.watermark] — or null where it cannot be asked that
  /// way (a Teams channel, a NightMail Server, a threaded Google space, more
  /// than a few pages of changes): the caller reads [messages] instead.
  Future<ChatMessageDelta?> messagesSince(
    ChatConversation conversation,
    DateTime since,
  );

  /// Whether a message in [conversation] can be answered in a thread of its
  /// own: every [ChatConversation.hasThreads] one, and on Slack a DM or
  /// group DM too, which thread exactly as channels do. A Teams chat has no
  /// threads (Graph documents no quoted reply either), nor does a Google DM
  /// (`messageReplyOption` is for named spaces only).
  bool canThread(ChatConversation conversation);

  /// [post]'s replies, oldest first.
  Future<List<ChatMessage>> replies(
    ChatConversation conversation,
    ChatMessage post,
  );

  /// Sends [text], as a reply in [replyTo]'s thread when given, with
  /// [file] under it when given ([text] may then be empty). Each of
  /// [mentions] still written in [text] as `@displayName` goes as the
  /// provider's tag for that person (`splitMentions`); with none found the
  /// message is sent exactly as before.
  Future<ChatMessage> send(
    ChatConversation conversation,
    String text, {
    ChatMessage? replyTo,
    ChatOutgoingFile? file,
    List<ChatMember> mentions = const [],
  });

  /// The people who can be tagged with `@` in [conversation], each with the
  /// [ChatMember.userId] the provider's mention names them by — the
  /// conversation's members where the access NightMail holds can list them,
  /// else none (the caller adds whoever has written in it). May include the
  /// user, whom the caller leaves out.
  Future<List<ChatMember>> mentionable(ChatConversation conversation);

  /// Whether [send] takes an image in [conversation]: not on a NightMail
  /// Server, whose chat API has no hosted contents.
  bool canSendImage(ChatConversation conversation);

  /// Whether [send] takes a file that is not a picture
  /// ([ChatOutgoingFile.isPicture]) in [conversation]: Slack and Google
  /// upload anything; Teams' hosted contents are pictures only.
  bool canSendAnyFile(ChatConversation conversation);

  /// Whether the user's own messages in [conversation] can be edited with the
  /// access this datasource holds — false for a Microsoft 365 channel, whose
  /// edits need `ChannelMessage.ReadWrite` (admin consent) on top of the
  /// read-and-send pair NightMail asks for.
  bool canEdit(ChatConversation conversation);

  /// Replaces [message]'s text with [text] — one of the user's own, with an
  /// [ChatMessage.editableText] — and returns it as edited: [message] with
  /// the new body, so reactions and replies the server does not echo stay.
  Future<ChatMessage> edit(
    ChatConversation conversation,
    ChatMessage message,
    String text,
  );

  /// Whether the user's own messages in [conversation] can be deleted with
  /// the access this datasource holds — as [canEdit]: a Microsoft 365
  /// channel's `softDelete` wants `ChannelMessage.ReadWrite` too.
  bool canDelete(ChatConversation conversation);

  /// Deletes [message], one of the user's own. Everyone in [conversation]
  /// then sees "Deleted message" (or nothing, where the provider drops it).
  Future<void> delete(ChatConversation conversation, ChatMessage message);

  /// Whether [conversation] can be renamed with the access this datasource
  /// holds: a group chat or a channel, never a one-on-one, and not where the
  /// provider wants more than NightMail asks for (a Microsoft 365 channel, a
  /// Google space).
  bool canRename(ChatConversation conversation);

  /// Renames [conversation] to [title] and returns it under its new
  /// [ChatConversation.title], as the list shows it.
  Future<ChatConversation> rename(ChatConversation conversation, String title);

  /// Whether [conversation] is one whose people can be added and removed:
  /// a group chat or a channel on Teams or a NightMail Server, a Google
  /// space or group chat, a Slack channel — never a one-on-one, a meeting
  /// chat or a Slack group DM. By kind alone: a permission still to be
  /// granted is `ChatRepository.memberConsent`'s to say.
  bool canManageMembers(ChatConversation conversation);

  /// [conversation]'s members, for the members dialog, and whether a change
  /// is team-wide. Only when [canManageMembers].
  Future<ChatRoster> members(ChatConversation conversation);

  /// Whether someone added to [conversation] can be given its earlier
  /// messages or not — a Microsoft 365 group chat
  /// (`visibleHistoryStartDateTime`). Everywhere else they see what the
  /// provider decides: all of it on a NightMail Server (Talk), Slack and
  /// Google.
  bool canChooseMemberHistory(ChatConversation conversation);

  /// Adds whoever receives mail at [email] to [conversation] and returns
  /// their membership; with [shareHistory] they see the messages from before
  /// they joined (only where [canChooseMemberHistory]). Only when
  /// [canManageMembers].
  Future<ChatMembership> addMember(
    ChatConversation conversation,
    String email, {
    bool shareHistory = false,
  });

  /// Takes [membership] out of [conversation]. Only when
  /// [canManageMembers].
  Future<void> removeMember(
    ChatConversation conversation,
    ChatMembership membership,
  );

  /// Takes the user — [you], the roster's own membership — out of
  /// [conversation]. A standard channel's members are its team's, so that
  /// leaves the team. Only when [canManageMembers]; the server refuses what
  /// it will not allow (the last owner, Slack's general channel).
  Future<void> leave(ChatConversation conversation, ChatMembership you);

  /// Whether anyone's messages in [conversation] can take a reaction from
  /// the user with the access this datasource holds.
  bool canReact(ChatConversation conversation);

  /// Adds the user's [emoji] reaction to [message] — a character, or a
  /// Slack workspace's own `:name:`. True when that added one; false when
  /// the server says the user had already given it, so the caller does not
  /// count it twice.
  Future<bool> react(
    ChatConversation conversation,
    ChatMessage message,
    String emoji,
  );

  /// Takes the user's own [emoji] reaction off [message]. True when one was
  /// removed; false when the server had none of the user's to remove.
  Future<bool> unreact(
    ChatConversation conversation,
    ChatMessage message,
    String emoji,
  );

  /// Who gave the [emoji] reaction on [message], as
  /// [ChatMessage.senderUserId] names people — for a provider whose
  /// listing says only how many (Google). Null when the reaction already
  /// carries them (`ChatReaction.userIds`).
  Future<List<String>?> reactors(
    ChatConversation conversation,
    ChatMessage message,
    String emoji,
  );

  /// Creates (or returns the existing) one-on-one with [email].
  Future<ChatConversation> createOneOnOne({
    required String ownEmail,
    required String email,
    required String displayName,
  });

  /// Which of [emails] (lower-cased) the provider's own directory knows, or
  /// null where the account's organisation decides instead
  /// ([ChatRepository.colleagues]) — Slack, whose workspace has no tie to the
  /// mail account's domains, answers with `users.lookupByEmail`.
  Future<Set<String>?> directoryMembers(List<String> emails);

  /// Only when [searchesOnServer].
  Future<List<ChatSearchHit>> search(String query);

  /// The bytes of an `<img src>` in a message body this datasource built or
  /// the server sent, or null when there is nothing to show. An image on the
  /// account's own server goes with its token; anywhere else only over https
  /// and with no credentials.
  Future<Uint8List?> image(String src);

  /// A `<video src>` this datasource wrote into a message body, for the
  /// in-app player: downloaded into [dir] with the account's credentials, or
  /// a pre-authenticated stream. Null when [src] is not one of its own — the
  /// player then offers the provider's page. Throws [ServerException],
  /// [NetworkException] or [AuthException] when it cannot be fetched.
  Future<ChatVideo?> video(
    String src, {
    required String dir,
    ChatVideoProgress? onProgress,
    Future<void>? cancelled,
  });

  /// The bytes of a [ChatFile.src] this datasource wrote, fetched with the
  /// account's credentials, or null when [src] is not one of its own. Throws
  /// [ServerException], [NetworkException] or [AuthException] when it
  /// cannot be fetched.
  Future<Uint8List?> file(String src);

  /// The photo of the user a [ChatMessage.senderUserId] names, or null when
  /// they have none (or are outside the directory). Best effort: never throws.
  Future<Uint8List?> photo(String userId);

  /// How a person can be called through this provider.
  ChatCalling get calling;

  /// The link that hands a call with [person] — someone in [conversation],
  /// named by their [ChatMember.userId] — to the provider's own app or web
  /// page: a voice call, or with [video] a video call, where [calling] tells
  /// them apart. Returned as text, not a `Uri`, so a link the server minted
  /// keeps its escapes. May ring [person] (a NightMail Server) or message
  /// them the link (Google) before it returns, so only ever asked when the
  /// user has chosen to call.
  Future<String> callLink(
    ChatConversation conversation,
    ChatMember person, {
    required bool video,
  });
}
