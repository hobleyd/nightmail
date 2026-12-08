import 'package:equatable/equatable.dart';
import 'package:fpdart/fpdart.dart';

import '../../core/error/failures.dart';
import '../../core/usecases/usecase.dart';
import '../entities/chat.dart';
import '../repositories/chat_repository.dart';

/// Who an email shared to chat goes to: a chat or channel the system lists,
/// or a person, whose one-on-one is found or started on send.
sealed class ChatShareRecipient extends Equatable {
  const ChatShareRecipient();

  /// Tells two picks apart: a conversation's key, a person's address.
  String get key;

  /// What the dialog's chip and its result name.
  String get label;
}

final class ChatShareConversation extends ChatShareRecipient {
  const ChatShareConversation(this.conversation);

  final ChatConversation conversation;

  @override
  String get key => 'chat:${conversation.key}';

  @override
  String get label {
    final title = conversation.title.trim().isEmpty
        ? 'Untitled chat'
        : conversation.title.trim();
    return conversation.isChannel && conversation.teamName != null
        ? '${conversation.teamName} › $title'
        : title;
  }

  @override
  List<Object?> get props => [conversation.key];
}

final class ChatSharePerson extends ChatShareRecipient {
  const ChatSharePerson({required this.email, this.name = ''});

  /// Lower-cased.
  final String email;
  final String name;

  @override
  String get key => 'person:$email';

  @override
  String get label => name.trim().isNotEmpty ? name.trim() : email;

  @override
  List<Object?> get props => [email];
}

class ShareToChatParams extends Equatable {
  const ShareToChatParams({
    required this.accountId,
    required this.text,
    required this.recipients,
  });

  /// The chat system: an account id or `slack:{team}`.
  final String accountId;
  final String text;
  final List<ChatShareRecipient> recipients;

  @override
  List<Object?> get props => [accountId, text, recipients];
}

/// Who it went to and who it did not, with why.
class ChatShareResult extends Equatable {
  const ChatShareResult({required this.sent, required this.failed});

  final List<ChatShareRecipient> sent;
  final Map<ChatShareRecipient, Failure> failed;

  @override
  List<Object?> get props => [sent, failed];
}

/// Sends the text of an email (the reading pane's "Share to chat") as one
/// message to each recipient, one after another — the same message to
/// each, never a new group chat. A person is written to in their existing
/// one-on-one, or one is started ([ChatRepository.startOneOnOne]), the way
/// the Chat pane does for someone with no chat yet.
///
/// One recipient's refusal does not stop the rest: the result names who it
/// went to and who it did not, so the dialog can keep only the failures
/// picked for another try.
class ShareToChat implements UseCase<ChatShareResult, ShareToChatParams> {
  const ShareToChat(this._repository);

  final ChatRepository _repository;

  @override
  Future<Either<Failure, ChatShareResult>> call(
      ShareToChatParams params) async {
    final text = params.text.trim();
    if (text.isEmpty) {
      return const Left(
          UnsupportedFailure(message: 'There is nothing to send.'));
    }
    if (params.recipients.isEmpty) {
      return const Left(
          UnsupportedFailure(message: 'Choose who to send it to.'));
    }
    final account = params.accountId;
    final sent = <ChatShareRecipient>[];
    final failed = <ChatShareRecipient, Failure>{};
    for (final r in params.recipients) {
      final Either<Failure, Object> result = switch (r) {
        ChatShareConversation(:final conversation) =>
          await _repository.sendMessage(account, conversation, text),
        ChatSharePerson() => await _toPerson(account, r, text),
      };
      result.match((f) => failed[r] = f, (_) => sent.add(r));
    }
    return Right(ChatShareResult(sent: sent, failed: failed));
  }

  Future<Either<Failure, Object>> _toPerson(
      String account, ChatSharePerson p, String text) async {
    final found = await _repository.findOneOnOne(account, p.email, name: p.name);
    switch (found) {
      case Left(value: final f):
        return Left(f);
      case Right(value: final chat?):
        return _repository.sendMessage(account, chat, text);
      case Right(value: null):
        return _repository.startOneOnOne(account, p.email, p.name, text);
    }
  }
}
