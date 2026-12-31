import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/core/settings/app_settings.dart';
import 'package:nightmail/domain/entities/calendar_event.dart';
import 'package:nightmail/domain/entities/attendee_availability.dart';
import 'package:nightmail/domain/entities/contact_suggestion.dart';
import 'package:nightmail/domain/repositories/calendar_repository.dart';
import 'package:nightmail/domain/repositories/system_contacts_repository.dart';
import 'package:nightmail/domain/usecases/check_attendees_availability.dart';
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

// A *new* meeting seeded from an email — the reading pane's "New meeting
// from this email" — opens with the title, guests and notes it was given,
// and fetches those guests' free/busy straight away as an existing meeting
// would. The organizer is not among the chips even when the seed names them.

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

class _FakeCreateCalendarEvent extends Fake implements CreateCalendarEvent {
  int calls = 0;

  @override
  Future<Either<Failure, CalendarEvent>> call(
      CreateCalendarEventParams params) async {
    calls++;
    return const Left(ServerFailure(message: 'not in this test'));
  }
}

class _FakeAppSettings extends Fake implements AppSettings {
  _FakeAppSettings(this.limits);
  final List<String> limits;

  @override
  Future<List<String>> loadActionLimits() async => limits;
}

class _FakeUpdateCalendarEvent extends Fake implements UpdateCalendarEvent {}

class _FakeProposeNewTime extends Fake implements ProposeNewTime {}

class _FakeCancelCalendarEvent extends Fake implements CancelCalendarEvent {}

class _FakeNotificationService extends Fake implements NotificationService {}

class _FakeSystemContacts extends Fake implements SystemContactsRepository {
  @override
  Future<void> warmUp() async {}

  @override
  Future<List<ContactSuggestion>> search(String query) async => const [];
}

class _RecordingCalendarRepository extends Fake implements CalendarRepository {
  final availabilityCalls = <List<String>>[];

  @override
  Future<Either<Failure, List<AttendeeAvailability>>>
      checkAttendeesAvailability({
    required List<String> emails,
    required DateTime start,
    required DateTime end,
    String? organizerEmail,
    String? accountId,
    String? excludeEventId,
    DateTime? excludeStart,
    DateTime? excludeEnd,
  }) async {
    availabilityCalls.add(emails);
    return const Right([]);
  }
}

/// Settings › General › Limits at event save: a meeting limit that applies
/// names itself; Go Back saves nothing, Save Anyway saves.
void main() {
  late _RecordingCalendarRepository repository;
  late _FakeCreateCalendarEvent create;

  // The form's default start is "now"-relative, so the blocking case uses
  // two limits that together cover every day.
  const alwaysBlocked = ['No meetings on weekends', 'No meetings on weekdays'];

  void register(List<String> limits) {
    repository = _RecordingCalendarRepository();
    create = _FakeCreateCalendarEvent();
    sl.registerSingleton<AccountManager>(_FakeAccountManager());
    sl.registerSingleton<SystemContactsRepository>(_FakeSystemContacts());
    sl.registerSingleton<AppSettings>(_FakeAppSettings(limits));
  }

  tearDown(() => sl.reset());

  Future<void> pumpForm(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: BlocProvider<EventEditBloc>(
          create: (_) => EventEditBloc(
            createCalendarEvent: create,
            updateCalendarEvent: _FakeUpdateCalendarEvent(),
            proposeNewTime: _FakeProposeNewTime(),
            cancelCalendarEvent: _FakeCancelCalendarEvent(),
            notificationService: _FakeNotificationService(),
            accountId: 'acct-1',
          ),
          child: Center(
            child: SizedBox(
              width: 1000,
              height: 800,
              child: EventEditForm(
                accountId: 'acct-1',
                initialSubject: 'Budget',
                onClose: () {},
                checkAttendeesAvailability:
                    CheckAttendeesAvailability(repository),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
  }

  testWidgets('a limit that applies names itself; Go Back saves nothing',
      (tester) async {
    register(alwaysBlocked);
    await pumpForm(tester);
    await tester.tap(find.text('Save Event'));
    await tester.pumpAndSettle();

    expect(find.text('Your Limit Says Not Then'), findsOneWidget);
    await tester.tap(find.text('Go Back'));
    await tester.pumpAndSettle();
    expect(create.calls, 0);
  });

  testWidgets('Save Anyway saves', (tester) async {
    register(alwaysBlocked);
    await pumpForm(tester);
    await tester.tap(find.text('Save Event'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save Anyway'));
    await tester.pumpAndSettle();
    expect(create.calls, 1);
  });

  testWidgets('a send limit does not stop a meeting', (tester) async {
    register(const ['No email on weekends', 'No email on weekdays']);
    await pumpForm(tester);
    await tester.tap(find.text('Save Event'));
    await tester.pumpAndSettle();
    expect(find.text('Your Limit Says Not Then'), findsNothing);
    expect(create.calls, 1);
  });
}
