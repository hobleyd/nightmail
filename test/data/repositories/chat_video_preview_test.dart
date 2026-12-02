import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/data/repositories/chat_repository_impl.dart';

/// A video is not an attachment name, so a message that is only a video
/// previews as the video's own name rather than as nothing.
void main() {
  test('the first <video> title, decoded', () {
    expect(
        ChatRepositoryImpl.videoTitleIn(
            '<p><video src="gchat-media:R" title="Tom &amp; Jo.mp4"></video></p>'
            '<video src="x" title="second.mp4"></video>'),
        'Tom & Jo.mp4');
  });

  test('no video, or one without a name, is no preview', () {
    expect(ChatRepositoryImpl.videoTitleIn('<p>hi</p>'), isNull);
    expect(ChatRepositoryImpl.videoTitleIn('<video src="x" title=""></video>'),
        isNull);
  });
}
