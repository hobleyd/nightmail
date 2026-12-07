import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/core/spam/bayesian_spam_filter.dart';

void main() {
  const spamText = 'win free prize claim offer';

  test('a passive ham listing never undoes a spam verdict', () {
    final f = BayesianSpamFilter()..trainSpam('k1', spamText);
    f.trainHam('k1', spamText);
    expect(f.totalSpam, 1);
    expect(f.totalHam, 0);
    expect(f.isTrainedSpam('k1'), isTrue);
  });

  test('Not junk overrules spam and takes its counts back out', () {
    final f = BayesianSpamFilter()..trainSpam('k1', spamText);
    f.trainHam('k1', spamText, overrule: true);
    expect(f.totalSpam, 0);
    expect(f.totalHam, 1);
    expect(f.isTrainedHam('k1'), isTrue);
    expect(f.toJson()['spamWords'], isEmpty);
  });

  test('reporting a message trained as ham moves it to spam', () {
    final f = BayesianSpamFilter()..trainHam('k1', spamText);
    f.trainSpam('k1', spamText);
    expect(f.totalHam, 0);
    expect(f.totalSpam, 1);
    expect(f.toJson()['hamWords'], isEmpty);
  });

  test('a repeated spam report is counted once', () {
    final f = BayesianSpamFilter()
      ..trainSpam('k1', spamText)
      ..trainSpam('k1', spamText);
    expect(f.totalSpam, 1);
  });

  test('legacy id-keyed ham is reclassified once and the id forgotten', () {
    final f = BayesianSpamFilter.fromJson({
      'spamWords': <String, int>{},
      'hamWords': {'win': 1, 'free': 1, 'prize': 1, 'claim': 1, 'offer': 1},
      'totalSpam': 0,
      'totalHam': 1,
      'trainedIds': ['INBOX.spam:7'],
    });
    expect(f.isLegacyTrained('INBOX.spam:7'), isTrue);
    f.reclassifyLegacyHamAsSpam('INBOX.spam:7', 'k7', spamText);
    expect(f.totalHam, 0);
    expect(f.totalSpam, 1);
    expect(f.isLegacyTrained('INBOX.spam:7'), isFalse);
    f.reclassifyLegacyHamAsSpam('INBOX.spam:7', 'k7', spamText);
    expect(f.totalSpam, 1);
  });

  test('keys survive a JSON round trip', () {
    final f = BayesianSpamFilter()
      ..trainSpam('s', spamText)
      ..trainHam('h', 'meeting agenda budget');
    final g = BayesianSpamFilter.fromJson(f.toJson());
    expect(g.isTrainedSpam('s'), isTrue);
    expect(g.isTrainedHam('h'), isTrue);
  });
}
