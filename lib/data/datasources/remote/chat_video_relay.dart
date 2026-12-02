import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// Streams a provider's video to the player's webview without downloading it
/// first: a `<video>` cannot send the token Slack's and Google's file URLs
/// need, so the page asks this loopback server instead, which forwards each
/// request — `Range` included — through the provider's own authenticated
/// client and pipes the answer straight back.
///
/// - **Loopback only**, on a port the OS picks, one per isolate (the chat
///   window has its own). Release macOS builds already carry
///   `network.server` for the Gmail sign-in listener.
/// - **Each video is an unguessable path** (`/{32 random bytes}/video.ext`),
///   GET only, and forgotten when its player closes — nothing else on the
///   machine can ask for it, and nothing outlives the player.
/// - **The client is asked for on every request**, so a token refreshed
///   while the video plays is the one used.
/// - **Ranges are the point.** WebKit opens with `bytes=0-1` and seeks with
///   more; an upstream that does not answer 206 is never registered here
///   (`streamOrDownloadChatVideo` downloads it instead).
class ChatVideoRelay {
  ChatVideoRelay._();

  /// This isolate's relay.
  static final instance = ChatVideoRelay._();

  Future<HttpServer>? _server;
  final _routes = <String, _Route>{};
  final _random = Random.secure();

  /// Serves [url] (with [query]) at a new loopback URL until [until]
  /// completes. [client] supplies the authenticated Dio for each request;
  /// [contentType] stands in when the provider labels the bytes generically
  /// (Google's `application/octet-stream`), since WebKit types a stream by
  /// its header.
  Future<String> register({
    required Future<Dio> Function() client,
    required String url,
    Map<String, dynamic>? query,
    required String extension,
    required String contentType,
    required Future<void> until,
  }) async {
    final server = await (_server ??= _bind());
    final token = List.generate(32, (_) => _random.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    _routes[token] = _Route(client, url, query, contentType);
    unawaited(until.whenComplete(() => _routes.remove(token)));
    return 'http://127.0.0.1:${server.port}/$token/video.$extension';
  }

  @visibleForTesting
  int get routeCount => _routes.length;

  Future<HttpServer> _bind() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(_serve, onError: (Object e) {
        debugPrint('[ChatVideo] relay: $e');
      });
      return server;
    } catch (e) {
      _server = null;
      rethrow;
    }
  }

  Future<void> _serve(HttpRequest req) async {
    final res = req.response;
    final segments = req.uri.pathSegments;
    final route = segments.length == 2 ? _routes[segments.first] : null;
    if (route == null || req.method != 'GET') {
      res.statusCode = route == null ? 404 : 405;
      await res.close();
      return;
    }
    final cancel = CancelToken();
    try {
      final dio = await route.client();
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final up = await dio.get<ResponseBody>(
        route.url,
        queryParameters: route.query,
        cancelToken: cancel,
        options: Options(
          responseType: ResponseType.stream,
          headers: {
            'Accept': 'video/*,*/*;q=0.8',
            if (range != null) HttpHeaders.rangeHeader: range,
          },
          validateStatus: (s) => s != null && s < 500,
        ),
      );
      res.statusCode = up.statusCode ?? 502;
      final type = up.headers.value(Headers.contentTypeHeader) ?? '';
      res.headers.set(HttpHeaders.contentTypeHeader,
          type.startsWith('video/') ? type : route.contentType);
      for (final h in const [
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final v = up.headers.value(h);
        if (v != null) res.headers.set(h, v);
      }
      final body = up.data;
      if (body != null) await res.addStream(body.stream);
      await res.close();
    } catch (e) {
      // The webview hung up (a seek, or the player closed): stop the
      // upstream too rather than draining a video nobody is watching.
      if (!cancel.isCancelled) cancel.cancel('client gone');
      if (e is DioException && !CancelToken.isCancel(e)) {
        debugPrint('[ChatVideo] relay ${e.requestOptions.uri.host} '
            '${e.response?.statusCode ?? e.type.name}');
      }
      try {
        res.statusCode = HttpStatus.badGateway;
      } catch (_) {
        // Headers already sent.
      }
      try {
        await res.close();
      } catch (_) {}
    }
  }
}

class _Route {
  const _Route(this.client, this.url, this.query, this.contentType);

  final Future<Dio> Function() client;
  final String url;
  final Map<String, dynamic>? query;
  final String contentType;
}
