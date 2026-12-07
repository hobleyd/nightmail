import '../entities/email.dart';

abstract interface class SpamFilterRepository {
  /// The user reported [emails] as junk (or phishing). Overrules an earlier
  /// ham verdict on the same message.
  Future<void> trainSpam(String accountId, List<Email> emails);

  /// The user marked [emails] Not Junk. Overrules an earlier spam verdict.
  Future<void> trainHam(String accountId, List<Email> emails);

  /// Learns from a folder listing, each message by the folder it is in:
  /// mail in Junk is spam, mail in Trash teaches nothing (deleted is not the
  /// same as unwanted), and the rest is ham unless already trained either
  /// way — a listing never undoes a junk report.
  Future<void> learnFromListing(String accountId, List<Email> emails);

  /// Returns the IDs of [emails] that the filter classifies as spam.
  /// Returns an empty set if the filter has not yet been trained.
  Future<Set<String>> classifyEmails(String accountId, List<Email> emails);

  /// What the filter knows about [email] before it is moved on its verdict.
  Future<SpamVerdict> verdictFor(String accountId, Email email);

  /// Serializes the current filter state for [accountId], for syncing to
  /// another device (e.g. via the IMAP SPAMDB folder).
  Future<Map<String, dynamic>> exportState(String accountId);

  /// Replaces the local filter state for [accountId] with [remoteState],
  /// overwriting whatever was trained locally (last-write-wins).
  Future<void> importState(String accountId, Map<String, dynamic> remoteState);
}

/// The filter's reading of one message.
class SpamVerdict {
  const SpamVerdict({
    required this.probability,
    required this.trainedSpam,
    required this.trainedHam,
    required this.knownAsHam,
  });

  /// P(spam), 0 when the filter has nothing to go on.
  final double probability;

  /// Spam and ham messages the filter has been trained on so far.
  final int trainedSpam;
  final int trainedHam;

  /// This message (by sender, subject and date, so across a move) has been
  /// trained as ham — the user rescued it with Not Junk, or it sat in a
  /// folder they read. Never moved to Junk automatically.
  final bool knownAsHam;
}
