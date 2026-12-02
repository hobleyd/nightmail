import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../../core/error/exceptions.dart';
import '../../../domain/entities/chat_video.dart';

/// The largest chat video downloaded for the in-app player. Beyond it the
/// player offers the provider's own page instead.
const maxChatVideoBytes = 1024 * 1024 * 1024;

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
