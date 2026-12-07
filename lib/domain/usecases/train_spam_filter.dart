import '../entities/email.dart';
import '../repositories/spam_filter_repository.dart';

class TrainSpamFilter {
  const TrainSpamFilter(this._repository);
  final SpamFilterRepository _repository;

  Future<void> call(TrainSpamFilterParams params) {
    return switch (params.source) {
      SpamTrainingSource.reportedSpam =>
        _repository.trainSpam(params.accountId, params.emails),
      SpamTrainingSource.reportedHam =>
        _repository.trainHam(params.accountId, params.emails),
      SpamTrainingSource.listing =>
        _repository.learnFromListing(params.accountId, params.emails),
    };
  }
}

/// Where a training signal came from.
enum SpamTrainingSource {
  /// The user reported the messages as junk or phishing.
  reportedSpam,

  /// The user marked the messages Not Junk.
  reportedHam,

  /// The messages were listed in a folder; each is learnt by the folder it
  /// is in (`SpamFilterRepository.learnFromListing`).
  listing,
}

class TrainSpamFilterParams {
  TrainSpamFilterParams({
    required this.accountId,
    required this.emails,
    required bool isSpam,
  }) : source =
            isSpam ? SpamTrainingSource.reportedSpam : SpamTrainingSource.reportedHam;

  const TrainSpamFilterParams.fromListing({
    required this.accountId,
    required this.emails,
  }) : source = SpamTrainingSource.listing;

  final String accountId;
  final List<Email> emails;
  final SpamTrainingSource source;
}
