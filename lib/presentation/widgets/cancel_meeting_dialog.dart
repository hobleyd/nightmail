import 'package:flutter/material.dart';

import '../../domain/entities/calendar_event.dart';
import 'adaptive_alert_dialog.dart';

/// What cancelling [event] on its own is called: one occurrence of a series is
/// an "instance", anything else the meeting.
String cancelMeetingLabel(CalendarEvent event) =>
    event.isRecurringOccurrence ? 'Cancel Instance' : 'Cancel Meeting';

/// Asks before cancelling a meeting the user organizes, since the guests are
/// told. Shared by the calendar's context menu and the event form. Returns
/// whether to go ahead.
Future<bool> confirmCancelMeeting(
  BuildContext context,
  CalendarEvent event, {
  bool series = false,
}) async {
  final title = series ? 'Cancel Series' : cancelMeetingLabel(event);
  final content = series
      ? 'Cancel all occurrences of "${event.subject}"? '
          'Cancellation notices will be sent to all attendees.'
      : event.isRecurringOccurrence
          ? 'Cancel this occurrence of "${event.subject}"? '
              'A cancellation notice will be sent to all attendees.'
          : 'Cancel "${event.subject}" and send cancellation notices to all attendees?';

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AdaptiveAlertDialog(
      title: Text(title),
      content: Text(content),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Keep'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.red),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(title, style: const TextStyle(color: Colors.white)),
        ),
      ],
    ),
  );
  return confirmed == true;
}
