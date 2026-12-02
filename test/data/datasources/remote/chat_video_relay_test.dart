import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/data/datasources/remote/chat_video_relay.dart';
import 'package:nightmail/data/datasources/remote/chat_videos.dart';

/// A chat video streams to the player through a loopback relay that adds the
/// provider's credentials, instead of being downloaded first — when the
/// provider answers byte ranges. Otherwise it is downloaded as before.
void main() {
  final video = Uint8List.fromList(List.generate(64, (i) => i));
  late List<RequestOptions> upstream;
  late Directory dir;
  late Completer<void> closed;

  /// A provider that serves [video], honouring `Range` when [ranges].
  Dio provider(String token, {bool ranges = true}) => Dio(BaseOptions(
        headers: {'Authorization': 'Bearer $token'},
      ))
        ..httpClientAdapter = _Stub((o) async {
          upstream.add(o);
          final range = o.headers[HttpHeaders.rangeHeader] as String?;
          final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range ?? '');
          if (!ranges || m == null) {
            return ResponseBody.fromBytes(video, 200, headers: {
              Headers.contentTypeHeader: ['application/octet-stream'],
              Headers.contentLengthHeader: ['${video.length}'],
            });
          }
          final start = int.parse(m[1]!);
          final end = m[2]!.isEmpty ? video.length - 1 : int.parse(m[2]!);
          return ResponseBody.fromBytes(video.sublist(start, end + 1), 206,
              headers: {
                Headers.contentTypeHeader: ['application/octet-stream'],
                Headers.contentLengthHeader: ['${end - start + 1}'],
                HttpHeaders.contentRangeHeader: [
                  'bytes $start-$end/${video.length}'
                ],
                HttpHeaders.acceptRangesHeader: ['bytes'],
              });
        });

  Future<HttpClientResponse> get(String url,
      {String? range, String method = 'GET'}) async {
    final client = HttpClient();
    final req = await client.openUrl(method, Uri.parse(url));
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    final res = await req.close();
    client.close();
    return res;
  }

  setUp(() {
    upstream = [];
    dir = Directory.systemTemp.createTempSync('relay');
    closed = Completer<void>();
  });
  tearDown(() {
    if (!closed.isCompleted) closed.complete();
    dir.deleteSync(recursive: true);
  });

  test('a provider that answers ranges is streamed, not downloaded, with a '
      'fresh client per request', () async {
    var n = 0;
    final v = await streamOrDownloadChatVideo(
      () async => provider('t${++n}'),
      'https://files.example/clip.mov',
      dir: dir.path,
      name: 'clip.mov',
      cancelled: closed.future,
      relay: true,
    );
    expect(v.filePath, isNull);
    expect(v.streamUrl, matches(RegExp(r'^http://127\.0\.0\.1:\d+/[0-9a-f]{64}/video\.mov$')));
    expect(dir.listSync(), isEmpty, reason: 'nothing written to disk');

    final res = await get(v.streamUrl!, range: 'bytes=2-5');
    expect(res.statusCode, 206);
    expect(await res.expand((c) => c).toList(), [2, 3, 4, 5]);
    expect(res.headers.value(HttpHeaders.contentRangeHeader), 'bytes 2-5/64');
    expect(res.headers.contentType?.mimeType, 'video/quicktime',
        reason: 'a generic upstream type is named by the file');
    expect(upstream.last.headers[HttpHeaders.rangeHeader], 'bytes=2-5');
    expect(upstream.last.headers['Authorization'], 'Bearer t2',
        reason: 'the client is asked for again, so a refreshed token is used');
  });

  test('only its own paths, only GET, and only while the player is open',
      () async {
    final v = await streamOrDownloadChatVideo(
      () async => provider('t'),
      'https://files.example/clip.mp4',
      dir: dir.path,
      cancelled: closed.future,
      relay: true,
    );
    final url = Uri.parse(v.streamUrl!);
    final other = url.replace(pathSegments: ['0' * 64, 'video.mp4']);
    expect((await get(other.toString())).statusCode, 404);
    expect((await get(v.streamUrl!, method: 'POST')).statusCode, 405);
    final before = ChatVideoRelay.instance.routeCount;

    closed.complete();
    await Future<void>.delayed(Duration.zero);
    expect(ChatVideoRelay.instance.routeCount, before - 1);
    expect((await get(v.streamUrl!)).statusCode, 404);
  });

  test('a provider that ignores ranges is downloaded as before', () async {
    final v = await streamOrDownloadChatVideo(
      () async => provider('t', ranges: false),
      'https://files.example/clip.mp4',
      dir: dir.path,
      cancelled: closed.future,
      relay: true,
    );
    expect(v.streamUrl, isNull);
    expect(File(v.filePath!).readAsBytesSync(), video);
  });

  test('off desktop the relay is not used', () async {
    final v = await streamOrDownloadChatVideo(
      () async => provider('t'),
      'https://files.example/clip.mp4',
      dir: dir.path,
      cancelled: closed.future,
      relay: false,
    );
    expect(v.filePath, isNotNull);
  });
}

class _Stub implements HttpClientAdapter {
  _Stub(this._respond);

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
