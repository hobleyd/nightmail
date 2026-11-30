import 'package:equatable/equatable.dart';
import 'package:fpdart/fpdart.dart';

import '../../../core/error/failures.dart';
import '../../../core/usecases/usecase.dart';
import '../../entities/mail_rule.dart';
import '../../repositories/mail_rules_repository.dart';

/// Which messages already in a folder a rule matches, judged by the provider
/// — see [MailRulesRepository.findMailRuleMatches].
class FindMailRuleMatches
    implements UseCase<Set<String>, FindMailRuleMatchesParams> {
  const FindMailRuleMatches(this._repository);

  final MailRulesRepository _repository;

  @override
  Future<Either<Failure, Set<String>>> call(FindMailRuleMatchesParams params) =>
      _repository.findMailRuleMatches(
        params.accountId,
        params.rule,
        folderId: params.folderId,
        since: params.since,
      );
}

class FindMailRuleMatchesParams extends Equatable {
  const FindMailRuleMatchesParams({
    required this.accountId,
    required this.rule,
    required this.folderId,
    required this.since,
  });

  final String accountId;
  final MailRule rule;
  final String folderId;
  final DateTime since;

  @override
  List<Object?> get props => [accountId, rule, folderId, since];
}
