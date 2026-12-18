import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/core/error/exceptions.dart';
import 'package:nightmail/data/datasources/remote/google_chat_datasource.dart';
import 'package:nightmail/domain/entities/chat.dart';

/// Google Chat as the signed-in Workspace user: spaces as conversations,
/// direct messages found and started by address, threaded spaces as posts
/// with replies.
void main() {
  late List<RequestOptions> requests;
  late Map<String, Object? Function(RequestOptions)> routes;

  GoogleChatDatasource datasource({String own = 'me@example.com'}) {
    final dio = Dio(BaseOptions(
      baseUrl: 'https://chat.googleapis.com/v1',
      // As GoogleChatHttpClient sets them.
      headers: {'Content-Type': 'application/json'},
    ))
      ..httpClientAdapter = _StubAdapter((o) async {
        requests.add(o);
        // Meet's routes are keyed with their host, so `/v2/spaces` never
        // stands in for a Chat route.
        final path = o.uri.host == 'chat.googleapis.com'
            ? Uri.decodeComponent(o.uri.path)
            : '${o.uri.host}${Uri.decodeComponent(o.uri.path)}';
        final handler = routes.entries
            .where((e) => path.endsWith(e.key))
            .firstOrNull
            ?.value;
        final body = handler == null ? 404 : handler(o);
        if (body is ResponseBody) return body;
        if (body is int) {
          return ResponseBody.fromString(
              jsonEncode({
                'error': {'message': 'status $body'}
              }),
              body,
              headers: _json);
        }
        if (body is String) {
          return ResponseBody.fromString(
              jsonEncode({
                'error': {'message': body}
              }),
              403,
              headers: _json);
        }
        return ResponseBody.fromString(jsonEncode(body), 200, headers: _json);
      });
    return GoogleChatDatasource(dio: dio, ownEmail: own);
  }

  setUp(() {
    requests = [];
    routes = {};
    GoogleChatDatasource.forgetIdentities();
  });

  group('changes since', () {
    test('a DM asks for what was created after the watermark', () async {
      routes['spaces/D/messages'] = (o) {
        expect(o.queryParameters['filter'],
            'createTime > "2026-11-25T09:00:00.000Z"');
        return {
          'messages': [
            {
              'name': 'spaces/D/messages/m2',
              'createTime': '2026-11-25T09:02:00Z',
              'sender': {'name': 'users/1', 'displayName': 'Ann'},
              'text': 'hi',
            },
          ],
        };
      };
      final d = await datasource().messagesSince(
          const ChatConversation(
              id: 'spaces/D', kind: ChatKind.oneOnOne, title: 'Ann'),
          DateTime.utc(2026, 11, 25, 9));
      expect(d!.messages.single.id, 'spaces/D/messages/m2');
      expect(d.watermark!.isAtSameMomentAs(DateTime.utc(2026, 11, 25, 9, 2)),
          isTrue);
    });

    test('a threaded space reads full pages', () async {
      expect(
          await datasource().messagesSince(
              const ChatConversation(
                  id: 'spaces/S',
                  kind: ChatKind.space,
                  title: 'S',
                  threaded: true),
              DateTime.utc(2026)),
          isNull);
      expect(requests, isEmpty);
    });
  });

  group('unread', () {
    Map<String, dynamic> space(String id, String active) => {
          'name': 'spaces/$id',
          'spaceType': 'SPACE',
          'displayName': id,
          'lastActiveTime': active,
        };

    void serve({required String newestSender}) {
      routes['/spaces'] = (_) => {
            'spaces': [
              space('read', '2026-11-25T09:00:00Z'),
              space('fresh', '2026-11-25T10:00:00Z'),
            ],
          };
      routes['/members/me@example.com'] = (_) => {
            'member': {'name': 'users/me'},
          };
      routes['/spaces/read/spaceReadState'] =
          (_) => {'lastReadTime': '2026-11-25T09:00:00Z'};
      routes['/spaces/fresh/spaceReadState'] =
          (_) => {'lastReadTime': '2026-11-25T08:00:00Z'};
      routes['/spaces/fresh/messages'] = (_) => {
            'messages': [
              {
                'name': 'spaces/fresh/messages/m',
                'sender': {'name': newestSender},
              },
            ],
          };
    }

    test('a space someone wrote in after the read time is unread', () async {
      serve(newestSender: 'users/ann');
      final chats = await datasource().listRecentChats();
      expect(chats.where((c) => c.unread).map((c) => c.id), ['spaces/fresh']);
      expect(chats.firstWhere((c) => c.unread).readUpTo,
          DateTime.utc(2026, 11, 25, 8).toLocal(),
          reason: 'where opening it scrolls to');
      expect(
          requests.where((r) => r.uri.path.endsWith('/spaces/read/messages')),
          isEmpty,
          reason: 'read up to its last activity: no message lookup');
    });

    test('an unread space carries its newest message as the preview, on a '
        'quiet poll too', () async {
      serve(newestSender: 'users/ann');
      routes['/spaces/fresh/messages'] = (_) => {
            'messages': [
              {
                'name': 'spaces/fresh/messages/m',
                'sender': {'name': 'users/ann', 'displayName': 'Ann'},
                'text': 'the reply',
                'threadReply': true,
              },
            ],
          };
      final ds = datasource();
      final chats = await ds.listRecentChats();
      expect(chats.firstWhere((c) => c.unread).lastMessagePreview,
          'the reply');
      expect(chats.firstWhere((c) => !c.unread).lastMessagePreview, isNull);
      final again = await ds.listRecentChats();
      expect(again.firstWhere((c) => c.unread).lastMessagePreview,
          'the reply');
    });

    test('an unread direct message is named by who wrote it', () async {
      serve(newestSender: 'users/ann');
      routes['/spaces'] = (_) => {
            'spaces': [
              {
                'name': 'spaces/fresh',
                'spaceType': 'DIRECT_MESSAGE',
                'lastActiveTime': '2026-11-25T10:00:00Z',
              },
            ],
          };
      routes['/spaces/fresh/messages'] = (_) => {
            'messages': [
              {
                'name': 'spaces/fresh/messages/m',
                'sender': {'name': 'users/ann', 'displayName': 'Ann Lee'},
              },
            ],
          };
      final chats = await datasource().listRecentChats();
      expect(chats.single.title, 'Ann Lee');
    });

    test('the user\'s own last message is not unread', () async {
      serve(newestSender: 'users/me');
      final chats = await datasource().listRecentChats();
      expect(chats.where((c) => c.unread), isEmpty);
    });

    test('a quiet poll is the one listing', () async {
      serve(newestSender: 'users/ann');
      final ds = datasource();
      await ds.listRecentChats();
      requests.clear();
      final again = await ds.listRecentChats();
      expect(requests.map((r) => r.uri.path), [endsWith('/spaces')]);
      expect(again.where((c) => c.unread).map((c) => c.id), ['spaces/fresh']);
    });

    test('mark read sets the read time to now, and the cache follows',
        () async {
      serve(newestSender: 'users/ann');
      final ds = datasource();
      await ds.listRecentChats();
      routes['/spaces/fresh/spaceReadState'] = (_) => <String, dynamic>{};
      await ds.markRead(const ChatConversation(
          id: 'spaces/fresh', kind: ChatKind.space, title: 'fresh'));
      final patch = requests.last;
      expect(patch.method, 'PATCH');
      expect(patch.uri.path, endsWith('/users/me/spaces/fresh/spaceReadState'));
      expect(patch.uri.queryParameters['updateMask'], 'lastReadTime');
      expect((patch.data as Map)['lastReadTime'], isA<String>());

      final after = await ds.listRecentChats();
      expect(after.where((c) => c.unread), isEmpty);
    });
  });

  test('spaces become chats, newest first; DMs are titled by the other person',
      () async {
    routes['/spaces'] = (_) => {
          'spaces': [
            {
              'name': 'spaces/old',
              'spaceType': 'SPACE',
              'displayName': 'Launch',
              'spaceThreadingState': 'THREADED_MESSAGES',
              'lastActiveTime': '2026-11-20T00:00:00Z',
            },
            {
              'name': 'spaces/dm1',
              'spaceType': 'DIRECT_MESSAGE',
              'lastActiveTime': '2026-11-23T00:00:00Z',
            },
          ],
        };
    routes['/spaces/dm1/members/me@example.com'] = (_) => {
          'member': {'name': 'users/111', 'type': 'HUMAN'},
        };
    routes['/spaces/dm1/members'] = (_) => {
          'memberships': [
            {
              'member': {
                'name': 'users/111',
                'displayName': 'Me',
                'type': 'HUMAN'
              }
            },
            {
              'member': {
                'name': 'users/222',
                'displayName': 'Bob Brown',
                'type': 'HUMAN'
              }
            },
          ],
        };
    final chats = await datasource().listChats();
    expect(chats.map((c) => c.id), ['spaces/dm1', 'spaces/old']);
    expect(chats.first.kind, ChatKind.oneOnOne);
    expect(chats.first.title, 'Bob Brown');
    expect(chats.last.kind, ChatKind.space);
    expect(chats.last.threaded, isTrue);
    expect(chats.last.hasThreads, isTrue);
    expect(chats.map((c) => c.noMessages), everyElement(isFalse));
  });

  test('a space without a last active time has never had a message',
      () async {
    routes['/spaces'] = (_) => {
          'spaces': [
            {
              'name': 'spaces/new',
              'spaceType': 'SPACE',
              'displayName': 'Made, never used',
              'createTime': '2026-11-24T00:00:00Z',
            },
          ],
        };
    final chats = await datasource().listChats();
    expect(chats.single.noMessages, isTrue);
  });

  group('a row\'s preview', () {
    const space = ChatConversation(
        id: 'spaces/S', kind: ChatKind.space, title: 'Team', threaded: true);

    test('is the newest message — a thread reply included — read on its own',
        () async {
      routes['spaces/S/messages'] = (o) {
        expect(o.queryParameters['pageSize'], 1);
        expect(o.queryParameters['orderBy'], 'createTime DESC');
        return {
          'messages': [
            {
              'name': 'spaces/S/messages/r1',
              'createTime': '2026-11-25T09:05:00Z',
              'sender': {'name': 'users/1', 'displayName': 'Ann'},
              'text': 'the reply',
              'threadReply': true,
              'thread': {'name': 'spaces/S/threads/t1'},
            },
          ],
        };
      };
      final c = await datasource().channelActivity(space.copyWith(
          lastActivity: DateTime.utc(2026, 11, 25, 9, 5),
          lastMessagePreview: 'older'));
      expect(c.lastMessagePreview, 'the reply');
      expect(c.lastActivity!.toUtc(), DateTime.utc(2026, 11, 25, 9, 5));
    });

    test('keeps the listed activity when it is later (the newest deleted)',
        () async {
      routes['spaces/S/messages'] = (_) => {
            'messages': [
              {
                'name': 'spaces/S/messages/m1',
                'createTime': '2026-11-25T08:00:00Z',
                'sender': {'name': 'users/1', 'displayName': 'Ann'},
                'text': 'earlier',
              },
            ],
          };
      final at = DateTime.utc(2026, 11, 25, 9);
      final c = await datasource()
          .channelActivity(space.copyWith(lastActivity: at));
      expect(c.lastMessagePreview, 'earlier');
      expect(c.lastActivity, at);
    });

    test('an empty space stays as listed', () async {
      routes['spaces/S/messages'] = (_) => <String, Object?>{};
      expect(await datasource().channelActivity(space), space);
    });
  });

  test('a DM is found by address; none is a null, not an error', () async {
    routes['/spaces:findDirectMessage'] = (o) {
      expect(o.uri.queryParameters['name'], 'users/bob@example.com');
      return 404;
    };
    expect(await datasource().findOneOnOne('bob@example.com'), isNull);

    routes['/spaces:findDirectMessage'] = (_) => {
          'name': 'spaces/dm9',
          'spaceType': 'DIRECT_MESSAGE',
        };
    final found = await datasource().findOneOnOne('bob@example.com');
    expect(found?.id, 'spaces/dm9');
    expect(found?.kind, ChatKind.oneOnOne);
  });

  test('a DM is started with spaces.setup naming the other person', () async {
    Map<String, dynamic>? sent;
    routes['/spaces:setup'] = (o) {
      sent = o.data as Map<String, dynamic>;
      return {'name': 'spaces/new', 'spaceType': 'DIRECT_MESSAGE'};
    };
    final chat = await datasource().createOneOnOne(
        ownEmail: 'me@example.com', email: 'bob@example.com', displayName: 'Bob');
    expect(sent!['space'], {'spaceType': 'DIRECT_MESSAGE', 'singleUserBotDm': false});
    expect(sent!['memberships'], [
      {
        'member': {'name': 'users/bob@example.com', 'type': 'HUMAN'}
      }
    ]);
    expect(chat.id, 'spaces/new');
    expect(chat.title, 'Bob');
  });

  test('a threaded space lists posts with the replies on the page', () async {
    routes['/spaces/s/messages'] = (o) {
      expect(o.uri.queryParameters['orderBy'], 'createTime DESC');
      return {
        'messages': [
          {
            'name': 'spaces/s/messages/r1',
            'createTime': '2026-11-23T02:00:00Z',
            'text': 'reply',
            'thread': {'name': 'spaces/s/threads/t1'},
            'threadReply': true,
            'sender': {'name': 'users/2', 'displayName': 'Bob'},
          },
          {
            'name': 'spaces/s/messages/p1',
            'createTime': '2026-11-23T01:00:00Z',
            'text': '*plan* for _today_',
            'thread': {'name': 'spaces/s/threads/t1'},
            'sender': {'name': 'users/1', 'displayName': 'Ann'},
            'emojiReactionSummaries': [
              {
                'emoji': {'unicode': '🎉'},
                'reactionCount': 3
              }
            ],
          },
        ],
      };
    };
    const space = ChatConversation(
        id: 'spaces/s', kind: ChatKind.space, title: 'S', threaded: true);
    final page = await datasource().messages(space);
    final post = page.messages.single;
    expect(post.id, 'spaces/s/messages/p1');
    expect(post.senderName, 'Ann');
    expect(post.bodyHtml, '<b>plan</b> for <i>today</i>');
    expect(post.threadId, 'spaces/s/threads/t1');
    expect(post.replies.single.bodyHtml, 'reply');
    expect(post.reactions.single, const ChatReaction(emoji: '🎉', count: 3));
    expect(page.nextLink, isNull);
  });

  test('a page of nothing but replies reads on until there are posts',
      () async {
    var calls = 0;
    routes['/spaces/s/messages'] = (o) {
      calls++;
      if (o.uri.queryParameters['pageToken'] == null) {
        return {
          'messages': [
            for (var i = 0; i < 3; i++)
              {
                'name': 'spaces/s/messages/r$i',
                'createTime': '2026-11-23T0$i:30:00Z',
                'thread': {'name': 'spaces/s/threads/t1'},
                'threadReply': true,
              },
          ],
          'nextPageToken': 'older',
        };
      }
      return {
        'messages': [
          {
            'name': 'spaces/s/messages/p1',
            'createTime': '2026-11-22T00:00:00Z',
            'thread': {'name': 'spaces/s/threads/t1'},
          },
        ],
      };
    };
    final page = await datasource().messages(const ChatConversation(
        id: 'spaces/s', kind: ChatKind.space, title: 'S', threaded: true));
    expect(calls, 2);
    expect(page.messages.single.id, 'spaces/s/messages/p1');
    expect(page.messages.single.replies, hasLength(3));
  });

  test('an unthreaded chat reads one page', () async {
    var calls = 0;
    routes['/spaces/g/messages'] = (_) {
      calls++;
      return {
        'messages': <Object>[],
        'nextPageToken': 'older',
      };
    };
    final page = await datasource().messages(const ChatConversation(
        id: 'spaces/g', kind: ChatKind.group, title: 'G'));
    expect(calls, 1);
    expect(page.nextLink, 'older');
  });

  test('a GIF from Chat\'s GIF search shows as a picture', () async {
    routes['/spaces/g/messages'] = (_) => {
          'messages': [
            {
              'name': 'spaces/g/messages/1',
              'createTime': '2026-11-26T00:00:00Z',
              'sender': {'name': 'users/1', 'displayName': 'Ann'},
              'attachedGifs': [
                {'uri': 'https://media.tenor.com/a/b.gif?x=1&y=2'},
                {'uri': 'http://insecure.test/c.gif'},
              ],
            },
          ],
        };
    final page = await datasource().messages(const ChatConversation(
        id: 'spaces/g', kind: ChatKind.group, title: 'G'));
    final m = page.messages.single;
    expect(m.bodyHtml,
        '<p><img src="https://media.tenor.com/a/b.gif?x=1&amp;y=2" alt="GIF"></p>');
    expect(m.editableText, isNull);
  });

  group('videos', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('gchat_video'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('an uploaded video is a <video> tile; a Drive one links to Drive',
        () async {
      routes['/spaces/g/messages'] = (_) => {
            'messages': [
              {
                'name': 'spaces/g/messages/1',
                'createTime': '2026-11-26T00:00:00Z',
                'sender': {'name': 'users/1', 'displayName': 'Ann'},
                'attachment': [
                  {
                    'contentName': 'clip.mp4',
                    'contentType': 'video/mp4',
                    'attachmentDataRef': {'resourceName': 'R/1+='},
                  },
                  {
                    'contentName': 'drive.mp4',
                    'contentType': 'video/mp4',
                    'driveDataRef': {'driveFileId': 'D1'},
                  },
                ],
              },
            ],
          };
      final page = await datasource().messages(const ChatConversation(
          id: 'spaces/g', kind: ChatKind.group, title: 'G'));
      final m = page.messages.single;
      expect(
          m.bodyHtml,
          '<p><video src="gchat-media:R%2F1%2B%3D" title="clip.mp4"></video></p>'
          '<p><a href="https://drive.google.com/open?id=D1">drive.mp4</a></p>');
      expect(m.attachmentNames, isEmpty);
    });

    test('a video downloads from media with alt=media, named by its type',
        () async {
      routes['/media/R/1'] = (o) {
        expect(o.queryParameters['alt'], 'media');
        return ResponseBody.fromBytes([0, 0, 0, 24, 102, 116, 121, 112], 200,
            headers: {
              Headers.contentTypeHeader: ['video/quicktime'],
            });
      };
      final v = await datasource()
          .video('gchat-media:${Uri.encodeComponent('R/1')}', dir: dir.path);
      expect(v!.filePath, '${dir.path}/video.mov');
      expect(File(v.filePath!).lengthSync(), 8);
      expect(File('${dir.path}/video.part').existsSync(), isFalse);
    });

    test('an error page is not a video', () async {
      routes['/media/R'] = (_) => ResponseBody.fromString('<html>', 200,
          headers: {
            Headers.contentTypeHeader: ['text/html'],
          });
      await expectLater(
          datasource().video('gchat-media:R', dir: dir.path),
          throwsA(isA<ServerException>()));
    });

    test('only its own references', () async {
      expect(
          await datasource().video('https://x.test/a.mp4', dir: dir.path),
          isNull);
      expect(requests, isEmpty);
    });
  });

  group('files', () {
    test('an uploaded file is a ChatFile; a Drive file a link; neither a name',
        () async {
      routes['/spaces/g/messages'] = (_) => {
            'messages': [
              {
                'name': 'spaces/g/messages/1',
                'createTime': '2026-12-09T00:00:00Z',
                'sender': {'name': 'users/1', 'displayName': 'Sophie'},
                'attachment': [
                  {
                    'contentName': 'Report.pdf',
                    'contentType': 'application/pdf',
                    'source': 'UPLOADED_CONTENT',
                    'attachmentDataRef': {'resourceName': 'R/2+='},
                  },
                  {
                    'contentName': 'Plan <v2>.docx',
                    'contentType': 'application/vnd.google-apps.document',
                    'source': 'DRIVE_FILE',
                    'driveDataRef': {'driveFileId': 'Dx_9-a'},
                  },
                  {
                    'contentName': 'odd.bin',
                    'driveDataRef': {'driveFileId': 'bad"id'},
                  },
                ],
              },
            ],
          };
      final page = await datasource().messages(const ChatConversation(
          id: 'spaces/g', kind: ChatKind.group, title: 'G'));
      final m = page.messages.single;
      expect(m.files, [
        const ChatFile(
            name: 'Report.pdf',
            src: 'gchat-media:R%2F2%2B%3D',
            mimeType: 'application/pdf'),
      ]);
      expect(m.bodyHtml,
          '<p><a href="https://drive.google.com/open?id=Dx_9-a">'
          'Plan &lt;v2&gt;.docx</a></p>');
      expect(m.attachmentNames, ['odd.bin']);
    });

    test('a file downloads from media with alt=media', () async {
      routes['/media/R/2'] = (o) {
        expect(o.queryParameters['alt'], 'media');
        return ResponseBody.fromBytes([37, 80, 68, 70], 200, headers: {
          Headers.contentTypeHeader: ['application/pdf'],
        });
      };
      final bytes = await datasource()
          .file('gchat-media:${Uri.encodeComponent('R/2')}');
      expect(bytes, [37, 80, 68, 70]);
    });

    test('an error page or a refusal is not the file', () async {
      routes['/media/H'] = (_) => ResponseBody.fromString('<html>', 200,
          headers: {
            Headers.contentTypeHeader: ['text/html'],
          });
      routes['/media/F'] = (_) => 403;
      await expectLater(datasource().file('gchat-media:H'),
          throwsA(isA<ServerException>()));
      await expectLater(datasource().file('gchat-media:F'),
          throwsA(isA<ServerException>()));
    });

    test('only its own references', () async {
      expect(await datasource().file('https://x.test/a.pdf'), isNull);
      expect(requests, isEmpty);
    });
  });

  test('a reply goes to the post\'s thread', () async {
    routes['/spaces/s/messages'] = (o) {
      return {
        'name': 'spaces/s/messages/r2',
        'createTime': '2026-11-23T03:00:00Z',
        'text': (o.data as Map)['text'],
      };
    };
    final post = ChatMessage(
      id: 'spaces/s/messages/p1',
      createdAt: DateTime(2026),
      senderName: 'Ann',
      bodyHtml: '',
      threadId: 'spaces/s/threads/t1',
    );
    await datasource().send(
        const ChatConversation(
            id: 'spaces/s', kind: ChatKind.space, title: 'S', threaded: true),
        'ok',
        replyTo: post);
    final r = requests.single;
    expect((r.data as Map)['thread'], {'name': 'spaces/s/threads/t1'});
    expect(r.uri.queryParameters['messageReplyOption'],
        'REPLY_MESSAGE_FALLBACK_TO_NEW_THREAD');
  });

  test('a thread\'s replies are read by thread name, without the post',
      () async {
    routes['/spaces/s/messages'] = (o) {
      expect(o.uri.queryParameters['filter'],
          'thread.name = spaces/s/threads/t1');
      return {
        'messages': [
          {'name': 'spaces/s/messages/p1', 'createTime': '2026-11-23T01:00:00Z'},
          {'name': 'spaces/s/messages/r1', 'createTime': '2026-11-23T02:00:00Z'},
        ],
      };
    };
    final replies = await datasource().replies(
      const ChatConversation(
          id: 'spaces/s', kind: ChatKind.space, title: 'S', threaded: true),
      ChatMessage(
        id: 'spaces/s/messages/p1',
        createdAt: DateTime(2026),
        senderName: '',
        bodyHtml: '',
        threadId: 'spaces/s/threads/t1',
      ),
    );
    expect(replies.map((m) => m.id), ['spaces/s/messages/r1']);
  });

  test('a project without a Chat app says so in words', () async {
    routes['/spaces'] = (_) => 'Google Chat app not found. To create a Chat app, '
        'you must turn on the Chat API and configure the app.';
    await expectLater(
      datasource().listChats(),
      throwsA(isA<ServerException>().having(
          (e) => e.message, 'message', contains('not set up for NightMail'))),
    );
  });

  test('text is escaped before Chat markup is styled', () {
    expect(GoogleChatDatasource.chatTextToHtml('a <b> & *c*\nd'),
        'a &lt;b&gt; &amp; <b>c</b><br>d');
    expect(GoogleChatDatasource.chatTextToHtml('see https://x.example/a'),
        'see <a href="https://x.example/a">https://x.example/a</a>');
    expect(GoogleChatDatasource.chatTextToHtml('snake_case_name'),
        'snake_case_name');
    // Bold italic nests either way round, as the composer's combos write it.
    expect(GoogleChatDatasource.chatTextToHtml('_*x*_ *_y_*'),
        '<i><b>x</b></i> <b><i>y</i></b>');
  });

  group('sending a picture', () {
    const space =
        ChatConversation(id: 'spaces/D', kind: ChatKind.oneOnOne, title: 'Ann');
    final image = ChatOutgoingFile(
      bytes: Uint8List.fromList([1, 2, 3]),
      mimeType: 'image/png',
      name: 'image.png',
    );

    test('uploads it under /upload/v1, then attaches the ref it gave',
        () async {
      routes['spaces/D/attachments:upload'] = (o) {
        expect(o.uri.toString(),
            startsWith('https://chat.googleapis.com/upload/v1/spaces/D/'));
        expect(o.queryParameters['uploadType'], 'multipart');
        final type = o.headers[Headers.contentTypeHeader] as String;
        expect(type, startsWith('multipart/related; boundary='));
        final body = o.data as Uint8List;
        final text = latin1.decode(body);
        expect(text, contains('{"filename":"image.png"}'));
        expect(text, contains('Content-Type: image/png\r\n\r\n\x01\x02\x03\r\n'));
        return {
          'attachmentDataRef': {'resourceName': 'R1'},
        };
      };
      routes['spaces/D/messages'] = (o) {
        expect(o.data, {
          'text': 'look',
          'attachment': [
            {
              'attachmentDataRef': {'resourceName': 'R1'},
            },
          ],
        });
        return {
          'name': 'spaces/D/messages/M1',
          'createTime': '2026-11-25T10:00:00Z',
          'text': 'look',
          'attachment': [
            {
              'contentType': 'image/png',
              'attachmentDataRef': {'resourceName': 'R1'},
            },
          ],
        };
      };
      final sent = await datasource().send(space, 'look', file: image);
      expect(sent.bodyHtml, contains('gchat-media:'));
    });

    test('a picture alone sends no text', () async {
      routes['spaces/D/attachments:upload'] = (_) => {
            'attachmentDataRef': {'resourceName': 'R1'},
          };
      routes['spaces/D/messages'] = (o) {
        expect((o.data as Map).containsKey('text'), isFalse);
        return {'name': 'spaces/D/messages/M1'};
      };
      await datasource().send(space, '', file: image);
    });

    test('any file is uploaded the same way, with its own type', () async {
      routes['spaces/D/attachments:upload'] = (o) {
        final text = latin1.decode(o.data as Uint8List);
        expect(text, contains('{"filename":"notes.pdf"}'));
        expect(text, contains('Content-Type: application/pdf\r\n\r\n'));
        return {
          'attachmentDataRef': {'resourceName': 'R2'},
        };
      };
      routes['spaces/D/messages'] = (_) => {'name': 'spaces/D/messages/M2'};
      expect(datasource().canSendAnyFile(space), isTrue);
      await datasource().send(space, '',
          file: ChatOutgoingFile(
              bytes: Uint8List.fromList([1, 2, 3]),
              mimeType: 'application/pdf',
              name: 'notes.pdf'));
    });
  });

  group('editing', () {
    test('patches the text alone and takes the server\'s rendering', () async {
      routes['spaces/D/messages/M1'] = (o) {
        expect(o.method, 'PATCH');
        expect(o.queryParameters['updateMask'], 'text');
        expect(o.data, {'text': 'new *one*'});
        return {
          'name': 'spaces/D/messages/M1',
          'text': 'new *one*',
          'lastUpdateTime': '2026-11-25T10:00:00Z',
          'sender': {'name': 'users/me'},
        };
      };
      final edited = await datasource().edit(
        const ChatConversation(
            id: 'spaces/D', kind: ChatKind.oneOnOne, title: 'Ann'),
        ChatMessage(
          id: 'spaces/D/messages/M1',
          createdAt: DateTime(2026),
          senderName: 'Me',
          senderUserId: 'users/me',
          bodyHtml: 'old',
          editableText: 'old',
          threadId: 'spaces/D/threads/T',
        ),
        'new *one*',
      );
      expect(edited.bodyHtml, 'new <b>one</b>');
      expect(edited.editableText, 'new *one*');
      expect(edited.editedAt, DateTime.utc(2026, 11, 25, 10).toLocal());
      expect(edited.threadId, 'spaces/D/threads/T');
    });

    test('a delete is messages.delete of the message', () async {
      routes['spaces/D/messages/M1'] = (o) {
        expect(o.method, 'DELETE');
        return <String, dynamic>{};
      };
      await datasource().delete(
        const ChatConversation(
            id: 'spaces/D', kind: ChatKind.oneOnOne, title: 'Ann'),
        ChatMessage(
          id: 'spaces/D/messages/M1',
          createdAt: DateTime(2026),
          senderName: 'Me',
          bodyHtml: 'x',
        ),
      );
      expect(requests.single.method, 'DELETE');
    });

    test('a mention or labelled link is not offered for editing', () {
      expect(GoogleChatDatasource.editableTextOf({'text': 'a < b'}), 'a < b');
      expect(
          GoogleChatDatasource.editableTextOf({'text': 'hi <users/123>'}),
          isNull);
      expect(
          GoogleChatDatasource.editableTextOf(
              {'text': '<https://x.test|doc>'}),
          isNull);
      expect(GoogleChatDatasource.editableTextOf({'text': ''}), isNull);
      expect(
          GoogleChatDatasource.editableTextOf({
            'text': 'thanks @Ann Lee',
            'annotations': [
              {'type': 'USER_MENTION', 'startIndex': 7, 'length': 8},
            ],
          }),
          isNull,
          reason: 'a read mention is plain text with an annotation over it');
    });
  });

  group('reactions', () {
    const chat =
        ChatConversation(id: 'spaces/D', kind: ChatKind.oneOnOne, title: 'A');
    final message = ChatMessage(
      id: 'spaces/D/messages/M1',
      createdAt: DateTime(2026),
      senderName: 'Ann',
      bodyHtml: 'hi',
    );

    test('reactions.create with the emoji\'s unicode', () async {
      routes['spaces/D/messages/M1/reactions'] = (o) {
        expect(o.method, 'POST');
        expect(o.data, {
          'emoji': {'unicode': '👍'},
        });
        return {'name': 'spaces/D/messages/M1/reactions/R1'};
      };
      expect(await datasource().react(chat, message, '👍'), isTrue);
    });

    test('a repeat (409) is the user\'s reaction already there', () async {
      routes['spaces/D/messages/M1/reactions'] = (_) => 409;
      expect(await datasource().react(chat, message, '👍'), isFalse);
    });

    test('any other refusal fails', () async {
      routes['spaces/D/messages/M1/reactions'] = (_) => 400;
      await expectLater(datasource().react(chat, message, '👍'),
          throwsA(isA<ServerException>()));
    });

    test('the user\'s own is found by emoji and user, then deleted', () async {
      routes['/spaces/D/members/un@example.com'] = (_) => {
            'member': {'name': 'users/42'},
          };
      routes['spaces/D/messages/M1/reactions'] = (o) {
        expect(o.method, 'GET');
        expect(o.queryParameters['filter'],
            'emoji.unicode = "👍" AND user.name = "users/42"');
        return {
          'reactions': [
            {'name': 'spaces/D/messages/M1/reactions/R1'},
          ],
        };
      };
      routes['spaces/D/messages/M1/reactions/R1'] = (o) {
        expect(o.method, 'DELETE');
        return <String, Object?>{};
      };
      final ds = datasource(own: 'un@example.com');
      expect(await ds.unreact(chat, message, '👍'), isTrue);
      expect(requests.last.method, 'DELETE');
    });

    test('who reacted is listed by emoji, page by page', () async {
      var page = 0;
      routes['spaces/D/messages/M1/reactions'] = (o) {
        expect(o.method, 'GET');
        expect(o.queryParameters['filter'], 'emoji.unicode = "👍"');
        page++;
        return page == 1
            ? {
                'reactions': [
                  {'user': {'name': 'users/1'}},
                  {'user': {'name': 'users/2'}},
                ],
                'nextPageToken': 'p2',
              }
            : {
                'reactions': [
                  {'user': {'name': 'users/3'}},
                ],
              };
      };
      expect(await datasource().reactors(chat, message, '👍'),
          ['users/1', 'users/2', 'users/3']);
      expect(requests.last.queryParameters['pageToken'], 'p2');
    });

    test('none of the user\'s to delete says so', () async {
      routes['/spaces/D/members/un2@example.com'] = (_) => {
            'member': {'name': 'users/43'},
          };
      routes['spaces/D/messages/M1/reactions'] = (_) => <String, Object?>{};
      expect(
          await datasource(own: 'un2@example.com').unreact(chat, message, '👍'),
          isFalse);
      expect(requests.where((r) => r.method == 'DELETE'), isEmpty);
    });
  });

  test('only a threaded space threads; a DM does not', () {
    final ds = datasource();
    expect(
        ds.canThread(const ChatConversation(
            id: 'spaces/D', kind: ChatKind.oneOnOne, title: 'A')),
        isFalse);
    expect(
        ds.canThread(const ChatConversation(
            id: 'spaces/S',
            kind: ChatKind.space,
            title: 'S',
            threaded: true)),
        isTrue);
  });

  group('mentions', () {
    const space = ChatConversation(
        id: 'spaces/s', kind: ChatKind.space, title: 'S');

    test('a tag goes as <users/{id}> in the text', () async {
      routes['/spaces/s/messages'] = (o) => {
            'name': 'spaces/s/messages/m',
            'createTime': '2026-11-23T03:00:00Z',
            'text': (o.data as Map)['text'],
          };
      await datasource().send(space, 'hi @Ann Lee, a<b', mentions: const [
        ChatMember(displayName: 'Ann Lee', userId: 'users/123'),
      ]);
      expect((requests.single.data as Map)['text'], 'hi <users/123>, a<b');
    });

    test('members without a name are named from the People directory',
        () async {
      routes['/spaces/s/members'] = (_) => {
            'memberships': [
              {
                'member': {
                  'name': 'users/1',
                  'type': 'HUMAN',
                  'displayName': 'Ann Lee',
                },
              },
              {
                'member': {'name': 'users/2', 'type': 'HUMAN'},
              },
              {
                'member': {'name': 'users/app', 'type': 'BOT'},
              },
            ],
          };
      routes['/v1/people:batchGet'] = (o) {
        expect(o.uri.queryParametersAll['resourceNames'], ['people/2']);
        return {
          'responses': [
            {
              'requestedResourceName': 'people/2',
              'person': {
                'names': [
                  {'displayName': 'Bob Brown'},
                ],
              },
            },
          ],
        };
      };
      expect(await datasource().mentionable(space), const [
        ChatMember(displayName: 'Ann Lee', userId: 'users/1'),
        ChatMember(displayName: 'Bob Brown', userId: 'users/2'),
      ]);
    });
  });

  group('calls', () {
    const ann = ChatMember(displayName: 'Ann', userId: 'users/111');
    const meet = 'https://meet.google.com/abc-mnop-xyz';
    late List<String> sent;

    void meetAnswers(Object? Function() answer) {
      routes['meet.googleapis.com/v2/spaces'] = (o) => answer();
    }

    setUp(() {
      sent = [];
      routes['/spaces/DM1/messages'] = (o) {
        sent.add((o.data as Map)['text'] as String);
        return {'name': 'spaces/DM1/messages/m1'};
      };
    });

    bool onMeet(RequestOptions r) => r.uri.host == 'meet.googleapis.com';

    test('makes a meeting, sends its link into the existing DM, and returns it',
        () async {
      meetAnswers(() => {'name': 'spaces/s1', 'meetingUri': meet});
      routes['/spaces:findDirectMessage'] = (o) {
        expect(o.uri.queryParameters['name'], 'users/111');
        return {'name': 'spaces/DM1', 'spaceType': 'DIRECT_MESSAGE'};
      };
      final ds = datasource();
      expect(ds.calling, ChatCalling.meet);
      final link = await ds.callLink(
          const ChatConversation(
              id: 'spaces/G', kind: ChatKind.space, title: 'Team'),
          ann,
          video: true);
      expect(link, meet);
      expect(sent, ['Join me on Google Meet: $meet']);
      // The meeting first, so nothing is sent for one that failed.
      expect(onMeet(requests.first), isTrue);
      expect(requests.first.uri.toString(), GoogleChatDatasource.meetSpacesUrl);
    });

    test('with no DM yet, sets one up and sends the link there', () async {
      meetAnswers(() => {'meetingUri': meet});
      routes['/spaces:findDirectMessage'] = (_) => 404;
      routes['/spaces:setup'] = (o) {
        expect(jsonEncode(o.data), contains('users/111'));
        return {'name': 'spaces/DM1', 'spaceType': 'DIRECT_MESSAGE'};
      };
      await datasource().callLink(
          const ChatConversation(
              id: 'spaces/G', kind: ChatKind.group, title: 'Group'),
          ann,
          video: false);
      expect(sent, hasLength(1));
    });

    test('in the DM itself, sends it there without looking it up', () async {
      meetAnswers(() => {'meetingUri': meet});
      await datasource().callLink(
          const ChatConversation(
              id: 'spaces/DM1', kind: ChatKind.oneOnOne, title: 'Ann'),
          ann,
          video: false);
      expect(sent, hasLength(1));
      expect(requests.where((r) => r.uri.path.contains('findDirectMessage')),
          isEmpty);
    });

    test('a meeting Google would not make sends nothing; an API that is off '
        'reads as setup', () async {
      meetAnswers(() =>
          'Google Meet REST API has not been used in project 123 before or '
          'it is disabled.');
      await expectLater(
        datasource().callLink(
            const ChatConversation(
                id: 'spaces/DM1', kind: ChatKind.oneOnOne, title: 'Ann'),
            ann,
            video: false),
        throwsA(isA<ServerException>().having(
            (e) => e.message, 'message', contains('Meet API enabled'))),
      );
      expect(sent, isEmpty);
    });

    test('a link that cannot be sent fails the call', () async {
      meetAnswers(() => {'meetingUri': meet});
      routes['/spaces/DM1/messages'] = (_) => 500;
      await expectLater(
        datasource().callLink(
            const ChatConversation(
                id: 'spaces/DM1', kind: ChatKind.oneOnOne, title: 'Ann'),
            ann,
            video: false),
        throwsA(isA<ServerException>()),
      );
    });
  });

  group('members', () {
    const space =
        ChatConversation(id: 'spaces/S', kind: ChatKind.space, title: 'Team');
    const group =
        ChatConversation(id: 'spaces/G', kind: ChatKind.group, title: 'Ann, Bo');

    test('a space and a group chat, never a DM', () {
      final ds = datasource();
      expect(ds.canManageMembers(space), isTrue);
      expect(ds.canManageMembers(group), isTrue);
      expect(
          ds.canManageMembers(const ChatConversation(
              id: 'spaces/D', kind: ChatKind.oneOnOne, title: 'Ann')),
          isFalse);
    });

    test('listed under their membership names, the user marked', () async {
      routes['/members/me@example.com'] = (_) => {
            'member': {'name': 'users/1'},
          };
      routes['/spaces/G/members'] = (_) => {
            'memberships': [
              {
                'name': 'spaces/G/members/1',
                'member': {
                  'name': 'users/1',
                  'type': 'HUMAN',
                  'displayName': 'Me'
                },
              },
              {
                'name': 'spaces/G/members/2',
                'member': {
                  'name': 'users/2',
                  'type': 'HUMAN',
                  'displayName': 'Ann'
                },
              },
              {
                'name': 'spaces/G/members/bot',
                'member': {'name': 'users/bot', 'type': 'BOT'},
              },
            ],
          };
      final roster = await datasource().members(group);
      expect(roster.teamWide, isFalse);
      expect(roster.members.map((m) => m.id),
          ['spaces/G/members/1', 'spaces/G/members/2']);
      expect(roster.members.first.isYou, isTrue);
    });

    test('added by address, removed by membership name', () async {
      routes['/spaces/S/members'] = (o) {
        expect(o.method, 'POST');
        expect(o.data, {
          'member': {'name': 'users/ann@example.com', 'type': 'HUMAN'},
        });
        return {
          'name': 'spaces/S/members/2',
          'member': {'name': 'users/2', 'type': 'HUMAN'},
        };
      };
      final added = await datasource().addMember(space, ' Ann@Example.com ');
      expect(added.id, 'spaces/S/members/2');
      routes['/spaces/S/members/2'] = (o) {
        expect(o.method, 'DELETE');
        return <String, Object?>{};
      };
      await datasource().removeMember(space, added);
      expect(requests.last.uri.path, endsWith('/spaces/S/members/2'));
    });
  });
}

const _json = {
  Headers.contentTypeHeader: [Headers.jsonContentType],
};

class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this._respond);

  final Future<ResponseBody> Function(RequestOptions) _respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _respond(options);

  @override
  void close({bool force = false}) {}
}
