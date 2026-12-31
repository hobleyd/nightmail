import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../domain/usecases/cancel_calendar_event.dart';
import '../../../domain/usecases/create_calendar_event.dart';
import '../../../domain/usecases/propose_new_time.dart';
import '../../../domain/usecases/update_calendar_event.dart';
import '../../../infrastructure/notifications/notification_service.dart';
import '../../../infrastructure/notifications/reminder_reconcile_channel.dart';
import 'event_edit_event.dart';
import 'event_edit_state.dart';

class EventEditBloc extends Bloc<EventEditBlocEvent, EventEditState> {
  EventEditBloc({
    required this._createCalendarEvent,
    required this._updateCalendarEvent,
    required this._proposeNewTime,
    required this._cancelCalendarEvent,
    required this._notificationService,
    this.accountId,
    Future<void> Function()? requestReminderReconcile,
  })  : _requestReminderReconcile =
            requestReminderReconcile ?? ReminderReconcileChannel.reconcileNow,
        super(const EventEditInitial()) {
    on<EventEditSubmitted>(_onSubmitted);
    on<EventEditProposeSubmitted>(_onProposeSubmitted);
    on<EventEditCancelSubmitted>(_onCancelSubmitted);
  }

  final CreateCalendarEvent _createCalendarEvent;
  final UpdateCalendarEvent _updateCalendarEvent;
  final ProposeNewTime _proposeNewTime;
  final CancelCalendarEvent _cancelCalendarEvent;
  final NotificationService _notificationService;

  /// The account this event belongs to. Needed to namespace scheduled
  /// reminder notification ids; reminder scheduling is skipped if null.
  final String? accountId;

  /// Re-derives every reminder from the server now (see
  /// [ReminderReconcileChannel.reconcileNow]).
  ///
  /// The cancel/schedule below is keyed by the id that was edited, and a
  /// reminder is filed under each *occurrence's* id. Saving a series edits the
  /// master, and moving it re-keys every occurrence (Google names an instance
  /// `<master>_<start>`), so no id this bloc holds reaches the old countdown:
  /// a 1:1 moved 30 minutes later still announced itself at the old time until
  /// the 15-minute cycle came round. Only a fetch sees the new ids.
  final Future<void> Function() _requestReminderReconcile;

  Future<void> _onSubmitted(
    EventEditSubmitted event,
    Emitter<EventEditState> emit,
  ) async {
    emit(const EventEditSaving());

    if (event.id == null) {
      final result = await _createCalendarEvent(
        CreateCalendarEventParams(
          subject: event.subject,
          start: event.start,
          end: event.end,
          isAllDay: event.isAllDay,
          timezone: event.timezone,
          location: event.location,
          description: event.description,
          attendeeEmails: event.attendeeEmails,
          roomEmails: event.roomEmails,
          recurrence: event.recurrence,
          isOnlineMeeting: event.isOnlineMeeting,
          reminderMinutes: event.reminderMinutes,
        ),
      );
      result.fold(
        (f) => emit(EventEditError(message: f.message)),
        (e) {
          final id = accountId;
          if (id != null && event.reminderMinutes != null) {
            _notificationService.scheduleEventReminder(
              accountId: id,
              eventId: e.id,
              eventTitle: e.subject,
              startUtc: e.start,
              reminderMinutes: event.reminderMinutes!,
              startIso: e.start.toIso8601String(),
            );
          }
          emit(EventEditSaved(event: e));
        },
      );
    } else {
      final result = await _updateCalendarEvent(
        UpdateCalendarEventParams(
          id: event.id!,
          subject: event.subject,
          start: event.start,
          end: event.end,
          isAllDay: event.isAllDay,
          timezone: event.timezone,
          location: event.location,
          description: event.description,
          attendeeEmails: event.attendeeEmails,
          roomEmails: event.roomEmails,
          recurrence: event.recurrence,
          isOnlineMeeting: event.isOnlineMeeting,
          reminderMinutes: event.reminderMinutes,
          notifyScope: event.notifyScope,
        ),
      );
      // Sent before Saved, which closes the edit window and its engine with
      // it, but not awaited: the reply waits on a fetch of every account.
      if (result.isRight()) unawaited(_requestReminderReconcile());
      result.fold(
        (f) => emit(EventEditError(message: f.message)),
        (e) {
          final id = accountId;
          if (id != null) {
            _notificationService.cancelEventReminder(
                accountId: id, eventId: e.id);
            if (event.reminderMinutes != null) {
              _notificationService.scheduleEventReminder(
                accountId: id,
                eventId: e.id,
                eventTitle: e.subject,
                startUtc: e.start,
                reminderMinutes: event.reminderMinutes!,
                startIso: e.start.toIso8601String(),
              );
            }
          }
          emit(EventEditSaved(event: e));
        },
      );
    }
  }

  /// An attendee's counter-proposal. Nothing about the meeting is saved — only
  /// the organizer can move it, by accepting — so this bypasses the create/
  /// update path entirely and there is no reminder to reschedule.
  Future<void> _onProposeSubmitted(
    EventEditProposeSubmitted event,
    Emitter<EventEditState> emit,
  ) async {
    emit(const EventEditSaving());
    final result = await _proposeNewTime(
      ProposeNewTimeParams(
        eventId: event.eventId,
        newStart: event.newStart,
        newEnd: event.newEnd,
        timezone: event.timezone,
        message: event.message,
      ),
    );
    result.fold(
      (f) => emit(EventEditError(message: f.message)),
      (_) => emit(EventEditProposed(eventId: event.eventId)),
    );
  }

  /// The organizer cancelling this meeting, or this one occurrence of it.
  Future<void> _onCancelSubmitted(
    EventEditCancelSubmitted event,
    Emitter<EventEditState> emit,
  ) async {
    emit(const EventEditSaving());
    final result = await _cancelCalendarEvent(CancelCalendarEventParams(
      eventId: event.eventId,
      accountId: accountId,
    ));
    final failure = result.getLeft().toNullable();
    if (failure != null) {
      emit(EventEditError(message: failure.message));
      return;
    }
    final id = accountId;
    if (id != null) {
      // Awaited: Cancelled closes the edit window and its engine with it.
      await _notificationService.cancelEventReminder(
          accountId: id, eventId: event.eventId);
    }
    emit(EventEditCancelled(eventId: event.eventId));
  }
}
