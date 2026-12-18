# Mail Poller

Which folders a poll cycle syncs, and the delta-cursor rules behind it. See [../../../../CLAUDE.md](../../../../CLAUDE.md) for architecture-wide rules.

## The Poll Syncs the Folder On Screen, Not Just the Inbox

`HomePage` tells `MailPollerCubit.setWatchedFolder` which folder is showing; the
cycle syncs that as well as the Inbox and publishes the folders it wrote as
`MailPollerState.syncedFolderIds`. A repaint from cache is only valid for a
folder in that set — HomePage goes to the network for anything else, because the
poll wrote nothing there. Every account's cache is refreshed, not just the active
one. Adding a field to `MailPollerState` means adding it to `props`, or `emit`
drops the change.

Both page writes (the Inbox page after a count change, and the watched folder)
replace only the page's **window** of the folder's cache, judged on the
server's page and its listed count. They never replace the whole folder: that
threw away every row the user had scrolled to, every cycle. The watched-folder
sync reads only the top of the folder's cache (twice the page, in threads) to
compare against, not all of it. See "A Folder's Cache Is Replaced a Window at a
Time" in [`../email_list/CLAUDE.md`](../email_list/CLAUDE.md).

The watched folder is compared against the Inbox id the poller *remembers*
(`_inboxIds`), because a quiet delta fetches no folders — and `_samePage` matches
by id on what a row shows, since the two sides differ in order and in how much
of each message they carry.

A **delta cursor is a one-shot receipt**: save it only after the page it
acknowledges has been applied, or a failed write loses those changes for good.
400/404/410 from the server and a `DeltaResyncRequiredException` from the
datasource (a Graph walk that ended without a delta link, a Gmail history
range too large to replay) clear it, as does any three consecutive failures —
nothing else in the app ever clears one, and the table is persistent.
`MailDeltaDatasource` is the provider-neutral interface (Graph delta link, Gmail
`historyId`); both store their cursor under the `'inbox'` key.

**A status-less `ServerException` is a failure, not a reset.** It used to be
read as "no delta link", but it is also what a failure *before the request is
sent* looks like: at wake from sleep the keychain is still locked, the token
read in `AuthInterceptor.onRequest` throws, Dio wraps that as an error with no
response, and every datasource maps it to `ServerException(null): Unknown
server error`. Every account's cursor was dropped on every wake (the
diagnostics log showed four `delta token rejected (status null)` lines per
wake), and each was followed by a bootstrap — whose window of new mail was, at
the time, the one sync that never warmed its bodies. The morning's unread mail
therefore downloaded on click. The reset signal is now its own type, and a
null status joins the three-strike streak.

**Not every delta item is a message.** Graph answers a read-state or flag change
with the id and the changed property alone; parsed as a message it becomes a
blank, epoch-dated row that *replaces* the real one. Those arrive as
`MailDeltaResult.fieldUpdates` and are applied to the cached row in place
(`updateCachedEmailFields`), never through `cacheEmails`.

**A just-set read state is answered from `RecentMutationStore`, not from the
row.** A message read on Office 365 went read → unread → read: `markAsRead`
writes the row and drains at once, but every list writer — `getEmail`,
`getEmails`, the poller's watched-folder sync — reconciles, *then* encrypts,
*then* writes, unordered against it, so a fetch that resolved a moment before
the click passes reconciliation (nothing pending yet) and lands its stale
`isRead:false` on top of the user's. The next poll's server copy used to paper
over it. Ordering the writers is not on the table (the poller's window is a
25-row decrypt-and-encrypt, every cycle), so
`EmailLocalDatasourceImpl.updateEmailReadStatusInCache` records the value the
user set and every cache read (`getCachedEmails`, `getCachedEmailById`)
overlays it for the store's 30 s window — long enough for the drain and the
next fetch to bring the server's copy. Pinning the *cached* value instead was
tried first and pinned the stale write: read → unread → stuck.

The same store carries the 30 s removal tombstone, and **the tombstone is
armed twice**: by the repository as it queues the op, and again by
`OutboxDrainService` the moment the server acknowledges the delete/move/junk
(or drops a delete on 404). The drain can take longer than the tombstone to
reach the server — it waits for connectivity, chains behind the calendar drain
and any drain in flight, and a throttled Graph move sits out `Retry-After` up
to five times — and while the op is queued the pending-ops set keeps the id
out; the window nothing covers is the one *after* dequeue, which the
enqueue-time tombstone had often already left. Exchange Online then answered
the next listing from a replica behind the move, the row came back, and the
following delta took it away again. The tests that cover this move the clock
between enqueue and drain (`outbox_drain_service_test.dart`); a test that
records the tombstone and feeds a stale snapshot without advancing time only
proves the window the doc describes, not the one the code runs. Both
reconciliation paths (`EmailRepositoryImpl._reconcileAgainstPendingOps`,
`MailPollerCubit._pendingMutations` behind the watched-folder sync, the delta
upserts and `_applyFieldUpdates`) read both namespaces alongside the pending
ops — a folder listing that resolves after the op is dequeued would otherwise
be *returned* to the bloc with the stale value even though the cache read
would have corrected it.

**A move is a removal from every folder but its destination**
(`PendingRemovals`, `infrastructure/sync/pending_removals.dart`, shared by both
paths). `EmailRepositoryImpl.moveEmail` re-files the cached row under the
destination the moment the user drops it — body and inline images with it — so
opening that folder shows the message before any network listing; it used to
*delete* the row, which also left the drain's `_remapIfNeeded` rename nothing
to rename, so the destination showed its stale cache until a refresh.
Several things then threatened the re-filed row, all handled in reconciliation:

- **Its own tombstone.** Gmail keeps the id across a move, so a folder-blind
  tombstone dropped the message from the destination's listing — and the
  folder-replacing write took the row with it. Tombstones (queued op payload,
  and the store's `recordRemoval(destinationFolderId:)`) carry where the move
  went; `tombstonedFor(folderId)` spares that one folder.
- **A listing that does not name it yet** — the move still queued, a Graph
  replica behind it, or IMAP, whose drain cannot learn the destination UID.
  The first page *replaces* the folder's rows, so `withArrivals` puts the
  cached copy back into a page that lacks it. Only on a replacing listing
  (`keepArrivals`: the repository's skip-0 unfiltered page, the poller's
  watched-folder and Inbox syncs) — a load-more page would repeat rows. The
  drain records the id the server says the move landed under (Graph's minted
  one, Gmail's unchanged one) as an *arrival* (`recordArrival`), never as a
  removal, so the renamed row survives a lagging replica the same way.
- **The Gmail history stream's "moved out".** It deletes the row by id, from
  every folder — the destination copy included, since the id survived the
  move. The delta loop skips an id `PendingRemovals.isArriving`.

**A delete is a move to the trash, and is cached as one.** It used to drop
the row, so a message deleted by mistake was missing from Trash until a network
listing caught up. `EmailRepositoryImpl.deleteEmail` now re-files it into the
trash it finds in the cached folder list (Gmail's `TRASH`; a "Deleted Items" /
"Trash" / "Deleted Messages" folder elsewhere) and queues the delete with
`destinationFolderId`, which makes it an arrival there exactly like a move. The
drain then renames the row to the id Graph mints (`deleteEmail` answers it, as
`moveEmail` does), so a restore queued behind it is sent with a live id. It
falls back to dropping the row when the trash cannot be named locally (a
localised Graph name — no network lookup, a delete must work offline), when
the message is not cached, or when it is deleted *from* the trash (IMAP
expunges it there). "Already in the trash" means cached under the trash *and
nowhere else* — read from the rows' folder column, since Graph spells Deleted
Items `AQMk…` in the folder list and `AAMk…` on its messages, and "nowhere
else" because a Trash listing caches the threads it expands under Trash too.
That rule is also why the reading pane raises `EmailListGhostRemoved` after its
own delete: `EmailListEmailDeleted` deletes again, and the second delete found
the message only in Trash and dropped it.

**An arrival is only an id known to exist in the destination**: a queued
move's, or one the drain recorded. Never a recent removal's own id — on IMAP
the drain learns no destination UID, so counting the acknowledged
`INBOX:123` as an arrival put it beside the real `Archive:456` on every
listing for 30 s. The IMAP row therefore keeps the source's `mailbox:uid`
until the destination is next listed, which replaces it; opening the folder
does that within seconds.

**A quiet delta still sets the envelope flag** (`accountsWithNewMail`, the
account switcher's dot) from the count the cubit holds. It used to be set only
by a delta that carried changes, so an account whose unread mail predated its
cursor — the count primed from cache at launch, nothing new since — showed no
dot until something reached its Inbox. Whether it happened depended on whether
mail had arrived since the last run, which is why it looked unreproducible.

Failures are reported on `lastPollAt`/`lastPollErrors`, including the
offline skip. A silent `catch (_)` here is how a deterministic failure came to
look like a quiet mailbox for the life of an install.

## A NightMail Server Says When to Poll

A server that publishes `changesUrl` in its discovery document (nightware ADR
0007) holds a Server-Sent Events stream open per account: `ready` once it has
read where the mailbox stands, `changed` with the areas that moved (`mail`,
`calendar`), `end` when it closes. `ChangeStreamService`
(`infrastructure/sync/`) keeps one connection per such account — a shared
mailbox watches its own address (`?mailbox=`) through its owner's server and
token — and the cycle calls `watch(accounts)` at its top, main window only, the
same way it restarts IMAP IDLE. A `mail` or `ready` signal runs `_poll()`; a
`calendar` or `ready` one refreshes that account in `CalendarCacheSyncService`.

Four rules keep it honest:

- **A signal is only a reason to sync sooner.** It carries no ids; the cycle
  syncs exactly as it would on the timer, and the timer keeps running. A server
  with no stream, a dropped connection, or a failed reconnect costs latency,
  never correctness.
- **`ready` polls.** A change between the last cycle and the stream reading its
  baseline is never signalled, so every (re)connection is a sync. The server
  ends a stream 30 s before the token expires (and after 30 min at most), so
  that is one extra cycle every quarter-hour or so.
- **A signal mid-cycle is queued, not dropped.** `_poll()` returns at once while
  `_polling`, and the cycle in progress may already have read past the change,
  so `_pollAgain` runs one more cycle when it ends (however many signals came).
- **Reconnects never spin.** A stream that reached `ready` and closed is the
  server's normal lifecycle and reconnects after 1 s — the `AuthInterceptor`
  refreshes a token within 5 min of expiry, so the reconnect carries a fresh
  one. One that failed before `ready` (404 nothing to watch, 429 too many
  streams, a refused token) backs off 2 s doubling to 2 min. Dio's
  `receiveTimeout` covers only the headers, so `ChangeStreamDatasource` closes
  a connection silent for 75 s (the server writes at least every 25 s): that is
  how a half-open connection after sleep is noticed.

## Bodies Are Warmed Wherever a Page Lands

A list or delta fetch carries no body on any provider, so a row cached from
one opens with a round-trip the first time (`EmailRepositoryImpl.getEmail`
only trusts a cached row whose body is non-empty). `BodyPrefetchService`
closes that gap by fetching full copies in the background through the same
single-message `getEmail` the tap would run, and every path that puts thin
rows in front of the user hands it the page:

- the delta branch, with the cycle's upserts;
- a **bootstrap**, with the window it cached — this was the one sync that did
  not, "for fear of the page budget", and every cursor reset lands here;
- the Gmail/IMAP count-change re-page and a changed watched folder (active
  account only);
- `EmailListBloc`, with the **unread** rows of a page it listed from the
  network — the Inbox at launch, the folder or account just switched to, a
  manual Refresh. The poller never sees those pages. Unread only because on
  Gmail every body is a `messages.get` at 20 units on top of the page's 1,010,
  and a user flipping folders would spend 400 more on each one's read mail.

The service takes a batch of at most 20 **unread first, newest first**, not in
list order: a Graph delta page is not sorted by date, and the newest unread
message could sit behind twenty read ones and miss the cap. It is also the
first fetch to start, which is what closes the window between a new arrival
repainting the list and its body landing. Every batch writes one
`[BodyPrefetch] <account>: warmed N of M …` line to the diagnostics log; a
report of "it downloaded on click" is checked against those lines before
anything else. A second batch for an account already running one is dropped,
not queued — the next sync re-supplies whatever is still thin.

## A Gmail Folder Is Re-Read as an Index, Not as a Page

The watched-folder sync used to call `getEmails` every cycle: for Gmail that is
`threads.list` plus one `threads.get` per thread, 1,010 quota units for 25
threads, every 30 s — a third of the account's 6,000 units/minute on a folder
where nothing had happened (see [`docs/claude/gmail-quota.md`](../../../../docs/claude/gmail-quota.md)).
A provider that implements `ThreadIndexDatasource` (Gmail only) is read as an
**index** instead — each thread's id and the `historyId` of its last change,
10 units — and `_watchedPageFromIndex` fetches only the threads whose stamp
moved since `_watchedIndex` last saw the folder, taking the rest from the
folder's cache. A quiet cycle costs the index and nothing else.

Three rules keep that honest:

- **The index is a receipt, like a delta cursor.** `_watchedIndex` is written
  only after `cacheEmails` has landed; remembered before the write, a failed
  write would read as a quiet folder until something else moved a thread.
- **An unchanged thread is trusted even when the cache holds no rows for it.**
  A thread whose every message is in Trash is still listed under its label
  and parses to no rows; fetching it again because it is "missing" would cost
  40 units a cycle for the thirty days Trash keeps it. Only an *empty* folder
  cache — cleared by a recovery, or never written — refetches everything, and
  the unchanged-index shortcut is skipped for the same reason.
- **A thread that was fetched and came back empty is reported empty**, not
  patched from the cache: that is how a trashed message leaves the list.

`listThreadIndex` must not touch the datasource's page tokens — the list on
screen may be mid-way through loading more of the same folder.

## A Re-Sign-In Clears the Re-Auth Flag Now, Not at the Next Tick

`accountsNeedingReauth` is rewritten at the end of each cycle, and that used
to be the only place an account that had signed in again stopped being
flagged. The folder panel ORs this set with `AccountCubit`'s own, so the Sign
In prompt outlived a successful sign-in by up to a poll interval. The cubit
now listens to `AccountManager.authSuccesses` — which a verified interactive
sign-in fires as well as the interceptor's refreshes — and an account *it had
flagged* is unflagged at once and polled at once (`_onAuthSuccess`). An
account it had not flagged is left alone: that stream also carries every
routine hourly refresh, and polling on each of those would be a second poll
timer. A shared mailbox is flagged under its own id but signs in through its
owner, so the owner's success clears the mailboxes riding on it too.

## A Cycle Must Not Put Back a Read the Server Has Not Caught Up With

`_latestPolledUnread` — the per-account Inbox count behind the dock badge and
the header envelope (`accountsWithNewMail`) — is overwritten with the server's
`unreadItemCount` by every cycle that fetches folders, and that count is
routinely answered from *before* a read the user has just made: the mark-read
PATCH is still in flight when the folder fetch lands (the cycle drains the
outbox at its top, so a read made mid-cycle is not waited for), or Graph's
count simply trails it. The user read an inbox down to zero, switched
accounts, and the next cycle flagged it again; for an account that is not
active nothing but a later cycle could clear it, and
`HomePage`'s `updateBadgeFromFolders` only ever corrects the active one.

`decrementUnreadCount`/`incrementUnreadCount` now record each change with the
count the cubit held before it (`_recentUnreadChanges`, 30 s like the folder
panel's), and `_withRecentUnreadChanges` re-applies the live ones over a
fetched count **only where it still reads exactly that** — the same rule and
the same reasoning as `FolderListBloc._recentCountChanges`. The baselines
(`_baselineUnread`) keep the raw server value: they exist to detect server
change, and the user's own read reaching the server is one. The delta branch
passes `serverMoved` when the page carried new unread mail, because arrivals
that happen to equal the reads the server absorbed leave the count reading as
before. The UI sites that move this count are therefore Inbox-only
(`_markThreadRead` in `email_selection.dart`, `_applyRemovalCountChange`, mark-unread, folder
moves): a read in another folder used to be a one-cycle inaccuracy and would
now be held for the window.
