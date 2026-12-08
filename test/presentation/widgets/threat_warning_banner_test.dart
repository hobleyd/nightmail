import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/email_address.dart';
import 'package:nightmail/presentation/widgets/threat_warning_banner.dart';

Email _email(String? verdict) => Email(
      id: 'm1',
      subject: 'Account limited',
      from: const EmailAddress(address: 'security@paypa1.example'),
      toRecipients: const [],
      ccRecipients: const [],
      bodyPreview: '',
      body: '',
      bodyType: EmailBodyType.html,
      isRead: true,
      receivedDateTime: DateTime.utc(2026, 12, 8),
      importance: EmailImportance.normal,
      threatVerdict: verdict,
    );

Future<void> _pump(WidgetTester tester, String? verdict) => tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ThreatWarningBanner(email: _email(verdict)))),
    );

void main() {
  testWidgets('a phishing verdict warns against the links', (tester) async {
    await _pump(tester, 'phishing');

    expect(find.textContaining('likely phishing'), findsOneWidget);
    expect(find.textContaining('never enter a password'), findsOneWidget);
  });

  testWidgets('a malware verdict warns against the attachments', (tester) async {
    await _pump(tester, 'malware');

    expect(find.textContaining('likely carrying malware'), findsOneWidget);
  });

  testWidgets('no verdict draws nothing', (tester) async {
    await _pump(tester, null);

    expect(find.byType(Text), findsNothing);
  });

  test('only phishing and malware call for words', () {
    expect(ThreatWarningBanner.messageFor('bulk_spam'), isNull);
    expect(ThreatWarningBanner.messageFor(null), isNull);
    expect(ThreatWarningBanner.messageFor('phishing'), isNotNull);
  });
}
