import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/presentation/blocs/chat/chat_unread_cubit.dart';
import 'package:nightmail/presentation/widgets/chat/chat_unread_relay.dart';

/// What the main window tells the chat window is unread survives the trip,
/// read markers included, and a system not heard yet is not "none unread".
void main() {
  test('unread conversations and their read markers round-trip', () {
    // A Slack last_read: the read message's ts, to the microsecond — one
    // cut to milliseconds sat just before it and put "New" above it.
    final marker = DateTime.fromMicrosecondsSinceEpoch(1796601186695099);
    final state = ChatUnreadState(unreadChats: {
      'slack:T1': [
        ChatConversation(
            id: 'C1',
            kind: ChatKind.space,
            title: 'general',
            unread: true,
            readUpTo: marker),
        const ChatConversation(
            id: 'D1', kind: ChatKind.oneOnOne, title: 'Ann', unread: true),
      ],
      'acct': const [],
    });
    final back = ChatUnreadRelay.decode(ChatUnreadRelay.encode(state))!;
    expect(back.keys, unorderedEquals(['slack:T1', 'acct']));
    expect(back['slack:T1']!['C1']!.microsecondsSinceEpoch,
        marker.microsecondsSinceEpoch);
    expect(back['slack:T1']!['D1'], isNull);
    expect(back['acct'], isEmpty);
  });

  test('a system not heard yet is left out, not sent as none', () {
    const state = ChatUnreadState(unreadChats: {});
    expect(ChatUnreadRelay.encode(state), isEmpty);
  });

  test('anything else is not a payload', () {
    expect(ChatUnreadRelay.decode(null), isNull);
    expect(ChatUnreadRelay.decode('x'), isNull);
  });
}
