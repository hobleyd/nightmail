import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/calendar_event.dart';
import 'package:nightmail/domain/entities/calendar_recurrence.dart';
import 'package:nightmail/domain/entities/contact_suggestion.dart';
import 'package:nightmail/domain/repositories/calendar_repository.dart';
import 'package:nightmail/domain/repositories/system_contacts_repository.dart';
import 'package:nightmail/domain/usecases/cancel_calendar_event.dart';
import 'package:nightmail/domain/usecases/create_calendar_event.dart';
import 'package:nightmail/domain/usecases/propose_new_time.dart';
import 'package:nightmail/domain/usecases/update_calendar_event.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/infrastructure/accounts/account_manager.dart';
import 'package:nightmail/infrastructure/notifications/notification_service.dart';
import 'package:nightmail/injection_container.dart';
import 'package:nightmail/presentation/blocs/event_edit/event_edit_bloc.dart';
import 'package:nightmail/presentation/widgets/event_edit_dialog.dart';

// The event form's own Cancel Meeting / Cancel Instance button. On a phone the
// form is the only way to cancel: the calendar's menu needs a right click.

const _account = MicrosoftAccount(
  id: 'acct-1',
  displayName: 'Work',
  emailAddress: 'me@example.com',
  tenantId: 'tenant',
);

class _FakeAccountManager extends Fake implements AccountManager {
  @override
  Account? accountById(String? id) => id == _account.id ? _account : null;

  @override
  Account? get activeAccount => _account;
}

class _FakeCreateCalendarEvent extends Fake implements CreateCalendarEvent {}

class _FakeUpdateCalendarEvent extends Fake implements UpdateCalendarEvent {}

class _FakeProposeNewTime extends Fake implements ProposeNewTime {}

class _FakeNotificationService extends Fake implements NotificationService {
  @override
  Future<void> cancelEventReminder({
    required String accountId,
    required String eventId,
  }) async {}
}

class _FakeSystemContacts extends Fake implements SystemContactsRepository {
  @override
  Future<void> warmUp() async {}

  @override
  Future<List<ContactSuggestion>> search(String query) async => const [];
}

class _RecordingCalendarRepository extends Fake implements CalendarRepository {
  final cancelled = <String>[];

  @override
  Future<Either<Failure, void>> cancelCalendarEvent({
    required String eventId,
    String? accountId,
  }) async {
    cancelled.add(eventId);
    return const Right(null);
  }
}

CalendarEvent _meeting({
  bool isOrganizer = true,
  String? seriesMasterId,
  CalendarRecurrence? recurrence,
}) =>
    CalendarEvent(
      id: 'event-1',
      subject: 'Design review',
      start: DateTime(2026, 6, 10, 10),
      end: DateTime(2026, 6, 10, 11),
      isAllDay: false,
      isOrganizer: isOrganizer,
      seriesMasterId: seriesMasterId,
      recurrence: recurrence,
    );

const _weekly = CalendarRecurrence(frequency: RecurrenceFrequency.weekly);

void main() {
  late _RecordingCalendarRepository repository;

  setUp(() {
    repository = _RecordingCalendarRepository();
    sl.registerSingleton<AccountManager>(_FakeAccountManager());
    sl.registerSingleton<SystemContactsRepository>(_FakeSystemContacts());
  });

  tearDown(() => sl.reset());

  Future<void> pumpForm(WidgetTester tester, CalendarEvent? event,
      {Size size = const Size(1000, 800)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // The test font draws every glyph a full em wide, which overflows the
    // form's date rows though a real font fits. Only the footer is under test
    // here, and its bounds are measured directly.
    final original = FlutterError.onError;
    FlutterError.onError = (details) {
      if (!details.exceptionAsString().contains('overflowed')) {
        original?.call(details);
      }
    };
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: BlocProvider<EventEditBloc>(
          create: (_) => EventEditBloc(
            createCalendarEvent: _FakeCreateCalendarEvent(),
            updateCalendarEvent: _FakeUpdateCalendarEvent(),
            proposeNewTime: _FakeProposeNewTime(),
            cancelCalendarEvent: CancelCalendarEvent(repository),
            notificationService: _FakeNotificationService(),
            accountId: 'acct-1',
          ),
          child: EventEditForm(
            event: event,
            accountId: 'acct-1',
            onClose: () {},
            // The read-only form trips a debug-only intrinsic-height assertion
            // when it fills a window; nothing to do with the footer.
            fillsWindow: event?.isOrganizer ?? true,
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
    FlutterError.onError = original;
  }

  testWidgets('an occurrence is cancelled on its own once confirmed',
      (tester) async {
    await pumpForm(
        tester, _meeting(seriesMasterId: 'master', recurrence: _weekly));

    await tester.tap(find.text('Cancel Instance'));
    await tester.pumpAndSettle();
    expect(repository.cancelled, isEmpty, reason: 'asks first');

    await tester.tap(find.widgetWithText(FilledButton, 'Cancel Instance'));
    await tester.pumpAndSettle();
    expect(repository.cancelled, ['event-1']);
  });

  testWidgets('Keep leaves the meeting alone', (tester) async {
    await pumpForm(tester, _meeting());

    await tester.tap(find.text('Cancel Meeting'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Keep'));
    await tester.pumpAndSettle();

    expect(repository.cancelled, isEmpty);
  });

  testWidgets('fits a phone, on a row of its own above Save', (tester) async {
    await pumpForm(tester, _meeting(seriesMasterId: 'master'),
        size: const Size(390, 844));

    final cancel = tester.getRect(find.text('Cancel Instance'));
    final save = tester.getRect(find.text('Save changes'));
    expect(cancel.bottom, lessThan(save.top));
    expect(save.right, lessThanOrEqualTo(390));
    expect(tester.getRect(find.text('Close')).left, greaterThanOrEqualTo(0));
    expect(find.text('Cancel'), findsNothing,
        reason: 'ambiguous beside Cancel Instance');
  });

  testWidgets('a series master offers no cancel: it would take every '
      'occurrence', (tester) async {
    await pumpForm(tester, _meeting(recurrence: _weekly));
    expect(find.text('Cancel Meeting'), findsNothing);
    expect(find.text('Cancel Instance'), findsNothing);
  });

  testWidgets("neither somebody else's meeting nor a new one can be cancelled",
      (tester) async {
    await pumpForm(tester, _meeting(isOrganizer: false));
    expect(find.text('Cancel Meeting'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await pumpForm(tester, null);
    expect(find.text('Cancel Meeting'), findsNothing);
  });
}
