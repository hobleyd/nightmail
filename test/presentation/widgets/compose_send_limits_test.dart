import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/core/settings/app_settings.dart';
import 'package:nightmail/domain/entities/contact_suggestion.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/email_address.dart';
import 'package:nightmail/domain/entities/local_attachment.dart';
import 'package:nightmail/domain/repositories/contact_cache_repository.dart';
import 'package:nightmail/domain/repositories/directory_contacts_repository.dart';
import 'package:nightmail/domain/repositories/email_repository.dart';
import 'package:nightmail/domain/repositories/sender_repository.dart';
import 'package:nightmail/domain/repositories/system_contacts_repository.dart';
import 'package:nightmail/domain/usecases/delete_server_draft.dart';
import 'package:nightmail/domain/usecases/save_server_draft.dart';
import 'package:nightmail/domain/usecases/search_contacts.dart';
import 'package:nightmail/domain/usecases/send_email.dart';
import 'package:nightmail/injection_container.dart';
import 'package:nightmail/presentation/blocs/compose/compose_bloc.dart';
import 'package:nightmail/presentation/widgets/compose_dialog.dart';

/// Settings › General › Limits at Send: a limit that applies stops the send
/// and names itself; Go Back sends nothing, Send Anyway sends.

class _FakeEmailRepository extends Fake implements EmailRepository {
  int replies = 0;

  @override
  Future<Either<Failure, String>> createServerDraft({
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) async =>
      const Right('draft-1');

  @override
  Future<Either<Failure, String>> updateServerDraft({
    required String draftId,
    required List<String> toAddresses,
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    required String subject,
    required String body,
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
  }) async =>
      Right(draftId);

  @override
  Future<Either<Failure, Unit>> deleteServerDraft(
          {required String draftId}) async =>
      const Right(unit);

  @override
  Future<Either<Failure, Unit>> replyToEmail({
    required String messageId,
    required String comment,
    String? subject,
    bool replyAll = false,
    List<String> toAddresses = const [],
    List<String> ccAddresses = const [],
    List<String> bccAddresses = const [],
    EmailBodyType bodyType = EmailBodyType.text,
    List<LocalAttachment> newAttachments = const [],
    String? accountId,
  }) async {
    replies++;
    return const Right(unit);
  }
}

class _FakeAppSettings extends Fake implements AppSettings {
  _FakeAppSettings(this.limits);
  final List<String> limits;

  @override
  Future<List<String>> loadActionLimits() async => limits;
}

class _FakeSystemContacts extends Fake implements SystemContactsRepository {
  @override
  Future<void> warmUp() async {}

  @override
  Future<List<ContactSuggestion>> search(String query) async => const [];
}

class _FakeSenderRepository extends Fake implements SenderRepository {}

class _FakeContactCacheRepository extends Fake
    implements ContactCacheRepository {}

class _FakeDirectoryContacts extends Fake
    implements DirectoryContactsRepository {}

void main() {
  late _FakeEmailRepository repository;

  // DateTime.now() is not injectable here, so the blocking case uses two
  // limits that together cover every day of the week.
  const alwaysBlocked = ['No email on weekends', 'No email on weekdays'];

  void register(List<String> limits) {
    repository = _FakeEmailRepository();
    sl.registerSingleton<AppSettings>(_FakeAppSettings(limits));
    sl.registerSingleton<SystemContactsRepository>(_FakeSystemContacts());
    sl.registerSingleton<SearchContacts>(SearchContacts(
      senderRepository: _FakeSenderRepository(),
      contactCacheRepository: _FakeContactCacheRepository(),
      systemContactsRepository: _FakeSystemContacts(),
      directoryContactsRepository: _FakeDirectoryContacts(),
    ));
    sl.registerSingleton<SaveServerDraft>(SaveServerDraft(repository));
    sl.registerSingleton<DeleteServerDraft>(DeleteServerDraft(repository));
  }

  tearDown(() async {
    await sl.reset();
  });

  Future<void> pumpReply(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: BlocProvider(
        create: (_) => ComposeBloc(sendEmail: SendEmail(repository)),
        child: Scaffold(
          body: ComposeForm(
            mode: ComposeMode.reply,
            originalEmail: Email(
              id: 'orig',
              subject: 'Lunch',
              from: const EmailAddress(address: 'bob@example.com'),
              toRecipients: const [],
              ccRecipients: const [],
              bodyPreview: 'Lunch?',
              body: 'Lunch?',
              bodyType: EmailBodyType.text,
              isRead: true,
              receivedDateTime: DateTime.utc(2026, 11, 19, 9),
              importance: EmailImportance.normal,
            ),
            onClose: () {},
            fromAddress: 'me@example.com',
            scrollable: true,
            defaultComposeFormat: EmailBodyType.text,
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  Future<void> tapSend(WidgetTester tester) async {
    await tester.tap(find.text('Send').first);
    await tester.pumpAndSettle();
  }

  testWidgets('a limit that applies names itself; Go Back sends nothing',
      (tester) async {
    register(alwaysBlocked);
    await pumpReply(tester);
    await tapSend(tester);

    expect(find.text('Your Limit Says Not Now'), findsOneWidget);
    expect(find.textContaining('“No email on week'), findsOneWidget);
    await tester.tap(find.text('Go Back'));
    await tester.pumpAndSettle();
    expect(repository.replies, 0);
  });

  testWidgets('Send Anyway sends', (tester) async {
    register(alwaysBlocked);
    await pumpReply(tester);
    await tapSend(tester);
    await tester.tap(find.text('Send Anyway'));
    await tester.pumpAndSettle();
    expect(repository.replies, 1);
  });

  testWidgets('no limit that applies: no dialog, it sends', (tester) async {
    register(const ['No meetings on weekends', 'gibberish']);
    await pumpReply(tester);
    await tapSend(tester);
    expect(find.text('Your Limit Says Not Now'), findsNothing);
    expect(repository.replies, 1);
  });
}
