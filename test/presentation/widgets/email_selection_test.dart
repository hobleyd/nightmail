import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/email_address.dart';
import 'package:nightmail/domain/entities/email_folder.dart';
import 'package:nightmail/presentation/blocs/email_detail/email_detail_bloc.dart';
import 'package:nightmail/presentation/blocs/email_detail/email_detail_event.dart';
import 'package:nightmail/presentation/blocs/email_detail/email_detail_state.dart';
import 'package:nightmail/presentation/blocs/email_list/email_list_bloc.dart';
import 'package:nightmail/presentation/blocs/email_list/email_list_event.dart';
import 'package:nightmail/presentation/blocs/email_list/email_list_state.dart';
import 'package:nightmail/presentation/blocs/folder_list/folder_list_bloc.dart';
import 'package:nightmail/presentation/blocs/folder_list/folder_list_event.dart';
import 'package:nightmail/presentation/blocs/folder_list/folder_list_state.dart';
import 'package:nightmail/presentation/blocs/home/home_cubit.dart';
import 'package:nightmail/presentation/blocs/mail_poller/mail_poller_cubit.dart';
import 'package:nightmail/presentation/blocs/mail_poller/mail_poller_state.dart';
import 'package:nightmail/presentation/widgets/email_selection.dart';

Email _email(
  String id, {
  bool isRead = false,
  String? conversationId,
  String folder = 'inbox-id',
}) =>
    Email(
      id: id,
      subject: id,
      from: const EmailAddress(address: 'a@b.com'),
      toRecipients: const [],
      ccRecipients: const [],
      bodyPreview: '',
      body: 'body',
      bodyType: EmailBodyType.text,
      isRead: isRead,
      receivedDateTime: DateTime(2026, 6, 1),
      importance: EmailImportance.normal,
      parentFolderId: folder,
      conversationId: conversationId,
    );

class _Detail extends Cubit<EmailDetailState> implements EmailDetailBloc {
  _Detail() : super(const EmailDetailInitial());
  final events = <EmailDetailEvent>[];
  @override
  void add(EmailDetailEvent event) => events.add(event);
  void push(EmailDetailState s) => emit(s);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _List extends Cubit<EmailListState> implements EmailListBloc {
  _List(super.initial);
  final events = <EmailListEvent>[];
  @override
  void add(EmailListEvent event) => events.add(event);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Folders extends Cubit<FolderListState> implements FolderListBloc {
  _Folders(super.initial);
  final events = <FolderListEvent>[];
  @override
  void add(FolderListEvent event) => events.add(event);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Home extends Cubit<HomeState> implements HomeCubit {
  _Home() : super(const HomeState());
  String? opened;
  String? selected;
  @override
  void selectEmail(String emailId) => selected = emailId;
  @override
  void openEmailFromNotification(String emailId) => opened = emailId;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Poller extends Cubit<MailPollerState> implements MailPollerCubit {
  _Poller() : super(const MailPollerState(
          accountsWithNewMail: {},
          pollIntervalSeconds: 30,
        ));
  int decrements = 0;
  @override
  void decrementUnreadCount() => decrements++;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late _Detail detail;
  late _List list;
  late _Folders folders;
  late _Home home;
  late _Poller poller;

  Future<BuildContext> pumpHost(
    WidgetTester tester,
    EmailListState listState,
  ) async {
    detail = _Detail();
    list = _List(listState);
    folders = _Folders(const FolderListLoaded(folders: [
      EmailFolder(
        id: 'inbox-id',
        displayName: 'Inbox',
        totalItemCount: 5,
        unreadItemCount: 3,
      ),
      EmailFolder(
        id: 'archive-id',
        displayName: 'Archive',
        totalItemCount: 5,
        unreadItemCount: 1,
      ),
    ]));
    home = _Home();
    poller = _Poller();
    await tester.pumpWidget(MultiBlocProvider(
      providers: [
        BlocProvider<EmailDetailBloc>.value(value: detail),
        BlocProvider<EmailListBloc>.value(value: list),
        BlocProvider<FolderListBloc>.value(value: folders),
        BlocProvider<HomeCubit>.value(value: home),
        BlocProvider<MailPollerCubit>.value(value: poller),
      ],
      child: const SizedBox(key: Key('host')),
    ));
    return tester.element(find.byKey(const Key('host')));
  }

  Future<void> open(WidgetTester tester, EmailListState listState) async {
    openNotifiedEmailForReading(await pumpHost(tester, listState), 'id1');
    expect(home.opened, 'id1');
    expect(list.events, isEmpty);
  }

  List<String> marked() => [
        for (final e
            in list.events.whereType<EmailListMarkThreadReadRequested>())
          ...e.emailIds,
      ];

  testWidgets('marks the message read before the list has loaded',
      (tester) async {
    await open(tester, const EmailListLoading());
    detail.push(EmailDetailLoaded(email: _email('id1')));
    await tester.pump();

    expect(marked(), ['id1']);
    expect(folders.events, [
      const FolderListUnreadCountChanged(
          folderId: 'inbox-id', unreadCountDelta: -1),
    ]);
    expect(poller.decrements, 1);
  });

  testWidgets('marks a message the loaded list does not hold, and its thread',
      (tester) async {
    await open(
      tester,
      EmailListLoaded(
        emails: [
          _email('older', conversationId: 'c'),
          _email('other', conversationId: 'd'),
        ],
        hasMore: false,
      ),
    );
    detail.push(EmailDetailLoaded(email: _email('id1', conversationId: 'c')));
    await tester.pump();

    expect(marked(), unorderedEquals(['older', 'id1']));
    expect(poller.decrements, 2);
  });

  testWidgets('a message already read changes nothing', (tester) async {
    await open(tester, const EmailListLoading());
    detail.push(EmailDetailLoaded(email: _email('id1', isRead: true)));
    await tester.pump();

    expect(marked(), isEmpty);
    expect(folders.events, isEmpty);
    expect(poller.decrements, 0);
  });

  testWidgets('a message that fails to load stays unread', (tester) async {
    await open(tester, const EmailListLoading());
    detail.push(const EmailDetailError(message: 'offline', emailId: 'id1'));
    await tester.pump();

    expect(marked(), isEmpty);
    expect(poller.decrements, 0);
  });

  testWidgets('a linked email is marked and counted in its own folder',
      (tester) async {
    final context =
        await pumpHost(tester, const EmailListLoaded(emails: [], hasMore: false));
    openLinkedEmailForReading(context, 'id1');
    expect(home.selected, 'id1');
    expect(list.events, [const EmailListThreadFocusRequested(emailId: 'id1')]);

    // The task's row can be gone before the message arrives.
    await tester.pumpWidget(const SizedBox());
    detail.push(EmailDetailLoaded(email: _email('id1', folder: 'archive-id')));
    await tester.pump();

    expect(marked(), ['id1']);
    expect(folders.events, [
      const FolderListUnreadCountChanged(
          folderId: 'archive-id', unreadCountDelta: -1),
    ]);
    expect(poller.decrements, 0);
  });

  testWidgets('a linked Inbox email moves the Inbox badge', (tester) async {
    openLinkedEmailForReading(
        await pumpHost(tester, const EmailListLoading()), 'id1');
    detail.push(EmailDetailLoaded(email: _email('id1')));
    await tester.pump();

    expect(poller.decrements, 1);
  });

  testWidgets('a linked email with no reading pane dispatches nothing',
      (tester) async {
    await tester.pumpWidget(const SizedBox(key: Key('bare')));
    expect(
      () => openLinkedEmailForReading(
          tester.element(find.byKey(const Key('bare'))), 'id1'),
      throwsA(anything),
    );
  });
}
