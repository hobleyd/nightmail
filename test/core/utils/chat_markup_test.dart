import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/core/utils/chat_markup.dart';

TextEditingValue _sel(String text, int start, [int? end]) => TextEditingValue(
      text: text,
      selection: TextSelection(baseOffset: start, extentOffset: end ?? start),
    );

String _shown(TextEditingValue v) {
  final s = v.selection;
  return '${v.text.substring(0, s.start)}[${v.text.substring(s.start, s.end)}]'
      '${v.text.substring(s.end)}';
}

void main() {
  group('chatMarkupSpans', () {
    List<(ChatMarkup, String)> of(String text) => [
          for (final s in chatMarkupSpans(text))
            (s.kind, text.substring(s.start, s.end)),
        ];

    test('finds each kind, nested either way round', () {
      expect(of('*a* _b_ ~c~ `d`'), [
        (ChatMarkup.bold, '*a*'),
        (ChatMarkup.italic, '_b_'),
        (ChatMarkup.strike, '~c~'),
        (ChatMarkup.code, '`d`'),
      ]);
      expect(of('_*x*_'), [(ChatMarkup.italic, '_*x*_'), (ChatMarkup.bold, '*x*')]);
      expect(of('*_x_*'), [(ChatMarkup.bold, '*_x_*'), (ChatMarkup.italic, '_x_')]);
    });

    test('leaves text that only looks like markup', () {
      expect(of('snake_case_name 2*3*4 *.dart and *.md * a *'), isEmpty);
      expect(of('*a\nb*'), isEmpty);
      expect(of('`*a*`'), [(ChatMarkup.code, '`*a*`')]);
      expect(of('https://x.test/_a_'), isEmpty);
      // Runs that cross are text from the second on.
      expect(of('*a _b* c_'), [(ChatMarkup.bold, '*a _b*')]);
    });
  });

  test('chatMarkupToHtml escapes, styles, links and puts placeholders back',
      () {
    expect(chatMarkupToHtml('a <b> & *c*\nd'), 'a &lt;b&gt; &amp; <b>c</b><br>d');
    expect(chatMarkupToHtml('*see https://x.test/a*.'),
        '<b>see <a href="https://x.test/a">https://x.test/a</a></b>.');
    expect(chatMarkupToHtml('_0_', placeholders: {'0': '<at>'}),
        '<i><at></i>');
    expect(hasChatMarkup('plain text'), isFalse);
    expect(hasChatMarkup('a https://x.test'), isTrue);
  });

  group('toggleChatMarkup', () {
    String toggle(TextEditingValue v, ChatMarkup k) =>
        _shown(toggleChatMarkup(v, k));

    test('wraps the selection, trimmed of spaces, and selects inside', () {
      expect(toggle(_sel('say hello there', 3, 10), ChatMarkup.bold),
          'say *[hello]* there');
    });

    test('the same combo again unwraps, markers selected or not', () {
      expect(toggle(_sel('say *hello* there', 5, 10), ChatMarkup.bold),
          'say [hello] there');
      expect(toggle(_sel('say *hello* there', 4, 11), ChatMarkup.bold),
          'say [hello] there');
    });

    test('another combo nests', () {
      final bold = toggleChatMarkup(_sel('hello', 0, 5), ChatMarkup.bold);
      expect(toggle(bold, ChatMarkup.italic), '*_[hello]_*');
    });

    test('each line is wrapped on its own', () {
      expect(toggle(_sel('one\n\n two ', 0, 10), ChatMarkup.strike),
          '~[one~\n\n ~two]~ ');
      expect(
          toggle(_sel('~one~\n ~two~ ', 1, 11), ChatMarkup.strike),
          '[one\n two] ');
    });

    test('a caret gets a pair, and loses an empty one', () {
      expect(toggle(_sel('ab', 1), ChatMarkup.code), 'a`[]`b');
      expect(toggle(_sel('a``b', 2), ChatMarkup.code), 'a[]b');
    });

    test('only spaces selected changes nothing', () {
      expect(toggle(_sel('a   b', 1, 4), ChatMarkup.bold), 'a[   ]b');
    });
  });
}
