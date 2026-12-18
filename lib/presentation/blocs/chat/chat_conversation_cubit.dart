import 'dart:async';
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState, ValueNotifier, WidgetsBinding;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:fpdart/fpdart.dart';

import '../../../core/error/failures.dart';
import '../../../domain/entities/chat.dart';
import '../../../domain/entities/chat_video.dart';
import '../../../domain/repositories/chat_repository.dart';
import '../../../domain/usecases/forward_chat_message.dart';
import 'chat_drafts.dart';
import '../../../infrastructure/notifications/chat_notifier.dart';

/// Someone the pane will chat with once the first message is sent — there is
/// no one-on-one with them yet, and opening the pane must not make one (on a
/// NightMail Server the other person sees a new Talk room at once).
class ChatPerson extends Equatable {
  const ChatPerson({required this.email, required this.name});

  final String email;
  final String name;

  String get label => name.isNotEmpty ? name : email;

  @override
  List<Object?> get props => [email, name];
}

/// Where dropped files go — see [ChatConversationCubit.dropTarget].
typedef ChatDropTarget = ({
  String? accountId,
  String? conversationId,
  String? threadPostId,
});

class ChatConversationState extends Equatable {
  const ChatConversationState({
    this.accountId,
    this.access,
    this.conversation,
    this.person,
    this.messages = const [],
    this.nextLink,
    this.loading = false,
    this.loadingOlder = false,
    this.sending = false,
    this.error,
    this.unavailable = false,
    this.threadPostId,
    this.threadReplies = const [],
    this.threadLoading = false,
    this.ownUserId,
    this.editing,
    this.editingInThread = false,
    this.readUpTo,
  });

  final String? accountId;
  final ChatAccess? access;

  /// The open chat or channel; null while [person] has none yet.
  final ChatConversation? conversation;

  /// Who the pane is pointed at, when opened by person rather than chat.
  final ChatPerson? person;

  /// Newest first. In a channel, the posts.
  final List<ChatMessage> messages;
  final String? nextLink;
  final bool loading;
  final bool loadingOlder;
  final bool sending;
  final String? error;

  /// The server does not offer chat at all (a NightMail Server without
  /// Talk, or one older than nightware phase 23).
  final bool unavailable;

  /// A channel post whose replies are open beside or over the posts.
  final String? threadPostId;

  /// Oldest first.
  final List<ChatMessage> threadReplies;
  final bool threadLoading;

  /// The user's own [ChatMessage.senderUserId], once known — their messages
  /// wear one colour in every conversation.
  final String? ownUserId;

  /// The user's own message a composer is editing, or null when both send.
  final ChatMessage? editing;

  /// Whether [editing] belongs to the open thread's composer — the pencil
  /// was pressed in the thread — rather than the conversation's. Only that
  /// composer saves it; the other one goes on sending.
  final bool editingInThread;

  /// The user's read marker when the conversation was opened from the
  /// unread list ([ChatConversation.readUpTo]): what came after it is new.
  /// Cleared once the user writes in it.
  final DateTime? readUpTo;

  /// The oldest message after [readUpTo] — where the history opens, under
  /// a "New" line. Null when nothing is known to be new.
  String? get firstUnreadId {
    final read = readUpTo;
    if (read == null) return null;
    String? first;
    for (final m in messages) {
      if (!m.createdAt.isAfter(read)) break;
      if (!m.isSystem) first = m.id;
    }
    return first;
  }

  ChatMessage? get threadPost => threadPostId == null
      ? null
      : messages.where((m) => m.id == threadPostId).firstOrNull;

  ChatConversationState copyWith({
    String? accountId,
    ChatAccess? access,
    ChatConversation? Function()? conversation,
    ChatPerson? Function()? person,
    List<ChatMessage>? messages,
    String? Function()? nextLink,
    bool? loading,
    bool? loadingOlder,
    bool? sending,
    String? Function()? error,
    bool? unavailable,
    String? Function()? threadPostId,
    List<ChatMessage>? threadReplies,
    bool? threadLoading,
    String? ownUserId,
    ChatMessage? Function()? editing,
    bool? editingInThread,
    DateTime? Function()? readUpTo,
  }) =>
      ChatConversationState(
        accountId: accountId ?? this.accountId,
        access: access ?? this.access,
        conversation: conversation != null ? conversation() : this.conversation,
        person: person != null ? person() : this.person,
        messages: messages ?? this.messages,
        nextLink: nextLink != null ? nextLink() : this.nextLink,
        loading: loading ?? this.loading,
        loadingOlder: loadingOlder ?? this.loadingOlder,
        sending: sending ?? this.sending,
        error: error != null ? error() : this.error,
        unavailable: unavailable ?? this.unavailable,
        threadPostId: threadPostId != null ? threadPostId() : this.threadPostId,
        threadReplies: threadReplies ?? this.threadReplies,
        threadLoading: threadLoading ?? this.threadLoading,
        ownUserId: ownUserId ?? this.ownUserId,
        editing: editing != null ? editing() : this.editing,
        editingInThread: editingInThread ?? this.editingInThread,
        readUpTo: readUpTo != null ? readUpTo() : this.readUpTo,
      );

  @override
  List<Object?> get props => [
        accountId,
        access,
        conversation,
        person,
        messages,
        nextLink,
        loading,
        loadingOlder,
        sending,
        error,
        unavailable,
        threadPostId,
        threadReplies,
        threadLoading,
        ownUserId,
        editing,
        editingInThread,
        readUpTo,
      ];
}

/// One open conversation: its history, older pages, sending, a channel
/// post's thread, and polling for what arrives while it is on screen.
///
/// Nothing pushes chat to NightMail — Graph's change notifications need a
/// webhook and Nightware leaves chat notifications out (ADR 0009 D1) — so the
/// open conversation is re-read every [pollInterval]. Every result is checked
/// against [_generation]: a reply for a conversation (or account) the user
/// has since moved off is dropped, never shown in the new one.
///
/// A chat on screen is read: when its newest message is someone else's, the
/// server is told ([ChatRepository.markRead]) — once per newest message, and
/// only while the app is in the foreground, or a message that lands while
/// the user is away would be marked read in Teams too. One skipped while
/// away is marked when the app comes back, and every poll tries again: the
/// polls after it are often empty deltas, and the chat stayed lit (the
/// dropdown's dot with it) until it was opened again.
class ChatConversationCubit extends Cubit<ChatConversationState> {
  ChatConversationCubit({
    required ChatRepository repository,
    bool Function()? isForeground,
    ChatDrafts? drafts,
  })  : _repo = repository,
        _isForeground = isForeground ?? _appInForeground,
        drafts = drafts ?? ChatDrafts(),
        super(const ChatConversationState()) {
    if (isForeground == null) {
      _lifecycle = AppLifecycleListener(onResume: _markReadIfSeen);
    }
  }

  AppLifecycleListener? _lifecycle;

  final ChatRepository _repo;

  /// What the composers had typed and not sent, by conversation — shared
  /// by every pane in this window, and kept after this cubit closes.
  final ChatDrafts drafts;
  final bool Function() _isForeground;

  /// Null is foreground: every engine, a chat sub-window's too, hears the
  /// app's resign/become-active (macOS registers each with
  /// `FlutterAppDelegate`), so the state is only null before the first
  /// change — and a window is only opened while the user is in the app.
  static bool _appInForeground() {
    final s = WidgetsBinding.instance.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  /// The newest message each conversation was marked read up to, by key.
  final _markedUpTo = <String, String>{};

  /// The open conversation was listed unread ([ChatConversation.unread])
  /// and has not been marked since it opened: it is marked whatever its
  /// newest message is. A Slack channel lit by a thread reply can have the
  /// user's own post, or one marked earlier, as its newest, and stayed lit.
  bool _openedUnread = false;

  static const pollInterval = Duration(seconds: 10);

  /// Where a delta asks from wholly misses edits, deletions and reactions
  /// (Slack, Google), every this-many polls reads the full newest page.
  static const fullPageEvery = 6;

  Timer? _poll;
  int _generation = 0;

  /// Raised when the user picked who to write to in the pane's search: the
  /// conversation's composer takes the focus once it is built for it (the
  /// list's spinner stands in its place while the conversation loads), then
  /// lowers it. Every open lowers it first, so it never outlives its pick.
  final composerFocus = ValueNotifier<bool>(false);

  /// Raises [composerFocus]; called after the open it is for.
  void focusComposer() => composerFocus.value = true;

  /// The newest server timestamp the open conversation is known up to —
  /// what the next poll asks the changes since. Null before the first page.
  DateTime? _watermark;

  /// Whether the last delta also brought edits and reactions (Graph), so
  /// polls need no full page.
  bool _deltaComplete = false;
  int _polls = 0;

  /// Checks what [accountId] can do, before anything is opened.
  Future<ChatAccess> checkAccess(String accountId) async {
    final gen = ++_generation;
    _poll?.cancel();
    final access = await _repo.access(accountId);
    if (gen == _generation && !isClosed) {
      emit(ChatConversationState(accountId: accountId, access: access));
    }
    return access;
  }

  /// Asks for consent, then reports the access the account ends up with.
  Future<ChatAccess?> requestAccess(String accountId,
      {bool channels = false}) async {
    final result = await _repo.requestAccess(accountId, channels: channels);
    if (isClosed) return null;
    return result.match(
      (f) {
        emit(state.copyWith(error: () => _messageOf(f)));
        return null;
      },
      (access) {
        emit(state.copyWith(access: access, error: () => null));
        return access;
      },
    );
  }

  /// Opens the one-on-one with [person], or readies one to be started.
  Future<void> openPerson(String accountId, ChatPerson person) async {
    final gen = ++_generation;
    composerFocus.value = false;
    _poll?.cancel();
    _resetPolls();
    emit(ChatConversationState(
      accountId: accountId,
      access: state.accountId == accountId ? state.access : null,
      ownUserId: state.accountId == accountId ? state.ownUserId : null,
      person: person,
      loading: true,
    ));
    final found =
        await _repo.findOneOnOne(accountId, person.email, name: person.name);
    if (gen != _generation || isClosed) return;
    found.match(
      (f) => _fail(f),
      (chat) {
        if (chat == null) {
          emit(state.copyWith(loading: false));
        } else {
          _load(accountId, chat, gen);
        }
      },
    );
  }

  Future<void> open(String accountId, ChatConversation conversation) async {
    final gen = ++_generation;
    composerFocus.value = false;
    _poll?.cancel();
    emit(ChatConversationState(
      accountId: accountId,
      access: state.accountId == accountId ? state.access : null,
      ownUserId: state.accountId == accountId ? state.ownUserId : null,
      conversation: conversation,
      loading: true,
      readUpTo: conversation.unread ? conversation.readUpTo : null,
    ));
    await _load(accountId, conversation, gen, expandReply: conversation.unread);
  }

  void clear() {
    ++_generation;
    composerFocus.value = false;
    _poll?.cancel();
    _resetPolls();
    emit(ChatConversationState(
        accountId: state.accountId,
        access: state.access,
        ownUserId: state.ownUserId));
  }

  /// Paints what the cache on disk last held for [conversation], then reads
  /// the newest page and joins the two where they meet.
  ///
  /// With [expandReply] (opened from the unread list) a thread reply newer
  /// than every post opens its thread, since that reply is what lit it.
  Future<void> _load(
      String accountId, ChatConversation conversation, int gen,
      {bool expandReply = false}) async {
    emit(state.copyWith(conversation: () => conversation, loading: true));
    _resetPolls();
    _openedUnread = conversation.unread;
    final own = _learnOwnId(accountId, conversation, gen);
    final cached = await _repo.cachedMessages(accountId, conversation);
    if (gen != _generation || isClosed) return;
    if (cached.isNotEmpty) {
      emit(state.copyWith(messages: cached, loading: false));
    }
    final page = await _repo.messages(accountId, conversation);
    if (gen != _generation || isClosed) return;
    page.match(
      (f) {
        if (cached.isEmpty || f is! NetworkFailure) return _fail(f);
        // Offline: what was cached stands, and the polls catch up later.
        emit(state.copyWith(error: () => _messageOf(f)));
        _startPolling(gen);
      },
      (p) {
        final messages = joinCached(p, cached);
        emit(state.copyWith(
          messages: messages,
          nextLink: () => p.nextLink,
          loading: false,
          error: () => null,
        ));
        _watermark = newestStamp(p.messages);
        unawaited(_repo.cacheMessages(accountId, conversation, messages));
        _startPolling(gen);
        if (expandReply && threads && state.threadPostId == null) {
          final post = threadWithNewestReply(messages);
          if (post != null) unawaited(openThread(post));
        }
      },
    );
    await own;
    _markReadIfSeen();
  }

  /// The newest [page] with the [cached] messages older than it — only where
  /// the two meet. A page that is the whole history, or that ends after the
  /// newest cached message (more arrived than one page holds), stands alone:
  /// anything else would show a gap as if nothing were missing.
  @visibleForTesting
  static List<ChatMessage> joinCached(
      ChatMessagePage page, List<ChatMessage> cached) {
    final fresh = page.messages;
    if (fresh.isEmpty || cached.isEmpty || page.nextLink == null) return fresh;
    final oldest = fresh.last.createdAt;
    if (oldest.isAfter(cached.first.createdAt)) return fresh;
    final ids = {for (final m in fresh) m.id};
    return [
      ...fresh,
      for (final m in cached)
        if (!ids.contains(m.id) && m.createdAt.isBefore(oldest)) m,
    ];
  }

  /// The post whose thread holds the newest activity in [messages] — a
  /// reply newer than every post and every other thread's replies — or null
  /// when the newest thing is a post.
  @visibleForTesting
  static String? threadWithNewestReply(List<ChatMessage> messages) {
    DateTime? newestPost;
    String? thread;
    DateTime? newestReply;
    for (final m in messages) {
      if (m.replyToId != null) continue;
      if (!m.isSystem &&
          (newestPost == null || m.createdAt.isAfter(newestPost))) {
        newestPost = m.createdAt;
      }
      final r = m.newestReplyAt;
      if (r != null && (newestReply == null || r.isAfter(newestReply))) {
        newestReply = r;
        thread = m.id;
      }
    }
    if (newestReply == null) return null;
    if (newestPost != null && !newestReply.isAfter(newestPost)) return null;
    return thread;
  }

  /// The newest server time [messages] carry: a post or its edit.
  @visibleForTesting
  static DateTime? newestStamp(Iterable<ChatMessage> messages) {
    DateTime? newest;
    for (final m in messages) {
      final t = m.editedAt != null && m.editedAt!.isAfter(m.createdAt)
          ? m.editedAt!
          : m.createdAt;
      if (newest == null || t.isAfter(newest)) newest = t;
    }
    return newest;
  }

  void _cache() {
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (accountId == null || conversation == null) return;
    unawaited(_repo.cacheMessages(accountId, conversation, state.messages));
  }

  /// Google names the user per space, so this asks with the conversation;
  /// Graph answers from a cache after the first time.
  Future<void> _learnOwnId(
      String accountId, ChatConversation conversation, int gen) async {
    if (state.ownUserId != null) return;
    final id = await _repo.ownUserId(accountId, conversation: conversation);
    if (id != null && gen == _generation && !isClosed) {
      emit(state.copyWith(ownUserId: id));
    }
  }

  void _markReadIfSeen() {
    final accountId = state.accountId;
    final conversation = state.conversation;
    final own = state.ownUserId;
    if (accountId == null ||
        conversation == null ||
        conversation.isChannel ||
        own == null ||
        isClosed) {
      return;
    }
    // The newest thing on screen: the newest message, or a reply in the
    // open thread when that is newer — a Slack reply lights its channel.
    ChatMessage? newest = state.messages.where((m) => !m.isSystem).firstOrNull;
    for (final r in state.threadReplies) {
      if (!r.isSystem &&
          (newest == null || r.createdAt.isAfter(newest.createdAt))) {
        newest = r;
      }
    }
    if (newest == null) return;
    final opened = _openedUnread;
    if (!opened && _markedUpTo[conversation.key] == newest.id) return;
    if (!opened && newest.senderUserId == own) {
      _markedUpTo[conversation.key] = newest.id;
      return;
    }
    if (!_isForeground()) return;
    _openedUnread = false;
    _markedUpTo[conversation.key] = newest.id;
    unawaited(_repo.markRead(accountId, conversation));
  }

  /// Forgets the open conversation's place: a new one starts from its own
  /// first page.
  void _resetPolls() {
    _watermark = null;
    _deltaComplete = false;
    _polls = 0;
  }

  void _startPolling(int gen) {
    _poll?.cancel();
    _poll = Timer.periodic(pollInterval, (_) => _refresh(gen));
  }

  /// Asks what changed since [_watermark] and merges it over what is shown.
  /// Where the provider cannot say — or its deltas miss edits and reactions,
  /// every [fullPageEvery] polls — re-reads the newest page instead: new
  /// messages arrive, edits, deletions and reactions update, older pages
  /// stay.
  Future<void> _refresh(int gen) async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (accountId == null || conversation == null) return;
    _polls++;
    final since = _watermark;
    if (since != null && (_deltaComplete || _polls % fullPageEvery != 0)) {
      final delta = await _repo.messagesSince(accountId, conversation,
          since.subtract(const Duration(seconds: 1)));
      if (gen != _generation || isClosed) return;
      final applied = delta.match((_) => true, (d) {
        if (d == null) return false;
        _deltaComplete = d.complete;
        _applyDelta(d);
        return true;
      });
      if (applied) {
        _markReadIfSeen();
        if (state.threadPostId != null) unawaited(_reloadThread(gen));
        return;
      }
    }
    final page = await _repo.messages(accountId, conversation);
    if (gen != _generation || isClosed) return;
    page.match((_) => _markReadIfSeen(), (p) {
      final stamp = newestStamp(p.messages);
      if (stamp != null && (_watermark == null || stamp.isAfter(_watermark!))) {
        _watermark = stamp;
      }
      final fresh = {for (final m in p.messages) m.id: m};
      final oldest = p.messages.isEmpty ? null : p.messages.last.createdAt;
      final merged = [
        ...p.messages,
        for (final m in state.messages)
          if (!fresh.containsKey(m.id) &&
              (oldest == null || m.createdAt.isBefore(oldest)))
            m,
      ];
      if (merged.length != state.messages.length ||
          !_sameList(merged, state.messages)) {
        emit(state.copyWith(messages: merged));
        _cache();
      }
      _markReadIfSeen();
    });
    if (state.threadPostId != null) unawaited(_reloadThread(gen));
  }

  /// One poll, now — what the timer does every [pollInterval].
  @visibleForTesting
  Future<void> pollNow() => _refresh(_generation);

  /// Each message in [d] replaces the one with its id, or arrives. Graph's
  /// delta also reports a reaction to a message weeks back: one older than
  /// anything shown is not loaded yet, and inserting it would sit it below
  /// the history with a gap above — "load older" reaches it in its place.
  void _applyDelta(ChatMessageDelta d) {
    final w = d.watermark;
    if (w != null && (_watermark == null || w.isAfter(_watermark!))) {
      _watermark = w;
    }
    if (d.messages.isEmpty) return;
    final byId = {for (final m in state.messages) m.id: m};
    final oldestShown = state.messages.lastOrNull?.createdAt;
    var changed = false;
    for (final m in d.messages) {
      final shown = byId.containsKey(m.id);
      if (!shown &&
          oldestShown != null &&
          m.createdAt.isBefore(oldestShown)) {
        continue;
      }
      if (byId[m.id] != m) {
        byId[m.id] = m;
        changed = true;
      }
    }
    if (changed) {
      emit(state.copyWith(
          messages: byId.values.toList()
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt))));
      _cache();
    }
    _markReadIfSeen();
  }

  static bool _sameList(List<ChatMessage> a, List<ChatMessage> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> loadOlder() async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    final next = state.nextLink;
    if (accountId == null ||
        conversation == null ||
        next == null ||
        state.loadingOlder) {
      return;
    }
    final gen = _generation;
    emit(state.copyWith(loadingOlder: true));
    final page = await _repo.messages(accountId, conversation, nextLink: next);
    if (gen != _generation || isClosed) return;
    page.match(
      (f) => emit(state.copyWith(loadingOlder: false, error: () => _messageOf(f))),
      (p) {
        // Messages the cache supplied below the fresh page come again here:
        // the server's copy wins — edits, reactions, a workspace emoji the
        // cached rendering predates — and new ones go on the end.
        final fresh = {for (final m in p.messages) m.id: m};
        final shown = {for (final m in state.messages) m.id};
        emit(state.copyWith(
          messages: [
            for (final m in state.messages) fresh[m.id] ?? m,
            ...p.messages.where((m) => !shown.contains(m.id)),
          ],
          nextLink: () => p.nextLink,
          loadingOlder: false,
        ));
        if (p.messages.any((m) => shown.contains(m.id))) _cache();
      },
    );
  }

  /// Whether [m] is the user's own and its provider lets it be edited here.
  bool canEdit(ChatMessage m) {
    final accountId = state.accountId;
    final conversation = state.conversation;
    final own = state.ownUserId;
    return accountId != null &&
        conversation != null &&
        own != null &&
        m.senderUserId == own &&
        !m.isDeleted &&
        !m.isSystem &&
        m.editableText != null &&
        _repo.canEdit(accountId, conversation);
  }

  /// Whether [m] is the user's own and its provider lets it be deleted here.
  /// Unlike [canEdit], a message plain text cannot say again (a mention, a
  /// file) can still go.
  bool canDelete(ChatMessage m) {
    final accountId = state.accountId;
    final conversation = state.conversation;
    final own = state.ownUserId;
    return accountId != null &&
        conversation != null &&
        own != null &&
        m.senderUserId == own &&
        !m.isDeleted &&
        !m.isSystem &&
        _repo.canDelete(accountId, conversation);
  }

  /// Whether the open conversation can be renamed here.
  bool get canRename {
    final accountId = state.accountId;
    final conversation = state.conversation;
    return accountId != null &&
        conversation != null &&
        _repo.canRename(accountId, conversation);
  }

  /// Whether a pasted picture can be sent in the open conversation. Not
  /// before it exists: a one-on-one is started with text.
  bool get canSendImage {
    final accountId = state.accountId;
    final conversation = state.conversation;
    return accountId != null &&
        conversation != null &&
        _repo.canSendImage(accountId, conversation);
  }

  /// Whether a dropped file that is not a picture can be sent in the open
  /// conversation (Slack and Google Chat; not Teams).
  bool get canSendAnyFile {
    final accountId = state.accountId;
    final conversation = state.conversation;
    return accountId != null &&
        conversation != null &&
        _repo.canSendAnyFile(accountId, conversation);
  }

  /// Whether [file] can be sent in the open conversation.
  bool canSendFile(ChatOutgoingFile file) =>
      file.isPicture ? canSendImage : canSendAnyFile;

  /// Where files dropped now would go: the open conversation, and the open
  /// thread when they were dropped on it. Taken when the drop lands, before
  /// the files are read, so [sendFiles] can tell the user moved on.
  ChatDropTarget dropTarget({bool inThread = false}) => (
        accountId: state.accountId,
        conversationId: state.conversation?.id,
        threadPostId: inThread && threads ? state.threadPostId : null,
      );

  /// Dropped files waiting behind the ones being sent.
  Future<void> _drops = Future.value();

  /// Sends files dropped on the conversation, at once — no staging under the
  /// box, as Slack does only with Shift held — each as a message of its own,
  /// one after another, to [target] ([dropTarget], in the thread when it
  /// names one). The box's text and any pasted picture stay where they are.
  /// Stops with an error, sending nothing more, once the conversation or
  /// thread is no longer [target]; [refused] is why some dropped items were
  /// not read (a folder, too large), shown when nothing else goes wrong.
  Future<void> sendFiles(
    List<ChatOutgoingFile> files, {
    required ChatDropTarget target,
    String? refused,
  }) =>
      _drops = _drops.then((_) => _sendDropped(files, target, refused));

  Future<void> _sendDropped(
    List<ChatOutgoingFile> files,
    ChatDropTarget target,
    String? refused,
  ) async {
    void fail(String message) {
      if (!isClosed) emit(state.copyWith(error: () => message));
    }

    bool moved() =>
        isClosed ||
        dropTarget(inThread: target.threadPostId != null) != target;

    for (final (i, file) in files.indexed) {
      // One send at a time: a message being sent would turn this one away.
      if (!isClosed && state.sending) {
        await stream.firstWhere((s) => !s.sending, orElse: () => state);
      }
      if (moved()) {
        if (!isClosed) {
          fail('${file.name} was not sent: the conversation changed '
              'before it went.');
        }
        return;
      }
      if (!canSendFile(file)) {
        fail(file.isPicture
            ? 'Pictures cannot be sent in this conversation.'
            : '${file.name} was not sent: only PNG, JPEG and GIF pictures '
                'can be sent in this conversation.');
        return;
      }
      final sent = await send('',
          inThread: target.threadPostId != null, file: file);
      if (!sent) {
        // A failed send has said why; the ones behind it are named.
        final rest = files.skip(i + 1).map((f) => f.name).toList();
        if (rest.isNotEmpty && !isClosed) {
          final why = state.error;
          fail([?why, 'Not sent: ${rest.join(', ')}.'].join(' '));
        }
        return;
      }
    }
    if (refused != null) fail(refused);
  }

  /// Renames the open conversation to [title]. Null when it was renamed
  /// ([ChatConversationState.conversation] then carries the new title),
  /// otherwise why not, for the rename dialog to show.
  Future<String?> rename(String title) async {
    final trimmed = title.trim();
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (trimmed.isEmpty) return 'A name is needed.';
    if (accountId == null || conversation == null) {
      return 'No conversation is open.';
    }
    final gen = _generation;
    final result =
        await _repo.renameConversation(accountId, conversation, trimmed);
    return result.match(
      (f) => f is AuthFailure || f is NetworkFailure
          ? _messageOf(f)
          : 'Could not rename it: ${f.message}',
      (renamed) {
        if (gen == _generation && !isClosed) {
          emit(state.copyWith(conversation: () => renamed));
        }
        return null;
      },
    );
  }

  /// Whether the open conversation is one whose people can be added and
  /// removed (a group chat or channel; see
  /// `ChatRemoteDatasource.canManageMembers`). A permission still to be
  /// granted is [memberConsent]'s to say.
  bool get canManageMembers {
    final accountId = state.accountId;
    final conversation = state.conversation;
    return accountId != null &&
        conversation != null &&
        _repo.canManageMembers(accountId, conversation);
  }

  /// The account [conversation] is open under, or null once another
  /// conversation is open: a members dialog never changes a conversation it
  /// was not opened for.
  String? _accountOf(ChatConversation conversation) =>
      state.conversation?.key == conversation.key ? state.accountId : null;

  static const _moved =
      'Another conversation is open now; close this and try again.';

  /// [conversation]'s members, the user and owners first, then by name; or
  /// why they could not be read.
  Future<({ChatRoster? roster, String? error})> loadMembers(
      ChatConversation conversation) async {
    final accountId = _accountOf(conversation);
    if (accountId == null) return (roster: null, error: _moved);
    final result = await _repo.conversationMembers(accountId, conversation);
    return result.match(
      (f) => (roster: null, error: _memberError(f, 'read who is in it')),
      (r) => (
        roster: ChatRoster(
            members: sortMemberships(r.members), teamWide: r.teamWide),
        error: null,
      ),
    );
  }

  /// Which member changes in [conversation] still need the user to grant a
  /// permission; none once another conversation is open (nothing is done
  /// there anyway).
  Future<ChatMemberConsent> memberConsent(
      ChatConversation conversation) async {
    final accountId = _accountOf(conversation);
    if (accountId == null) return ChatMemberConsent.none;
    try {
      return await _repo.memberConsent(accountId, conversation);
    } catch (e) {
      // The change itself reports what is wrong.
      debugPrint('[Chat] member consent check failed: $e');
      return ChatMemberConsent.none;
    }
  }

  /// Asks for the permission [memberConsent] says is missing. Null once
  /// granted, otherwise why not.
  Future<String?> requestMemberConsent(ChatConversation conversation) async {
    final accountId = _accountOf(conversation);
    if (accountId == null) return _moved;
    final result = await _repo.requestMemberConsent(accountId, conversation);
    return result.match(
      (f) => f is NetworkFailure
          ? _messageOf(f)
          : 'The permission was not granted: ${f.message}',
      (granted) => granted
          ? null
          : 'The permission was not granted. If your organisation\'s '
              'administrator has to approve it, ask them to.',
    );
  }

  /// Whether the members dialog offers a choice of whether someone added
  /// to [conversation] sees its earlier messages (a Microsoft 365 group
  /// chat).
  bool canChooseMemberHistory(ChatConversation conversation) {
    final accountId = _accountOf(conversation);
    return accountId != null &&
        _repo.canChooseMemberHistory(accountId, conversation);
  }

  /// Adds whoever receives mail at [recipient] — a bare address, or a
  /// picked contact's `Name <address>` — to [conversation], seeing its
  /// earlier messages with [shareHistory]; the membership when added,
  /// otherwise why not.
  Future<({ChatMembership? added, String? error})> addMember(
      ChatConversation conversation, String recipient,
      {bool shareHistory = false}) async {
    final address =
        (RegExp(r'<([^>]+)>').firstMatch(recipient)?.group(1) ?? recipient)
            .trim();
    if (!address.contains('@')) {
      return (added: null, error: 'Pick someone with an email address.');
    }
    final accountId = _accountOf(conversation);
    if (accountId == null) return (added: null, error: _moved);
    final result = await _repo.addMember(accountId, conversation, address,
        shareHistory: shareHistory);
    return result.match(
      (f) => (added: null, error: _memberError(f, 'add $address')),
      (m) {
        _forgetRoster(accountId, conversation);
        return (added: m, error: null);
      },
    );
  }

  /// Takes [membership] out of [conversation]. Null when removed, otherwise
  /// why not.
  Future<String?> removeMember(
      ChatConversation conversation, ChatMembership membership) async {
    final accountId = _accountOf(conversation);
    if (accountId == null) return _moved;
    final result =
        await _repo.removeMember(accountId, conversation, membership);
    return result.match(
      (f) => _memberError(f, 'remove ${membership.member.displayName}'),
      (_) {
        _forgetRoster(accountId, conversation);
        return null;
      },
    );
  }

  /// Takes the user ([you], their own membership) out of [conversation] and,
  /// while it is still the one open, closes it. Null when left, otherwise
  /// why not.
  Future<String?> leave(
      ChatConversation conversation, ChatMembership you) async {
    final accountId = _accountOf(conversation);
    if (accountId == null) return _moved;
    final result = await _repo.leave(accountId, conversation, you);
    return result.match(
      (f) => switch (f) {
        ServerFailure(statusCode: 403) =>
          'You are not allowed to leave ${conversation.title}.',
        _ => _memberError(f, 'leave ${conversation.title}'),
      },
      (_) {
        _forgetRoster(accountId, conversation);
        if (!isClosed && state.conversation?.key == conversation.key) {
          clear();
        }
        return null;
      },
    );
  }

  /// After the members dialog changed [conversation]: it as the server now
  /// lists it — a group chat's members, and the title an untitled one takes
  /// from them. Null when it is no longer open or not found.
  Future<ChatConversation?> refreshConversation(
      ChatConversation conversation) async {
    final accountId = _accountOf(conversation);
    if (accountId == null) return null;
    final result = await _repo.conversations(accountId, refresh: true);
    final fresh = result
        .getOrElse((_) => const [])
        .where((c) => c.key == conversation.key)
        .firstOrNull;
    if (fresh == null ||
        isClosed ||
        state.conversation?.key != conversation.key) {
      return null;
    }
    // Only what a change of members moves; the rest of the open
    // conversation (its read marker, activity) stays as the window has it.
    // Built whole: copyWith takes a new title for a name, and an untitled
    // chat must stay titled by its members.
    final o = state.conversation!;
    final open = ChatConversation(
      id: o.id,
      kind: o.kind,
      title: fresh.title,
      teamId: o.teamId,
      teamName: o.teamName,
      lastActivity: o.lastActivity,
      lastMessagePreview: o.lastMessagePreview,
      members: fresh.members,
      threaded: o.threaded,
      unread: o.unread,
      noMessages: o.noMessages,
      untitled: fresh.untitled,
      readUpTo: o.readUpTo,
    );
    emit(state.copyWith(conversation: () => open));
    return open;
  }

  /// A change of members makes the `@` roster stale.
  void _forgetRoster(String accountId, ChatConversation conversation) =>
      _rosters.remove('$accountId|${conversation.id}');

  static String _memberError(Failure f, String what) => switch (f) {
        AuthFailure() || NetworkFailure() => _messageOf(f),
        ServerFailure(statusCode: 403) =>
          'You are not allowed to change who is in this conversation.',
        _ => 'Could not $what: ${f.message}',
      };

  /// The user first, then owners, then everyone else by name.
  @visibleForTesting
  static List<ChatMembership> sortMemberships(List<ChatMembership> list) {
    int rank(ChatMembership m) => m.isYou ? 0 : (m.isOwner ? 1 : 2);
    return [...list]..sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        return r != 0
            ? r
            : a.member.displayName
                .toLowerCase()
                .compareTo(b.member.displayName.toLowerCase());
      });
  }

  /// Points a composer — the thread's when [inThread] — at [m]: its next
  /// [saveEdit] replaces [m]'s text.
  void startEdit(ChatMessage m, {bool inThread = false}) {
    if (!canEdit(m) || state.sending) return;
    emit(state.copyWith(
        editing: () => m, editingInThread: inThread, error: () => null));
  }

  void cancelEdit() {
    if (state.editing != null) emit(state.copyWith(editing: () => null));
  }

  /// The newest of the user's messages that can be edited — in the open
  /// thread (its replies, then its post) when [inThread] — for Up in an
  /// empty composer.
  ChatMessage? lastEditable({required bool inThread}) => inThread
      ? [...state.threadReplies.reversed, ?state.threadPost]
          .where(canEdit)
          .firstOrNull
      : state.messages.where(canEdit).firstOrNull;

  /// Replaces the text of the message being edited
  /// ([ChatConversationState.editing]) with [text].
  Future<bool> saveEdit(String text) async {
    final trimmed = text.trim();
    final accountId = state.accountId;
    final conversation = state.conversation;
    final target = state.editing;
    if (trimmed.isEmpty ||
        accountId == null ||
        conversation == null ||
        target == null ||
        state.sending) {
      return false;
    }
    return _saveEdit(accountId, conversation, target, trimmed);
  }

  Future<bool> _saveEdit(String accountId, ChatConversation conversation,
      ChatMessage target, String text) async {
    if (text == target.editableText?.trim()) {
      cancelEdit();
      return true;
    }
    final gen = _generation;
    emit(state.copyWith(sending: true, error: () => null));
    final result =
        await _repo.editMessage(accountId, conversation, target, text);
    if (gen != _generation || isClosed) return false;
    return result.match(
      (f) {
        // The edit stays open with the text, to try again or cancel. A
        // refusal is about this message (too old, a policy), not chat as a
        // whole, so it is not worded as [_messageOf] words a 403.
        final why = f is AuthFailure || f is NetworkFailure
            ? _messageOf(f)
            : 'Could not edit the message: ${f.message}';
        emit(state.copyWith(sending: false, error: () => why));
        return false;
      },
      (edited) {
        _swap(edited.id, (_) => edited,
            (s) => s.copyWith(sending: false, editing: () => null));
        return true;
      },
    );
  }

  /// Deletes [m], one of the user's own: shown as "Deleted message" once the
  /// server has done it, and an edit of it left. Right: whether it went.
  Future<bool> deleteMessage(ChatMessage m) async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (!canDelete(m) || accountId == null || conversation == null) {
      return false;
    }
    final gen = _generation;
    final result = await _repo.deleteMessage(accountId, conversation, m);
    if (gen != _generation || isClosed) return false;
    return result.match(
      (f) {
        emit(state.copyWith(
            error: () => f is AuthFailure || f is NetworkFailure
                ? _messageOf(f)
                : 'Could not delete the message: ${f.message}'));
        return false;
      },
      (_) {
        _swap(
            m.id,
            (x) => x.asDeleted(),
            (s) => s.editing?.id == m.id
                ? s.copyWith(editing: () => null)
                : s);
        return true;
      },
    );
  }

  /// [state] with message [id] — in the list, under its post, or in the open
  /// thread — replaced by [change] of it, then [also], emitted and cached.
  void _swap(
    String id,
    ChatMessage Function(ChatMessage) change, [
    ChatConversationState Function(ChatConversationState)? also,
  ]) {
    ChatMessage swap(ChatMessage m) => m.id == id
        ? change(m)
        : m.replies.any((r) => r.id == id)
            ? m.withReplies([for (final r in m.replies) swap(r)])
            : m;
    final next = state.copyWith(
      messages: [for (final m in state.messages) swap(m)],
      threadReplies: [for (final m in state.threadReplies) swap(m)],
    );
    emit(also == null ? next : also(next));
    _cache();
  }

  /// Whether the user can react to [m] — anyone's message, not a deleted or
  /// system one.
  bool canReact(ChatMessage m) {
    final accountId = state.accountId;
    final conversation = state.conversation;
    return accountId != null &&
        conversation != null &&
        !m.isDeleted &&
        !m.isSystem &&
        _repo.canReact(accountId, conversation);
  }

  /// Whether [m] can be forwarded: anyone's, not deleted or a system note,
  /// with words, a picture or a file to carry.
  bool canForward(ChatMessage m) =>
      state.accountId != null &&
      state.conversation != null &&
      !m.isDeleted &&
      !m.isSystem &&
      (m.bodyHtml.trim().isNotEmpty || m.files.isNotEmpty);

  /// Where a forward can go: the account's conversations — the cache on
  /// disk at once ([cached]), then the server's list. Never the person of a
  /// one-on-one not started yet.
  Future<List<ChatConversation>> forwardTargets({bool cached = false}) async {
    final accountId = state.accountId;
    if (accountId == null) return const [];
    if (cached) return _repo.cachedConversations(accountId);
    return (await _repo.conversations(accountId)).getOrElse((_) => const []);
  }

  /// Forwards [m] to [target], one of the same account's conversations, with
  /// [note] above it ([ForwardChatMessage]). Null when it went, else why
  /// not — for the forward dialog, not the conversation's error banner: the
  /// message goes somewhere the user is not looking. What went to the open
  /// conversation shows in it at once; [ChatForwardResult.notSent] names
  /// what stayed behind.
  Future<({ChatForwardResult? result, String? error})> forward(
      ChatMessage m, ChatConversation target,
      {String note = ''}) async {
    final accountId = state.accountId;
    if (accountId == null || !canForward(m)) {
      return (result: null, error: 'This message cannot be forwarded.');
    }
    final gen = _generation;
    final r = await ForwardChatMessage(_repo)(ForwardChatMessageParams(
        accountId: accountId, target: target, message: m, note: note));
    return r.match(
      (f) => (result: null, error: _messageOf(f)),
      (done) {
        if (gen == _generation &&
            !isClosed &&
            state.conversation?.key == target.key) {
          final have = {for (final x in state.messages) x.id};
          emit(state.copyWith(messages: [
            ...done.sent.reversed.where((x) => !have.contains(x.id)),
            ...state.messages,
          ]));
          _cache();
        }
        return (result: done, error: null);
      },
    );
  }

  /// Whether [r] is known to include the user's own reaction.
  bool isOwnReaction(ChatReaction r) {
    final own = state.ownUserId;
    return own != null && r.userIds.contains(own);
  }

  /// Who gave [r], as the chip's hover names them: "You" first, then the
  /// others by the conversation's roster or the names they wrote under
  /// ([mentionable] — the roster is fetched once per conversation), and
  /// "N others" for the rest the provider counted but did not name (Slack
  /// lists only some). Google's summaries name no one, so its reactors are
  /// asked of the server (`ChatRepository.reactors`). Empty when no one is
  /// named at all.
  Future<List<String>> reactorNames(ChatMessage m, ChatReaction r) async {
    var ids = r.userIds;
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (ids.isEmpty && accountId != null && conversation != null) {
      ids = (await _repo.reactors(accountId, conversation, m, r.emoji))
              .getOrElse((_) => null) ??
          const [];
    }
    if (ids.isEmpty) return const [];
    final known = {
      for (final m in await mentionable())
        ?m.userId: m.displayName,
    };
    final own = state.ownUserId;
    final names = <String>[];
    var unnamed = 0;
    var you = false;
    for (final id in ids.toSet()) {
      if (id == own) {
        you = true;
      } else if (known[id] case final name? when name.trim().isNotEmpty) {
        names.add(name.trim());
      } else {
        unnamed++;
      }
    }
    final named = names.length + (you ? 1 : 0);
    if (r.count - named > unnamed) unnamed = r.count - named;
    return [
      if (you) 'You',
      ...names,
      if (unnamed > 0) unnamed == 1 ? '1 other' : '$unnamed others',
    ];
  }

  /// Adds the user's [emoji] reaction to [m]. Nothing when the user's is
  /// already there (as far as the provider says who reacted); counted once
  /// the server has it, and only if it was new.
  Future<void> react(ChatMessage m, String emoji) async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (!canReact(m) || accountId == null || conversation == null) return;
    bool given(ChatMessage x) =>
        x.reactions.any((r) => r.emoji == emoji && isOwnReaction(r));
    if (given(m)) return;
    final gen = _generation;
    final result = await _repo.react(accountId, conversation, m, emoji);
    if (gen != _generation || isClosed) return;
    result.match(
      (f) => emit(state.copyWith(
          error: () => f is AuthFailure || f is NetworkFailure
              ? _messageOf(f)
              : 'Could not add the reaction: ${f.message}')),
      (added) {
        final own = state.ownUserId;
        if (!added) {
          // Already the user's (Google names no one who reacted): say so,
          // so the next tap takes it off.
          if (own != null) _swap(m.id, (x) => x.withReactor(emoji, own));
          return;
        }
        // A poll may have brought the reaction in while the call ran.
        _swap(m.id,
            (x) => given(x) ? x : x.withReaction(emoji, state.ownUserId));
      },
    );
  }

  /// Takes the user's own [emoji] reaction off [m] — only one known to be
  /// theirs ([isOwnReaction]). Taken off here once the server has done it;
  /// gone from the server already, it goes here too.
  Future<void> unreact(ChatMessage m, String emoji) async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (!canReact(m) || accountId == null || conversation == null) return;
    bool given(ChatMessage x) =>
        x.reactions.any((r) => r.emoji == emoji && isOwnReaction(r));
    if (!given(m)) return;
    final gen = _generation;
    final result = await _repo.unreact(accountId, conversation, m, emoji);
    if (gen != _generation || isClosed) return;
    result.match(
      (f) => emit(state.copyWith(
          error: () => f is AuthFailure || f is NetworkFailure
              ? _messageOf(f)
              : 'Could not remove the reaction: ${f.message}')),
      // A poll may have taken it off while the call ran.
      (_) => _swap(m.id,
          (x) => given(x) ? x.withoutReaction(emoji, state.ownUserId) : x),
    );
  }

  /// Sends [text] to the open conversation — to the open thread when
  /// [inThread] (the thread's composer) — or starts the one-on-one with
  /// [ChatConversationState.person]. Never touches an edit in progress: the
  /// composer that holds it calls [saveEdit] instead. The list's composer
  /// never answers in a thread, even with one open beside it. [file] goes
  /// with the text, which may then be empty; only where [canSendFile].
  /// [mentions] are the people picked from the `@` typeahead
  /// ([mentionable]); any still written as `@Name` are tagged.
  /// True when the server took it — even if the user has since opened
  /// another conversation, so the composer can drop its draft.
  Future<bool> send(
    String text, {
    bool inThread = false,
    ChatOutgoingFile? file,
    List<ChatMember> mentions = const [],
  }) async {
    final trimmed = text.trim();
    final accountId = state.accountId;
    if ((trimmed.isEmpty && file == null) ||
        accountId == null ||
        state.sending) {
      return false;
    }
    if (file != null && !canSendFile(file)) {
      emit(state.copyWith(
          error: () => file.isPicture
              ? 'Pictures cannot be sent in this conversation.'
              : 'Files cannot be sent in this conversation.'));
      return false;
    }
    final gen = _generation;
    emit(state.copyWith(sending: true, error: () => null));

    final conversation = state.conversation;
    final person = state.person;
    if (conversation == null) {
      if (person == null) {
        emit(state.copyWith(sending: false));
        return false;
      }
      final started = await _repo.startOneOnOne(
          accountId, person.email, person.name, trimmed);
      // Moved off meanwhile: nothing to show, but it went.
      if (gen != _generation || isClosed) return started.isRight();
      return started.match(
        (f) {
          emit(state.copyWith(sending: false, error: () => _messageOf(f)));
          return false;
        },
        (r) {
          final (chat, sent) = r;
          emit(state.copyWith(
            sending: false,
            conversation: () => chat,
            messages: [sent],
          ));
          unawaited(_learnOwnId(accountId, chat, gen));
          _startPolling(gen);
          return true;
        },
      );
    }

    final threadPost = inThread && threads ? state.threadPost : null;
    final threadId = threadPost?.id;
    final sent = await _repo.sendMessage(accountId, conversation, trimmed,
        replyTo: threadPost, file: file, mentions: mentions);
    if (gen != _generation || isClosed) return sent.isRight();
    return sent.match(
      (f) {
        emit(state.copyWith(sending: false, error: () => _messageOf(f)));
        return false;
      },
      (m) {
        if (threadId != null) {
          // The post counts it at once; its "N replies" was the server's.
          _swap(threadId, (p) => p.withOneMoreReply(),
              (s) => s.copyWith(
                  sending: false, threadReplies: [...s.threadReplies, m]));
        } else {
          emit(state.copyWith(
              sending: false,
              messages: [m, ...state.messages],
              readUpTo: () => null));
          _cache();
        }
        return true;
      },
    );
  }

  /// The roster [mentionable] fetched, per `account|conversation` — asked
  /// once on the first `@` and kept while the cubit lives.
  final _rosters = <String, Future<List<ChatMember>>>{};

  /// Who the open conversation's composer can tag with `@`: its members as
  /// the provider lists them, then anyone who has written in it that the
  /// roster missed (all there is for a Microsoft 365 channel, whose roster
  /// needs a scope NightMail does not hold), never the user. Empty with no
  /// conversation open — a one-on-one not yet started has nobody to tag.
  /// The roster is fetched once; the senders are read afresh each call, so
  /// someone who has just written (or an older page) is offered too.
  Future<List<ChatMember>> mentionable() async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (accountId == null || conversation == null) return const [];
    final key = '$accountId|${conversation.id}';
    final roster = await (_rosters[key] ??= _repo
        .mentionable(accountId, conversation)
        .then((r) => r.getOrElse((_) {
              // Asked again next time, rather than an empty list for good.
              _rosters.remove(key);
              return const <ChatMember>[];
            })));
    if (isClosed || state.conversation?.id != conversation.id) return const [];
    final own = state.ownUserId;
    final seen = <String>{?own};
    final out = <ChatMember>[];
    for (final m in roster) {
      if (m.userId case final id? when seen.add(id)) out.add(m);
    }
    for (final m in [...state.threadReplies, ...state.messages]) {
      final id = m.senderUserId;
      final name = m.senderName.trim();
      if (id == null ||
          name.isEmpty ||
          m.isSystem ||
          m.isDeleted ||
          m.senderIsApp) {
        continue;
      }
      if (seen.add(id)) out.add(ChatMember(displayName: name, userId: id));
    }
    return out;
  }

  /// An `<img src>` in the open conversation, for the message renderer.
  Future<Uint8List?> image(String src) {
    final accountId = state.accountId;
    return accountId == null
        ? Future.value()
        : _repo.image(accountId, src);
  }

  /// A `<video src>` in the open conversation, for the player.
  Future<Either<Failure, ChatVideo>> video(
    String src, {
    required String dir,
    ChatVideoProgress? onProgress,
    Future<void>? cancelled,
  }) {
    final accountId = state.accountId;
    if (accountId == null) {
      return Future.value(
          const Left(UnsupportedFailure(message: 'No conversation is open')));
    }
    return _repo.video(accountId, src,
        dir: dir, onProgress: onProgress, cancelled: cancelled);
  }

  /// A [ChatFile] in the open conversation, to open or save.
  Future<Either<Failure, Uint8List>> file(String src) {
    final accountId = state.accountId;
    if (accountId == null) {
      return Future.value(
          const Left(UnsupportedFailure(message: 'No conversation is open')));
    }
    return _repo.file(accountId, src);
  }

  /// A sender's photo, for their avatar.
  Future<Uint8List?> photo(String userId) {
    final accountId = state.accountId;
    return accountId == null
        ? Future.value()
        : _repo.photo(accountId, userId);
  }

  /// How [m]'s sender can be called from their avatar: never the user
  /// themselves, an app, a system or deleted message, or a sender the
  /// provider names by no id.
  ChatCalling callingFor(ChatMessage m) {
    final accountId = state.accountId;
    final id = m.senderUserId;
    if (accountId == null ||
        state.conversation == null ||
        id == null ||
        id.isEmpty ||
        id == state.ownUserId ||
        m.senderIsApp ||
        m.isSystem ||
        m.isDeleted) {
      return ChatCalling.none;
    }
    return _repo.calling(accountId);
  }

  /// Whether calling from the open conversation needs the user's
  /// permission first (Google's Meet scope) — the view says so before
  /// [callLink] opens the browser for it.
  Future<bool> callNeedsConsent() async {
    final accountId = state.accountId;
    return accountId != null && await _repo.callNeedsConsent(accountId);
  }

  /// The link that hands a call with [m]'s sender to the chat system's own
  /// app or web page, or null (with [ChatConversationState.error] set) when
  /// it could not be had. On a NightMail Server this already rings them; on
  /// Google Chat it sends them the meeting's link, after asking for
  /// permission to make meetings where that is still needed.
  ///
  /// The consent can sit in the browser for minutes: if the user has moved
  /// to another conversation by then, nothing is made or sent.
  Future<String?> callLink(ChatMessage m, {required bool video}) async {
    try {
      return await _callLink(m, video: video);
    } catch (e) {
      // Nothing above the avatar's tap handler would catch this: without it
      // a failed call is a click that does nothing, with nothing logged.
      debugPrint('[Call] failed: $e');
      if (!isClosed) {
        emit(state.copyWith(
            error: () => 'Could not call ${m.senderName}: $e'));
      }
      return null;
    }
  }

  Future<String?> _callLink(ChatMessage m, {required bool video}) async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    final calling = callingFor(m);
    if (calling == ChatCalling.none ||
        accountId == null ||
        conversation == null) {
      debugPrint('[Call] not offered: ${calling.name}, '
          'conversation ${conversation == null ? 'none' : 'open'}');
      return null;
    }
    final gen = _generation;
    final needsConsent = await _repo.callNeedsConsent(accountId);
    debugPrint('[Call] ${calling.name} in $accountId'
        '${needsConsent ? ', asking for consent' : ''}');
    if (needsConsent) {
      final consent = await _repo.requestCallConsent(accountId);
      debugPrint('[Call] consent: '
          '${consent.match((f) => 'failed: ${f.message}', (ok) => '$ok')}');
      if (gen != _generation || isClosed) return null;
      final granted = consent.match((f) {
        emit(state.copyWith(
            error: () =>
                'Could not ask Google for permission to call: ${f.message}'));
        return false;
      }, (ok) {
        if (!ok) {
          emit(state.copyWith(
              error: () => 'Calling ${m.senderName} needs permission to '
                  'create Google Meet meetings.'));
        }
        return ok;
      });
      if (!granted) return null;
    }
    final person =
        ChatMember(displayName: m.senderName, userId: m.senderUserId);
    final result = await _repo.callLink(accountId, conversation, person,
        video: video);
    debugPrint('[Call] link: '
        '${result.match((f) => 'failed: ${f.message}', (l) => l)}');
    if (gen != _generation || isClosed) return null;
    return result.match(
      (f) {
        emit(state.copyWith(
            error: () => f is AuthFailure || f is NetworkFailure
                ? _messageOf(f)
                : 'Could not call ${m.senderName}: ${f.message}'));
        return null;
      },
      (link) => link,
    );
  }

  /// Whether a message in the open conversation can be answered in a thread
  /// of its own: a channel's post, a threaded space's, and a Slack DM's.
  bool get threads {
    final accountId = state.accountId;
    final conversation = state.conversation;
    if (conversation == null) return false;
    return conversation.hasThreads ||
        (accountId != null && _repo.canThread(accountId, conversation));
  }

  /// Opens a post's (or, where [threads], a message's) replies.
  Future<void> openThread(String postId) async {
    final post = state.messages.where((m) => m.id == postId).firstOrNull;
    emit(state.copyWith(
      threadPostId: () => postId,
      threadReplies: post?.replies ?? const [],
      threadLoading: true,
      editing: state.editingInThread ? () => null : null,
      editingInThread: false,
    ));
    await _reloadThread(_generation);
  }

  void closeThread() => emit(state.copyWith(
      threadPostId: () => null,
      threadReplies: const [],
      threadLoading: false,
      editing: state.editingInThread ? () => null : null,
      editingInThread: false));

  Future<void> _reloadThread(int gen) async {
    final accountId = state.accountId;
    final conversation = state.conversation;
    final postId = state.threadPostId;
    final post = state.threadPost;
    if (accountId == null ||
        conversation == null ||
        postId == null ||
        post == null) {
      return;
    }
    final replies = await _repo.replies(accountId, conversation, post);
    if (gen != _generation || isClosed || state.threadPostId != postId) return;
    replies.match(
      (f) => emit(state.copyWith(threadLoading: false, error: () => _messageOf(f))),
      (r) {
        emit(state.copyWith(threadReplies: r, threadLoading: false));
        _markReadIfSeen();
      },
    );
  }

  void _fail(Failure f) {
    final server = f is ServerFailure ? f.statusCode : null;
    // The pane shows a short line; the provider's own words go to the log.
    debugPrint('[Chat] failed: ${f.runtimeType}'
        '${server != null ? ' $server' : ''} — ${f.message}');
    emit(state.copyWith(
      loading: false,
      sending: false,
      // A server answering chat routes with 400/501 has no chat to offer.
      unavailable: server == 400 || server == 501 || f is UnsupportedFailure,
      error: () => _messageOf(f),
    ));
  }

  /// A chat failure as the user reads it — also the reading pane's "Share
  /// to chat" dialog's wording.
  static String messageOf(Failure f) => _messageOf(f);

  static String _messageOf(Failure f) => switch (f) {
        AuthFailure() => 'Sign in again to use chat (Settings > Accounts).',
        NetworkFailure() => 'Offline — chat will load when you reconnect.',
        // A 403 is any refusal — an admin policy, the Cloud project's Chat
        // API, a scope the call needs. The bare sentence hid which, so a Chat
        // that had worked an hour earlier read as never set up (December
        // 2026): keep the provider's reason when it gave one.
        ServerFailure(statusCode: 403, :final message) =>
          _isBareStatus(message, 403)
              ? 'Chat is not enabled for this account.'
              : 'Chat is not enabled for this account: $message',
        _ => f.message,
      };

  /// The datasources' stand-in when a response carried no message.
  static bool _isBareStatus(String message, int status) =>
      message.isEmpty || message == 'Server error ($status)';

  /// What this cubit shows is what [ChatViewing] says this window is
  /// reading: no notification for it while the app is in front.
  @override
  void onChange(Change<ChatConversationState> change) {
    super.onChange(change);
    final accountId = change.nextState.accountId;
    final conversation = change.nextState.conversation;
    if (accountId != null && conversation != null) {
      ChatViewing.open(this, accountId, conversation.key);
    } else {
      ChatViewing.close(this);
    }
  }

  @override
  Future<void> close() {
    ChatViewing.close(this);
    _lifecycle?.dispose();
    _poll?.cancel();
    composerFocus.dispose();
    return super.close();
  }
}
