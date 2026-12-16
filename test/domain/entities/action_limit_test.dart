import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/action_limit.dart';

void main() {
  // 2026-12-19 is a Saturday, 2026-12-18 a Friday.
  final saturdayNoon = DateTime(2026, 12, 19, 12);
  final fridayAt = (int h, [int m = 0]) => DateTime(2026, 12, 18, h, m);

  group('parse', () {
    test('a weekend send limit', () {
      final l = ActionLimit.parse("Don't email anyone on weekends")!;
      expect(l.action, LimitedAction.send);
      expect(l.blocksSend(saturdayNoon), isTrue);
      expect(l.blocksSend(fridayAt(12)), isFalse);
      expect(l.describe(), 'Blocks sending on Saturday and Sunday.');
    });

    test('an evening send limit compares to the minute', () {
      final l = ActionLimit.parse('Do not send emails after 17:30')!;
      expect(l.blocksSend(fridayAt(17, 30)), isFalse);
      expect(l.blocksSend(fridayAt(17, 31)), isTrue);
      expect(ActionLimit.parse('No email after 6pm')!.blocksSend(fridayAt(18, 1)),
          isTrue);
    });

    test('a morning meeting limit judges the start; all-day events skip clocks',
        () {
      final l = ActionLimit.parse('Never schedule a meeting before 9 AM')!;
      expect(l.action, LimitedAction.meeting);
      expect(l.blocksEvent(fridayAt(8, 59)), isTrue);
      expect(l.blocksEvent(fridayAt(9)), isFalse);
      expect(l.blocksEvent(fridayAt(0), allDay: true), isFalse);
      expect(l.blocksSend(fridayAt(8)), isFalse);
    });

    test('a day and a clock together', () {
      final l = ActionLimit.parse('No email after 5pm on Fridays')!;
      expect(l.blocksSend(fridayAt(17, 5)), isTrue);
      expect(l.blocksSend(DateTime(2026, 12, 17, 18)), isFalse); // Thursday
      expect(l.describe(), 'Blocks sending after 17:00 on Friday.');
    });

    test('a day-only meeting limit covers all-day events too', () {
      final l = ActionLimit.parse('No meetings on weekends')!;
      expect(l.blocksEvent(saturdayNoon, allDay: true), isTrue);
    });

    test('ambiguous or unenforceable sentences are not recognised', () {
      for (final text in [
        'No email after five',
        'No email after 5',
        'Never book meetings', // no day or time to check
        'Reply to Sam within a day',
        "Don't send meeting invites on weekends", // both actions
        'Prefer mornings for meetings', // not a restriction
        'No email after 6pm unless Sam asks before 9am', // two bounds
        'Never email on 25:00 after',
        "Don't email Sam on weekends", // a person
        'No email to clients after 6pm', // a recipient group
        'No email on weekends unless it is urgent', // a condition
        'No meetings before 9am except standups',
        'Only send email after 9am', // not a negation
      ]) {
        expect(ActionLimit.parse(text), isNull, reason: text);
      }
    });

    test('24-hour clocks with a leading zero or past noon read one way', () {
      expect(ActionLimit.parse('No meetings before 08:30'), isNotNull);
      expect(ActionLimit.parse('No meetings before 8:30'), isNull);
      expect(ActionLimit.parse('No meetings after noon'), isNotNull);
    });
  });

  test('blockingSend finds the first limit that applies', () {
    final limits = ActionLimit.parseAll([
      'No meetings on weekends',
      'gibberish',
      'No email on weekends',
    ]);
    expect(limits, hasLength(2));
    expect(ActionLimit.blockingSend(limits, saturdayNoon)!.text,
        'No email on weekends');
    expect(ActionLimit.blockingSend(limits, fridayAt(12)), isNull);
  });
}
