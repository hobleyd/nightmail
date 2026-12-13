import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/contact_suggestion.dart';
import 'package:nightmail/domain/entities/email.dart';
import 'package:nightmail/domain/entities/local_attachment.dart';
import 'package:nightmail/domain/repositories/contact_cache_repository.dart';
import 'package:nightmail/domain/repositories/directory_contacts_repository.dart';
import 'package:nightmail/domain/repositories/email_repository.dart';
import 'package:nightmail/domain/repositories/sender_repository.dart';
import 'package:nightmail/domain/repositories/system_contacts_repository.dart';
import 'package:nightmail/domain/usecases/delete_server_draft.dart';
import 'package:nightmail/domain/usecases/save_server_draft.dart';
import 'package:nightmail/domain/usecases/search_contacts.dart';
import 'package:nightmail/domain/entities/email_address.dart';
import 'package:nightmail/domain/usecases/send_email.dart';
import 'package:nightmail/infrastructure/accounts/account.dart';
import 'package:nightmail/injection_container.dart';
import 'package:nightmail/presentation/blocs/compose/compose_bloc.dart';
import 'package:nightmail/presentation/widgets/compose_dialog.dart';
import 'package:nightmail/presentation/widgets/recipient_input_field.dart';

// ---------------------------------------------------------------------------
// Fakes — the least the form needs to mount.
// ---------------------------------------------------------------------------

class _FakeEmailRepository extends Fake implements EmailRepository {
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

// ---------------------------------------------------------------------------

/// Tab walks the compose fields in a fixed order (To, Cc, Bcc when shown,
/// Subject, body) through hand-written handlers rather than default traversal.
/// Shift+Tab has to walk the same order backwards: the handlers used to match
/// Tab without looking at Shift, so Shift+Tab went *forward*.
void main() {
  setUp(() {
    final repository = _FakeEmailRepository();
    sl.registerSingleton<SystemContactsRepository>(_FakeSystemContacts());
    sl.registerSingleton<SearchContacts>(SearchContacts(
      senderRepository: _FakeSenderRepository(),
      contactCacheRepository: _FakeContactCacheRepository(),
      systemContactsRepository: _FakeSystemContacts(),
      directoryContactsRepository: _FakeDirectoryContacts(),
    ));
    sl.registerSingleton<SaveServerDraft>(SaveServerDraft(repository));
    sl.registerSingleton<DeleteServerDraft>(DeleteServerDraft(repository));
  });

  tearDown(() async {
    await sl.reset();
  });

  /// A plain-text compose form, so the body is a Flutter field, not a webview.
  Future<void> pumpForm(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: BlocProvider(
        create: (_) => ComposeBloc(sendEmail: SendEmail(_FakeEmailRepository())),
        child: Scaffold(
          body: ComposeForm(
            mode: ComposeMode.newEmail,
            onClose: () {},
            fromAddress: 'me@example.com',
            accountId: 'acct-1',
            accounts: const [],
            scrollable: true,
            defaultComposeFormat: EmailBodyType.text,
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  Finder recipientField(String label) => find.byWidgetPredicate(
      (w) => w is RecipientInputField && w.label == label);

  Finder subjectField() => find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == 'Subject');

  bool hasFocus(WidgetTester tester, Finder field) => tester
      .widget<EditableText>(
          find.descendant(of: field, matching: find.byType(EditableText)))
      .focusNode
      .hasFocus;

  /// Which of the header fields holds the keyboard focus.
  String? focused(WidgetTester tester) {
    for (final label in ['To', 'Cc', 'Bcc']) {
      if (recipientField(label).evaluate().isNotEmpty &&
          hasFocus(tester, recipientField(label))) {
        return label;
      }
    }
    if (hasFocus(tester, subjectField())) return 'Subject';
    return null;
  }

  Future<void> tab(WidgetTester tester, {bool shift = false}) async {
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
  }

  testWidgets('Shift+Tab walks back from Subject to To', (tester) async {
    await pumpForm(tester);
    expect(focused(tester), 'To');

    await tab(tester);
    expect(focused(tester), 'Cc');
    await tab(tester);
    expect(focused(tester), 'Subject');

    await tab(tester, shift: true);
    expect(focused(tester), 'Cc');
    await tab(tester, shift: true);
    expect(focused(tester), 'To');
  });

  testWidgets('with Bcc showing, Shift+Tab goes through it', (tester) async {
    await pumpForm(tester);
    await tester.tap(find.text('Cc'));
    await tester.pump();

    await tester.tap(subjectField());
    await tester.pump();
    expect(focused(tester), 'Subject');

    await tab(tester, shift: true);
    expect(focused(tester), 'Bcc');
    await tab(tester, shift: true);
    expect(focused(tester), 'Cc');
    await tab(tester, shift: true);
    expect(focused(tester), 'To');
  });

  testWidgets('Shift+Tab from To leaves the header rather than going forward',
      (tester) async {
    await pumpForm(tester);
    expect(focused(tester), 'To');
    await tab(tester, shift: true);
    expect(focused(tester), isNot(anyOf('Cc', 'Bcc', 'Subject')));
  });
}
