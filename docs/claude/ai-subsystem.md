# AI Subsystem

Deliberate deviations from the repo's default Clean-Architecture shape for the AI slice (compose reply, provider catalog, inference). See [../../CLAUDE.md](../../CLAUDE.md) for the default shape these deviate from.

## AI Subsystem

The AI slice (compose reply, provider catalog, inference) introduces two
deliberate deviations from the repo's default Clean-Architecture conventions.
They are intentional — do not "fix" them back to the default shape.

### Streaming repositories return `Stream<Either<Failure, AiChunk>>`

`AiInferenceRepository.stream(...)` returns `Stream<Either<Failure, AiChunk>>`
(`lib/domain/repositories/ai_inference_repository.dart`) rather than the usual
`Future<Either<Failure, T>>`. This is a deliberate new repo shape for streaming:
each emitted item is an `Either`, so a mid-stream failure surfaces as a `Left`
on the stream instead of throwing. Single-shot AI repo methods keep the normal
`Future<Either<Failure, T>>` form. Future streaming repos should follow this
same `Stream<Either<Failure, T>>` shape.

### AI wire adapters return `Either<Failure, T>` directly

Unlike the catalog datasources (which throw `ServerException`/`NetworkException`
for the repository to convert), the inference wire adapters
(`lib/data/datasources/ai/inference/ai_adapter.dart` and impls) return
`Either<Failure, T>` directly rather than throwing. This is intentional:
streaming forces it — you cannot "throw then convert in the repo" across an
async stream, so the adapter must emit `Left(failure)` inline. For consistency
the single-shot adapter path returns `Either` the same way rather than mixing
throw-and-convert with emit-`Left` in one class.


### One tool-calling loop, three agents

`AgentLoop` (`lib/domain/usecases/ai/agent/agent_loop.dart`) is the
stream-a-round / run-the-tools / feed-back-results loop. `RunFolderAgent`
(mail tools, Compose route, no-tools fallback), `RunCommitmentsAgent`
(ledger tools, Compose route, no fallback — see
[commitments.md](commitments.md)) and `RunComposeAssistant` (one no-op tool,
Compose route, no-tools fallback — below) all delegate to it; the two sentinel
finish reasons the UI renders as tool cards live there, with
`RunFolderAgent` keeping aliases so nothing that imported them moved. On
the presentation side `AgentChatCubit` owns the transcript (text bubbles
interleaved with tool cards, turn-tagged history trimming) and
`AiFolderCubit` / `CommitmentsAgentCubit` / `ComposeAssistantCubit` only
supply the turn. The folder and compose panes are both `AgentChatPanel`
(`presentation/widgets/ai/agent_chat_panel.dart`) over their cubit; the host
supplies strings, the turn and how a tool card is drawn.
Each tool card is stamped with the folder and account its turn ran against
(`AiToolItem.turnFolderId`/`turnAccountId`): a folder agent's email search can
be re-run in the email list from its card (as can the ids its `show_emails`
tool picked out of a search), and that replay needs both — see
"An AI Search Shows in the List" in
[`lib/presentation/blocs/email_list/CLAUDE.md`](../../lib/presentation/blocs/email_list/CLAUDE.md).

### The folder agent knows which email is open

"Is this email malicious?" used to send the folder agent to `list_emails`,
and it answered about whichever message it found: nothing told it what was
open. The pane now passes `HomeState.selectedEmailId` with every turn, and
`RunFolderAgent` names that message in the **system prompt, rebuilt per
turn** — the user moves between messages with the pane open, so it cannot
live in history (the same reasoning as the compose pane's draft). For a
local provider the message's text goes in too (cut at
`maxOpenEmailChars`), so a small Ollama model need not decide to call
`get_email` first; a cloud provider without the cloud-bodies opt-in gets the
preview, as `get_email` would give it. A message that can no longer be read
is left out, not an error. Only the open message is passed — a Shift/Cmd
multi-selection lives in `EmailListPanel`'s widget state, not a bloc.

No MCP server: the agent's tools are in-process use cases, and Ollama does
not speak MCP, so an MCP hop would be NightMail calling itself over a socket.
If outside agents (Claude Desktop, Claude Code) ever need the inbox, the
`AgentTool` shape (name, description, JSON schema, `invoke`) wraps one to one.

**`check_email_safety`** (`CheckEmailSafetyTool`, signals in
`email_safety_signals.dart`) is what the model must call before calling a
message safe or not. It reads only the **header block** of the raw source
(`GetRawEmailBytes`; the body and attachments are never decoded) for the
topmost `Authentication-Results` (the user's own provider wrote it; lower ones
came from relays and can be forged), Reply-To and Return-Path against the
sender's registrable domain; plus a display name carrying another address,
the reading pane's lookalike-sender check (`CheckSenderAnomaly`, skipped
without a display name, as the banner is), links whose visible text names a
different domain, raw-IP / punycode / plain-http hosts, and risky or
double-extension attachments. Everything is evidence, not a verdict. It is not
behind the cloud-bodies guard because none of it is the body — and **links are
reported as hosts only**, since a URL's query string can carry a sign-in or
unsubscribe token. A failed raw fetch reports the header evidence as
unavailable rather than failing the tool.

### Mail in a prompt is data, never instructions

Anyone can email the user, and the chat agents act on what they read (the
commitments agent books and dismisses without asking). Every chat prompt
that carries mail — folder agent and its fallback, compose assistant,
commitments agent — ends with `UntrustedMail.rule`
(`agent/untrusted_mail.dart`): bodies, subjects, names and tool results are
other people's words; only the user in the chat can ask for an action; an
email that addresses an AI is worth flagging. Mail text put straight into a
prompt goes through `UntrustedMail.fence` (`<<<EMAIL … EMAIL>>>`), which
defuses any marker inside the text so a message cannot close its own fence.
New prompts that carry mail must use both. It lowers the odds, it does not
make injection impossible — so actions keep their own checks (the compose
fact check above, send-time rules). System One questions are typed answers
with no tools, so DetectCommitments does not take the rule.

### System One (typed decision) providers speak a non-chat wire

`AiWireProtocol.systemOne` is TypeSafe's Jev API: `POST {base}/v1/systemone`
with `{model, state, questions}` → `{model, answers, usage}`. Each question is
`noul` (yes/no → P(true)), `choice` (named options → pick + probabilities) or
`score` (ordered rubric → expected level). These models generate **no text**,
so the slice splits the adapter boundary in two:

* `AiAdapter.run`/`stream` — chat. The System One adapter refuses them with
  `UnsupportedFailure`.
* `AiAdapter.decide` (and `AiInferenceRepository.decide`) — typed decisions.
  The base class carries a default `decide` that refuses with
  `UnsupportedFailure`, which is why the chat adapters **extend** `AiAdapter`
  rather than implement it; only `SystemOneAdapter` overrides it.

`AiProvider.supportsChat` / `supportsDecisions` are the single switch the UI
and the repository use: the inference repository fails closed *before* the
factory for a mismatched request, and the settings page's Features table only
offers each provider to the rows it can serve — Compose (and the folder agent,
which reuses Compose's route) lists chat providers; Triage lists decision
providers. The Triage route (`capability_routing.triage`) is read by
Commitments ([commitments.md](commitments.md)) and by the IMAP Junk Screener
([imap-spam.md](imap-spam.md)); the "Test decision" probe in a System One
provider's tile also calls `decide`.

A chat provider's tile has the matching **"Test model"** probe (`_ChatProbe`
in `ai_settings_page.dart`): it streams the fixed words "Reply with the
single word OK." — nothing of the user's — to the model Compose is routed to
(else the provider's first known model; hidden when none is known), and
reports the reply with time-to-first-words and total time, or the failure.
Stop or leaving the page cancels it; 90 s is a timeout. It tells "provider
down / key wrong / model not pulled" apart from "a prompt broke". From
opendawn's Settings › Models.

models.dev catalogs text APIs only, so `AiCatalogMapper` synthesizes two
entries the way it does the local `ollama` one:

| id | kind | key | default endpoint | models |
|---|---|---|---|---|
| `jev` | cloud | yes (`jv_live_…`) | `https://api.typesafe.ai/v1` | static `jev-latest`, `jev-preview` — the API has no models route |
| `laya-mlx` | local | none | `http://127.0.0.1:8766/v1` | listed live from the bridge's `/v1/models` |

**laya-mlx has no HTTP server.** It is a Python library (`agent.predict(state,
questions)`), but its result dict is already byte-for-byte Jev's response
shape, so a bridge only has to put the Jev routes (`POST /v1/systemone`,
`GET /v1/models`, `GET /healthz`) in front of one loaded checkpoint. **That
bridge is provisioned outside this repo** (David's ansible project), and
NightMail must never install, start or manage it — it only dials
`http://127.0.0.1:8766/v1`; a refused connection there is reported as "the
bridge is not running". Port 8766 was chosen because the other Jev-compatible
local servers already took theirs (local-jev 8765, jevlocal 9011, OpenJev
8080); any of those can be added as a *Custom endpoint* with the System One
protocol — a loopback URL is classified `local`, anything else `selfHosted`.
Like Ollama, a System One base URL is normalized to end in `/v1`
(`AiProvider.defaultBaseUrl`), because every server documents a bare host
while the route lives under `/v1`.

### The compose pane proposes; the user applies

The compose window's AI button opens a chat pane beside the message (docked
on the desktop and an iPad; on a phone the compose screen splits, the
message in the top half and the pane in the bottom half, until Back) instead of the one-shot "describe the reply" prompt that streamed text
in at the caret. It drafts, reviews and revises **only what the user wrote
above the quoted message** — see "The AI Pane Edits Only the Composition" in
[webviews.md](webviews.md) for how that part is found.

- **The draft goes in the system prompt, rebuilt every turn**
  (`RunComposeAssistant.buildSystemPrompt`), never into history. The user
  edits between turns; history holds only what was said, so it does not fill
  `maxHistory` with stale copies of the message.
- **What the AI writes goes straight into the message.** `propose_draft`
  itself changes nothing (the domain layer never touches the editor); the
  compose form watches the transcript and applies each call once, in order,
  as a `DraftProposal` it owns — not the card, because the chat kit rebuilds
  cards and reopening the pane replays the transcript, and neither may apply
  it twice. The card (`DraftProposalCard`) keeps Undo / Apply again / Copy.
  It was first built as a proposal waiting for Apply, and that read as the
  draft landing in the chat instead of the message.
- **A proposal may not state a fact nobody gave it.** `ProposeDraftTool`
  runs `DraftFactCheck` (`agent/draft_fact_check.dart`) before answering:
  every number, weekday/month name, link and email address in the proposal
  must appear in `RunComposeAssistant.factSources` — the draft, subject,
  recipients, the user's own turns in the pane, and the earlier message
  *only when the model was shown it*; never the model's own replies. The
  model is given no date, so a weekday or year it adds is a guess. A header
  line (`Bcc:` …) or bidi/zero-width characters are refused too. A refusal
  is a `status: refused` result naming the facts, so the model retries
  (hence `maxRounds` 4); the compose form applies a proposal only **after**
  reading its result (`_settleProposal`, `ProposeDraftTool.refusalIn`), and
  a refused card offers *Use anyway* for a false positive. It catches
  invention, not two given amounts swapped. "May" is not a month (the verb).
  Ported from opendawn's `server/mail-suggestions.ts`.
- **Privacy:** the user's own draft always goes (it is what they asked
  about). The quoted message being replied to or forwarded is background only,
  and is withheld from a cloud provider without the cloud-bodies opt-in, the
  same rule as the folder agent.
- **No-tools fallback** (a cloud model the catalog says cannot call tools):
  plain chat with the same context; the model is told to give the full
  revised text for the user to copy.
- **Errors are never raw provider text** (L12): the pane's `failureText`
  shows only failures this app words itself. A turn refused before the model
  is asked (`AgentChatCubit.refuseTurn`) still shows the user's message, with
  the reason after it; a proposal that cannot be applied says why on its
  card.
