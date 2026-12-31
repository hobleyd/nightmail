import 'package:equatable/equatable.dart';

import '../../../domain/entities/calendar_recurrence.dart';
import '../../../domain/entities/meeting_notify_scope.dart';

sealed class EventEditBlocEvent extends Equatable {
  const EventEditBlocEvent();

  @override
  List<Object?> get props => [];
}

final class EventEditSubmitted extends EventEditBlocEvent {
  const EventEditSubmitted({
    this.id,
    required this.subject,
    required this.start,
    required this.end,
    required this.isAllDay,
    required this.timezone,
    this.location,
    this.description,
    this.attendeeEmails = const [],
    this.roomEmails = const [],
    this.recurrence,
    this.isOnlineMeeting = false,
    this.reminderMinutes,
    this.notifyScope = MeetingNotifyScope.all,
  });

  /// Null for create, non-null for update.
  final String? id;
  final String subject;
  final DateTime start;
  final DateTime end;
  final bool isAllDay;
  final String timezone;
  final String? location;
  final String? description;
  final List<String> attendeeEmails;

  /// Rooms to book, as mailbox addresses. Kept apart from [attendeeEmails]
  /// because they are invited as resources rather than people; see
  /// `CreateCalendarEventParams.roomEmails`.
  final List<String> roomEmails;

  final CalendarRecurrence? recurrence;

  /// Whether to attach a provider-native online meeting (Teams or Google Meet).
  final bool isOnlineMeeting;

  /// Minutes before start to fire a reminder. Null means no reminder.
  final int? reminderMinutes;

  /// Which attendees to email about this save (updates only; ignored on create,
  /// where every attendee is always invited).
  final MeetingNotifyScope notifyScope;

  @override
  List<Object?> get props => [
        id,
        subject,
        start,
        end,
        isAllDay,
        timezone,
        location,
        description,
        attendeeEmails,
        roomEmails,
        recurrence,
        isOnlineMeeting,
        reminderMinutes,
        notifyScope,
      ];
}

/// An attendee proposing a different slot for somebody else's meeting. Sent
/// from the event form's propose mode; see `EventEditForm.proposeNewTime`.
final class EventEditProposeSubmitted extends EventEditBlocEvent {
  const EventEditProposeSubmitted({
    required this.eventId,
    required this.newStart,
    required this.newEnd,
    this.timezone,
    this.message,
  });

  final String eventId;
  final DateTime newStart;
  final DateTime newEnd;

  /// IANA zone the wall-clock [newStart]/[newEnd] are expressed in.
  final String? timezone;

  /// Optional note to the organizer, sent with the counter-proposal.
  final String? message;

  @override
  List<Object?> get props => [eventId, newStart, newEnd, timezone, message];
}

/// The organizer cancelling the meeting on the form. [eventId] is one
/// occurrence or a one-off meeting, never a series master: cancelling a master
/// takes every occurrence with it.
final class EventEditCancelSubmitted extends EventEditBlocEvent {
  const EventEditCancelSubmitted({required this.eventId});

  final String eventId;

  @override
  List<Object?> get props => [eventId];
}
