import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/domain/repositories/chat_repository.dart';
import 'package:nightmail/domain/usecases/share_to_chat.dart';

/// "Share to chat" sends the same text to each recipient in turn: a chat as
/// it is, a person in their one-on-one, started when there is none.
void main() {
  const ops = ChatConversation(id: 'c1', kind: ChatKind.group, title: 'Ops');
  const annChat =
      ChatConversation(id: 'c2', kind: ChatKind.oneOnOne, title: 'Ann');

  test('a chat, a person with a one-on-one and one without', () async {
    final repo = _Repo()..oneOnOnes['ann@x.test'] = annChat;
    final r = await ShareToChat(repo)(const ShareToChatParams(
      accountId: 'a',
      text: '  Hello there\n\nThanks  ',
      recipients: [
        ChatShareConversation(ops),
        ChatSharePerson(email: 'ann@x.test', name: 'Ann'),
        ChatSharePerson(email: 'bob@x.test', name: 'Bob'),
      ],
    ));
    final done = r.getOrElse((f) => fail(f.message));
    expect(done.sent.map((s) => s.label), ['Ops', 'Ann', 'Bob']);
    expect(done.failed, isEmpty);
    expect(repo.sent, [
      ('c1', 'Hello there\n\nThanks'),
      ('c2', 'Hello there\n\nThanks'),
    ]);
    expect(repo.started, [('bob@x.test', 'Bob', 'Hello there\n\nThanks')]);
  });

  test('one refusal does not stop the rest', () async {
    final repo = _Repo()..refuse = {'c1'};
    final r = await ShareToChat(repo)(const ShareToChatParams(
      accountId: 'a',
      text: 'Hi',
      recipients: [
        ChatShareConversation(ops),
        ChatSharePerson(email: 'bob@x.test'),
      ],
    ));
    final done = r.getOrElse((f) => fail(f.message));
    expect(done.sent.map((s) => s.label), ['bob@x.test']);
    expect(done.failed.keys.single, const ChatShareConversation(ops));
    expect(done.failed.values.single.message, 'no');
  });

  test('a person lookup that fails is that person\'s failure', () async {
    final repo = _Repo()..lookupFails = true;
    final r = await ShareToChat(repo)(const ShareToChatParams(
      accountId: 'a',
      text: 'Hi',
      recipients: [ChatSharePerson(email: 'bob@x.test')],
    ));
    final done = r.getOrElse((f) => fail(f.message));
    expect(done.sent, isEmpty);
    expect(done.failed.values.single, isA<NetworkFailure>());
    expect(repo.started, isEmpty);
  });

  test('blank text or nobody picked is refused before anything goes',
      () async {
    final repo = _Repo();
    expect((await ShareToChat(repo)(const ShareToChatParams(
            accountId: 'a',
            text: ' \n ',
            recipients: [ChatShareConversation(ops)])))
        .isLeft(), isTrue);
    expect((await ShareToChat(repo)(const ShareToChatParams(
            accountId: 'a', text: 'Hi', recipients: [])))
        .isLeft(), isTrue);
    expect(repo.sent, isEmpty);
  });
}

class _Repo implements ChatRepository {
  final oneOnOnes = <String, ChatConversation>{};
  Set<String> refuse = {};
  bool lookupFails = false;
  final sent = <(String, String)>[];
  final started = <(String, String, String)>[];

  ChatMessage _msg(String text) => ChatMessage(
      id: 'm', createdAt: DateTime(2026), senderName: 'Me', bodyHtml: text);

  @override
  Future<Either<Failure, ChatMessage>> sendMessage(
    String accountId,
    ChatConversation conversation,
    String text, {
    ChatMessage? replyTo,
    ChatOutgoingFile? file,
    List<ChatMember> mentions = const [],
  }) async {
    if (refuse.contains(conversation.id)) {
      return const Left(ServerFailure(message: 'no'));
    }
    sent.add((conversation.id, text));
    return Right(_msg(text));
  }

  @override
  Future<Either<Failure, ChatConversation?>> findOneOnOne(
    String accountId,
    String email, {
    String name = '',
  }) async =>
      lookupFails
          ? const Left(NetworkFailure(message: 'offline'))
          : Right(oneOnOnes[email]);

  @override
  Future<Either<Failure, (ChatConversation, ChatMessage)>> startOneOnOne(
    String accountId,
    String email,
    String displayName,
    String text,
  ) async {
    started.add((email, displayName, text));
    return Right((
      ChatConversation(id: 'new', kind: ChatKind.oneOnOne, title: displayName),
      _msg(text),
    ));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
