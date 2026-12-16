import 'dart:convert';

import 'package:fpdart/fpdart.dart';

import '../../../../core/error/failures.dart';
import 'agent_tool.dart';
import 'draft_fact_check.dart';

/// The compose assistant's one tool: hands the user a complete new version of
/// the message.
///
/// It changes nothing itself. The proposal reaches the compose window as the
/// tool card the call produces, and the compose form puts it into the message
/// from there (with Undo on the card) — so the edit is a presentation-layer
/// action, and the result only tells the model what the user will see.
///
/// It does refuse a proposal [DraftFactCheck] fails — a number, date, link
/// or address that [factSources] never mentioned, a header line, hidden
/// characters — with a result whose `status` is [refusedStatus]. The model
/// reads why and can try again; the compose form reads the same result
/// ([refusalIn]) and leaves the message alone.
class ProposeDraftTool implements AgentTool {
  /// [factSources] is everything the user gave the model this turn; null
  /// skips the fact check (the header and hidden-character checks still run).
  const ProposeDraftTool({this.factSources});

  final List<String>? factSources;

  static const String toolName = 'propose_draft';

  static const String appliedStatus = 'put_in_message';
  static const String refusedStatus = 'refused';

  /// Whether [output] is this tool's own "it passed" verdict. Anything else
  /// — a refusal, or a loop envelope for a call that never ran (skipped at
  /// the per-round limit, failed) — means the check did not pass, and the
  /// compose form must not apply it.
  static bool wasApplied(String? output) {
    if (output == null) return false;
    try {
      final decoded = jsonDecode(output);
      return decoded is Map && decoded['status'] == appliedStatus;
    } on FormatException {
      return false;
    }
  }

  /// Why the call that produced [output] was refused, or null when it went
  /// into the message (or the output is not this tool's).
  static DraftRefusal? refusalIn(String? output) {
    if (output == null) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(output);
    } on FormatException {
      return null;
    }
    if (decoded is! Map || decoded['status'] != refusedStatus) return null;
    final facts = decoded['introduced'];
    final header = decoded['header'];
    return DraftRefusal(
      introducedFacts:
          facts is List ? facts.whereType<String>().toList() : const [],
      headerLine: header is String ? header : null,
      hiddenCharacters: decoded['hidden_characters'] == true,
    );
  }

  @override
  String get name => toolName;

  @override
  String get description =>
      'Offer the user a complete new version of the message they are '
      'writing. Pass the whole message — every paragraph, not only the part '
      'that changed — as plain text with paragraphs separated by a blank '
      'line. Never include the quoted earlier message. It replaces what the '
      'user has written straight away; they can undo it.';

  @override
  Map<String, dynamic> get parametersSchema => const {
        'type': 'object',
        'properties': {
          'text': {
            'type': 'string',
            'description': 'The full proposed message body, plain text.',
          },
        },
        'required': ['text'],
      };

  @override
  Future<Either<Failure, String>> invoke(
    Map<String, dynamic> args, {
    String? currentFolderId,
  }) async {
    final text = args['text'];
    if (text is! String || text.trim().isEmpty) {
      return Right(jsonEncode({
        'error': 'propose_draft needs the full message as "text".',
      }));
    }
    final header = DraftFactCheck.headerLine(text);
    final hidden = DraftFactCheck.hasHiddenCharacters(text);
    final sources = factSources;
    final introduced = sources == null
        ? const <String>[]
        : DraftFactCheck.introducedFacts(text, sources);
    if (header != null || hidden || introduced.isNotEmpty) {
      final problems = [
        if (introduced.isNotEmpty)
          'it states ${introduced.join(', ')}, which appear nowhere in the '
              'draft, the earlier message or anything the user said — you '
              'do not know the date, and must not invent amounts, times, '
              'dates, links or addresses',
        if (header != null)
          'it has a header line ("$header"); the body never carries '
              'recipients or a subject',
        if (hidden) 'it contains invisible or control characters',
      ];
      return Right(jsonEncode({
        'status': refusedStatus,
        'introduced': introduced,
        'header': ?header,
        if (hidden) 'hidden_characters': true,
        'error': 'Not put in the message: ${problems.join('; ')}. Propose '
            'again using only facts the user gave, or ask the user for the '
            'missing detail.',
      }));
    }
    return Right(jsonEncode({
      'status': appliedStatus,
      'note': "The proposal has replaced what the user had written, and they "
          'can undo it. Say briefly what you wrote or changed; do not repeat '
          'the message itself.',
    }));
  }
}

/// Why a `propose_draft` call was refused, for the compose form to word.
class DraftRefusal {
  const DraftRefusal({
    this.introducedFacts = const [],
    this.headerLine,
    this.hiddenCharacters = false,
  });

  final List<String> introducedFacts;
  final String? headerLine;
  final bool hiddenCharacters;
}
