# Auth Infrastructure (OAuth)

Gmail's Chrome-based loopback sign-in on macOS, and the `state` check both OAuth flows share. See [../../../CLAUDE.md](../../../CLAUDE.md) for architecture-wide rules.

## Gmail Sign-In Opens Chrome, Not Safari

On macOS, Gmail's OAuth flow **bypasses `flutter_web_auth_2`** and runs its own
loopback server (`LoopbackAuthFlow`, `infrastructure/auth/`), handing the
authorization URL to Chrome through a native channel
(`au.com.sharpblue.nightmail/browser_launcher`).

The plugin cannot be asked to do this. Its macOS implementation is the method
channel alone — `ASWebAuthenticationSession`, which always renders in Safari's
WebKit; `useWebview: false` is inert there because its Dart loopback server is
registered for Windows and Linux only. And that server calls `launchUrl`, i.e.
the *default* browser, so it could not be pointed at Chrome either. The point is
to land in the browser the user is already signed into Google with.

These are load-bearing:

- **The redirect URI and the branch in `signIn()` must agree.** macOS is in
  `_useLoopbackRedirect` (so Google is told `http://127.0.0.1:34572`) *and* in
  `_useOwnLoopback` (so the code waits on that port). Flipping only the first
  points Google at a socket nothing is listening on, and sign-in hangs silently
  until it times out rather than failing.
- **The bind on 34572 needs no entitlement.** The app is not sandboxed in any
  build (see [`macos/CLAUDE.md`](../../../macos/CLAUDE.md) "The App Is Not
  Sandboxed"), so `Release.entitlements` deliberately carries no
  `com.apple.security.network.server`.
- **The port is closed in a `finally` and the app re-activated by hand.** An
  abandoned sign-in that left 34572 bound would fail every later attempt on
  "address already in use", and nothing brings the window back from Chrome
  otherwise — the plugin path got that from `WindowToFront`.
- **A newer sign-in takes the port over.** The `finally` only frees 34572
  once a flow ends, and an abandoned one ends at its five-minute timeout — so
  a second click inside that window failed on "address already in use" (the
  October 2026 laptop re-auth). `LoopbackAuthFlow` keeps the pending server
  per port and closes it before binding; the older flow fails with
  `SignInSupersededException`, which the sign-in buttons show nothing for.
  Completing the *older* browser tab afterwards fails on `state`, by design.

Which request on that port is the redirect is decided twice over. A request
carrying neither `code` nor `error` is answered 404 and ignored: the browser
asks for `/favicon.ico` off the back of the landing page, and completing on the
first request regardless resolves the flow with a URL carrying no authorization
code. A request carrying a `code` must also echo the `state` this flow minted,
or it is answered 400 and the sign-in fails — see below.

**Windows, Linux and Android are untouched**; Windows and Linux still use the
plugin's own loopback server and the default browser.

## Microsoft Sign-In on macOS Is a Loopback in the Default Browser

macOS Microsoft sign-in used to go through `ASWebAuthenticationSession` with the
`nightmail://` scheme. Since macOS 14.4 that session is handed to the *default*
browser whenever it claims support, and in December 2026 Firefox (162) took the
hand-off and never rendered the page: Firefox came to the front empty and
NightMail spun on the sign-in button until the plugin's timeout. Nothing in the
app can pick the browser that session uses.

So macOS Microsoft now runs `LoopbackAuthFlow` on **34571** — the port and
`http://localhost:34571` redirect Windows/Linux already use, so the Azure app
registration and the NightMail Server Keycloak client (`redirectUris` in
`nightware/deploy/keycloak/nightware-realm.json`) both accept it with no change.
It opens the **default** browser (`AuthBrowserLauncher(preferChrome: false)`):
the Chrome preference is a Google-session argument and does not apply here.

- **The redirect says `localhost`, the listener binds 127.0.0.1.** The
  registrations carry `localhost`; the plugin's Windows server has always run
  this pairing, and browsers fall back to IPv4 when `::1` refuses.
- **34571 and Gmail's 34572 must stay distinct** — `LoopbackAuthFlow`'s
  takeover is per port, so sharing one would make a Gmail sign-in cancel a
  pending Microsoft one.
- **A custom client ID (`showClientIdDialog`) must list `http://localhost`** as
  a Mobile-and-desktop redirect, as it already had to for Windows.
- iOS still uses `ASWebAuthenticationSession` with `nightmail://`.

## Both OAuth Flows Send a `state`, and Refuse a Redirect Without It

`state` (RFC 6749 §10.12) is minted per sign-in in `signIn()`, carried in the
authorization URL and checked on the way back — `oauth_state.dart` holds both
halves, and both `GmailAuthService` and `MicrosoftAuthService` use it.

PKCE already stops a code somebody else injected from being *exchanged*: the
exchange carries this client's verifier and an injected code was issued against
a different challenge. What `state` adds is the step before that — a redirect
that did not come from the authorization URL this client opened is refused
rather than acted on, and in the loopback flow it is what decides which request
on the port *is* the redirect. Before it, anything that could reach
127.0.0.1:34572 during the window could resolve the flow with its own code.

Four things here are load-bearing:

- **A missing `state` is a failure, not a skipped check.** That is the whole of
  the bypass, and it is also what keeps the request side honest: leave `state`
  out of an authorization URL and the provider echoes nothing back, so the very
  first sign-in fails loudly rather than quietly losing the defence.
- **`LoopbackAuthFlow.authenticate` takes `expectedState` as a required named
  parameter.** A nullable one reinstates "absent means skip the check" at the
  call site.
- **A mismatch fails immediately rather than waiting for the real redirect.**
  Ignoring the request and carrying on would turn any genuine mismatch — a bug
  in this file, a provider quirk — into a five-minute silent hang, which is the
  failure mode this whole section otherwise exists to avoid. The attack traded
  away is somebody who can already reach the port cancelling a sign-in, which
  gains them nothing.
- **An `error` response is let through unchecked.** `state` protects the code;
  an error carries nothing to spend, and requiring one there would turn a
  legible `access_denied` into a mismatch message.

`signIn()` checks it on *every* path, not just the loopback one: neither
`flutter_web_auth_2`'s own loopback server (Windows/Linux), nor the
`nightmail://` intercept, nor the web popup does it for us — the plugin's
server resolves on the first request carrying a code, exactly as ours used to.
The value is a local in `signIn()` rather than a field: nothing serialises
sign-ins, and a redirect may only ever be checked against the state the flow it
belongs to sent. It is never derived from the PKCE verifier, which is the secret
half of PKCE and would end up in the URL and the browser's history.

On web the redirect lands on `callback.html`, which posts `window.location.href`
verbatim over the `BroadcastChannel`, so `state` arrives with the code — both
providers answer with a query (`response_mode: query` is explicit for Microsoft,
and the default for Google's `response_type=code`), and nothing in that path
rewrites the URL.

## Gmail Never Worked on iOS or Android — the OAuth Client Type Was Wrong

Confirmed by loading the authorization URL directly and reading Google's
decoded error: the app's one Google OAuth client is **Desktop application**
type, and Google removed custom-scheme redirect support from Desktop-type
clients in 2022 (`Error 400: invalid_request`, citing the "secure response
handling" policy, echoing back the exact `redirect_uri` sent). This was never
platform-specific breakage — mobile Gmail sign-in had no working path before
this was diagnosed, since `_effectiveRedirectUri` falls through to the raw
`redirectUri` (`nightmail://google-auth-callback`) on every platform except
the loopback ones (macOS, Windows, Linux — see above).

The fix needed two more OAuth clients in the same GCP project, not just
different builds of the same client:

- **iOS-type client** (Bundle ID `au.com.sharpblue.nightmail`) — but a bare
  scheme is *still* rejected even under this client type. Google requires a
  custom-scheme redirect to be reverse-DNS shaped: a period in the scheme, and
  a single-slash path (`scheme:/path`, not `scheme://path`). The iOS console
  form has no redirect-URI field to fill in either way; Google validates the
  shape, not a registered list.
- **Android-type client** (package name + SHA-1 fingerprint, one client per
  keystore since Console takes a single fingerprint each) — Google also
  disables custom URI scheme redirects **by default** for newly-created
  Android clients; it has to be turned back on under the client's Advanced
  settings. That alone was not enough, though: verified directly against the
  real client that Android enforces the *same* reverse-DNS shape requirement
  as iOS — the bare `nightmail://google-auth-callback` still got
  `invalid_request` with the custom-URI-scheme setting on, and only
  `au.com.sharpblue.nightmail:/google-auth-callback` was accepted. So
  `AppConfig.gmailRedirectUri` (`lib/core/config/app_config.dart`) uses the
  dotted scheme for iOS *and* Android — only the loopback desktop platforms
  keep the original `nightmail://google-auth-callback` (and they ignore this
  value entirely; see `_effectiveRedirectUri` above). Android's app-side
  wiring (`flutter_web_auth_2.CallbackActivity` in `AndroidManifest.xml`) now
  registers both schemes — `nightmail` is still Microsoft's, unaffected by any
  of this.

Neither client type is issued a client secret, and no other client type can
stand in for one on mobile either: a Desktop/Web-type client's secret is
useless here because the *redirect* is the actual blocker — Google dropped
custom-scheme redirect support for Desktop clients in 2022, so any client
that carries a secret is the wrong client type for the `au.com.sharpblue.
nightmail:/google-auth-callback` redirect regardless of what's typed into the
dialog (confirmed by reproducing `Error 400: redirect_uri_mismatch` with a
working desktop Client ID/Secret entered as a custom registration on iOS). A
custom app registration on mobile must be its own genuine iOS/Android-type
client, which Google never issues a secret for either. `showClientIdDialog`'s
Gmail call sites (`add_account_page.dart`, `account_selection_page.dart`)
set `requireSecret: !isMobile` for this reason — the field is hidden
entirely on mobile, not just optional — and the downstream
`GmailAuthService` call sends `credentials.clientSecret ?? ''` rather than
force-unwrapping.

## A Sign-In for an Existing Account Is Checked Against That Account

Every re-sign-in (Settings' *Sign In Again*, the folder panel's prompt) and
every incremental-scope flow (Drive, full-mail, out-of-office) goes through
`AccountManager._signInExistingAccount`, which hands the auth service a
`verifySignIn` hook (`sign_in_identity.dart`). The hook asks the provider which
mailbox the *new* token answers for (`signed_in_mailbox_lookup.dart`: Gmail
`users.getProfile` plus `settings.sendAs`, Graph `/me` with
`mail`/`userPrincipalName`/`proxyAddresses`) and throws `AuthException` when
none of those addresses is the account's.

Why: `login_hint` only suggests. After a forced password reset the browser's
session for the account is gone, and Google falls through to whichever of the
user's accounts *is* still signed in there — straight to a consent screen, with
nothing visibly wrong — and that mailbox's token landed under this account's
key. (The October 2026 report with exactly that symptom turned out to be the
folder-cache race in `presentation/blocs/email_list/CLAUDE.md`; this closes
the way the same symptom can arise from sign-in itself.)

Four things here are load-bearing:

- **The check runs before the token is stored**, inside
  `exchangeCodeForToken`: exchange, verify, store. A refused token is never on
  disk, not even for the length of a check — the poller builds a fresh
  datasource for every account every cycle, and a wrong token stored for a
  moment is a wrong mailbox fetched into this account's cache.
- **The lookup uses the token under test, not the account's HTTP client.** The
  account's `GmailHttpClient`/`GraphHttpClient` reads whatever token is
  stored, which is the old one, and would vouch for it.
- **An empty answer is "could not tell", and the token is accepted.** A failed
  lookup right after a successful exchange is a network hiccup; refusing on it
  would lock the user out of an account whose sign-in just worked. Aliases are
  accepted because an alias may well be what Settings holds.
- **An account with no address adopts the one that signed in.** Gmail accounts
  used to be added with `emailAddress: ''` (only a hand edit in Settings could
  fill it), so their re-sign-ins carried no `login_hint` at all — the hint
  needs the address, and so does this check. Adding a Gmail account now learns
  the address through the same lookup, best-effort.

## The Account Keeps Every Address Its Mailbox Answers For

`Account.aliases` holds what the same lookup lists beyond the primary (Gmail
send-as, Graph `proxyAddresses`), and `Account.allAddresses` is the set a
reply-all strips from its recipients (`compose_dialog.dart`, `_ownAddresses`)
and Commitments reads mail from as outgoing. Three places feed it, all through
`Account.withMailboxAddresses`: adding an account, every verified re-sign-in
(`mailboxGuard` reports the whole list, not just a missing primary), and
`AccountManager.ensureEmailPopulated` at each launch, for any OAuth account
with no address or `aliases == null`. Null means never answered; an empty list
means asked. Both lookups have an `addressesWith(Dio)` entry for the backfill,
which goes through the account's own `AuthInterceptor` client because the
stored token may need the refresh that client knows how to do — the opposite
of the sign-in check above, which must *not* trust the stored token.

Why: the October 2026 phone report. A Gmail account added before 1.37.4 had
no address on record, its token refreshed silently so no re-sign-in ever
learned one, and the compose form rendered the sender as `Name <>` — which
matches no recipient, so every Reply All kept the user in it. The desktop had
re-signed in once and was fine, which is what made it look platform-specific.
Comparing against one string also kept the user whenever mail had come to an
alias. IMAP accounts have no provider to ask; a shared mailbox's credentials
answer for its owner, so both are left alone.

## A 401 Is Retried Once, and One That Survives a Refresh Flags the Account

`AuthInterceptor.onError` answers a 401 by refreshing and retrying — and the
retry comes back through the same interceptor. Unmarked, a provider that
refuses even a freshly minted token was refreshed and retried without end: a
poll cycle that never completed ("cycle abandoned after 5 min"), and no
re-auth banner, because the banner (`AccountCubit.unauthenticatedAccountIds`)
only ever heard about a *refresh* that failed. Only the Tasks pane, which maps
its own 401s, said to sign in again. The retry now carries a mark and is not
refreshed again; a 401 on it, or a 401 with no refresh token to try, fires
`onAuthFailure`, and `onAuthSuccess` waits for a retry that is not refused.
Both outcomes are `debugPrint`ed as `[Auth] …` lines in `diagnostics.log`.

## A Refresh Never Hands Back the Token It Was Asked to Replace

`_performRefresh` (both services) reuses a stored token instead of spending
the refresh token, so concurrent callers do not double-spend a rotated one. It
reuses a token only when it is a *different* token from the one it was given.
In December 2026 the Mac's timezone moved from Sydney to Brisbane. Every stored
`expires_at` was a local time with no offset, so each read an hour past the
provider's real expiry. Graph answered 401 "Invalid token lifetime", and the
refresh returned the very token just refused, because the local clock still
called it valid. Every retry 401'd and every account was flagged for sign-in.
`AuthToken.toJson` now writes `expires_at` in UTC; legacy local strings still
parse. See `refused_token_refresh_test.dart`.

## Every Google Sign-In Sends `include_granted_scopes=true`

Without it Google *replaces* the grant with the scopes named in the request.
That once applied only to incremental requests. In December 2026 a re-auth
from the sign-in banner (base mail scopes only) silently dropped Chat, Drive
and Meet. The chat pane was still running on its earlier "granted" answer, so
every Chat call 403'd. `buildAuthorizationUri` sends it unconditionally;
`gmail_reauth_keeps_scopes_test.dart` pins it.

## A Graph Account Can Live on a NightMail Server

The add-account screens' *NightMail Server* button adds a `MicrosoftAccount`
whose `server` holds a `GraphEndpoints` (`domain/entities/graph_endpoints.dart`)
discovered from `<server>/.well-known/nightware`
(`NightwareDiscoveryDatasource`, `GraphEndpointsModel.fromDiscoveryJson`).
It signs in through `MicrosoftAuthService` — same PKCE, `state` and redirect
URIs — against the server's authorization/token endpoints, and syncs through
`GraphApiDatasourceImpl` against its Graph roots. Everything else about it is
a Microsoft account.

Load-bearing:

- **A null `server` is Microsoft, derived from `tenantId`, and never stored.**
  `GraphEndpoints.microsoft` is exactly the URLs that were hardcoded before,
  and `toJson` omits the field, so every existing account loads and saves
  byte-for-byte as it did. There is no migration because absence is the
  default. `fromStorageJson` never throws — `AccountStorage.loadAccounts`
  returns *no accounts* on any throw — and a damaged block still reads as a
  server, never as Microsoft.
- **No Microsoft URL outside `graph_endpoints.dart`.** Every Graph client,
  datasource, `GraphMailboxLookup` and auth service the app builds takes the
  account's endpoints (`AccountManager._microsoftAuthConfig` resolves them from
  the credential owner, so a shared mailbox follows its parent). A stray
  absolute `https://graph.microsoft.com/...` sends a server account's token to
  Microsoft and fails as a quiet 401; `no_hardcoded_graph_urls_test.dart`
  fails on one. `isGraphUrl` trusts a server account's next/delta links only
  on its own scheme, host and port.
- **The server is asked for exactly the scopes it published.** Microsoft's
  incremental scopes (`Files.Read.All`, `MailboxSettings.ReadWrite`,
  `ThreatSubmission.ReadWrite`) are Graph permission URIs it does not know, so
  `MicrosoftAuthService` drops `extraScopes` and refreshes with the published
  list, and `AccountManager` never asks: SharePoint/OneDrive previews skip
  server accounts, out-of-office needs no consent, and *Report phishing* is a
  junk move (or the Phishing Inbox) as on Gmail. `tenantId` is the placeholder
  `MicrosoftAccount.nightmailServerTenantId`.
- **`filesBaseUrls` and `changesUrl` are the optional discovery fields**, and
  both are parsed leniently: a bad entry is dropped, never a reason the server
  cannot be added. `changesUrl` (the change stream, nightware ADR 0007; see
  the mail poller's CLAUDE.md) is kept only on `graphBaseUrl`'s scheme, host
  and port, because it is opened with the account's bearer token.
  `filesBaseUrls` turns on Nextcloud link previews through the server's
  `/shares` (see `docs/claude/body-links.md`). Both are re-read after sign-in:
  `AccountCubit` asks each server again at startup
  (`AccountManager.refreshServerFileSites`), so an account added before its
  server published file sites or a change stream gets them without being
  re-added (`GraphEndpoints.withPublishedFeaturesFrom`). Only those two are
  adopted, and only while the Graph roots, endpoints, client and scopes are
  unchanged — a server that moved those needs a fresh sign-in, not
  a silent rewrite of stored endpoints. That refusal is reported, not
  swallowed (`FileSitesRefused`, naming the field via
  `GraphEndpoints.signInChangeFrom`), as is an unreachable server; see
  `docs/claude/body-links.md` for when the reader is told.

## The Web Build Opens on Its Server's Sign-In, Not the Provider Chooser

A native app runs as whoever is signed in to the device. The web build runs
in any browser. So with no accounts, `_AccountGate` asks
`noAccountsPage(isWeb: kIsWeb)` (`presentation/pages/web_sign_in_page.dart`)
which page to show, and on web the answer is `WebSignInPage`: one *Sign in*
button for the server named by `--dart-define=NIGHTWARE_SERVER`. That sign-in
(Keycloak, through `/.well-known/nightware`) is the account. Once that
first account exists, Add Account offers every provider except *IMAP / Other*
(enough_mail needs `dart:io` sockets, which a browser can't open). Microsoft 365
and Gmail sign in through a popup that returns to `<origin>/callback.html`. The
client ID they use must list that redirect: an SPA platform in Azure, and a
Web-type client in Google. The production define is set in the ansible repo's
`roles/docker_apps/files/config/nightmail-web/Dockerfile`.

Load-bearing:

- **With the define set, the page has no address field.** If anyone could
  type a server, they could sign in through a Keycloak of their own and the
  gate would let them through. An empty define (a local
  `flutter run -d web-server`) falls back to the address dialog.
- **Discovery runs when the page opens, not on the click.** The sign-in opens
  a popup (`authenticateWeb`), and a browser blocks a popup opened after an
  awaited round trip has used up the click's user activation.
  `signInWithNightmailServerEndpoints` awaits nothing before `window.open`,
  and *Sign in* stays disabled until discovery has answered.
- **The page never strands a visitor behind a spinner.** It's the only page
  a visitor can reach. A blocked popup fails at once (`PopupBlockedException`
  in `web_auth_web.dart`), and *Cancel* abandons a sign-in whose popup was
  closed. Nothing watches the popup's `closed`, because Microsoft's COOP
  header makes it read as closed mid-sign-in.
- **The server gates the files; this page gates the account.** The ansible
  repo's `conf.d/nightmail.conf` serves nothing, not even `index.html`,
  without a Keycloak session (oauth2-proxy, `nightmail-auth`). So this page
  only ever loads for a signed-in Nightware user, and its *Sign in* rides that
  Keycloak session (the popup opens and closes at once). A define still ends
  up in `main.dart.js` for every Nightware user to read: never put a secret
  in one. The manifest link carries `crossorigin="use-credentials"`
  (`web/index.html`); without it the browser fetches it with no cookie and
  gets a 401. A browser that already holds an account opens straight to
  mail, once the server has let it in.
