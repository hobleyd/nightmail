import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;

import '../../core/platform/platform.dart';
import '../../core/platform/window_utils.dart';
import '../../core/settings/app_settings.dart';
import '../../domain/entities/chat.dart';
import 'notification_service.dart';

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

/// Which conversations are on screen, so a notification is not raised for
/// the chat the user is reading — the unread poll can see a message before
/// the open conversation's own poll marks it read (and on a NightMail Server
/// the change stream makes that the usual order).
///
/// Each isolate records its own ([open], from `ChatConversationCubit`); the
/// main window asks the chat window for its share ([everywhere]) rather than
/// being told, so a window that closed cannot leave a stale answer behind.
abstract final class ChatViewing {
  static final Map<Object, String> _open = {};

  /// What the chat window answers [everywhere] with.
  static const windowMethod = 'chatViewing';

  static void open(Object owner, String sourceId, String conversationKey) =>
      _open[owner] = ChatMutes.keyOf(sourceId, conversationKey);

  static void close(Object owner) => _open.remove(owner);

  /// What this isolate shows, as `sourceId|key` — nothing while the app is
  /// not in front.
  static Set<String> here() {
    final s = WidgetsBinding.instance.lifecycleState;
    if (s != null && s != AppLifecycleState.resumed) return const {};
    return {..._open.values};
  }

  /// [here], and what the chat window shows.
  static Future<Set<String>> everywhere() async {
    final shown = here();
    if (kIsWeb ||
        !AppWindow.isMain ||
        !(Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
      return shown;
    }
    try {
      final window = await findSubWindow(windowType);
      final answer = await window
          ?.invokeMethod<List<Object?>>(windowMethod)
          .timeout(const Duration(seconds: 1));
      return {...shown, ...?answer?.whereType<String>()};
    } catch (_) {
      return shown; // Closed meanwhile, or busy: nothing learned.
    }
  }

  /// `ChatWindowTarget.windowType` — not imported: widgets depend on this
  /// file, not the other way round.
  static const windowType = 'chat';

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

/// Decides which unread chats deserve a notification. One [poll] per check:
/// `ChatUnreadCubit` in the main window (its systems, every 60 s) and the
/// phones' background job (every account's, each wake —
/// `background_mail_service.dart`).
///
/// A chat notifies when its newest message ([ChatConversation.lastActivity],
/// the server's time) is one not seen before. What has been seen is on disk
/// ([AppSettings.loadChatNotified]), shared by the foreground and the
/// background job, so neither repeats the other, and it is never forgotten
/// when a chat drops out of a poll (read, offline, a failed listing).
///
/// A system is *seeded* — what is unread recorded, nothing announced — when
/// nothing is on record for it, and in the foreground ([seedsFirstPoll]) on
/// its first poll in this process (launch: what was unread when the app
/// opened is on screen anyway) and when it is back after a poll without it
/// (an account switched back to). A message older than the seeding
/// ([seedSlack] allowing for clock skew) never notifies, so a seeding poll
/// that failed (an empty list) does not flood on the next.
class ChatNotifier {
  ChatNotifier({
    required this._notify,
    required this._enabled,
    required this._mutes,
    required this._load,
    required this._save,
    this.seedsFirstPoll = true,
    Future<Set<String>> Function()? viewing,
    DateTime Function()? clock,
  })  : _viewing = viewing ?? ChatViewing.everywhere,
        _clock = clock ?? DateTime.now;

  factory ChatNotifier.fromServices({
    required AppSettings settings,
    required ChatMutes mutes,
    required NotificationService notifications,
    bool seedsFirstPoll = true,
  }) =>
      ChatNotifier(
        notify: (n) => showChatNotice(notifications, n),
        enabled: settings.loadChatNotifications,
        mutes: mutes,
        load: settings.loadChatNotified,
        save: settings.saveChatNotified,
        seedsFirstPoll: seedsFirstPoll,
      );

  final Future<void> Function(ChatNotice) _notify;
  final Future<bool> Function() _enabled;
  final ChatMutes _mutes;
  final Future<Map<String, Object?>> Function() _load;
  final Future<void> Function(Map<String, Object?>) _save;
  final Future<Set<String>> Function() _viewing;
  final DateTime Function() _clock;

  /// The foreground's rule; the background job, one poll per process,
  /// goes by the record on disk alone.
  final bool seedsFirstPoll;

  /// More than this many in one system in one poll is one summary.
  static const maxSingles = 3;

  /// How far before a system's seeding a message may be and still count
  /// as new — the device clock is compared with the server's.
  static const seedSlack = Duration(minutes: 2);

  /// Seen messages older than this are dropped from the record.
  static const keepSeen = Duration(days: 30);

  final _seededHere = <String>{};
  Set<String>? _polled;
  Future<void> _last = Future.value();

  /// [results] is each system asked this time with its unread chats.
  /// Polls run one after another — each reads and writes the record.
  Future<void> poll(List<(ChatSource, List<ChatConversation>)> results) {
    final run = _last.then((_) => _poll(results));
    _last = run.catchError((Object _) {});
    return run;
  }

  static String _signature(ChatConversation c) =>
      c.lastActivity?.toUtc().toIso8601String() ??
      'preview:${c.lastMessagePreview ?? ''}';

  Future<void> _poll(
      List<(ChatSource, List<ChatConversation>)> results) async {
    final record = _Record.fromJson(await _load());
    final now = _clock();
    final previous = _polled;
    _polled = {for (final (s, _) in results) s.id};
    final fresh = <(ChatSource, List<ChatConversation>)>[];
    for (final (source, unread) in results) {
      var seededAt = record.seededAt[source.id];
      final seed = seededAt == null ||
          (seedsFirstPoll && !_seededHere.contains(source.id)) ||
          (previous != null && !previous.contains(source.id));
      _seededHere.add(source.id);
      if (seed) record.seededAt[source.id] = seededAt = now;
      final news = <ChatConversation>[];
      for (final c in unread) {
        final id = ChatMutes.keyOf(source.id, c.key);
        final sig = _signature(c);
        if (record.seen[id] == sig) continue;
        record.seen[id] = sig;
        if (seed) continue;
        final at = c.lastActivity;
        if (at != null &&
            (at.isBefore(seededAt.subtract(seedSlack)) ||
                // Pruned from the record ([keepSeen]) and still unread.
                at.isBefore(now.subtract(keepSeen)))) {
          continue;
        }
        news.add(c);
      }
      if (news.isNotEmpty) fresh.add((source, news));
    }
    record.prune(now.subtract(keepSeen));
    await _save(record.toJson());
    // Every poll, so a bell showing a mute follows one made in another
    // window.
    final muted = await _mutes.reload();
    if (fresh.isEmpty || !await _enabled()) return;
    Set<String>? viewing;
    for (final (source, news) in fresh) {
      final candidates = [
        for (final c in news)
          if (!muted.contains(ChatMutes.keyOf(source.id, c.key))) c,
      ];
      if (candidates.isEmpty) continue;
      viewing ??= await _viewing();
      final due = [
        for (final c in candidates)
          if (!viewing.contains(ChatMutes.keyOf(source.id, c.key))) c,
      ];
      if (due.isEmpty) continue;
      if (due.length > maxSingles) {
        await _notify(ChatNotice(source: source, count: due.length));
        continue;
      }
      for (final c in due) {
        await _notify(ChatNotice(source: source, conversation: c));
      }
    }
  }
}

/// What [ChatNotifier] keeps on disk: when each system was seeded, and the
/// newest message seen per `sourceId|key`.
class _Record {
  _Record(this.seededAt, this.seen);

  factory _Record.fromJson(Map<String, Object?> json) {
    Map<String, String> strings(Object? m) => {
          if (m is Map)
            for (final MapEntry(:key, :value) in m.entries)
              if (key is String && value is String) key: value,
        };
    return _Record(
      {
        for (final MapEntry(:key, :value)
            in strings(json['seededAt']).entries)
          if (DateTime.tryParse(value) case final at?) key: at,
      },
      strings(json['seen']),
    );
  }

  final Map<String, DateTime> seededAt;
  final Map<String, String> seen;

  /// Drops messages seen before [before]; one that comes up again is older
  /// than [ChatNotifier.keepSeen] and stays quiet.
  void prune(DateTime before) => seen.removeWhere((_, sig) =>
      DateTime.tryParse(sig)?.isBefore(before) ?? false);

  Map<String, Object?> toJson() => {
        'seededAt': {
          for (final MapEntry(:key, :value) in seededAt.entries)
            key: value.toUtc().toIso8601String(),
        },
        'seen': seen,
      };
}

/// The chat window's target JSON (`ChatWindowTarget.toJson` delegates
/// here): a chat system and, optionally, the conversation to open. A
/// notification's tap carries it back.
Map<String, Object?> chatTargetJson(
        String sourceId, ChatConversation? conversation) =>
    {
      'source': sourceId,
      if (conversation case final c?)
        'conversation': {
          'id': c.id,
          'kind': c.kind.name,
          'title': c.title,
          'teamId': ?c.teamId,
          'teamName': ?c.teamName,
          if (c.threaded) 'threaded': true,
        },
    };

/// What a [ChatNotice] says, and where a tap on it goes.
({String id, String title, String body, Map<String, Object?> target})
    chatNotificationContent(ChatNotice notice) {
  final source = notice.source;
  final c = notice.conversation;
  // The account's own chat is the default; a Slack workspace is named, since
  // the same person can be in both.
  String withSource(String s) => source.isSlack ? '$s · ${source.label}' : s;
  if (c == null) {
    return (
      id: '${source.id}|*',
      title: withSource('New chat messages'),
      body: '${notice.count} chats have new messages',
      target: chatTargetJson(source.id, null),
    );
  }
  final name = c.isChannel && c.teamName != null
      ? '${c.teamName} › ${c.title}'
      : c.title;
  final preview = c.lastMessagePreview?.trim() ?? '';
  return (
    id: ChatMutes.keyOf(source.id, c.key),
    title: withSource(name.trim().isEmpty ? 'Chat' : name),
    body: preview.isEmpty ? 'New message' : preview,
    target: chatTargetJson(source.id, c),
  );
}

Future<void> showChatNotice(
    NotificationService service, ChatNotice notice) async {
  final content = chatNotificationContent(notice);
  await service.showChatNotification(
    id: content.id,
    group: notice.source.id,
    title: content.title,
    body: content.body,
    target: content.target,
  );
}
