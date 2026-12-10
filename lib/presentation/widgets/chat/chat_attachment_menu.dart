import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// What a chat picture's or file's right-click menu offers.
enum ChatAttachmentAction { open, copy, save }

/// The right-click menu of a chat picture or file at [at] (global): Open,
/// Copy and Save As…, with the labels given. Open is left out when
/// [openLabel] is null (the full-size viewer is already it). Offered only
/// where [canWriteClipboardAttachments] — the desktops.
Future<ChatAttachmentAction?> showChatAttachmentMenu(
  BuildContext context,
  Offset at, {
  String? openLabel,
  required String copyLabel,
  required String saveLabel,
}) {
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
  PopupMenuItem<ChatAttachmentAction> item(
          ChatAttachmentAction value, IconData icon, String label) =>
      PopupMenuItem(
        value: value,
        height: 36,
        child: Row(children: [
          Icon(icon, size: 18),
          const SizedBox(width: 10),
          Text(label),
        ]),
      );
  return showMenu<ChatAttachmentAction>(
    context: context,
    position: RelativeRect.fromRect(
        at & const Size(1, 1), Offset.zero & overlay.size),
    items: [
      if (openLabel != null)
        item(ChatAttachmentAction.open, Icons.open_in_new_rounded, openLabel),
      item(ChatAttachmentAction.copy, Icons.copy_rounded, copyLabel),
      item(ChatAttachmentAction.save, Icons.download_rounded, saveLabel),
    ],
  );
}

/// Says [message] in the window's snack bar, when it has one (a dialog,
/// such as the full-size viewer, sits outside the Scaffold: it says it in
/// the diagnostics log only).
void showChatAttachmentNote(BuildContext context, String message) {
  debugPrint('[ChatAttachment] $message');
  if (Scaffold.maybeOf(context) == null) return;
  ScaffoldMessenger.maybeOf(context)
      ?.showSnackBar(SnackBar(content: Text(message)));
}

/// A right-click on [child] that is its own from the press: the chat's
/// `SelectionArea` tracks the secondary button too and, on Windows and
/// Linux, opened its Copy / Select All toolbar on the press (its tap-down
/// fires at the 100 ms deadline, before a plain `onSecondaryTapUp` wins the
/// arena on release), under or instead of the attachment's menu. With
/// [onSecondaryTapUp] null it is just [child].
class ChatSecondaryClick extends StatelessWidget {
  const ChatSecondaryClick({
    super.key,
    required this.onSecondaryTapUp,
    required this.child,
  });

  final void Function(Offset globalPosition)? onSecondaryTapUp;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onUp = onSecondaryTapUp;
    if (onUp == null) return child;
    return RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        _EagerSecondaryClick:
            GestureRecognizerFactoryWithHandlers<_EagerSecondaryClick>(
          () => _EagerSecondaryClick(),
          (r) => r.onUp = onUp,
        ),
      },
      child: child,
    );
  }
}

/// Claims a secondary-button press as it lands, and answers its release.
class _EagerSecondaryClick extends OneSequenceGestureRecognizer {
  void Function(Offset globalPosition)? onUp;

  @override
  bool isPointerAllowed(PointerDownEvent event) =>
      event.buttons == kSecondaryButton && super.isPointerAllowed(event);

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    resolve(GestureDisposition.accepted);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerUpEvent) {
      stopTrackingPointer(event.pointer);
      onUp?.call(event.position);
    } else if (event is PointerCancelEvent) {
      stopTrackingPointer(event.pointer);
    }
  }

  @override
  void rejectGesture(int pointer) {
    // Lost the arena after all: the release is someone else's.
    stopTrackingPointer(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'chat secondary click';
}
