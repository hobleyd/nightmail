import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/spam/bayesian_spam_filter.dart';
import '../../domain/entities/email.dart';
import '../../domain/repositories/spam_filter_repository.dart';
import '../../core/platform/app_data_directory.dart';

class SpamFilterRepositoryImpl implements SpamFilterRepository {
  final _cache = <String, BayesianSpamFilter>{};

  @override
  Future<void> trainSpam(String accountId, List<Email> emails) async {
    final filter = await _load(accountId);
    for (final email in emails) {
      final text = _textFor(email);
      // Under the old id-keyed scheme a message listed before it was
      // reported had been counted as ham under this same id.
      filter.reclassifyLegacyHamAsSpam(email.id, keyFor(email), text);
      filter.trainSpam(keyFor(email), text);
    }
    await _save(accountId, filter);
  }

  @override
  Future<void> trainHam(String accountId, List<Email> emails) async {
    final filter = await _load(accountId);
    for (final email in emails) {
      filter.trainHam(keyFor(email), _textFor(email), overrule: true);
    }
    await _save(accountId, filter);
  }

  @override
  Future<void> learnFromListing(String accountId, List<Email> emails) async {
    final filter = await _load(accountId);
    for (final email in emails) {
      final key = keyFor(email);
      final text = _textFor(email);
      switch (folderKindOf(email)) {
        case ListingFolderKind.junk:
          // Mail trained as ham under its Junk-folder id before keys existed
          // is the bug this repairs: take those counts back out.
          if (filter.isLegacyTrained(email.id)) {
            filter.reclassifyLegacyHamAsSpam(email.id, key, text);
          } else {
            filter.trainSpam(key, text);
          }
        case ListingFolderKind.trash:
          break;
        case ListingFolderKind.other:
          if (filter.isLegacyTrained(email.id)) continue;
          filter.trainHam(key, text);
      }
    }
    await _save(accountId, filter);
  }

  @override
  Future<Set<String>> classifyEmails(
      String accountId, List<Email> emails) async {
    final filter = await _load(accountId);
    if (!filter.hasTrainingData) return const {};
    // Mail already in Junk is not flagged: everything there is junk, and the
    // row tint would only repeat the folder's name.
    return {
      for (final email in emails)
        if (folderKindOf(email) != ListingFolderKind.junk &&
            filter.isSpam(_textFor(email)))
          email.id,
    };
  }

  @override
  Future<SpamVerdict> verdictFor(String accountId, Email email) async {
    final filter = await _load(accountId);
    return SpamVerdict(
      probability: filter.classify(_textFor(email)),
      trainedSpam: filter.totalSpam,
      trainedHam: filter.totalHam,
      knownAsHam: filter.isTrainedHam(keyFor(email)),
    );
  }

  @override
  Future<Map<String, dynamic>> exportState(String accountId) async {
    final filter = await _load(accountId);
    return filter.toJson();
  }

  @override
  Future<void> importState(
      String accountId, Map<String, dynamic> remoteState) async {
    final filter = BayesianSpamFilter.fromJson(remoteState);
    _cache[accountId] = filter;
    await _save(accountId, filter);
  }

  /// A message's identity across folders. Its IMAP id (`mailbox:uid`) changes
  /// with every move; sender, subject and INTERNALDATE — which COPY/MOVE
  /// preserve (RFC 3501 §6.4.7) — do not.
  @visibleForTesting
  static String keyFor(Email email) => [
        email.from.address.trim().toLowerCase(),
        email.subject.trim(),
        email.receivedDateTime.toUtc().millisecondsSinceEpoch ~/ 1000,
      ].join('\u0000');

  /// Which kind of folder [email] was listed from, by the last segment of its
  /// IMAP mailbox path (`INBOX.spam`, `Junk`, `INBOX/Trash`). The same names
  /// `ImapDatasourceImpl` and `isJunkMailFolder` recognise.
  @visibleForTesting
  static ListingFolderKind folderKindOf(Email email) {
    final path = email.parentFolderId ??
        (email.id.contains(':')
            ? email.id.substring(0, email.id.lastIndexOf(':'))
            : '');
    final leaf = path.split(RegExp(r'[./]')).last.trim().toLowerCase();
    if (_junkNames.contains(leaf)) return ListingFolderKind.junk;
    if (_trashNames.contains(leaf)) return ListingFolderKind.trash;
    return ListingFolderKind.other;
  }

  static const _junkNames = {
    'junk',
    'junk e-mail',
    'junk email',
    'spam',
    'bulk mail',
  };

  static const _trashNames = {
    'trash',
    'deleted items',
    'deleted messages',
    'bin',
  };

  Future<BayesianSpamFilter> _load(String accountId) async {
    if (_cache.containsKey(accountId)) return _cache[accountId]!;
    final file = await _filterFile(accountId);
    if (!await file.exists()) {
      return _cache[accountId] = BayesianSpamFilter();
    }
    try {
      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return _cache[accountId] = BayesianSpamFilter.fromJson(json);
    } catch (e) {
      debugPrint('[NightMail] spam filter load error: $e');
      return _cache[accountId] = BayesianSpamFilter();
    }
  }

  Future<void> _save(String accountId, BayesianSpamFilter filter) async {
    try {
      final file = await _filterFile(accountId);
      await file.writeAsString(jsonEncode(filter.toJson()));
    } catch (e) {
      debugPrint('[NightMail] spam filter save error: $e');
    }
  }

  Future<File> _filterFile(String accountId) async {
    final dir = await appDataDirectory();
    final safe = accountId.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
    return File('${dir.path}/spam_filter_$safe.json');
  }

  static String _textFor(Email email) =>
      '${email.subject} ${email.bodyPreview}';
}

@visibleForTesting
enum ListingFolderKind { junk, trash, other }
