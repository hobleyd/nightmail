import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/core/utils/html_list_paste.dart';

void main() {
  group('listPasteText', () {
    test('Chrome copy from inside a list: bare <li><p>, one line each', () {
      // What Chrome put on the clipboard for the reported paste: the
      // plain-text version had a blank line under every item.
      const html = '<html><head><meta http-equiv="content-type" '
          'content="text/html; charset=utf-8"></head><body>'
          '<li><p>Frequency of deployments</p></li>'
          '<li><p>The amount of time between acceptance and deployment</p></li>'
          '<li><p>How frequently deployments fail</p></li>'
          '<li><p>How long it takes to restore service—or recover from a '
          'failure</p></li></body></html>';
      expect(
        listPasteText(html),
        '• Frequency of deployments\n'
        '• The amount of time between acceptance and deployment\n'
        '• How frequently deployments fail\n'
        '• How long it takes to restore service—or recover from a failure',
      );
    });

    test('an <ol> is numbered, from its start', () {
      expect(
        listPasteText('<ol start="3"><li>a</li><li><p>b</p></li></ol>'),
        '3. a\n4. b',
      );
    });

    test('a <ul> is bulleted and whitespace between tags is dropped', () {
      expect(
        listPasteText('<ul>\n  <li>one &amp; two</li>\n  <li>three</li>\n</ul>'),
        '• one & two\n• three',
      );
    });

    test('a nested list is indented under its item', () {
      expect(
        listPasteText('<ol><li>a<ul><li>x</li><li>y</li></ul></li>'
            '<li>b</li></ol>'),
        '1. a\n  • x\n  • y\n2. b',
      );
    });

    test('text around a list is kept, a blank line either side', () {
      expect(
        listPasteText('<p>Metrics:</p><ol><li>one</li><li>two</li></ol>'
            '<p>That is all.</p>'),
        'Metrics:\n\n1. one\n2. two\n\nThat is all.',
      );
    });

    test('a second paragraph in an item is a line of its own', () {
      expect(
        listPasteText('<ol><li><p>first</p><p>more</p></li><li>next</li></ol>'),
        '1. first\n   more\n2. next',
      );
    });

    test('Google Docs nesting, the list beside its item: no blank lines', () {
      expect(
        listPasteText('<ol><li>a</li><ol><li>x</li></ol><li>b</li></ol>'),
        '1. a\n  1. x\n2. b',
      );
    });

    test('table cells beside a list stay apart', () {
      expect(
        listPasteText('<table><tr><td>Name</td><td>Value</td></tr></table>'
            '<ul><li>a</li></ul>'),
        'Name  Value\n\n• a',
      );
    });

    test('a <pre> beside a list keeps its line breaks', () {
      expect(
        listPasteText('<pre>x = 1\ny = 2</pre><ul><li>a</li></ul>'),
        'x = 1\ny = 2\n\n• a',
      );
    });

    test('no list: null, so the plain text pastes as usual', () {
      expect(listPasteText('<p>Hello</p><p>World</p>'), isNull);
      expect(listPasteText(''), isNull);
    });
  });
}
