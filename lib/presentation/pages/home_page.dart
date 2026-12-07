import 'dart:async';
import 'dart:convert';

import 'package:app_links/app_links.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';

import '../../core/platform/sub_window_session.dart';
import '../../core/platform/window_utils.dart';
import '../../domain/entities/email.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../core/theme/app_colors.dart';
import '../../domain/entities/email_folder.dart';
import '../../domain/usecases/get_email.dart';
import '../../core/settings/app_settings.dart';
import '../../infrastructure/calendar/calendar_cache_sync_service.dart';
import '../../infrastructure/migration/account_migration_service.dart';
import '../../infrastructure/notifications/calendar_reminder_service.dart';
import '../../infrastructure/notifications/notification_action.dart';
import '../../infrastructure/notifications/notification_service.dart';
import '../../infrastructure/notifications/reminder_reconcile_channel.dart';
import '../../infrastructure/notifications/task_reminder_service.dart';
import '../../infrastructure/share/share_intent_service.dart';
import '../../infrastructure/sync/folder_backfill_service.dart';
import '../../injection_container.dart';
import '../blocs/account/account_cubit.dart';
import '../blocs/calendar/calendar_bloc.dart';
import '../blocs/calendar/calendar_event.dart';
import '../blocs/calendar/calendar_state.dart';
import '../blocs/tasks/overdue_tasks_cubit.dart';
import '../blocs/chat/chat_unread_cubit.dart';
import '../widgets/chat/chat_window_target.dart';
import '../blocs/update/update_cubit.dart';
import '../blocs/tasks/tasks_bloc.dart';
import '../blocs/tasks/tasks_event.dart';
import '../blocs/email_detail/email_detail_bloc.dart';
import '../blocs/email_detail/email_detail_event.dart';
import '../blocs/email_detail/email_detail_state.dart';
import '../blocs/email_list/email_list_bloc.dart';
import '../blocs/email_list/email_list_event.dart';
import '../blocs/folder_list/folder_list_bloc.dart';
import '../blocs/folder_list/folder_list_event.dart';
import '../blocs/folder_list/folder_list_state.dart';
import '../blocs/home/folder_auto_selection.dart';
import '../blocs/home/home_cubit.dart';
import '../blocs/mail_poller/mail_poller_cubit.dart';
import '../blocs/mail_poller/mail_poller_state.dart';
import '../blocs/commitments/commitments_cubit.dart';
import '../blocs/ai/ai_folder_cubit.dart';
import '../blocs/email_list/email_list_state.dart';
import '../widgets/contacts_access_notice.dart';
import '../widgets/meeting_reminder_host.dart';
import '../widgets/ai_day_panel.dart';
import '../widgets/chat/chat_panel.dart';
import '../widgets/chat/chat_read_relay.dart';
import '../widgets/chat/chat_unread_relay.dart';
import '../../infrastructure/accounts/account_manager.dart';
import '../../domain/repositories/chat_repository.dart';
import '../../infrastructure/accounts/chat_consent_channel.dart';
import '../widgets/email_list_panel.dart';
import '../widgets/email_selection.dart';
import '../widgets/folder_panel.dart';
import '../widgets/reading_pane.dart';
import 'calendar_page.dart';
import 'commitments_page.dart';
import 'compose_window.dart';
import 'mail_sent_channel.dart';
import 'settings_page.dart';
import 'tasks_page.dart';
import '../../core/platform/platform.dart';

DateTime _mondayOfWeek(DateTime date) {
  final daysFromMonday = (date.weekday - 1) % 7;
  return DateTime(date.year, date.month, date.day - daysFromMonday);
}

class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    // Not tied to any Bloc lifecycle — a plain periodic reconciler, started
    // once the home shell mounts alongside mail polling. startPeriodic()
    // cancels any existing timer first, so repeated builds are safe.
    sl<CalendarReminderService>().startPeriodic();
    sl<TaskReminderService>().startPeriodic();
    // Fills the calendar cache (today through four weeks) and expires meetings
    // older than a fortnight. Started here rather than in the calendar window on
    // purpose: it must run in the main window only, and the calendar has to find
    // the cache already warm the first time it is opened.
    sl<CalendarCacheSyncService>().startPeriodic();
    // Resumes any account migration left running/paused from a prior
    // session — main window only, same reasoning as the sync services above
    // (it needs a working, main-isolate get_it graph for token refresh).
    unawaited(sl<AccountMigrationService>().resumeAll());
    // Settings > General > "Keep opened folders offline". Main window only,
    // like the services above; start() reads the setting and is a no-op when
    // it is off or the walk is already running.
    unawaited(sl<FolderBackfillService>().start());
    // Sub-windows cannot reach the OS scheduler themselves, so they nudge the
    // main window to reconcile as soon as they change a reminder instead of
    // leaving it to the next 15-minute cycle. Re-registering only swaps the
    // handler, so repeated builds are safe here too.
    unawaited(ReminderReconcileChannel.listen(() async {
      await sl<CalendarReminderService>().reconcileAll();
      await sl<TaskReminderService>().reconcileAll();
    }));
    // The chat window's consent sign-ins run here, where the accounts live.
    unawaited(ChatConsentChannel.listen(
        sl<AccountManager>().requestChatAccess,
        calls: sl<AccountManager>().requestCallAccess,
        files: sl<AccountManager>().requestCloudDriveAccess,
        members: sl<AccountManager>().requestChatMemberAccessFor));
    // A chat read here un-bolds in the chat window at once, and the reverse.
    ChatReadRelay.start(sl<ChatRepository>());
    // The chat window bolds what the pane lists as unread.
    ChatUnreadRelay.serve(sl<ChatUnreadCubit>());
    // Calendar, Tasks, Chat and Commitments windows that were open at quit
    // open again, each where it was left. Once per process (a rebuild, or a
    // window closed since, must not bring one back).
    if (!kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
      unawaited(const SubWindowSession().reopen());
    }
    return MultiBlocProvider(
      providers: [
        BlocProvider.value(value: sl<AccountCubit>()),
        BlocProvider.value(
          value: sl<MailPollerCubit>()..initialize(),
        ),
        BlocProvider(
          create: (_) =>
              sl<FolderListBloc>()..add(const FolderListLoadRequested()),
        ),
        BlocProvider(create: (_) => sl<EmailListBloc>()),
        BlocProvider(create: (_) => sl<EmailDetailBloc>()),
        BlocProvider(create: (_) => HomeCubit(sl<AppSettings>())..load()),
        BlocProvider(create: (_) => sl<AiFolderCubit>()),
        BlocProvider(create: (_) => sl<CommitmentsCubit>()),
        BlocProvider(create: (_) => sl<CalendarBloc>()),
        BlocProvider(
          create: (_) =>
              sl<TasksBloc>()..add(const TasksLoadRequested()),
        ),
        BlocProvider.value(value: sl<OverdueTasksCubit>()..start()),
        BlocProvider.value(value: sl<ChatUnreadCubit>()..start()),
        // Started here, not when Settings opens: the dot on the Settings
        // icon has to be able to appear before the user goes looking.
        BlocProvider.value(value: sl<UpdateCubit>()..start()),
      ],
      child: const MeetingReminderHost(child: _HomeView()),
    );
  }
}

class _HomeView extends StatefulWidget {
  const _HomeView();

  @override
  State<_HomeView> createState() => _HomeViewState();
}

class _HomeViewState extends State<_HomeView> {
  final _appLinks = AppLinks();
  StreamSubscription<Uri>? _mailtoSub;
  StreamSubscription<NotificationAction>? _notifSub;
  StreamSubscription<void>? _shareSub;

  // The macOS app menu's "About NightMail" item is wired natively to invoke
  // this instead of the default orderFrontStandardAboutPanel: box — see
  // AppDelegate.swift's showAboutPanel(_:). Settings already opens on the
  // About section by default, so there's no separate about-only UI to build.
  static const _appMenuChannel =
      MethodChannel('au.com.sharpblue.nightmail/app_menu');

  /// The account whose folder selection is on screen, so a switch can file that
  /// selection under the account being *left* rather than the one arriving —
  /// the listener below is told only where it is going. Every switch comes
  /// through it, the account menu and a notification tap on another account's
  /// mail alike, so this is the one place the pairing has to hold.
  String? _accountShowing;

  /// Set when an account switch is what triggered the folder list reload, so
  /// the FolderListLoaded listener below knows to also request the mobile
  /// shell jump to the email list once it auto-selects the new account's
  /// Inbox — a plain folder-list refresh (poll cycle, pull-to-refresh) must
  /// not yank the user off whatever screen they're on.
  bool _pendingMobileInboxNavOnSwitch = false;

  @override
  void initState() {
    super.initState();
    final accountState = context.read<AccountCubit>().state;
    if (accountState is AccountsLoaded) {
      _accountShowing = accountState.activeAccount.id;
    }
    _appLinks.getInitialLink().then((uri) {
      if (uri?.scheme == 'mailto' && mounted) _handleMailto(uri!);
    });
    _mailtoSub = _appLinks.uriLinkStream
        .where((uri) => uri.scheme == 'mailto')
        .listen((uri) {
      if (mounted) _handleMailto(uri);
    });

    // Content shared from another app. The native side holds it until it is
    // taken, so one that launched the app is still waiting here — and the home
    // page only mounts once accounts have loaded, so compose has a sender.
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      _shareSub =
          sl<ShareIntentService>().arrivals.listen((_) => _openPendingShare());
      _openPendingShare();
    }

    // Subscribe to notification taps (real-time) and drain any cold-start action.
    final notifService = sl<NotificationService>();
    _notifSub = notifService.actions.listen((action) {
      if (mounted) _handleNotificationAction(action);
    });
    final pending = notifService.takePendingAction();
    if (pending != null) {
      // Defer to allow BLoCs to finish their first build cycle.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _handleNotificationAction(pending);
      });
    }

    // After the first frame, so the banner has a Scaffold to sit in.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(checkContactsAccess(context));
    });

    if (!kIsWeb && Platform.isMacOS) {
      _appMenuChannel.setMethodCallHandler((call) async {
        if (call.method == 'showAbout' && mounted) {
          await SettingsDialog.open(context);
        }
        return null;
      });
    }
  }

  @override
  void dispose() {
    _mailtoSub?.cancel();
    _notifSub?.cancel();
    _shareSub?.cancel();
    super.dispose();
  }

  void _handleNotificationAction(NotificationAction action) {
    switch (action) {
      case OpenEmailAction(:final emailId, :final accountId):
        _openEmailFromNotification(emailId, accountId);
      case OpenCalendarEventAction(:final eventId, :final startIso):
        _openCalendarEventFromNotification(eventId, startIso);
      case OpenTaskAction(:final taskId, :final listId, :final accountId):
        _openTaskFromNotification(taskId, listId, accountId);
      case OpenTasksAction(:final accountId):
        _openTaskFromNotification(null, null, accountId);
      case OpenChatAction(:final target):
        _openChatFromNotification(target);
    }
  }

  /// A chat notification: the Chat pane on its system and conversation —
  /// after switching account when it is another account's own chat (Slack
  /// workspaces are offered on every account). Phones push the chat screen.
  void _openChatFromNotification(Map<String, Object?> json) {
    final target = ChatWindowTarget.fromJson(json);
    if (target == null) return;

    void show() {
      context
          .read<ChatUnreadCubit>()
          .openFromNotification(target.sourceId, target.conversation);
      final home = context.read<HomeCubit>();
      if (MediaQuery.of(context).size.width < 600) {
        home.requestMobileChatNav();
      } else {
        home.showChat();
      }
    }

    final accountCubit = context.read<AccountCubit>();
    final accountState = accountCubit.state;
    if (accountState is AccountsLoaded) {
      final idx =
          accountState.accounts.indexWhere((a) => a.id == target.sourceId);
      if (idx >= 0 && idx != accountState.activeIndex) {
        accountCubit.switchToAccount(idx).then((_) {
          if (!mounted) return;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) show();
            });
          });
        });
        return;
      }
    }
    show();
  }

  void _openEmailFromNotification(String emailId, String accountId) {
    final accountCubit = context.read<AccountCubit>();
    final accountState = accountCubit.state;

    void loadEmail() {
      openNotifiedEmailForReading(context, emailId);
    }

    if (accountState is AccountsLoaded) {
      final idx = accountState.accounts.indexWhere((a) => a.id == accountId);
      if (idx >= 0 && idx != accountState.activeIndex) {
        // Switch account first. The switch emits AccountsLoaded which triggers
        // the BlocListener cascade (EmailDetailCleared, EmailListCleared, etc.).
        // We defer loadEmail by two post-frame callbacks so those clear events
        // are processed before EmailDetailLoadRequested is dispatched.
        accountCubit.switchToAccount(idx).then((_) {
          if (!mounted) return;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) loadEmail();
            });
          });
        });
        return;
      }
    }
    loadEmail();
  }

  void _openCalendarEventFromNotification(String eventId, String? startIso) {
    DateTime targetDate = DateTime.now();
    if (startIso != null) {
      try {
        targetDate = DateTime.parse(startIso).toLocal();
      } catch (_) {}
    }
    final weekStart = _mondayOfWeek(targetDate);
    context.read<HomeCubit>().showCalendar();
    context
        .read<CalendarBloc>()
        .add(CalendarWeekLoadRequested(weekStart: weekStart));

    // On mobile, also push the calendar route so it's visible.
    if (MediaQuery.of(context).size.width < 600) {
      final calendarBloc = context.read<CalendarBloc>();
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (ctx) => Scaffold(
            body: SafeArea(
              child: BlocProvider.value(
                value: calendarBloc,
                child: CalendarDayPanel(
                  onClose: () => Navigator.of(ctx).pop(),
                  useBackNavigation: true,
                ),
              ),
            ),
          ),
        ),
      );
    }
  }

  /// A due-task notification names a task in a specific account's list, which
  /// may not be the account currently on screen — so switch first (deferring
  /// the focus dispatch past the BlocListener cascade the switch triggers,
  /// exactly as `_openEmailFromNotification` does), then reveal the task.
  ///
  /// [taskId]/[listId] are null for the aggregate "N tasks are due" alert,
  /// which just opens the pane on the right account.
  void _openTaskFromNotification(
    String? taskId,
    String? listId,
    String accountId,
  ) {
    final accountCubit = context.read<AccountCubit>();
    final accountState = accountCubit.state;

    void focusTask() {
      context.read<HomeCubit>().showTasks();
      if (taskId != null && listId != null) {
        context
            .read<TasksBloc>()
            .add(TaskFocusRequested(listId: listId, taskId: taskId));
      }
      if (MediaQuery.of(context).size.width < 600) {
        context.read<HomeCubit>().requestMobileTasksNav();
      }
    }

    if (accountState is AccountsLoaded) {
      final idx = accountState.accounts.indexWhere((a) => a.id == accountId);
      if (idx >= 0 && idx != accountState.activeIndex) {
        accountCubit.switchToAccount(idx).then((_) {
          if (!mounted) return;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) focusTask();
            });
          });
        });
        return;
      }
    }
    focusTask();
  }

  void _handleMailto(Uri uri) => ComposeWindowApp.openMailto(context, uri);

  Future<void> _openPendingShare() async {
    final shares = sl<ShareIntentService>();
    final content = await shares.takePendingShare();
    if (content == null || !mounted) return;
    final attachments = await shares.readAttachments(content);
    if (!mounted) return;
    await ComposeWindowApp.openShared(context, content, attachments);
  }

  @override
  Widget build(BuildContext context) {
    return MultiBlocListener(
      listeners: [
        BlocListener<AccountCubit, AccountState>(
          listenWhen: (prev, curr) {
            if (prev is AccountsLoaded && curr is AccountsLoaded) {
              return prev.activeAccount.id != curr.activeAccount.id;
            }
            return false;
          },
          listener: (context, accountState) {
            final homeCubit = context.read<HomeCubit>();
            // Where this account was left, so switching back returns there
            // rather than to the Inbox. Restoring it waits for the new folder
            // list to land — see the FolderListLoaded listener below.
            final leavingFolder = homeCubit.state.selectedFolderId;
            if (_accountShowing != null &&
                leavingFolder != null &&
                leavingFolder.isNotEmpty) {
              homeCubit.rememberFolderForAccount(
                  _accountShowing!, leavingFolder);
            }
            if (accountState is AccountsLoaded) {
              _accountShowing = accountState.activeAccount.id;
            }

            homeCubit.clearFolder();
            _pendingMobileInboxNavOnSwitch = true;
            context.read<FolderListBloc>().add(const FolderListLoadRequested());
            context.read<EmailListBloc>().add(const EmailListCleared());
            context.read<EmailDetailBloc>().add(const EmailDetailCleared());
            final calendarBloc = context.read<CalendarBloc>();
            calendarBloc.add(const CalendarCleared());
            if (homeCubit.state.view == HomeView.calendar) {
              calendarBloc.add(
                CalendarWeekLoadRequested(weekStart: _mondayOfWeek(DateTime.now())),
              );
            }
            // Task lists belong to the account, so reload unconditionally
            // rather than only when the pane is open: the load is what puts the
            // bloc in TasksLoaded, and "create task from email" is a silent
            // no-op in any other state.
            context.read<TasksBloc>().add(const TasksLoadRequested());
            // The overdue badge is per-account and its rows are already on
            // disk for the arriving one — re-count now rather than showing the
            // account being left until the next reconcile.
            unawaited(context.read<OverdueTasksCubit>().refresh());
            unawaited(context.read<ChatUnreadCubit>().refresh());
          },
        ),
        BlocListener<AccountCubit, AccountState>(
          listenWhen: (_, curr) => curr is AccountNoAccounts,
          listener: (context, _) {
            _accountShowing = null;
            context.read<HomeCubit>().clearFolder();
            context.read<EmailListBloc>().add(const EmailListCleared());
            context.read<EmailDetailBloc>().add(const EmailDetailCleared());
            context.read<CalendarBloc>().add(const CalendarCleared());
            context.read<TasksBloc>().add(const TasksCleared());
            unawaited(context.read<OverdueTasksCubit>().refresh());
            unawaited(context.read<ChatUnreadCubit>().refresh());
          },
        ),
        BlocListener<HomeCubit, HomeState>(
          listenWhen: (prev, curr) =>
              curr.view == HomeView.calendar && prev.view != curr.view,
          listener: (context, _) {
            final bloc = context.read<CalendarBloc>();
            if (bloc.state is CalendarInitial) {
              bloc.add(CalendarWeekLoadRequested(
                  weekStart: _mondayOfWeek(DateTime.now())));
            }
          },
        ),
        BlocListener<FolderListBloc, FolderListState>(
          listenWhen: (prev, curr) => curr is FolderListLoaded,
          listener: (context, state) {
            if (state is FolderListLoaded) {
              final homeCubit = context.read<HomeCubit>();
              final accountState = context.read<AccountCubit>().state;
              final target = folderToAutoSelect(
                folders: state.folders,
                selectedFolderId: homeCubit.state.selectedFolderId,
                preferredFolderId: accountState is AccountsLoaded
                    ? homeCubit
                        .savedFolderForAccount(accountState.activeAccount.id)
                    : null,
              );
              final switchedAccount = _pendingMobileInboxNavOnSwitch;
              _pendingMobileInboxNavOnSwitch = false;
              if (target == null) return;

              // A message a notification tap opened before the folders landed
              // stays open; the folder goes in behind it.
              final behindEmail = homeCubit.state.selectedEmailId != null;
              if (behindEmail) {
                homeCubit.selectFolderBehindEmail(target.id);
              } else {
                homeCubit.selectFolder(target.id);
              }
              context.read<EmailListBloc>().add(
                    EmailListLoadRequested(
                      folderId: target.id,
                      folderDisplayName: target.displayName,
                    ),
                  );
              // Only on the load that follows an account switch: a plain
              // refresh must not push the mobile shell off whatever screen
              // the user is already looking at. Nor may it pop the message the
              // tap opened — the list is already under it.
              if (switchedAccount && !behindEmail) {
                homeCubit.requestMobileInboxNav();
              }
            }
          },
        ),
        BlocListener<FolderListBloc, FolderListState>(
          listenWhen: (prev, curr) =>
              curr is FolderListLoaded &&
              !curr.isRefreshing &&
              (prev is! FolderListLoaded || prev.isRefreshing),
          listener: (context, state) {
            if (state is! FolderListLoaded) return;
            final inboxes = state.folders.where(
              (f) => f.displayName.toLowerCase() == 'inbox',
            );
            if (inboxes.isEmpty) return;
            context
                .read<MailPollerCubit>()
                .updateBadgeFromFolders(inboxes.first.unreadItemCount);
          },
        ),
        // Keeps the poller pointed at the folder on screen, so its cycle syncs
        // that folder as well as the Inbox. Without this the poller only ever
        // wrote the Inbox's cache while the repaint below re-read whichever
        // folder was showing — so on any other folder the repaint was a no-op
        // and nothing on desktop ever refreshed it.
        BlocListener<HomeCubit, HomeState>(
          listenWhen: (prev, curr) =>
              prev.selectedFolderId != curr.selectedFolderId,
          listener: (context, state) {
            context
                .read<MailPollerCubit>()
                .setWatchedFolder(state.selectedFolderId);
          },
        ),
        BlocListener<MailPollerCubit, MailPollerState>(
          listenWhen: (prev, curr) =>
              prev.pollGeneration != curr.pollGeneration,
          listener: (context, state) {
            context
                .read<FolderListBloc>()
                .add(const FolderListLoadRequested());

            final listState = context.read<EmailListBloc>().state;
            // A search result or a focused thread is not the folder's contents;
            // refreshing either from the folder would wipe out what the user is
            // looking at. EmailListBloc defers the repaint until it clears.
            if (listState is EmailListLoaded && !listState.isShowingFolder) {
              context
                  .read<EmailListBloc>()
                  .add(const EmailListCacheRefreshRequested());
              return;
            }

            final showing =
                listState is EmailListLoaded ? listState.currentFolderId : null;
            // Repainting from cache is only valid for a folder the poller
            // actually wrote this cycle. For anything else the cache is
            // untouched, so the repaint would re-read the same rows and change
            // nothing — go to the network instead.
            final cacheIsFresh =
                showing != null && state.syncedFolderIds.contains(showing);
            context.read<EmailListBloc>().add(cacheIsFresh
                ? const EmailListCacheRefreshRequested()
                : const EmailListRefreshRequested());
          },
        ),
        // A click that 404s means the row was a ghost: a cross-folder
        // conversation expansion cached a copy of a message whose home
        // folder has since dropped it (see EmailRepositoryImpl.getEmail,
        // which has already evicted it from the cache by the time this
        // fires). Drop it from the list on screen too, or it sits there
        // until the folder happens to repaint from a fresh network fetch.
        BlocListener<EmailDetailBloc, EmailDetailState>(
          listenWhen: (_, curr) => curr is EmailDetailError && curr.notFound,
          listener: (context, state) {
            final error = state as EmailDetailError;
            context
                .read<EmailListBloc>()
                .add(EmailListGhostRemoved(emailId: error.emailId));
          },
        ),
      ],
      child: Scaffold(
        backgroundColor: context.colors.surfaceBase,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 600) {
                return const _MobileLayout();
              }
              return const _ThreePanelLayout();
            },
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Mobile single-pane navigation
// ---------------------------------------------------------------------------

/// Android or iOS: no sub-windows, touch input. Distinct from the width test
/// that picks `_MobileLayout` — an iPad is a mobile platform drawing the
/// three-panel layout.
bool get _isMobilePlatform =>
    !kIsWeb && (Platform.isAndroid || Platform.isIOS);

/// The routes of the phone shell's own navigator, by name.
abstract final class _MobileRoute {
  static const folders = 'folders';
  static const emailList = 'emailList';
  static const readingPane = 'readingPane';
  static const tasks = 'tasks';
  static const chat = 'chat';

  /// The email list narrowed to one conversation, pushed over Tasks when a
  /// task's linked email is tapped, so Back from it returns to the tasks.
  static const thread = 'thread';
}

/// The phone shell: folder list, email list and reading pane as routes on a
/// navigator of its own.
///
/// A nested navigator rather than the app's root one because every bloc the
/// panels read is provided by [HomePage], *below* the root navigator — a route
/// pushed there would not see them. Routes rather than a hand-rolled step
/// state because that is what gives the platform its due: the page transition,
/// the iOS edge swipe back, Android's predictive back, all for free, and all
/// three panels keep the same `Navigator.of(context)` idiom compose and
/// settings already use.
///
/// The shell opens with `[folders, emailList]` on the stack, so the phone
/// lands on the mail — the active account is the one persisted from last time
/// and its Inbox is auto-selected the moment its folders land
/// (`folderToAutoSelect`) — and Back from the list is the folder list.
class _MobileLayout extends StatefulWidget {
  const _MobileLayout();

  @override
  State<_MobileLayout> createState() => _MobileLayoutState();
}

class _MobileLayoutState extends State<_MobileLayout> {
  final _navigatorKey = GlobalKey<NavigatorState>();
  late final _observer = _ShellRouteObserver(onChanged: _onRoutesChanged);

  /// Names of the routes on the shell navigator, bottom first. Unnamed routes
  /// (compose, calendar, AI pushed from inside the shell) are null entries.
  List<String?> _routeNames = const [
    _MobileRoute.folders,
    _MobileRoute.emailList,
  ];
  Timer? _emailListForegroundTimer;

  String? get _topRoute => _routeNames.isEmpty ? null : _routeNames.last;
  bool get _shellCanPop => _routeNames.length > 1;

  NavigatorState? get _nav => _navigatorKey.currentState;

  @override
  void initState() {
    super.initState();
    _syncForegroundTimer();
  }

  @override
  void dispose() {
    _emailListForegroundTimer?.cancel();
    super.dispose();
  }

  /// Observer callback. Fires from inside the navigator's own push/pop, which
  /// may be mid-build, so the rebuild is deferred a frame — but [_routeNames]
  /// itself is updated now. A popup menu's `onSelected` runs straight after
  /// its route pops, before that frame: Report junk from the reading pane's
  /// waffle menu clears the selection there, and a stale stack would still
  /// show the menu on top, so the selection-cleared listener would not pop
  /// the message and leave the phone on an empty reading pane.
  void _onRoutesChanged(List<Route<dynamic>> stack, Route<dynamic>? popped) {
    final names = [for (final r in stack) r.settings.name];
    _routeNames = names;
    // Backing out of a message — by button, edge swipe or system back — is
    // what unselects it. A pop caused by the selection clearing (a delete
    // from the reading pane) re-clears an already clear state, which emits
    // nothing.
    final leftMessage = popped?.settings.name == _MobileRoute.readingPane;
    // The thread route narrows the one EmailListBloc every list route shares,
    // so leaving it has to widen the list back to the folder — or the inbox
    // under Tasks would still be showing the thread.
    final leftThread = popped?.settings.name == _MobileRoute.thread;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() {});
      _syncForegroundTimer();
      if (leftMessage) context.read<HomeCubit>().clearEmail();
      if (leftThread) {
        context.read<EmailListBloc>().add(const EmailListThreadFocusCleared());
      }
    });
  }

  /// Keeps the email list current while it is the screen being looked at,
  /// and only then — not under a message, a compose or the folder list.
  void _syncForegroundTimer() {
    final wanted = _topRoute == _MobileRoute.emailList ||
        _topRoute == _MobileRoute.thread;
    if (wanted && _emailListForegroundTimer == null) {
      _emailListForegroundTimer = Timer.periodic(
        const Duration(seconds: 15),
        (_) {
          if (!mounted) return;
          // Before the Inbox has been selected there is nothing to refresh, and
          // a refresh with no folder fetches the whole mailbox's newest mail.
          if (context.read<HomeCubit>().state.selectedFolderId == null) return;
          context.read<EmailListBloc>().add(const EmailListRefreshRequested());
          context.read<FolderListBloc>().add(const FolderListLoadRequested());
        },
      );
    } else if (!wanted) {
      _emailListForegroundTimer?.cancel();
      _emailListForegroundTimer = null;
    }
  }

  void _back() => _nav?.maybePop();

  /// Brings the email list to the top: from the folder list it is a push,
  /// from anywhere above it a pop back down.
  void _showEmailList() {
    switch (_topRoute) {
      case _MobileRoute.emailList:
        return;
      case _MobileRoute.folders:
        _nav?.pushNamed(_MobileRoute.emailList);
      default:
        _nav?.popUntil(
            (r) => r.settings.name == _MobileRoute.emailList || r.isFirst);
        if (_topRoute == _MobileRoute.folders) {
          _nav?.pushNamed(_MobileRoute.emailList);
        }
    }
  }

  /// Opens the reading pane over the email list, putting the list under it if
  /// it is not there yet (a notification tapped while on the folder list), so
  /// Back from the message lands on the list either way. A thread pushed over
  /// Tasks is a list too: the message goes over it, keeping Tasks below.
  void _showReadingPane() {
    if (_topRoute == _MobileRoute.readingPane) return;
    if (_topRoute != _MobileRoute.emailList &&
        _topRoute != _MobileRoute.thread) {
      _showEmailList();
    }
    _nav?.pushNamed(_MobileRoute.readingPane);
  }

  // The Calendar, Tasks, AI, Commitments and Chat views, each pushed as a full-screen route over
  // whichever screen is showing. Shared by the folder panel's foot and the
  // email list's, so the two cannot open them differently.

  void _openCalendar() {
    final calendarBloc = context.read<CalendarBloc>();
    calendarBloc.add(CalendarWeekLoadRequested(
      weekStart: _mondayOfWeek(DateTime.now()),
    ));
    _nav?.push<void>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (ctx) => Scaffold(
          body: SafeArea(
            child: BlocProvider.value(
              value: calendarBloc,
              child: CalendarDayPanel(
                onClose: () => Navigator.of(ctx).pop(),
                useBackNavigation: true,
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _openTasks() {
    if (_topRoute == _MobileRoute.tasks) return;
    final tasksBloc = context.read<TasksBloc>();
    final emailDetailBloc = context.read<EmailDetailBloc>();
    final accountCubit = context.read<AccountCubit>();
    _nav?.push<void>(
      MaterialPageRoute(
        settings: const RouteSettings(name: _MobileRoute.tasks),
        fullscreenDialog: true,
        builder: (ctx) => Scaffold(
          body: SafeArea(
            child: MultiBlocProvider(
              providers: [
                BlocProvider.value(value: tasksBloc),
                BlocProvider.value(value: emailDetailBloc),
                BlocProvider.value(value: accountCubit),
              ],
              child: TasksDayPanel(
                onClose: () => Navigator.of(ctx).pop(),
                useBackNavigation: true,
                onOpenEmail: _openTaskThread,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// A task's linked email: the list narrowed to its conversation, pushed
  /// over Tasks. Opening a message from there is the list's usual tap.
  void _openTaskThread(String emailId) {
    if (_topRoute == _MobileRoute.thread) return;
    context
        .read<EmailListBloc>()
        .add(EmailListThreadFocusRequested(emailId: emailId));
    _nav?.pushNamed(_MobileRoute.thread);
  }

  void _openCommitments() {
    final commitmentsCubit = context.read<CommitmentsCubit>();
    final emailDetailBloc = context.read<EmailDetailBloc>();
    final emailListBloc = context.read<EmailListBloc>();
    final homeCubit = context.read<HomeCubit>();
    final pollerCubit = context.read<MailPollerCubit>();
    final accountCubit = context.read<AccountCubit>();
    _nav?.push<void>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (ctx) => Scaffold(
          body: SafeArea(
            child: MultiBlocProvider(
              providers: [
                BlocProvider.value(value: commitmentsCubit),
                BlocProvider.value(value: emailDetailBloc),
                BlocProvider.value(value: emailListBloc),
                BlocProvider.value(value: homeCubit),
                BlocProvider.value(value: pollerCubit),
                BlocProvider.value(value: accountCubit),
              ],
              child: CommitmentsDayPanel(
                onClose: () => Navigator.of(ctx).pop(),
                useBackNavigation: true,
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _openChat() {
    final emailDetailBloc = context.read<EmailDetailBloc>();
    final accountCubit = context.read<AccountCubit>();
    final chatUnreadCubit = context.read<ChatUnreadCubit>();
    _nav?.push<void>(
      MaterialPageRoute(
        settings: const RouteSettings(name: _MobileRoute.chat),
        fullscreenDialog: true,
        builder: (ctx) => Scaffold(
          body: SafeArea(
            child: MultiBlocProvider(
              providers: [
                BlocProvider.value(value: emailDetailBloc),
                BlocProvider.value(value: accountCubit),
                BlocProvider.value(value: chatUnreadCubit),
              ],
              child: ChatPanel(
                onClose: () => Navigator.of(ctx).pop(),
                useBackNavigation: true,
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _openAi() {
    final aiFolderCubit = context.read<AiFolderCubit>();
    final emailListBloc = context.read<EmailListBloc>();
    final accountCubit = context.read<AccountCubit>();
    final homeCubit = context.read<HomeCubit>();
    _nav?.push<void>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (ctx) => Scaffold(
          body: SafeArea(
            child: BlocProvider.value(
              value: aiFolderCubit,
              child: AiDayPanel(
                onClose: () => Navigator.of(ctx).pop(),
                useBackNavigation: true,
                folderIdProvider: () {
                  final s = emailListBloc.state;
                  return s is EmailListLoaded ? s.currentFolderId : null;
                },
                accountIdProvider: () => _activeAccountId(accountCubit),
                selectedEmailIdProvider: () =>
                    homeCubit.state.selectedEmailId,
                onShowInList: (results) {
                  Navigator.of(ctx).pop();
                  // The list is not necessarily under this route — the AI
                  // also opens from the folder list and over a task's thread.
                  _showEmailList();
                  // A frame later: leaving a thread route clears its focus in
                  // a post-frame callback (_onRoutesChanged), and that clear
                  // would cancel results still on their way.
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    emailListBloc
                        .add(EmailListResultsFocusRequested(results: results));
                  });
                },
                contextProvider: () {
                  final s = emailListBloc.state;
                  if (s is! EmailListLoaded || s.emails.isEmpty) return null;
                  return _formatFolderEmailsForAi(s.emails);
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Route<void> _buildRoute(RouteSettings settings) {
    final Widget page = switch (settings.name) {
      _MobileRoute.folders => _FoldersScreen(
          onCalendarTapped: _openCalendar,
          onTasksTapped: _openTasks,
          onAiTapped: _openAi,
          onCommitmentsTapped: _openCommitments,
          onChatTapped: _openChat,
          onFolderChosen: _showEmailList,
        ),
      _MobileRoute.emailList => _EmailListScreen(
          onBack: _back,
          onCalendarTapped: _openCalendar,
          onTasksTapped: _openTasks,
          onAiTapped: _openAi,
          onCommitmentsTapped: _openCommitments,
          onChatTapped: _openChat,
          onEmailOpened: _showReadingPane,
        ),
      _MobileRoute.thread => _EmailListScreen(
          onBack: _back,
          onCalendarTapped: _openCalendar,
          onTasksTapped: _back,
          onAiTapped: _openAi,
          onCommitmentsTapped: _openCommitments,
          onChatTapped: _openChat,
          onEmailOpened: _showReadingPane,
        ),
      _MobileRoute.readingPane => ReadingPane(onBack: _back),
      _ => throw ArgumentError.value(settings.name, 'name', 'unknown route'),
    };
    return MaterialPageRoute<void>(settings: settings, builder: (_) => page);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // System back walks the shell's own stack first; only with the folder
      // list alone on it does a back leave the app.
      canPop: !_shellCanPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _nav?.maybePop();
      },
      child: MultiBlocListener(
        listeners: [
          BlocListener<HomeCubit, HomeState>(
            listenWhen: (prev, curr) =>
                prev.selectedEmailId != null && curr.selectedEmailId == null,
            listener: (context, _) {
              if (_topRoute == _MobileRoute.readingPane) _nav?.pop();
            },
          ),
          BlocListener<HomeCubit, HomeState>(
            listenWhen: (prev, curr) =>
                curr.notificationEmailId != null &&
                prev.notificationEmailId != curr.notificationEmailId,
            listener: (context, state) {
              context.read<HomeCubit>().clearNotificationNavigation();
              _showReadingPane();
            },
          ),
          // The thread banner's close is "back to the folder" — on the thread
          // route that is the route below it, Tasks.
          BlocListener<EmailListBloc, EmailListState>(
            listenWhen: (prev, curr) =>
                prev is EmailListLoaded &&
                prev.focusedThreadId != null &&
                (curr is! EmailListLoaded || curr.focusedThreadId == null),
            listener: (context, _) {
              if (_topRoute == _MobileRoute.thread) _nav?.pop();
            },
          ),
          BlocListener<HomeCubit, HomeState>(
            listenWhen: (prev, curr) =>
                curr.mobileChatNavRequested && !prev.mobileChatNavRequested,
            listener: (context, state) {
              context.read<HomeCubit>().clearMobileChatNavRequest();
              // Already showing: the pane takes the request itself.
              if (_topRoute != _MobileRoute.chat) _openChat();
            },
          ),
          BlocListener<HomeCubit, HomeState>(
            listenWhen: (prev, curr) =>
                curr.mobileTasksNavRequested && !prev.mobileTasksNavRequested,
            listener: (context, state) {
              context.read<HomeCubit>().clearMobileTasksNavRequest();
              _openTasks();
            },
          ),
          BlocListener<HomeCubit, HomeState>(
            listenWhen: (prev, curr) =>
                curr.mobileInboxNavRequested && !prev.mobileInboxNavRequested,
            listener: (context, state) {
              context.read<HomeCubit>().clearMobileInboxNavRequest();
              _showEmailList();
            },
          ),
        ],
        child: Navigator(
          key: _navigatorKey,
          observers: [_observer],
          initialRoute: _MobileRoute.emailList,
          onGenerateInitialRoutes: (_, _) => [
            _buildRoute(const RouteSettings(name: _MobileRoute.folders)),
            _buildRoute(const RouteSettings(name: _MobileRoute.emailList)),
          ],
          onGenerateRoute: _buildRoute,
        ),
      ),
    );
  }
}

/// Reports the shell navigator's stack after every change, with the route a
/// pop removed so the shell can tell leaving a message from arriving at one.
class _ShellRouteObserver extends NavigatorObserver {
  _ShellRouteObserver({required this.onChanged});

  final void Function(List<Route<dynamic>> stack, Route<dynamic>? popped)
      onChanged;
  final List<Route<dynamic>> _stack = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.add(route);
    onChanged(_stack, null);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    onChanged(_stack, route);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    onChanged(_stack, null);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final i = oldRoute == null ? -1 : _stack.indexOf(oldRoute);
    if (i >= 0 && newRoute != null) {
      _stack[i] = newRoute;
    } else if (newRoute != null) {
      _stack.add(newRoute);
    }
    onChanged(_stack, null);
  }
}

/// The folder list as a shell route.
class _FoldersScreen extends StatelessWidget {
  const _FoldersScreen({
    required this.onCalendarTapped,
    required this.onTasksTapped,
    required this.onAiTapped,
    required this.onCommitmentsTapped,
    required this.onChatTapped,
    required this.onFolderChosen,
  });

  final VoidCallback onCalendarTapped;
  final VoidCallback onTasksTapped;
  final VoidCallback onAiTapped;
  final VoidCallback onCommitmentsTapped;
  final VoidCallback onChatTapped;
  final VoidCallback onFolderChosen;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<HomeCubit, HomeState>(
      builder: (context, homeState) {
        final accountState = context.read<AccountCubit>().state;
        final accountId =
            accountState is AccountsLoaded ? accountState.activeAccount.id : '';
        final homeCubit = context.read<HomeCubit>();
        return FolderPanel(
          key: ValueKey(accountId),
          selectedFolderId: homeState.selectedFolderId,
          initialExpandedIds: homeCubit.savedExpandedForAccount(accountId),
          onExpandedIdsChanged: (ids) {
            final s = context.read<AccountCubit>().state;
            if (s is AccountsLoaded) {
              homeCubit.rememberExpandedForAccount(s.activeAccount.id, ids);
            }
          },
          onFolderSelected: (folder) {
            homeCubit.selectFolder(folder.id);
            context.read<EmailDetailBloc>().add(const EmailDetailCleared());
            context.read<EmailListBloc>().add(
                  EmailListLoadRequested(
                    folderId: folder.id,
                    folderDisplayName: folder.displayName,
                  ),
                );
            onFolderChosen();
          },
          onCalendarTapped: onCalendarTapped,
          onTasksTapped: onTasksTapped,
          onAiTapped: onAiTapped,
          onCommitmentsTapped: onCommitmentsTapped,
          onChatTapped: onChatTapped,
        );
      },
    );
  }
}

/// The email list as a shell route.
class _EmailListScreen extends StatelessWidget {
  const _EmailListScreen({
    required this.onBack,
    required this.onCalendarTapped,
    required this.onTasksTapped,
    required this.onAiTapped,
    required this.onCommitmentsTapped,
    required this.onChatTapped,
    required this.onEmailOpened,
  });

  final VoidCallback onBack;
  final VoidCallback onCalendarTapped;
  final VoidCallback onTasksTapped;
  final VoidCallback onAiTapped;
  final VoidCallback onCommitmentsTapped;
  final VoidCallback onChatTapped;
  final VoidCallback onEmailOpened;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<HomeCubit, HomeState>(
      builder: (context, homeState) {
        return BlocBuilder<FolderListBloc, FolderListState>(
          builder: (context, folderState) {
            final selectedFolder = _resolveFolder(homeState, folderState);
            return EmailListPanel(
              folderName: selectedFolder?.displayName ?? 'Inbox',
              folder: selectedFolder,
              selectedEmailId: homeState.selectedEmailId,
              onEmailSelected: (email) {
                openEmailForReading(context, email, selectedFolder);
                onEmailOpened();
              },
              onBack: onBack,
              // The phone opens here, so the three views the folder panel's
              // foot offers are offered here too.
              onCalendarTapped: onCalendarTapped,
              onTasksTapped: onTasksTapped,
              onAiTapped: onAiTapped,
              onCommitmentsTapped: onCommitmentsTapped,
              onChatTapped: onChatTapped,
            );
          },
        );
      },
    );
  }

  static EmailFolder? _resolveFolder(
      HomeState homeState, FolderListState folderListState) {
    if (homeState.selectedFolderId == null) return null;
    if (folderListState is FolderListLoaded) {
      try {
        return folderListState.folders
            .firstWhere((f) => f.id == homeState.selectedFolderId);
      } catch (_) {}
    }
    return null;
  }
}

// ---------------------------------------------------------------------------

class _ThreePanelLayout extends StatefulWidget {
  const _ThreePanelLayout();

  @override
  State<_ThreePanelLayout> createState() => _ThreePanelLayoutState();
}

class _ThreePanelLayoutState extends State<_ThreePanelLayout> {
  double _folderWidth = 220;
  double _emailListWidth = 320;
  double _calendarPaneWidth = 300;

  static const double _minPanelWidth = 120;
  static const double _minReadingPaneWidth = 200;
  static const double _minCalendarPaneWidth = 200;
  static const double _handleWidth = 8;
  static const _calendarRefreshChannel =
      MethodChannel('au.com.sharpblue.nightmail/calendar_refresh');
  static const _draftsRefreshChannel =
      MethodChannel('au.com.sharpblue.nightmail/drafts_refresh');

  @override
  void initState() {
    super.initState();
    _calendarRefreshChannel.setMethodCallHandler((call) async {
      if (call.method == 'eventSaved' && mounted) {
        final bloc = context.read<CalendarBloc>();
        bloc.add(CalendarWeekNavigated(weekStart: bloc.state.weekStart));
      }
    });
    _draftsRefreshChannel.setMethodCallHandler((call) async {
      if (call.method == 'draftChanged' && mounted) {
        context.read<EmailListBloc>().add(const EmailListRefreshRequested());
      }
    });
    // A send in the compose sub-window: the list re-reads the folder so the
    // reply's Sent copy joins its thread. The drafts relay above fires before
    // the send (the draft is deleted first), so it cannot carry this.
    unawaited(MailSentChannel.listen(({conversationId, required sentAt}) {
      if (!mounted) return;
      context.read<EmailListBloc>().add(EmailListMessageSent(
            conversationId: conversationId,
            sentAt: sentAt,
          ));
    }));
  }

  @override
  void dispose() {
    _calendarRefreshChannel.setMethodCallHandler(null);
    _draftsRefreshChannel.setMethodCallHandler(null);
    unawaited(MailSentChannel.stopListening());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<HomeCubit, HomeState>(
      builder: (context, homeState) {
        return BlocBuilder<FolderListBloc, FolderListState>(
          builder: (context, folderListState) {
            return _buildLayout(context, homeState, folderListState);
          },
        );
      },
    );
  }

  Widget _buildLayout(
    BuildContext context,
    HomeState homeState,
    FolderListState folderListState,
  ) {
    final selectedFolder = _resolveFolder(homeState, folderListState);

    void onEmailSelected(Email email) {
      openEmailForReading(context, email, selectedFolder);
    }

    final isDraftsFolder =
        selectedFolder?.displayName.toLowerCase() == 'drafts';

    // A double-tap pops the message out into its own window. There are no
    // sub-windows on a phone or an iPad — `desktop_multi_window` has no
    // Android or iOS implementation and would throw — and a tap already opens
    // the message in the reading pane there, so the gesture is simply absent
    // (`_isMobilePlatform ? null : openEmailInWindow` at every call site).
    void openEmailInWindow(Email email) async {
      // Fetch the full email body (list items only carry the preview).
      final result =
          await sl<GetEmail>()(GetEmailParams(id: email.id));
      final full = result.getOrElse((_) => email);

      if (isDraftsFolder) {
        createSubWindow(
          WindowConfiguration(
            arguments: jsonEncode({
              'mode': 'newEmail',
              'existingDraftId': full.id,
              'draftEmail': {
                'subject': full.subject,
                'toRecipients': full.toRecipients
                    .map((r) => {'address': r.address, 'name': r.name})
                    .toList(),
                'ccRecipients': full.ccRecipients
                    .map((r) => {'address': r.address, 'name': r.name})
                    .toList(),
                'bccRecipients': full.bccRecipients
                    .map((r) => {'address': r.address, 'name': r.name})
                    .toList(),
                'body': full.body,
                'bodyType': full.bodyType.name,
                'attachments': full.attachments
                    .map((a) => {
                          'id': a.id,
                          'name': a.name,
                          'contentType': a.contentType,
                          'size': a.size,
                        })
                    .toList(),
              },
            }),
          ),
        );
      } else {
        createSubWindow(
          WindowConfiguration(
            arguments: jsonEncode({
              'type': 'emailView',
              'email': {
                'id': full.id,
                'subject': full.subject,
                'from': {
                  'address': full.from.address,
                  'name': full.from.name,
                },
                'toRecipients': full.toRecipients
                    .map((r) => {'address': r.address, 'name': r.name})
                    .toList(),
                'ccRecipients': full.ccRecipients
                    .map((r) => {'address': r.address, 'name': r.name})
                    .toList(),
                'body': full.body,
                'bodyType': full.bodyType.name,
                'receivedDateTime':
                    full.receivedDateTime.toIso8601String(),
              },
            }),
          ),
        );
      }
    }

    return LayoutBuilder(
          builder: (context, constraints) {
            final totalWidth = constraints.maxWidth;
            const totalHandleWidth = _handleWidth * 2;

            // In 4-panel views (tasks / calendar), clamp the side-panel width so the
            // fixed children never exceed totalWidth regardless of initial defaults.
            final calendarWidth = _calendarPaneWidth.clamp(
              0.0,
              (totalWidth - _handleWidth * 3 - _folderWidth - _emailListWidth)
                  .clamp(0.0, double.infinity),
            );

            final accountState = context.read<AccountCubit>().state;
            final accountId = accountState is AccountsLoaded
                ? accountState.activeAccount.id
                : '';
            final homeCubit = context.read<HomeCubit>();

            final folderPanel = FolderPanel(
              key: ValueKey(accountId),
              selectedFolderId: homeState.selectedFolderId,
              initialExpandedIds: homeCubit.savedExpandedForAccount(accountId),
              onExpandedIdsChanged: (ids) {
                final state = context.read<AccountCubit>().state;
                if (state is AccountsLoaded) {
                  homeCubit.rememberExpandedForAccount(
                      state.activeAccount.id, ids);
                }
              },
              onFolderSelected: (folder) {
                homeCubit.selectFolder(folder.id);
                context.read<EmailDetailBloc>().add(const EmailDetailCleared());
                context.read<EmailListBloc>().add(
                      EmailListLoadRequested(
                        folderId: folder.id,
                        folderDisplayName: folder.displayName,
                      ),
                    );
              },
              onCalendarTapped: () {
                if (homeState.view == HomeView.calendar) {
                  homeCubit.showEmail();
                } else {
                  homeCubit.showCalendar();
                  final monday = _mondayOfWeek(DateTime.now());
                  context.read<CalendarBloc>().add(
                        CalendarWeekLoadRequested(weekStart: monday),
                      );
                }
              },
              onTasksTapped: () {
                if (homeState.view == HomeView.tasks) {
                  homeCubit.showEmail();
                } else {
                  homeCubit.showTasks();
                }
              },
              onAiTapped: () {
                if (homeState.view == HomeView.ai) {
                  homeCubit.showEmail();
                } else {
                  homeCubit.showAi();
                }
              },
              onCommitmentsTapped: () {
                if (homeState.view == HomeView.commitments) {
                  homeCubit.showEmail();
                } else {
                  homeCubit.showCommitments();
                }
              },
              onChatTapped: () {
                if (homeState.view == HomeView.chat) {
                  homeCubit.showEmail();
                } else {
                  homeCubit.showChat();
                }
              },
            );

            if (homeState.view == HomeView.commitments) {
              return Row(
                children: [
                  SizedBox(width: _folderWidth, child: folderPanel),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _emailListWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _folderWidth =
                            (_folderWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: _emailListWidth,
                    child: EmailListPanel(
                      folderName: selectedFolder?.displayName ?? 'Inbox',
                      folder: selectedFolder,
                      selectedEmailId: homeState.selectedEmailId,
                      onEmailSelected: onEmailSelected,
                      onEmailDoubleTapped:
                          _isMobilePlatform ? null : openEmailInWindow,
                    ),
                  ),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _emailListWidth =
                            (_emailListWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  const Expanded(child: ReadingPane()),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _emailListWidth -
                            _minReadingPaneWidth;
                        _calendarPaneWidth = (_calendarPaneWidth - delta)
                            .clamp(_minCalendarPaneWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: calendarWidth,
                    child: CommitmentsDayPanel(
                      onClose: () => context.read<HomeCubit>().showEmail(),
                    ),
                  ),
                ],
              );
            }

            if (homeState.view == HomeView.ai) {
              return Row(
                children: [
                  SizedBox(width: _folderWidth, child: folderPanel),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _emailListWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _folderWidth =
                            (_folderWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: _emailListWidth,
                    child: EmailListPanel(
                      folderName: selectedFolder?.displayName ?? 'Inbox',
                      folder: selectedFolder,
                      selectedEmailId: homeState.selectedEmailId,
                      onEmailSelected: onEmailSelected,
                      onEmailDoubleTapped:
                          _isMobilePlatform ? null : openEmailInWindow,
                    ),
                  ),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _emailListWidth =
                            (_emailListWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  const Expanded(child: ReadingPane()),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _emailListWidth -
                            _minReadingPaneWidth;
                        _calendarPaneWidth = (_calendarPaneWidth - delta)
                            .clamp(_minCalendarPaneWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: calendarWidth,
                    child: AiDayPanel(
                      onClose: () => context.read<HomeCubit>().showEmail(),
                      folderIdProvider: () {
                        final listState =
                            context.read<EmailListBloc>().state;
                        return listState is EmailListLoaded
                            ? listState.currentFolderId
                            : null;
                      },
                      accountIdProvider: () =>
                          _activeAccountId(context.read<AccountCubit>()),
                      selectedEmailIdProvider: () =>
                          context.read<HomeCubit>().state.selectedEmailId,
                      onShowInList: (results) => context
                          .read<EmailListBloc>()
                          .add(EmailListResultsFocusRequested(
                              results: results)),
                      contextProvider: () {
                        final listState =
                            context.read<EmailListBloc>().state;
                        if (listState is! EmailListLoaded ||
                            listState.emails.isEmpty) {
                          return null;
                        }
                        return _formatFolderEmailsForAi(listState.emails);
                      },
                    ),
                  ),
                ],
              );
            }

            if (homeState.view == HomeView.tasks ||
                homeState.view == HomeView.chat) {
              return Row(
                children: [
                  SizedBox(width: _folderWidth, child: folderPanel),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _emailListWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _folderWidth =
                            (_folderWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: _emailListWidth,
                    child: EmailListPanel(
                      folderName: selectedFolder?.displayName ?? 'Inbox',
                      folder: selectedFolder,
                      selectedEmailId: homeState.selectedEmailId,
                      onEmailSelected: onEmailSelected,
                      onEmailDoubleTapped:
                          _isMobilePlatform ? null : openEmailInWindow,
                    ),
                  ),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _emailListWidth =
                            (_emailListWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  const Expanded(child: ReadingPane()),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _emailListWidth -
                            _minReadingPaneWidth;
                        _calendarPaneWidth = (_calendarPaneWidth - delta)
                            .clamp(_minCalendarPaneWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: calendarWidth,
                    child: homeState.view == HomeView.chat
                        ? ChatPanel(
                            onClose: () =>
                                context.read<HomeCubit>().showEmail(),
                          )
                        : TasksDayPanel(
                            onClose: () =>
                                context.read<HomeCubit>().showEmail(),
                          ),
                  ),
                ],
              );
            }

            if (homeState.view == HomeView.calendar) {
              return Row(
                children: [
                  SizedBox(width: _folderWidth, child: folderPanel),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _emailListWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _folderWidth =
                            (_folderWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: _emailListWidth,
                    child: EmailListPanel(
                      folderName: selectedFolder?.displayName ?? 'Inbox',
                      folder: selectedFolder,
                      selectedEmailId: homeState.selectedEmailId,
                      onEmailSelected: onEmailSelected,
                      onEmailDoubleTapped:
                          _isMobilePlatform ? null : openEmailInWindow,
                    ),
                  ),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _minReadingPaneWidth -
                            _calendarPaneWidth;
                        _emailListWidth =
                            (_emailListWidth + delta).clamp(_minPanelWidth, max);
                      });
                    },
                  ),
                  const Expanded(child: ReadingPane()),
                  _ResizeHandle(
                    onDrag: (delta) {
                      setState(() {
                        final max = totalWidth -
                            _handleWidth * 3 -
                            _folderWidth -
                            _emailListWidth -
                            _minReadingPaneWidth;
                        _calendarPaneWidth = (_calendarPaneWidth - delta)
                            .clamp(_minCalendarPaneWidth, max);
                      });
                    },
                  ),
                  SizedBox(
                    width: calendarWidth,
                    child: CalendarDayPanel(
                      onClose: () =>
                          context.read<HomeCubit>().showEmail(),
                    ),
                  ),
                ],
              );
            }

            return Row(
              children: [
                SizedBox(width: _folderWidth, child: folderPanel),
                _ResizeHandle(
                  onDrag: (delta) {
                    setState(() {
                      final maxWidth = totalWidth -
                          totalHandleWidth -
                          _emailListWidth -
                          _minReadingPaneWidth;
                      _folderWidth =
                          (_folderWidth + delta).clamp(_minPanelWidth, maxWidth);
                    });
                  },
                ),
                SizedBox(
                  width: _emailListWidth,
                  child: EmailListPanel(
                    folderName: selectedFolder?.displayName ?? 'Inbox',
                    folder: selectedFolder,
                    selectedEmailId: homeState.selectedEmailId,
                    onEmailSelected: onEmailSelected,
                    onEmailDoubleTapped:
                          _isMobilePlatform ? null : openEmailInWindow,
                  ),
                ),
                _ResizeHandle(
                  onDrag: (delta) {
                    setState(() {
                      final maxWidth = totalWidth -
                          totalHandleWidth -
                          _folderWidth -
                          _minReadingPaneWidth;
                      _emailListWidth = (_emailListWidth + delta)
                          .clamp(_minPanelWidth, maxWidth);
                    });
                  },
                ),
                const Expanded(child: ReadingPane()),
              ],
            );
          },
        );
  }

  EmailFolder? _resolveFolder(HomeState homeState, FolderListState folderListState) {
    if (homeState.selectedFolderId == null) return null;
    if (folderListState is FolderListLoaded) {
      try {
        return folderListState.folders
            .firstWhere((f) => f.id == homeState.selectedFolderId);
      } catch (_) {}
    }
    return null;
  }
}

class _ResizeHandle extends StatefulWidget {
  final ValueChanged<double> onDrag;

  const _ResizeHandle({required this.onDrag});

  @override
  State<_ResizeHandle> createState() => _ResizeHandleState();
}

class _ResizeHandleState extends State<_ResizeHandle> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerMove: (event) => widget.onDrag(event.delta.dx),
        child: SizedBox(
          width: 8,
          child: Center(
            child: Container(
              width: 1,
              color: _hovered
                  ? context.colors.textDimmed
                  : context.colors.separator,
            ),
          ),
        ),
      ),
    );
  }
}

/// The account an AI turn runs against, recorded on its tool cards.
String? _activeAccountId(AccountCubit accounts) {
  final s = accounts.state;
  return s is AccountsLoaded ? s.activeAccount.id : null;
}

/// Formats up to 25 emails from the current folder into a compact text block
/// for use as AI context. Uses subject/from/date/preview only to stay within
/// token budget and avoid sending full bodies.
String _formatFolderEmailsForAi(List<Email> emails) {
  final buffer = StringBuffer();
  final capped = emails.take(25);
  var index = 1;
  for (final email in capped) {
    buffer.writeln('[Email $index]');
    buffer.writeln('From: ${email.from.displayName}');
    buffer.writeln('Subject: ${email.subject}');
    buffer.writeln('Date: ${email.receivedDateTime.toLocal()}');
    if (email.bodyPreview.isNotEmpty) {
      buffer.writeln('Preview: ${email.bodyPreview}');
    }
    buffer.writeln();
    index++;
  }
  return buffer.toString().trimRight();
}
