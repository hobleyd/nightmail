import 'package:equatable/equatable.dart';

import '../../../domain/entities/calendar_event.dart';

sealed class EventEditState extends Equatable {
  const EventEditState();

  @override
  List<Object?> get props => [];
}

final class EventEditInitial extends EventEditState {
  const EventEditInitial();
}

final class EventEditSaving extends EventEditState {
  const EventEditSaving();
}

final class EventEditSaved extends EventEditState {
  const EventEditSaved({required this.event});
  final CalendarEvent event;

  @override
  List<Object?> get props => [event];
}

/// A counter-proposal went out. Distinct from [EventEditSaved] because there is
/// no saved event to report: the meeting stays where the organizer put it
/// until they answer.
final class EventEditProposed extends EventEditState {
  const EventEditProposed({required this.eventId});
  final String eventId;

  @override
  List<Object?> get props => [eventId];
}

/// The meeting was cancelled, so there is nothing left for the form to show.
final class EventEditCancelled extends EventEditState {
  const EventEditCancelled({required this.eventId});
  final String eventId;

  @override
  List<Object?> get props => [eventId];
}

final class EventEditError extends EventEditState {
  const EventEditError({required this.message});
  final String message;

  @override
  List<Object?> get props => [message];
}
