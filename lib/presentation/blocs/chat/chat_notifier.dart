import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;

import '../../../core/settings/app_settings.dart';
import '../../../domain/entities/chat.dart';

/// Chats and channels the user has muted: no notification for a new message
/// in them. The unread dot and bold rows are untouched — a mute is about
/// being interrupted, not about what is unread.
///
/// Kept on disk ([AppSettings.loadChatMuted]) and re-read by [reload]: the
/// chat window is its own isolate with its own instance, and the main
/// window's poll reloads before every decision, so a mute made in either
/// window holds in both.
class ChatMutes extends ChangeNotifier {
  ChatMutes({
    required this._load,
    required this._save,
  });

  factory ChatMutes.fromSettings(AppSettings settings) =>
      ChatMutes(load: settings.loadChatMuted, save: settings.saveChatMuted);

  final Future<Set<String>> Function() _load;
  final Future<void> Function(Set<String>) _save;

  Set<String> _muted = const {};

  /// What a mute is filed under: the chat system ([ChatSource.id]) and the
  /// conversation's [ChatConversation.key].
  static String keyOf(String sourceId, String conversationKey) =>
      '$sourceId|$conversationKey';

  bool isMuted(String sourceId, String conversationKey) =>
      _muted.contains(keyOf(sourceId, conversationKey));

  /// Re-reads the file; listeners hear only a change.
  Future<Set<String>> reload() async {
    final loaded = await _load();
    if (!setEquals(loaded, _muted)) {
      _muted = loaded;
      notifyListeners();
    }
    return _muted;
  }

  Future<void> setMuted(
      String sourceId, String conversationKey, bool muted) async {
    // From the file, not memory: the other window may have changed it.
    final current = {...await _load()};
    final key = keyOf(sourceId, conversationKey);
    if (muted ? !current.add(key) : !current.remove(key)) {
      await reload();
      return;
    }
    await _save(current);
    _muted = current;
    notifyListeners();
  }
}

/// Which conversations this window is showing, so a notification is not
/// raised for the chat the user is reading — the unread poll can see a
/// message before the open conversation's own poll marks it read (and on a
/// NightMail Server the change stream makes that the usual order).
///
/// Per isolate: the main window's [ChatNotifier] only knows the pane's
/// conversation, not the chat window's.
abstract final class ChatViewing {
  static final Map<Object, String> _open = {};

  static void open(Object owner, String sourceId, String conversationKey) =>
      _open[owner] = ChatMutes.keyOf(sourceId, conversationKey);

  static void close(Object owner) => _open.remove(owner);

  /// Showing it, with the app in front.
  static bool isViewing(String sourceId, String conversationKey) {
    if (!_open.containsValue(ChatMutes.keyOf(sourceId, conversationKey))) {
      return false;
    }
    final s = WidgetsBinding.instance.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  @visibleForTesting
  static void reset() => _open.clear();
}

/// One notification to raise: a single conversation, or — when more than
/// [ChatNotifier.maxSingles] lit up in one poll — a summary of the system.
class ChatNotice {
  const ChatNotice({
    required this.source,
    this.conversation,
    this.count = 1,
  });

  final ChatSource source;

  /// Null for a summary.
  final ChatConversation? conversation;
  final int count;
}

/// Decides which unread chats deserve a notification. Fed every poll's
/// unread chats per system by `ChatUnreadCubit` (main window only).
///
/// A chat notifies when its newest message ([ChatConversation.lastActivity],
/// the server's time) is one this has not seen before — never on the first
/// poll of a system (launch, an account switch, a Slack workspace connected),
/// which only records what is already unread, and never for a message older
/// than that first poll ([seedSlack] allowing for clock skew), so a first
/// poll that failed does not flood on the next. What has been seen is never
/// forgotten when a chat drops out of a poll (read, offline, a failed
/// listing), so the same message cannot notify twice.
class ChatNotifier {
  ChatNotifier({
    required this._notify,
    required this._enabled,
    required this._mutes,
    bool Function(String sourceId, String conversationKey)? isViewing,
    DateTime Function()? clock,
  })  : _isViewing = isViewing ?? ChatViewing.isViewing,
        _clock = clock ?? DateTime.now;

  final Future<void> Function(ChatNotice) _notify;
  final Future<bool> Function() _enabled;
  final ChatMutes _mutes;
  final bool Function(String, String) _isViewing;
  final DateTime Function() _clock;

  /// More than this many in one system in one poll is one summary.
  static const maxSingles = 3;

  /// How far before a system's first poll a message may be and still count
  /// as new — the device clock is compared with the server's.
  static const seedSlack = Duration(minutes: 2);

  final _firstPoll = <String, DateTime>{};

  /// The newest message last seen per `sourceId|key`.
  final _seen = <String, String>{};

  static String _signature(ChatConversation c) =>
      c.lastActivity?.toUtc().toIso8601String() ??
      'preview:${c.lastMessagePreview ?? ''}';

  Future<void> check(ChatSource source, List<ChatConversation> unread) async {
    final first = _firstPoll[source.id];
    final fresh = <ChatConversation>[];
    for (final c in unread) {
      final id = ChatMutes.keyOf(source.id, c.key);
      final sig = _signature(c);
      if (_seen[id] == sig) continue;
      _seen[id] = sig;
      if (first == null) continue;
      final at = c.lastActivity;
      if (at != null && at.isBefore(first.subtract(seedSlack))) continue;
      fresh.add(c);
    }
    _firstPoll[source.id] ??= _clock();
    if (fresh.isEmpty || !await _enabled()) return;
    final muted = await _mutes.reload();
    final due = [
      for (final c in fresh)
        if (!muted.contains(ChatMutes.keyOf(source.id, c.key)) &&
            !_isViewing(source.id, c.key))
          c,
    ];
    if (due.isEmpty) return;
    if (due.length > maxSingles) {
      await _notify(ChatNotice(source: source, count: due.length));
      return;
    }
    for (final c in due) {
      await _notify(ChatNotice(source: source, conversation: c));
    }
  }
}
