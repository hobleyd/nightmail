import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../core/settings/app_settings.dart';

enum HomeView { email, calendar, tasks, ai, commitments, chat }

class HomeCubit extends Cubit<HomeState> {
  HomeCubit(this._appSettings) : super(const HomeState());

  final AppSettings _appSettings;

  Future<void> load() async {
    final raw = await _appSettings.loadActiveView();
    final view = HomeView.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => HomeView.email,
    );
    // A message opened meanwhile — a notification tap on a cold start lands
    // before this read resolves — is what the user asked to see, not the view
    // they left last time.
    if (view != HomeView.email && state.selectedEmailId == null) {
      emit(state.copyWith(view: view));
    }
  }

  final Map<String, String> _savedFolders = {};
  final Map<String, Set<String>> _savedExpanded = {};

  void rememberFolderForAccount(String accountId, String folderId) {
    _savedFolders[accountId] = folderId;
  }

  String? savedFolderForAccount(String accountId) => _savedFolders[accountId];

  void rememberExpandedForAccount(String accountId, Set<String> ids) {
    _savedExpanded[accountId] = Set.of(ids);
  }

  Set<String> savedExpandedForAccount(String accountId) =>
      Set.of(_savedExpanded[accountId] ?? {});

  void clearFolder() {
    emit(HomeState(view: state.view, accountLabel: state.accountLabel));
  }

  void selectFolder(String folderId) {
    emit(HomeState(
      selectedFolderId: folderId,
      view: state.view,
      accountLabel: state.accountLabel,
    ));
  }

  void selectEmail(String emailId) {
    emit(state.copyWith(selectedEmailId: emailId));
  }

  /// Selects the folder the auto-select rule chose while a message opened by a
  /// notification tap stays on screen — unlike [selectFolder], which is the
  /// user choosing a folder and rightly drops whatever was open.
  void selectFolderBehindEmail(String folderId) {
    emit(state.copyWith(selectedFolderId: folderId));
  }

  /// Navigate to an email opened via a notification tap. On mobile this also
  /// triggers the reading pane step transition in _MobileLayout.
  void openEmailFromNotification(String emailId) {
    emit(state.copyWith(
      selectedEmailId: emailId,
      view: HomeView.email,
      notificationEmailId: emailId,
    ));
  }

  void clearNotificationNavigation() {
    emit(state.copyWith(clearNotificationNav: true));
  }

  /// Tells _MobileLayout to bring the email list to the front. Used once the
  /// auto-selected Inbox for a freshly switched-to account has landed, so the
  /// switch lands the user on their mail rather than leaving them on the
  /// folder list where the account switcher lives.
  void requestMobileInboxNav() {
    emit(state.copyWith(mobileInboxNavRequested: true));
  }

  void clearMobileInboxNavRequest() {
    emit(state.copyWith(mobileInboxNavRequested: false));
  }

  /// Tells _MobileLayout to push Tasks onto its own stack. A due-task
  /// notification uses it rather than pushing on the app's root navigator,
  /// where the route could not reach the email list to open a task's thread.
  void requestMobileTasksNav() {
    emit(state.copyWith(mobileTasksNavRequested: true));
  }

  void clearMobileTasksNavRequest() {
    emit(state.copyWith(mobileTasksNavRequested: false));
  }

  /// Tells _MobileLayout to show the chat screen — a chat notification's tap.
  void requestMobileChatNav() {
    emit(state.copyWith(mobileChatNavRequested: true));
  }

  void clearMobileChatNavRequest() {
    emit(state.copyWith(mobileChatNavRequested: false));
  }

  void clearEmail() {
    emit(state.copyWith(clearEmail: true));
  }

  void showCalendar() {
    emit(state.copyWith(view: HomeView.calendar));
    _appSettings.saveActiveView('calendar');
  }

  void showTasks() {
    emit(state.copyWith(view: HomeView.tasks));
    _appSettings.saveActiveView('tasks');
  }

  void showAi() {
    emit(state.copyWith(view: HomeView.ai));
    _appSettings.saveActiveView('ai');
  }

  void showChat() {
    emit(state.copyWith(view: HomeView.chat));
    _appSettings.saveActiveView('chat');
  }

  void showCommitments() {
    emit(state.copyWith(view: HomeView.commitments));
    _appSettings.saveActiveView('commitments');
  }

  void showEmail() {
    emit(state.copyWith(view: HomeView.email));
    _appSettings.saveActiveView('email');
  }

  void setAccountLabel(String label) {
    emit(state.copyWith(accountLabel: label));
  }
}

class HomeState extends Equatable {
  const HomeState({
    this.selectedFolderId,
    this.selectedEmailId,
    this.view = HomeView.email,
    this.accountLabel = '',
    this.notificationEmailId,
    this.mobileInboxNavRequested = false,
    this.mobileTasksNavRequested = false,
    this.mobileChatNavRequested = false,
  });

  final String? selectedFolderId;
  final String? selectedEmailId;
  final HomeView view;

  /// Display name of the active account (shown in folder panel header).
  final String accountLabel;

  /// Set transiently when a notification tap triggers email navigation.
  /// _MobileLayout listens for this to advance to the reading pane step.
  final String? notificationEmailId;

  /// Set transiently once the account switch listener's auto-selected Inbox
  /// for the arriving account has landed. _MobileLayout listens for this to
  /// push the email list back to the top of its stack.
  final bool mobileInboxNavRequested;

  /// Set transiently by [HomeCubit.requestMobileTasksNav].
  final bool mobileTasksNavRequested;

  /// Set transiently by [HomeCubit.requestMobileChatNav].
  final bool mobileChatNavRequested;

  HomeState copyWith({
    String? selectedFolderId,
    String? selectedEmailId,
    bool clearEmail = false,
    HomeView? view,
    String? accountLabel,
    String? notificationEmailId,
    bool clearNotificationNav = false,
    bool? mobileInboxNavRequested,
    bool? mobileTasksNavRequested,
    bool? mobileChatNavRequested,
  }) {
    return HomeState(
      selectedFolderId: selectedFolderId ?? this.selectedFolderId,
      selectedEmailId:
          clearEmail ? null : (selectedEmailId ?? this.selectedEmailId),
      view: view ?? this.view,
      accountLabel: accountLabel ?? this.accountLabel,
      notificationEmailId:
          clearNotificationNav ? null : (notificationEmailId ?? this.notificationEmailId),
      mobileInboxNavRequested:
          mobileInboxNavRequested ?? this.mobileInboxNavRequested,
      mobileTasksNavRequested:
          mobileTasksNavRequested ?? this.mobileTasksNavRequested,
      mobileChatNavRequested:
          mobileChatNavRequested ?? this.mobileChatNavRequested,
    );
  }

  @override
  List<Object?> get props => [
        selectedFolderId,
        selectedEmailId,
        view,
        accountLabel,
        notificationEmailId,
        mobileInboxNavRequested,
        mobileTasksNavRequested,
        mobileChatNavRequested,
      ];
}
