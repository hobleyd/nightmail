import 'package:flutter/material.dart';

import '../../core/error/failures.dart';
import '../../core/theme/app_colors.dart';
import '../../infrastructure/accounts/account_manager.dart';
import '../../injection_container.dart';
import 'adaptive_alert_dialog.dart';

/// Asks whether [failure]'s account may grant read-only access to its files,
/// and runs the sign-in that grants it. True when access came back granted.
///
/// Worth asking rather than requesting the scope at sign-in: it is a heavier
/// permission than mail (Google classes Drive read as restricted, and a
/// tenant may require an admin to consent to Files.Read.All), and an
/// authorization request carrying a scope nobody has consented to fails
/// outright — which would break *adding an account* over a feature the
/// reader may never use.
///
/// [title] and [purpose] name what the access is for ("show this document",
/// "play this video"); [decline] is what happens instead.
Future<bool> askForCloudDriveAccess(
  BuildContext context,
  CloudDriveAccessNotGranted failure, {
  String title = 'Preview cloud documents?',
  String purpose = 'show this document',
  String decline = 'Open in browser',
  String declinedNotice = 'Access was not granted — opening in your browser',
}) async {
  final c = context.colors;
  final agreed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AdaptiveAlertDialog(
      backgroundColor: c.surfacePanel,
      title: Text(title),
      content: Text(
        'To $purpose inside NightMail, ${failure.accountEmail} '
        'needs to grant read-only access to its files.\n\n'
        'You will be asked to sign in once. Decline and the link opens in '
        'your browser as usual.',
        style: TextStyle(color: c.textBody, fontSize: 13),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(decline),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Grant access'),
        ),
      ],
    ),
  );
  if (agreed != true) return false;

  try {
    final granted =
        await sl<AccountManager>().requestCloudDriveAccess(failure.accountId);
    if (!granted && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(declinedNotice)));
    }
    return granted;
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not grant access: $e')),
      );
    }
    return false;
  }
}
