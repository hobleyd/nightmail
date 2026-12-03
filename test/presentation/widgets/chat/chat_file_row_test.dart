import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:nightmail/core/error/failures.dart';
import 'package:nightmail/domain/entities/chat.dart';
import 'package:nightmail/presentation/widgets/chat/chat_file_row.dart';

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
}
