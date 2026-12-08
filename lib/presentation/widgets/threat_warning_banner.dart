import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../domain/entities/email.dart';

/// The reading pane's warning for a message a NightMail Server's spam filter
/// judged phishing or malware on arrival ([Email.threatVerdict]).
///
/// Informational only, and never dismissable: the message is usually already in
/// Junk, and the point is that whoever opens it anyway — from Junk, a search, or
/// after moving it back — reads this before its links. Draws nothing for any
/// other message.
class ThreatWarningBanner extends StatelessWidget {
  const ThreatWarningBanner({super.key, required this.email});

  final Email email;

  /// The words for [verdict], or null when it calls for no warning.
  static String? messageFor(String? verdict) => switch (verdict) {
        'phishing' =>
          'Your mail server flagged this message as likely phishing. Don\'t '
              'open its links or attachments, and never enter a password or '
              'payment details because of it. If it claims to be from someone '
              'you know, check with them another way.',
        'malware' =>
          'Your mail server flagged this message as likely carrying malware. '
              'Don\'t open its attachments or download anything it links to.',
        _ => null,
      };

  @override
  Widget build(BuildContext context) {
    final text = messageFor(email.threatVerdict);
    if (text == null) return const SizedBox.shrink();
    final c = context.colors;
    return Semantics(
      container: true,
      liveRegion: true,
      label: 'Warning',
      child: Container(
        decoration: BoxDecoration(
          color: c.errorBannerBg,
          border: Border(bottom: BorderSide(color: c.errorBannerBorder)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(Icons.gpp_maybe_outlined,
                  size: 16, color: c.errorBannerText),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                    color: c.errorBannerText,
                    fontSize: 12,
                    fontWeight: FontWeight.w500),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
