import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/core/utils/html_entities.dart';
import 'package:nightmail/core/utils/html_list_paste.dart';

void main() {
  group('decodeHtmlEntities', () {
    test('Word typographic entities', () {
      expect(decodeHtmlEntities('it&rsquo;s &ldquo;fine&rdquo; &ndash; '
              'really&hellip; &mdash; &bull; &euro;5&trade;'),
          'it’s “fine” – really… — • '
          '€5™');
    });

    test('XML five, numeric, Latin-1 and nbsp', () {
      expect(decodeHtmlEntities('&lt;a&gt; &quot;x&quot; &apos;y&#39; '
              '&#x2019; caf&eacute;&nbsp;&copy;'),
          '<a> "x" \'y\' ’ café ©');
    });

    test('one pass: &amp;lt; stays &lt;', () {
      expect(decodeHtmlEntities('&amp;lt;b&amp;gt;'), '&lt;b&gt;');
    });

    test('unknown names and invalid code points stay as written', () {
      expect(decodeHtmlEntities('&bogus; &#0; &#x110000; & alone'),
          '&bogus; &#0; &#x110000; & alone');
    });
  });

  test('a Word list paste decodes curly quotes', () {
    expect(
      listPasteText('<ul><li><p class=MsoListParagraph>Jev to find duplicate '
          'PRs. it&rsquo;s just a local CLI tool</p></li></ul>'),
      '• Jev to find duplicate PRs. it’s just a local CLI tool',
    );
  });
}
