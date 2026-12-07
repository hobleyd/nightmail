import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/presentation/widgets/chat/chat_panel.dart';

/// The Chat pane lists what it shows, however it was opened — a chat with
/// someone on the email, read and past its linger, used to leave the list
/// while it (and a thread open in it) still filled the pane.
void main() {
  ChatConversation chat(String id, int minute, {ChatKind? kind}) =>
      ChatConversation(
        id: id,
        kind: kind ?? ChatKind.oneOnOne,
        title: id,
        lastActivity: DateTime.utc(2026, 12, 7, 11, minute),
      );
  List<String> ids(List<ChatConversation> rows) => [for (final r in rows) r.id];

  test('unread first, then the lingering and the shown one, newest first',
      () {
    expect(
        ids(chatPaneRows(
          unread: [chat('u1', 1), chat('u2', 5)],
          recentlyRead: [chat('r1', 2)],
          shown: chat('dm', 9),
        )),
        ['u2', 'u1', 'dm', 'r1']);
  });

  test('the shown one stays once nothing else lists it', () {
    expect(
        ids(chatPaneRows(
            unread: const [],
            recentlyRead: const [],
            shown: chat('general', 3, kind: ChatKind.space))),
        ['general']);
  });

  test('never twice: unread or lingering, it is listed there', () {
    expect(
        ids(chatPaneRows(
            unread: [chat('a', 1)],
            recentlyRead: [chat('b', 2), chat('a', 1)],
            shown: chat('b', 2))),
        ['a', 'b']);
  });
}
