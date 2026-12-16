import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:intl/intl.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/domain/repositories/chat_repository.dart';
import 'package:nightmail/domain/usecases/forward_chat_message.dart';

/// A forward is the words under a "Forwarded from" line, then each picture
/// and file re-sent on its own; nobody is tagged again.
void main() {
  final at = DateTime(2026, 12, 7, 10, 42);
  ChatMessage msg(String html, {List<ChatFile> files = const [],
          List<String> attachmentNames = const []}) =>
      ChatMessage(
        id: 'm1',
        createdAt: at,
        senderName: 'Ann Lee',
        bodyHtml: html,
        files: files,
        attachmentNames: attachmentNames,
      );
  const target = ChatConversation(id: 't', kind: ChatKind.group, title: 'Ops');

  group('plan', () {
    test('keeps emoji and link addresses as words', () {
      final plan = ChatForwardPlan.of(msg(
          '<p>Hi <emoji alt="😀"></emoji> see '
          '<a href="https://x.test/a">the doc</a> and '
          '<a href="https://x.test/b">https://x.test/b</a> '
          '<img data-emoji="1" src="https://e/x.png" alt=":party:"></p>'));
      expect(plan.text, 'Hi 😀 see the doc (https://x.test/a) and '
          'https://x.test/b :party:');
      expect(plan.attachments, isEmpty);
    });

    test('pictures and files go after; videos and cards stay behind', () {
      final plan = ChatForwardPlan.of(msg(
        'look<br><img src="https://files/t.png" alt="shot.png" '
        'data-full-src="https://files/full.png">'
        '<img src="https://g/x.gif" alt="GIF">'
        '<video src="v" title="clip.mp4"></video>',
        files: const [ChatFile(name: 'a.pdf', src: 'f1')],
        attachmentNames: const ['Card'],
      ));
      expect(plan.text, 'look');
      expect(plan.attachments, ['shot.png', 'picture 2', 'a.pdf']);
      expect(plan.left, ['clip.mp4', 'Card']);
    });

    test('a table goes a row a line, its cells between bars', () {
      final plan = ChatForwardPlan.of(msg(
          '<div>Please finish today. '
          '<a href="https://phish.test/dash">phish.test/dash</a></div>'
          '<div><table><tr><th><div>Technology</div></th>'
          '<th><div>Ailene<br>Dela Pena</div></th>'
          '<th><a href="mailto:a@x.test">a@x.test</a></th><th>No</th></tr>'
          '<tr><td>Technology</td><td>Alex &amp; Co</td>'
          '<td>alex@x.test</td><td>No</td></tr></table></div>'));
      expect(
          plan.text,
          'Please finish today. https://phish.test/dash\n\n'
          'Technology | Ailene Dela Pena | a@x.test | No\n'
          'Technology | Alex & Co | alex@x.test | No');
    });

    test('nothing to carry is empty', () {
      expect(ChatForwardPlan.of(msg('<p> </p>')).isEmpty, isTrue);
    });
  });

  test('the text says who and when, under the note', () {
    final f = DateFormat('d MMM y, HH:mm');
    expect(
        ForwardChatMessage.forwardText(msg(''), 'hello',
            note: ' FYI ', format: f),
        'FYI\n\nForwarded from Ann Lee, 7 Dec 2026, 10:42:\nhello');
    expect(ForwardChatMessage.forwardText(msg(''), '', format: f),
        'Forwarded from Ann Lee, 7 Dec 2026, 10:42:');
  });

  test('reads a picture header', () {
    final png = Uint8List(24)
      ..setAll(0, [0x89, 0x50, 0x4E, 0x47])
      ..buffer.asByteData().setUint32(16, 640)
      ..buffer.asByteData().setUint32(20, 480);
    expect(ForwardChatMessage.sniffPicture(png),
        (mimeType: 'image/png', width: 640, height: 480));
    final jpeg = Uint8List.fromList([
      0xFF, 0xD8, //
      0xFF, 0xE0, 0x00, 0x04, 0x00, 0x00, // APP0, 2 bytes of payload
      0xFF, 0xC0, 0x00, 0x11, 0x08, 0x01, 0xE0, 0x02, 0x80, 0, 0, 0,
    ]);
    expect(ForwardChatMessage.sniffPicture(jpeg),
        (mimeType: 'image/jpeg', width: 640, height: 480));
    expect(ForwardChatMessage.sniffPicture(Uint8List.fromList([1, 2, 3])),
        isNull);
  });

  group('sending', () {
    final png = Uint8List(24)..setAll(0, [0x89, 0x50, 0x4E, 0x47]);

    test('text first, then each file; what cannot go is named', () async {
      final repo = _Repo()
        ..images = {'https://p/1.png': png}
        ..files = {'f1': Uint8List.fromList([1, 2])}
        ..anyFile = false;
      final r = await ForwardChatMessage(repo)(ForwardChatMessageParams(
        accountId: 'acct',
        target: target,
        message: msg('hi <img src="https://p/1.png" alt="a.png">'
            '<img src="https://p/missing.png" alt="b.png">',
            files: const [ChatFile(name: 'doc.pdf', src: 'f1')]),
      ));
      final done = r.getOrElse((f) => fail('$f'));
      expect(repo.sent.map((s) => s.$1).first,
          startsWith('Forwarded from Ann Lee'));
      expect(repo.sent.first.$1, endsWith(':\nhi'));
      expect(repo.sent.every((s) => s.$3.isEmpty), isTrue,
          reason: 'nobody is tagged again');
      expect(repo.sent.skip(1).map((s) => s.$2?.name), ['a.png']);
      expect(repo.sent[1].$2!.mimeType, 'image/png');
      expect(done.sent, hasLength(2));
      expect(done.notSent, ['b.png', 'doc.pdf']);
    });

    test('nothing to carry sends nothing', () async {
      final repo = _Repo();
      final r = await ForwardChatMessage(repo)(ForwardChatMessageParams(
          accountId: 'acct',
          target: target,
          message: msg('<video src="v" title="clip.mp4"></video>')));
      expect(r.isLeft(), isTrue);
      expect(repo.sent, isEmpty);
    });

    test('an unnamed picture gets its extension', () async {
      final repo = _Repo()..images = {'https://p/1.png': png};
      await ForwardChatMessage(repo)(ForwardChatMessageParams(
          accountId: 'acct',
          target: target,
          message: msg('<img src="https://p/1.png" alt="image">')));
      expect(repo.sent.last.$2!.name, 'picture 1.png');
    });

    test('a refused text sends nothing more', () async {
      final repo = _Repo()
        ..images = {'https://p/1.png': png}
        ..refuse = true;
      final r = await ForwardChatMessage(repo)(ForwardChatMessageParams(
          accountId: 'acct',
          target: target,
          message: msg('hi <img src="https://p/1.png">')));
      expect(r.isLeft(), isTrue);
      expect(repo.sent, hasLength(1));
    });
  });
}

class _Repo implements ChatRepository {
  Map<String, Uint8List> images = {};
  Map<String, Uint8List> files = {};
  bool anyFile = true;
  bool refuse = false;
  final sent = <(String, ChatOutgoingFile?, List<ChatMember>)>[];

  @override
  Future<Either<Failure, ChatMessage>> sendMessage(
    String accountId,
    ChatConversation conversation,
    String text, {
    ChatMessage? replyTo,
    ChatOutgoingFile? file,
    List<ChatMember> mentions = const [],
  }) async {
    sent.add((text, file, mentions));
    if (refuse) return const Left(ServerFailure(message: 'no'));
    return Right(ChatMessage(
        id: 's${sent.length}',
        createdAt: DateTime(2026),
        senderName: 'Me',
        bodyHtml: text));
  }

  @override
  bool canSendImage(String accountId, ChatConversation conversation) => true;

  @override
  bool canSendAnyFile(String accountId, ChatConversation conversation) =>
      anyFile;

  @override
  Future<Uint8List?> image(String accountId, String src) async => images[src];

  @override
  Future<Either<Failure, Uint8List>> file(String accountId, String src) async =>
      files[src] == null
          ? const Left(ServerFailure(message: 'gone'))
          : Right(files[src]!);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
