/// A limit the user wrote in their own words — "No email on weekends",
/// "Don't send after 6pm", "No meetings before 9am" — parsed into a check
/// NightMail runs at the moment of the action, not when it was drafted.
///
/// Recognised sentences become hard checks; anything else is refused at
/// entry ([parse] returns null), so a limit the user sees listed is a limit
/// that is enforced. One restriction per sentence: a day set, a clock
/// bound, or both together ("no email after 5pm on Fridays"). An ambiguous
/// clock ("after five", "after 5" with no am/pm) is not recognised.
///
/// Times compare to the minute in local time: "before 9am" blocks 08:59 and
/// allows 09:00; "after 17:30" blocks 17:31 onwards. An event is judged by
/// its start, and an all-day event only by its date. Idea from opendawn's
/// `shared/rules.ts`.
enum LimitedAction { send, meeting }

class ActionLimit {
  const ActionLimit._({
    required this.text,
    required this.action,
    required this.weekdays,
    this.beforeMinute,
    this.afterMinute,
  });

  /// What the user wrote, trimmed; shown back to them when it blocks.
  final String text;
  final LimitedAction action;

  /// `DateTime.weekday` values (1 = Monday); empty means every day.
  final Set<int> weekdays;

  /// Blocks a time earlier than this many minutes after midnight.
  final int? beforeMinute;

  /// Blocks a time later than this many minutes after midnight.
  final int? afterMinute;

  /// The check [text] describes, or null when it is not one NightMail can
  /// enforce.
  static ActionLimit? parse(String text) {
    final trimmed = text.trim();
    final s = trimmed.toLowerCase().replaceAll('’', "'");
    if (!_negation.hasMatch(s)) return null;
    // A condition or a person would be dropped and the limit widened to
    // everyone, always — refuse instead ("…unless urgent", "email Sam").
    if (_condition.hasMatch(s) || _namesSomeone(trimmed)) return null;
    final send = _sendWords.hasMatch(s);
    final meeting = _meetingWords.hasMatch(s);
    if (send == meeting) return null;

    final weekdays = <int>{};
    if (_weekend.hasMatch(s)) weekdays.addAll(const {6, 7});
    if (_weekdaysWord.hasMatch(s)) weekdays.addAll(const {1, 2, 3, 4, 5});
    _dayNames.forEach((name, day) {
      if (RegExp('\\b${name}s?\\b').hasMatch(s)) weekdays.add(day);
    });

    int? before;
    int? after;
    final bounds = _bound.allMatches(s).toList();
    if (bounds.length > 1) return null;
    for (final m in bounds) {
      final minute = _clock(m.group(2)!);
      if (minute == null) return null;
      if (m.group(1) == 'before') {
        before = minute;
      } else {
        after = minute;
      }
    }
    // A bound word with a clock we could not read ("after five").
    if (bounds.isEmpty && RegExp(r'\b(before|after)\b').hasMatch(s)) {
      return null;
    }
    if (weekdays.isEmpty && before == null && after == null) return null;
    if (weekdays.length == 7 && before == null && after == null) return null;

    return ActionLimit._(
      text: trimmed,
      action: send ? LimitedAction.send : LimitedAction.meeting,
      weekdays: weekdays,
      beforeMinute: before,
      afterMinute: after,
    );
  }

  /// Whether sending at [at] (local time) breaks this limit.
  bool blocksSend(DateTime at) =>
      action == LimitedAction.send && _blocks(at, allDay: false);

  /// Whether an event starting at [start] (local) breaks this limit.
  bool blocksEvent(DateTime start, {bool allDay = false}) =>
      action == LimitedAction.meeting && _blocks(start, allDay: allDay);

  bool _blocks(DateTime at, {required bool allDay}) {
    if (weekdays.isNotEmpty && !weekdays.contains(at.weekday)) return false;
    if (allDay) return weekdays.isNotEmpty;
    final minute = at.hour * 60 + at.minute;
    final early = beforeMinute != null && minute < beforeMinute!;
    final late = afterMinute != null && minute > afterMinute!;
    if (beforeMinute == null && afterMinute == null) return true;
    return early || late;
  }

  /// "Blocks sending on Saturday and Sunday after 17:30."
  String describe() {
    final what = action == LimitedAction.send
        ? 'sending'
        : 'meetings and time blocks starting';
    final parts = <String>[];
    if (beforeMinute != null) parts.add('before ${_hhmm(beforeMinute!)}');
    if (afterMinute != null) parts.add('after ${_hhmm(afterMinute!)}');
    if (weekdays.isNotEmpty) parts.add('on ${_days(weekdays)}');
    return 'Blocks $what ${parts.join(' ')}.';
  }

  /// The first of [limits] that blocks sending at [at].
  static ActionLimit? blockingSend(Iterable<ActionLimit> limits, DateTime at) {
    for (final l in limits) {
      if (l.blocksSend(at)) return l;
    }
    return null;
  }

  /// The first of [limits] that blocks an event starting at [start].
  static ActionLimit? blockingEvent(
    Iterable<ActionLimit> limits,
    DateTime start, {
    bool allDay = false,
  }) {
    for (final l in limits) {
      if (l.blocksEvent(start, allDay: allDay)) return l;
    }
    return null;
  }

  /// [texts] parsed, the unrecognised dropped.
  static List<ActionLimit> parseAll(Iterable<String> texts) =>
      [for (final t in texts) ?parse(t)];

  // --- parsing ------------------------------------------------------------

  static final _negation = RegExp(
      r"^\s*(never|no|don't|dont|do not|avoid|stop)\b");
  static final _condition = RegExp(
      r'\b(unless|except|excluding|apart from|other than|if|when|whenever|'
      r'but|only|to|from|with|about|for)\b');

  /// A capitalised word past the first that is not a day, month or
  /// meridiem: a name ("Don't email Sam on weekends").
  static bool _namesSomeone(String text) {
    final words = text.split(RegExp(r'\s+')).skip(1);
    for (final raw in words) {
      final w = raw.replaceAll(RegExp(r"[^A-Za-z'.]"), '');
      if (w.isEmpty || w[0] != w[0].toUpperCase() || w[0] == w[0].toLowerCase()) {
        continue;
      }
      final lower = w.toLowerCase().replaceAll('.', '');
      if (_dayNames.keys.any((d) => lower.startsWith(d)) ||
          _calendarWords.contains(lower) ||
          lower == 'am' ||
          lower == 'pm' ||
          lower == 'i') {
        continue;
      }
      return true;
    }
    return false;
  }

  static const _calendarWords = {
    'january', 'february', 'march', 'april', 'may', 'june', 'july',
    'august', 'september', 'october', 'november', 'december', 'noon',
    'midday', 'midnight', 'weekends', 'weekend', 'weekdays',
  };

  static final _sendWords =
      RegExp(r'\b(e-?mails?|e-?mailing|mail|send|sending|sent|messages?)\b');
  static final _meetingWords = RegExp(
      r'\b(meetings?|events?|book|booking|schedule|scheduling|appointments?|'
      r'calls?|calendar)\b');
  static final _weekend = RegExp(r'\bweekends?\b');
  static final _weekdaysWord = RegExp(r'\bweekdays\b');
  static const _dayNames = {
    'monday': 1, 'tuesday': 2, 'wednesday': 3, 'thursday': 4,
    'friday': 5, 'saturday': 6, 'sunday': 7,
  };
  static final _bound = RegExp(
      r'\b(before|after)\s+(noon|midday|midnight|\d{1,2}(?::\d{2})?\s*'
      r'(?:[ap]\.?m\.?)?)(?![\w:])');

  /// Minutes after midnight, or null when the clock is ambiguous.
  static int? _clock(String raw) {
    final v = raw.replaceAll(RegExp(r'[\s.]'), '');
    if (v == 'noon' || v == 'midday') return 12 * 60;
    if (v == 'midnight') return 0;
    final m = RegExp(r'^(\d{1,2})(?::(\d{2}))?([ap]m)?$').firstMatch(v);
    if (m == null) return null;
    var hour = int.parse(m.group(1)!);
    final minute = int.parse(m.group(2) ?? '0');
    final meridiem = m.group(3);
    if (minute > 59) return null;
    if (meridiem == null) {
      // "17:30" and "08:00" read one way; "5" or "5:30" could be either
      // half of the day, so they are not a limit NightMail will guess at.
      final hasColon = m.group(2) != null;
      final leadingZero = m.group(1)!.length == 2 && m.group(1)![0] == '0';
      final clear = hasColon && (hour >= 13 || leadingZero);
      if (!clear || hour > 23) return null;
    } else {
      if (hour < 1 || hour > 12) return null;
      if (meridiem == 'pm' && hour != 12) hour += 12;
      if (meridiem == 'am' && hour == 12) hour = 0;
    }
    return hour * 60 + minute;
  }

  static String _hhmm(int minute) =>
      '${(minute ~/ 60).toString().padLeft(2, '0')}:'
      '${(minute % 60).toString().padLeft(2, '0')}';

  static const _names = [
    'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday',
    'Sunday',
  ];

  static String _days(Set<int> days) {
    final sorted = days.toList()..sort();
    final names = [for (final d in sorted) _names[d - 1]];
    if (names.length == 1) return names.single;
    return '${names.sublist(0, names.length - 1).join(', ')} and '
        '${names.last}';
  }
}
