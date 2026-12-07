import 'dart:collection';
import 'dart:math' as math;

const double _spamThreshold = 0.85;
const int _maxTrainedKeys = 10000;

/// Naive Bayes over a message's subject and preview, per IMAP account.
///
/// **Each message is remembered by a key that survives a move** (sender,
/// subject and IMAP INTERNALDATE — see `SpamFilterRepositoryImpl.keyFor`), and
/// by which side it was trained on. An IMAP id is `mailbox:uid`, so the old
/// id-keyed dedup saw a message reported as junk as a *new* message the moment
/// the Junk folder was listed, and trained it straight back as ham. Knowing
/// the side is also what lets a verdict be flipped: training the other side
/// first takes the earlier counts back out.
///
/// [_legacyIds] is the id set written before keys existed (`trainedIds`). It
/// is read, never added to, so mail trained under it is not counted again.
class BayesianSpamFilter {
  BayesianSpamFilter()
      : _spamWords = {},
        _hamWords = {},
        totalSpam = 0,
        totalHam = 0,
        _spamKeys = LinkedHashSet(),
        _hamKeys = LinkedHashSet(),
        _legacyIds = {};

  BayesianSpamFilter._({
    required this._spamWords,
    required this._hamWords,
    required this.totalSpam,
    required this.totalHam,
    required this._spamKeys,
    required this._hamKeys,
    required this._legacyIds,
  });

  final Map<String, int> _spamWords;
  final Map<String, int> _hamWords;
  int totalSpam;
  int totalHam;
  final LinkedHashSet<String> _spamKeys;
  final LinkedHashSet<String> _hamKeys;
  final Set<String> _legacyIds;

  /// True once at least one spam email has been trained.
  bool get hasTrainingData => totalSpam > 0;

  bool isTrainedHam(String key) => _hamKeys.contains(key);

  bool isTrainedSpam(String key) => _spamKeys.contains(key);

  bool isLegacyTrained(String id) => _legacyIds.contains(id);

  /// Trains [text] as spam. A message already trained as ham is taken out of
  /// the ham counts first — the user (or the Junk folder) has overruled it.
  /// A repeat of a spam already counted is a no-op.
  void trainSpam(String key, String text) {
    if (_spamKeys.contains(key)) return;
    if (_hamKeys.remove(key)) _untrain(_hamWords, text, ham: true);
    _remember(_spamKeys, key);
    totalSpam++;
    _train(_spamWords, text);
  }

  /// Trains [text] as ham. Without [overrule] — passive training from a
  /// folder listing — a message already trained on either side is left
  /// alone, so mail is not double-counted on repeated loads and a listing
  /// never undoes a junk report. With it (the user's Not Junk) a spam
  /// verdict is taken back out first.
  void trainHam(String key, String text, {bool overrule = false}) {
    if (_hamKeys.contains(key)) return;
    if (_spamKeys.contains(key)) {
      if (!overrule) return;
      _spamKeys.remove(key);
      _untrain(_spamWords, text, ham: false);
    }
    _remember(_hamKeys, key);
    totalHam++;
    _train(_hamWords, text);
  }

  /// Moves a message trained under its legacy id from ham to spam; a no-op
  /// for an id the legacy set does not hold. Callers use it where the legacy
  /// side can only have been ham: a Junk-folder id (under the old scheme a
  /// report trained the *source* id, so nothing reached the spam side with a
  /// Junk-folder id — every one was the listing training junk as ham), and a
  /// message being reported now (it was listed, as ham, before the report).
  void reclassifyLegacyHamAsSpam(String id, String key, String text) {
    if (!_legacyIds.remove(id)) return;
    _untrain(_hamWords, text, ham: true);
    trainSpam(key, text);
  }

  /// Returns the probability (0.0–1.0) that [text] is spam using Naive Bayes
  /// with Laplace smoothing and numerically stable log-sum.
  double classify(String text) {
    if (totalSpam == 0 || totalHam == 0) return 0.0;
    final words = tokenize(text).toSet();
    if (words.isEmpty) return 0.0;

    final vocabSize =
        (_spamWords.keys.toSet()..addAll(_hamWords.keys)).length;

    double logSpam = math.log(totalSpam / (totalSpam + totalHam));
    double logHam = math.log(totalHam / (totalSpam + totalHam));

    for (final word in words) {
      logSpam +=
          math.log((_spamWords[word] ?? 0) + 1) -
          math.log(totalSpam + vocabSize);
      logHam +=
          math.log((_hamWords[word] ?? 0) + 1) -
          math.log(totalHam + vocabSize);
    }

    // Numerically stable normalisation: shift by the larger log-prob.
    final maxLog = math.max(logSpam, logHam);
    final eSpam = math.exp(logSpam - maxLog);
    final eHam = math.exp(logHam - maxLog);
    return eSpam / (eSpam + eHam);
  }

  bool isSpam(String text) => classify(text) >= _spamThreshold;

  static List<String> tokenize(String text) {
    return text
        .toLowerCase()
        .split(RegExp(r'[^a-z0-9]+'))
        .where((w) => w.length >= 3 && !_stopWords.contains(w))
        .take(500)
        .toList();
  }

  Map<String, dynamic> toJson() => {
        'spamWords': _spamWords,
        'hamWords': _hamWords,
        'totalSpam': totalSpam,
        'totalHam': totalHam,
        'spamKeys': _spamKeys.toList(),
        'hamKeys': _hamKeys.toList(),
        'trainedIds': _legacyIds.toList(),
      };

  factory BayesianSpamFilter.fromJson(Map<String, dynamic> json) {
    Map<String, int> toWordMap(Object? raw) {
      final m = raw as Map? ?? {};
      return {for (final e in m.entries) e.key as String: (e.value as num).toInt()};
    }

    LinkedHashSet<String> toKeys(Object? raw) =>
        LinkedHashSet<String>.from(raw as List? ?? const []);

    return BayesianSpamFilter._(
      spamWords: toWordMap(json['spamWords']),
      hamWords: toWordMap(json['hamWords']),
      totalSpam: (json['totalSpam'] as num?)?.toInt() ?? 0,
      totalHam: (json['totalHam'] as num?)?.toInt() ?? 0,
      spamKeys: toKeys(json['spamKeys']),
      hamKeys: toKeys(json['hamKeys']),
      legacyIds: Set<String>.from(json['trainedIds'] as List? ?? []),
    );
  }

  static void _train(Map<String, int> words, String text) {
    for (final word in tokenize(text)) {
      words[word] = (words[word] ?? 0) + 1;
    }
  }

  /// The reverse of [_train], floored at zero: the text a message is untrained
  /// with may differ slightly from what it was trained with (a preview read
  /// from a different fetch), and a count must never go negative.
  void _untrain(Map<String, int> words, String text, {required bool ham}) {
    if (ham) {
      if (totalHam > 0) totalHam--;
    } else {
      if (totalSpam > 0) totalSpam--;
    }
    for (final word in tokenize(text)) {
      final n = (words[word] ?? 0) - 1;
      if (n > 0) {
        words[word] = n;
      } else {
        words.remove(word);
      }
    }
  }

  static void _remember(LinkedHashSet<String> keys, String key) {
    keys.add(key);
    if (keys.length > _maxTrainedKeys) keys.remove(keys.first);
  }
}

const _stopWords = {
  'the', 'and', 'for', 'are', 'but', 'not', 'you', 'all', 'can',
  'has', 'her', 'was', 'one', 'our', 'out', 'day', 'get', 'him',
  'his', 'how', 'its', 'let', 'new', 'now', 'old', 'see', 'she',
  'too', 'use', 'who', 'did', 'put', 'say', 'two', 'way', 'man',
  'com', 'www', 'http', 'https', 'this', 'that', 'with', 'from',
  'have', 'will', 'your', 'they', 'been', 'more', 'when', 'also',
  'into', 'than', 'then', 'over', 'just', 'like', 'some', 'what',
  'click', 'here', 'please',
};
