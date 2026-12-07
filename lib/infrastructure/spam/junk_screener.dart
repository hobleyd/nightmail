import 'package:flutter/foundation.dart';

import '../../core/error/exceptions.dart';
import '../../data/datasources/local/mail_rule_store.dart';
import '../../data/datasources/remote/local_rule_mailbox.dart';
import '../../domain/entities/ai/ai_capability.dart';
import '../../domain/entities/ai/ai_decision.dart';
import '../../domain/entities/email.dart';
import '../../domain/entities/email_address.dart';
import '../../domain/repositories/ai/ai_inference_repository.dart';
import '../../domain/repositories/ai/ai_settings_repository.dart';
import '../../domain/repositories/spam_filter_repository.dart';
import '../../domain/usecases/commitments/detect_commitments.dart';
import '../accounts/account.dart';

/// What one screening run did.
class JunkScreenResult {
  const JunkScreenResult({this.screened = 0, this.moved = 0});

  static const none = JunkScreenResult();

  /// New Inbox messages looked at.
  final int screened;

  /// Of those, moved to Junk.
  final int moved;

  bool get changedInbox => moved > 0;
}

/// Moves new IMAP Inbox mail to Junk when NightMail is confident it is spam.
///
/// IMAP has no server-side "report spam" a client can rely on, so the
/// account's own Bayesian filter (trained by Report junk / Not junk and by
/// what sits in the Junk folder) is the only judge most servers give us. It
/// used to only tint a row pink; this acts on it — but only above
/// [moveThreshold], which is stricter than the tint's 0.85.
///
/// Where Settings › AI routes **Triage** to a System One model, a message the
/// filter is not sure enough about is put to that model as well
/// ([spamQuestion]), and moved when *it* clears [moveThreshold]. Either one
/// being sure is enough; neither one is ever asked to overrule the other
/// upwards past a known-good message (below).
///
/// Runs in `MailPollerCubit` right after the IMAP rules, main window only and
/// inside the account's connection gate — the user's own rules get first
/// pick of new mail. What keeps it from doing damage:
///
/// - **Never from 0**, the same progress rules as `LocalMailRuleRunner`
///   (its own file): no progress, unreadable progress or a rebuilt Inbox
///   start after the newest message, and nothing already there is touched.
/// - **Mail the filter knows as good is never moved** — trained as ham by
///   Not junk (matched across the move by sender, subject and date) or by a
///   listing. Rescuing a message from Junk therefore sticks, instead of the
///   message arriving in the Inbox as "new" and being screened straight back.
/// - **Mail from the account itself is never moved.**
/// - **The filter only moves once it has learnt both sides**
///   ([minTrainedPerSide] spam and ham). Naive Bayes is wildly overconfident
///   on a handful of samples.
/// - **Bodies are read with `BODY.PEEK[]`**, so screening marks nothing read.
/// - Two failed moves in a row, or a lost connection, end the run; progress
///   only passes a message once it has been dealt with.
class JunkScreener {
  JunkScreener({
    required this._store,
    required this._spamFilter,
    this._aiSettings,
    this._aiInference,
    this._isMigrationTarget,
  });

  final MailRuleStore _store;
  final SpamFilterRepository _spamFilter;
  final AiSettingsRepository? _aiSettings;
  final AiInferenceRepository? _aiInference;

  /// Copies a migration lands in the Inbox are old mail, not arrivals, and a
  /// filter trained on another server's mail has no business moving them.
  final Future<bool> Function(String accountId)? _isMigrationTarget;

  /// P(spam) at or above which a message is moved, for either judge.
  static const double moveThreshold = 0.9;

  /// Spam and ham each the filter must have been trained on before its
  /// verdict moves anything.
  static const int minTrainedPerSide = 20;

  /// Messages per cycle, as for the rules.
  static const int batchLimit = 50;

  /// Triage questions per cycle — each is a request, possibly to a metered
  /// API. The rest of the batch is judged by the filter alone.
  static const int maxTriagePerRun = 20;

  static const AiDecisionQuestion spamQuestion = AiDecisionQuestion.noul(
    instructions: 'Is the email in `body` spam or junk: unsolicited mail the '
        'recipient did not ask for, such as a scam, phishing, an unwanted '
        'promotion, or bulk mail from a sender they have no relationship '
        'with?',
    trueDescription: 'spam or junk the recipient would not want to see',
    falseDescription: 'a message the recipient wants, including newsletters, '
        'receipts and notifications they signed up for',
  );

  Future<JunkScreenResult> run(
    ImapAccount account,
    JunkScreenMailbox mailbox,
  ) async {
    if (await _isMigrationTarget?.call(account.id) ?? false) {
      return JunkScreenResult.none;
    }

    final progress = await _store.loadJunkScreenProgress(account.id);
    if (progress == null) {
      await _startFromNow(
        account,
        await mailbox.fetchInboxArrivals(afterUid: null, limit: 0),
        'first run',
      );
      return JunkScreenResult.none;
    }

    final arrivals = await mailbox.fetchInboxArrivals(
      afterUid: progress.lastUid,
      limit: batchLimit,
    );
    if (arrivals.uidValidity != progress.uidValidity) {
      await _startFromNow(account, arrivals, 'Inbox UIDVALIDITY changed');
      return JunkScreenResult.none;
    }

    final own = {
      account.emailAddress.toLowerCase(),
      ...?account.aliases?.map((a) => a.toLowerCase()),
    };
    final triage = await _triageRoute();
    var triageCalls = 0;
    var triageFailed = false;
    var screened = 0;
    var moved = 0;
    var failedMoves = 0;

    for (final message in arrivals.messages) {
      final uid = _uidOf(message.id);
      if (!own.contains(message.from.address.toLowerCase())) {
        screened++;
        final email = await _peek(account, mailbox, message);
        final verdict = await _spamFilter.verdictFor(account.id, email);
        final filterReady = verdict.trainedSpam >= minTrainedPerSide &&
            verdict.trainedHam >= minTrainedPerSide;
        final bayesSure =
            filterReady && verdict.probability >= moveThreshold;

        double? triageP;
        if (!verdict.knownAsHam &&
            !bayesSure &&
            triage != null &&
            !triageFailed &&
            triageCalls < maxTriagePerRun) {
          triageCalls++;
          final result = await _aiInference!.decide(AiDecisionRequest(
            providerId: triage.providerId,
            modelId: triage.modelId,
            state: stateFor(email),
            questions: const {'spam': spamQuestion},
          ));
          result.fold(
            (f) {
              // The rest of this run goes on the filter alone.
              triageFailed = true;
              debugPrint('[JunkScreen] ${account.id}: triage failed: '
                  '${f.message}');
            },
            (r) => triageP = r.answers['spam']?.probability,
          );
        }

        final move = !verdict.knownAsHam &&
            (bayesSure || (triageP ?? 0) >= moveThreshold);
        debugPrint('[JunkScreen] ${account.id} ${message.id}: '
            'filter=${verdict.probability.toStringAsFixed(2)} '
            '(${verdict.trainedSpam}/${verdict.trainedHam}'
            '${filterReady ? '' : ', untrained'}) '
            'triage=${triageP?.toStringAsFixed(2) ?? '-'}'
            '${verdict.knownAsHam ? ' known-good' : ''} → '
            '${move ? 'Junk' : 'kept'}');

        if (move) {
          try {
            await mailbox.reportJunk(message.id);
            moved++;
            failedMoves = 0;
          } on NetworkException {
            rethrow;
          } catch (e) {
            debugPrint('[JunkScreen] ${account.id}: move of ${message.id} '
                'failed: $e');
            // Most dropped connections surface as a plain IMAP error; a
            // second failure in a row is taken as one.
            if (++failedMoves >= 2) rethrow;
          }
        }
      }
      await _store.saveJunkScreenProgress(
        account.id,
        MailRuleProgress(uidValidity: arrivals.uidValidity, lastUid: uid),
      );
    }

    // As for the rules: below UIDNEXT-as-selected, anything not offered has
    // already gone (moved by a rule, deleted), unless the batch was capped.
    final lastExisting = arrivals.lastExistingUid;
    final lastUid = arrivals.messages.isEmpty
        ? progress.lastUid
        : _uidOf(arrivals.messages.last.id);
    if (arrivals.messages.length < batchLimit &&
        lastExisting != null &&
        lastExisting > lastUid) {
      await _store.saveJunkScreenProgress(
        account.id,
        MailRuleProgress(
          uidValidity: arrivals.uidValidity,
          lastUid: lastExisting,
        ),
      );
    }

    if (moved > 0) {
      debugPrint('[JunkScreen] ${account.id}: moved $moved of $screened new '
          'message(s) to Junk');
    }
    return JunkScreenResult(screened: screened, moved: moved);
  }

  /// What the triage model is shown: the same structured state Commitments
  /// uses, newest reply only and capped.
  @visibleForTesting
  static Map<String, Object?> stateFor(Email email) => {
        'subject': email.subject,
        'from': _label(email.from),
        'to': email.toRecipients.map(_label).join(', '),
        'date': email.receivedDateTime.toIso8601String(),
        'body': DetectCommitments.bodyExcerpt(email),
      };

  static String _label(EmailAddress a) =>
      (a.name?.isNotEmpty ?? false) ? '${a.name} <${a.address}>' : a.address;

  Future<({String providerId, String modelId})?> _triageRoute() async {
    final settings = _aiSettings;
    if (settings == null || _aiInference == null) return null;
    final routing = (await settings.getRouting(AiCapability.triage))
        .getOrElse((_) => null);
    if (routing == null) return null;
    return (providerId: routing.providerId, modelId: routing.modelId);
  }

  /// The message with its text, without setting `\Seen`. The arrivals fetch
  /// carries no body, and the filter was trained on subject *and* preview.
  Future<Email> _peek(
    ImapAccount account,
    JunkScreenMailbox mailbox,
    Email message,
  ) async {
    try {
      return await mailbox.peekEmail(message.id);
    } on NetworkException {
      rethrow;
    } catch (e) {
      debugPrint('[JunkScreen] ${account.id}: could not read ${message.id}: '
          '$e');
      return message;
    }
  }

  Future<void> _startFromNow(
    ImapAccount account,
    InboxArrivals arrivals,
    String why,
  ) async {
    final last = arrivals.lastExistingUid;
    if (last == null) {
      debugPrint('[JunkScreen] ${account.id}: Inbox reported no UIDNEXT — '
          'not started');
      return;
    }
    debugPrint('[JunkScreen] ${account.id}: starting after UID $last ($why)');
    await _store.saveJunkScreenProgress(
      account.id,
      MailRuleProgress(uidValidity: arrivals.uidValidity, lastUid: last),
    );
  }

  static int _uidOf(String id) =>
      int.tryParse(id.substring(id.lastIndexOf(':') + 1)) ?? 0;
}
