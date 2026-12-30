# Email List

How the email list groups threads across folders, decides which message heads a thread, labels rows from other folders, reports junk and phishing, and guards against the account-switch race. See [../../../../CLAUDE.md](../../../../CLAUDE.md) for architecture-wide rules and [../folder_list/CLAUDE.md](../folder_list/CLAUDE.md) for the folder panel's own guard.

## A Folder Listing Expands Its Threads Across Folders

Both providers return a thread's copies from *other* folders alongside the folder
page — that is what puts the Sent replies `EmailConversation.anchor` reads in
reach. Deleted Items/Junk (Graph `_expansionExcludedFolderIds`) and TRASH/SPAM
(Gmail `excludeLabels`) are excluded, or a deleted message comes back on every
refresh: a delete *moves* it, so it keeps its `conversationId` and gets a **new
id** the outbox's pending-op and tombstone reconciliation cannot recognise.

**Graph's exclusion is in the request, not in the merge.** The expansion filter
carries `parentFolderId ne '<id>'` for each excluded folder, because Graph does
not encode a folder id consistently: `/mailFolders/deleteditems` answered one
mailbox with an `AQMk…` id while its messages carried `AAMk…` in
`parentFolderId`, so a string comparison on the client kept nothing out and a
Drafts listing filled with the Deleted Items copies of the threads its drafts
answered. The merge still compares client-side as a second line, and the
per-conversation fallback retries without the clause if a tenant refuses it.
**A lookup that cannot resolve both folders skips the expansion for that
listing** rather than expanding with a partial clause: the lookup runs beside
the page's own request and is the first thing a 429 burst takes, and a page
expanded without the Deleted Items clause hands back that folder's copy of
every thread on it, each under an id no tombstone knows. The listing goes out
without its cross-folder rows once and the next one retries the lookup.

**A thread that loses its last in-folder row to reconciliation loses its
expansion rows too** (`dropThreadsLeftOutsideFolder`, called from both the
repository's and the poller's `_reconcileAgainstPendingOps`). The expansion is
decided on the server's page, *before* the tombstones are applied, and Exchange
Online answers a listing from a replica seconds behind a move — so the page
still named the moved message under its old id, the expansion fetched its
thread, and the copy in the destination came back under the **new id** a Graph
move assigns, which the drain deliberately does not tombstone (it is the
message's new home). Observed on Office 365 as a moved message that vanished,
came back labelled with its destination, and vanished at the next sync. The
drop is limited to threads that lost a row *that was in this folder* and have
no sibling left here: moving one message of a thread whose others stay keeps
its new copy beside them, a Gmail thread listed with no message in the folder is
left alone, and a folder id that does not compare equal to the rows' (see the
encoding note above) makes it a no-op rather than a mass hide.

**A move re-files the cached row into its destination at once**, so opening
that folder shows the message before the drain or a listing catches up — and
reconciliation spares it there (Gmail keeps the id) and keeps it in a page
that does not list it yet. A delete does the same into the trash. See "A move
is a removal from every folder but its destination" in
[`../mail_poller/CLAUDE.md`](../mail_poller/CLAUDE.md).

**A load shows the cache inside its coverage** — see "A Folder's Cache Is
Replaced a Window at a Time" below. What used to live here (keep only the
cached rows older than the fresh page) is now the cache's own window replace,
and the list is read back from the cache after every fresh page.

The whole page is cached under the folder being listed, expansion rows
included — so a `cached_emails` row is *one message as seen in one folder*, and
`folderId` is in its primary key. Without it an `insertOrReplace` moved the row,
and listing any folder emptied every other folder's cache of the mail they
shared a thread with. `CacheMembershipRepairService` files misplaced rows back
once per account, reading each one's own folder out of its payload.

**The copies disagree about attachment metadata, so a read of "this message"
has to pick the richest one.** Attachments ride on the list row (they are part
of `Email.props`; see `_listJson`), and a list/poll fetch carries none — Gmail
lists with `format=metadata`, which has no payload parts at all — so a folder
re-listed since the message was last opened in full holds a copy with an empty
attachment list beside copies that have one. `_anyCachedRow` used to take
whichever row the engine returned first, on the premise that the copies
differed only in read state; a morning INBOX listing adding a second, thinner
copy was then enough to drop a message's attachments out of the reading pane
and the paperclip off its row, while another folder's copy still held them. It
now orders on the `has_attachments` column, and `cacheEmails` writes that
column from the payload it actually stored rather than from the thin fetch, so
a copy whose attachments were carried over ranks above one that never had any.
Nothing self-heals it: a lean row carries the *current* parse stamp, so
`hasStaleAttachmentParse` is false, and `getEmail` short-circuits on the cache
rather than refetching.

`BodyPrefetchService` writes through `upgradeCachedEmailBody`, never
`cacheEmails`: its write lands a round-trip after its "still cached?" check, on
the message the user is most likely reading, so only a present-row-only write
inside one transaction can refuse to resurrect a delete that landed meanwhile.
It upgrades every folder's copy and files no new one — a body belongs to the
message, and taking a folder there was a second way to re-file a row.

**A folder listing must never read a body.** Bodies and inline image bytes live
in `cached_email_details`, keyed by message rather than folder, because
`getCachedEmails` decrypts every row it returns and those fields are all of the
bytes — one real Sent folder cost 2.4 s of AES on the UI isolate before painting.
Attachment *metadata* stays on the list row: it is in `Email.props`, so serving it
empty makes every IMAP folder compare unequal to its own cache on every poll.

**The expansion asks per chunk, not per thread.** Graph takes one
`conversationId in (…)` request per 15 ids, so a page costs 2 requests rather
than 25; Gmail has no multi-thread get, so it is bounded to 8 in flight instead.
25 at once is enough for either provider to throttle, and a 429 buys a second or
more of `RetryInterceptor` backoff.

## A Folder's Cache Is Replaced a Window at a Time

Every first-page listing used to *replace the folder's whole cache* with that
page (`replaceFolder: true`, from the list's load and refresh and from the
poller's Inbox and watched-folder syncs). So a folder never held more than a
page: rows the user had scrolled to were gone at the next poll, and opening a
folder always meant scrolling and waiting on the network again. Now a listed
page replaces only the **window** of the folder it answers for
(`ListingWindow`, `domain/entities/folder_listing.dart`), and the rows outside
it stay.

- **A window is dated by threads.** Each thread on the page is dated by its
  newest row (any folder's copy the listing carried), and the window starts at
  the oldest of those. That is Gmail's order exactly (threads by latest
  message) and a slightly *newer* bound than Graph's (messages by their own
  date, where a Sent reply can be newer), which is the safe direction: a
  narrower window replaces less.
- **Only the server's listed count says a page was short**
  (`ListedPage.listedCount`: messages on Graph and IMAP, threads on Gmail). A
  short page means the folder ends inside it, so everything older is dropped.
  Read from the rows, a Gmail page of 25 threads with two that sit wholly in
  Trash looked short, and would have wiped the folder below it. Without a
  count the rule is generous (25 own messages *or* 25 threads is full).
- **The window is the server's page, not the reconciled one.** Reconciliation
  puts back a moved message the server has not listed yet. It can be years old,
  and counting it would stretch the window over everything since.
- **A thread that straddles the window's edge is left alone.** A
  date-ordered page carries whole threads (Graph's and Gmail's expansion), and
  may not list a straddling thread at all: a Graph thread's recent Sent reply
  sits in the top page's date range while its listed message is pages down.
  Deleting it there dropped the reply from every older thread answered since,
  and nothing below the top ever put it back. The cost is that a stale row of
  a long thread can linger until the monthly re-check (below).
- **IMAP keeps the old paging** (`ListingWindow.dateOrdered`,
  `listingIsDateOrdered`). It lists by UID, the order mail arrived *in that
  mailbox*, so an Archive filled by moves has years-old mail at the top. A
  page's dates then say nothing about what it covers: a coverage built from
  them claimed years the cache had never seen, and Load More continued from
  below them, skipping everything between. An IMAP top page therefore replaces
  the whole folder, a later page only adds, no coverage is kept, and the
  offline backfill has nothing to walk there.

**Coverage** (`FolderCoverage`, table `folder_coverages`) records how far down
the cache vouches for the folder: every message from `coveredFrom` to now, or
all of it once `complete`. The local datasource moves it in the same
transaction as the write:

- A top page that reached the end makes the folder complete.
- A top page that **joins onto** the cached rows keeps the coverage below it.
  Joining means a row the server listed inside the window was already cached.
- A top page that does not join (more new mail than a page, in a folder
  nothing listed meanwhile) vouches only for itself. The older rows stay
  cached but are no longer shown as the folder's continuation, or the
  unlisted stretch between would be hidden for good.
- A page further down extends the coverage only if its window reaches the
  edge. An empty one ends the folder (only the coverage hears that; nothing is
  deleted on an empty answer), and one emptied by reconciliation extends it to
  its own start.

**The list reads the cache, a window of threads at a time**
(`getCachedWindow`, 100 threads). Opening a folder paints the top window
inside the coverage. After the fresh page lands, the list is read back from
the cache the repository has just written (the write is awaited for a
windowed page), so the load and the next repaint cannot disagree. Load More
reads the next cache window first: no network, no wait. Past the cache it
continues the server listing **from the coverage's edge**, never from the
oldest row on screen. Rows under the edge can be islands (a moved message
filed under its destination at once), and continuing from one would skip
everything between it and the edge. The cutoff is held fixed for the whole
scroll, with an offset into that listing (`GetEmailsParams.olderThan`, `skip`):
Gmail dates a thread by its latest message, so a long thread with an old
message heads every "older than" query, and re-deriving the cutoff from each
page stalls on them. A repaint reads down to the oldest thread on screen and
no further, so it neither shrinks the list nor decrypts the whole folder each
poll.

**Settings > General > *Keep opened folders offline*** (`FolderBackfillService`,
off by default) walks each folder with a coverage (the folders the user has
opened, plus the Inbox) down to its last message, a page at a time. Each page
goes through `EmailRepository.syncFolderPage`, so it is reconciled and written
over its window like Load More's. The walk's cutoff, offset and last window are
persisted per folder (`FolderWalk`), so it survives a restart. Once a folder is
complete, it is **re-walked from the top every 30 days**. That is the only
thing that drops a message deleted or moved elsewhere deep in a folder, since
no listing near the top ever sees one. Pacing is per provider: Gmail one page
per 30 s (~2,000 units a minute, a third of the quota; see
[`docs/claude/gmail-quota.md`](../../../../docs/claude/gmail-quota.md)) and
Graph one per 4 s; IMAP folders keep no coverage, so there is nothing to walk.
Main window only.

Everything that reads a folder's cache whole had to stop, because with the
backfill a folder can hold years of mail and every row read is decrypted on the
UI isolate. The poller's watched-folder sync, the Commitments scan and the
superseded-invite tidy-up all read the newest threads only.

## A Sent Reply Reaches Its Thread by a Re-Listing, Never by the Poll

A reply sent from the compose window used to sit invisible in its thread
until the user pressed Refresh. Two things combined, and both are
load-bearing for the fix:

- **The poll cannot bring the copy in.** Both providers' Inbox sync is a
  folder-scoped delta — Graph's `/mailFolders/inbox/messages/delta`, Gmail's
  history reduced to the `INBOX` label — and the reply's copy lives in Sent,
  so neither ever writes it to the Inbox's cache, and a repaint from that
  cache cannot show it. The expansion rows that put a thread's Sent copies
  beside the message they answered only ever arrive on a full folder listing
  (`getEmails`), which is what the manual Refresh does. (A non-Inbox folder on
  screen *is* re-listed by `_syncWatchedFolder` every cycle, so there the
  reply appeared within a poll interval; the Inbox never did.)
- **Nothing told the main window a message had gone.** The compose window is
  a separate engine (see [`lib/core/platform/CLAUDE.md`](../../../core/platform/CLAUDE.md)).
  Its only signal to the main window was the drafts-refresh relay's
  `notifyDraftChanged`, raised when the server draft is deleted — which is
  *before* `ComposeSubmitted` is dispatched, so the refresh it causes lists
  the thread without the reply, and only when a draft had been autosaved.

`MailSentChannel` (`presentation/pages/mail_sent_channel.dart`) is the fix: a
`WindowMethodChannel` the compose window invokes on `ComposeSent`, carrying
the thread id and the send time, and awaits — bounded — before it closes,
since the close tears its engine down. The main window turns it into
`EmailListMessageSent`; on a phone, where compose runs in the main window,
the reading pane's `onSent` callback dispatches the same event.

`_onMessageSent` is a network refresh, plus one retry, and the retry's rule
is what keeps it under the Gmail quota:

- **Gmail needs one listing.** `messages.send` is synchronous and the copy is
  in the thread by the time the compose window hears back.
- **Graph may need two.** `/reply` is a 202 — the Sent Items copy is filed a
  moment later, or the next listing is answered from a replica behind it (the
  same shape as the move-tombstone note in the poller's doc) — so the folder
  is listed once more after `_sentCopySettleDelay`.
- **The retry runs only when the thread is known and shows no copy.**
  `_showsSentCopy` looks for a row of that thread *from the account's own
  address* dated at or after the send, less `_sentCopyClockSkew` for this
  machine's clock against the server's stamp. A from-less row is a draft and
  never counts. A new message has no thread on screen to join, so it gets the
  one listing. Every listing is 1,010 units on Gmail
  ([`docs/claude/gmail-quota.md`](../../../../docs/claude/gmail-quota.md)), so
  "list until it shows" was never an option.

**A refresh keeps the threads the user has open.** `_onRefreshRequested` used
to build a fresh `EmailListLoaded` and so dropped `expandedConversationIds`
— every Refresh collapsed every thread, and the automatic one here would
have collapsed the thread the reply had just joined, hiding the very row it
was fetched for. It now carries the prior state's set across; an id that no
longer resolves to a thread on screen is simply unused.

## A Gmail Thread Can Be In a Folder When None of Its Messages Is

A Gmail folder listing is `GET /users/me/threads?labelIds=<folder>` — it asks
for **threads** the label applies to and then shows every message of each one.
So a thread can sit in the Inbox with not one of its messages carrying `INBOX`.
Real mailboxes reach that state: a move that reached some messages and not
others, a filter, a label edit from another client.

Every folder-scoped action is per *message* (`Email.isInFolder`, off the raw
label list the parser stamps into `folderIds`). In that state none of them
qualifies, so `_onEmailsMoved` used to hit `if (idsToMove.isEmpty) return;` —
**no request, no error, no change on screen**, and the thread back on the next
listing. Pressing Move did nothing, forever, and looked like nothing had been
pressed.

`ConversationFolderDatasource.removeConversationFromFolder` is the fallback:
`threads/{id}/modify`, which writes the *conversation's* own label state — the
thing the listing reads and the thing a loop over `messages/{id}/modify` cannot
touch, since each of those would be a no-op here.

Four things are load-bearing:

- **Removal only, never an add.** The thread endpoint reaches the copies in
  Sent, and dropping a destination label on those is exactly what
  `Email.isMovableFrom`'s Sent guard exists to prevent. So the fallback cannot
  *file* a thread, only take it out of here — `destinationFolderId` is not
  honoured. In practice a thread that gets stuck like this has usually been
  moved already and the labels are right; the listing is all that is wrong.
- **`UnsupportedFailure` is not a failure to report.** Graph and IMAP file a
  message in exactly one folder and have no thread-level membership, so there
  the empty `idsToMove` really does mean "this selection is other-folder
  context" and the old silent return is correct. A distinct failure type is what
  lets the bloc tell that apart from a move that genuinely broke.
- **Network-first, deliberately not in the outbox.** Every pending op is keyed by
  *message* id, and a Gmail thread id is routinely also the id of the thread's
  first message (`19f8c30ceaff85df` is both) — a queued op here would be in reach
  of the drain's id-remapping for that message. Offline it fails and says so,
  which is honest: there is nothing about a repaired thread to show
  optimistically.
- **It acts before touching the list**, unlike the per-message path either side
  of it. There is no optimistic removal to make, and pulling rows out only to
  put them back on the `UnsupportedFailure` every non-Gmail account returns would
  flicker the list on the common case.

**A drag has to be thread-scoped for any of this to be reached.** The folder
panel's drop target passes the `conversationId` the dragged row carried. A
conversation header always has one. A *top-level* single row is a one-message
thread and now carries one too — but a **child** row inside an expanded thread
deliberately does not: it is an individual message, and dragging the thread's
copy in Sent out of the Inbox has to stay the no-op it is rather than filing the
whole thread away. A multi-select drag drops the `conversationId` for the same
reason — the user named specific messages.

The other thing that raises `EmailListEmailsMoved` is a touch selection's Move
button (`_moveSelected`, picking from `showMoveToFolderSheet`), and it does
**not** follow the multi-select drag. A selected thread row holds only its
anchor's id, so moving just that id left the row on screen headed by the next
message — Move apparently doing nothing. It resolves the selection with
`resolveDeleteTargets`, as Delete does, and sends each thread the way a single
header-row drag does (every message of it plus its `conversationId`, narrowed
by the bloc to what this folder holds), with any loose messages in one event of
their own. Both paths apply the same panel and badge deltas through
`applyEmailMoveCounts`.

`EmailListActionFailure` carries a `sequence` because of `props`: without it the
same failure twice in a row compares equal, the second emit is dropped, and a
user pressing the same broken button twice is told once. Same trap as
`MailPollerState`. It is a snack bar rather than `EmailListError` — the list
itself is fine, and replacing it would be a worse lie than the silence.

## A Thread Row Is Not Its Newest Message

A collapsed thread row shows its **anchor**: the newest message the user did not
send (`EmailConversation.anchor`, `email_list_conversations.dart`). Graph and
Gmail both surface a thread's copies in Sent inside a folder listing, so a
folder the user has replied in was otherwise full of rows headed by their own
replies — which tell them nothing they don't already know, and hide whoever is
waiting on them. A thread of nothing but the user's own messages (one they
started and nobody has answered, or anything seen from Sent) falls back to its
newest, because the row still has to show something.

`selfAddress` — `AccountManager.activeAccount?.emailAddress`, threaded in from
the panel — is what tells the two apart; the list only ever shows one account, so
the active one answers for every row. An **empty** from address counts as the
user's own: that is an unsent draft. Omitting `selfAddress` restores
newest-heads-everything, which is what the pure grouping tests exercise.

**Sent inverts the rule.** `isOutgoingMailFolder` (`core/utils/outgoing_folder.dart`)
turns on `groupIntoConversations`'s `anchorOnSelf` for Sent/Drafts/Outbox, or the
expansion's Inbox copies head every row — and date every thread — with the
correspondent's message, filing a reply sent today under the date it answered.

Three consequences, none incidental:

- **Threads sort by `anchorDate`, not `latestDate`.** The row shows the anchor,
  so ordering on the thread's newest message runs the *visible* dates down the
  list out of sequence. A thread answered long after it arrived therefore sits
  where the incoming message put it, not at the top.
- **An expanded thread repeats its own anchor**, drawn in italics
  (`EmailListItem.isDuplicate`). Leaving it out would strand the reply above it
  over a gap, and the back-and-forth is the only thing the order conveys. The
  one exception is an anchor that is *also* the newest message: repeating it
  directly beneath the header it just filled is noise, so
  `expandedEmails` drops it there — which is the whole of the old `skip(1)`
  behaviour, now a special case rather than the rule.
- **The echo row carries the header's id**, so it is the same message for every
  purpose but drawing. That makes it the header's equal for selection and delete
  (`resolveDeleteTargets` keys threads off `anchor.id`), and rules three things
  out: it takes no flag/rule buttons (one `FocusNode` cannot be attached to two
  widgets), no drag or swipe wrapper (both would act on the row above), and no
  keyboard stop — `_isNavigable` skips it, or arrow-down would select what is
  already selected and bounce back to the header on the next press.

**The reading pane's swipe-between-threads walks conversations, not rows.**
`adjacentConversation` (`email_list_conversations.dart`) steps through the same
`groupIntoConversations` list the panel draws, one conversation at a time
regardless of expand/collapse state, and skips a conversation whose anchor is
the user's own message — the mobile equivalent of "never show sent emails" for
a gesture that has no folder-label row to lean on. `anchorOnSelf` has to be
threaded through from `isOutgoingMailFolder` the same way the panel's own
`_anchorOnSelf` is, or the walk both orders differently from what's on screen
and — in Sent/Drafts/Outbox — rejects every thread as "the user's own" and the
swipe goes dead.

## A Sent Row Names Who It Went To

In an outgoing folder (`isOutgoingMailFolder` again, so Sent, Drafts and
Outbox alike) every message is from the reader, and a column of their own name
tells one row from the next no better than blank space. So a row there leads
with "To: Ann, Bob…" instead (`emailListCorrespondent`,
`presentation/widgets/email_list_correspondent.dart`) — the same label the
Drafts list already fell back to for Graph's from-less unsent drafts, now the
rule rather than a fallback.

Two things here are load-bearing:

- **It is per row, not per folder** (`showsRecipients`). A Sent listing also
  carries the correspondent's replies both providers expand a thread with, and
  those rows still have to say who wrote back — "To: me" on every one of them
  would hide exactly what the reader opened the thread to see. The test is the
  same `isFromSelf` the anchor rule uses, against the same `selfAddress`; with
  no address to compare, every row in an outgoing folder is taken as the
  reader's own, which is what the folder holds.
- **A row is never blank when there is something to say.** A message with no
  one in To falls back to Cc, then to the sender, so a Bcc-only send still
  shows a name. Only a from-less draft with no recipients draws empty.

## A List Row Names Its Own Folder

A row whose message is **somewhere else** names that folder in brackets between
the sender and the date (`emailFolderLabel`,
`presentation/widgets/email_folder_label.dart`). A folder listing carries
messages from other folders — the copies in Sent and the already-filed replies
both providers expand a thread with — and this is how a reader tells those apart
from the mail that is really here.

These are load-bearing:

- **A message that is in the folder on screen gets no label at all**
  (`Email.isInFolder`). The pane already names that folder above the list, so
  labelling nearly every row of a listing with it says nothing and crowds out
  the sender. The label means *elsewhere*.
- **Only a folder listing may suppress** (`EmailListLoaded.isShowingFolder`).
  Search results and a focused thread are drawn from across the mailbox, so
  there the panel passes no current folder and every row names its own — a hit
  from Archive would otherwise be silently taken for one in whatever folder is
  still selected in the panel behind it.
- **A raw provider id is never drawn.** Gmail stamps every label a message
  carries into `folderIds` — `UNREAD` and `IMPORTANT` among them — and a Graph
  folder id means nothing to a reader. Anything that does not resolve against
  `FolderListBloc`'s tree is skipped, and a row with nothing left to resolve
  gets no brackets rather than a `Label_123`. Resolving against the tree is what
  drops the non-folder labels, for free.
- **A Gmail category resolves, and is skipped anyway** (`isGmailCategoryLabel`,
  `core/utils/gmail_category_label.dart`). `getMailFolders` turns the five
  `CATEGORY_*` ids into folders (`Category/Personal` and friends) — browsing one
  is the only way to reach an inbox tab in an app that has none — so they are
  *in* the tree, and the first-resolvable-id loop named them. `folderIds` is in
  Gmail's own order, which routinely puts `CATEGORY_PERSONAL` ahead of the label
  the message was actually filed under, so a message filed under a nested user
  label — `Vendors/Acme`, say — drew `[Personal]` and sent the reader looking in
  a folder it had never been in. A category is skipped rather than ranked last: a
  message carrying nothing else gets no brackets, because naming the category
  there is the same wrong claim with nothing on the row left to contradict it.
  The parser already keeps categories out of `parentFolderId` (`_isSystemLabel`
  lists all five), so the fallback agrees with the loop; it is guarded regardless
  so the two cannot drift. Matched by exact id, never the `CATEGORY_` prefix — a
  *user* label may be called anything, and swallowing one would be this bug in
  reverse. Note that two folders can display as "Personal" either way, since a
  Gmail label's display name is its leaf segment: `CATEGORY_PERSONAL` and a user
  label `Work/Personal` both draw as `Personal`.
- **The id→name map is held in `_EmailListPanelState`, not watched.**
  `EmailFolder.props` carries the unread counts the poller rewrites every cycle,
  so a `BlocBuilder` here would rebuild every row in the list each time a count
  moved. A listener refreshes the map only when a *name* changes.
- **The label is capped, and the cap is a fraction of the row**
  (`folderLabelMaxWidth`). The sender is the row's only flexible child, so a
  label laid out at its natural size squeezes the sender to nothing and then
  pushes the date off the end — and making the label flexible instead would
  ellipsise it while there was still room, since a Flex hands a loose child its
  share rather than what it asks for. Hence the `LayoutBuilder`: an inflexible
  child of a Row is measured against an unbounded width and cannot work its own
  share out.

## Report Phishing Tells the Provider First, Then Files as Junk

The Report-junk toolbar button is a dropdown on desktop (`ReportJunkButton`):
*Report junk* and *Report phishing*, the split Outlook's own Report button
makes. Both end with the message in Junk; phishing differs in what happens
*before* the move, and in how a failure is told.

- **Microsoft is the only provider with a report channel.** Graph's threat
  submission API (`PhishingReportDatasource`, implemented by Graph alone and
  tested for with `is`, the `ConversationFolderDatasource` precedent) is the
  same channel Outlook's Report button feeds, so the report lands in the
  tenant's Submissions portal under *User reported*. **Gmail has no API for
  the "Report phishing" its web client offers** — the Gmail API's only lever
  is the `SPAM` label — and IMAP has nothing, so for both `reportPhishing` is
  `reportJunk` under its honest name. Say so if asked; do not invent a channel
  (forwarding to a third-party address sends the user's mail somewhere they
  did not choose) — the one forward that exists is the address the user typed
  in themselves, below.
- **A Phishing Inbox replaces the provider's channel.** Settings > Accounts >
  *Phishing Inbox* (`Account.phishingInbox`, per account, empty = platform
  default) is typically an organisation's security mailbox. When it is set,
  `reportPhishing` fetches the original's raw bytes and mails them there as a
  `message/rfc822` `.eml` attachment (headers intact, which is what a security
  team traces), for every provider — Gmail and IMAP gain a real report this
  way. Microsoft's threat submission is then skipped entirely, so
  `ensurePhishingReportAccess` returns early and no `ThreatSubmission` grant is
  checked or asked for. Everything else below still holds: sent synchronously
  through `_execute` before the junk move, never queued, and a failed send
  leaves the message where it was.
- **The API is `/beta`, and its scope needs admin consent.** v1.0's
  `$metadata` carries no `threatSubmission` at all (only the older,
  admin-oriented `threatAssessmentRequests`), and `ThreatSubmission.ReadWrite`
  is marked admin-consent-required. That is why the scope is incremental
  (`MicrosoftAuthService.threatSubmissionScope`), asked for by the button on
  first use through `AccountManager.requestThreatSubmissionAccess` — an
  authorization request naming an unconsented admin scope fails outright
  (AADSTS65001), and in the base set that would break *adding an account* in
  every tenant that has not approved it. `tool/grant_threat_submission_scope.sh`
  adds the permission to the registration and grants a tenant's admin consent
  (or opens the admin-consent URL for a tenant that does not own the
  registration). Same traps as the other incremental scopes: `_refreshScopes` must re-request it once the token proves it, and
  the grant check matches whole tokens because `ThreatSubmission.Read` is a
  prefix of it.
- **Microsoft's endpoint can answer 401 to a good token**, consent granted
  and all ("Required authentication information is either missing or not
  valid for the resource"); others report the same, with no documented cause.
  The request is marked `AuthInterceptor.endpointMayRefuseKey`, so a 401 that
  survives a token refresh is a `ServerException` pointing at the Phishing
  Inbox, and does not flag the account for sign-in.
- **Submit before moving.** The junk move mints a new id on Graph, and the
  submission names the message by `messageUrl` — the id it has *now*. The
  repository submits synchronously through `_execute`, then hands over to
  `reportJunk` (outbox, tombstone, cache drop, drain) for the move itself. A
  report is therefore **online-only and never queued**: a report that cannot
  be sent is a settled failure to show, not a mutation to replay, and until it
  has gone the message stays exactly where it was. `messageUrl` is the beta
  property name; `messageUri` is v1.0's threatAssessmentRequests and is wrong
  here. The user's own mailbox is named by its directory *id* in the URL
  (`mail` may be an alias, which is not a `users/{…}` key) and by `mail` as
  the recipient; a shared mailbox is named by the address its base path
  already carries, with no `/me` lookup — `/me` would be the owner.
- **The consent prompt lives in presentation, before the event.**
  `ensurePhishingReportAccess` (shared by the list header and the reading
  pane) checks the grant and runs the dialog, then the `EmailListPhishingReported`
  event is dispatched. The repository still answers
  `PhishingReportAccessNotGranted` when the scope is missing — defence in
  depth, so a path that forgot the prompt gets a legible message rather than a
  raw 403 — and `_onPhishingReported` surfaces *every* failure as an
  `actionFailure` snack bar, where `_onJunkReported` only puts the rows back.
  A failed junk move is queued and will be retried, so the row returning says
  enough; a failed report is final, and a row silently reappearing reads as
  the button doing nothing.
- **Not from the Junk folder.** There the button stays a plain *Not junk*: the
  list handler takes the row out on the assumption the message is leaving the
  folder, which in Junk it would not be.

## A Fresh Page Warms Its Unread Bodies

A listing carries no bodies, and the poller only warms what a *sync* writes,
so the Inbox at launch, a folder or account just switched to and a manual
Refresh all put thin rows on screen that opened with a download. After a
network page lands in `_onLoadRequested` or `_onRefreshRequested` the bloc
hands its unread, body-less rows to `BodyPrefetchService` (fire-and-forget,
through the active account's datasource captured *before* the listing's await,
for the account-switch reason the repository captures its own). Unread only,
and never for Load More: the why — Gmail's per-body quota — and the service's
own ordering and cap are in
[`../mail_poller/CLAUDE.md`](../mail_poller/CLAUDE.md).

## A Task's Thread on a Phone Is a Route of Its Own

On a phone, tapping a task's linked email pushes a `thread` route (the list
narrowed by `EmailListThreadFocusRequested`) over Tasks, so Back returns to
the tasks rather than the inbox. These keep it honest:

- **Every list route shares the one `EmailListBloc`.** The inbox route under
  Tasks is narrowed too, so popping the thread route dispatches
  `EmailListThreadFocusCleared` (`_MobileLayoutState._onRoutesChanged`).
- **A clear can beat the thread.** Back while the thread is still fetching
  arrives with no focus set yet; `_onThreadFocusCleared` cancels the pending
  focus by its generation, or it lands later and narrows the inbox.
- **The reading pane goes over the thread route**, not via `_showEmailList`
  — that would `popUntil` the inbox and drop Tasks off the stack. The banner's
  X ("Back to folder") pops the thread route rather than showing a folder in it.
- **Tasks must be on the shell's navigator to get there.** A due-task
  notification used to push Tasks on the app's root navigator, above
  `HomePage`'s blocs, where the link could only show a "main window" hint; it
  now asks the shell via `HomeCubit.requestMobileTasksNav`.

## An AI Search Shows in the List as a Query, Not as Its Emails

A finished `search_emails` / `list_emails` card in the AI assistant offers
"Show N emails in list" (`agentEmailResults`, `tool_call_card.dart`). That
dispatches `EmailListResultsFocusRequested` with an `EmailListResultSet` — the
tool's *arguments*, not its emails — and the bloc re-runs the call. It is a
third narrowed view beside search and a focused thread (`focusedResults`, so
`isShowingFolder` is false), with the same banner and close as a thread:

- **It is held as a query so it refreshes like a search.** The tool result is
  JSON for the model; carrying `Email`s through the agent stream would couple
  the AI domain to the list for a snapshot that goes stale on the next poll.
  The cost is one more provider call on click, and the count on the button can
  differ from what lands if mail arrived in between.
- **A narrowed-down answer needs `show_emails`.** Asked to *find* something,
  the model searches broadly, reads a few hits with `get_email` and keeps,
  say, 3 of 40. That pick existed only in its prose, so the only button was
  the search's — all 40. The folder agent now has a `show_emails` tool it is
  told to call with the ids it settled on; its card offers the same button
  over an id set (`EmailListResultSet.ids`), which the list reads back with
  `GetEmail` one by one, newest first, dropping any that have gone. The
  card uses the ids the tool *read back*, not the ones the model sent, so a
  made-up id never reaches the list.
- **The folder and account are the turn's, not the click's.** A tool defaults
  to the folder on screen *when the turn ran*; `AgentChatCubit` stamps that and
  the active account on each `AiToolItem` (`turnFolderId`/`turnAccountId`).
  The AI chat survives an account switch, and a folder id is only meaningful
  to the account it came from (below), so a set from another account is
  refused with an `actionFailure` rather than run — and a refresh after a
  switch stands down.
- **The three narrowed views are exclusive.** Showing results clears search
  and thread focus; a search or a thread focus clears the results. Closing
  goes back to the folder (`_returnToFolder`, shared with the thread close),
  and a close that beats the results cancels them by generation, as a thread
  close does.
- **On a phone the AI panel is a route over whatever was showing** — the
  folder list, the inbox, or a task's `thread` route. Showing results pops it
  and then `_showEmailList()`s, which from a thread route pops back past Tasks
  to the inbox. The event goes a frame later: popping the thread route clears
  its focus in a post-frame callback, and that clear cancels a result set
  still in flight. The transcript lives on `AiFolderCubit` and is still there
  when the panel is reopened.

## Which Folder an Account Switch Lands On

`HomePage`'s `AccountCubit` listener owns the whole switch — it files the
outgoing folder under the account being left (`_accountShowing`) and drops the
selection; `folderToAutoSelect` restores it when the new folder list *lands*, so
the saved id is checked against real folders and falls back to the Inbox.
Nothing may select a folder at switch time: that listener clears it a beat
later, which is what made the old restore in `folder_panel.dart` a no-op.

A notification tap is a switch with a message to show at the end of it, and
the message is selected two frames after the switch — usually *before* the
new account's folders land. The rule still fires then, but the listener selects
through `HomeCubit.selectFolderBehindEmail`, which keeps `selectedEmailId`,
rather than `selectFolder`, which is the user choosing a folder and constructs
a fresh state. It used to stand down entirely while a message was open, and
that left the new account with no folder at all: an empty list under the
message, and on a phone an empty list after Back from it, until the next poll
cycle happened to reload the folders. On a phone the switch's
`requestMobileInboxNav` is also skipped in that case — the list is already
under the message, and bringing it to the top would pop the message the tap
opened. `HomeCubit.load` likewise leaves a message opened before the saved
view was read back alone, or a cold start from a tap showed last session's
calendar over it.

### A Null Folder Is the Whole Mailbox, Not No Folder

`getEmails(folderId: null)` is `/me/messages` on Graph: the newest mail of the
entire mailbox, every folder included, cached under `__DEFAULT__`. Nothing in
the app asks for that on purpose, so a null reaching a fetch is a bug that
*succeeds* — 25 rows come back and are painted into whatever folder the panel
still names, each labelled with its own folder because `currentFolderId` is
null. Observed, on a real install: an **empty Drafts folder** filled on refresh
with the last few hours of Deleted Items, Junk and filed mail, and 25 rows
under `__DEFAULT__` in the cache afterwards.

`_onRefreshRequested` used to read the folder off the loaded state alone, and a
folder with nothing cached and nothing yet fetched has none — it is
`EmailListLoading`, or `EmailListError` if the first fetch failed — so every
refresh that landed in that window (a poll, the drafts-changed channel, the
Refresh button) went mailbox-wide, and being the slower of the two fetches in
the same generation it won the screen. It now stands down while a load is
running, exactly as `_onCacheRefreshRequested` does, and otherwise takes the
folder from `_lastLoadedFolderId`, which is what that field is for.

### A Folder Id Is Only Meaningful to the Account It Came From

`AccountManager.activeAccount` flips **before** `AccountCubit` emits, so between
the switch and the `EmailListCleared` that follows it `EmailListBloc` holds one
account's folder id while the datasource, the cache key and the account id every
use case reads have already become the next account's. Anything that reuses
`currentFolderId` in that window addresses the new account with the old
account's folder.

Observed, on a real install: 22 Graph Inbox messages filed under the Gmail
label id `INBOX`, and the same 22 under the real folder id ten seconds later.
So the request evidently *succeeds* rather than erroring — which is the shape
of this that makes it quiet. `EmailRepositoryImpl.getEmails` already binds the account id and the
datasource together before its await (`email_repository_impl.dart`), which is a
different half of the same race: those two agreed here, and the folder id was
the stale one.

**Two more halves, both closed at the source (October 2026).**
`EmailRepositoryImpl.getMailFolders` bound its datasource before the walk but
read the account id *after* it — and the walk is a paged root listing plus a
`getChildFolders` wave per level, long enough on a 128-folder Graph mailbox
for a switch to land inside it (the paging in 1.37.2 is what made it long).
Observed: a Gmail account's folder cache replaced **wholesale** by the
Microsoft account's Graph tree — its panel showed the other mailbox's folders,
its Inbox id was a Graph id Gmail cannot list, and the poller synced nothing
for it until the next tree fetch happened to land without a switch. The id is
now captured with the datasource, as `getEmails` does. And
`AccountManager.switchToAccount` (likewise `cycleToNextAccount`, `addAccount`,
`updateAccount`) changed the index, *awaited* the Keychain write, and only
then rebuilt the datasources — so "read the two together" could still pair a
new id with the old datasource for the length of that write; observed as a
handful of Graph messages filed under the Gmail account in the same second as
its own listing. The rebuild now precedes the await. Neither half is
self-healing for rows already filed: the tree is replaced on the next fetch,
but a message row under a folder id its account never had is invisible rather
than removed (`pruneForeignFolderRows` is lossless, and nothing lists it).

`EmailListBloc._loadedAccountId` records the account that was active when the
folder was *chosen* — set in `_onLoadRequested`, which is the only thing that
establishes one — and `_folderBelongsToAnotherAccount` stands the refresh,
load-more, cache-repaint and the repaint's cold-start reload down until the new
account's own load arrives. Same shape as `FolderListBloc._loadedAccountId`.

Three things here are load-bearing:

- **The capture has to be at the load, not at the handler.** A handler that
  reads the active account at its own start compares the new account against
  the new account and passes — the switch happened before it ran. That version
  looks right and guards nothing.
- **`EmailListCleared` must not clear it.** That event *arrives* in the window
  this guards, so clearing there would disarm the guard for exactly as long as
  it is wanted. The next `EmailListLoadRequested` overwrites it, the same way
  `_lastLoadedFolderId` is handled.
- **The repaint is the one with a user-visible failure.** The others 404 or
  write to a key nothing reads, but `_repaintFromCache` reads the *new*
  account's cache under the *old* account's folder key — and that key can hold
  rows, because this race is what filed them there. A hit paints one mailbox's
  Inbox into a list the folder panel still names as the other's, with no network
  call to fail and nothing to report.

The rows earlier builds filed under a phantom key are cleared by
`CacheMembershipRepairService`'s second pass, once per account at launch
(`pruneForeignFolderRows`). They cannot come back — the race is closed — so this
is one-shot residue, and the pass is written to be **lossless rather than
thorough**, because the folder list it judges rows by may itself be wrong:

- **An unknown folder tree is not an empty one.** No cached folders means prune
  nothing *and do not mark the account done*, or "we could not tell" is recorded
  as "there was nothing to do" for good. The next launch, by which point a tree
  has been cached, tries again.
- **A row only goes while a known folder still lists the same message.** So the
  worst a folder list that arrived incomplete can do is leave a row behind,
  which is the thing being cleaned up — never lose a message, and never orphan a
  cached body (bodies are collected once no folder lists their message).
- **`__DEFAULT__` is a real key, not residue.** It is what a listing with no
  folder is filed under, and it is in no folder tree.

Its marker is its own sentinel (`__foreign_folder_prune__`), because an install
that has run the older membership repair has not necessarily run this.


## The Row's Flag Colours From Open Tasks

A row's flag button (desktop only) is drawn solid in the accent colour when an
open task's notes carry that message's `TaskEmailLink` marker, and in
`AppColors.notification` once the task is past due by `isTaskOverdue` — a
thread takes the most urgent of its messages' (`email_task_flag.dart`). The
source is `TasksBloc`, which holds **one list of one account**: a task filed
while another list was selected, or with the Tasks pane switched to another
list, leaves the flag plain. The reminder rows `OverdueTasksCubit` reads cover
every list but carry no email id, so they cannot answer this; the list watches
that cubit only so the day boundary repaints a flag red.

## Keyboard and Range Selection Never Open What They Pass Over

The list's selection lives in `EmailListPanel`, not the bloc. On the desktop:
Up/Down opens the neighbouring row; **Shift** with an arrow or a click selects
from an anchor to that row; **Cmd** (Ctrl off the Mac) with an arrow moves a
cursor without changing the selection; **Space** — or Cmd-click — adds or
removes the cursor's row; **Escape** drops the multi-selection. The arithmetic
is in `email_list_selection.dart`.

- **Extending never calls `onEmailSelected`.** Opening a message marks it read,
  so a Shift-arrow through twenty rows would mark twenty read. The cursor is
  therefore separate from the open message (`_cursorId`) and takes the
  selection border from it while a multi-selection is up.
- **The anchor stays put; the range is recomputed, not added to.** Every Shift
  move selects `base ∪ anchor..cursor`, so stepping back shrinks the range and
  a second Shift-click replaces the first one's. `base` is what a Cmd-click or
  Space had picked when it set the anchor, so a range never eats earlier picks.
  The old Shift-click added to the set and moved its anchor on every click.
- **Anchor and cursor are ids, never indexes.** The poller inserts rows at the
  top and expanding a thread inserts them in the middle; an index then names a
  different message. Outside a multi-selection both fall back to
  `selectedEmailId`, so a reading-pane swipe or a notification tap can't leave
  a stale anchor behind.
- **A Cmd-click or Cmd-arrow starts from the open message**, not from nothing:
  the old Cmd-click selected only the clicked row, and a delete then quietly
  left out the message the user was looking at.
- **Rows scroll into view with `showOnScreen`** through `_rowContexts`, a
  registry of built rows. A row that was never built (the user scrolled far
  away with the wheel and then pressed an arrow) is brought near first by an
  estimate from its position in the list, because rows vary in height.

## A Selection Forwards as Attachments; on a Phone It Also Moves

Long-pressing a row on a phone puts the list into selection mode, and the
header then trades its Compose button for **Forward** and **Move**. Compose has
nothing to do with the rows picked, and these two are what a selection is for.
A desktop selection (Shift/Cmd-click) adds **Forward** *beside* Compose and no
Move — the desktop moves by dragging onto the folder panel. A message that is
merely open gets neither, on either platform: the header's own `hasSelection`
covers it for Delete and Junk, and is deliberately not the trigger here.

- **Forward attaches each message's raw source as `<subject>.eml`**
  (`GetRawEmailBytes` → `EmailRepository.getRawEmailBytes`, which all three
  providers implement) in a new message, `ComposeMode.newEmail`, not
  `forward`: that mode is the provider's forward-one-message endpoint and
  needs an `originalEmail`. The parts go out as `message/rfc822`, named
  explicitly because `LocalAttachment.mimeTypeFromName` has no `.eml` entry
  and an octet-stream part is offered as a download rather than opened as a
  message. On Gmail and IMAP that type also routes the part through
  `addLocalAttachment` (`mime_attachment_builder.dart`) as its own source
  text: enough_mail's `addBinary` base64-encodes it but writes no
  Content-Transfer-Encoding on a `message/*` part, which arrived as an
  attachment no client could open. Graph takes it as a `fileAttachment`.
  Fetches run four at a time (`gatherForwardAttachments`,
  `forward_as_attachment.dart`) and are **all or nothing**: a forward quietly
  missing a message the user picked is worse than one that says it could not
  be made.
- **Where the fetch runs differs by platform.** On a phone the list fetches
  first, with a spinner on the button, and compose opens only once everything
  arrived (`initialAttachments`). The desktop compose window is a separate
  engine built from JSON arguments (see
  [`lib/core/platform/CLAUDE.md`](../../../core/platform/CLAUDE.md)), so the
  bytes cannot ride along: the list opens it at once with only ids and subjects
  (`forwardAsAttachments`, `ComposeWindowApp.forwardedMessagesToJson`), and
  `ComposeForm` fetches them itself through its own engine's `GetRawEmailBytes`,
  showing an "Attaching…" chip meanwhile and a failure in its notice strip.
  **Send waits for that fetch**, and if it fails *while* Send is waiting the
  send is held so the user sees why first; a failure already shown is theirs to
  send past. The desktop keeps the selection afterwards, the phone clears it.
- **Forward takes a thread row as its anchor message alone**; Move takes the
  whole thread, as Delete does (see above). Forwarding every message of a long
  thread is rarely what was meant, and its replies quote one another anyway.

