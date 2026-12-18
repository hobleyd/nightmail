import 'package:flutter_test/flutter_test.dart';
import 'package:nightmail/domain/entities/contact_suggestion.dart';
import 'package:nightmail/domain/usecases/resolve_recipient_names.dart';

/// A stand-in for `SearchContacts`: substring match on the name, already
/// ordered the way the real search would rank it (the list order).
ContactSearch _searchOver(List<ContactSuggestion> directory) =>
    (String query) async {
      final q = query.toLowerCase();
      return [
        for (final s in directory)
          if ((s.name ?? '').toLowerCase().contains(q) ||
              s.address.toLowerCase().contains(q))
            s,
      ];
    };

void main() {
  const useCase = ResolveRecipientNames();

  const directory = [
    ContactSuggestion(address: 'alice.moreton@acme.com.au', name: 'Alice Moreton'),
    ContactSuggestion(
      address: 'matthew.brennan@acme.com.au',
      name: 'Matthew Brennan',
    ),
    ContactSuggestion(
      address: 'samuel.whitlock@acme.com.au',
      name: 'Samuel Whitlock',
    ),
    ContactSuggestion(
      address: 'michael.odf@acme.com.au',
      name: "Michael O’Donnell-Fraser",
    ),
    ContactSuggestion(address: 'jo.kingsley@acme.com.au', name: 'Jo Kingsley'),
    ContactSuggestion(address: 'jo.king@acme.com.au', name: 'Jo King'),
    ContactSuggestion(
      address: 'gerard.c@acme.com.au',
      name: 'Castellano, Gerard',
    ),
    ContactSuggestion(address: 'matt.fisher@example.com', name: 'Matt Fisher'),
    ContactSuggestion(address: 'noname@acme.com.au'),
  ];

  group('ResolveRecipientNames.splitLines', () {
    test('splits on any line ending, trims, drops blanks', () {
      expect(ResolveRecipientNames.splitLines('  a \r\nb\n\n c\rd\n'), [
        'a',
        'b',
        'c',
        'd',
      ]);
    });
  });

  group('ResolveRecipientNames', () {
    Future<List<RecipientResolution>> resolve(List<String> lines) =>
        useCase(lines: lines, search: _searchOver(directory));

    test('an exact name becomes the directory entry, in input order', () async {
      final r = await resolve(['Alice Moreton', 'Matt Fisher']);
      expect(r.map((x) => x.recipient), [
        'Alice Moreton <alice.moreton@acme.com.au>',
        'Matt Fisher <matt.fisher@example.com>',
      ]);
      expect(r.every((x) => !x.isUnresolved), isTrue);
    });

    test('ignores case, quotes and word order', () async {
      final r = await resolve([
        'alice MORETON',
        "Michael O'Donnell-Fraser",
        'Gerard castellano',
      ]);
      expect(r.map((x) => x.match?.address), [
        'alice.moreton@acme.com.au',
        'michael.odf@acme.com.au',
        'gerard.c@acme.com.au',
      ]);
    });

    test('a shortened first name is found via the surname search', () async {
      final r = await resolve(['Matt Brennan', 'Sam Whitlock']);
      expect(r.map((x) => x.match?.address), [
        'matthew.brennan@acme.com.au',
        'samuel.whitlock@acme.com.au',
      ]);
    });

    test('an exact name beats a longer name it merely prefixes', () async {
      // The search returns Kingsley first; exact wins regardless.
      final r = await resolve(['Jo King']);
      expect(r.single.match?.address, 'jo.king@acme.com.au');
    });

    test('a line with an address is passed through untouched', () async {
      final r = await resolve([
        'someone@example.com',
        'Named Person <named@example.com>',
      ]);
      expect(r.map((x) => x.recipient), [
        'someone@example.com',
        'Named Person <named@example.com>',
      ]);
      expect(r.every((x) => !x.isUnresolved), isTrue);
    });

    test('an unknown name is kept as typed and flagged', () async {
      final r = await resolve(['Nobody Here']);
      expect(r.single.recipient, 'Nobody Here');
      expect(r.single.isUnresolved, isTrue);
    });

    test('a shared surname alone is not a match', () async {
      // The surname search for "King" returns both Jos; neither begins with
      // "Peter", so nothing is taken rather than the wrong person.
      final r = await resolve(['Peter King']);
      expect(r.single.isUnresolved, isTrue);
    });

    test('never matches a bare address on a name lookup', () async {
      final r = await resolve(['noname']);
      expect(r.single.isUnresolved, isTrue);
    });
  });
}
