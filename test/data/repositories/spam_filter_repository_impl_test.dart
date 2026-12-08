import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/data/repositories/spam_filter_repository_impl.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/email_address.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

const _addr = EmailAddress(address: 'a@b.com', name: 'A');

Email _email(String id, {required String subject, required String body}) =>
    Email(
      id: id,
      subject: subject,
      from: _addr,
      toRecipients: const [],
      ccRecipients: const [],
      bodyPreview: body,
      body: body,
      bodyType: EmailBodyType.text,
      isRead: true,
      receivedDateTime: DateTime(2026),
      importance: EmailImportance.normal,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accountId = 'acct-shared';
  final spamEmails = [
    for (var i = 0; i < 8; i++)
      _email('spam-$i',
          subject: 'Win a free prize now',
          body: 'act now limited offer click here to claim'),
  ];
  final hamEmails = [
    for (var i = 0; i < 8; i++)
      _email('ham-$i',
          subject: 'Project meeting notes',
          body: 'agenda for tomorrow discussion points budget'),
  ];

  test(
      'exportState/importState round-trips training so a second device '
      'converges on the same classifier without training locally', () async {
    final dirA = await Directory.systemTemp.createTemp('spam_filter_test_a');
    final dirB = await Directory.systemTemp.createTemp('spam_filter_test_b');
    addTearDown(() async {
      await dirA.delete(recursive: true);
      await dirB.delete(recursive: true);
    });

    // Device A trains locally (mirrors _onJunkReported / _classifyAndTrainIfImap).
    PathProviderPlatform.instance = _FakePathProviderPlatform(dirA.path);
    final deviceA = SpamFilterRepositoryImpl();
    await deviceA.trainSpam(accountId, spamEmails);
    await deviceA.trainHam(accountId, hamEmails);
    final exported = await deviceA.exportState(accountId);

    // Device B has never trained this account locally — before import, it
    // has no training data and classifies nothing as spam.
    PathProviderPlatform.instance = _FakePathProviderPlatform(dirB.path);
    final deviceB = SpamFilterRepositoryImpl();
    final beforeImport = await deviceB.classifyEmails(accountId, spamEmails);
    expect(beforeImport, isEmpty);

    // After importing device A's exported state (simulating a SPAMDB pull),
    // device B classifies new spam-shaped mail the same way device A would.
    await deviceB.importState(accountId, exported);
    final newSpam = _email('spam-new',
        subject: 'Win a free prize now',
        body: 'act now limited offer click here to claim');
    final afterImport = await deviceB.classifyEmails(accountId, [newSpam]);
    expect(afterImport, contains(newSpam.id));
  });

  test('importState overwrites local training (last-write-wins)', () async {
    final dir = await Directory.systemTemp.createTemp('spam_filter_test_c');
    addTearDown(() => dir.delete(recursive: true));
    PathProviderPlatform.instance = _FakePathProviderPlatform(dir.path);

    final repo = SpamFilterRepositoryImpl();
    await repo.trainSpam(accountId, spamEmails);
    expect((await repo.exportState(accountId))['totalSpam'], greaterThan(0));

    // A remote import (e.g. another client pushed an empty/reset DB) must
    // replace local state wholesale, not merge with it.
    await repo.importState(accountId, const {
      'spamWords': <String, dynamic>{},
      'hamWords': <String, dynamic>{},
      'totalSpam': 0,
      'totalHam': 0,
      'trainedIds': <String>[],
    });

    final exported = await repo.exportState(accountId);
    expect(exported['totalSpam'], 0);
  });

  group('a message keeps its verdict across a move', () {
    late SpamFilterRepositoryImpl repo;
    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('spam_filter_move');
      addTearDown(() => dir.delete(recursive: true));
      PathProviderPlatform.instance = _FakePathProviderPlatform(dir.path);
      repo = SpamFilterRepositoryImpl();
    });

    Email copyIn(Email e, String mailbox, int uid) => Email(
          id: '$mailbox:$uid',
          subject: e.subject,
          from: e.from,
          toRecipients: e.toRecipients,
          ccRecipients: e.ccRecipients,
          bodyPreview: e.bodyPreview,
          body: e.body,
          bodyType: e.bodyType,
          isRead: e.isRead,
          receivedDateTime: e.receivedDateTime,
          importance: e.importance,
          parentFolderId: mailbox,
        );

    test('reported from the Inbox, then listed in Junk: still spam, not ham',
        () async {
      final inInbox = copyIn(
          _email('x', subject: 'Cheap meds', body: 'pills discount now'),
          'INBOX',
          10);
      // Listed in the Inbox first (passive ham), then reported.
      await repo.learnFromListing(accountId, [inInbox]);
      await repo.trainSpam(accountId, [inInbox]);
      // The Junk listing sees it under a new id.
      await repo.learnFromListing(
          accountId, [copyIn(inInbox, 'INBOX.spam', 3)]);
      final state = await repo.exportState(accountId);
      expect(state['totalSpam'], 1);
      expect(state['totalHam'], 0);
    });

    test('Not junk sticks: the rescued copy in the Inbox is known good',
        () async {
      final inJunk = copyIn(
          _email('y', subject: 'Club newsletter', body: 'this month events'),
          'Junk',
          4);
      await repo.learnFromListing(accountId, [inJunk]);
      await repo.trainHam(accountId, [inJunk]);
      final verdict =
          await repo.verdictFor(accountId, copyIn(inJunk, 'INBOX', 99));
      expect(verdict.knownAsHam, isTrue);
      expect((await repo.exportState(accountId))['totalSpam'], 0);
    });

    test('mail already in Junk is never flagged', () async {
      final spammy = [
        for (var i = 0; i < 8; i++)
          copyIn(
              _email('s$i', subject: 'Win a free prize now', body: 'claim offer'),
              'INBOX.spam',
              i),
      ];
      await repo.learnFromListing(accountId, spammy);
      await repo.trainHam(accountId, hamEmails);
      expect(await repo.classifyEmails(accountId, spammy), isEmpty);
      final inInbox = copyIn(spammy.first, 'INBOX', 500);
      expect(await repo.classifyEmails(accountId, [inInbox]),
          contains('INBOX:500'));
    });

    test('Trash teaches nothing', () async {
      await repo.learnFromListing(accountId, [
        copyIn(_email('z', subject: 'Old', body: 'whatever'), 'INBOX.Trash', 1),
      ]);
      final state = await repo.exportState(accountId);
      expect(state['totalSpam'], 0);
      expect(state['totalHam'], 0);
    });

    test('legacy ham trained under a Junk id is repaired by the next listing',
        () async {
      final junk = copyIn(
          _email('w', subject: 'Prize winner', body: 'claim reward today'),
          'INBOX.spam',
          8);
      await repo.importState(accountId, {
        'spamWords': <String, int>{},
        'hamWords': {'prize': 1, 'winner': 1, 'claim': 1, 'reward': 1, 'today': 1},
        'totalSpam': 0,
        'totalHam': 1,
        'trainedIds': ['INBOX.spam:8'],
      });
      await repo.learnFromListing(accountId, [junk]);
      final state = await repo.exportState(accountId);
      expect(state['totalHam'], 0);
      expect(state['totalSpam'], 1);
    });
  });
}
