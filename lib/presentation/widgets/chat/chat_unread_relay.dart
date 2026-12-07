import 'dart:async';
import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../core/platform/window_utils.dart';
import '../../blocs/chat/chat_unread_cubit.dart';
import 'chat_window_target.dart';

/// Gives the chat window the main window's unread conversations, so its list
/// bolds what the Chat pane lists as unread.
///
/// Each window is its own isolate with its own unread poll, and Slack's
/// covers a few conversations a poll (`SlackChatDatasource.listRecentChats`)
/// — the main window has polled since launch, a chat window opened a minute
/// ago knew a fraction of the unread channels the pane listed. So the main
/// window's [ChatUnreadCubit] is the answer for every system it polls: the
/// chat window pulls it once over a [ChannelMode.unidirectional] channel (as
/// `ChatConsentChannel` does) and the main window pushes every change
/// through the chat window's method handler (as [ChatWindowTarget.openMethod]
/// is). The payload is `{sourceId: {key: readUpTo µs or null}}` — microseconds, as
/// a Slack `last_read` is the read message's own ts to the microsecond.
abstract final class ChatUnreadRelay {
  static const _channel = WindowMethodChannel(
    'au.com.sharpblue.nightmail/chat_unread',
    mode: ChannelMode.unidirectional,
  );

  /// Main window → chat window: the unread conversations changed.
  static const method = 'chatUnread';
  static const _snapshotMethod = 'chatUnreadSnapshot';

  static StreamSubscription<void>? _pushing;

  /// What the open chat window last had, pushed or pulled, so an unchanged
  /// state is not sent again. Forgotten when no window is open: a new one
  /// pulls, and an equal state after that must still reach it.
  static String? _lastPushed;

  /// Main window only: answers the chat window's pull and pushes each
  /// change to an open one. Safe to call repeatedly.
  static void serve(ChatUnreadCubit cubit) {
    if (!AppWindow.isMain || _pushing != null) return;
    _pushing = cubit.stream.listen((s) => unawaited(_push(s)));
    unawaited(() async {
      try {
        await _channel.setMethodCallHandler((MethodCall call) async =>
            call.method == _snapshotMethod ? _snapshot(cubit.state) : null);
      } catch (e) {
        // The chat window falls back to its own poll.
        debugPrint('[Chat] unread relay unavailable: $e');
      }
    }());
  }

  static Map<String, Map<String, int?>> _snapshot(ChatUnreadState state) {
    final payload = encode(state);
    _lastPushed = jsonEncode(payload);
    return payload;
  }

  static Future<void> _push(ChatUnreadState state) async {
    final payload = encode(state);
    final json = jsonEncode(payload);
    if (json == _lastPushed) return;
    try {
      final window = await findSubWindow(ChatWindowTarget.windowType);
      if (window == null) {
        _lastPushed = null;
        return;
      }
      await window.invokeMethod<void>(method, payload);
      _lastPushed = json;
    } catch (e) {
      debugPrint('[Chat] could not pass unread on: $e');
    }
  }

  /// Chat window only: the main window's unread conversations, or null
  /// when it cannot be reached.
  static Future<Map<String, Map<String, DateTime?>>?> pull() async {
    try {
      return decode(await _channel
          .invokeMethod<Object?>(_snapshotMethod)
          .timeout(const Duration(seconds: 2)));
    } catch (e) {
      debugPrint('[Chat] could not read the main window\'s unread: $e');
      return null;
    }
  }

  /// Only systems whose unread chats have been heard: one missing from
  /// [ChatUnreadState.unreadChats] is not known yet, which is not "none".
  @visibleForTesting
  static Map<String, Map<String, int?>> encode(ChatUnreadState state) => {
        for (final MapEntry(key: id, value: chats)
            in state.unreadChats.entries)
          id: {
            for (final c in chats) c.key: c.readUpTo?.microsecondsSinceEpoch,
          },
      };

  /// [encode]'s payload back; null when it is not one.
  static Map<String, Map<String, DateTime?>>? decode(Object? payload) {
    if (payload is! Map) return null;
    final out = <String, Map<String, DateTime?>>{};
    for (final MapEntry(key: id, value: chats) in payload.entries) {
      if (id is! String || chats is! Map) continue;
      out[id] = {
        for (final MapEntry(key: key, value: us) in chats.entries)
          if (key is String)
            key: us is int
                ? DateTime.fromMicrosecondsSinceEpoch(us, isUtc: true)
                : null,
      };
    }
    return out;
  }
}
