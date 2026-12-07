import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/data/datasources/local/mail_rule_store.dart';
import 'package:nightmail/data/datasources/remote/local_rule_mailbox.dart';
import 'package:nightmail/data/models/email_address_model.dart';
import 'package:nightmail/data/models/email_model.dart';
import 'package:nightmail/domain/entities/ai/ai_capability.dart';
import 'package:nightmail/domain/entities/ai/ai_decision.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/repositories/ai/ai_inference_repository.dart';
import 'package:nightmail/domain/repositories/ai/ai_settings_repository.dart';
import 'package:nightmail/domain/repositories/spam_filter_repository.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/infrastructure/spam/junk_screener.dart';

const _account = ImapAccount(
  id: 'imap-1',
  displayName: 'Me',
  emailAddress: 'me@example.com',
  host: 'imap.example.com',
  port: 993,
  useSsl: true,
  smtpHost: 'smtp.example.com',
  smtpPort: 587,
  smtpUseSsl: false,
);

EmailModel _msg(int uid, {String subject = 'Hello', String from = 'a@x.com'}) =>
    EmailModel(
      id: 'INBOX:$uid',
      subject: subject,
      from: EmailAddressModel(address: from),
      toRecipients: const [EmailAddressModel(address: 'me@example.com')],
      ccRecipients: const [],
      bodyPreview: '',
      body: '',
      bodyType: EmailBodyType.text,
      isRead: false,
      receivedDateTime: DateTime(2026, 12, 1),
      importance: EmailImportance.normal,
      hasAttachments: false,
    );

class _Mailbox extends Fake implements JunkScreenMailbox {
  int? uidValidity = 1;
  int uidNext = 101;
  List<EmailModel> inbox = [];
  final junked = <String>[];
  final peeked = <String>[];
  Object? junkError;

  @override
  Future<InboxArrivals> fetchInboxArrivals({
    required int? afterUid,
    required int limit,
    String? excludeKeyword,
  }) async =>
      InboxArrivals(
        uidValidity: uidValidity,
        uidNext: uidNext,
        keywordsAllowed: false,
        messages: afterUid == null
            ? const []
            : inbox
                .where((m) => int.parse(m.id.split(':').last) > afterUid)
                .take(limit)
                .toList(),
      );

  @override
  Future<EmailModel> peekEmail(String id) async {
    peeked.add(id);
    return inbox.firstWhere((m) => m.id == id);
  }

  @override
  Future<String?> reportJunk(String id) async {
    if (junkError != null) throw junkError!;
    junked.add(id);
    return null;
  }
}

class _Filter extends Fake implements SpamFilterRepository {
  /// P(spam) by subject.
  Map<String, double> p = {};
  Set<String> knownGood = {};
  int trainedSpam = 50;
  int trainedHam = 50;

  @override
  Future<SpamVerdict> verdictFor(String accountId, Email email) async =>
      SpamVerdict(
        probability: p[email.subject] ?? 0,
        trainedSpam: trainedSpam,
        trainedHam: trainedHam,
        knownAsHam: knownGood.contains(email.subject),
      );
}

class _Settings extends Fake implements AiSettingsRepository {
  _Settings(this.routing);
  final AiRouting? routing;

  @override
  Future<Either<Failure, AiRouting?>> getRouting(AiCapability c) async =>
      Right(c == AiCapability.triage ? routing : null);
}

class _Inference extends Fake implements AiInferenceRepository {
  Map<String, double> p = {};
  final asked = <String>[];
  bool fail = false;

  @override
  Future<Either<Failure, AiDecisionResponse>> decide(
    AiDecisionRequest request,
  ) async {
    final subject = (request.state as Map)['subject'] as String;
    asked.add(subject);
    if (fail) return const Left(ServerFailure(message: 'down'));
    return Right(AiDecisionResponse(
      model: 'jev-test',
      answers: {
        'spam': AiDecisionAnswer(
          type: AiDecisionQuestionType.noul,
          probability: p[subject] ?? 0,
        ),
      },
    ));
  }
}

void main() {
  late Directory dir;
  late MailRuleStore store;
  late _Mailbox mailbox;
  late _Filter filter;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('junk_screener_test');
    store = MailRuleStore(directory: () async => dir);
    mailbox = _Mailbox();
    filter = _Filter();
  });
  tearDown(() => dir.delete(recursive: true));

  JunkScreener screener({_Inference? inference, AiRouting? route}) =>
      JunkScreener(
        store: store,
        spamFilter: filter,
        aiSettings: inference == null ? null : _Settings(route),
        aiInference: inference,
      );

  Future<void> startAt(int uid) => store.saveJunkScreenProgress(
        _account.id,
        MailRuleProgress(uidValidity: 1, lastUid: uid),
      );

  test('first run starts after the newest message and moves nothing',
      () async {
    mailbox.inbox = [_msg(100, subject: 'spam')];
    filter.p = {'spam': 0.99};
    final r = await screener().run(_account, mailbox);
    expect(r.moved, 0);
    expect(mailbox.junked, isEmpty);
    expect((await store.loadJunkScreenProgress(_account.id))!.lastUid, 100);
  });

  test('moves at 0.9 and above, keeps below', () async {
    await startAt(100);
    mailbox
      ..inbox = [
        _msg(101, subject: 'sure'),
        _msg(102, subject: 'edge'),
        _msg(103, subject: 'unsure'),
      ]
      ..uidNext = 104;
    filter.p = {'sure': 0.97, 'edge': 0.9, 'unsure': 0.89};
    final r = await screener().run(_account, mailbox);
    expect(mailbox.junked, ['INBOX:101', 'INBOX:102']);
    expect(r.changedInbox, isTrue);
    expect((await store.loadJunkScreenProgress(_account.id))!.lastUid, 103);
  });

  test('reads bodies with a peek, so nothing is marked read', () async {
    await startAt(100);
    mailbox.inbox = [_msg(101)];
    await screener().run(_account, mailbox);
    expect(mailbox.peeked, ['INBOX:101']);
  });

  test('never moves mail known as good, or mail from the account itself',
      () async {
    await startAt(100);
    mailbox.inbox = [
      _msg(101, subject: 'rescued'),
      _msg(102, subject: 'mine', from: 'ME@example.com'),
    ];
    filter
      ..p = {'rescued': 0.99, 'mine': 0.99}
      ..knownGood = {'rescued'};
    await screener().run(_account, mailbox);
    expect(mailbox.junked, isEmpty);
  });

  test('an undertrained filter moves nothing on its own', () async {
    await startAt(100);
    mailbox.inbox = [_msg(101, subject: 'spam')];
    filter
      ..p = {'spam': 0.99}
      ..trainedSpam = 5;
    await screener().run(_account, mailbox);
    expect(mailbox.junked, isEmpty);
  });

  group('with Triage routed', () {
    const route = (providerId: 'jev', modelId: 'jev-latest');

    test('moves what the model is sure of when the filter is not', () async {
      await startAt(100);
      mailbox.inbox = [_msg(101, subject: 'phish'), _msg(102, subject: 'ok')];
      filter.p = {'phish': 0.4, 'ok': 0.1};
      final ai = _Inference()..p = {'phish': 0.95, 'ok': 0.2};
      await screener(inference: ai, route: route).run(_account, mailbox);
      expect(mailbox.junked, ['INBOX:101']);
    });

    test('is not asked about what the filter already moves, or known good',
        () async {
      await startAt(100);
      mailbox.inbox = [_msg(101, subject: 'sure'), _msg(102, subject: 'good')];
      filter
        ..p = {'sure': 0.99}
        ..knownGood = {'good'};
      final ai = _Inference()..p = {'good': 0.99};
      await screener(inference: ai, route: route).run(_account, mailbox);
      expect(ai.asked, isEmpty);
      expect(mailbox.junked, ['INBOX:101']);
    });

    test('a failing model leaves the rest of the run to the filter', () async {
      await startAt(100);
      mailbox.inbox = [_msg(101, subject: 'a'), _msg(102, subject: 'b')];
      filter.p = {'b': 0.95};
      final ai = _Inference()..fail = true;
      await screener(inference: ai, route: route).run(_account, mailbox);
      expect(ai.asked, ['a']);
      expect(mailbox.junked, ['INBOX:102']);
    });

    test('no route means no model calls', () async {
      await startAt(100);
      mailbox.inbox = [_msg(101, subject: 'a')];
      final ai = _Inference()..p = {'a': 0.99};
      await screener(inference: ai).run(_account, mailbox);
      expect(ai.asked, isEmpty);
      expect(mailbox.junked, isEmpty);
    });
  });

  test('a rebuilt Inbox restarts from now', () async {
    await startAt(100);
    mailbox
      ..uidValidity = 2
      ..inbox = [_msg(101, subject: 'spam')]
      ..uidNext = 102;
    filter.p = {'spam': 0.99};
    await screener().run(_account, mailbox);
    expect(mailbox.junked, isEmpty);
    final progress = await store.loadJunkScreenProgress(_account.id);
    expect(progress!.uidValidity, 2);
    expect(progress.lastUid, 101);
  });

  test('two failed moves in a row end the run', () async {
    await startAt(100);
    mailbox
      ..inbox = [
        _msg(101, subject: 's'),
        _msg(102, subject: 's'),
        _msg(103, subject: 's'),
      ]
      ..junkError = Exception('IMAP error');
    filter.p = {'s': 0.99};
    await expectLater(screener().run(_account, mailbox), throwsException);
    // The first failure was passed; the second was not.
    expect((await store.loadJunkScreenProgress(_account.id))!.lastUid, 101);
  });
}
