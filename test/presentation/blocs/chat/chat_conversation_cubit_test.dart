import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/domain/repositories/chat_repository.dart';
import 'package:nightmail/presentation/blocs/chat/chat_conversation_cubit.dart';

/// Opening a conversation paints what the cache held, then joins the
/// server's newest page onto it; polls after that ask only what changed.
void main() {
  final t0 = DateTime.utc(2026, 11, 25, 9);

  ChatMessage msg(String id, int minute, {String body = 'x'}) => ChatMessage(
        id: id,
        createdAt: t0.add(Duration(minutes: minute)),
        senderName: 'Ann',
        senderUserId: 'UANN',
        bodyHtml: body,
      );

  const chat = ChatConversation(id: 'c1', kind: ChatKind.oneOnOne, title: 'Ann');

  late _Repo repo;
  late ChatConversationCubit cubit;

  setUp(() {
    repo = _Repo();
    cubit = ChatConversationCubit(repository: repo, isForeground: () => false);
  });

  tearDown(() => cubit.close());

  List<String> ids() => cubit.state.messages.map((m) => m.id).toList();

  group('a refused request', () {
    test('keeps the provider\'s reason for a 403', () {
      expect(
        ChatConversationCubit.messageOf(const ServerFailure(
          message: 'Google Chat API has not been used in project 1.',
          statusCode: 403,
        )),
        'Chat is not enabled for this account: '
        'Google Chat API has not been used in project 1.',
      );
    });

    test('falls back to the bare sentence when there is no reason', () {
      expect(
        ChatConversationCubit.messageOf(const ServerFailure(
          message: 'Server error (403)',
          statusCode: 403,
        )),
        'Chat is not enabled for this account.',
      );
    });
  });

  group('opening', () {
    test('paints the cache before the server answers', () async {
      repo.cached = [msg('b', 2), msg('a', 1)];
      final page = repo.held = Completer();
      final opening = cubit.open('acct', chat);
      await pumpEventQueue();
      expect(ids(), ['b', 'a']);
      expect(cubit.state.loading, isFalse);
      page.complete(ChatMessagePage(
          messages: [msg('c', 3), msg('b', 2)], nextLink: 'more'));
      await opening;
      expect(ids(), ['c', 'b', 'a'], reason: 'joined where they meet');
      expect(repo.saved.map((m) => m.id), ['c', 'b', 'a']);
    });

    test('a page that does not reach the cache stands alone', () async {
      repo.cached = [msg('a', 1)];
      repo.page = ChatMessagePage(
          messages: [msg('z', 90), msg('y', 80)], nextLink: 'more');
      await cubit.open('acct', chat);
      expect(ids(), ['z', 'y'], reason: 'a gap must not look like nothing');
    });

    test('a page that is the whole history drops what was deleted', () {
      final page = ChatMessagePage(messages: [msg('b', 2)]);
      expect(ChatConversationCubit.joinCached(page, [msg('b', 2), msg('a', 1)])
          .map((m) => m.id), ['b']);
    });

    test('reading further back refreshes what the cache supplied', () async {
      repo.cached = [msg('b', 2), msg('a', 1, body: ':x:')];
      repo.page = ChatMessagePage(
          messages: [msg('c', 3), msg('b', 2)], nextLink: 'more');
      await cubit.open('acct', chat);
      expect(cubit.state.messages.last.bodyHtml, ':x:');
      repo.page = ChatMessagePage(messages: [msg('a', 1, body: 'now an emoji')]);
      await cubit.loadOlder();
      expect(ids(), ['c', 'b', 'a']);
      expect(cubit.state.messages.last.bodyHtml, 'now an emoji');
      expect(repo.saved.last.bodyHtml, 'now an emoji');
    });

    test('offline, the cache stands', () async {
      repo.cached = [msg('a', 1)];
      repo.pageFailure = const NetworkFailure(message: 'offline');
      await cubit.open('acct', chat);
      expect(ids(), ['a']);
      expect(cubit.state.error, contains('Offline'));
      expect(cubit.state.unavailable, isFalse);
    });
  });

  group('polling', () {
    test('asks for changes since the newest message the server sent',
        () async {
      repo.page = ChatMessagePage(messages: [msg('b', 2), msg('a', 1)]);
      await cubit.open('acct', chat);
      repo.delta = ChatMessageDelta(
          messages: [msg('c', 3)], watermark: t0.add(const Duration(minutes: 3)));
      await cubit.pollNow();
      expect(repo.since.single, t0.add(const Duration(minutes: 2, seconds: -1)));
      expect(ids(), ['c', 'b', 'a']);
      expect(repo.pagesRead, 1, reason: 'no full page for a delta');

      repo.delta = const ChatMessageDelta(messages: []);
      await cubit.pollNow();
      expect(repo.since.last, t0.add(const Duration(minutes: 3, seconds: -1)),
          reason: 'the server\'s watermark, not the device clock');
    });

    test('an edit replaces the message it edits', () async {
      repo.page = ChatMessagePage(messages: [msg('b', 2), msg('a', 1)]);
      await cubit.open('acct', chat);
      repo.delta = ChatMessageDelta(
          messages: [msg('a', 1, body: 'edited')], complete: true);
      await cubit.pollNow();
      expect(ids(), ['b', 'a']);
      expect(cubit.state.messages.last.bodyHtml, 'edited');
      expect(repo.saved.last.bodyHtml, 'edited');
    });

    test('a change to a message older than any shown is left for later',
        () async {
      repo.page =
          ChatMessagePage(messages: [msg('b', 2), msg('a', 1)], nextLink: 'more');
      await cubit.open('acct', chat);
      repo.delta = ChatMessageDelta(
          messages: [msg('c', 3), msg('old', -9000, body: 'reacted to')],
          complete: true);
      await cubit.pollNow();
      expect(ids(), ['c', 'b', 'a'],
          reason: 'an orphan below the history would hide the gap above it');
    });

    test('new-messages-only deltas still read a full page now and then',
        () async {
      repo.page = ChatMessagePage(messages: [msg('a', 1)]);
      await cubit.open('acct', chat);
      repo.delta = const ChatMessageDelta(messages: []);
      for (var i = 0; i < ChatConversationCubit.fullPageEvery; i++) {
        await cubit.pollNow();
      }
      expect(repo.pagesRead, 2);
      expect(repo.since, hasLength(ChatConversationCubit.fullPageEvery - 1));
    });

    test('complete deltas never need a full page', () async {
      repo.page = ChatMessagePage(messages: [msg('a', 1)]);
      await cubit.open('acct', chat);
      repo.delta = const ChatMessageDelta(messages: [], complete: true);
      for (var i = 0; i < ChatConversationCubit.fullPageEvery * 2; i++) {
        await cubit.pollNow();
      }
      expect(repo.pagesRead, 1);
    });

    test('where no delta can be asked, each poll reads the page', () async {
      repo.page = ChatMessagePage(messages: [msg('a', 1)]);
      await cubit.open('acct', chat);
      repo.delta = null;
      repo.page = ChatMessagePage(messages: [msg('b', 2), msg('a', 1)]);
      await cubit.pollNow();
      expect(repo.pagesRead, 2);
      expect(ids(), ['b', 'a']);
    });
  });

  group('marking read', () {
    test('a message that came in while away is marked once the user is back',
        () async {
      var foreground = true;
      final c = ChatConversationCubit(
          repository: repo, isForeground: () => foreground);
      addTearDown(c.close);
      repo.page = ChatMessagePage(messages: [msg('a', 1)]);
      await c.open('acct', chat);
      expect(repo.marked, ['c1'], reason: 'read on opening');

      foreground = false;
      repo.delta = ChatMessageDelta(
          messages: [msg('b', 2)], complete: true,
          watermark: t0.add(const Duration(minutes: 2)));
      await c.pollNow();
      expect(repo.marked, ['c1'], reason: 'not read while the app is away');

      foreground = true;
      repo.delta = const ChatMessageDelta(messages: [], complete: true);
      await c.pollNow();
      expect(repo.marked, ['c1', 'c1'],
          reason: 'nothing new arrived, but b is now on screen');
      await c.pollNow();
      expect(repo.marked, ['c1', 'c1'], reason: 'once per newest message');
    });

    // A Slack channel lit by a thread reply: its newest post can be the
    // user's own, or one already marked, so the posts alone mark nothing.
    const channel = ChatConversation(
        id: 'C1', kind: ChatKind.space, title: 'general', unread: true);
    ChatMessage mine(String id, int minute) => ChatMessage(
        id: id,
        createdAt: t0.add(Duration(minutes: minute)),
        senderName: 'Me',
        senderUserId: 'UME',
        bodyHtml: 'x');

    test('one listed unread is marked on opening, whoever wrote the newest',
        () async {
      final c = ChatConversationCubit(repository: repo, isForeground: () => true);
      addTearDown(c.close);
      repo.page = ChatMessagePage(messages: [mine('p', 1)]);
      await c.open('acct', channel);
      expect(repo.marked, ['C1']);
      repo.delta = const ChatMessageDelta(messages: [], complete: true);
      await c.pollNow();
      expect(repo.marked, ['C1'], reason: 'once');

      await c.open('acct', channel);
      expect(repo.marked, ['C1', 'C1'],
          reason: 'lit again by another reply, though the newest post was '
              'marked before');
    });

    test('a reply in the open thread newer than every post is marked',
        () async {
      final c = ChatConversationCubit(repository: repo, isForeground: () => true);
      addTearDown(c.close);
      repo.page = ChatMessagePage(messages: [msg('p', 1)]);
      await c.open('acct', channel.copyWith(unread: false));
      expect(repo.marked, ['C1']);

      repo.threadReplies = [mine('r1', 2)];
      await c.openThread('p');
      expect(repo.marked, ['C1'], reason: 'the user\'s own reply');

      repo.threadReplies = [mine('r1', 2), msg('r2', 3)];
      repo.delta = const ChatMessageDelta(messages: [], complete: true);
      await c.pollNow();
      await pumpEventQueue();
      expect(repo.marked, ['C1', 'C1']);
    });
  });

  // Opening a channel from the unread list to see the thread reply that lit
  // it: the thread opens by itself.
  group('a reply that lit the channel', () {
    const channel = ChatConversation(
        id: 'C1',
        kind: ChatKind.space,
        title: 'general',
        threaded: true,
        unread: true);
    ChatMessage post(String id, int minute, {int? replyAt}) => ChatMessage(
          id: id,
          createdAt: t0.add(Duration(minutes: minute)),
          senderName: 'Ann',
          bodyHtml: 'x',
          replyCount: replyAt == null ? null : 1,
          latestReplyAt:
              replyAt == null ? null : t0.add(Duration(minutes: replyAt)),
        );

    test('opens the thread holding the newest reply', () async {
      repo.page = ChatMessagePage(messages: [
        post('p3', 3),
        post('p2', 2, replyAt: 9),
        post('p1', 1, replyAt: 5),
      ]);
      repo.threadReplies = [msg('r', 9)];
      await cubit.open('acct', channel);
      await pumpEventQueue();
      expect(cubit.state.threadPostId, 'p2');
      expect(cubit.state.threadReplies.map((m) => m.id), ['r']);
    });

    test('a reply listed with its post counts too (Graph, Google)', () {
      expect(
          ChatConversationCubit.threadWithNewestReply([
            post('p2', 2),
            post('p1', 1).withReplies([msg('r', 4)]),
          ]),
          'p1');
    });

    test('stays shut when a post is newer than every reply', () async {
      repo.page = ChatMessagePage(
          messages: [post('p3', 10), post('p2', 2, replyAt: 9)]);
      await cubit.open('acct', channel);
      await pumpEventQueue();
      expect(cubit.state.threadPostId, isNull);
    });

    test('stays shut when the channel was not listed unread', () async {
      repo.page = ChatMessagePage(messages: [post('p2', 2, replyAt: 9)]);
      await cubit.open('acct', channel.copyWith(unread: false));
      await pumpEventQueue();
      expect(cubit.state.threadPostId, isNull);
    });
  });

  group('editing', () {
    ChatMessage mine(String id, int minute, {String? text = 'typo'}) =>
        ChatMessage(
          id: id,
          createdAt: t0.add(Duration(minutes: minute)),
          senderName: 'Me',
          senderUserId: 'UME',
          bodyHtml: text ?? 'x',
          editableText: text,
        );

    Future<void> opened(List<ChatMessage> messages) async {
      repo.page = ChatMessagePage(messages: messages);
      await cubit.open('acct', chat);
      await pumpEventQueue();
      expect(cubit.state.ownUserId, 'UME');
    }

    test('only the user\'s own, editable messages offer it', () async {
      await opened([mine('m2', 2), msg('a', 1), mine('m0', 0, text: null)]);
      expect(cubit.canEdit(cubit.state.messages[0]), isTrue);
      expect(cubit.canEdit(cubit.state.messages[1]), isFalse,
          reason: 'someone else\'s');
      expect(cubit.canEdit(cubit.state.messages[2]), isFalse,
          reason: 'plain text cannot say it again');
      repo.editable = false;
      expect(cubit.canEdit(cubit.state.messages[0]), isFalse,
          reason: 'the provider cannot edit here');
    });

    test('send while editing replaces the text in place, then sends again',
        () async {
      await opened([mine('m2', 2), msg('a', 1), mine('m0', 0)]);
      expect(cubit.lastEditable(inThread: false)?.id, 'm2');
      cubit.startEdit(cubit.state.messages[2]);
      expect(cubit.state.editing?.id, 'm0');
      expect(await cubit.saveEdit('  fixed '), isTrue);
      expect(repo.edits, [('m0', 'fixed')]);
      expect(cubit.state.editing, isNull);
      expect(ids(), ['m2', 'a', 'm0'], reason: 'it keeps its place');
      final m0 = cubit.state.messages[2];
      expect(m0.bodyHtml, '<i>fixed</i>');
      expect(m0.editedAt, isNotNull);
      expect(repo.saved[2].bodyHtml, '<i>fixed</i>', reason: 'cached');
    });

    test('an unchanged edit just closes; a refused one stays open', () async {
      await opened([mine('m2', 2)]);
      cubit.startEdit(cubit.state.messages[0]);
      expect(await cubit.saveEdit('typo'), isTrue);
      expect(repo.edits, isEmpty);
      expect(cubit.state.editing, isNull);

      repo.editFailure = const ServerFailure(message: 'Too late to edit');
      cubit.startEdit(cubit.state.messages[0]);
      expect(await cubit.saveEdit('better'), isFalse);
      expect(cubit.state.editing?.id, 'm2');
      expect(cubit.state.error, contains('Too late to edit'));
      cubit.cancelEdit();
      expect(cubit.state.editing, isNull);
    });

    test('only the user\'s own messages can be deleted, even uneditable ones',
        () async {
      await opened([mine('m2', 2), msg('a', 1), mine('m0', 0, text: null)]);
      expect(cubit.canDelete(cubit.state.messages[0]), isTrue);
      expect(cubit.canDelete(cubit.state.messages[1]), isFalse,
          reason: 'someone else\'s');
      expect(cubit.canDelete(cubit.state.messages[2]), isTrue,
          reason: 'a mention or file does not stop a delete');
      repo.deletable = false;
      expect(cubit.canDelete(cubit.state.messages[0]), isFalse);
    });

    test('a delete shows the message as deleted and leaves its edit',
        () async {
      await opened([mine('m2', 2), mine('m1', 1)]);
      cubit.startEdit(cubit.state.messages[0]);
      expect(await cubit.deleteMessage(cubit.state.messages[0]), isTrue);
      expect(repo.deletes, ['m2']);
      expect(cubit.state.messages[0].isDeleted, isTrue);
      expect(cubit.state.messages[0].editableText, isNull);
      expect(cubit.state.editing, isNull);
      expect(cubit.canDelete(cubit.state.messages[0]), isFalse);

      repo.deleteFailure = const ServerFailure(message: 'Not allowed');
      expect(await cubit.deleteMessage(cubit.state.messages[1]), isFalse);
      expect(cubit.state.messages[1].isDeleted, isFalse);
      expect(cubit.state.error, contains('Not allowed'));
    });

    test('opening another conversation leaves the edit', () async {
      await opened([mine('m2', 2)]);
      cubit.startEdit(cubit.state.messages[0]);
      await cubit.open('acct',
          const ChatConversation(id: 'c2', kind: ChatKind.group, title: 'G'));
      expect(cubit.state.editing, isNull);
    });
  });

  group('reactions', () {
    Future<void> opened(List<ChatMessage> messages) async {
      repo.page = ChatMessagePage(messages: messages);
      await cubit.open('acct', chat);
      await pumpEventQueue();
      expect(cubit.state.ownUserId, 'UME');
    }

    ChatMessage reacted(String id, List<ChatReaction> reactions) => ChatMessage(
          id: id,
          createdAt: t0,
          senderName: 'Ann',
          senderUserId: 'UANN',
          bodyHtml: 'hi',
          reactions: reactions,
        );

    test('anyone\'s message takes one, counted once the server has it',
        () async {
      await opened([msg('a', 1)]);
      expect(cubit.canReact(cubit.state.messages[0]), isTrue);
      await cubit.react(cubit.state.messages[0], '🎉');
      await cubit.react(cubit.state.messages[0], '🎉');
      expect(repo.reactions, [('a', '🎉')],
          reason: 'the second is the user\'s own already there');
      final r = cubit.state.messages[0].reactions.single;
      expect(r, const ChatReaction(emoji: '🎉', count: 1, userIds: ['UME']));
      expect(cubit.isOwnReaction(r), isTrue);
      expect(repo.saved.single.reactions.single.count, 1, reason: 'cached');
    });

    test('hover names who reacted: You first, roster or senders, then others',
        () async {
      repo.roster = const [ChatMember(displayName: 'Bob', userId: 'UBOB')];
      await opened([reacted('a', const [])]);
      final m = cubit.state.messages[0];
      expect(
          await cubit.reactorNames(m, const ChatReaction(
              emoji: '❤️', count: 5, userIds: ['UANN', 'UME', 'UBOB', 'UX'])),
          ['You', 'Ann', 'Bob', '2 others'],
          reason: 'Ann wrote here, Bob is on the roster, UX is unknown and '
              'one more was counted but not listed');
      expect(repo.reactorsAsked, isEmpty,
          reason: 'the reaction named them already');
    });

    test('a reaction that names no one asks the server who gave it',
        () async {
      repo.reactorIds = ['UBOB', 'UME'];
      repo.roster = const [ChatMember(displayName: 'Bob', userId: 'UBOB')];
      await opened([reacted('a', const [])]);
      expect(
          await cubit.reactorNames(cubit.state.messages[0],
              const ChatReaction(emoji: '👍', count: 2)),
          ['You', 'Bob']);
      expect(repo.reactorsAsked, [('a', '👍')]);
      repo.reactorIds = null;
      expect(
          await cubit.reactorNames(cubit.state.messages[0],
              const ChatReaction(emoji: '🎉', count: 1)),
          isEmpty,
          reason: 'nothing to say when the provider has no one to name');
    });

    test('joins someone else\'s reaction; never doubles the user\'s own',
        () async {
      await opened([
        reacted('a', const [
          ChatReaction(emoji: '👍', count: 1, userIds: ['UANN']),
          ChatReaction(emoji: '❤️', count: 2, userIds: ['UME', 'UANN']),
        ]),
      ]);
      await cubit.react(cubit.state.messages[0], '👍');
      await cubit.react(cubit.state.messages[0], '❤️');
      expect(repo.reactions, [('a', '👍')]);
      expect(cubit.state.messages[0].reactions.map((r) => r.count), [2, 2]);
    });

    test('a reply in the open thread takes it there too', () async {
      const channel = ChatConversation(
          id: 'ch', kind: ChatKind.channel, title: 'G', teamId: 'T');
      final reply = ChatMessage(
          id: 'r1',
          createdAt: t0,
          senderName: 'Ann',
          bodyHtml: 'ok',
          replyToId: 'p1');
      repo.page = ChatMessagePage(messages: [
        ChatMessage(
            id: 'p1',
            createdAt: t0,
            senderName: 'Ann',
            bodyHtml: 'post',
            replies: [reply]),
      ]);
      await cubit.open('acct', channel);
      await cubit.react(reply, '👀');
      expect(
          cubit.state.messages.single.replies.single.reactions.single.emoji,
          '👀');
    });

    test('a repeat the server reports is not counted', () async {
      await opened([msg('a', 1)]);
      repo.reactAdds = false;
      await cubit.react(cubit.state.messages[0], '👍');
      expect(repo.reactions, [('a', '👍')]);
      expect(cubit.state.messages[0].reactions, isEmpty);
    });

    test('a refusal is worded and changes nothing', () async {
      await opened([msg('a', 1)]);
      repo.reactFailure = const ServerFailure(message: 'Connect again');
      await cubit.react(cubit.state.messages[0], '👍');
      expect(cubit.state.error, 'Could not add the reaction: Connect again');
      expect(cubit.state.messages[0].reactions, isEmpty);
    });

    test('the user\'s own comes off: one fewer, gone at none', () async {
      await opened([
        reacted('a', const [
          ChatReaction(emoji: '👍', count: 1, userIds: ['UME']),
          ChatReaction(emoji: '❤️', count: 2, userIds: ['UME', 'UANN']),
          ChatReaction(emoji: '🎉', count: 1, userIds: ['UANN']),
        ]),
      ]);
      await cubit.unreact(cubit.state.messages[0], '👍');
      await cubit.unreact(cubit.state.messages[0], '❤️');
      await cubit.unreact(cubit.state.messages[0], '🎉');
      expect(repo.unreactions, [('a', '👍'), ('a', '❤️')],
          reason: 'someone else\'s is not the user\'s to take off');
      expect(cubit.state.messages[0].reactions, const [
        ChatReaction(emoji: '❤️', count: 1, userIds: ['UANN']),
        ChatReaction(emoji: '🎉', count: 1, userIds: ['UANN']),
      ]);
      expect(repo.saved.single.reactions.length, 2, reason: 'cached');
    });

    test('a refusal to take it off is worded and leaves it', () async {
      await opened([
        reacted('a', const [
          ChatReaction(emoji: '👍', count: 1, userIds: ['UME']),
        ]),
      ]);
      repo.reactFailure = const ServerFailure(message: 'Connect again');
      await cubit.unreact(cubit.state.messages[0], '👍');
      expect(cubit.state.error, 'Could not remove the reaction: Connect again');
      expect(cubit.state.messages[0].reactions.single.count, 1);
    });

    test('a repeat the server reports marks it the user\'s, to take off',
        () async {
      // Google: the summary names no one, so only the server's 409 tells.
      await opened([
        reacted('a', const [ChatReaction(emoji: '👍', count: 1)]),
      ]);
      repo.reactAdds = false;
      await cubit.react(cubit.state.messages[0], '👍');
      final r = cubit.state.messages[0].reactions.single;
      expect(r.count, 1);
      expect(cubit.isOwnReaction(r), isTrue);
      await cubit.unreact(cubit.state.messages[0], '👍');
      expect(cubit.state.messages[0].reactions, isEmpty);
    });

    test('not offered on a deleted message or where the provider cannot',
        () async {
      await opened([
        ChatMessage(
            id: 'd',
            createdAt: t0,
            senderName: '',
            bodyHtml: '',
            isDeleted: true),
        msg('a', 1),
      ]);
      expect(cubit.canReact(cubit.state.messages[0]), isFalse);
      repo.reactable = false;
      expect(cubit.canReact(cubit.state.messages[1]), isFalse);
    });
  });

  group('renaming', () {
    const group =
        ChatConversation(id: 'g1', kind: ChatKind.group, title: 'Ann, Bob');

    test('the open conversation takes its new title', () async {
      await cubit.open('acct', group);
      expect(cubit.canRename, isTrue);
      expect(await cubit.rename('  Launch '), isNull);
      expect(repo.renames, [('g1', 'Launch')]);
      expect(cubit.state.conversation?.title, 'Launch');
      expect(cubit.state.conversation?.key, 'g1');
    });

    test('a refusal is worded and changes nothing; empty is not sent',
        () async {
      await cubit.open('acct', group);
      expect(await cubit.rename('   '), isNotNull);
      repo.renameFailure =
          const ServerFailure(message: 'Only owners can rename it');
      expect(await cubit.rename('Launch'), contains('Only owners'));
      expect(repo.renames, [('g1', 'Launch')]);
      expect(cubit.state.conversation?.title, 'Ann, Bob');
    });

    test('not offered where the provider cannot', () async {
      repo.renamable = false;
      await cubit.open('acct', group);
      expect(cubit.canRename, isFalse);
    });
  });

  group('channel members', () {
    const channel = ChatConversation(
        id: 'c1', kind: ChatKind.channel, title: 'General', teamId: 't');
    ChatMembership m(String id, String name,
            {bool owner = false, bool you = false}) =>
        ChatMembership(
            id: id,
            member: ChatMember(displayName: name),
            isOwner: owner,
            isYou: you);

    test('offered only where the provider can', () async {
      expect(cubit.canManageMembers, isFalse, reason: 'nothing open');
      await cubit.open('acct', channel);
      expect(cubit.canManageMembers, isTrue);
      repo.membersManageable = false;
      expect(cubit.canManageMembers, isFalse);
    });

    test('listed with the user, then owners, then by name', () async {
      repo.memberships = [
        m('3', 'zed'),
        m('2', 'Olive', owner: true),
        m('4', 'Ann'),
        m('1', 'Me', you: true),
      ];
      await cubit.open('acct', channel);
      final r = await cubit.loadMembers(channel);
      expect(r.error, isNull);
      expect(r.roster!.members.map((x) => x.id), ['1', '2', '4', '3']);
    });

    test('added by address, removed by membership; refusals worded',
        () async {
      await cubit.open('acct', channel);
      expect((await cubit.addMember(channel, 'nobody')).error, isNotNull);
      expect(repo.membersAdded, isEmpty);
      final added = await cubit.addMember(channel, ' ann@example.com ');
      expect(added.added?.id, 'm.ann@example.com');
      // A picked contact arrives as the typeahead spells it.
      await cubit.addMember(channel, 'Bob Jones <bob@example.com>');
      expect(repo.membersAdded, ['ann@example.com', 'bob@example.com']);
      expect(await cubit.removeMember(channel, m('m.9', 'Ann')), isNull);
      expect(repo.membersRemoved, ['m.9']);

      repo.memberFailure =
          const ServerFailure(message: 'forbidden', statusCode: 403);
      expect(await cubit.removeMember(channel, m('m.9', 'Ann')),
          contains('not allowed'));
      repo.memberFailure = const ServerFailure(message: 'Not the owner');
      expect((await cubit.addMember(channel, 'cy@example.com')).error,
          allOf(contains('cy@example.com'), contains('Not the owner')));
    });

    test('leaving closes the conversation; a refusal leaves it open',
        () async {
      await cubit.open('acct', channel);
      repo.memberFailure =
          const ServerFailure(message: 'forbidden', statusCode: 403);
      expect(await cubit.leave(channel, m('1', 'Me', you: true)),
          contains('not allowed to leave'));
      expect(cubit.state.conversation?.key, channel.key);

      repo.memberFailure = null;
      expect(await cubit.leave(channel, m('1', 'Me', you: true)), isNull);
      expect(repo.left, ['1', '1']);
      expect(cubit.state.conversation, isNull);
      // Closed, so another leave is not this conversation's to make.
      expect(await cubit.leave(channel, m('1', 'Me', you: true)), isNotNull);
      expect(repo.left, hasLength(2));
    });

    test('the history choice is the provider\'s to offer, and goes with the '
        'add', () async {
      const group =
          ChatConversation(id: 'g1', kind: ChatKind.group, title: 'Ann, Bob');
      await cubit.open('acct', group);
      expect(cubit.canChooseMemberHistory(group), isFalse);
      repo.historyChoice = true;
      expect(cubit.canChooseMemberHistory(group), isTrue);
      await cubit.addMember(group, 'ann@example.com', shareHistory: true);
      await cubit.addMember(group, 'bob@example.com');
      expect(repo.sharedHistory, [true, false]);
    });

    test('a permission is asked for, and a refusal is worded', () async {
      await cubit.open('acct', channel);
      repo.consent = const ChatMemberConsent(remove: true, needsAdmin: true);
      expect((await cubit.memberConsent(channel)).remove, isTrue);
      expect(await cubit.requestMemberConsent(channel), isNull);
      repo.consentAnswer = const Right(false);
      expect(await cubit.requestMemberConsent(channel),
          contains('administrator'));
      repo.consentAnswer = const Left(AuthFailure(message: 'AADSTS65001'));
      expect(await cubit.requestMemberConsent(channel), contains('AADSTS65001'));
      expect(repo.consentAsked, 3);
    });

    test('never changes a conversation the dialog was not opened for',
        () async {
      await cubit.open('acct', channel);
      const other = ChatConversation(
          id: 'c2', kind: ChatKind.channel, title: 'Random', teamId: 't');
      expect(await cubit.removeMember(other, m('m.9', 'Ann')), isNotNull);
      expect((await cubit.addMember(other, 'ann@example.com')).error,
          isNotNull);
      expect((await cubit.loadMembers(other)).error, isNotNull);
      expect(repo.membersRemoved, isEmpty);
      expect(repo.membersAdded, isEmpty);
    });
  });

  group('forwarding', () {
    const other =
        ChatConversation(id: 'c2', kind: ChatKind.group, title: 'Ops');

    test('not offered for a deleted or system message', () async {
      await cubit.open('acct', chat);
      expect(cubit.canForward(msg('a', 1, body: 'hi')), isTrue);
      expect(cubit.canForward(msg('a', 1, body: '')), isFalse);
      expect(
          cubit.canForward(ChatMessage(
              id: 'd', createdAt: t0, senderName: '', bodyHtml: 'x',
              isDeleted: true)),
          isFalse);
    });

    test('to another conversation leaves this one as it was', () async {
      repo.page = ChatMessagePage(messages: [msg('a', 1, body: 'hi')]);
      await cubit.open('acct', chat);
      final r = await cubit.forward(msg('a', 1, body: 'hi'), other,
          note: 'FYI');
      expect(r.error, isNull);
      expect(repo.sentTo.single.$1, 'c2');
      expect(repo.sentTo.single.$2, startsWith('FYI\n\nForwarded from Ann'));
      expect(ids(), ['a']);
    });

    test('to the open conversation shows at once', () async {
      repo.page = ChatMessagePage(messages: [msg('a', 1, body: 'hi')]);
      await cubit.open('acct', chat);
      await cubit.forward(msg('a', 1, body: 'hi'), chat);
      expect(ids(), ['sent1', 'a']);
    });
  });

  group('calling from an avatar', () {
    const group =
        ChatConversation(id: 'g1', kind: ChatKind.group, title: 'Ann, Bob');
    ChatMessage from(String? id, {bool app = false, bool system = false}) =>
        ChatMessage(
          id: 'm-$id',
          createdAt: DateTime.utc(2026, 11, 26),
          senderName: 'Ann',
          senderUserId: id,
          bodyHtml: 'hi',
          senderIsApp: app,
          isSystem: system,
        );

    test('offered for other people only', () async {
      await cubit.open('acct', group);
      expect(cubit.callingFor(from('UANN')), ChatCalling.voiceAndVideo);
      expect(cubit.callingFor(from(cubit.state.ownUserId)), ChatCalling.none);
      expect(cubit.callingFor(from(null)), ChatCalling.none);
      expect(cubit.callingFor(from('BOT', app: true)), ChatCalling.none);
      expect(cubit.callingFor(from('UANN', system: true)), ChatCalling.none);
    });

    test('the link comes back; a refusal is worded instead', () async {
      await cubit.open('acct', group);
      expect(await cubit.callLink(from('UANN'), video: true),
          'call:UANN:video');
      expect(repo.calls.single.displayName, 'Ann');
      repo.callFailure = const ServerFailure(message: 'Calls are off');
      expect(await cubit.callLink(from('UANN'), video: false), isNull);
      expect(cubit.state.error, 'Could not call Ann: Calls are off');
    });

    test('permission is asked first where needed, and once', () async {
      repo.needsCallConsent = true;
      await cubit.open('acct', group);
      expect(await cubit.callNeedsConsent(), isTrue);
      expect(await cubit.callLink(from('UANN'), video: true), isNotNull);
      expect(await cubit.callLink(from('UANN'), video: true), isNotNull);
      expect(repo.consentsAsked, 1);
    });

    test('declined permission calls nobody', () async {
      repo
        ..needsCallConsent = true
        ..grantsCallConsent = false;
      await cubit.open('acct', group);
      expect(await cubit.callLink(from('UANN'), video: true), isNull);
      expect(repo.calls, isEmpty);
      expect(cubit.state.error, contains('Google Meet'));
    });

    test('moving to another conversation during consent calls nobody',
        () async {
      repo
        ..needsCallConsent = true
        ..duringConsent = () => cubit.open('acct',
            const ChatConversation(
                id: 'g2', kind: ChatKind.group, title: 'Other'));
      await cubit.open('acct', group);
      expect(await cubit.callLink(from('UANN'), video: true), isNull);
      expect(repo.calls, isEmpty);
    });
  });
}

class _Repo implements ChatRepository {
  List<ChatMember> roster = const [];
  List<String>? reactorIds;
  final reactorsAsked = <(String, String)>[];

  @override
  Future<Either<Failure, List<String>?>> reactors(String accountId,
      ChatConversation conversation, ChatMessage message, String emoji) async {
    reactorsAsked.add((message.id, emoji));
    return Right(reactorIds);
  }

  @override
  Future<Either<Failure, List<ChatMember>>> mentionable(
          String accountId, ChatConversation conversation) async =>
      Right(roster);

  List<ChatMessage> cached = const [];
  ChatMessagePage page = const ChatMessagePage(messages: []);
  Failure? pageFailure;
  ChatMessageDelta? delta;
  List<ChatMessage> saved = const [];
  final since = <DateTime>[];
  int pagesRead = 0;

  /// Set to keep the next page from arriving until it is completed.
  Completer<ChatMessagePage>? held;

  @override
  Future<Either<Failure, ChatMessagePage>> messages(
    String accountId,
    ChatConversation conversation, {
    String? nextLink,
  }) async {
    pagesRead++;
    if (pageFailure != null) return Left(pageFailure!);
    final hold = held;
    if (hold != null) {
      held = null;
      return Right(await hold.future);
    }
    return Right(page);
  }

  @override
  Future<Either<Failure, ChatMessageDelta?>> messagesSince(
    String accountId,
    ChatConversation conversation,
    DateTime since,
  ) async {
    this.since.add(since);
    return Right(delta);
  }

  @override
  Future<List<ChatMessage>> cachedMessages(
          String accountId, ChatConversation conversation) async =>
      cached;

  @override
  Future<void> cacheMessages(String accountId, ChatConversation conversation,
      List<ChatMessage> messages) async {
    saved = messages;
  }

  @override
  Future<String?> ownUserId(String accountId,
          {ChatConversation? conversation}) async =>
      'UME';

  final marked = <String>[];

  List<ChatMessage> threadReplies = const [];

  @override
  Future<Either<Failure, List<ChatMessage>>> replies(String accountId,
          ChatConversation conversation, ChatMessage post) async =>
      Right(threadReplies);

  @override
  Future<void> markRead(
      String accountId, ChatConversation conversation) async {
    marked.add(conversation.id);
  }

  bool threadsChats = false;

  @override
  bool canThread(String accountId, ChatConversation conversation) =>
      conversation.hasThreads || threadsChats;

  bool reactable = true;
  bool reactAdds = true;
  Failure? reactFailure;
  final reactions = <(String, String)>[];

  @override
  bool canReact(String accountId, ChatConversation conversation) => reactable;

  final unreactions = <(String, String)>[];

  @override
  Future<Either<Failure, bool>> unreact(String accountId,
      ChatConversation conversation, ChatMessage message, String emoji) async {
    if (reactFailure != null) return Left(reactFailure!);
    unreactions.add((message.id, emoji));
    return const Right(true);
  }

  @override
  Future<Either<Failure, bool>> react(String accountId,
      ChatConversation conversation, ChatMessage message, String emoji) async {
    if (reactFailure != null) return Left(reactFailure!);
    reactions.add((message.id, emoji));
    return Right(reactAdds);
  }

  bool deletable = true;
  Failure? deleteFailure;
  final deletes = <String>[];

  @override
  bool canDelete(String accountId, ChatConversation conversation) =>
      deletable;

  @override
  Future<Either<Failure, ChatMessage>> deleteMessage(
    String accountId,
    ChatConversation conversation,
    ChatMessage message,
  ) async {
    deletes.add(message.id);
    if (deleteFailure != null) return Left(deleteFailure!);
    return Right(message.asDeleted());
  }

  bool editable = true;
  Failure? editFailure;
  final edits = <(String, String)>[];

  @override
  bool canEdit(String accountId, ChatConversation conversation) => editable;

  @override
  Future<Either<Failure, ChatMessage>> editMessage(
    String accountId,
    ChatConversation conversation,
    ChatMessage message,
    String text,
  ) async {
    edits.add((message.id, text));
    if (editFailure != null) return Left(editFailure!);
    return Right(message.withEdit(
      bodyHtml: '<i>$text</i>',
      editableText: text,
      editedAt: DateTime.utc(2026, 11, 25, 12),
    ));
  }

  bool renamable = true;
  Failure? renameFailure;
  final renames = <(String, String)>[];

  bool membersManageable = true;
  List<ChatMembership> memberships = const [];
  Failure? memberFailure;
  final membersAdded = <String>[];
  final membersRemoved = <String>[];

  @override
  bool canManageMembers(String accountId, ChatConversation conversation) =>
      membersManageable;

  @override
  Future<Either<Failure, ChatRoster>> conversationMembers(
          String accountId, ChatConversation conversation) async =>
      memberFailure != null
          ? Left(memberFailure!)
          : Right(ChatRoster(members: memberships));

  ChatMemberConsent consent = ChatMemberConsent.none;
  Either<Failure, bool> consentAnswer = const Right(true);
  int consentAsked = 0;

  @override
  Future<ChatMemberConsent> memberConsent(
          String accountId, ChatConversation conversation) async =>
      consent;

  @override
  Future<Either<Failure, bool>> requestMemberConsent(
      String accountId, ChatConversation conversation) async {
    consentAsked++;
    return consentAnswer;
  }

  bool historyChoice = false;
  final sharedHistory = <bool>[];

  @override
  bool canChooseMemberHistory(
          String accountId, ChatConversation conversation) =>
      historyChoice;

  @override
  Future<Either<Failure, ChatMembership>> addMember(String accountId,
      ChatConversation conversation, String email,
      {bool shareHistory = false}) async {
    membersAdded.add(email);
    sharedHistory.add(shareHistory);
    if (memberFailure != null) return Left(memberFailure!);
    return Right(ChatMembership(
        id: 'm.$email', member: ChatMember(displayName: email, email: email)));
  }

  @override
  Future<Either<Failure, Unit>> removeMember(String accountId,
      ChatConversation conversation, ChatMembership membership) async {
    membersRemoved.add(membership.id);
    if (memberFailure != null) return Left(memberFailure!);
    return const Right(unit);
  }

  final left = <String>[];

  @override
  Future<Either<Failure, Unit>> leave(String accountId,
      ChatConversation conversation, ChatMembership you) async {
    left.add(you.id);
    if (memberFailure != null) return Left(memberFailure!);
    return const Right(unit);
  }

  @override
  bool canRename(String accountId, ChatConversation conversation) =>
      renamable;

  @override
  Future<Either<Failure, ChatConversation>> renameConversation(
    String accountId,
    ChatConversation conversation,
    String title,
  ) async {
    renames.add((conversation.id, title));
    if (renameFailure != null) return Left(renameFailure!);
    return Right(conversation.copyWith(title: title));
  }

  Failure? callFailure;
  final calls = <ChatMember>[];

  @override
  ChatCalling calling(String accountId) => ChatCalling.voiceAndVideo;

  bool needsCallConsent = false;
  bool grantsCallConsent = true;
  int consentsAsked = 0;

  /// Runs while the consent "sits in the browser".
  Future<void> Function()? duringConsent;

  @override
  Future<bool> callNeedsConsent(String accountId) async => needsCallConsent;

  @override
  Future<Either<Failure, bool>> requestCallConsent(String accountId) async {
    consentsAsked++;
    await duringConsent?.call();
    if (grantsCallConsent) needsCallConsent = false;
    return Right(grantsCallConsent);
  }

  @override
  Future<Either<Failure, String>> callLink(
    String accountId,
    ChatConversation conversation,
    ChatMember person, {
    required bool video,
  }) async {
    calls.add(person);
    if (callFailure != null) return Left(callFailure!);
    return Right('call:${person.userId}:${video ? 'video' : 'voice'}');
  }

  /// What [sendMessage] was asked to send, by conversation id.
  final sentTo = <(String, String)>[];

  @override
  Future<Either<Failure, ChatMessage>> sendMessage(
    String accountId,
    ChatConversation conversation,
    String text, {
    ChatMessage? replyTo,
    ChatOutgoingFile? file,
    List<ChatMember> mentions = const [],
  }) async {
    sentTo.add((conversation.id, text));
    return Right(ChatMessage(
        id: 'sent${sentTo.length}',
        createdAt: DateTime.utc(2026, 12, 7),
        senderName: 'Me',
        bodyHtml: text));
  }

  @override
  bool canSendImage(String accountId, ChatConversation conversation) => true;

  @override
  bool canSendAnyFile(String accountId, ChatConversation conversation) =>
      true;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}
