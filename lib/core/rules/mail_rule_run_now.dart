import '../../domain/entities/email.dart';
import '../../domain/entities/mail_rule.dart';
import 'mail_rule_matcher.dart';

/// What running a rule over a folder's messages comes to: which messages it
/// matched and what to do to them.
class MailRuleRunPlan {
  const MailRuleRunPlan({
    this.matchedIds = const [],
    this.moveToFolderId,
    this.delete = false,
    this.markReadIds = const [],
  });

  final List<String> matchedIds;

  /// Null when the rule does not move, or moves into the folder being run.
  final String? moveToFolderId;

  final bool delete;

  /// The matched messages that are still unread.
  final List<String> markReadIds;

  bool get isEmpty =>
      matchedIds.isEmpty ||
      (moveToFolderId == null && !delete && markReadIds.isEmpty);
}

/// Runs a rule over the mail already in a folder — the rule editor's "Run on
/// [folder] now" for a new rule, and the run button on a Settings > Rules row
/// for one already saved. No provider runs a rule on demand
/// (Graph has no such call, and Gmail's "apply to matching conversations" is
/// its own client doing a search and a relabel), so the app decides which
/// messages match and acts through the mail list. Graph and IMAP rules are
/// matched with the same [MailRuleMatcher] the IMAP rules use; a Gmail
/// filter's criteria are Gmail search text, so Gmail itself is asked which
/// messages they match (`FindMailRuleMatches`) and every operator it knows is
/// honoured. See `docs/claude/mail-rules.md`.
///
/// Only what can be decided and done faithfully is offered: a test the
/// matcher cannot evaluate answers false, which as an *exception* would make
/// the rule act on more mail than it says.
class MailRuleRunNow {
  const MailRuleRunNow._();

  /// The actions the mail list has a path for. Forwarding is left out on
  /// purpose: it would send old mail on to other people.
  static const actions = {
    MailRuleActionKind.moveToFolder,
    MailRuleActionKind.delete,
    MailRuleActionKind.markAsRead,
    MailRuleActionKind.stopProcessingRules,
  };

  /// What the matcher can test from a list row. The body is not on a list
  /// row, and reading every message in full is a quota cost on Gmail.
  static final conditions = {
    for (final k in MailRuleCapabilities.local.conditions)
      if (k != MailRuleConditionKind.bodyContains &&
          k != MailRuleConditionKind.bodyOrSubjectContains)
        k,
  };

  /// Why [rule] cannot be run over existing mail, or null when it can.
  /// [google] for a Gmail account, whose filters Gmail's own search matches,
  /// so any condition it can hold can be run.
  static String? unavailableReason(MailRule rule, {bool google = false}) {
    final noun = google ? 'filter' : 'rule';
    // What the entity does not model is not in [rule] at all — a lost
    // condition or exception would make the run act on more mail than the
    // rule does on the server.
    if (rule.hasUnsupportedParts) {
      return 'This $noun uses settings NightMail cannot show, so it runs on '
          'new mail only.';
    }
    final kinds = [...rule.conditions, ...rule.exceptions].map((c) => c.kind);
    final actionKinds = rule.actions.map((a) => a.kind);
    if (actionKinds.any(
      (k) =>
          k == MailRuleActionKind.forwardTo ||
          k == MailRuleActionKind.forwardAsAttachmentTo ||
          k == MailRuleActionKind.redirectTo,
    )) {
      return 'A $noun that forwards runs on new mail only — run now, it '
          'would send old mail on to other people.';
    }
    // The local matcher answers false for a rule with no conditions; Gmail's
    // search would answer everything. A Gmail filter with only "doesn't have"
    // is real, so only a rule with neither is refused.
    if (google && rule.conditions.isEmpty && rule.exceptions.isEmpty) {
      return 'This filter has nothing to match.';
    }
    if (!google) {
      if (kinds.any(
        (k) =>
            k == MailRuleConditionKind.bodyContains ||
            k == MailRuleConditionKind.bodyOrSubjectContains,
      )) {
        return 'A $noun that looks at the message text runs on new mail '
            'only.';
      }
      if (!kinds.every(conditions.contains)) {
        return 'This $noun tests something NightMail cannot check itself, '
            'so it runs on new mail only.';
      }
    }
    if (!actionKinds.every(actions.contains)) {
      return 'Only moving, deleting and marking read can be run on mail '
          'already received.';
    }
    if (!actionKinds.any((k) => k != MailRuleActionKind.stopProcessingRules)) {
      return 'This $noun does nothing to run.';
    }
    return null;
  }

  /// Which of [emails] [rule] matches and what to do to them. Only messages
  /// that are themselves in [folderId] are considered: the list also shows a
  /// thread's copies from other folders (Sent above all), and a rule run on
  /// this folder must not move those.
  ///
  /// For Gmail ([google]) the match is [providerMatches], the ids Gmail's
  /// search returned for the filter's criteria; it is required there, and
  /// [matcher] is not consulted.
  static MailRuleRunPlan plan(
    MailRule rule,
    Iterable<Email> emails, {
    required String folderId,
    required MailRuleMatcher matcher,
    bool google = false,
    Set<String>? providerMatches,
  }) {
    if (google && providerMatches == null) {
      throw ArgumentError('A Gmail filter is matched by Gmail search');
    }
    if (unavailableReason(rule, google: google) != null) {
      return const MailRuleRunPlan();
    }
    final enabled = rule.copyWith(enabled: true);
    final seen = <String>{};
    final matched = [
      for (final e in emails)
        if (e.isMovableFrom(folderId) &&
            seen.add(e.id) &&
            (providerMatches != null
                ? providerMatches.contains(e.id)
                : matcher.matches(enabled, e)))
          e,
    ];
    // The first move or delete the rule names wins, as when it runs on new
    // mail (LocalMailRuleRunner): both take the message out of the folder.
    MailRuleAction? removal;
    for (final a in rule.actions) {
      if (a.kind == MailRuleActionKind.moveToFolder ||
          a.kind == MailRuleActionKind.delete) {
        removal = a;
        break;
      }
    }
    final move =
        removal?.kind == MailRuleActionKind.moveToFolder &&
            removal!.folderId != folderId
        ? removal.folderId
        : null;
    final markRead = rule.actions.any(
      (a) => a.kind == MailRuleActionKind.markAsRead,
    );
    return MailRuleRunPlan(
      matchedIds: [for (final e in matched) e.id],
      moveToFolderId: move,
      delete: removal?.kind == MailRuleActionKind.delete,
      markReadIds: [
        if (markRead)
          for (final e in matched)
            if (!e.isRead) e.id,
      ],
    );
  }
}
