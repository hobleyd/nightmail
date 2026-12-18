import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:html_view/html_view.dart';
import 'package:nightmail/domain/entities/contact_suggestion.dart';
import 'package:nightmail/domain/repositories/system_contacts_repository.dart';
import 'package:nightmail/injection_container.dart';
import 'package:nightmail/presentation/widgets/recipient_input_field.dart';

Widget _wrap({
  required List<String> recipients,
  required ValueChanged<List<String>> onChanged,
  GlobalKey<RecipientInputFieldState>? fieldKey,
  Widget? Function(String address)? chipBadgeBuilder,
  double leftInset = 0,
}) {
  return MaterialApp(
    home: Scaffold(
      body: Padding(
        padding: EdgeInsets.only(left: leftInset),
        child: RecipientInputField(
          key: fieldKey,
          label: 'To',
          recipients: recipients,
          onChanged: onChanged,
          chipBadgeBuilder: chipBadgeBuilder,
        ),
      ),
    ),
  );
}

/// The compose window's shape: chips that can be dragged between fields, which
/// is what puts a drag recognizer in the arena against the chip's own tap.
Widget _wrapDraggable({
  required List<String> recipients,
  required ValueChanged<List<String>> onChanged,
}) {
  return MaterialApp(
    home: Scaffold(
      body: RecipientInputField(
        label: 'To',
        recipients: recipients,
        onChanged: onChanged,
        fieldId: 'to',
        onDropAccepted: (_, _) {},
      ),
    ),
  );
}

/// Drives the dropdown through the no-account path, which reads the OS address
/// book directly instead of going through `SearchContacts` and its four
/// repositories.
class _FakeSystemContacts implements SystemContactsRepository {
  List<ContactSuggestion> results = const [];

  /// Filters [results] by name the way the real search does, so a test can
  /// hold a small directory and get per-query answers out of it.
  bool filterByQuery = false;

  @override
  Future<List<ContactSuggestion>> search(String query) async {
    if (!filterByQuery) return results;
    final q = query.toLowerCase();
    return [
      for (final s in results)
        if ((s.name ?? '').toLowerCase().contains(q)) s,
    ];
  }

  @override
  Future<void> warmUp() async {}

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<ContactsPermission> permission() async =>
      ContactsPermission.granted;

  @override
  Future<List<ContactSuggestion>> fetchAll() async => results;
}

/// Runs a test against the mouse-driven desktop field.
///
/// `flutter test` reports Android unless told otherwise, and on a touch
/// screen a chip is neither selected on press, draggable nor right-clicked —
/// so these would otherwise test the touch path, leaving the trackpad and
/// webview-focus behaviour they pin unguarded.
void _testOnDesktop(String description, WidgetTesterCallback callback) =>
    testWidgets(
      description,
      callback,
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

void main() {
  group('RecipientInputField.flush()', () {
    testWidgets('commits typed text and calls onChanged', (tester) async {
      final key = GlobalKey<RecipientInputFieldState>();
      List<String> result = [];

      await tester.pumpWidget(
        _wrap(
          fieldKey: key,
          recipients: const [],
          onChanged: (r) => result = r,
        ),
      );

      await tester.enterText(find.byType(TextField), 'user@example.com');

      key.currentState!.flush();

      expect(result, ['user@example.com']);
    });

    testWidgets('is a no-op when the text field is empty', (tester) async {
      final key = GlobalKey<RecipientInputFieldState>();
      var called = false;

      await tester.pumpWidget(
        _wrap(
          fieldKey: key,
          recipients: const [],
          onChanged: (_) => called = true,
        ),
      );

      key.currentState!.flush();

      expect(called, isFalse);
    });

    testWidgets('trims whitespace from the typed address', (tester) async {
      final key = GlobalKey<RecipientInputFieldState>();
      List<String> result = [];

      await tester.pumpWidget(
        _wrap(
          fieldKey: key,
          recipients: const [],
          onChanged: (r) => result = r,
        ),
      );

      await tester.enterText(find.byType(TextField), '  user@example.com  ');

      key.currentState!.flush();

      expect(result, ['user@example.com']);
    });

    testWidgets('strips trailing comma from typed address', (tester) async {
      final key = GlobalKey<RecipientInputFieldState>();
      List<String> result = [];

      await tester.pumpWidget(
        _wrap(
          fieldKey: key,
          recipients: const [],
          onChanged: (r) => result = r,
        ),
      );

      await tester.enterText(find.byType(TextField), 'user@example.com,');

      key.currentState!.flush();

      expect(result, ['user@example.com']);
    });

    testWidgets('appends to existing committed recipients', (tester) async {
      final key = GlobalKey<RecipientInputFieldState>();
      List<String> result = [];

      await tester.pumpWidget(
        _wrap(
          fieldKey: key,
          recipients: const ['alice@example.com'],
          onChanged: (r) => result = r,
        ),
      );

      await tester.enterText(find.byType(TextField), 'bob@example.com');

      key.currentState!.flush();

      expect(result, ['alice@example.com', 'bob@example.com']);
    });

    testWidgets('clears the text field after flushing', (tester) async {
      final key = GlobalKey<RecipientInputFieldState>();

      await tester.pumpWidget(
        _wrap(fieldKey: key, recipients: const [], onChanged: (_) {}),
      );

      await tester.enterText(find.byType(TextField), 'user@example.com');
      expect(find.text('user@example.com'), findsOneWidget);

      key.currentState!.flush();
      await tester.pump();

      expect(find.text('user@example.com'), findsNothing);
    });
  });

  group('RecipientInputField — focus-loss commit', () {
    testWidgets('commits typed text when field loses focus', (tester) async {
      List<String> result = [];
      final otherFocus = FocusNode();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                RecipientInputField(
                  label: 'To',
                  recipients: const [],
                  onChanged: (r) => result = r,
                ),
                Focus(focusNode: otherFocus, child: const SizedBox()),
              ],
            ),
          ),
        ),
      );

      await tester.enterText(find.byType(TextField), 'user@example.com');

      // Move focus away — triggers _onInputFocusChanged → _flushInput
      otherFocus.requestFocus();
      await tester.pump();

      expect(result, ['user@example.com']);
    });

    testWidgets('Enter key commits typed text', (tester) async {
      List<String> result = [];

      await tester.pumpWidget(
        _wrap(recipients: const [], onChanged: (r) => result = r),
      );

      await tester.enterText(find.byType(TextField), 'user@example.com');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();

      expect(result, ['user@example.com']);
    });

    testWidgets('typing a comma commits the preceding address', (tester) async {
      List<String> result = [];

      await tester.pumpWidget(
        _wrap(recipients: const [], onChanged: (r) => result = r),
      );

      // Simulate typing "user@example.com,"
      await tester.enterText(find.byType(TextField), 'user@example.com,');
      await tester.pump();

      expect(result, ['user@example.com']);
    });
  });

  group('RecipientInputField.chipBadgeBuilder', () {
    testWidgets('renders a badge only for the chips the builder marks', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          recipients: const ['alice@example.com', 'bob@example.com'],
          onChanged: (_) {},
          chipBadgeBuilder: (address) => address == 'alice@example.com'
              ? const Icon(Icons.check, size: 12)
              : null,
        ),
      );

      expect(find.byIcon(Icons.check), findsOneWidget);
      // The badge sits inside Alice's chip, alongside her label.
      expect(
        find.ancestor(
          of: find.byIcon(Icons.check),
          matching: find.ancestor(
            of: find.text('alice@example.com'),
            matching: find.byType(Container),
          ),
        ),
        findsWidgets,
      );
    });

    testWidgets('renders no badges when no builder is given', (tester) async {
      await tester.pumpWidget(
        _wrap(recipients: const ['alice@example.com'], onChanged: (_) {}),
      );

      expect(find.text('alice@example.com'), findsOneWidget);
      expect(find.byType(Icon), findsNothing);
    });
  });

  // The dropdown is an OverlayPortal, not a ModalRoute, so HtmlViewWidget's own
  // ModalRoute check never fires for it. Without the guard the native WebView2
  // hosting the compose body keeps painting over Flutter on Windows and the
  // list is invisible even though the search returned rows.
  group('RecipientInputField — HtmlViewOverlayGuard', () {
    late _FakeSystemContacts contacts;

    setUp(() {
      contacts = _FakeSystemContacts();
      sl.registerLazySingleton<SystemContactsRepository>(() => contacts);
    });

    tearDown(() async {
      await sl.reset();
      HtmlViewOverlayGuard.activeCount.value = 0;
    });

    testWidgets('is held while the dropdown is up and freed when it closes', (
      tester,
    ) async {
      contacts.results = const [
        ContactSuggestion(address: 'alice@example.com', name: 'Alice'),
      ];

      await tester.pumpWidget(_wrap(recipients: const [], onChanged: (_) {}));
      expect(HtmlViewOverlayGuard.activeCount.value, 0);

      await tester.enterText(find.byType(TextField), 'ali');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();

      expect(find.text('Alice'), findsOneWidget);
      expect(HtmlViewOverlayGuard.activeCount.value, 1);

      // Escape dismisses the list, which must hand the body editor back.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      expect(find.text('Alice'), findsNothing);
      expect(HtmlViewOverlayGuard.activeCount.value, 0);
    });

    testWidgets('is taken once across a run of keystrokes', (tester) async {
      contacts.results = const [
        ContactSuggestion(address: 'alice@example.com', name: 'Alice'),
      ];

      await tester.pumpWidget(_wrap(recipients: const [], onChanged: (_) {}));

      for (final text in ['a', 'al', 'ali']) {
        await tester.enterText(find.byType(TextField), text);
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
      }

      // Re-acquiring per keystroke would flicker the body editor.
      expect(HtmlViewOverlayGuard.activeCount.value, 1);
    });

    testWidgets('is freed when a search comes back empty', (tester) async {
      contacts.results = const [
        ContactSuggestion(address: 'alice@example.com', name: 'Alice'),
      ];

      await tester.pumpWidget(_wrap(recipients: const [], onChanged: (_) {}));

      await tester.enterText(find.byType(TextField), 'ali');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(HtmlViewOverlayGuard.activeCount.value, 1);

      contacts.results = const [];
      await tester.enterText(find.byType(TextField), 'aliz');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();

      expect(HtmlViewOverlayGuard.activeCount.value, 0);
    });

    testWidgets('is freed when the field is disposed with the list open', (
      tester,
    ) async {
      contacts.results = const [
        ContactSuggestion(address: 'alice@example.com', name: 'Alice'),
      ];

      await tester.pumpWidget(_wrap(recipients: const [], onChanged: (_) {}));
      await tester.enterText(find.byType(TextField), 'ali');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(HtmlViewOverlayGuard.activeCount.value, 1);

      // Closing the compose window tears the field down without dismissing the
      // dropdown first; leaking the guard would leave every WebView2 in the
      // process permanently hidden.
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));

      expect(HtmlViewOverlayGuard.activeCount.value, 0);
    });
  });

  // A guest or recipient added near the right of the window puts the caret
  // there, and the panel is anchored to the caret — so without the shift it
  // hung off the edge and was clipped. See core/utils/dropdown_placement.dart.
  group('RecipientInputField — suggestion keys', () {
    late _FakeSystemContacts contacts;

    setUp(() {
      contacts = _FakeSystemContacts();
      contacts.results = const [
        ContactSuggestion(address: 'alice@example.com', name: 'Alice'),
        ContactSuggestion(address: 'alicia@example.com', name: 'Alicia'),
      ];
      sl.registerLazySingleton<SystemContactsRepository>(() => contacts);
    });

    tearDown(() async {
      await sl.reset();
      HtmlViewOverlayGuard.activeCount.value = 0;
    });

    Future<List<String>> pressWithDropdownOpen(
      WidgetTester tester,
      List<LogicalKeyboardKey> keys,
    ) async {
      List<String> committed = const [];
      await tester.pumpWidget(
        _wrap(recipients: const [], onChanged: (r) => committed = r),
      );
      await tester.enterText(find.byType(TextField), 'ali');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(find.text('Alice'), findsOneWidget);

      for (final key in keys) {
        await tester.sendKeyEvent(key);
        await tester.pump();
      }
      return committed;
    }

    testWidgets('Enter with nothing highlighted takes the first suggestion', (
      tester,
    ) async {
      final committed = await pressWithDropdownOpen(tester, [
        LogicalKeyboardKey.enter,
      ]);
      expect(committed, ['Alice <alice@example.com>']);
      expect(find.text('Alice'), findsNothing);
    });

    testWidgets('Enter takes the highlighted suggestion', (tester) async {
      final committed = await pressWithDropdownOpen(tester, [
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.enter,
      ]);
      expect(committed, ['Alicia <alicia@example.com>']);
    });

    testWidgets('Tab with nothing highlighted takes the first suggestion', (
      tester,
    ) async {
      final committed = await pressWithDropdownOpen(tester, [
        LogicalKeyboardKey.tab,
      ]);
      expect(committed, ['Alice <alice@example.com>']);
    });
  });

  group('RecipientInputField — pasting a list', () {
    late _FakeSystemContacts contacts;

    setUp(() {
      contacts = _FakeSystemContacts()
        ..filterByQuery = true
        ..results = const [
          ContactSuggestion(
            address: 'alice.moreton@example.com',
            name: 'Alice Moreton',
          ),
          ContactSuggestion(
            address: 'matthew.brennan@example.com',
            name: 'Matthew Brennan',
          ),
        ];
      sl.registerLazySingleton<SystemContactsRepository>(() => contacts);
    });

    tearDown(() async {
      await sl.reset();
      HtmlViewOverlayGuard.activeCount.value = 0;
    });

    /// Puts [text] on the (mocked) clipboard and presses the paste shortcut
    /// in the focused input, so the whole chain from `DefaultTextEditingShortcuts`
    /// through the overridable action is what is under test.
    Future<void> paste(WidgetTester tester, String text) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
          'Clipboard.getData' => {'text': text},
          'Clipboard.hasStrings' => {'value': true},
          _ => null,
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump();
    }

    testWidgets('one line per name: each is looked up and added as a chip', (
      tester,
    ) async {
      List<String> committed = const [];
      await tester.pumpWidget(
        _wrap(recipients: const [], onChanged: (r) => committed = r),
      );

      await paste(tester, 'Alice Moreton\nMatt Brennan\nNobody Here\n');

      expect(committed, [
        'Alice Moreton <alice.moreton@example.com>',
        'Matthew Brennan <matthew.brennan@example.com>',
        'Nobody Here',
      ]);
      expect(find.byType(TextField), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(
        find.textContaining('1 name not found in the directory'),
        findsOneWidget,
      );
      expect(find.textContaining('Nobody Here'), findsWidgets);
    });

    testWidgets('half-typed text is committed ahead of the pasted lines', (
      tester,
    ) async {
      List<String> committed = const [];
      await tester.pumpWidget(
        _wrap(recipients: const [], onChanged: (r) => committed = r),
      );
      await tester.enterText(find.byType(TextField), 'first@example.com');

      await paste(tester, 'Alice Moreton\nmatt@example.com');

      expect(committed, [
        'first@example.com',
        'Alice Moreton <alice.moreton@example.com>',
        'matt@example.com',
      ]);
    });

    testWidgets('a single line pastes into the input as usual', (tester) async {
      List<String> committed = const [];
      await tester.pumpWidget(
        _wrap(recipients: const [], onChanged: (r) => committed = r),
      );

      await paste(tester, 'bob@example.com');

      expect(committed, isEmpty);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'bob@example.com',
      );
    });

    testWidgets('a chip without an address is marked undeliverable', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          recipients: const ['Nobody Here', 'Someone <someone@example.com>'],
          onChanged: (_) {},
        ),
      );
      expect(find.byType(Tooltip), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('Nobody Here'),
          matching: find.byType(Tooltip),
        ),
        findsOneWidget,
      );
    });

    // The Flutter-drawn toolbar calls pasteText directly, so it needs its own
    // route to the list handling the keyboard shortcut gets.
    testWidgets(
      "a list pasted from the toolbar's Paste becomes a chip per line",
      (tester) async {
        List<String> committed = const [];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => switch (call.method) {
            'Clipboard.getData' => {'text': 'Alice Moreton\nmatt@example.com'},
            'Clipboard.hasStrings' => {'value': true},
            _ => null,
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.pumpWidget(
          _wrap(recipients: const [], onChanged: (r) => committed = r),
        );

        await tester.longPress(find.byType(TextField));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Paste'));
        await tester.pumpAndSettle();

        expect(committed, [
          'Alice Moreton <alice.moreton@example.com>',
          'matt@example.com',
        ]);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });

  // Every field Tab moves forward out of, Shift+Tab moves back out of. The
  // Tab test used to match Shift+Tab as well, so Shift+Tab in Cc went on to
  // Bcc/Subject instead of back to To.
  group('RecipientInputField — Tab and Shift+Tab', () {
    setUp(() {
      sl.registerLazySingleton<SystemContactsRepository>(
        _FakeSystemContacts.new,
      );
    });

    tearDown(() async {
      await sl.reset();
      HtmlViewOverlayGuard.activeCount.value = 0;
    });

    Future<List<String>> pumpField(
      WidgetTester tester, {
      required List<String> moves,
      required ValueChanged<List<String>> onChanged,
      bool withPrevious = true,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecipientInputField(
              label: 'Cc',
              recipients: const [],
              onChanged: onChanged,
              onTabToNext: () => moves.add('next'),
              onTabToPrevious:
                  withPrevious ? () => moves.add('previous') : null,
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'bob@example.com');
      return moves;
    }

    Future<void> shiftTab(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
    }

    testWidgets('Tab moves to the next field', (tester) async {
      final moves = await pumpField(tester, moves: [], onChanged: (_) {});
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(moves, ['next']);
    });

    testWidgets('Shift+Tab moves to the previous field, keeping the address',
        (tester) async {
      List<String> committed = const [];
      final moves = await pumpField(
        tester,
        moves: [],
        onChanged: (r) => committed = r,
      );
      await shiftTab(tester);
      expect(moves, ['previous']);
      expect(committed, ['bob@example.com']);
    });

    testWidgets('Shift+Tab never runs the forward move', (tester) async {
      final moves = await pumpField(
        tester,
        moves: [],
        onChanged: (_) {},
        withPrevious: false,
      );
      await shiftTab(tester);
      expect(moves, isEmpty,
          reason: 'with no previous field given, Shift+Tab is left to '
              'default traversal rather than going forward');
    });
  });

  group('RecipientInputField — dropdown placement', () {
    late _FakeSystemContacts contacts;

    setUp(() {
      contacts = _FakeSystemContacts();
      sl.registerLazySingleton<SystemContactsRepository>(() => contacts);
    });

    tearDown(() async {
      await sl.reset();
      HtmlViewOverlayGuard.activeCount.value = 0;
    });

    Future<Rect> showDropdown(WidgetTester tester, double leftInset) async {
      contacts.results = const [
        ContactSuggestion(address: 'alice@example.com', name: 'Alice'),
      ];

      await tester.pumpWidget(
        _wrap(recipients: const [], onChanged: (_) {}, leftInset: leftInset),
      );

      await tester.enterText(find.byType(TextField), 'ali');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();

      expect(find.text('Alice'), findsOneWidget);
      return tester.getRect(find.byType(ListView));
    }

    testWidgets(
      'stays inside the window when the input is near the right edge',
      (tester) async {
        final windowWidth =
            tester.view.physicalSize.width / tester.view.devicePixelRatio;
        final rect = await showDropdown(tester, windowWidth - 120);

        expect(rect.right, lessThanOrEqualTo(windowWidth));
        expect(rect.left, greaterThanOrEqualTo(0));
        // Unclipped means it kept its full width, not that it was squeezed.
        expect(rect.width, 400);
      },
    );

    testWidgets('is left where it falls when there is room', (tester) async {
      final rect = await showDropdown(tester, 0);

      final field = tester.getRect(find.byType(TextField));
      expect(rect.left, moreOrLessEquals(field.left, epsilon: 0.5));
    });
  });

  // Clicking a chip and pressing Delete. The chip is a Draggable, and
  // ImmediateMultiDragGestureRecognizer hard-codes its hit slop to one logical
  // pixel for a mouse — so a click that drifts, as a trackpad click nearly
  // always does, started a drag, won the arena, and the chip's tap never fired.
  // Nothing was selected and Delete had nothing to act on.
  group('RecipientInputField — chip selection', () {
    /// Two fields side by side, so a chip can be dragged between them.
    Widget twoFields({
      required List<String> to,
      required List<String> cc,
      required ValueChanged<List<String>> onToChanged,
      required ValueChanged<List<String>> onCcChanged,
      required RecipientDropAccepted onDropToCc,
    }) {
      return MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              RecipientInputField(
                label: 'To',
                recipients: to,
                fieldId: 'to',
                onChanged: onToChanged,
                onDropAccepted: (_, _) {},
              ),
              RecipientInputField(
                label: 'Cc',
                recipients: cc,
                fieldId: 'cc',
                onChanged: onCcChanged,
                onDropAccepted: onDropToCc,
              ),
            ],
          ),
        ),
      );
    }

    /// A mouse press on [finder] that drifts [drift] pixels before releasing.
    ///
    /// The drift is the test, not incidental setup: a plain `tester.tap` uses
    /// a touch pointer, whose slop is 18px, and passes against the bug.
    Future<void> clickWithDrift(
      WidgetTester tester,
      Finder finder, {
      double drift = 1.5,
    }) async {
      final gesture = await tester.startGesture(
        tester.getCenter(finder),
        kind: PointerDeviceKind.mouse,
      );
      if (drift > 0) await gesture.moveBy(Offset(drift, 0));
      await gesture.up();
      await tester.pump();
    }

    _testOnDesktop('a drifting mouse click then Delete removes the chip', (
      tester,
    ) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => _wrapDraggable(
            recipients: recipients,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      await clickWithDrift(tester, find.text('alice@example.com'));
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();

      expect(recipients, ['bob@example.com']);
    });

    _testOnDesktop('a drifting mouse click then Backspace removes the chip', (
      tester,
    ) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => _wrapDraggable(
            recipients: recipients,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      await clickWithDrift(tester, find.text('bob@example.com'));
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();

      expect(recipients, ['alice@example.com']);
    });

    _testOnDesktop('a still mouse click still selects', (tester) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => _wrapDraggable(
            recipients: recipients,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      await clickWithDrift(tester, find.text('alice@example.com'), drift: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();

      expect(recipients, ['bob@example.com']);
    });

    // The chip-key Focus is an ancestor of the TextField, so a selection left
    // set answers Delete even once the user is typing again — and the field's
    // own tap, which clears it, never sees a tap the TextField took.
    _testOnDesktop('clicking into the input drops the selection', (
      tester,
    ) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => _wrapDraggable(
            recipients: recipients,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      await clickWithDrift(tester, find.text('alice@example.com'));
      await clickWithDrift(tester, find.byType(TextField), drift: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();

      expect(recipients, ['alice@example.com', 'bob@example.com']);
    });

    // A completed drag takes the chip out of the list, so the index would name
    // whichever recipient shuffled up into its place.
    _testOnDesktop('dragging a chip to another field drops the selection', (
      tester,
    ) async {
      var to = ['alice@example.com', 'bob@example.com'];
      var cc = <String>[];

      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => twoFields(
            to: to,
            cc: cc,
            onToChanged: (r) => setState(() => to = r),
            onCcChanged: (r) => setState(() => cc = r),
            onDropToCc: (address, _) => setState(() {
              to = List.of(to)..remove(address);
              cc = List.of(cc)..add(address);
            }),
          ),
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.text('alice@example.com')),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(tester.getCenter(find.byType(TextField).last));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(to, ['bob@example.com']);
      expect(cc, ['alice@example.com']);

      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();

      expect(to, ['bob@example.com'], reason: 'nothing is selected any more');
      expect(cc, ['alice@example.com']);
    });

    // The whole reason selection focuses the TextField rather than a bare
    // FocusNode: the compose body is a native webview that holds the window's
    // firstResponder, and only Flutter's text input plugin takes it back. Move
    // this to a bare node and the chip highlights while Delete edits the
    // message body — which is invisible to a test without a real webview, so
    // the focus target is what gets pinned instead.
    _testOnDesktop('selecting a chip leaves the keyboard on the input', (
      tester,
    ) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => _wrapDraggable(
            recipients: recipients,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      await clickWithDrift(tester, find.text('alice@example.com'));

      final input = tester.widget<TextField>(find.byType(TextField));
      expect(input.focusNode?.hasFocus, isTrue);
    });

    _testOnDesktop('typing drops the selection', (tester) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => _wrapDraggable(
            recipients: recipients,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      await clickWithDrift(tester, find.text('alice@example.com'));
      await tester.enterText(find.byType(TextField), 'c');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();

      expect(recipients, ['alice@example.com', 'bob@example.com']);
    });

    // The path that already worked before any of this, and which the
    // clear-on-input-focus rule sits directly beside.
    _testOnDesktop('Backspace in an empty input selects the last chip, and a '
        'second Backspace removes it', (tester) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => _wrapDraggable(
            recipients: recipients,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      await tester.tap(find.byType(TextField));
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(recipients, [
        'alice@example.com',
        'bob@example.com',
      ], reason: 'the first Backspace only selects');

      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(recipients, ['alice@example.com']);
    });
  });

  group('RecipientInputField — chip context menu', () {
    late List<String> copied;

    setUp(() {
      copied = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copied.add((call.arguments as Map)['text'] as String);
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    Widget field({
      required List<String> recipients,
      ValueChanged<List<String>>? onChanged,
      bool readOnly = false,
    }) {
      return MaterialApp(
        home: Scaffold(
          body: RecipientInputField(
            label: 'Guests',
            recipients: recipients,
            onChanged: onChanged ?? (_) {},
            readOnly: readOnly,
          ),
        ),
      );
    }

    Future<void> rightClick(WidgetTester tester, Finder finder) async {
      await tester.tap(
        finder,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
    }

    _testOnDesktop('copies the bare address of a named recipient', (
      tester,
    ) async {
      await tester.pumpWidget(
        field(recipients: ['Alice Smith <alice@example.com>']),
      );

      await rightClick(tester, find.text('Alice Smith'));
      await tester.tap(find.text('Copy Email Address'));
      await tester.pumpAndSettle();

      expect(copied, ['alice@example.com']);
      expect(find.text('Copied to clipboard'), findsOneWidget);
    });

    _testOnDesktop('works on a read-only field', (tester) async {
      await tester.pumpWidget(
        field(recipients: ['bob@example.com'], readOnly: true),
      );

      await rightClick(tester, find.text('bob@example.com'));
      await tester.tap(find.text('Copy Email Address'));
      await tester.pumpAndSettle();

      expect(copied, ['bob@example.com']);
    });

    _testOnDesktop('offers nothing for a chip with no address', (tester) async {
      await tester.pumpWidget(field(recipients: ['Unknown Person']));

      await rightClick(tester, find.text('Unknown Person'));

      expect(find.text('Copy Email Address'), findsNothing);
    });

    _testOnDesktop('a read-only field has no input and cannot delete a chip', (
      tester,
    ) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => field(
            recipients: recipients,
            readOnly: true,
            onChanged: (r) => setState(() => recipients = r),
          ),
        ),
      );

      expect(find.byType(TextField), findsNothing);
      await tester.tap(
        find.text('alice@example.com'),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();

      expect(recipients, ['alice@example.com', 'bob@example.com']);
    });
  });

  // A soft keyboard sends no key event for Backspace and changes no text on an
  // empty field, and there is no right-click: tap, Backspace and long press
  // have to work without either.
  group('RecipientInputField — on a touch screen', () {
    late List<String> copied;

    setUp(() {
      copied = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copied.add((call.arguments as Map)['text'] as String);
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    // `isTouchPlatform` means a phone or tablet OS, which Fuchsia is not.
    final touch = TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    });

    Widget field(
      List<String> recipients,
      ValueChanged<List<String>> onChanged,
    ) => _wrapDraggable(recipients: recipients, onChanged: onChanged);

    /// The soft keyboard's Backspace: the IME deletes the character before
    /// the caret and reports the new value. No key event is sent.
    Future<void> softBackspace(WidgetTester tester) async {
      final controller = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      final value = controller.value;
      final at = value.selection.baseOffset;
      if (at <= 0) return;
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: value.text.replaceRange(at - 1, at, ''),
          selection: TextSelection.collapsed(offset: at - 1),
        ),
      );
      await tester.pump();
    }

    testWidgets('tapping a chip then Backspace removes it', (tester) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) =>
              field(recipients, (r) => setState(() => recipients = r)),
        ),
      );

      await tester.tap(find.text('alice@example.com'));
      await tester.pump();
      await softBackspace(tester);

      expect(recipients, ['bob@example.com']);
    }, variant: touch);

    testWidgets('Backspace in an empty input selects the last chip, and a '
        'second Backspace removes it', (tester) async {
      var recipients = ['alice@example.com', 'bob@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) =>
              field(recipients, (r) => setState(() => recipients = r)),
        ),
      );

      await tester.tap(find.byType(TextField));
      await tester.pump();
      await softBackspace(tester);
      expect(recipients, [
        'alice@example.com',
        'bob@example.com',
      ], reason: 'the first Backspace only selects');

      await softBackspace(tester);
      expect(recipients, ['alice@example.com']);
    }, variant: touch);

    testWidgets('Backspace through typed text does not touch the chips', (
      tester,
    ) async {
      var recipients = ['alice@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) =>
              field(recipients, (r) => setState(() => recipients = r)),
        ),
      );

      await tester.tap(find.byType(TextField));
      await tester.pump();
      final controller = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: '${controller.text}b',
          selection: TextSelection.collapsed(
            offset: controller.text.length + 1,
          ),
        ),
      );
      await tester.pump();
      await softBackspace(tester);

      expect(recipients, ['alice@example.com']);
    }, variant: touch);

    testWidgets('a typed address is committed without the placeholder', (
      tester,
    ) async {
      var recipients = ['alice@example.com'];
      final key = GlobalKey<RecipientInputFieldState>();
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => MaterialApp(
            home: Scaffold(
              body: RecipientInputField(
                key: key,
                label: 'To',
                recipients: recipients,
                onChanged: (r) => setState(() => recipients = r),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byType(TextField));
      await tester.pump();
      final controller = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: '${controller.text}bob@example.com',
          selection: TextSelection.collapsed(
            offset: controller.text.length + 15,
          ),
        ),
      );
      await tester.pump();
      key.currentState!.flush();
      await tester.pump();

      expect(recipients, ['alice@example.com', 'bob@example.com']);
    }, variant: touch);

    testWidgets('removing the last chip brings the hint back', (tester) async {
      var recipients = ['alice@example.com'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) => MaterialApp(
            home: Scaffold(
              body: RecipientInputField(
                label: 'To',
                hintText: 'recipient@example.com',
                recipients: recipients,
                onChanged: (r) => setState(() => recipients = r),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('alice@example.com'));
      await tester.pump();
      await softBackspace(tester);
      await tester.pump();

      expect(recipients, isEmpty);
      expect(find.text('recipient@example.com'), findsOneWidget);
    }, variant: touch);

    testWidgets('long-pressing a chip copies its bare address', (tester) async {
      var recipients = ['Alice Smith <alice@example.com>'];
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (_, setState) =>
              field(recipients, (r) => setState(() => recipients = r)),
        ),
      );

      await tester.longPress(find.text('Alice Smith'));
      await tester.pump();

      expect(copied, ['alice@example.com']);
      expect(find.text('Copied to clipboard'), findsOneWidget);
      expect(recipients, ['Alice Smith <alice@example.com>']);
    }, variant: touch);

    testWidgets('long-press copies on a read-only field too', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecipientInputField(
              label: 'Guests',
              recipients: const ['bob@example.com'],
              onChanged: (_) {},
              readOnly: true,
            ),
          ),
        ),
      );

      await tester.longPress(find.text('bob@example.com'));
      await tester.pump();

      expect(copied, ['bob@example.com']);
    }, variant: touch);

    testWidgets('chips are not draggable', (tester) async {
      await tester.pumpWidget(field(const ['alice@example.com'], (_) {}));

      expect(find.byType(Draggable<Object>), findsNothing);
      expect(find.text('alice@example.com'), findsOneWidget);
    }, variant: touch);

    testWidgets('the input is wide enough to long-press for Paste', (
      tester,
    ) async {
      await tester.pumpWidget(field(const ['alice@example.com'], (_) {}));

      expect(
        tester.getSize(find.byType(TextField)).width,
        greaterThanOrEqualTo(96),
      );
    }, variant: touch);
  });
}
