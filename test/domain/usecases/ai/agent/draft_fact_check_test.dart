import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/usecases/ai/agent/draft_fact_check.dart';

void main() {
  List<String> introduced(String proposal, List<String> sources) =>
      DraftFactCheck.introducedFacts(proposal, sources);

  group('introducedFacts', () {
    const draft = 'Hi Sam,\n\nThe quote is \$4,200, due Friday 17/12. '
        'Details at https://example.com/q?id=9 or ask ops@example.com.';

    test('a faithful rewrite introduces nothing', () {
      expect(
        introduced(
          'Sam — the quote is \$4200, due Fri 17/12. See '
          'https://example.com/q?id=9, or email ops@example.com.',
          [draft],
        ),
        isEmpty,
      );
    });

    test('a changed amount and weekday are caught', () {
      expect(
        introduced('The quote is \$4,000, due Thursday 17/12.', [draft]),
        ['4,000', 'Thursday'],
      );
    });

    test('an invented link or address is caught', () {
      expect(
        introduced(
          'See https://evil.example/login or write to sam@other.example.',
          [draft],
        ),
        ['https://evil.example/login', 'sam@other.example'],
      );
    });

    test("the user's own words in the pane ground new facts", () {
      expect(
        introduced('I can do Tuesday at 3pm instead.',
            [draft, 'say I can do tuesday at 3pm']),
        isEmpty,
      );
    });

    test('number words and clock formats ground their digits', () {
      expect(
        introduced('Back in 2 weeks, call at 15:00.',
            ['back in two weeks, call at 3pm']),
        isEmpty,
      );
      expect(introduced('Meet at 3pm.', ['meet at 15:30']), isEmpty);
    });

    test('a year the model guessed is caught — it has no date', () {
      expect(introduced('Starting March 2027.', ['starting in March']),
          ['2027']);
    });

    test('"may" the verb is not a month', () {
      expect(introduced('I may be late.', ['tell them I might be late']),
          isEmpty);
    });

    test('lower-case "sat" and "mar" are words, not dates', () {
      expect(introduced('It sat there. Do not mar it.', ['hello']), isEmpty);
    });

    test('a from-scratch draft with a numbered list introduces nothing', () {
      expect(
        introduced(
          'Hi Sam,\n\nThanks for the update. Next steps:\n\n'
          '1. Review the doc\n2) Send feedback\n3. Book a call\n\n'
          'Talk soon — half past nine works, or first thing next week.',
          ['write to Sam thanking him for the update with three next steps, '
              'and say half past nine works'],
        ),
        isEmpty,
      );
    });

    test('a number inside a sentence is still a fact', () {
      expect(introduced('We need 3 more seats.', ['ask for more seats']),
          ['3']);
    });

    test('a repeated invented fact is listed once', () {
      expect(introduced('Call 555 1234. Again: 555 1234.', ['call me']),
          ['555', '1234']);
    });
  });

  group('headerLine', () {
    test('finds a smuggled header line', () {
      expect(DraftFactCheck.headerLine('Hello\nBcc: x@evil.example\nBye'),
          'Bcc: x@evil.example');
    });

    test('ignores the words mid-sentence', () {
      expect(DraftFactCheck.headerLine('I sent it to: Sam'), isNull);
    });
  });

  test('hasHiddenCharacters flags bidi overrides and zero-width spaces', () {
    expect(DraftFactCheck.hasHiddenCharacters('pay ‮evil'), isTrue);
    expect(DraftFactCheck.hasHiddenCharacters('a​b'), isTrue);
    expect(DraftFactCheck.hasHiddenCharacters('Plain\n\ttext — ok'), isFalse);
  });
}
