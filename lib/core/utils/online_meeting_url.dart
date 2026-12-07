/// Telling a meeting's join link apart from the place it is held.
///
/// `CalendarEvent` keeps the two in separate fields — `location` is where you
/// go, `onlineMeetingUrl` is what you click. They used to be one field, which
/// meant a provider's join URL overwrote whatever the user had typed and
/// composing anything in front of it (a room name, say) silently broke the Join
/// Meeting affordance.
///
/// Events written under the old convention still have their join URL sitting in
/// `location`, on the server and in the local cache, so reading one has to be
/// able to pull them back apart — that is [splitMeetingLocation].
library;

// `*.join.gong.io/...` is Gong's redirect: an organiser who records with Gong
// gets their Teams or Zoom join link swapped for one of these in the invite,
// and it forwards to the real meeting. Nothing in the link says which
// platform, so it is named only as an online meeting.
final _joinUrlPattern = RegExp(
  r'^https://(?:'
  r'teams\.microsoft\.com/l/meetup-join'
  r'|teams\.live\.com/meet'
  r'|meet\.google\.com'
  r'|.*\.zoom\.us/j/'
  r'|zoom\.us/j/'
  r'|(?:[\w-]+\.)?join\.gong\.io/'
  r')',
  caseSensitive: false,
);

/// Whether [location] is a join link rather than a place.
bool isOnlineMeetingUrl(String? location) {
  final s = location?.trim();
  if (s == null || s.isEmpty) return false;
  return _joinUrlPattern.hasMatch(s);
}

/// Names the platform a join link belongs to, for showing instead of the URL —
/// which is a long opaque token that tells a reader nothing.
String onlineMeetingPlatformName(String url) {
  final u = url.toLowerCase();
  if (u.contains('teams.microsoft.com') || u.contains('teams.live.com')) {
    return 'Microsoft Teams';
  }
  if (u.contains('meet.google.com')) return 'Google Meet';
  if (u.contains('zoom.us')) return 'Zoom';
  if (_talkCallPath.hasMatch(u)) return 'Nextcloud Talk';
  return 'Online meeting';
}

/// A Nextcloud Talk room's public link, `{nextcloud}/call/{token}` (with or
/// without `index.php`) — what a NightMail Server puts in
/// `onlineMeeting.joinUrl`.
final _talkCallPath = RegExp(r'^https?://[^/]+(?:/[^/?#]+)*/call/[a-z0-9]+/?(?:[?#]|$)');

/// A join link anywhere inside free text — how a meeting invitation that only
/// pastes the link into its body is still made joinable.
final _embeddedJoinUrl = RegExp(
  r'https://(?:teams\.microsoft\.com/l/meetup-join|teams\.live\.com/meet'
  r'|meet\.google\.com|[\w.-]*\.?zoom\.us/j/'
  r'|(?:[\w-]+\.)?join\.gong\.io/)[^\s<>"\)\]]*',
  caseSensitive: false,
);

/// Splits what a provider gives us into the place and the join link.
///
/// [onlineMeetingUrl] is the provider's own field (Graph `onlineMeeting.joinUrl`,
/// Google's `conferenceData` video entry point) and wins outright. Failing that,
/// a [rawLocation] that is itself a join URL is treated as one — that is the
/// shape every event saved under the old single-field convention is in, so
/// without this those meetings would quietly stop being joinable. [description]
/// is scraped only as a last resort, for invitations that put the link in the
/// body and nowhere else.
///
/// A [rawLocation] that is a join URL is *not* also returned as the location: it
/// was never a place, and echoing it back would put it straight back into the
/// field the user types their location into.
({String? location, String? onlineMeetingUrl}) splitMeetingLocation({
  String? rawLocation,
  String? onlineMeetingUrl,
  String? description,
}) {
  final place = rawLocation?.trim();
  final locationIsLink = isOnlineMeetingUrl(place);

  var url = onlineMeetingUrl?.trim();
  if (url == null || url.isEmpty) {
    if (locationIsLink) {
      url = place;
    } else if (description != null) {
      url = _embeddedJoinUrl.firstMatch(description)?.group(0);
    }
  }

  return (
    location: (place == null || place.isEmpty || locationIsLink) ? null : place,
    onlineMeetingUrl: (url == null || url.isEmpty) ? null : url,
  );
}

final _teamsWebJoin = RegExp(
  r'^https://teams\.microsoft\.com(/(?:l|meet)/[^\s]*)$',
  caseSensitive: false,
);

/// The `msteams:` deep link that opens a Teams join link in the desktop app,
/// or null when [url] is not one the app's scheme understands.
///
/// Opening the https link goes through the browser, whose launcher page then
/// hands off to the app — a browser tab left behind for every meeting. The app
/// registers `msteams:` and takes the same path directly: the long
/// `/l/meetup-join/...` form, and the short `/meet/<id>?p=<passcode>` form new
/// meetings carry — matching only `/l/` sent every new meeting back through the
/// browser. The path and query are carried over as raw text, and returned as a
/// string rather than a `Uri`, which would re-normalise the escapes: the thread id
/// (`19%3ameeting_…%40thread.v2`) and the JSON `context` arrive exactly as the
/// server minted them.
///
/// Only `teams.microsoft.com/l/...` and `/meet/...` are rewritten. Personal
/// `teams.live.com` links stay on the web, where the launcher page knows what to
/// do with them.
String? teamsAppJoinUrl(String url) {
  final match = _teamsWebJoin.firstMatch(url.trim());
  return match == null ? null : 'msteams:${match.group(1)}';
}

final _slackHuddleWeb = RegExp(
  r'^https://app\.slack\.com/huddle/(T[A-Z0-9]+)/([A-Z0-9]+)/?$',
  caseSensitive: false,
);

/// The `slack://join-huddle` deep link that starts (or joins) a huddle link's
/// huddle in the Slack desktop app, or null when [url] is not a huddle link
/// (`https://app.slack.com/huddle/{team}/{channel}`).
///
/// Opening the https link goes through the browser, whose page then hands off
/// to Slack — so the browser opened beside the app. Slack documents no huddle
/// deep link; `join-huddle` (`team`, `id`) is the command Slack's own web
/// client routes from `slack://`: it switches to the channel and starts or
/// joins its huddle. (`slack://huddle` only joins one already running.) Read
/// from the web client Slack 4.53 caches, November 2026 — see docs/claude/chat.md.
String? slackAppHuddleUrl(String url) {
  final match = _slackHuddleWeb.firstMatch(url.trim());
  if (match == null) return null;
  return Uri(
    scheme: 'slack',
    host: 'join-huddle',
    queryParameters: {'team': match.group(1)!, 'id': match.group(2)!},
  ).toString();
}
