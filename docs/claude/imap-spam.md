# IMAP Spam: the Local Filter and the Junk Screener

IMAP has no "report spam" a client can rely on, so an IMAP account's spam
handling is NightMail's own: a per-account naive Bayes filter
(`core/spam/bayesian_spam_filter.dart`, behind `SpamFilterRepository`), shared
between devices through the `SPAMDB` mailbox (`SpamDbSyncService`), and the
`JunkScreener` (`infrastructure/spam/`) that acts on it. Gmail and Graph use
their providers' own filters and never touch any of this. See
[../../CLAUDE.md](../../CLAUDE.md) for the layer rules.

## Training: by the folder a message is in, keyed so a move cannot fool it

- **Report junk / phishing** trains spam and **Not junk** trains ham. Each
  one overrules an earlier verdict on the same message, taking its counts back
  out.
- **Every folder listing** (`TrainSpamFilterParams.fromListing` →
  `learnFromListing`) learns each message by *its own* folder: Junk is spam,
  Trash teaches nothing (deleted is not the same as unwanted), and everything
  else is ham unless the message is already trained on either side. A listing
  never undoes a report.
- **Messages are keyed by sender, subject and INTERNALDATE**
  (`SpamFilterRepositoryImpl.keyFor`), never by id. An IMAP id is
  `mailbox:uid`, so it changes with every move.

**The December 2026 bug.** Training used to be "everything listed is ham",
deduplicated by id. A message reported as junk got a new id in Junk, so the
next time Junk was opened it was trained straight back as ham. On the
woodgatebeach account the filter held 38 Junk-folder messages as ham against
28 spam reports in total: Report junk was being undone, so nothing was ever
flagged. The id set from before keys existed (`trainedIds`) is kept read-only
(`isLegacyTrained`). A legacy id seen again in a Junk listing (or reported
now) is moved from ham to spam once, which repairs the old state as Junk is
browsed.

The pink row tint (`classifyEmails`, 0.85) is only a hint, and is never
drawn on mail already in Junk, where it would only repeat the folder name.

## The Junk Screener moves new Inbox mail

`JunkScreener.run` is called by `MailPollerCubit` straight after the IMAP
rules: main window only, inside the account's connection gate, and with
the same "a run that changed the Inbox forces the re-list" flag. The rules get
first pick. A message is moved with the app's own `reportJunk` (so it is
tagged `$Junk`) when:

- the filter gives **P(spam) ≥ 0.9** and has learnt at least 20 of each side
  (naive Bayes is wildly overconfident on a few samples); or
- **Triage** is routed to a System One model (Settings › AI), the filter was
  not already sure, and the model's `spamQuestion` answers **≥ 0.9**. At most
  20 model calls per cycle. A failed call leaves the rest of the run to the
  filter alone.

It never moves mail **from the account itself**, or mail the filter knows as
**good** (`SpamVerdict.knownAsHam`). Rescuing a message with Not junk
therefore sticks. Without that check the rescued copy arrives in the Inbox
under a new UID, looks new, and would be screened straight back.

Progress follows `LocalMailRuleRunner`'s rules, in its own file
(`MailRuleStore.junkScreenProgress`): it never starts from 0, and a missing or
corrupt file or a changed UIDVALIDITY starts after the newest message. It also
pauses while the account is a migration target. Unlike the rules, a message
is passed only *after* it is dealt with: a move made twice is harmless, a
move skipped is spam left in the Inbox. Bodies are read with `peekEmail`
(`BODY.PEEK[]`), so screening marks nothing read.

Every decision is one `[JunkScreen]` line in `diagnostics.log`: the id, the
filter's P with its spam/ham counts, the triage P and the outcome. No text.
Read those lines before changing the threshold.

## Telling the server

`reportJunk` / `notJunk` store the RFC 5788 keywords `$Junk` / `$NotJunk`
before copying, so the copy carries them. Servers with learning filters
(Dovecot + imapsieve, Fastmail, Stalwart) train on those. This is
best-effort: a server that keeps no keywords answers NO and the move goes
ahead anyway. Whether the woodgatebeach host learns from it at all is up to
the host. Server-side filtering is the only thing that stops spam while
NightMail is closed.
