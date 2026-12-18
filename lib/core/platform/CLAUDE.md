# Desktop Platform Concerns

Where the app keeps its files, how `desktop_multi_window` sub-windows relate to the main window, and the FFI-plugin hazard that follows from each getting its own isolate. See [../../../CLAUDE.md](../../../CLAUDE.md) for architecture-wide rules and [../../../macos/CLAUDE.md](../../../macos/CLAUDE.md) for the macOS-specific native-channel rules this interacts with.

## Everything NightMail Stores on macOS Is in `~/.nightmail`

`appDataDirectory()` (`app_data_directory.dart`) is the one directory the app
writes to, and every store goes through it — settings, window bounds, spam
rules, the legacy credential files, the drift cache database and the
diagnostic log (`diagnostics.log`, see `lib/core/diagnostics/`).

It exists because the platform's own answer moved under the app. The macOS
release build used to be sandboxed, so every path resolved inside
`~/Library/Containers/au.com.sharpblue.nightmail/Data`. Taking the sandbox away
(which the in-app updater requires — see
[../../infrastructure/update/CLAUDE.md](../../infrastructure/update/CLAUDE.md))
makes the same calls resolve outside it, and drift's default in particular —
`getApplicationDocumentsDirectory()` — becomes the user's own **`~/Documents`**:
a multi-megabyte mail cache dropped in among their files, on a folder that is
iCloud Drive by default. A directory the app names itself cannot drift like
that again.

Three things here are load-bearing:

- **The redirect is triggered by the platform's answer, not by the platform.**
  `getApplicationSupportDirectory()` is resolved first and only rewritten when
  it came back under `~/Library` — the real macOS answer, sandboxed
  (`Library/Containers/…`) or not. A test that fakes `PathProviderPlatform` gets
  a temp directory, does not match, and is honoured. Redirecting on
  `Platform.isMacOS` alone made every test that writes through this reach into
  the developer's real home directory, which `spam_filter_repository_impl_test`
  caught by leaking state between two runs of the same test.
- **Only macOS.** Windows and Linux already resolve somewhere private and
  conventional, and moving them would mean migrating those installs for no gain.
  Windows' documents directory has the same objection as macOS's — that is a
  separate change, not an oversight.
- **`migrateMacOSAppData()` runs before `configureDependencies()`**, beside the
  Windows one and for the same reason: the service locator resolves the data
  directory, and `AppDatabase` opens the cache out of it.

The migration reads three previous locations — the sandbox container, plain
`~/Library/Application Support`, and a `nightmail_cache.sqlite` in either
`Documents` — and **copies**, so an older build stays runnable. The single
exception is a database in the user's own `~/Documents`, which is *taken*:
leaving a file of ours in their folder is the thing `~/.nightmail` exists to
stop. The `-shm` is never copied; SQLite rebuilds it from the write-ahead log,
and it is the one piece of the set that can be stale against the other two.

Accounts, OAuth tokens and IMAP passwords are not part of any of this — they are
in the Keychain under `keychain-access-groups`, which the entitlements keep
unchanged.

## Sub-Windows and FFI Plugins

**Critical rule: an FFI plugin may only be initialized in the main window.**

`desktop_multi_window` re-enters `main()` with a fresh `FlutterEngine` for every
sub-window, so each one gets its own isolate, service locator and statics.
FFI plugins hand the native side a `NativeCallable` trampoline **owned by the
isolate that registered it**. When a sub-window closes, its isolate dies (on
macOS because `MainFlutterWindow` shuts the engine down — see below) and the
trampoline is deleted — but the native library keeps the pointer. The next time
native code fires it, the VM aborts:

```
error: Callback invoked after it has been deleted.
isolate_group=(nil), isolate=(nil)
Lost connection to device.
```

That is a **`FATAL` in the VM, not a Dart exception** — no `try`/`catch` can
contain it, and it kills the whole process including the main window. Note the
`isolate=(nil)`: the callback ran on a native thread with no owning isolate,
which is the signature of this bug. Nothing in the Dart stack will point at the
plugin, and the symbolized frame is usually meaningless
(`InternalFlutterGpu_Texture_AsImage` or similar nearest-symbol noise).

Check `windows/flutter/generated_plugins.cmake` for what is affected —
`FLUTTER_FFI_PLUGIN_LIST` is the list of plugins with this hazard.
`flutter_local_notifications_windows` is the live one; it never disposes its
`NativeCallable` and the app never calls its `dispose()`. `jni` is on the list
too, but only as a transitive dependency of `path_provider_android`: nothing
calls it off Android, it opens its library only on first use, and the callbacks
it does create need a running JVM. Re-check if a desktop dependency starts
using it.

`AppWindow.isMain` (`lib/core/platform/window_utils.dart`) is how code tells
which engine it is in. It is set from `main()` **before**
`configureDependencies()`, because lazy singletons decide at construction time
whether they may touch process-wide native resources.

### On macOS the engine is shut down when the window closes — by us

`desktop_multi_window` never shuts a secondary engine down. Its only close-time
work is a `willCloseNotification` observer that drops the window from its
registry; the engine is meant to go when the `NSWindow` deallocates. In this
app it never did: `window_manager` keeps a strong reference to the window from
inside the engine's own plugin registry (window → contentViewController →
engine → plugins → window), so every closed compose, email-view, event-edit and
reminder window kept its engine, isolate and WKWebView alive and running.
Visible as `[Compose] window ignored 3 close requests` after *every* close —
the engine `_close` expected to die inside its wait was still there to print
it — and `FlutterWindow`'s "Child window deinit" never appearing.

`MainFlutterWindow.tearDownEngineWhenClosed` observes the same notification
and, one run-loop turn later (the notification fires inside `window_manager`'s
`close` handler, which still has to answer the Dart call), calls
`shutDownEngine()`, forgets the relay channels registered on that messenger,
and detaches the controller so the cycle unwinds. Two consequences:

- **The FFI rule above is enforced by reality on macOS too.** A sub-window's
  `NativeCallable` trampolines die with its isolate, as on Windows; while
  engines leaked, they lived forever and masked the hazard.
- **The sqlite finalizer path runs at every sub-window close**, not only at
  quit. It is inert because `Database.leak()` detaches the closing finalizer at
  open time (see `lib/data/database/CLAUDE.md`); a change there would now
  crash on closing a compose window, not just on quitting.

`shutDownEngine()` ends the isolate and joins the raster thread but does not
release the engine *object*; dropping `contentViewController` does, because the
controller is its last owner — the engine's view-controller table is weak, and
plugin channels reach it through `FlutterBinaryMessengerRelay`, whose parent is
weak. **The controller is dropped one second later, not in the same turn**
(`engineReleaseDelay`). `FlutterCompositor::Present` hands the surface manager
a block that captures the compositor unretained, and frame pacing defers that
block by up to half a frame interval on the process-wide `FlutterRunLoop`;
freeing the engine under it was a `SIGSEGV` in `presenters_.find` on the main
thread when a sub-window closed (1.37.2, 2026-10-01 — still unguarded on
engine `master`). Nothing new can be queued once the raster thread is joined,
so a fixed delay is enough; the shut-down shell holds no isolate and no
surfaces worth the second.

`html_view`'s WKWebView — a WebContent process per closed window — does not
wait for that: `WebKitView` watches its own window's `willCloseNotification`
and `HtmlViewPlugin` drops it from its registry then (the Dart `destroyView`
that normally does this can never arrive from a dead isolate).

`test/core/platform/secondary_window_teardown_test.dart` pins the shape.

### Linux sub-windows: one EGLDisplay, many engines

On Linux every sub-window is a second `FlEngine` in the same process, and the
GTK embedder was not written for that. Before the fixes below, opening any
sub-window (compose, email view, event edit, …) gave a blank window, and
closing it killed the whole app (2026-10-26, NVIDIA 580 on Ubuntu 26.04). On X11 that was a GLX `BadAccess` (request 149, minor 26),
which GDK treats as fatal. On Wayland it was a segfault in
`gdk_window_end_draw_frame`. `diagnostics.log` shows nothing, because the
process dies before the log is flushed; the evidence is in
`journalctl --user`. Three engine behaviours were involved, still present on
Flutter `master` as of 3.47.8:

- **Every engine gets the same `EGLDisplay`.** `FlOpenGLManager` asks EGL for
  the display of the one GDK connection; EGL returns one handle per native
  display, which on Wayland is also GDK's own. The manager's dispose calls
  `eglTerminate` on it, so closing a sub-window terminated the display under
  the main window (`EGL_NOT_INITIALIZED` on its next frame).
- **On X11, libglvnd won't mix GLX and EGL on one thread.** GDK paints through
  GLX and leaves its paint context current on the main thread (the reading
  pane's WebKitWebView does this). A new engine's first `eglMakeCurrent` (its
  compositor shader setup) then fails with `EGL_BAD_ACCESS`, and the window
  never draws.
- **The opposite case.** A closing engine's compositor makes its EGL context
  current on the main thread to delete its shaders and never releases it. GDK's
  next `glXMakeContextCurrent` is then refused on the client side, which is the
  fatal `BadAccess`.

`linux/runner/egl_shim.cc` handles all three without touching the engine. The
engine, GTK and WebKitGTK all call EGL and GLX through libepoxy's exported
dispatch pointers, so `main()` replaces those pointers **before GTK starts**:

- `eglTerminate` never reaches the driver;
- `eglMakeCurrent` retries once after `gdk_gl_context_clear_current()`;
- `glXMake(Context)Current` releases any current EGL context first;
- `eglDestroyContext` never reaches the driver either (it releases the context
  if it is current on this thread);
- a thread that made an EGL context current releases it as it exits.

**A closed sub-window's EGL contexts are never freed.** Deleting them
segfaulted NVIDIA 580 in `libnvidia-eglcore` at offset `0xa5f05f`, a read
near address `0x1230`, and took the app down on closing a compose window
(2026-10-28; the kernel log line names the library, and `diagnostics.log` shows
nothing). The route into the deletion varied. It was either the deferred delete
of the context the compositor left current, run from
`shim_glx_make_context_current` at the main window's next paint, or
`FlOpenGLManager`'s own `eglDestroyContext` under `g_object_unref`. The
deletion itself faults. Ruled out under gdb, each still crashing:

- releasing the context on the main thread before destroying it;
- releasing the contexts the raster and IO threads still held (they did) as
  those threads exit.

So the shim stops both calls short, the way the sqlite handle is leaked
(`lib/data/database/CLAUDE.md`). A real `eglTerminate`, even the last one,
would free every leaked context at once and move the crash to quit. NVIDIA's
EGL does that anyway from its own exit handler: quitting crashed under
`__run_exit_handlers` → `libEGL_nvidia`. So once a context has been left alive,
the shim registers an `on_exit` handler that flushes stdio and `_exit`s. Exit
handlers run newest first, and the driver's was registered when it loaded, so
ours runs first. That covers Dart's `exit(0)` in the updater too. Anything
that needs an exit handler to run on Linux must register after that point, or
it won't.

Leaked outright, each closed sub-window held ~35 MiB of GPU memory and as much
RAM until quit. So a closed engine's three contexts are pooled and handed to
the next engine that starts. Each pooled set is scrubbed first, meaning every GL object
name in it is deleted: the engine frees its window-sized framebuffer with no
context current, so without the scrub GPU memory still grew ~30 MiB a window.
With it, five compose windows in a row reused one set and GPU memory stayed at
200–235 MiB (2026-10-28). The scrub costs ~45 ms when a window opens. Measure
`nvidia-smi` across ten opens before you change any of this, and get a gdb
trace of a close first.

Each of the first three cases is safe because both sides make their own
context current again before they use it. All three reproduce outside Flutter in a few dozen lines
of C against GTK and epoxy (two `FlOpenGLManager`-shaped context sets, or one
plus a realized `GdkGLContext`). Build one before you change the shim.

The `calendar_refresh`/`drafts_refresh` relays (`macos/CLAUDE.md`) live in
`linux/runner/window_relay.cc`. They are registered from `my_application.cc` on
the main view and in `desktop_multi_window`'s window-created callback, so every
sub-window gets them. A closed window's channels are dropped when its `FlView`
is finalized. Until then, a broadcast to one is a silent no-op, because its
messenger has lost its engine.

The sub-window's `FlView` also has to sit in a `GtkOverlay`, as the main
window's does (`my_application.cc`), or `html_view` refuses `createView` with
`no_overlay` and the compose editor never appears. `desktop_multi_window` adds
the view straight into the window, so it is vendored in
`packages/desktop_multi_window` with the overlay added in `CreateWindow`.
The overlay goes in *before* the view is added, and the view is then realized
explicitly. Without that, nothing realizes it in a hidden window, its engine
never starts, and the window never appears. Moving an already-realized
`FlView` instead would tear its GL state down. Three more things came out of
the same close path:

- `html_view`'s `WebkitView` holds weak pointers to its overlay and webview:
  GTK destroys both with the window before the engine that owns the view is
  torn down.
- `window_manager` is vendored in `packages/window_manager`. Every engine adds
  a process-wide `button-press-event` emission hook with its plugin as the
  data, and upstream never removes it, so the next click anywhere after a
  sub-window closed ran against the freed plugin
  (`invalid unclassed pointer in cast to 'WindowManagerPlugin'`). The patch
  removes it in dispose.
- `FlutterEngineRemoveView … implicit view cannot be removed` and `Attempted
  to set message handler on an FlBinaryMessenger without an engine` are
  printed on every close and are harmless.

### One Calendar, Tasks or Commitments window at a time

A double-click on one of the view buttons (`view_shortcut_buttons.dart`)
goes through `showOrCreateSubWindow` (`window_utils.dart`), which fronts the
window of that type if one is open and creates one otherwise. The opener
cannot keep that list itself — a sub-window closes on its own and its
isolate dies untold — so it asks `WindowController.getAll()`: the plugin's
registry drops a window as it closes and carries the JSON each one was
created with, which is where `type` lives. The main window is in that list
too, with empty arguments.

The same buttons toggle the pane on a single click, so a click waits out the
OS's double-click interval before it acts (`platformDoubleClickInterval`,
answered by `MainFlutterWindow.swift` from `NSEvent.doubleClickInterval`).
Flutter's `kDoubleTapTimeout` is 300 ms; macOS allows 500 by default, so with
a `GestureDetector.onDoubleTap` an ordinary double-click arrived as two single
taps — the pane toggled twice and no window opened. Windows and Linux have no
handler yet and fall back to Flutter's 300 ms.

### A double-click on Reply opens one window

Reply, Reply All, Forward, New Email, an inline image, a calendar event: each
pops a window out from a plain button, and a button fires once per click.
macOS hands Flutter a double-click as two clicks and nothing in the framework
folds them, so a double-click — or a mouse whose switch bounces, which is
intermittent and invisible to the user — opened the same window twice. The
diagnostics log showed it as two sub-window engines starting 65 ms apart
after one Reply (2026-10-07): the native `createWindow` builds the engine
synchronously on the main thread, so the second click queued behind the
first and was served the moment it returned.

`createSubWindow` (`window_utils.dart`) is therefore the one place that
dedupes: a request whose arguments hash to the last window's, made while that
create is still on the wire or within `platformDoubleClickInterval()` of it
returning, is answered with that window's id instead of a new one. It is the
OS's own figure for "two clicks that are one gesture", so a request after it
is a deliberate second window and opens. Every create logs `[Window] opening
<type>` and every fold logs why, so a report of two windows can be read off
`diagnostics.log`. `window_utils_test.dart` pins it.

### A reminder window never activates the app

The meeting-reminders window pops up over whatever app the user is in. As an
ordinary `NSWindow` it activated NightMail twice over: `WindowController.show()`
(`window_show`) calls `NSApp.activate(ignoringOtherApps: true)`, and a click on
the window activates the app too — each time pulling the main window up over
the user's work just to press Dismiss.

So `WindowConfiguration.nonActivating` (macOS only, added to the vendored
`desktop_multi_window`) creates the window as `CustomPanel`, an `NSPanel` with
`.nonactivatingPanel`, and its `window_show` just `orderFrontRegardless()`s.
`createSubWindow` passes the flag through. Three things matter:

- **`hidesOnDeactivate = false`.** A panel's default is to hide whenever its
  app is inactive, which for a non-activating panel is almost always.
- **Clicks still land.** `FlutterView` accepts first mouse, and
  `becomesKeyOnlyIfNeeded` keeps a button click from even making it key.
- **`window_manager` treats it as a panel.** `setAlwaysOnTop(false)` would
  clear `.nonactivatingPanel`; the reminder window only ever sets it true. Its
  focus/blur events come from key status rather than main.

### Closing a sub-window is a request, not an act

`windowManager.close()` *posts* the close (Windows `SC_CLOSE`) and reports
success either way, so a dropped one leaves a window on screen that has already
turned its `setPreventClose` guard off — see `_close` in `compose_window.dart`,
which retries and puts the guard back. `destroy()` is never an option in a
sub-window: it is `PostQuitMessage`/`NSApp.terminate` and takes the app with it.

### Draft autosaves are serialised, and everything that deletes waits on them

`ComposeFormState._saveDraft` chains every save behind the one on the wire
(`_saveInFlight`), and `_submit`, discard and the dispose flush all call
`_settleDraftSaves()` before reading `_serverDraftId`. Two overlapping
*creates* each mint a draft and only the second is remembered — the first
sat in Drafts for good and Send deleted the wrong one. Gmail showed it most:
a create is a `getProfile` round trip, a MIME build and an upload of the
whole raw message, which routinely outlasts the 1.5 s debounce between two
pauses in typing. Graph has the same shape with one request per attachment.

A queued save reads the fields when it *runs*, not when it was scheduled, and
a second queued save is coalesced into it (`_saveWaiting`). A save that
finishes after Send was pressed still records its id — that is what
`_submit` deletes. `compose_close_test.dart` holds a create on the wire with
`createGate` to pin all three paths.

### Where a window opens

`WindowBoundsService` persists geometry per display; the main window and each
*kind* of sub-window get their own file (`WindowBoundsService.forWindowKind`).
Compose, event-edit, Calendar, Tasks, Chat and Commitments record one — `main()` restores it
instead of centring on the parent's screen. Compose and event-edit's `_close` saves before closing
because the close tears the engine down and a debounced save would never fire.
Event-edit saves the width *without* its schedule pane (`_withoutSchedulePane`),
since the pane opens closed and the form column doesn't grow to fill the window.

Calendar, Tasks, Chat and Commitments record theirs through
`SubWindowGeometry` (`presentation/widgets/sub_window_geometry.dart`): once
as the window opens, then debounced on move/resize. No save at close — they
have nothing to prompt about, so their last move is already on disk.

### Those four reopen at launch

`SubWindowSession` (`sub_window_session.dart`) writes which of them are open
to `open_sub_windows`, from the main window's `_prepareForShutdown` (Cmd-Q
and its close button) and from `AppUpdateService.installUpdate` (the
updater's restart need not pass through the shutdown). It asks
`WindowController.getAll()`, like `findSubWindow`, rather than keeping a
list. `HomePage.build` calls `reopen()` once per process, opening them one at
a time through `showOrCreateSubWindow`, each at its saved geometry. A crash
leaves the list from the last clean quit. Compose, email-view, event-edit and
the reminders window are not reopened: they belong to one message or moment.
AI has no window — its pane comes back through `HomeCubit`'s saved active
view instead. Logs: `[Window] open at quit: …` and `[Window] reopening …`.

Bounds are logical pixels at the window's *current* scale factor, so restoring
onto a monitor at another scale takes a second `setBounds` once Dart's ratio
catches up (`_settleBounds`), while the window is still hidden — or it opens in
the wrong place and visibly jumps.

### How the notification plugin applies the rule

`NotificationService._plugin` returns null outside the main window, so every
call through it is a no-op — including `initialize`, so the `NativeCallable` is
never registered in a sub-window at all. Beware that the plugin is easy to
reach by accident: `NotificationService` self-initializes in its constructor and
is pulled in transitively by `CalendarBloc`, `TasksBloc` and `EventEditBloc`, so
merely opening the Calendar, Tasks or Event-Edit window used to be enough.

Reminders are not lost. `CalendarReminderService`/`TaskReminderService` run in
the main window only (started from `HomePage.build`), reconcile every account's
events against the persisted schedule tables, and are the authority for what the
OS actually holds. Sub-windows nudge them via `ReminderReconcileChannel` (a
`unidirectional` `WindowMethodChannel`, one of several the app uses to talk
across windows)
so a change applies at once instead of waiting up to 15 min for the next cycle.
`reconcileAll()` therefore coalesces rather than drops a request that lands
mid-cycle. Because the reconcilers re-derive state by *fetching* the account,
anything that nudges must commit to the server first.

macOS is exempt: its notifications go through a bespoke
`UNUserNotificationCenter` method channel that is process-wide and works from
any engine, so sub-windows there schedule directly.

**Known remaining hole:** hot restart replaces the root isolate, deleting the
main window's trampoline while the native plugin created by the old isolate
lives on — the same fatal abort, debug builds only. Upstream limitation; if you
hit this crash in `flutter run` and no sub-window was involved, that is why.

