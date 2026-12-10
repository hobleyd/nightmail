/// Decodes HTML character references from [text].
///
/// Handles numeric decimal (&#39;), numeric hex (&#x27;), and the named
/// entities in [_named]: all of Latin-1 plus the typographic ones Word,
/// Outlook and browsers write (`&rsquo;`, `&ldquo;`, `&mdash;`, `&hellip;`,
/// `&bull;`, `&euro;`, `&trade;`…). Word's clipboard HTML writes every curly
/// quote as `&rsquo;`, so a table of only the five XML entities left
/// `it&rsquo;s` in a pasted chat message. An unknown name stays as written.
///
/// One pass, so `&amp;lt;` decodes to `&lt;`, never to `<`. `&nbsp;` becomes
/// a plain space, as it always has for the subjects and previews that use
/// this.
String decodeHtmlEntities(String text) {
  if (!text.contains('&')) return text;
  return text.replaceAllMapped(_reference, (m) {
    final name = m[1]!;
    if (name.startsWith('#')) {
      final hex = name.length > 1 && (name[1] == 'x' || name[1] == 'X');
      final code = int.tryParse(name.substring(hex ? 2 : 1), radix: hex ? 16 : 10);
      if (code == null || code <= 0 || code > 0x10FFFF) return m[0]!;
      return String.fromCharCode(code);
    }
    return _named[name] ?? m[0]!;
  });
}

final _reference = RegExp(r'&(#[0-9]+|#[xX][0-9a-fA-F]+|[A-Za-z][A-Za-z0-9]*);');

const _named = <String, String>{
  // The XML five.
  'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'",
  // Typographic punctuation and symbols.
  'nbsp': ' ',
  'lsquo': '‘', 'rsquo': '’', 'sbquo': '‚',
  'ldquo': '“', 'rdquo': '”', 'bdquo': '„',
  'lsaquo': '‹', 'rsaquo': '›',
  'ndash': '–', 'mdash': '—', 'hellip': '…',
  'bull': '•', 'prime': '′', 'Prime': '″',
  'dagger': '†', 'Dagger': '‡', 'permil': '‰',
  'oline': '‾', 'frasl': '⁄', 'euro': '€',
  'trade': '™', 'larr': '←', 'uarr': '↑', 'rarr': '→',
  'darr': '↓', 'harr': '↔', 'minus': '−',
  'le': '≤', 'ge': '≥', 'ne': '≠', 'asymp': '≈',
  'infin': '∞',
  'ensp': ' ', 'emsp': ' ', 'thinsp': ' ',
  'zwnj': '‌', 'zwj': '‍', 'lrm': '‎', 'rlm': '‏',
  'circ': 'ˆ', 'tilde': '˜', 'fnof': 'ƒ',
  'OElig': 'Œ', 'oelig': 'œ', 'Scaron': 'Š',
  'scaron': 'š', 'Yuml': 'Ÿ',
  // Latin-1 (U+00A1–U+00FF).
  'iexcl': '¡', 'cent': '¢', 'pound': '£', 'curren': '¤', 'yen': '¥',
  'brvbar': '¦', 'sect': '§', 'uml': '¨', 'copy': '©', 'ordf': 'ª',
  'laquo': '«', 'not': '¬', 'shy': '­', 'reg': '®', 'macr': '¯',
  'deg': '°', 'plusmn': '±', 'sup2': '²', 'sup3': '³', 'acute': '´',
  'micro': 'µ', 'para': '¶', 'middot': '·', 'cedil': '¸', 'sup1': '¹',
  'ordm': 'º', 'raquo': '»', 'frac14': '¼', 'frac12': '½', 'frac34': '¾',
  'iquest': '¿', 'Agrave': 'À', 'Aacute': 'Á', 'Acirc': 'Â', 'Atilde': 'Ã',
  'Auml': 'Ä', 'Aring': 'Å', 'AElig': 'Æ', 'Ccedil': 'Ç', 'Egrave': 'È',
  'Eacute': 'É', 'Ecirc': 'Ê', 'Euml': 'Ë', 'Igrave': 'Ì', 'Iacute': 'Í',
  'Icirc': 'Î', 'Iuml': 'Ï', 'ETH': 'Ð', 'Ntilde': 'Ñ', 'Ograve': 'Ò',
  'Oacute': 'Ó', 'Ocirc': 'Ô', 'Otilde': 'Õ', 'Ouml': 'Ö', 'times': '×',
  'Oslash': 'Ø', 'Ugrave': 'Ù', 'Uacute': 'Ú', 'Ucirc': 'Û', 'Uuml': 'Ü',
  'Yacute': 'Ý', 'THORN': 'Þ', 'szlig': 'ß', 'agrave': 'à', 'aacute': 'á',
  'acirc': 'â', 'atilde': 'ã', 'auml': 'ä', 'aring': 'å', 'aelig': 'æ',
  'ccedil': 'ç', 'egrave': 'è', 'eacute': 'é', 'ecirc': 'ê', 'euml': 'ë',
  'igrave': 'ì', 'iacute': 'í', 'icirc': 'î', 'iuml': 'ï', 'eth': 'ð',
  'ntilde': 'ñ', 'ograve': 'ò', 'oacute': 'ó', 'ocirc': 'ô', 'otilde': 'õ',
  'ouml': 'ö', 'divide': '÷', 'oslash': 'ø', 'ugrave': 'ù', 'uacute': 'ú',
  'ucirc': 'û', 'uuml': 'ü', 'yacute': 'ý', 'thorn': 'þ', 'yuml': 'ÿ',
};
