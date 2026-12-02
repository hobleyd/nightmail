import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../../core/error/exceptions.dart';
import '../../../domain/entities/chat_video.dart';
import 'chat_video_relay.dart';

/// The largest chat video downloaded for the in-app player. Beyond it the
/// player offers the provider's own page instead.
const maxChatVideoBytes = 1024 * 1024 * 1024;

/// Plays [url] without downloading it when it can: on desktop, an upstream
/// that answers a byte range (206) is streamed through [ChatVideoRelay], which
/// adds [client]'s credentials to every request the webview makes. Anything
/// else — no range support, a relay that cannot bind, mobile (whose webviews
/// would need cleartext-loopback exceptions) — is downloaded as before.
Future<ChatVideo> streamOrDownloadChatVideo(
  Future<Dio> Function() client,
  String url, {
  required String dir,
  Map<String, dynamic>? query,
  String? name,
  ChatVideoProgress? onProgress,
  Future<void>? cancelled,
  @visibleForTesting bool? relay,
}) async {
  final dio = await client();
  final useRelay = relay ??
      (!kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux));
  if (useRelay) {
    final type = await _servesRanges(dio, url, query);
    if (type != null) {
      try {
        final ext = videoExtension(type: type, name: name);
        return ChatVideo.stream(await ChatVideoRelay.instance.register(
          client: client,
          url: url,
          query: query,
          extension: ext,
          contentType: videoMimeType(ext),
          until: cancelled ?? Completer<void>().future,
        ));
      } catch (e) {
        debugPrint('[ChatVideo] relay unavailable, downloading: $e');
      }
    }
  }
  return downloadChatVideo(dio, url,
      dir: dir,
      query: query,
      name: name,
      onProgress: onProgress,
      cancelled: cancelled);
}

/// The content type when [url] answers `Range: bytes=0-1` with 206, else
/// null. Only the two bytes are read.
Future<String?> _servesRanges(
    Dio dio, String url, Map<String, dynamic>? query) async {
  final cancel = CancelToken();
  try {
    final r = await dio.get<ResponseBody>(
      url,
      queryParameters: query,
      cancelToken: cancel,
      options: Options(
        responseType: ResponseType.stream,
        headers: {
          'Accept': 'video/*,*/*;q=0.8',
          HttpHeaders.rangeHeader: 'bytes=0-1',
        },
      ),
    );
    final type =
        (r.headers.value(Headers.contentTypeHeader) ?? '').toLowerCase();
    final ok = r.statusCode == 206 &&
        !type.startsWith('text/') &&
        !type.contains('json');
    if (!cancel.isCancelled) cancel.cancel('probed');
    return ok ? type : null;
  } catch (_) {
    // The download reports whatever is wrong, with its own status.
    return null;
  }
}

/// The type a webview needs to hear for a file of [extension].
String videoMimeType(String extension) => switch (extension) {
      'mov' => 'video/quicktime',
      'webm' => 'video/webm',
      'm4v' => 'video/x-m4v',
      'ogv' => 'video/ogg',
      _ => 'video/mp4',
    };

/// Downloads the video at [url] with [dio] (the caller's choice decides the
/// credentials, as for images) into [dir], streaming to disk — a video is
/// never held in memory — and names the file by its type, which is how a
/// webview loading it from a file URL knows what it is.
///
/// An answer that is plainly not a video (HTML, JSON, text: a sign-in page or
/// an error) is refused. Google's media download serves an upload as a binary
/// blob, so anything else counts. [cancelled] completing abandons the
/// download; the partial file is left for the caller's directory clean-up.
Future<ChatVideo> downloadChatVideo(
  Dio dio,
  String url, {
  required String dir,
  Map<String, dynamic>? query,
  String? name,
  ChatVideoProgress? onProgress,
  Future<void>? cancelled,
}) async {
  final cancel = CancelToken();
  cancelled?.whenComplete(() {
    if (!cancel.isCancelled) cancel.cancel('closed');
  });
  final partial = '$dir/video.part';
  try {
    final r = await dio.download(
      url,
      partial,
      queryParameters: query,
      cancelToken: cancel,
      options: Options(headers: {'Accept': 'video/*,*/*;q=0.8'}),
      onReceiveProgress: (received, total) {
        final whole = total > 0 ? total : null;
        if (received > maxChatVideoBytes ||
            (whole != null && whole > maxChatVideoBytes)) {
          cancel.cancel('too large');
          return;
        }
        onProgress?.call(received, whole);
      },
    );
    final type =
        (r.headers.value(Headers.contentTypeHeader) ?? '').toLowerCase();
    if (type.startsWith('text/') || type.contains('json')) {
      debugPrint('[ChatVideo] ${r.requestOptions.uri.host} ${r.statusCode} '
          '"$type": not a video');
      throw const ServerException(message: 'That is not a video');
    }
    final file = '$dir/video.${videoExtension(type: type, name: name)}';
    await File(partial).rename(file);
    return ChatVideo.file(file);
  } on DioException catch (e) {
    if (CancelToken.isCancel(e)) {
      throw ServerException(
          message: e.error == 'too large'
              ? 'The video is too large to play here'
              : 'Cancelled');
    }
    debugPrint('[ChatVideo] ${e.requestOptions.uri.host} '
        '${e.response?.statusCode ?? e.type.name}');
    final status = e.response?.statusCode;
    if (status == null) {
      throw NetworkException(message: e.message ?? 'Network error');
    }
    throw ServerException(
        message: 'The video could not be fetched (HTTP $status)',
        statusCode: status);
  }
}

/// A file extension a webview will recognise: from the content type when it
/// names a video, else from the file's own [name], else `mp4`.
@visibleForTesting
String videoExtension({String type = '', String? name}) {
  const byType = {
    'video/mp4': 'mp4',
    'video/quicktime': 'mov',
    'video/webm': 'webm',
    'video/x-m4v': 'm4v',
    'video/ogg': 'ogv',
  };
  final mime = type.split(';').first.trim();
  if (byType[mime] case final String ext) return ext;
  final dot = name?.lastIndexOf('.') ?? -1;
  if (dot > 0) {
    final ext = name!.substring(dot + 1).toLowerCase();
    if (RegExp(r'^[a-z0-9]{2,4}$').hasMatch(ext)) return ext;
  }
  return 'mp4';
}

/// File extensions treated as a playable video when a provider sends only a
/// file name (a Teams reference attachment).
const chatVideoExtensions = {'mp4', 'mov', 'm4v', 'webm'};

/// Whether [name]'s extension is one of [chatVideoExtensions].
bool isChatVideoName(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 &&
      chatVideoExtensions.contains(name.substring(dot + 1).toLowerCase());
}
