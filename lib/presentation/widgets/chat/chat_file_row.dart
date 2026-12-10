import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:fpdart/fpdart.dart' show Either;
import 'package:open_file/open_file.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../core/error/failures.dart';
import '../../../core/platform/clipboard_image.dart';
import '../../../core/theme/app_colors.dart';
import '../../../domain/entities/chat.dart';
import 'chat_attachment_menu.dart';

/// A file attached to a chat message that NightMail fetches itself (a Slack
/// upload): tap to open it in the system's viewer (Preview for a PDF).
/// Right-click on the desktop offers Open, Copy (the file itself, as
/// Finder's or Explorer's Copy puts it) and Save As…; a long-press on a
/// phone saves it through the share sheet. Mirrors
/// the mail reading pane's attachment chip. Both plugins are method-channel
/// ones, so this is safe in the chat sub-window (lib/core/platform/CLAUDE.md).
class ChatFileRow extends StatefulWidget {
  const ChatFileRow({
    super.key,
    required this.file,
    required this.load,
    this.open = OpenFile.open,
    this.copyFiles = writeClipboardFiles,
  });

  final ChatFile file;
  final Future<Either<Failure, Uint8List>> Function(String src) load;

  /// Hands the written file to the system's viewer (a seam for tests).
  final Future<OpenResult> Function(String path) open;

  /// Puts written files on the clipboard (a seam for tests).
  final Future<bool> Function(List<String> paths) copyFiles;

  /// The folder under the temp directory opened files are written to.
  static const tempFolder = 'nightmail_chat_files';

  @override
  State<ChatFileRow> createState() => _ChatFileRowState();
}

class _ChatFileRowState extends State<ChatFileRow> {
  bool _loading = false;
  String? _error;

  static bool get _isMobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  /// A file of this name in a folder of its own: two messages can attach
  /// files of the same name.
  Future<File> _scratchFile() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/${ChatFileRow.tempFolder}/'
        '${widget.file.src.hashCode.toRadixString(16)}');
    await dir.create(recursive: true);
    final safe =
        widget.file.name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    return File('${dir.path}/${safe.isEmpty ? 'file' : safe}');
  }

  Future<void> _withBytes(Future<void> Function(Uint8List bytes) action) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await widget.load(widget.file.src);
      if (!mounted) return;
      await result.fold(
        (f) async => setState(() => _error = f.message),
        action,
      );
    } catch (e) {
      debugPrint('[ChatFile] ${e.runtimeType}');
      if (mounted) setState(() => _error = 'Could not open the file');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _open() => _withBytes((bytes) async {
        final file = await _scratchFile();
        await file.writeAsBytes(bytes);
        final r = await widget.open(file.path);
        if (r.type != ResultType.done && mounted) {
          setState(() => _error = r.message);
        }
      });

  Future<void> _copy() => _withBytes((bytes) async {
        final file = await _scratchFile();
        await file.writeAsBytes(bytes);
        final ok = await widget.copyFiles([file.path]);
        if (!ok && mounted) setState(() => _error = 'Could not copy the file');
      });

  Future<void> _menu(Offset at) async {
    final choice = await showChatAttachmentMenu(
      context,
      at,
      openLabel: 'Open',
      copyLabel: 'Copy',
      saveLabel: 'Save As…',
    );
    switch (choice) {
      case ChatAttachmentAction.open:
        await _open();
      case ChatAttachmentAction.copy:
        await _copy();
      case ChatAttachmentAction.save:
        await _save();
      case null:
        break;
    }
  }

  Future<void> _save() => _withBytes((bytes) async {
        if (_isMobile) {
          final tmp = await _scratchFile();
          await tmp.writeAsBytes(bytes);
          await SharePlus.instance.share(ShareParams(
            files: [XFile(tmp.path, mimeType: widget.file.mimeType)],
          ));
          return;
        }
        final location = await getSaveLocation(suggestedName: widget.file.name);
        if (location != null) await File(location.path).writeAsBytes(bytes);
      });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Tooltip(
        message: _isMobile
            ? 'Tap to open, hold to save'
            : 'Click to open, right-click to copy or save',
        waitDuration: const Duration(milliseconds: 600),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _open,
            onLongPress: _isMobile ? _save : null,
            child: ChatSecondaryClick(
              onSecondaryTapUp: canWriteClipboardAttachments ? _menu : null,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_loading)
                    const SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    )
                  else
                    Icon(
                      widget.file.mimeType == 'application/pdf'
                          ? Icons.picture_as_pdf_outlined
                          : Icons.insert_drive_file_outlined,
                      size: 13,
                      color: AppColors.accent,
                    ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      widget.file.name,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.accent,
                        decoration: TextDecoration.underline,
                        decorationColor: AppColors.accent,
                      ),
                    ),
                  ),
                  if (_error case final String error) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        error,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: c.textTertiary),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
