import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/core/utils/online_meeting_url.dart';

/// This predicate decides whether a location string is a *place* or a derived
/// join link. Getting it wrong in either direction is destructive: a false
/// negative prefixes a room name onto a join URL and takes the Join Meeting
/// affordance away; a false positive drops the room name from a real location.
void main() {
  group('recognised as a join link', () {
    const urls = [
      'https://meet.google.com/abc-defg-hij',
      'https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc/0?context=x',
      'https://teams.live.com/meet/9312345',
      'https://acme.zoom.us/j/1234567890',
      'https://zoom.us/j/1234567890',
      // Gong's redirect, standing in for a Teams/Zoom link it records.
      'https://us-9513.join.gong.io/github/nick.bedoya/4539857616119397716',
    ];
    for (final url in urls) {
      test(url, () => expect(isOnlineMeetingUrl(url), isTrue));
    }

    test('rewrites the short /meet/ link new meetings carry', () {
      expect(
        teamsAppJoinUrl(
          'https://teams.microsoft.com/meet/2581234567890?p=AbCdEf123',
        ),
        'msteams:/meet/2581234567890?p=AbCdEf123',
      );
    });

    test('tolerates surrounding whitespace', () {
      expect(isOnlineMeetingUrl('  https://meet.google.com/abc  '), isTrue);
    });

    test('is case-insensitive on the host', () {
      expect(isOnlineMeetingUrl('https://MEET.GOOGLE.COM/abc'), isTrue);
    });
  });

  group('treated as an ordinary location', () {
    const places = [
      'Level 3 kitchen',
      'Boardroom',
      '',
      // The placeholders the form drops in when the online-meeting toggle is
      // switched on. The real link only exists after the provider creates it,
      // so these must still behave as text and let a room name itself.
      'Google Meet',
      'Microsoft Teams Meeting',
      // A link, but not a meeting one — no reason to protect it.
      'https://maps.google.com/?q=head+office',
      'https://contoso.sharepoint.com/sites/team',
    ];
    for (final place in places) {
      test('"$place"', () => expect(isOnlineMeetingUrl(place), isFalse));
    }

    test('null', () => expect(isOnlineMeetingUrl(null), isFalse));

    test('a Teams tenant page that is not a meetup-join link', () {
      expect(isOnlineMeetingUrl('https://teams.microsoft.com/_#/apps'), isFalse);
    });
  });

  group('splitMeetingLocation', () {
    const meet = 'https://meet.google.com/abc-defg-hij';

    test('keeps a place as the place and the provider link as the link', () {
      final r = splitMeetingLocation(
        rawLocation: 'Level 3 kitchen',
        onlineMeetingUrl: meet,
      );

      expect(r.location, 'Level 3 kitchen');
      expect(r.onlineMeetingUrl, meet);
    });

    test('a meeting can have both, which is the whole point', () {
      final r = splitMeetingLocation(
        rawLocation: 'Boardroom',
        onlineMeetingUrl: meet,
      );

      expect(r.location, 'Boardroom');
      expect(r.onlineMeetingUrl, meet);
    });

    test('recovers the link from a location left by the old single-field '
        'convention, and does not echo it back as a place', () {
      final r = splitMeetingLocation(rawLocation: meet);

      expect(r.onlineMeetingUrl, meet);
      expect(r.location, isNull);
    });

    test('the provider field wins over a link sitting in the location', () {
      const authoritative = 'https://teams.microsoft.com/l/meetup-join/19%3ax/0';
      final r = splitMeetingLocation(
        rawLocation: meet,
        onlineMeetingUrl: authoritative,
      );

      expect(r.onlineMeetingUrl, authoritative);
      expect(r.location, isNull);
    });

    test('scrapes the description only as a last resort', () {
      final r = splitMeetingLocation(
        rawLocation: 'Level 3',
        description: 'Dial in at $meet if you cannot make it',
      );

      expect(r.location, 'Level 3');
      expect(r.onlineMeetingUrl, meet);
    });

    test('a description link does not override the provider field', () {
      final r = splitMeetingLocation(
        onlineMeetingUrl: meet,
        description: 'old link: https://meet.google.com/stale-link-xyz',
      );

      expect(r.onlineMeetingUrl, meet);
    });

    test('stops the scraped link at surrounding punctuation', () {
      final r = splitMeetingLocation(
        description: 'Join here: $meet (bring notes)',
      );

      expect(r.onlineMeetingUrl, meet);
    });

    test('an ordinary link in the description is not a meeting', () {
      final r = splitMeetingLocation(
        rawLocation: 'Level 3',
        description: 'Agenda at https://contoso.sharepoint.com/agenda',
      );

      expect(r.onlineMeetingUrl, isNull);
      expect(r.location, 'Level 3');
    });

    test('scrapes a Gong redirect from the description', () {
      const gong =
          'https://us-9513.join.gong.io/github/nick.bedoya/4539857616119397716';
      final r = splitMeetingLocation(description: 'Join: $gong\nThanks');

      expect(r.onlineMeetingUrl, gong);
    });

    test('a gong.io page that is not a join link is not a meeting', () {
      expect(isOnlineMeetingUrl('https://app.gong.io/call?id=1'), isFalse);
    });

    test('nothing at all', () {
      final r = splitMeetingLocation();

      expect(r.location, isNull);
      expect(r.onlineMeetingUrl, isNull);
    });

    test('blank strings are nothing, not empty values', () {
      final r = splitMeetingLocation(rawLocation: '   ', onlineMeetingUrl: '');

      expect(r.location, isNull);
      expect(r.onlineMeetingUrl, isNull);
    });
  });

  group('onlineMeetingPlatformName', () {
    test('Teams', () {
      expect(
        onlineMeetingPlatformName(
            'https://teams.microsoft.com/l/meetup-join/19%3ax/0'),
        'Microsoft Teams',
      );
    });
    test('Meet', () {
      expect(onlineMeetingPlatformName('https://meet.google.com/abc'),
          'Google Meet');
    });
    test('Zoom', () {
      expect(onlineMeetingPlatformName('https://acme.zoom.us/j/1'), 'Zoom');
    });
    test('Nextcloud Talk, as a NightMail Server links it', () {
      expect(
          onlineMeetingPlatformName(
              'https://sharpblue.com.au/cloud/call/abc123xy'),
          'Nextcloud Talk');
      expect(
          onlineMeetingPlatformName(
              'https://cloud.example.com/index.php/call/k2j9x7q4'),
          'Nextcloud Talk');
    });
    test('anything else is still named, never shown as a raw URL', () {
      expect(onlineMeetingPlatformName('https://example.com/room/1'),
          'Online meeting');
    });
  });

  group('teamsAppJoinUrl', () {
    const join = 'https://teams.microsoft.com/l/meetup-join/'
        '19%3ameeting_NjE2ZTk4%40thread.v2/0'
        '?context=%7b%22Tid%22%3a%22abc%22%2c%22Oid%22%3a%22def%22%7d';

    test('carries the path and query over byte-for-byte', () {
      expect(
        teamsAppJoinUrl(join),
        'msteams:/l/meetup-join/19%3ameeting_NjE2ZTk4%40thread.v2/0'
        '?context=%7b%22Tid%22%3a%22abc%22%2c%22Oid%22%3a%22def%22%7d',
      );
    });

    test('uses the msteams scheme with no authority', () {
      final uri = Uri.parse(teamsAppJoinUrl(join)!);
      expect(uri.scheme, 'msteams');
      expect(uri.hasAuthority, isFalse);
    });

    test('rewrites the short /meet/ link new meetings carry', () {
      expect(
        teamsAppJoinUrl(
          'https://teams.microsoft.com/meet/2581234567890?p=AbCdEf123',
        ),
        'msteams:/meet/2581234567890?p=AbCdEf123',
      );
    });

    test('tolerates surrounding whitespace', () {
      expect(teamsAppJoinUrl('  $join  '), isNotNull);
    });

    test('leaves everything else on the web', () {
      expect(teamsAppJoinUrl('https://teams.live.com/meet/9312345'), isNull);
      expect(teamsAppJoinUrl('https://meet.google.com/abc-defg-hij'), isNull);
      expect(teamsAppJoinUrl('https://acme.zoom.us/j/1234567890'), isNull);
      expect(teamsAppJoinUrl('https://teams.microsoft.com/'), isNull);
      expect(teamsAppJoinUrl('https://teams.microsoft.com/meeting/x'), isNull);
      expect(
        teamsAppJoinUrl('https://evil.example/teams.microsoft.com/l/x'),
        isNull,
      );
    });
  });

  group('slackAppHuddleUrl', () {
    test('a huddle link becomes slack://join-huddle, which starts or joins it '
        'in the app', () {
      expect(slackAppHuddleUrl('https://app.slack.com/huddle/T0123ABCD/D07XYZ'),
          'slack://join-huddle?team=T0123ABCD&id=D07XYZ');
      expect(slackAppHuddleUrl(' https://app.slack.com/huddle/T1/C9/ '),
          'slack://join-huddle?team=T1&id=C9');
    });

    test('anything else is left on the web', () {
      for (final url in [
        'https://app.slack.com/client/T1/C9',
        'https://evil.example/huddle/T1/C9',
        'https://app.slack.com/huddle/T1',
        'https://app.slack.com/huddle/T1/C9?x=1',
        'https://teams.microsoft.com/l/call/0/0?users=a@b.c',
      ]) {
        expect(slackAppHuddleUrl(url), isNull, reason: url);
      }
    });
  });
}
