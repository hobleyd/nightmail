# Limits (Settings › General)

The user's own sentences — "No email on weekends", "Don't send after 6pm",
"No meetings before 9am" — parsed into checks run **at the moment of the
action**, not when something was drafted. Not to be confused with Settings ›
Rules, which are server-side mail rules ([mail-rules.md](mail-rules.md)).
Idea from opendawn's `shared/rules.ts`.

- **Parser:** `ActionLimit.parse` (`lib/domain/entities/action_limit.dart`).
  A sentence must open with a negation (never / no / don't / avoid), name
  exactly one action (sending *or* meetings/booking), and carry a day set,
  one before/after clock, or both. An ambiguous clock ("after five", "after
  5", "before 8:30") is **not recognised** — say am/pm, or 24-hour past noon
  or with a leading zero. Settings refuses an unrecognised sentence at
  entry, so every listed limit is enforced; there is no "model guidance"
  tier as opendawn has.
- **Comparison:** local time, to the minute. "Before 9am" blocks 08:59,
  allows 09:00; "after 17:30" blocks 17:31 on. An event is judged by its
  start; an all-day event only by its date (clock bounds skip it).
- **Storage:** `AppSettings.loadActionLimits` — one sentence per line in the
  `action_limits` file, re-read at every check, because compose, the event
  editor and the commitments pane run in other isolates than Settings.
- **Where it is checked:**
  - Compose Send (`_clearedByLimits` in `compose_dialog.dart`): a dialog
    names the limit; **Send Anyway** stays — it is the user's own message and
    the AI never presses Send. The HTML editor is hidden around the dialog
    (platform view).
  - Event editor save (`event_edit_dialog.dart`): only for a new event or an
    edit that moved the start/all-day; **Save Anyway** stays.
  - The commitments agent's `schedule_block`: **refused outright** with the
    limit named, since that agent books without asking; the limits are also
    listed in its system prompt so it plans around them.
- Not checked: Gmail/Graph scheduled sends from other clients, RSVPs, the
  Commitments pane's manual scheduling.
