import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../core/error/failures.dart';
import '../../../core/settings/app_settings.dart';
import '../../../domain/entities/chat.dart';
import '../../../domain/repositories/chat_repository.dart';

class ChatListState extends Equatable {
  const ChatListState({
    this.accountId,
    this.access,
    this.conversations = const [],
    this.loading = false,
    this.error,
    this.unavailable = false,
    this.selectedKey,
    this.query = '',
    this.results,
    this.searching = false,
    this.sortByName = false,
    this.unreadKnown = false,
    this.unreadBySource = const {},
    this.keptKeys = const {},
    this.heldKeys = const {},
    this.heldOrder = const [],
  });

  final String? accountId;
  final ChatAccess? access;

  /// Newest activity first, chats and channels together.
  final List<ChatConversation> conversations;
  final bool loading;
  final String? error;
  final bool unavailable;
  final String? selectedKey;

  final String query;

  /// Null when no search has run; empty when one found nothing.
  final List<ChatSearchHit>? results;
  final bool searching;

  /// Each section A–Z rather than newest activity first.
  final bool sortByName;

  /// Whether this system's unread state has been heard yet — from the main
  /// window or this window's own poll. Until then "nothing unread" is not
  /// known, only nothing said.
  final bool unreadKnown;

  /// How many conversations are unread in each system this window knows
  /// about — the one shown, and every one the main window relays — for the
  /// picker's dots, as the Chat pane's dropdown has them.
  final Map<String, int> unreadBySource;

  int unreadIn(String sourceId) => unreadBySource[sourceId] ?? 0;

  /// Every conversation this window has listed as unread, or opened, in
  /// this system today — switching to another system and back keeps them.
  /// Reading one does not take it off the window's unread sections; one
  /// last unread or open before today goes when the window is next focused
  /// ([ChatListCubit.windowFocused]), so a window left open overnight does
  /// not start the day on yesterday's chats.
  final Set<String> keptKeys;

  /// Every conversation that has sat in a list's unread group since the
  /// window was last focused — unread, or open — held there until it loses
  /// focus. Reading the second of two unread channels would otherwise drop
  /// the first (no longer unread, no longer open) to the read ones, and the
  /// rows under the pointer move. Released on blur, when nobody is
  /// pointing ([ChatListCubit.windowBlurred]).
  final Set<String> heldKeys;

  /// The order the unread group had, kept while the window has focus — empty
  /// when it has not. Opening a Slack channel reads its messages, thread
  /// replies included, and a reply newer than the activity looked up at load
  /// moved the channel up past the one above it, under the pointer. A
  /// conversation that joins the group takes its place by activity.
  final List<String> heldOrder;

  /// What a section collapsed to its unread conversations shows: those
  /// unread, the open one, and any read here since the system loaded
  /// ([keptKeys]) — in [list]'s order, which has the unread ones first.
  List<ChatConversation> unreadOnly(List<ChatConversation> list) => [
        for (final c in list)
          if (c.unread || c.key == selectedKey || keptKeys.contains(c.key)) c,
      ];

  /// Whether [c] sits in a list's unread group: unread, or the open one —
  /// opening an unread conversation reads it, and it should not jump away
  /// from under the click — or either since the window was focused
  /// ([heldKeys]). It drops back once the window loses focus.
  bool _ranksUnread(ChatConversation c) =>
      c.unread || c.key == selectedKey || heldKeys.contains(c.key);

  /// [list] in the chosen order (by name, or the activity order it already
  /// has), with the unread ones first — each group keeping that order.
  List<ChatConversation> _sorted(Iterable<ChatConversation> list) {
    final out = list.toList();
    if (sortByName) {
      out.sort((a, b) =>
          a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    }
    // A partition, not sort(): List.sort is not stable.
    final ranked = out.where(_ranksUnread).toList();
    if (!sortByName && heldOrder.isNotEmpty) {
      // Every rank is distinct, so the sort's instability cannot show.
      final at = {for (final (i, c) in ranked.indexed) c.key: i};
      int rank(ChatConversation c) => _heldRank(c.key) ?? (1 << 30) + at[c.key]!;
      ranked.sort((a, b) => rank(a).compareTo(rank(b)));
    }
    return [...ranked, ...out.where((c) => !_ranksUnread(c))];
  }

  /// [key]'s place in [heldOrder], if it has one.
  int? _heldRank(String key) {
    final i = heldOrder.indexOf(key);
    return i < 0 ? null : i;
  }

  /// One-on-ones, group and meeting chats.
  List<ChatConversation> get chats => _sorted(
      conversations.where((c) => !c.isChannel && c.kind != ChatKind.space));

  /// Google Chat's named spaces.
  List<ChatConversation> get spaces =>
      _sorted(conversations.where((c) => c.kind == ChatKind.space));

  /// Each team's channels, teams ordered by their busiest channel and
  /// channels by activity — the order [conversations] already has — or both
  /// by name — unread channels, and the teams that have one, first.
  List<(String teamName, List<ChatConversation> channels)> get teams =>
      teamsOf(conversations);

  /// [teams] made of only these [channels].
  List<(String teamName, List<ChatConversation> channels)> teamsOf(
      Iterable<ChatConversation> channels) {
    final byTeam = <String, List<ChatConversation>>{};
    final names = <String, String>{};
    for (final c in channels.where((c) => c.isChannel)) {
      byTeam.putIfAbsent(c.teamId!, () => []).add(c);
      names[c.teamId!] = c.teamName ?? 'Team';
    }
    final out = [
      for (final e in byTeam.entries) (names[e.key]!, _sorted(e.value)),
    ];
    if (sortByName) {
      out.sort((a, b) => a.$1.toLowerCase().compareTo(b.$1.toLowerCase()));
    }
    // Teams with an unread channel first, as each team's channels are.
    bool live((String, List<ChatConversation>) t) => t.$2.any(_ranksUnread);
    final lit = out.where(live).toList();
    if (!sortByName && heldOrder.isNotEmpty) {
      // A team keeps its place as its channels do: by its first held one.
      int rank((String, List<ChatConversation>) t) => t.$2
          .map((c) => _heldRank(c.key) ?? 1 << 30)
          .reduce((a, b) => a < b ? a : b);
      final at = {for (final (i, t) in lit.indexed) t: i};
      lit.sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : at[a]!.compareTo(at[b]!);
      });
    }
    return [...lit, ...out.where((t) => !live(t))];
  }

  /// How long a conversation may sit without anything new before the chat
  /// window tucks it under its section's "older" row.
  static const quietAfter = Duration(days: 7);

  /// Nothing new in [quietAfter], never anything at all, or nothing known
  /// yet — a channel or Slack conversation not looked up, which comes up when
  /// its lookup finds something recent. One still unread (the unread poll
  /// knows without a lookup) and the open one never are.
  bool isQuiet(ChatConversation c, DateTime now) {
    final at = c.lastActivity;
    return (c.noMessages || at == null || now.difference(at) > quietAfter) &&
        !c.unread &&
        c.key != selectedKey &&
        !heldKeys.contains(c.key);
  }

  ChatConversation? get selected => selectedKey == null
      ? null
      : conversations.where((c) => c.key == selectedKey).firstOrNull;

  ChatListState copyWith({
    String? accountId,
    ChatAccess? access,
    List<ChatConversation>? conversations,
    bool? loading,
    String? Function()? error,
    bool? unavailable,
    String? Function()? selectedKey,
    String? query,
    List<ChatSearchHit>? Function()? results,
    bool? searching,
    bool? sortByName,
    bool? unreadKnown,
    Map<String, int>? unreadBySource,
    Set<String>? keptKeys,
    Set<String>? heldKeys,
    List<String>? heldOrder,
  }) =>
      ChatListState(
        accountId: accountId ?? this.accountId,
        access: access ?? this.access,
        conversations: conversations ?? this.conversations,
        loading: loading ?? this.loading,
        error: error != null ? error() : this.error,
        unavailable: unavailable ?? this.unavailable,
        selectedKey: selectedKey != null ? selectedKey() : this.selectedKey,
        query: query ?? this.query,
        results: results != null ? results() : this.results,
        searching: searching ?? this.searching,
        sortByName: sortByName ?? this.sortByName,
        unreadKnown: unreadKnown ?? this.unreadKnown,
        unreadBySource: unreadBySource ?? this.unreadBySource,
        keptKeys: keptKeys ?? this.keptKeys,
        heldKeys: heldKeys ?? this.heldKeys,
        heldOrder: heldOrder ?? this.heldOrder,
      );

  @override
  List<Object?> get props => [
        accountId,
        access,
        conversations,
        loading,
        error,
        unavailable,
        selectedKey,
        query,
        results,
        searching,
        sortByName,
        unreadKnown,
        unreadBySource,
        keptKeys,
        heldKeys,
        heldOrder,
      ];
}

/// The chat window's left side: every chat and channel, newest activity
/// first, re-read every [pollInterval], and search across them.
class ChatListCubit extends Cubit<ChatListState> {
  ChatListCubit({
    required ChatRepository repository,
    AppSettings? settings,
    DateTime Function()? clock,
  })  : _repo = repository,
        _settings = settings,
        _clock = clock ?? DateTime.now,
        super(const ChatListState()) {
    unawaited(_loadSort());
    // A conversation read in the Chat pane (another window) un-bolds here at
    // once, not on the next unread poll.
    _readKeys = _repo.readKeys.listen((r) {
      _readHere['${r.accountId}|${r.key}'] = _clock();
      if (r.accountId == state.accountId && _unread.containsKey(r.key)) {
        _unread = {..._unread}..remove(r.key);
        emit(state.copyWith(conversations: _withUnread(state.conversations)));
      }
    });
  }

  final ChatRepository _repo;
  late final StreamSubscription<void> _readKeys;

  /// Where the sort is remembered; none in tests.
  final AppSettings? _settings;

  Future<void> _loadSort() async {
    final byName = await _settings?.loadChatSortByName() ?? false;
    if (!isClosed && byName != state.sortByName) {
      emit(state.copyWith(sortByName: byName));
    }
  }

  /// Newest activity first, or A–Z; remembered for the next window.
  void setSortByName(bool byName) {
    if (byName == state.sortByName) return;
    emit(state.copyWith(sortByName: byName));
    unawaited(_settings?.saveChatSortByName(byName));
  }

  /// Which conversations have something unread, by key — laid over every
  /// listing, since only the unread poll's listing knows (Slack's and
  /// Google's full listings carry no read state).
  Map<String, DateTime?> _unread = const {};

  List<ChatConversation> _withUnread(List<ChatConversation> list) => [
        for (final c in list) _overlay(c),
      ];

  /// [c] with the poll's unread state and, while unread, its read marker.
  ChatConversation _overlay(ChatConversation c) {
    final unread = _unread.containsKey(c.key);
    if (c.unread == unread && (!unread || c.readUpTo == _unread[c.key])) {
      return c;
    }
    return c.copyWith(unread: unread, readUpTo: _unread[c.key]);
  }

  /// This window's own unread poll. Its verdict stands only for a system
  /// the main window says nothing about ([_relayed]): main has polled Slack
  /// since launch, and Slack's check covers a few conversations a poll, so a
  /// window opened a minute ago knows a fraction of what is unread. The poll
  /// still runs for what it learns besides (newer previews).
  Future<void> _checkUnread(int gen) async {
    final accountId = state.accountId;
    if (accountId == null) return;
    final unread = await _repo.unreadConversations(accountId);
    if (gen != _generation || isClosed) return;
    // The main window sends only a changed list, so a read here held back
    // from it ([_readHere]) is let go on this window's own poll — one still
    // unread on the server (a Slack thread reply outlives the channel's
    // mark) comes back without waiting for something else to change.
    if (_relayed.containsKey(accountId)) {
      _applyRelayed();
      return;
    }
    _unread = {for (final c in unread) c.key: c.readUpTo};
    emit(state.copyWith(
        conversations: _withUnread(state.conversations), unreadKnown: true));
  }

  /// The main window's unread conversations (key → read marker) by system,
  /// as `ChatUnreadRelay` last brought them. Authoritative for every system
  /// named; absent for one the main window does not poll (an account that
  /// is not the active one).
  Map<String, Map<String, DateTime?>> _relayed = const {};

  /// Conversations read in either window, as `accountId|key`, and when: a
  /// relayed list sent before the read reached the main window must not
  /// bold one again. Each is forgotten once a relayed list leaves it out,
  /// or after [_readHereFor].
  final _readHere = <String, DateTime>{};
  static const _readHereFor = Duration(minutes: 2);

  /// Takes the main window's unread conversations for every system it
  /// polls (`ChatUnreadRelay`).
  void relayedUnread(Map<String, Map<String, DateTime?>> bySource) {
    _readHere.removeWhere((k, at) {
      final i = k.indexOf('|');
      final keys = bySource[k.substring(0, i)];
      return keys != null && !keys.containsKey(k.substring(i + 1));
    });
    _relayed = bySource;
    // Another system's count changes the picker even when the shown one's
    // list does not.
    if (!_applyRelayed() && !isClosed) emit(state);
  }

  /// Every emit carries [ChatListState.unreadBySource] worked out afresh, so
  /// no path that changes the unread rows can leave the picker's dots behind,
  /// and [ChatListState.keptKeys] grown by whatever is unread or open now —
  /// [ChatListState.heldKeys] too, while the window has focus.
  @override
  void emit(ChatListState state) {
    final accountId = state.accountId;
    final now = {
      for (final c in state.conversations)
        if (c.unread) c.key,
      ?state.selectedKey,
    };
    // Grown while focused; only what ranks unread now while not.
    final held = _focused ? {..._held, ...now} : now;
    _held = held.length == _held.length && _held.containsAll(held)
        ? _held
        : held;
    final order = _focused ? _orderHeld(state.conversations) : const <String>[];
    if (!_sameList(order, _heldOrder)) _heldOrder = order;
    var kept = const <String>{};
    if (accountId != null) {
      final seen = _keptSeen[accountId] ??= {};
      final at = _clock();
      for (final k in now) {
        seen[k] = at;
      }
      final had = _kept[accountId] ?? const <String>{};
      kept = {...had, ...now};
      // The same set while nothing joins it, so an unchanged state stays
      // equal and is not emitted again.
      if (kept.length == had.length) kept = had;
      _kept[accountId] = kept;
    }
    super.emit(state.copyWith(
        unreadBySource: _unreadCounts(accountId),
        keptKeys: kept,
        heldKeys: _held,
        heldOrder: _heldOrder));
  }

  /// [ChatListState.heldOrder] for [conversations] (newest activity first):
  /// what was held keeps its place, and one that has joined goes in ahead of
  /// the first held one older than it.
  List<String> _orderHeld(List<ChatConversation> conversations) {
    final byKey = {for (final c in conversations) c.key: c};
    final order = [
      for (final k in _heldOrder)
        if (_held.contains(k) && byKey.containsKey(k)) k,
    ];
    final placed = order.toSet();
    for (final c in conversations) {
      if (!_held.contains(c.key) || placed.contains(c.key)) continue;
      final at = c.lastActivity;
      var i = order.length;
      if (at != null) {
        final older = order.indexWhere((k) {
          final t = byKey[k]!.lastActivity;
          return t == null || t.isBefore(at);
        });
        if (older >= 0) i = older;
      }
      order.insert(i, c.key);
      placed.add(c.key);
    }
    return order;
  }

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// [ChatListState.heldOrder], the same list while it does not change.
  List<String> _heldOrder = const [];

  /// [ChatListState.heldKeys]: the same set while nothing joins or leaves
  /// it, so an unchanged state stays equal and is not emitted again.
  Set<String> _held = const {};

  /// Whether the chat window has focus. It opens focused — it is opened by
  /// a click — and the window says when that changes.
  bool _focused = true;

  /// The window gained focus: what ranks unread from now on is held there,
  /// and what was kept ([ChatListState.keptKeys]) but last unread or open
  /// before today is let go — in every system, not just the one shown.
  void windowFocused() {
    _focused = true;
    final n = _clock();
    final today = DateTime(n.year, n.month, n.day);
    var dropped = false;
    for (final MapEntry(key: id, value: seen) in _keptSeen.entries) {
      final stale = {
        for (final e in seen.entries)
          if (e.value.isBefore(today)) e.key,
      };
      if (stale.isEmpty) continue;
      seen.removeWhere((k, _) => stale.contains(k));
      final kept = _kept[id];
      if (kept != null) _kept[id] = kept.difference(stale);
      dropped = true;
    }
    // Still unread or open: emit puts it straight back, seen today.
    if (dropped && !isClosed) emit(state);
  }

  /// The window lost focus: the lists re-sort to what is unread now.
  void windowBlurred() {
    _focused = false;
    if (!isClosed) emit(state);
  }

  /// [ChatListState.keptKeys] by system, until [windowFocused] finds one
  /// from before today.
  final _kept = <String, Set<String>>{};

  /// When each of [_kept]'s conversations was last unread or open, by
  /// system.
  final _keptSeen = <String, Map<String, DateTime>>{};

  /// The shown system's count is its bold rows ([_unread]: relayed or this
  /// window's own poll); each other relayed system's is its list less what
  /// was read here within [_readHereFor].
  Map<String, int> _unreadCounts(String? shown) {
    final now = _clock();
    bool readHere(String id, String key) {
      final at = _readHere['$id|$key'];
      return at != null && now.difference(at) < _readHereFor;
    }

    return {
      for (final MapEntry(key: id, value: keys) in _relayed.entries)
        if (id != shown)
          id: keys.keys.where((k) => !readHere(id, k)).length,
      ?shown: _unread.length,
    };
  }

  /// [_relayed] for the system shown, less what was read since; false when
  /// it says nothing about that system.
  bool _applyRelayed() {
    final accountId = state.accountId;
    final relayed = _relayed[accountId];
    if (accountId == null || relayed == null || isClosed) return false;
    final now = _clock();
    _readHere.removeWhere((_, at) => now.difference(at) >= _readHereFor);
    _unread = {
      for (final e in relayed.entries)
        if (!_readHere.containsKey('$accountId|${e.key}')) e.key: e.value,
    };
    emit(state.copyWith(
        conversations: _withUnread(state.conversations), unreadKnown: true));
    return true;
  }

  static const pollInterval = Duration(seconds: 60);

  Timer? _poll;
  int _generation = 0;

  /// How many Slack conversations' activity one window load reads.
  /// `conversations.history` is Tier 3 (50+ a minute), and someone in 150
  /// channels would otherwise spend three minutes of it before the open
  /// conversation could poll; past these, a conversation sorts by name until
  /// it is opened or messaged.
  static const _slackActivityPerLoad = 40;

  /// When each conversation's activity was last looked up this load (Slack
  /// conversations and Teams channels), by key.
  final _activityAsked = <String, DateTime>{};

  final DateTime Function() _clock;

  /// Conversations listed with activity but no preview (Google) whose
  /// newest message has been read, as `key@lastActivity`: one is read again
  /// only once something newer has happened in it.
  final _previewAsked = <String>{};

  /// How many Google conversations listed without a preview one listing
  /// reads the newest message of, most recent first.
  static const _previewsPerListing = 20;

  /// How long a Teams channel's newest post (or reply) stands before a poll
  /// reads it again: no listing says a channel has moved, and a reply in
  /// one would otherwise not reach its row until the window reopened.
  static const _channelRecheck = Duration(minutes: 5);

  Future<void> load(String accountId) async {
    final gen = ++_generation;
    _poll?.cancel();
    _activityAsked.clear();
    _previewAsked.clear();
    _unread = const {};
    // Another system's rows: nothing of this one's is under the pointer.
    _held = const {};
    _heldOrder = const [];
    emit(ChatListState(
        accountId: accountId, loading: true, sortByName: state.sortByName));
    _applyRelayed();
    // What this system last showed, while the server is asked.
    final cached = await _repo.cachedConversations(accountId);
    if (gen != _generation || isClosed) return;
    if (cached.isNotEmpty) {
      // A cached flag is as old as the cache: the poll below says again.
      emit(state.copyWith(conversations: _withUnread(cached)));
    }
    final access = await _repo.access(accountId);
    if (gen != _generation || isClosed) return;
    emit(state.copyWith(access: access));
    if (access == ChatAccess.unsupported || access == ChatAccess.needsConsent) {
      emit(state.copyWith(loading: false, conversations: const []));
      return;
    }
    await _list(gen, refresh: true);
    _poll = Timer.periodic(pollInterval, (_) => _list(gen, refresh: true));
  }

  Future<void> requestAccess({bool channels = false}) async {
    final accountId = state.accountId;
    if (accountId == null) return;
    final result = await _repo.requestAccess(accountId, channels: channels);
    if (isClosed) return;
    result.match(
      (f) => emit(state.copyWith(
        error: () => channels
            ? 'Channels need your administrator to approve NightMail '
                '(ChannelMessage.Read.All). Chats still work.\n${f.message}'
            : f.message,
      )),
      (_) => load(accountId),
    );
  }

  Future<void> refresh() => _list(_generation, refresh: true);

  Future<void> _list(int gen, {required bool refresh}) async {
    final accountId = state.accountId;
    if (accountId == null) return;
    final result = await _repo.conversations(accountId, refresh: refresh);
    if (gen != _generation || isClosed) return;
    result.match(
      (f) {
        final status = f is ServerFailure ? f.statusCode : null;
        emit(state.copyWith(
          loading: false,
          unavailable: status == 400 || status == 501,
          error: () => switch (f) {
            AuthFailure() => 'Sign in again to use chat (Settings > Accounts).',
            NetworkFailure() => 'Offline — chats will load when you reconnect.',
            _ => f.message,
          },
        ));
      },
      (list) {
        emit(state.copyWith(
            conversations: _withUnread(list),
            loading: false,
            error: () => null));
        unawaited(_checkUnread(gen));
        unawaited(_fillChannelActivity(gen, list));
      },
    );
  }

  /// Channel listings carry no activity or preview (nor does any Slack
  /// listing), and Google's carry activity but no preview, so such a
  /// conversation's newest message is read, four at a time, and the list
  /// re-sorts as they land. On Slack that is once a load, including
  /// conversations whose activity only the cache knew — it may be days old
  /// — most recent first, up to [_slackActivityPerLoad]. A Google
  /// conversation is read again whenever its listed activity moves past the
  /// preview (up to [_previewsPerListing] a listing); a Teams channel every
  /// [_channelRecheck].
  Future<void> _fillChannelActivity(
      int gen, List<ChatConversation> list) async {
    final accountId = state.accountId;
    if (accountId == null) return;
    final now = _clock();
    bool ask(String key) {
      if (_activityAsked.containsKey(key)) return false;
      _activityAsked[key] = now;
      return true;
    }

    // Each with how to forget it was asked, should the lookup be refused.
    final List<(ChatConversation, void Function())> pending;
    if (ChatSource.isSlackId(accountId)) {
      // Direct and group messages first: they are the ones people answer.
      pending = [
        ...list.where((c) => c.kind != ChatKind.space),
        ...list.where((c) => c.kind == ChatKind.space),
      ]
          .where((c) => ask(c.key))
          .take(_slackActivityPerLoad)
          .map((c) => (c, () => _activityAsked.remove(c.key)))
          .toList();
    } else {
      _activityAsked
          .removeWhere((_, at) => now.difference(at) >= _channelRecheck);
      pending = [
        for (final c in list)
          if (c.isChannel && ask(c.key))
            (c, () => _activityAsked.remove(c.key)),
        ...list
            .where((c) =>
                !c.isChannel &&
                !c.noMessages &&
                c.lastActivity != null &&
                (c.lastMessagePreview ?? '').isEmpty)
            .map((c) => (c, '${c.key}@${c.lastActivity!.toIso8601String()}'))
            .where((p) => _previewAsked.add(p.$2))
            .take(_previewsPerListing)
            .map((p) => (p.$1, () => _previewAsked.remove(p.$2))),
      ];
    }
    for (var i = 0; i < pending.length; i += 4) {
      await Future.wait(pending.skip(i).take(4).map(
            (p) async => (await _repo.channelActivity(accountId, p.$1))
                // One refused (rate-limited, offline) is asked again next
                // poll rather than left unknown for the session.
                .mapLeft((_) => p.$2()),
          ));
      if (gen != _generation || isClosed) return;
      final again = await _repo.conversations(accountId);
      if (gen != _generation || isClosed) return;
      again.match(
          (_) {}, (l) => emit(state.copyWith(conversations: _withUnread(l))));
    }
  }

  /// [c], just renamed in the open conversation, under its new title at
  /// once rather than on the next poll; it keeps its place.
  void renamed(ChatConversation c) => emit(state.copyWith(conversations: [
        for (final x in state.conversations)
          x.key == c.key ? x.copyWith(title: c.title) : x,
      ]));

  /// Opening a conversation reads it: its row stops being bold at once
  /// rather than on the next poll.
  void select(String? key) {
    if (key != null && _unread.containsKey(key)) {
      _unread = {..._unread}..remove(key);
      _readHere['${state.accountId}|$key'] = _clock();
    }
    emit(state.copyWith(
      selectedKey: () => key,
      conversations: _withUnread(state.conversations),
    ));
  }

  Future<void> search(String query) async {
    final accountId = state.accountId;
    final q = query.trim();
    if (accountId == null) return;
    if (q.isEmpty) {
      clearSearch();
      return;
    }
    final gen = _generation;
    emit(state.copyWith(query: q, searching: true));
    final result = await _repo.search(accountId, q);
    if (gen != _generation || isClosed || state.query != q) return;
    result.match(
      (f) => emit(state.copyWith(
          searching: false, results: () => const [], error: () => f.message)),
      (hits) => emit(state.copyWith(searching: false, results: () => hits)),
    );
  }

  void clearSearch() => emit(
      state.copyWith(query: '', results: () => null, searching: false));

  @override
  Future<void> close() {
    _poll?.cancel();
    _readKeys.cancel();
    return super.close();
  }
}
