# NightMail — Claude Code Guide

## Architecture

Clean Architecture, 4 layers. Never bypass layers.

```
core/       — Failure, UseCase, Exception types
domain/     — Entities, Repository interfaces, Use cases
data/       — Models, Datasources, Repository impls
presentation/ — BLoCs/Cubits, Pages, Widgets
```

- DI via `get_it` (`sl<T>()` in `injection_container.dart`)
- Error handling: `fpdart` `Either<Failure, T>` (not `dartz`)
- State: `flutter_bloc`
- Bundle IDs: always `au.com.sharpblue` prefix (never `com.sharpblue`)
- An `AuthException` from a token refresh means "replace these credentials": it
  flags the account for re-auth and makes `AuthBloc` discard the token. Offline
  is a `NetworkException` — see `infrastructure/auth/token_refresh_error.dart`

## Building

```bash
flutter pub get
flutter build macos --debug
flutter run
```

Always `flutter clean` after changing entitlements or code signing settings.

Runtime diagnostics: every window tees `debugPrint` into `diagnostics.log` in
the app data directory (`~/.nightmail` on macOS; rotates to `.1` at 512 KB).
Read it before asking for a repro — `lib/core/diagnostics/diagnostic_log.dart`.

## Subsystem Notes

The rest of this repo's accumulated "why" lives in `CLAUDE.md`/`.md` files next
to the code they describe, not here — each one only needs to be read while
you're actually working in that area. **Read the relevant file before touching
that subsystem**; it holds the incident history and constraints a generic pass
would re-break.

### Native / Desktop

- [`macos/CLAUDE.md`](macos/CLAUDE.md) — native platform channels, TCC
  (Contacts) permissions, code-signing for permission dialogs
- [`ios/CLAUDE.md`](ios/CLAUDE.md) — App Store requirements: privacy
  manifest and usage strings, launch screen, the Xcode-automatic /
  CI-manual signing split, iPad as the desktop layout
- [`lib/core/platform/CLAUDE.md`](lib/core/platform/CLAUDE.md) —
  `desktop_multi_window` sub-windows, the FFI-plugin isolate hazard, window
  bounds persistence, the Linux runner's EGL shim and vendored sub-window
  plugins

### Auth

- [`lib/infrastructure/auth/CLAUDE.md`](lib/infrastructure/auth/CLAUDE.md) —
  Gmail's Chrome-based and Microsoft's default-browser loopback sign-in on
  macOS, the OAuth `state` check both
  providers share, Graph accounts on a NightMail Server (per-account
  `GraphEndpoints`, `/.well-known/nightware`), the web build opening on its
  server's Keycloak sign-in (`NIGHTWARE_SERVER`) instead of the chooser

### Mail Data & Rendering

- [`lib/data/database/CLAUDE.md`](lib/data/database/CLAUDE.md) — why the
  sqlite cache database is never explicitly closed
- [`docs/claude/message-parsing.md`](docs/claude/message-parsing.md) —
  parsing fetched messages off the UI isolate, multipart body assembly
- [`docs/claude/attachments-and-previews.md`](docs/claude/attachments-and-previews.md)
  — previewing an attached `.eml`/Outlook `itemAttachment`/Markdown file in
  place
- [`docs/claude/webviews.md`](docs/claude/webviews.md) — reading-pane and
  compose-editor webviews: CSP, remote-image blocking, linkification, focus
  handling, HTML sanitisation, format-as-you-type (`- `, `1. `, `*bold*`),
  compose tables (right-click row/column menu, column resize)
- [`docs/claude/body-links.md`](docs/claude/body-links.md) — `mailto:` and
  cloud-document link handling in a message body
- [`docs/claude/cloud-attachments.md`](docs/claude/cloud-attachments.md) —
  the compose paperclip menu: Attach/Link from Cloud across Microsoft 365,
  NightMail Server and Google Drive, the incremental share scopes, and the
  send-time check that recipients can open a linked file
- [`docs/claude/imap.md`](docs/claude/imap.md) — serialising IMAP commands
  through one connection/mailbox selection
- [`docs/claude/imap-spam.md`](docs/claude/imap-spam.md) — the IMAP
  Bayesian filter (trained per folder, keyed to survive moves), the Junk
  Screener that moves new Inbox mail at ≥ 0.9 (filter or Triage model), and
  the `$Junk`/`$NotJunk` keywords
- [`docs/claude/gmail-quota.md`](docs/claude/gmail-quota.md) — what every
  Gmail request costs against the 6,000 units/minute per-user quota, and the
  rules that keep the poller, folder list and search under it

### Mail List & Folders

- [`lib/presentation/blocs/email_list/CLAUDE.md`](lib/presentation/blocs/email_list/CLAUDE.md)
  — thread grouping across folders, which message heads a thread, folder
  labels on list rows, the account-switch race, keyboard/Shift/Cmd selection,
  the cache replaced a window at a time (coverage, Load More from the cache)
  and Settings > General > Keep opened folders offline
- [`lib/presentation/blocs/folder_list/CLAUDE.md`](lib/presentation/blocs/folder_list/CLAUDE.md)
  — optimistic unread counts, cache-freeze recovery, folder
  create/move/delete/empty
- [`lib/presentation/blocs/mail_poller/CLAUDE.md`](lib/presentation/blocs/mail_poller/CLAUDE.md)
  — which folders a poll cycle syncs, delta-cursor rules

### Calendar & Reminders

- [`lib/infrastructure/calendar/CLAUDE.md`](lib/infrastructure/calendar/CLAUDE.md)
  — meeting-invite banners, forwarding, Gmail RSVPs, the offline calendar
  cache, room booking, Google's organizer/guest-notification quirks
- [`lib/infrastructure/notifications/CLAUDE.md`](lib/infrastructure/notifications/CLAUDE.md)
  — the overdue-tasks badge, the OS notification-scheduling budget, the
  meeting-reminders dialog

### Features

- [`docs/claude/out-of-office.md`](docs/claude/out-of-office.md) — Settings
  > Out of Office, across Microsoft Graph and Gmail
- [`docs/claude/mail-rules.md`](docs/claude/mail-rules.md) — Settings >
  Rules: Graph `messageRules` as the standard, Gmail filters as label
  arithmetic, why a rule with unmodelled parts opens view-only, and IMAP
  rules NightMail runs itself (never from UID 0, claim before acting)
- [`docs/claude/ai-subsystem.md`](docs/claude/ai-subsystem.md) — deliberate
  Clean-Architecture deviations in the AI compose/inference slice; the
  System One (typed decision) wire and the Laya-MLX bridge
- [`docs/claude/commitments.md`](docs/claude/commitments.md) — the
  Commitments pane: how a System One model lifts "I owe / they owe me /
  needs action" out of cached mail, the scan budget, auto-resolution rules
- [`docs/claude/chat.md`](docs/claude/chat.md) — the Chat pane and window:
  Teams chats and channels over Graph on Microsoft 365 and NightMail Server
  (Talk), Google Chat on Workspace accounts, Slack workspaces (one internal
  app each, PKCE, `slack:{team}` chat ids, never the email re-auth path),
  the pane's system dropdown and unread list, the in-app video player (no
  plugin: the platform webview, Teams streamed), the encrypted cache and per-provider
  deltas, colleagues-only people, the two-step
  Microsoft consent (channels need admin approval), polling, and search
  without a server route on Nightware and Google
- [`docs/claude/limits.md`](docs/claude/limits.md) — Settings > General >
  Limits: the user's "No email on weekends" sentences parsed into checks at
  Send, event save and the commitments agent's `schedule_block`
- [`docs/claude/share-target.md`](docs/claude/share-target.md) — NightMail
  in the phone's share sheet: the pulled share channel, Android's intent
  handling, the iOS Share Extension and its App Group
- [`lib/infrastructure/update/CLAUDE.md`](lib/infrastructure/update/CLAUDE.md)
  — in-app update mechanism (macOS/Windows/Android/Linux snap)
- [`lib/infrastructure/contacts/CLAUDE.md`](lib/infrastructure/contacts/CLAUDE.md)
  — local-only recipient typeahead, daily contact sync
