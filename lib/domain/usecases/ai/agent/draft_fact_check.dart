/// Checks a compose-assistant proposal for facts nobody gave the model.
///
/// A rewrite that turns "$4,200 by Friday" into "$4,000 by Thursday" reads
/// just as fluently as the original, and `propose_draft` puts it straight
/// into the message. This is the guard: every **fact token** in the proposal
/// — a number, a weekday or month name, an email address, a link — must
/// appear somewhere the user supplied it (the draft, what they said in the
/// pane, the message being answered, the subject or the recipients).
///
/// The model is given no date, so a weekday or month it writes that none of
/// those sources contains is a guess, not a calculation; it is refused like
/// an invented amount. It catches invention, not permutation: two amounts
/// swapped between sentences pass, because both were given.
///
/// Numbers compare as digit runs, so a reformatted "4,200" → "4200" or
/// "17/12" → "17 Dec" (when December was mentioned) passes, and a number the
/// user typed as a word ("two weeks") grounds its digit ("2 weeks").
///
/// It also refuses a proposal carrying header lines (`To:`, `Bcc:` …) or
/// invisible bidi/control characters: neither belongs in a message body,
/// and both are how injected text would try to smuggle something past the
/// user.
///
/// Pure; idea from opendawn's `server/mail-suggestions.ts`.
class DraftFactCheck {
  const DraftFactCheck._();

  // "May" is left out: as the verb it is everywhere, and a guard that
  // refused "I may be late" would be switched off in a week.

  /// Facts the proposal states that no source gave, in order of first
  /// appearance, as the proposal wrote them.
  static List<String> introducedFacts(
    String proposal,
    Iterable<String> sources,
  ) {
    // A bare zero is formatting ("3:00"), not a fact.
    final allowed = <String>{'0'};
    for (final source in sources) {
      allowed.addAll(_tokens(source).map((t) => t.key));
      allowed.addAll(_numberWords(source));
      allowed.addAll(_clockAlternates(source));
    }
    final introduced = <String>[];
    final seen = <String>{};
    final tokens = _tokens(proposal).toList()
      ..sort((a, b) => a.at.compareTo(b.at));
    for (final token in tokens) {
      if (allowed.contains(token.key) || !seen.add(token.key)) continue;
      introduced.add(token.shown);
    }
    return introduced;
  }

  /// The first header-looking line (`Bcc: someone@…`), or null.
  static String? headerLine(String proposal) =>
      _header.firstMatch(proposal)?.group(0)?.trim();

  /// Whether the proposal carries bidi overrides, zero-width characters or
  /// control characters other than tab and newline.
  static bool hasHiddenCharacters(String proposal) => _hidden.hasMatch(proposal);

  static final _header = RegExp(
    r'^[ \t]*(?:to|cc|bcc|from|subject|reply-to)[ \t]*:.*$',
    caseSensitive: false,
    multiLine: true,
  );

  static final _hidden = RegExp(
    '[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F'
    '\u200B-\u200F\u202A-\u202E\u2060-\u2064\u2066-\u2069\uFEFF]',
  );

  static final _url = RegExp(r'(?:https?://|www\.)[^\s<>"]+',
      caseSensitive: false);
  static final _email = RegExp(r'[^\s<>@"(),;:]+@[^\s<>@"(),;:]+\.[^\s<>@"(),;:]+');
  static final _name = RegExp(
    r'\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|'
    r'january|february|march|april|june|july|august|september|'
    r'october|november|december)\b',
    caseSensitive: false,
  );
  // "4,200" is one number; any other separator splits ("17/12" → 17, 12).
  static final _digits = RegExp(r'\d{1,3}(?:,\d{3})+(?!\d)|\d+');
  static final _trailing = RegExp(r'[.!?;:,)\]>]+$');

  // "1." / "2)" opening a line number a list, they state nothing.
  static final _listMarker = RegExp(r'^([ \t]*)\d{1,2}[.)](?=[ \t])',
      multiLine: true);

  static Iterable<({String key, String shown, int at})> _tokens(
      String text) sync* {
    var rest = text.replaceAllMapped(
        _listMarker, (m) => ' ' * m.group(0)!.length);
    // Links and addresses first, blanked out so their digits and words are
    // not counted again on their own.
    for (final re in [_url, _email]) {
      final found = <({String key, String shown, int at})>[];
      // Blanked to the same length, so later offsets still line up.
      rest = rest.replaceAllMapped(re, (m) {
        final shown = m.group(0)!.replaceFirst(_trailing, '');
        found.add((key: shown.toLowerCase(), shown: shown, at: m.start));
        return ' ' * m.group(0)!.length;
      });
      yield* found;
    }
    for (final m in _name.allMatches(rest)) {
      yield (
        key: m.group(0)!.toLowerCase(),
        shown: m.group(0)!,
        at: m.start,
      );
    }
    for (final m in _digits.allMatches(rest)) {
      final shown = m.group(0)!;
      final key = shown.replaceAll(',', '').replaceFirst(RegExp(r'^0+(?=\d)'), '');
      yield (key: key, shown: shown, at: m.start);
    }
    // Abbreviated weekdays and months ("Fri", "Dec") ground and count as
    // their full names.
    for (final m in _abbreviation.allMatches(rest)) {
      final full = _abbreviations[m.group(1)!.toLowerCase()]!;
      yield (key: full, shown: m.group(0)!, at: m.start);
    }
  }

  static const _abbreviations = {
    'mon': 'monday', 'tue': 'tuesday', 'tues': 'tuesday',
    'wed': 'wednesday', 'thu': 'thursday', 'thur': 'thursday',
    'thurs': 'thursday', 'fri': 'friday', 'sat': 'saturday',
    'sun': 'sunday', 'jan': 'january', 'feb': 'february', 'mar': 'march',
    'apr': 'april', 'jun': 'june', 'jul': 'july', 'aug': 'august',
    'sep': 'september', 'sept': 'september', 'oct': 'october',
    'nov': 'november', 'dec': 'december',
  };

  // Case-sensitive capital so "sat on it" / "mar the" are not dates.
  static final _abbreviation = RegExp(
    r'\b((?:Mon|Tues?|Wed|Thu(?:rs?)?|Fri|Sat|Sun|Jan|Feb|Mar|Apr|Jun|Jul|'
    r'Aug|Sept?|Oct|Nov|Dec))\b\.?',
  );

  static const _words = {
    'zero': '0', 'one': '1', 'two': '2', 'three': '3', 'four': '4',
    'five': '5', 'six': '6', 'seven': '7', 'eight': '8', 'nine': '9',
    'ten': '10', 'eleven': '11', 'twelve': '12', 'thirteen': '13',
    'fourteen': '14', 'fifteen': '15', 'sixteen': '16', 'seventeen': '17',
    'eighteen': '18', 'nineteen': '19', 'twenty': '20', 'thirty': '30',
    'forty': '40', 'fifty': '50', 'sixty': '60', 'ninety': '90',
    'hundred': '100', 'thousand': '1000', 'first': '1', 'second': '2',
    'third': '3', 'fourth': '4', 'fifth': '5', 'half': '50',
    'quarter': '15', 'noon': '12', 'midday': '12', 'midnight': '12',
    'fortnight': '14', 'dozen': '12',
  };

  static final _word = RegExp(r'[a-z]+', caseSensitive: false);

  static final _twelveHour = RegExp(r'\b(\d{1,2})(?::\d{2})?\s*([ap])\.?m\b',
      caseSensitive: false);
  static final _twentyFourHour = RegExp(r'\b(\d{1,2}):\d{2}\b');

  /// "3pm" also grounds "15:00", and "15:00" grounds "3pm".
  static Iterable<String> _clockAlternates(String text) sync* {
    for (final m in _twelveHour.allMatches(text)) {
      final hour = int.parse(m.group(1)!);
      final pm = m.group(2)!.toLowerCase() == 'p';
      if (pm && hour < 12) yield '${hour + 12}';
      if (!pm && hour == 12) yield '0';
    }
    for (final m in _twentyFourHour.allMatches(text)) {
      final hour = int.parse(m.group(1)!);
      if (hour > 12 && hour < 24) yield '${hour - 12}';
      if (hour == 0) yield '12';
    }
  }

  static Iterable<String> _numberWords(String text) sync* {
    for (final m in _word.allMatches(text)) {
      final digit = _words[m.group(0)!.toLowerCase()];
      if (digit != null) yield digit;
    }
  }
}
