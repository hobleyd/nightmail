import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/presentation/widgets/chat/chat_file_row.dart';
import 'package:open_file/open_file.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _Temp extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Temp(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  const pdf = ChatFile(
    name: 'brief.pdf',
    src: 'https://files.slack.com/files-pri/T1-F1/download/brief.pdf',
    mimeType: 'application/pdf',
  );

  testWidgets('a click fetches the file by its src; a failure is said '
      'beside it', (tester) async {
    final asked = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatFileRow(
          file: pdf,
          load: (src) async {
            asked.add(src);
            return const Left<Failure, Uint8List>(
                ServerFailure(message: 'Slack would not send the file'));
          },
        ),
      ),
    ));
    expect(find.text('brief.pdf'), findsOneWidget);
    expect(find.byIcon(Icons.picture_as_pdf_outlined), findsOneWidget);

    await tester.tap(find.text('brief.pdf'));
    await tester.pumpAndSettle();
    expect(asked, [pdf.src]);
    expect(find.text('Slack would not send the file'), findsOneWidget);
  });

  testWidgets('a fetched file is written under its own name and opened',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('chat_file_row');
    addTearDown(() => tmp.deleteSync(recursive: true));
    PathProviderPlatform.instance = _Temp(tmp.path);
    const odd = ChatFile(
      name: '01 Discovery: phase/1.pdf',
      src: 'https://files.slack.com/files-pri/T1-F2/download/x.pdf',
    );
    final opened = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChatFileRow(
          file: odd,
          load: (_) async => Right(Uint8List.fromList([37, 80, 68, 70])),
          open: (path) async {
            opened.add(path);
            return OpenResult(type: ResultType.done, message: 'done');
          },
        ),
      ),
    ));
    await tester.runAsync(() async {
      await tester.tap(find.text(odd.name));
      for (var i = 0; i < 50 && opened.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(opened, hasLength(1));
    expect(opened.single, startsWith('${tmp.path}/${ChatFileRow.tempFolder}/'));
    expect(opened.single, endsWith('/01 Discovery_ phase_1.pdf'));
    expect(File(opened.single).readAsBytesSync(), [37, 80, 68, 70]);
  });
}
