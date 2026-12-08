import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/email_address.dart';
import 'package:nightmail/domain/repositories/chat_repository.dart';
import 'package:nightmail/domain/usecases/search_contacts.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/injection_container.dart';
import 'package:nightmail/presentation/widgets/chat/share_email_to_chat_dialog.dart';

/// The reading pane's "Share to chat": the newest message only, editable,
/// to people on the email a chat can reach.
void main() {
  const account = MicrosoftAccount(
    id: 'acc',
    displayName: 'Me',
    emailAddress: 'me@contoso.com',
    tenantId: 'common',
  );
  const teams =
      ChatSource(id: 'acc', kind: ChatSourceKind.teams, label: 'Teams');
  final email = Email(
    id: 'e1',
    subject: 'Re: Plan',
    from: const EmailAddress(address: 'Ann@contoso.com', name: 'Ann Lee'),
    toRecipients: const [
      EmailAddress(address: 'me@contoso.com', name: 'Me'),
      EmailAddress(address: 'out@elsewhere.test', name: 'Outsider'),
    ],
    ccRecipients: const [],
    bodyPreview: '',
    body: '<div>Ship it Friday.</div>'
        '<div class="gmail_quote">On Mon, Bob wrote:<blockquote>'
        'Old history</blockquote></div>',
    bodyType: EmailBodyType.html,
    isRead: true,
    receivedDateTime: DateTime(2026, 12, 8),
    importance: EmailImportance.normal,
  );

  late _Repo repo;
  setUp(() {
    repo = _Repo();
    sl.registerSingleton<ChatRepository>(repo);
    sl.registerSingleton<SearchContacts>(_NoContacts());
  });
  tearDown(() => sl.reset());

  Future<List<String>? Function()> open(WidgetTester tester) async {
    List<String>? result;
    var closed = false;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              result = await showShareEmailToChatDialog(context,
                  email: email, account: account, sources: const [teams]);
              closed = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return () => closed ? result : null;
  }

  testWidgets('sends the edited newest message to a person on the email',
      (tester) async {
    final result = await open(tester);

    final message = find.widgetWithText(TextField, 'Message');
    expect(tester.widget<TextField>(message).controller!.text,
        'Ship it Friday.');

    // Ann is a colleague; the outsider has no chat and is not offered.
    expect(find.text('Ann Lee'), findsOneWidget);
    expect(find.text('Outsider'), findsNothing);

    await tester.enterText(message, 'Ship it Friday. FYI');
    await tester.tap(find.text('Ann Lee'));
    await tester.pumpAndSettle();
    // Picked: a chip, no longer a row to pick again.
    expect(find.widgetWithText(InputChip, 'Ann Lee'), findsOneWidget);

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(repo.started, [('ann@contoso.com', 'Ann Lee', 'Ship it Friday. FYI')]);
    expect(result(), ['Ann Lee']);
  });
}

class _Repo implements ChatRepository {
  final started = <(String, String, String)>[];

  @override
  Future<ChatAccess> access(String accountId) async => ChatAccess.full;

  @override
  Future<List<ChatConversation>> cachedConversations(String accountId) async =>
      const [];

  @override
  Future<Either<Failure, List<ChatConversation>>> conversations(
    String accountId, {
    bool refresh = false,
  }) async =>
      const Right([]);

  @override
  Future<Set<String>> reachable(
    String accountId,
    List<({String email, String name})> people,
  ) async =>
      {for (final p in people) if (p.email.endsWith('@contoso.com')) p.email};

  @override
  Future<Either<Failure, ChatConversation?>> findOneOnOne(
    String accountId,
    String email, {
    String name = '',
  }) async =>
      const Right(null);

  @override
  Future<Either<Failure, (ChatConversation, ChatMessage)>> startOneOnOne(
    String accountId,
    String email,
    String displayName,
    String text,
  ) async {
    started.add((email, displayName, text));
    return Right((
      ChatConversation(id: 'n', kind: ChatKind.oneOnOne, title: displayName),
      ChatMessage(
          id: 'm', createdAt: DateTime(2026), senderName: 'Me', bodyHtml: text),
    ));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoContacts implements SearchContacts {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
