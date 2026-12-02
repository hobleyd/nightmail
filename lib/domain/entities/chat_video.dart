import 'package:equatable/equatable.dart';

/// A video in a chat message, ready for the in-app player: either a file the
/// provider's bytes were downloaded to ([filePath]), or a short-lived,
/// pre-authenticated [streamUrl] the player fetches itself (a Teams or
/// NightMail Server file, whose `/content` redirects to one).
class ChatVideo extends Equatable {
  const ChatVideo.file(String this.filePath) : streamUrl = null;
  const ChatVideo.stream(String this.streamUrl) : filePath = null;

  final String? filePath;
  final String? streamUrl;

  @override
  List<Object?> get props => [filePath, streamUrl];
}

/// Bytes of a video download so far, and the whole when the server said.
typedef ChatVideoProgress = void Function(int received, int? total);
