# src/web — the CEF browser helper

`sketerm-webengine` is the ONLY binary that links CEF. The GUI and the
daemon never see a CEF type; frames and input cross a unix socket in the
wire protocol defined by `protocol.zig`. The GUI side of the browser is
`src/ui/webface.zig` (read its header — it documents presentation and
pacing in full); the MCP `web_*` tools are in `src/ipc/`.

The split is for **crash isolation**: a browser-engine crash must not
take down the terminal and every shell running in it. It is NOT because
libcef needs GTK3 — `ldd libcef.so` shows no GTK at all, in both the
upstream and the distro build. That claim was wrong and cost a design
argument; do not repeat it.

## Where the CEF code lives

CEF types are confined to `cefhost.zig` and the modules under `cefhost/`;
nothing else in `src/web/` sees one. `cefhost.zig` keeps the `View`
record, the `Host` core (contexts and routes, view create/destroy/revive,
popups, devtools, print, input, navigation, the outbound `post`/`fanout`
routing), the static handler set, the render-process half of the
semantic bridge and the process bootstrap. Feature code moved out
(2026-09, a pure move) into:

| module | what |
|---|---|
| `cefhost/semlayer.zig` | semantic layer, browser-process half (`sem_*`, `onScriptMessage`) |
| `cefhost/webext.zig` | WebExtensions hosting, `browser.*` bridge, Ports, `chrome-extension://` |
| `cefhost/webrequest.zig` | blocking webRequest: IO-thread holds + main-thread pump |
| `cefhost/intercept.zig` | interception, 0x86 net policy, filter-list subscription fetches |
| `cefhost/cookies.zig` | sitedata + cookie-sync (`CookieJob` and friends) |
| `cefhost/downloads.zig` | downloads (Host half + download handler) |
| `cefhost/security.zig` | held cert and permission decisions |
| `cefhost/usercontent.zig` | userscripts/userstyles injection, GM_* calls |
| `cefhost/observe.zig` | presenter + observer subscriptions |
| `cefhost/a11y.zig` | AX tree/location decoding |

The moved `Host` methods are free functions taking `*Host`, and `Host`
re-exports each one under its old name (`pub const x = host_mod.x;`), so
`host.cookiesReq(...)` and every call site in `server.zig` stand as
they were. Add a new method next to its feature, then alias it in
`Host` if something outside that module calls it. Test blocks in a
`cefhost/` module are imported by `src/webengine.zig` only (the
`test-web` root); `dist/test-test-roots.sh` classifies `web/cefhost/*`
as CEF-only.

## Startup order is not negotiable

`main.zig` does these in this exact order, and each step exists because
skipping it produced a silent hang or an abort:

1. **Re-exec with `LD_PRELOAD=libcef.so`.** Zig emits libc BEFORE libcef
   in `DT_NEEDED`, and libcef's zygote resolves `dlsym(RTLD_NEXT,
   "close")`, misses glibc and aborts with SIGTRAP. `LD_PRELOAD` can
   only be set before the loader runs, hence a re-exec guarded by
   `SKETERM_WEB_PRELOADED` (CEF's own subprocesses inherit the guard).
2. **`cef_api_hash` — the first libcef call of the process.** It
   configures the API version. Without it `cef_execute_process` spins
   forever making zero syscalls.
3. **Parse OUR arguments BEFORE `cef_execute_process`.** Chromium
   rewrites the process's argv BLOCK in place (switches first,
   positionals after) as soon as its command line carries a switch it
   acts on early — an explicit `--ozone-platform=` is one. Parsing
   afterwards reads `--socket /path` back as `--socket --cache-dir`, so
   the helper binds a socket literally named `--cache-dir` and the
   client waits forever.
4. **Hand the same argv to `cef_execute_process` AND `cef_initialize`.**
   Chromium's global command line is initialised by whichever runs
   first; switches missing there are silently ignored, and a browser
   process that keeps its GPU process paints EMPTY frames in windowless
   mode.

`--untrusted` (the restricted helper, `cefhost/untrusted.zig` +
`vendor/web_untrusted.c`) inserts three steps without moving
`cef_api_hash` from being the first libcef call: the core-dump limit and
the cleanup supervisor fork come BEFORE step 1 (only the original process
owns cleanup; the re-exec and CEF subprocesses must never fork another),
and the HTTP broker fork plus the seccomp socket confinement come after
step 3 and before step 2, so no CEF thread or subprocess ever exists
unconfined. A routed untrusted helper's broker is started with the
route's proxy, which is why `--proxy` is parsed (step 3) before it. Two constraints that come with it, both measured:

- **Untrusted renderers run Chromium's namespace sandbox** (`no_sandbox`
  is 0 only in that mode). NO_NEW_PRIVS rules out the setuid helper, and
  a process with `PR_SET_DUMPABLE=0` cannot write the `uid_map` of a
  child it puts in a new user namespace, so Chromium then aborts with
  "No usable sandbox". The browser therefore turns non-dumpable only
  after `cef_initialize` (its zygotes exist by then) and each renderer
  only in `onContextCreated`; the inherited `RLIMIT_CORE=0` is what keeps
  cores away before that (systemd-coredump stores none for it). A
  sandboxed renderer may not call `setrlimit` at all.
- Chromium ignores unknown switches silently. Check a new one with
  `strings libcef.so | grep -x <name>` before relying on it;
  `--disable-dns-prefetch` and `--disable-crash-reporter` both looked
  plausible and do not exist.
- **The untrusted loader sees a request body only as CEF's post-data
  elements, and CEF 151 turns every data-pipe part (a Blob, a FormData
  File, a ReadableStream) into a `PDE_TYPE_EMPTY` element while
  `has_excluded_elements()` stays 0.** No public CEF API reads that pipe
  at interception time, so `sk_copy_request` refuses any non-BYTES
  element; accepting EMPTY as "no bytes" sent a Blob POST with an empty
  body and a multipart upload with its file part missing, both reported
  to the page as 200. CEF also names a `null` initiator for every
  navigation, which is why POST navigations are refused (the C test's
  "unchanged POST authority"). `dist/test-web-untrusted.py`'s
  `test_25_post_request_bodies` (`SKETERM_SMOKE_WEB_UNTRUSTED_POST_ONLY`)
  is the truth table for both.

`cefargs.withDefaults` includes `--no-first-run` before either call. On a
fresh cache, Chromium's first-run path can hold `cef_initialize` in a
nested message loop forever, so the helper never binds its control socket.
Sketerm owns onboarding; the embedded engine must not open its own first-run
UI. Reproduced on 2026-09-15: headless startup timed out with and without
`--disable-gpu`, but bound in about 0.2s with `--no-first-run`. The concurrent
EGL/X-display errors were not the cause of that hang.

It also appends `--use-fake-ui-for-fedcm` and drops any inherited spelling of
it; "Federated sign-in" below says why the switch must never carry a value.

## Ozone platform decides whether a GPU exists at all

Measured, not inferred:

- The default `--ozone-platform=headless` software path has no usable
  hardware GPU. The earlier `--use-angle=gl-egl/vulkan` experiments did
  not establish anything about SwiftShader WebGL.
- `--ozone-platform=x11` — a GPU process appears but hands out no
  shared textures, so no dma-buf path.
- `--ozone-platform=wayland` — a GPU process appears and
  `on_accelerated_paint` delivers dma-buf planes with modifiers. This is
  the only configuration with real GPU rasterisation.

So a headless smoke run exercises the software path by construction. It
cannot prove anything about the GPU path.

The platform also decides how the device scale reaches the engine
(`ozone.ScaleLever`, one decision in `ozone.choose`). Headless ozone
honours `get_screen_info`'s DPR over a LOGICAL view rect, per browser,
from a document's first layout. Wayland ozone ignores it (a CPU view
painted at logical size and stayed black), so there the view rect is
PHYSICAL and the scale rides the zoom level. Zoom is the worse lever:
Chromium keys it by HOST per profile, so a new host's first document lays
out at zoom 0 (dpr 1, physical CSS viewport) and two views of one host
share one level. Measured 2026-10-10: moving headless onto zoom as well
(8a26f5ef) broke exactly that, which `dist/test-web-untrusted.py`
`test_10` caught. Use zoom only where screen-info does not work.

**WebGL is the helper's ONE decision (`ozone.choose`, `Choice.webgl`),
and it never spoofs.** Launchers that read pixels (webdrive, the broker's
named helpers, `--frames-inline`) say only `SKETERM_WEB_FRAMES=cpu`: paints
stay on the CPU `on_paint` path (`shared_texture_enabled=0`). Where WebGL
renders is `ozone.WebglPolicy` (`SKETERM_WEB_WEBGL`, MCP config
`web_webgl`, the broker's `engine_open.webgl`; a misspelt value exits the
helper rather than guessing) crossed with the host:

- a DRM render node opens (`ozone.renderNodePresent`, the one probe the
  helper and the smoke rigs share) and the policy is `auto` or
  `hardware`: no GPU switch, the GPU process runs on the real device
  (`webgl-gpu`). An inherited `LIBGL_ALWAYS_SOFTWARE=1` (every shell in a
  sketerm pane exports it, `pty.zig`) is unset first, or Mesa would hand
  pages an llvmpipe renderer. NOT MEASURED on a GPU host yet (the
  2026-10-12 machine had no `/dev/dri`); smoke-mcp's stream stage asserts
  it wherever a render node exists, and the 2026-08 claim that headless
  ozone never spawns a GPU process predates the SwiftShader measurement,
  which shows it does when told to.
- no render node, `auto` (the default, Jelle's call 2026-10-12: WebGL
  pages must keep working): `--use-angle=swiftshader
  --enable-unsafe-swiftshader --disable-gpu-compositing`, `software-webgl`,
  renderer "ANGLE (... SwiftShader Device (Subzero) ...)".
- no render node, `hardware`: `--disable-gpu --disable-webgl
  --disable-webgl2`, `webgl-off`. MEASURED 2026-10-12 on a host without
  `/dev/dri`: headful Chromium 152 on a sketerm display logs
  "WebGL1/WebGL2 blocklisted" and offers a page no context (headless
  Chromium offers SwiftShader), so this is the real-Chrome behaviour.
- `off`: `--disable-webgl --disable-webgl2` (plus `--disable-gpu` without
  a render node), `webgl-off`. `SKETERM_WEB_GPU=0` vetoes the GPU.

The GUI's own launch (no `FRAMES`) is unchanged and `Choice.webgl` stays
null there; the untrusted helper ignores the decision entirely and keeps
its no-GPU/security policy. The three capabilities are the SELECTED
launch, not a guarantee that a page can allocate a context; a helper
without any of them predates them. `screen.colorDepth` is 24
(`onGetScreenInfo`), what Chromium reports on every Linux display.

A CPU-frame helper's input IS a mouse, so it says so:
`ozone.MOUSE_POINTER_SWITCH` (`--blink-settings=primaryPointerType=4,...`)
gives pages `(pointer: fine)` and `(hover: hover)` whatever input devices
the host has (a container has none, and Chromium then reported `none`
for both). CEF 151 honours the switch (measured: a coarse value flips
`(pointer: coarse)` on). `max_fps` is page-visible: the windowless frame
rate drives BeginFrame and so `requestAnimationFrame`.

## Pacing: the engine paces itself

CEF's internal scheduler owns painting; the cap travels as
`view_max_fps` and is applied with `set_windowless_frame_rate`.

Headless MCP views use `view-max-fps`: an optional trailing cap on
`ViewCreate`/`ViewCreateUrl` sets `windowless_frame_rate` before the first
document paints. Default 60, config `[mcp] web_max_fps`, explicit MCP
`max_fps` in 1-240. Stream overrides reuse `view_max_fps` and persist on
the view. Zero/absent still means the GUI's existing uncapped/monitor-driven
policy, so no GUI default changes. The `SKETERM_WEB_WFPS` measurement knob
only overrides a zero cap; it must not silently undo a requested limit.

**Do not make external begin frames the default again.** With
`external_begin_frame_enabled` the paint landed only on the 2nd-3rd
begin frame REGARDLESS of their spacing — immediate-on-input, 0.3/5/10/
15ms bursts and `windowless_frame_rate` from 60 to 1000 all measured the
same constant ~30ms of added input-to-paint latency, against 5-19ms for
the internal scheduler. That is the "hovering a button takes a few
frames" bug. The numbers live at `externalPacingLatency` in
`cefhost.zig`. The external mode itself is GONE (2026-09): its env
switch, the helper's self-pacing watchdog, `pace.zig` and the GUI's
idle `frame_request` traffic went with it, because no helper any client
can still reach runs it (every helper with `frames-inline` or
`multi-client` already paced itself). `frame_request` stays on the wire
for older clients and the helper accepts and ignores it; smoke-web stage
20 sends it at 120/s and asserts it costs nothing.

`windowless_frame_rate` also bounds the frame CAPTURER, not just the
scheduler.

An idle page must keep costing nothing: the scheduler paints only on
damage (smoke-web stage 20 asserts zero paints on a static page), and a
hidden view is stopped outright by `view_hide`. The GUI installs no
frame-clock tick for a page at all; the cap follows the output the view
is on (`WebFace.syncMaxFps`, re-read on realize and `enter-monitor`).

**A still page is photographed through a repaint FENCE, never a wait
(`frame_repaint` 0x35 / `ev_frame_repainted` 0x36, capability
`frame-repaint`, `cefhost/repaint.zig`).** Because a static page paints
nothing, a client that waited "briefly for a paint already on its way"
always waited out its grace (webdrive's headless screenshot: 536-541 ms
on every still page, 0.5 s per picture for a consumer that renders only
still pages). Now the client sends a token and the helper answers it
once the view's CURRENT content is in the client's buffer: it runs
`Page.captureScreenshot` on the view's DevTools session (smallest JPEG,
thrown away) purely for Chromium's `ForceRedraw`, which commits and draws
a new frame after the renderer received the method and answers once that
frame was presented; under software compositing that presentation waits
for the `OnPaint` that copies the pixels and posts `frame_damage`, so the
answer trails the pixels on the one ordered stream. MEASURED 2026-11-29
(smoke-web stage 22r): 25-32 ms on a still page (one cold call, the first
agent attach, took 88-304 ms), 0 of 24 DOM changes and 0 of 6 clicks
missing from the buffer. **`invalidate(PET_VIEW)` is not a fence**: it
re-delivers the frame the display drew last, synchronously (1 ms), and in
the same stage left 1 of 24 DOM changes and 6 of 6 clicks stale; do not
"simplify" the fence into it. The agent attaches only on a client's
request (the dt stage still passes). Hidden, discarded and browserless
views answer `not_drawing`, in-band views `in_band` (their frames leave on
the flush's schedule, so the answer could overtake them), and every
request is answered exactly once, a vanished browser included.
`SKETERM_WEB_DISABLE_FRAME_REPAINT` withholds the capability, and a client
without it keeps the old grace.

## The canvas is opaque only if the BROWSER says so

A windowless CEF browser defaults to a TRANSPARENT canvas, so a page
that specifies no background of its own paints `(0,0,0,0)` everywhere
and a screenshot of a perfectly healthy page comes back uniformly
black (its tree, text and clicks all work — the pixels are simply
transparent). `cefhost.createViewAt` therefore sets
`cef_browser_settings_t.background_color = 0xffffffff` per browser.
`CefSettings.background_color` in `initialize` is documented as the
fallback for a zero value there and has been opaque white all along,
but measurably does NOT reach an alloy windowless browser. smoke-web
stage 22c is the guard, and every other stage styles its own
background, which is why this survived so long.

## DevTools cannot be an OSR view on CEF 151 (measured)

`devtools_show` (0xA2) asks for the inspector as ANOTHER windowless
view — same window info as `createViewAt`, our own client, its own view
id — so it would paint, resize and close through the frames every view
already uses, and **no debugging port is ever opened**. That is the
design, and the helper still takes that path first.

CEF refuses it. MEASURED 2026-08-11 on CEF 151.3.16 (the Arch `cef`
package AND the pinned upstream tarball, identically):
`show_dev_tools` with `windowless_rendering_enabled = 1` logs
`Windowless rendering is not supported for this DevTools window` from
`chrome_browser_delegate.cc` and creates an ORDINARY WINDOWED DevTools
browser instead — `is_window_rendering_disabled()` on the browser that
arrives in `on_after_created` answers 0. `runtime_style` is already
`ALLOY` (what `SetAsWindowless` sets) and the inspected browser is
itself windowless, so there is nothing left in the window info to
change. Do not "fix" this by adding `--remote-debugging-port`.

So `adoptBrowser` checks the browser it is handed and, when the engine
went windowed, keeps the view **without a frame buffer** purely to own
the browser, and answers `ev_devtools_view` with `devtools = 0, reason
= "windowed"`. Two consequences that are load-bearing:

- The view must STAY in the table. Releasing our reference and
  forgetting the browser leaves it open at `cef_shutdown`, which kills
  the helper on a signal (smoke-web stage 23 caught exactly that).
- A second `devtools_show` for the same page must be ANSWERED. CEF only
  FOCUSES an already-open inspector and creates no browser, so
  `on_after_created` never fires again; the helper answers from
  `has_dev_tools()`/the tracked view instead, and an engine that
  promises a browser and never delivers one is answered by the
  `adopt_timeout_ms` arm of `Host.watchdog`. Every path answers exactly
  once — a GUI blocks a menu item on that reply.

`print_pdf` (0xA4) has no such caveat: `print_to_pdf` writes the file
and the completion callback is correlated BY PATH, because CEF's
callback carries no request id. With `print-pdf-staging` the optional
trailing `PrintPdf.stage` byte makes the helper print into a private
`/tmp/sketerm-webpdf-*` file of its own and name it in the trailing
`EvPrintPdfDone.staged`, the request path staying the correlation key:
that is how a tab on an `on:<host>` helper gets its PDF onto the GUI's
machine (the GUI delivers the staged file through the daemon's durable
transfer, as a download-strip row). A failed staged print is removed
by the helper. DevTools is refused for such a tab: CEF would open the
inspector in a window on the remote host.

The untrusted helper advertises `print-pdf`, `print-pdf-staging` and
`print-pdf-css-page` but serves ONLY a staged print
(`proto.untrustedRefusesPrint`; an unstaged one gets `refuseWithheld`'s
answer at dispatch): a client-named path would let page-driven output
land anywhere the helper's user can write. Its staging file goes into
`$TMPDIR`, which the cleanup supervisor pins inside the private root it
deletes (`stagingDir`; no `$TMPDIR` means no print), never `/tmp`. The
MCP client (`webdrive.deliverStaged`) moves it to the requested path
only when it resolves to a regular file inside that root, and deletes a
late answer nobody collects. `dist/test-web-untrusted.py` `test_32`
(`SKETERM_SMOKE_WEB_UNTRUSTED_PRINT_ONLY`) is the end-to-end proof.

With `print-pdf-css-page` two more `PrintPdf.flags` bits exist, each
independent and combinable with `print_flag_background` and a staged
print: `print_flag_css_page_size` (4) sets CEF's
`prefer_css_page_size`, so an `@page { size }` rule decides the sheet
and `paper`/`print_flag_landscape` only apply to a document without
one; `print_flag_no_margins` (8) sets `margin_type =
PDF_PRINT_MARGIN_NONE`. Measured on CEF 151 (smoke-web 22h2): an
`@page { margin: 0 }` rule is honoured even WITHOUT the no-margins bit,
while a deck that declares no `@page` margin gets the engine's default
margins and each 1080px slide spills onto a second page (6 pages for
3 slides) unless the bit is set. Without the size bit a wider-than-tall
`@page` still turns the named paper LANDSCAPE: that rotation is
Chromium's own and predates the flag. An older helper ignores unknown
flag bits and prints on the named paper, so clients send the bits only
when the capability is advertised. Stage 32d repeats the staged deck
print over the remote (mux channel) helper path.

## Accessibility (0x70 block, capability "a11y")

- **Nothing streams before `a11y_enable` for that view.** Engine-side
  accessibility costs real renderer CPU, and unsolicited tree frames
  would break the backlog rule. Disable stops the stream again
  (smoke-web stage 22k asserts both edges).
- **The accessibility callbacks carry NO browser pointer** — only the
  serialized payload's `ax_tree_id` token. `axResolveView` joins on
  the token a view was last seen with and rebinds an unknown token
  only when exactly ONE view has a11y enabled; with several enabled
  views an unattributable payload is dropped, never guessed.
- The payload shapes documented at the `onAxTreeChange` section header
  were verified empirically on CEF 151 (`SKETERM_WEB_AX_DEBUG=1` dumps
  the raw value as JSON). `checkedState`/`restriction` fold into wire
  state BITS, roles map to ARIA-ish lowercase tokens (kebab-cased
  pass-through for the long tail), and `inlineTextBox` nodes are
  dropped — a child id with no node is defined as an absent child.
- **The post-disconnect drain waits on `cefhost.openBrowsers() == 0`**
  (life-span `on_before_close`), not a fixed pump count: closing an
  a11y-enabled browser needs wall-clock renderer IPC time, and
  `cef_shutdown` with a live browser hangs the helper (stage 23 caught
  exactly that).
- GUI side: `web/axtree.zig` mirrors the stream per face and
  `a11y/webproj.zig` projects the mirror onto the SESSION a11y bus as
  its own accessible application (`Socket.Embed`, Chromium's shape —
  GTK4's internal AT-SPI backend cannot host a foreign subtree).
  `zig build smoke-webax` proves that half against a real private bus
  with no CEF at all.
- **Whether it runs at all is `a11y/detect.zig`, never an inference.**
  It reads `org.a11y.Status` (`ScreenReaderEnabled`, else `IsEnabled`)
  on the SESSION bus, and asks `NameHasOwner` FIRST because
  `org.a11y.Bus` is ACTIVATABLE — a bare property read would start the
  accessibility stack on a desktop that has none. Every failure resolves
  to OFF. `SKETERM_WEB_A11Y` overrides both ways. The probe is a D-Bus
  round trip, so it runs on the same detached worker as the bus connect,
  never on the main loop; a negative answer is cached for 30s only, so a
  reader started later is picked up without a restart.
- **Events are DIFFED against a shadow, and the first publish is
  silent.** A reader that just embedded learns the tree by walking it;
  replaying it as thousands of children-changed signals is pure noise.
  A change bigger than the threshold collapses to one children-changed
  on the root, because a navigation would otherwise emit a per-node
  storm saying the same thing. `Proj.publish` is called after every
  applied frame and is linear in the tree — it deliberately keeps no
  parent in the shadow, since resolving one per node per frame made it
  quadratic in page size.
- **A projected `Action.DoAction` routes OUT through `on_action`**, it
  does not act: `webproj` must not learn how to reach an engine (that is
  what keeps it GLib-free and lets the smoke rig substitute a hook). The
  GUI turns it into real `input_pointer` frames at the node's resolved
  centre — the same trusted path a human click takes, and deliberately
  NOT a DOM `click()`, which is not user-activated and which pages
  reject. The helper keeps no AX tree, so resolving a node to a point is
  necessarily the CLIENT's job. `Component.GrabFocus` stays `false` on
  purpose: the only trusted route back is a pointer event, and clicking
  an element to focus it would also activate it.
- **`org.a11y.atspi.Text` counts CHARACTERS; the wire counts UTF-16.**
  `ev_a11y_caret` (0x76, capability `a11y-caret`) carries the caret and
  selection as UTF-16 code units — the unit the DOM itself defines text
  offsets in, so no engine has to convert — and `axtree.zig` turns them
  into character offsets because it is the only layer that also has the
  node TEXT. Converting at the bus boundary is not pedantry: an
  unsnapped byte offset can split a codepoint, and D-Bus rejects a
  string that is not valid UTF-8, so the whole reply would vanish.
  libatspi reads the caret through the `CaretOffset` PROPERTY, not
  `GetCaretOffset`; both are served, but that is the one that runs.
- **MEASURED CEILING (CEF 151, 2026-08-12): a text SELECTION is
  reported collapsed, and there is no second source for it.**
  `tree_data`'s `sel_anchor_*` / `sel_focus_*` track the caret
  correctly, but the extent never arrives — measured three ways, all in
  smoke-web stage 36: an `<input>` via `setSelectionRange(2,6)` gives
  `a=2@2 f=2@2`, a contenteditable via a DOM Range 2..6 gives
  `a=5@2 f=5@2`, and real shift+Right events give no frame at all.
  Contenteditable is NOT a working case — do not read the collapsed
  contenteditable frame as one. The node attributes carry no
  `textSelStart` / `textSelEnd` either; `axEmitUpdate` (not
  `axPutNode`) looks for them and prefers them for the focused field,
  which is forward-looking code that does nothing until some engine
  fills them in. The "no selection" sentinel the code actually honours
  is `sel_focus_object_id == 0`, not a numeric offset. The wire, the
  mirror and `org.a11y.atspi.Text` all carry a real range — smoke-webax
  proves that half against a live bus — so a braille display gets the
  caret and not the range purely because of the engine.

## DRM: what smoke-web pins, and what it cannot

smoke-web stage 22l probes `navigator.requestMediaKeySystemAccess`
inside `certStage`, on the https page stage 22f proceeded past — EME is
a secure-context API and a `data:` url would reject for the wrong
reason. It asks three times: ClearKey/WebM as the CONTROL (Chromium
implements it in-process, so it answers "yes" wherever EME works at
all), then `com.widevine.alpha` with webm/vp9+opus AND with
mp4/avc1+aac, because upstream CEF ships without proprietary codecs and
a mp4-only probe cannot tell a missing codec from a missing CDM.

MEASURED here (2026-08, both the pinned upstream tarball and the Arch
`cef` package): ClearKey is granted, Widevine is `NotSupportedError` for
both codec families, and neither build ships a `WidevineCdm` directory
next to `libcef.so`. **The CDM is a downloaded component**, so a grant
depends on a user-data dir that a component-updater pass has populated —
which a rig on a throwaway cache directory never has. The stage
therefore reports the refusal distinctly and still passes; what it fails
on is the API not answering, or ClearKey being refused (EME gone, or
the page stopped being a secure context).

A full PLAYBACK proof needs four things this stage deliberately does not
attempt, and all four cost a live external dependency:

- A real CDM on disk (bundle `WidevineCdm/` beside `libcef.so`, or run
  a component-updater pass with network access) — until then every
  Widevine result is about the CDM's absence, not about our config.
- A licence server and an encrypted stream: `MediaKeys` +
  `generateRequest` + a `message` event answered by a real licence, then
  `setMediaKeys` on a `<video>` fed encrypted segments (the EME/MSE
  reference streams, or Shaka's public test vectors).
- Proprietary codecs, hence the DISTRO build: upstream's tarball cannot
  decode the mp4/avc1+aac the commercial services use.
- A pixel assertion that the decoded frames actually reach us. Widevine
  L1 paths can hand back protected buffers that read back BLACK through
  `on_paint`/`on_accelerated_paint`, so "the licence was accepted" is
  not the same claim as "the video is visible in a pane", and only the
  second one is what a user gets.

## WebExtensions (0xB0 block, capability "webext")

MV2/Firefox-flavor extension host. The GUI owns the FILES (install an
unpacked dir in place, or unpack an XPI under
`$XDG_DATA_HOME/sketerm/webext/<id>/`; `src/ui/webext.zig` + its
`registry.json`); the helper LOADS them and reports state. `registry.json` is rewritten WHOLE, so every read-modify-write of it
runs inside a `flock` on `<webext dir>/.registry.lock`
(`webext/registry.zig`) and applies its change, keyed by extension id,
to what is on DISK rather than to `g_exts`. The per-extension install
lock cannot cover this: two processes installing DIFFERENT extensions
hold different locks, both read the old array and one entry vanishes.
`webext_host`
(`webext/host.zig`) owns the registry, `storage.local` persistence and
the **`browser.*` dispatch seam** (`dispatchApi`, keyed on namespace —
`webRequest` is now one of its arms, added WITHOUT restructuring the
dispatch, and the blocking half is documented in its own section below).

- **Content scripts and the `browser.*` bridge reuse the semantic
  channel, they are NOT a second transport.** `semantic.js` gained an
  `ext-*` sub-protocol; the browser process drives injection with the
  same `sketerm.cmd` process message (`sendScript`) and receives calls
  over the same `sketerm.sem` reply message. Do not add a second
  transport, global or secret for webext.
- **An extension gets a real ORIGIN, and its scheme is
  `sketerm-extension://`, NOT `chrome-extension://`.** MEASURED on CEF
  151.3.16 (2026-08-12): `add_custom_scheme("chrome-extension")` returns
  **0** — Chromium owns the name and refuses client registration, and
  CEF's alloy runtime has the extensions component removed, so nothing
  else serves it. `cef_register_scheme_handler_factory` still answers 1
  for it, which is the trap: registration LOOKS fine and every load then
  fails `ERR_BLOCKED_BY_CLIENT` with the factory never once consulted.
  `SKETERM_WEB_SCHEME_DEBUG=1` prints both return values. Firefox has
  its own name too (`moz-extension://`), so extensions cope — they build
  urls with `runtime.getURL`. One that hard-codes the literal
  `chrome-extension:` does not, and that is a real limitation.
  - The HOST is not the id: `uBlock0@raymondhill.net` and
    `{7a7a4a92-…}` are both illegal in a url host, so
    `manifest.originHost` hashes the id to 16 hex digits. Firefox splits
    these the same way (a per-install UUID in the url, the author's id
    in `runtime.id`).
  - The origin table (`webext/origins.zig`) is read from CEF's **IO
    thread**, same shape and same reasoning as `webrequest.slots`, but
    storing the directory BY VALUE so the IO thread never dereferences
    main-thread memory. The negotiated locale is published with it
    because that thread must not scan a directory per request.
  - **An extension's own origin is never filtered.** `filter.zig` and
    the webRequest path both skip it (`onBeforeResourceLoad` returns
    early). It is not web traffic, Firefox draws the same line, and a
    filter list that could block a background page would disable
    extensions at random.
  - **A load with NO frame is the extension's own.** A Web Worker's
    script, a `cef_urlrequest`, a fetch from a worker: `create` gets a
    null frame and cannot attribute the load. Refusing it 403s uBO's
    serializer worker, and `serializeAsync` then stays pending FOREVER —
    uBO's boot stopped mid-sequence with no error anywhere and simply
    never filtered. `web_accessible_resources` gates only loads that DO
    have a frame on another origin.
- **`browser`/`chrome` are published as globals only for a PRIVILEGED
  `ext-inject`** (`priv:true`, from the browser process or the
  extension document's own bootstrap event, and only when the document
  IS that extension's origin).
  Extension pages need the globals before their first statement;
  content scripts must NOT have them, because this is the shared main
  world and a page could then reach an extension's `storage.local`.
  A consequence, measured against Violentmonkey: a content script that
  reads `window.browser` rather than its injected closure parameter
  fails. That is the isolated-world ceiling showing through, not a bug
  with a fix short of an isolated world.
- **This is NOT a true isolated world.** CEF's OSR/capi exposes no way
  to create a content-script world, so each extension runs in its own
  JS CLOSURE in the MAIN world (its own `browser`/`chrome`, its content
  scripts run via `new Function`). The closure isolates the API surface
  and keeps extensions from clobbering each other; it does NOT isolate
  intrinsics, so page and content script still share globals/prototypes.
  If a future CEF grows an isolated-world capi, move injection onto it;
  until then this is the ceiling, pinned by smoke-web stage 33.
- **Background pages are hidden 1x1 windowless browsers** (`View.webext_bg`):
  no frame buffer, never announced to the client, marked `was_hidden`.
  They are navigated TO THE EXTENSION'S OWN ORIGIN — the author's
  `background.page` document, or a generated one listing
  `background.scripts` — so the ENGINE loads the scripts in document
  order, ES modules and all. `injectBackground` is then a no-op and
  exists only as the fallback for a helper whose scheme registration
  failed (that path cannot run a module, and says so).
  `runtime.sendMessage` from a content frame is routed
  content->browser-process->background and the reply back, correlated by
  a process-global gid (`webext_routes`); `tabs.sendMessage` is the same
  table with the roles swapped.
  - The API bootstrap is a CLASSIC `<script src>` at a reserved path
    (`origins.BOOTSTRAP_PATH`), spliced into every extension HTML
    document ahead of every author script. It is not inline because it
    carries the manifest and the message catalogue — uBO's catalogue
    alone is 47KB, far too much to copy out of a slot under a spinlock,
    and reading `Host.exts` from the IO thread is exactly what the
    origin table exists to avoid. A classic script still blocks the
    parser, so ordering is the same either way.
  - **`runtime.reload()` is REAL and must stay real.** uBO's first run
    ends with `vAPI.app.restart()` and a bare `return`: on a
    Chromium-flavoured browser with no stored version it deliberately
    abandons the rest of its boot and waits to be restarted. With
    `reload` stubbed to a no-op it sat forever half-initialised —
    enabled, listening, filtering NOTHING, no error anywhere. It is
    performed on the next poll turn (`Host.webextPump`), never inside
    the call, because it destroys the page whose script is mid-call.
- **A browser process that hosted a background page must `_exit`, not
  return through libc.** MEASURED: after `cef_shutdown` returns cleanly
  (openBrowsers == 0), the normal return-through-`main` exit HANGS
  indefinitely in libc's atexit path — a CEF worker thread outlives
  `cef_shutdown` and the join never returns. `main.zig` therefore runs
  all teardown inside a block (its defers) and then calls `c._exit`.
  This was invisible until background pages existed; do not revert to a
  plain `return`.
- `getManifest`/`getURL`/`i18n.getMessage` resolve SYNCHRONOUSLY in JS
  from constants inlined into the `ext-inject` command (manifest bytes +
  the NEGOTIATED `_locales/<locale>/messages.json` object); storage /
  tabs / sendMessage are async (Promises), matching the Firefox
  `browser.*` shape. `getMessage` expands `$1`/`$name$` placeholders on
  both sides — the JS copy exists because the API is synchronous and a
  Promise would break every caller.
- **An extension id is a label, not authority.** Each enabled extension
  instance has a random 128-bit capability. The privileged bootstrap,
  API calls and results, routed messages and replies, Ports, webRequest
  holds, events and action clicks all carry it; the helper authorises the
  capability first and then verifies the claimed id. Reinstall, toggle,
  `runtime.reload`, removal and helper restart revoke the old instance and
  mint another capability. `ext-revoke` invalidates the old JavaScript API
  object, disconnects its Ports and rejects pending and future calls, so a
  stale page cannot keep using browser authority after its extension dies.
  Keep the capability in `webext/origins.zig`'s IO-thread-owned slot rather
  than reading `Host.exts` from the IO thread.
- **Unsupported asynchronous APIs reject their Promise.** A resolved no-op
  lies to feature detection and lets an extension continue under false
  assumptions. `runtime.getPlatformInfo` and `getBrowserInfo` are real
  resolved values; explicitly unsupported tabs/windows/menus/navigation/
  notification/command/permission methods reject with their API name.
- **`browser.tabs` is real, and the GUI owns it.** The client posts its
  WHOLE tab list as `webext_tabs` (0xB6, capability `webext-tabs`);
  `webext/tabs.zig` DIFFS it against what it held and synthesises MV2's
  `onCreated`/`onUpdated`/`onRemoved`/`onActivated`. Replace-all, like
  `us_script_set`: one frame, no incremental protocol to desynchronise,
  and the events are a function of two consecutive tables rather than of
  a sequence a dropped frame could break. The payload is a JSON array
  because this wire has no repeated-field encoding and a tab list
  changes a few times a minute.
  - **The table is ONE table for every connection, scoped per sender.**
    Two GUIs share one helper (`multi-client`), and each posts only its
    own windows' tabs; `Table.replaceOwner` diffs a post against the
    SENDER's tabs alone and `dropOwner` retires them with the
    connection. Before that, every post from one window read the other
    window's tabs as removed and the next post re-created them, so
    extensions saw every tab churn on every change. A tab id is the
    GUI's view id, so it is windowed through `mapDispatchView` exactly
    as the view id is, or two windows would mint the same `tabId`.
  - **A `webext_set` for a live extension is a REINSTALL, so a joining
    GUI must not re-post.** The re-post quiesced the running instance
    (background page torn down, capability revoked, content scripts
    re-injected) in the window that had it working. The helper keeps
    that contract — stage 40 pins the capability rotation — and the
    GUI side (`webext.publish`) sends only `webext_list_req` for an
    adopted client; toggles and installs post as before.
  - **`tabId` is load-bearing, not decoration.** MV2 defines -1 as "not
    associated with a tab", and uBO's `onBeforeRequest` reads exactly
    that: `if (tabId < 0)` it takes its behind-the-scene path. With the
    old hard-coded -1 it CANCELLED the top-level navigation of every
    page. `view` in the tab record is what maps a helper view back to a
    tab, and it is also how `sender.tab` is answered.
  - **`documentUrl`/`originUrl` are OMITTED for a main-frame request**,
    as MV2 does. Sending the view's previous url there (`about:blank` on
    a fresh view) makes a page third-party to ITSELF and uBO
    strict-blocks the navigation.
- **A `RequestFilter` belongs to ONE listener.** `needFor` returns the
  ids of the listeners whose own filter matched and the frame runs only
  those. This is not a refinement: uBO registers a guard on
  `onBeforeRequest` filtered to its own `web_accessible_resources/*`
  that cancels anything arriving without a secret, so "some listener
  matched, run them all" cancels every page on the web.
- `browserAction` / `pageAction` is REAL and DISTINCT: manifest defaults,
  shared title/icon/popup state, browser-action badge/color/enabled state,
  per-tab overrides, trusted `onClicked`, `pageAction.show`/`hide`, programmatic
  `browserAction.openPopup`, and declared popup pages. A browser action is
  visible by default; a page action is hidden until shown for that tab. The
  GUI renders enabled visible actions in the focused window's focused pane
  and active page, and the helper validates the mirrored active tab before
  accepting an activation. Real process-wide `Window.id` values and
  per-window indices are published. Action state remains cached per active
  tab, but GTK presentation is a separate local gate: focus changes hide or
  restore the cached toolbar without waiting for a helper round trip, and an
  inactive split/window cannot present or activate a late snapshot.
  Popup pages are real extension-origin CEF browsers, not scraped HTML: they
  receive the same privileged bootstrap as background/options pages and
  paint through the ordinary shm/inline frame paths into a GTK popover.
  The popup id range starts at
  `WEBEXT_POPUP_VIEW_BASE` (0x60000000), disjoint from client views,
  DevTools and hidden background pages. Closing the popover posts
  `view_destroy`; destroying its owner or disabling/removing the extension
  closes it from the helper side. Action snapshots are replace-all, but the
  GTK side updates buttons in place when their ids are unchanged so a
  popup does not destroy its own anchor when it updates a badge.
  MV2 makes the two manifest keys mutually exclusive; a package declaring
  both is rejected instead of exposing two namespaces backed by one state.
  JavaScript exposes only the declared MV2 namespace: there is no MV3
  `action` alias, and page actions do not inherit browser-action-only badge
  or enablement methods.
  `openPopup` from a privileged extension page resolves the active tab in
  the focused window and asks that page's native toolbar to run the same
  activation path. It remains pending until the GUI returns the correlated
  append-only `webext_open_popup_result` (0xBB); failure text is UTF-8-safe.
  It shares ONE pending-reply table (`Host.webext_replies`) with routed
  `runtime`/`tabs.sendMessage`, so it inherits their deadline: a GUI that
  drops the 0xBB reply without the view or the extension dying rejects the
  Promise on the next expiry pass instead of parking it forever. Every
  parked extension Promise is answered on every exit — recipient gone,
  extension revoked, table full, deadline — and that is the same iron rule
  the held webRequest, cert and permission decisions follow.
  Content scripts and popup-less/hidden/disabled actions reject.
  **WebExtensions are local-browser only.** Installed-package paths
  belong to the GUI host and there is no package-transfer/remote-registry
  protocol, so remote clients suppress `webext`, `webext-tabs` and
  `webext-action` and receive no extension state. `setIcon` accepts package
  paths, not `ImageData`; popup size remains a fixed 420x520 logical pixels.
- **The former stubs (capability `webext-events`).** REAL now:
  `webRequest.onSendHeaders/onResponseStarted/onCompleted/onErrorOccurred`
  (mailbox notifications to every matching extension, response events
  carrying `statusCode`/`statusLine`/`error`); `webNavigation` events
  (from the load handler; the engine names a document only once it
  commits, so `onBeforeNavigate`+`onCommitted` arrive together at load
  start and `onDOMContentLoaded`+`onCompleted` at load end) and
  `getFrame`/`getAllFrames` (frameId 0 = main, others a hash of CEF's
  frame identifier), gated on the `webNavigation` permission;
  `tabs.executeScript`/`insertCSS`/`removeCSS` (one frame, host
  permission required, run through the semantic bridge as an OBJECT
  command whose `fn` is the code compiled into the command, so a CSP
  forbidding eval still runs it with an undefined result;
  `runAt:"document_start"` after a main-frame `onResponseStarted` waits
  for the new document's load start — where uBO's scriptlets land);
  `tabs.getZoom`; `windows.get/getCurrent/getLastFocused/getAll` from the
  mirrored tab table; `permissions.getAll/contains` and
  `commands.getAll` from the manifest (shortcut `""` = unassigned).
  LOUD failures, per spec: `menus.create` returns its id but reports the
  failure through `runtime.lastError` in its callback and on the
  console; `permissions.request` of anything not held, `tabs.remove`,
  `tabs.setZoom`, `windows.create/update/remove`,
  `notifications.create/clear` reject naming the API;
  `webRequest.onBeforeRedirect/onAuthRequired` and three
  `webNavigation` events the engine has no hook for report
  "never called" on the console at `addListener`. `alarms` and
  `storage.session` are REAL (a timer and an in-memory map cost
  nothing). Anything an
  extension feature-detects — `privacy`, `dns`, `contentScripts`,
  `storage.sync`/`managed`, `filterResponseData` — is deliberately LEFT
  ABSENT, because degrading gracefully is what that detection is for.
- **`storage.local` is merged BY KEY across helper instances.** Every
  browser route is its own helper sharing one `storage.json`; a flush
  used to write the whole in-memory object (last writer wins, the other
  route's keys lost). `storage.Store` keeps a journal of the keys this
  process touched; a flush takes `.storage.lock` (flock), re-reads the
  file, `rebase`s the journal onto it and writes that, and a storage
  call first notices another instance's write (inode/mtime/size) and
  merges it in.
- **Private tabs are visible to extensions** (open product question,
  today's behaviour kept: uBO cancels loads it cannot see). The seam for
  a future per-extension "allow in private" toggle is the tab record:
  `webext_tabs` would carry a `private` flag, `exttabs.Tab` keep it,
  and the three delivery points — `wreqNotifyAll`/`wreqAdvance` (by
  `view_id`), `webNavEvent` and `postTabEvent` — skip extensions not
  allowed in it; `incognito` in `writeTab` becomes that flag.
- Smoke-web stage 33 is the content/background end-to-end proof (a committed fixture under
  `webext/testdata/fixture`): content script injected at document_end
  mutates the DOM + messages the background + `getMessage`; storage.local
  survives a helper restart. It serves the page from a loopback HTTP
  server because content scripts match `http://…`, never a `data:` url.
- Smoke-web stage 40 is the action proof: declared browser/page namespaces
  stay distinct, a hidden page action can be shown and clicked, and a trusted
  browser-action activation opens and paints a real extension-origin popup
  whose first script can call `runtime.getManifest`. It also proves
  `browserAction.openPopup`, popup-less clicks, malformed-id rejection, a
  missing popup asset failing without a view, correlated popup success/failure
  acknowledgement, capability impersonation/revocation/rotation, stale API
  rejection, unsupported Promise rejection, and both teardown directions.
  Ordinary, `about:blank`, `data:`, exact-host HTTP/HTTPS and foreign-extension
  origins cannot read the privileged bootstrap. The exact-origin
  `get_first_party_for_cookies` fallback in `extSchemeCreate` is required
  because CEF can expose the previous frame URL while a parser-blocking
  extension script loads. It must stay exact-origin: broadening it would
  hand the bootstrap (and the capability in it) to another origin.
  Smoke-e2e drives two real split panes and two real GTK toplevels: focus
  moves the sole presented action, inactive toolbars clear, the second
  window's trusted action opens its popup there, and closing it restores the
  first window's cached action.

## Blocking webRequest (MV2) — where the decision goes, and what it costs

`browser.webRequest.onBeforeRequest` / `onBeforeSendHeaders` /
`onHeadersReceived` with the MV2 `["blocking"]` opt. This is the API MV3
removed, and supporting it is the whole reason the extension host targets
the Firefox surface at all.

**The round trip never leaves the helper.** An extension's background
page is a hidden windowless browser THIS process owns, so a decision goes

```
CEF IO thread (on_before_resource_load, holds the request)
  -> hold slot + a byte down the wake pipe
helper main thread (next poll turn)
  -> a `sketerm.cmd` command into the background page
that page's RENDERER process
  -> the MV2 listener runs, returns a BlockingResponse
  -> back over the semantic bridge
helper main thread
  -> apply to the cef_request_t, then cont() or cancel()
```

The GUI is not involved and nothing crosses the mux wire. **There is
deliberately no `webext_request` / `webext_request_decision` frame pair**,
despite what the 0xB4-0xBF reservation originally anticipated: routing the
decision out to the client would add a socket hop, a GUI main-loop turn
and a whole "the client died mid-decision" failure mode to the most
latency-sensitive path in the browser. What 0xB4/0xB5 carry instead is
observability only — `webext_wreq_stats_req` and `ev_webext_wreq_stats`
(matched / held / cancelled / redirected / headers_modified /
headers_received_dropped / timed_out / failed_open, plus the helper's own
hold->answer p50/p95/max in microseconds).

### Precedence with the native blocker

1. `filter.zig` runs FIRST and its CANCEL is FINAL. An extension is never
   asked about a request the built-in engine already refused — MV2 has no
   "uncancel", and asking would put a JS round trip on requests decided in
   nanoseconds.
2. Extensions see everything the native engine let through.
3. EVERY extension whose filters match is consulted (capability
   `webext-events`). A held request is one CHAIN (`Host.wreqAdvance`):
   each matching extension in `webrequest.slots` order for
   `onBeforeRequest`, then again for `onBeforeSendHeaders`, each seeing
   the headers the previous one left. Answers fold through
   `webrequest.Verdict` with Chrome's precedence: any cancel wins and
   ends the chain; otherwise a redirect wins over header edits and a
   later extension's redirect replaces an earlier one; header edits from
   every extension apply in order. Sequential by design: the cost is one
   round trip per extension that BLOCKS on this url, and a request no
   extension blocks on is only per-extension mailbox drops. A late
   answer for a superseded step is dropped by the per-dispatch `gen`.
   An extension that misses the deadline is moved PAST (counted
   `timed_out`/`failed_open`), never waited on and never a cancel.
4. The per-view shield (`intercept_enable`) gates BOTH. "Blocking off for
   this site" has to mean off.

### Every held request is answered, on every path

A request held forever is a page that never finishes loading, with no
error and no way out — the same iron rule the cert and permission
decisions follow. The exits are enumerated at `Host.wreqFailOpen` and
they are: a decision arrived; the deadline passed; the listener became
unreachable between hold and dispatch; the extension was disabled,
removed or reparsed (`wreqAbandonExt`); its background page or the
requesting view was destroyed (`wreqAbandonView`); the helper is shutting
down (`webrequestDeinit`). The hold table is 32 deep and a burst past it
fails open rather than queueing.

**The deadline is 500ms and it CONTINUES the request, never cancels it.**
A broken, wedged or slow extension must cost the user filtering, never
the ability to load a page. `SKETERM_WEB_WREQ_TIMEOUT_MS` overrides it;
smoke-web stage 34c is the canary for both halves (it fires, and it
fails open).

### Measured latency, 2026-08-12

`zig build bench-webreq`. 400 SEQUENTIAL same-origin `fetch()`es per
scenario against a loopback HTTP server, a fresh helper each time,
`--ozone-platform=headless`. Arch Linux, Zig 0.16 ReleaseFast, CEF
151.3.16 (distro `cef`), x86_64. Per-request wall time from the page's
own `performance.now()`; the helper-side number is its own hold->answer
clock.

| scenario | p50 | p95 | delta p50 | helper hold->answer p50/p95 |
|---|---|---|---|---|
| A no extension | 10.3ms | 11.3ms | — | — |
| B0 blocking listener, RequestFilter matches nothing | 10.3ms | 11.2ms | **+0us** | never dispatched |
| B non-blocking listener matching everything | 10.5ms | 11.5ms | +0.2ms | held=0 |
| C blocking, returns `{}` immediately | 11.7ms | 12.5ms | +1.4ms | 1307us / 1558us |
| D blocking, uBO-shaped work | 11.6ms | 12.8ms | +1.3ms | 1298us / 1562us |
| E = C with `SKETERM_WEB_WREQ_SPIN=1` | 10.9ms | 11.8ms | +0.6ms | 552us / 733us |

What the numbers say, plainly:

- **The short-circuit is real.** B0 registers a blocking listener that
  would cancel everything, but its `RequestFilter` names a host the page
  never touches: +0us, and the helper reports it was never dispatched.
  A request no filter matches costs one relaxed atomic load
  (`webrequest.any_listeners`) and a branch.
- **A non-blocking listener does not hold.** B reports `held=0` and costs
  0.2ms — the notification itself, delivered as a fire-and-forget mailbox
  drop whose slot is retired the moment the command is sent, not a hold.
- **A blocking decision costs ~1.3ms, and it is OUR loop, not IPC.** D
  does real uBO-shaped work (hostname map over 2000 rules, token scan,
  12 regexes) and is indistinguishable from C, which returns `{}`: the
  listener's own work is free relative to the trip. E is the proof of
  where the time goes — dropping the poll timeout from 1ms to 0 while a
  decision is outstanding cuts the helper-side trip from 1307us to 552us.
  The floor is the helper's poll/pump granularity, because the renderer's
  answer is only delivered inside `cef_do_message_loop_work`.
- **What would fix it**, in order of how much is left on the table: the
  remaining ~550us is two pump turns plus mojo; a dedicated CEF UI task
  (`cef_post_task`) would not help while WE own the message loop, so the
  real fix is a message pump that can be woken by the renderer's reply
  rather than polled. `external_message_pump` is the CEF-supported shape
  for that and is the next thing to try. Spinning (`WREQ_SPIN=1`) buys
  0.75ms of MEDIAN for a whole core, and a repeat run put its p95 at
  13.2ms against C's 12.5ms — it trades TAIL latency for median, because
  it competes with the engine for CPU. A measurement knob, not a
  default.

1.3ms per blocked subresource is acceptable for a filter list that
cancels a minority of requests and irrelevant for the ones it does not
match (they never reach JS). It would NOT be acceptable if every request
on a page paid it, which is exactly why the short-circuit is a
correctness requirement and not an optimisation.

### The onHeadersReceived ceiling (measured)

`cef_resource_request_handler_t::on_resource_response` takes NO
`cef_callback_t` and returns an int — there is no `RV_CONTINUE_ASYNC`
equivalent anywhere on the response path, so a request CANNOT be paused
while a listener in another process answers. Consequences, all of them
deliberate:

- The `onHeadersReceived` listener DOES run and DOES see the real
  response headers (stage 34d asserts it, via an `X-Stage` header the rig
  serves).
- A `responseHeaders` array it returns is COUNTED
  (`headers_received_dropped`) and dropped, not applied. Nothing pretends
  otherwise, and the counter is on the wire so a client can say so.
- The path that would fix it is taking the whole load over with our own
  `cef_resource_handler_t` and re-issuing it through `cef_urlrequest`.
  That puts credentials, cookies, ranges, streaming and redirects back in
  our hands — a far larger correctness surface than the feature buys, and
  a dead end if a future CEF grows an async response hook. Not done on
  purpose.

`onBeforeRequest` and `onBeforeSendHeaders` have no such caveat: CEF
gives ONE pre-flight callback for both, so a request needing both is
dispatched twice in sequence from the same hold, which is also MV2's
documented ordering. A redirect from the first phase skips the second,
because a redirect restarts the request and its own
`onBeforeSendHeaders` fires on the new load.

### Permissions, and where they are enforced

`webRequest` is required to register any listener and `webRequestBlocking`
to ask for `["blocking"]` — both refused at registration in
`webext/webrequest.zig` (unit-tested in both test roots), so a manifest
that did not ask cannot listen. Per REQUEST, a url must satisfy the
extension's HOST permissions as well as the listener's own
`RequestFilter`, which is why `Registry.hosts` compiles
`permissions` + `host_permissions` once. And a CONTENT SCRIPT may not
register at all — that gate lives in `extApiCall` (`cefhost/webext.zig`), because only
the engine side knows which frame a call arrived on, and a content script
runs in a page's main world where the page could reach it.

### Concurrency

`webrequest.slots` is the ONE piece of shared state in the extension
host: the main thread publishes a stable `*Registry` per extension and
CEF's IO thread reads it under `webrequest.lock` (the repo's spinlock;
`src/ui/panel/events.zig` documents why not a condvar). The registry
pointer is heap-allocated precisely because `Host.exts` is an ArrayList
that reallocates. A slot leaves the table BEFORE its registry is freed —
that ordering is the safety property. Lock order is fixed and never
nested: `webrequest.lock` is taken and released before `g_wreq.lock`
(the hold table), in that direction only. Nothing allocates on the IO
thread; url, method and header JSON go into fixed buffers in the hold
slot, exactly as the intercept log does.

### Tier-1 extension compatibility, measured 2026-08-12

Against the real signed Firefox MV2 builds, unpacked and RUN — not
recalled. `zig build fetch-webext-fixtures` downloads the pinned
uBlock Origin XPI (1.73.0, sha256 `bccc51a7…4786a`) that smoke-web
stage 35b measures; the stage reports itself SKIPPED when it is absent,
because a smoke run must not touch the network.

**uBlock Origin 1.73.0 RUNS and BLOCKS.** Stage 35b asserts it: its
module background page loads at its own origin, its filter lists parse
(~2.4s from launch), and a request the `ublock-filters` list names is
CANCELLED before it reaches the network — the loopback server counts
zero hits on the blocked path for the attempt that blocked, while the
control resource still arrives. The stage seeds uBO's own
`selectedFilterLists` through `storage.local` so it measures ONE named
list rather than whatever EasyList happens to ship this month.

Getting there took six distinct fixes, and every one of them was a
SILENT failure — the extension read as installed, enabled and `ok`
while doing nothing:

1. `background.page` was never executed at all (only `background.scripts`
   was), and its entry point is a `type="module"` with 20+ static
   imports that `new Function` cannot even parse. Fixed by giving the
   extension a real origin and letting the engine load the document.
2. Our own `on_before_resource_load` cancelled the extension origin:
   `ERR_BLOCKED_BY_CLIENT` on the background page itself.
3. The `web_accessible_resources` gate 403'd uBO's serializer WEB
   WORKER (a load with no frame), and `serializeAsync` then never
   settled — the boot stopped mid-sequence.
4. `browserAction.setIcon` was undefined; the TypeError aborted the rest
   of uBO's own startup.
5. Every registered listener ran on every dispatched request, so uBO's
   `web_accessible_resources` guard cancelled every page load.
6. `runtime.reload()` was a no-op, so uBO's first-run
   `vAPI.app.restart()` never came back.

What still does NOT work for uBO, and why:

- **Scriptlets are unverified.** `onResponseStarted` +
  `tabs.executeScript({runAt:"document_start"})` now exist (stage 43),
  but stage 35b does not yet assert a uBO scriptlet ran.
- **Cosmetic filtering is limited** by the shared-world ceiling
  (below): uBO's content scripts run in the page's main world, so its
  scriptlets and page scripts share intrinsics.
- **`filterResponseData` is permanently absent** — no CEF equivalent.
- `onHeadersReceived` decisions are counted and dropped (the measured
  `on_resource_response` ceiling, still true).
- `storage.sync`/`managed`, `privacy`, `dns`, `contentScripts.register`
  and `commands` remain absent; uBO feature-detects all of them.

**Dark Reader, Stylus and Violentmonkey are NOT claimed to work.** They
load and their manifests parse; what was measured of each is recorded in
`docs/SESSION.md`. Violentmonkey specifically fails on the ceiling
above: its content scripts read `window.browser` rather than the
injected closure parameter, and publishing that global for a content
script would hand any page the extension's `storage.local`.

Two items here are CEILINGS rather than TODOs: the shared-world
injection (the CEF OSR limit documented above) and `filterResponseData`.

Stage 34 remains the fixture-based proof of the blocking-webRequest
surface itself (cancel, redirect, header rewriting, `<all_urls>`,
Promise-returning listeners, fail-open); stage 35a proves the LOADING
SHAPE of a real extension with no third-party download (module
background page at its own origin, a real static import, a package
`fetch`, Ports from two frames, object storage defaults, i18n
placeholders); stage 35b is the only one that can answer "does uBlock
Origin block a request", and it does.

## Presentation belongs to GTK, not to us

Frames are `GdkTexture`s on a `GtkPicture` (`webface.zig`). **Never
present them through a `GtkGLArea`.** A GL area's framebuffer is sized
at GTK's INTEGER scale factor (2 on a 1.5x output), so a frame the
engine rendered at the true fractional scale gets upscaled 1.5->2 by the
pass and then downscaled 2->1.5 by the compositor: two resamplings, and
the "text is soft" bug. Measured at 1.5, a 1px-stripe page left the
engine with hard 0/255 edges and reached the screen as `[5,117,127]`
mush. The texture must also sit ON the device pixel grid — a half-pixel
offset destroys 1px detail into uniform gray on its own.

## Measuring anything here

- **This shell exports `LIBGL_ALWAYS_SOFTWARE=1` from `pty.zig`.** Any
  GUI launched from inside a sketerm pane silently renders on llvmpipe,
  which has inverted these results more than once (`glTexSubImage2D` is
  a synchronous memcpy there while GTK's texture upload defers). Use
  `env -u LIBGL_ALWAYS_SOFTWARE` and check the renderer string.
- A host without `/dev/dri` has no GPU path at all; smoke-web stage 24
  reports the software fallback rather than failing, so read it.
- `SKETERM_WEB_STATS=1` prints a per-second line with delivered fps,
  client-side cost, bytes uploaded, GPU imports and PRESENTS (paint
  cycles of the frame clocks showing a web face). Read `presents` first
  when it looks slow: it is the rate the COMPOSITOR will present at and
  it caps everything else (GSK's Vulkan renderer measured roughly half
  the ngl renderer's rate on a 4K surface).
- `SKETERM_WEB_LAT=1` runs the hover latency probe.
- `zig build measure-web` is the latency/sharpness rig; it reproduces a
  fractional 1.5x desktop through sketerm's own compositor.
- **The helper's stderr is a bounded datagram pipe to its owner**
  (`web/diagnostic.zig`, surfaced only as `web_diagnostic`'s 8 KiB excerpt).
  To read it live, start the helper with `SKETERM_WEB_STDERR=/abs/path`:
  `main.zig` appends fd 2 there before anything else runs, so `logLine`,
  `SKETERM_WEB_DEVTOOLS_TRACE`, the engine subprocesses and CEF's own log
  (`SKETERM_WEB_LOG=verbose` raises it) all land in that file and the
  diagnostic excerpt goes empty. Ignored for untrusted helpers. The variable
  must be in the LAUNCHER's environment: the MCP server or GUI for a direct
  helper, the daemon for a broker-owned engine.

## "DevTools open" verdicts are load, not the engine (measured 2026-10-12)

pixelscan's `isDevtoolOpen` is the `devtools-detector` library: every
500ms until the first hit it tries eruda, DevTools custom formatters,
`performance` (`console.table` of 50 refs to a 500-key object costing over
10x the running max of `console.log` of it) and `debugger-checker`
(`Function("debugger")()` over 100ms). With `performance.now()` at 100us
grain, `console.log` reads 0.1ms and the bar for `console.table` is 1.1ms,
which a COLD first call (0.5-0.6ms idle) clears whenever the renderer
thread is preempted. Measured with pixelscan's own module and our listener
attached first: under 20 busy loops on 10 cores, `performance` fired in 1 of
3 helper runs AND 2 of 3 stock Chromium 152 runs; idle, never (0/120
iterations on pixelscan itself); `debugger-checker` never (max 0.2ms).
Warm per-call costs are identical in the helper with the console mirror,
without it (`on_console_message` unset), and in stock Chromium: table/log
0.6-1.25, `debugger` 0-0.1ms. An attached inspector session is a different
order of magnitude: `Runtime.enable` through `execute_dev_tools_method`
made the ratio 193x. So the console mirror stays always on, and nothing is
to be "fixed" in the product for a flip under load. Stage dt in smoke-web
(`SKETERM_SMOKE_WEB_DT_ONLY`) asserts the warm ratio (min of five rounds,
bound 4x) and the `debugger` cost (bound 50ms) of the default helper, so a
change that attaches a DevTools agent or debugger by default fails there;
the Runtime.enable control fails it, the shipped helper measured 1.12x.
When reproducing on a real site from an agent session, unset the session's
`HTTPS_PROXY`/`SSL_CERT_FILE`: the helper honours the proxy and its mitm
CA is not in the engine's store (`ERR_CERT_AUTHORITY_INVALID`).

## The DevTools session and perf ops (0xA6/0xA7, capabilities "web-perf", "web-trace")

`cefhost/devtools_session.zig` is the ONE `cef_dev_tools_message_observer_t`
of a view (`View.devtools`, created by `Host.devtoolsFor` on first use): it
matches method results by message id and KEEPS their payload (in memory, or
streamed into a staging file for a large result), delivers events through an
`EventSink`, fails pending requests on their deadline, on agent detach and on
browser close, and names the method in every failure. Media emulation
(`emulation.Media`) reads its acknowledgment from it; a second observer per
view must not come back. The perf ops (`cefhost/perf.zig`) are metrics
(`Performance.enable`, answered first, then `getMetrics`: pipelined, the
engine answered an EMPTY list), throttle (re-applied at every main-frame load
start) and the profiler (a profile's `{"profile":...}` result is unwrapped
into a private staging file, moved by the client like a staged print).
Rules:

- Registering the observer attaches nothing; the first method does. Nothing
  may send `Runtime.enable` or `Debugger.enable` (see the section above), and
  nothing may run a perf op by default: the dt stage is the check.
- No remote debugging port, ever.
- An agent DETACH is not a dead view. CEF detaches when the contents' agent
  host closes (`CefDevToolsController::AgentHostClosed`); the next method
  attaches a fresh agent WITHOUT the old one's overrides and enabled domains.
  `Session.detaches` counts them: pending methods fail naming the detach,
  `emulation.Media` re-submits the view's media override (navigations wait
  for its new acknowledgment), `perf.pump` re-applies a non-default throttle,
  forgets `Performance.enable` and finishes a running trace with what had
  arrived. Only an override that cannot be re-submitted fails the view.
- `SKETERM_WEB_DEVTOOLS_TRACE=1` logs every method, result and event to
  stderr (`SKETERM_WEB_STDERR`, under "Measuring anything here", puts it in
  a file you can read live).
- Measured: `Tracing.start` through this per-view session succeeds and
  `Tracing.dataCollected` + `Tracing.tracingComplete` arrive; the method
  RESULT of `Tracing.end` did not arrive within 10s, so a tracing client must
  finish on `tracingComplete`, not on that result.
- Tracing (`cefhost/trace.zig`, ops `trace_start`/`trace_stop` behind their
  own capability `web-trace`, so a `web-perf`-only helper is never sent one)
  is the session's ONLY `EventSink` user while a trace runs, and a start is
  refused if another sink is installed. Chunks are appended to a staged file
  from the event callback; everything that sends a method (the end at the
  time limit or the 256 MiB cap, finishing the file) happens in `perf.pump`,
  never inside the callback. The category preset is fixed and never includes
  the V8 sampler, which is why a CPU profile may run alongside. The trace is
  scoped to the view's target: another tab's renderer does not appear.
- The helper root sets `std_options.signal_stack_size = null`: std's 256 KiB
  per-thread alternate signal stack is static TLS, glibc takes static TLS out
  of every thread's stack, and V8's 64 KiB profiler thread then failed to
  start (`CHECK` in `CpuProfiler::StartProcessorIfNotStarted`, renderer
  SIGTRAP at `Profiler.start`). Never give this binary a large `threadlocal`.

`docs/web-perf.md` has the tools.

## Federated sign-in (FedCM, 0x59-0x5B, capability "fedcm")

A page that calls `navigator.credentials.get({identity})` needs an account
chooser, and an Alloy windowless view has no Chrome window to show Chrome's
in: on CEF 158 `IdentityDialogController::ShowLoadingDialog` dereferences the
null window in `TrySetAccountView` and the whole helper dies (CEF issue 4373;
smoke-web reproduced it on a clean tree). CEF's C API has no hook for the
chooser, so the mechanism is the two things the prebuilt engine does offer:

- **`--use-fake-ui-for-fedcm`, WITHOUT a value** (`cefargs.withDefaults`).
  It selects Chromium's content-layer `FakeIdentityRequestDialogController`
  instead of Chrome's. With no value that controller selects NOTHING: every
  dialog waits. With `=<account id>` it signs that account in unasked, which
  is why `cefargs.isFedcmUiSwitch` drops an inherited switch in any spelling
  and a unit test pins it. `FedCmIdPRegistration`, the one thing that
  controller auto-accepts, is off by default; do not enable it.
- **The `FedCm` DevTools domain on every presentable view**
  (`cefhost/fedcm.zig`, through the view's one `devtools_session`):
  `FedCm.dialogShown` becomes `ev_fedcm_dialog`, the client answers with
  `fedcm_decision`, and that becomes `FedCm.selectAccount` /
  `dismissDialog` / `clickDialogButton`. Chromium still does every fetch and
  the token exchange; only "which account" crosses the wire.

What was measured, and the rule each finding left:

- **The DevTools domain alone does not help.** Without the switch the crash
  happens with `FedCm.enable` already sent (the loading dialog precedes any
  interception).
- **This is an agent attached to every page view by default**, the thing the
  "DevTools open" section warns about. Stage dt is the gate and it reads
  0.89x-1.00x / 0us with the agent on: `FedCm.enable` enables a browser-side
  handler and no renderer domain. It must stay the ONLY method sent by
  default, and never `Runtime.enable`.
- **`FedCm.*` method RESULTS never reach the observer** (CEF 158), only the
  events do. So nothing here waits on a result: a method's answer is the
  dialog event that follows, and `submit` forgets its request slot at once.
- **The engine closes a dialog from INSIDE the method that answers it**
  (`dialogClosed` re-enters during `selectAccount`). State is settled before
  the send, never after.
- **The provider's sign-in page is asked for through `on_open_urlfrom_tab`
  with the new-popup disposition.** Left alone, CEF loads it in the ASKING
  page (ending the request) and the controller then closes that page:
  SIGSEGV again. The handler cancels and `fedcm.pump` opens an engine page
  popup (`Host.openEnginePopup`, announced as `ev_page_popup` like an OAuth
  popup), never from inside the callback: creating a browser pumps CEF.
  When the account list arrives the helper closes that popup, which is what
  Chromium does with its own.
- **While the engine waits on that popup, `FedCm.enable` is a NOTREACHED**
  (`ConvertDialogType(kLoginToIdpPopup)` in its handler). An agent that
  detached is therefore not re-enabled while `login_pending` holds; a
  dialog or a main-frame commit ends it.
- **An abandoned sign-in popup cannot be ended from outside.** The engine
  holds the dismiss callback against a popup `WebContents` we never gave it,
  no DevTools method reaches that state, and a second active request is
  refused while the first waits. The helper reports it (`login_abandoned`,
  after a 3s grace for a popup that closes itself a fetch ahead of the list)
  and the client offers the sign-in page again or a reload; only a
  navigation of the view ends the page's wait.

Rules:

- **Fail closed everywhere.** A request nobody answers waits until its page
  navigates: a view without an agent, a client without the capability, a
  dialog type this build does not know. No path selects an account without a
  `fedcm_decision{select}` naming the live dialog.
- **A decision names ONE dialog** (`dialog`, unique per helper process) and
  must fit it (`fedcm.methodFor`): a stale id, another view's id, an index
  past the list or a misfit action is dropped. Nothing is remembered on
  either side, unlike a permission answer.
- **Owner only.** `ev_fedcm_dialog` carries names and addresses: it is posted
  through `fedcm.postOwner` (which clears the observer reply route) and is
  not in `observedEvent`; `observerAllows` refuses `fedcm_decision` whatever
  the lease. Stage fc3 holds both with a controlling observer attached.
- **Every client answers.** The GUI asks its user (`webface/fedcm.zig`); a
  headless driver dismisses and reports it as the view's `federated_signin`
  fact (`webdrive.zig`); a GUI client with no face for the view dismisses.
- **The untrusted helper has no FedCM at all** (`FedCm` in
  `untrusted.chromium_features`, capability withheld, `fedcm_decision`
  refused): the flow ends in a popup it never opens.
- Not supported, and why: a provider that finishes the sign-in from INSIDE
  its popup (`IdentityProvider.resolve()`, the continuation API) or relies on
  `IdentityProvider.close()` alone. Both need Chromium's `IdentityRegistry`
  on the popup's `WebContents`, which only the controller's own popup gets.
  The common flow (the provider reports the sign-in with `Set-Login` or
  `navigator.login.setStatus`) works and is what stage fc drives.

smoke-web stage fc (`SKETERM_SMOKE_WEB_FEDCM_ONLY`) runs a relying party and
an identity provider on loopback against the real engine: provider popup,
account list, the chosen token in the ORIGINAL page (fc1), a returning
account's automatic sign-in (fc2), owner-only delivery and every wrong
answer (fc3), a user close (fc4), an abandoned and reopened sign-in (fc5).

## The headful audit: "looks headful" is a gate (smoke-mcp)

Jelle's direction (2026-10-12): by default the headless helper looks as
headful as possible through REAL behaviour, never spoofing (no page-visible
patch of navigator, console, `Function.prototype.toString` or anything
else; stage gl proves the bridge installs nothing). What the public
detectors read (fingerprint-scan.com's collector, pixelscan, sannysoft's
fp-collect, CreepJS, BotD, devtools-detector) is re-implemented as OUR own
page and judged against stock Chromium:

- `src/smoke/headful_audit.js` + `.html`: one script for three realms (the
  page, the `/frame` iframe, a dedicated Worker). Families: automation
  markers (webdriver value AND where/how it is defined, driver globals and
  document keys, `window.chrome` shape, `eval` length, stack shape, the CDP
  `stack`-getter trick), native-code/lie checks (`toString` over ~1770
  navigator/screen/canvas/WebGL/audio/window functions and getters, also
  through a second realm; getter shape; own props; prototype chains),
  context consistency (worker and iframe facts vs the page, request header
  ORDER per request kind, client hints vs `userAgentData`, fetch metadata),
  geometry, media queries, focus/visibility/rAF pacing, devtools-detector's
  tricks, permissions, WebGL/WebGPU/canvas/audio/codecs/key systems/voices/
  devices/keyboard map, navigator and window feature surface, storage quota,
  Intl, UA-CH high entropy, and per click: isTrusted, the pointer sequence,
  mouse compatibility events, hold, pointer properties. Each check posts
  `{id, family, value, detail}`; `value` is normalised (no versions, raw
  timings bucketed) so Chromium 152 and CEF 151 compare; `detail` is for
  people.
- `src/smoke/headful_audit_reference.json`: the reference, stock Chromium
  headful on a sketerm display (launch_app, real seat click), with its
  date and host notes. This host has no GPU, so WebGL is blocklisted there.
- `src/smoke/headful_audit.zig`: THE classification (`TABLE`) plus the
  loopback `Server`, `compare` and the table printer. `must_match`: a
  difference is a bug and fails the stage; `host`: depends on the machine,
  reported; `accepted`: an honest difference, reported, with `why`. An id
  the table does not know fails closed, and so does a classified id the
  page stopped reporting; a unit test (both test roots) holds the table and
  the reference to the same id set. `Entry.replay` gives a check a stricter
  class for the `motion:"replay"` click (a direct click is documented as
  machine-shaped).

Run it alone: `SKETERM_SMOKE_MCP_HEADFUL_ONLY=1 zig build smoke-mcp` (the
full smoke-mcp runs it last). It serves the page on loopback, opens it with
`web_open` in the default config and with `web_webgl = hardware`, clicks
the probe direct and replayed (a generated pack), and prints one table per
round: check, class, verdict, sketerm value, reference value. Refresh the
reference with `SKETERM_SMOKE_MCP_HEADFUL_REFERENCE=/abs/out.json zig build
smoke-mcp` (`SKETERM_SMOKE_MCP_HEADFUL_BROWSER` picks the browser, default
`chromium`) and review the diff before committing it. To add a check: add it
to the page with a NORMALISED value, classify it in `TABLE` (a non-
`must_match` class needs its `why`), refresh the reference, run the stage.
Unset `HTTPS_PROXY`/`SSL_CERT_FILE` first (the proxy note above).

Measured 2026-10-12 (CEF 151 helper vs Chromium 152, this GPU-less host),
identical in both configs, re-measured 2026-10-14 after the headless lane
got synthesized geometry. The `must_match` failures still open, which keep
the full smoke-mcp red until they are fixed:

- `kbd.layout_map`: `navigator.keyboard.getLayoutMap()` is empty (48
  entries in Chromium, from the Wayland keymap). See "Keyboard layout map
  and EyeDropper" below.
- `win.features`: no `window.EyeDropper` (Chromium has it). Same section.

Fixed 2026-10-14: `geo.screen_is_viewport` / `geo.outer_exceeds_inner`
(the MCP view WAS the screen and `outer*` equalled `inner*`), and the two
rows that were `host` until the headless lane copied the reference's
window, `geo.window_at_origin` and `input.screen_offset` (`[0,0]`, now
`[26,107]` like Chromium), are `must_match` now. See "The MCP headless
lane: synthesized geometry" below.

Fixed: `ctx.hdr_order_worker` (2026-10-12). A dedicated Worker's script
request sent `User-Agent` right after `Accept`; Chromium sends it after
`Referer`. Not the 151/152 skew and not our handler: CEF's request proxy
(`InterceptedRequestHandlerWrapper::OnBeforeRequest`,
`libcef/browser/net_service/resource_request_handler_wrapper.cc`) does
`SetHeaderIfMissing(User-Agent)` on EVERY proxied request BEFORE asking
the client for a handler, and only takes back the `Accept-Language` it
inserts the same way. Blink sets its own `User-Agent` on documents,
iframes, scripts and `fetch` (so the insert is a no-op there); a worker's
script is fetched browser-side with none. Measured: our handler returning
null for every request left the worker's order as it was AND moved
`Accept-Language` up on every kind (CEF only removes its insertion on the
handler path), so the handler is not the cause. `onBeforeResourceLoad`
now drops the inserted `User-Agent` for `RT_WORKER`
(`intercept.userAgentInsertedByCef`), and the network stack adds the same
value at Chromium's position (`ctx.hdr_ua` checks the value). Shared and
service worker scripts are fetched the same way but are NOT measured, so
they are not in the list. Changing a request's header map makes CEF
regenerate it in its sorted map order, which is why this is limited to
requests whose map holds only `Accept` plus CEF's own insertions.

Reported, not gated: `gfx.webgl*` (SwiftShader under `auto`, none under
`hardware` exactly as Chromium), `media.codecs_proprietary` (no H.264/AAC
in CEF's distribution), `input.moves_before_down` / `input.hold` for the
direct click (one move, zero hold: documented; the replayed click holds
and matches), and the host rows (`focus.has_focus` was false in Chromium
until the first click, audio devices, voices).
Everything else matched, including every automation marker, the
`toString` scan in both realms, worker/iframe facts, devtools-detector's
tricks, permissions, client hints, ClearKey and the storage quota.

## Real geometry for GUI views (`view_screen`, capability "view-screen")

A windowless browser knows no screen: CEF asks the client for the view
rect (`get_view_rect`, its origin is the view's screen position), the
screen (`get_screen_info` `rect` / `available_rect`: `screen.*`), the
root window (`get_root_screen_rect`: `outerWidth/Height`, `screenX/Y`;
unanswered, the engine uses the view rect) and, per mouse event, the
screen point of a view point (`get_screen_point`: `MouseEvent.screenX/Y`,
device px on Linux; unanswered, CEF uses the VIEW point, so the view
rect's origin never reaches an event). Until 2026-10-12 every answer was
the view itself at the origin, so a page in a GUI tab saw a screen the
size of its viewport and no window chrome; until 2026-10-14
`get_screen_point` was not installed, so `screenX - clientX` stayed 0
even with a report (the headful audit's `input.screen_offset` showed
it). It answers only for a view with a report (`screengeom.screenPoint`),
so a client that never sends one keeps CEF's own answer.

The GUI face now reports what it really knows (`ui/webface/screen.zig`):
the GdkMonitor the window is on (logical px, its layout origin), the
toplevel's size (`gtk_widget_get_width/height` of the native, which is
the xdg window geometry, shadow excluded) and the view's top-left in it
(`gtk_widget_compute_point`). Wayland gives a client neither a window
position nor a work area, so the window sits at its monitor's origin and
`avail` is the whole monitor. MEASURED 2026-10-12, headful Chromium 152
on a 1920x1080 sketerm display: `screen` and `avail` 1920x1080 at 0,0,
`outer` 945x1060 = the compositor's window size, `inner` 913x931, and
`screenX/Y` 10,10, which is Chrome's own default placement (WindowSizer),
not something Wayland told it; the GUI reports the monitor origin
instead (the audit runs the MCP lane only, which copies Chrome's 10,10).
Sent after `view_create`, on resize,
realize, `enter-monitor`, a scale change and the surface's `layout`
(toplevel resize), only when it changed; the helper (`Host.setScreen`)
answers a change with `notify_screen_info_changed` (which also re-sends
the window rect to the renderer) and `was_resized`. The mapping into the
engine's space is `screengeom.zig` (pure, both test roots): logical
under the `screen_info` lever, physical under `zoom` (the zoom-lever
values are NOT measured: this host has no GPU, so the GUI's helper runs
headless ozone here).

Skew: the GUI sends the frame only to a helper that advertises the
capability, and a helper keeps view == screen for a client that never
sends it. `SKETERM_WEB_DISABLE_VIEW_SCREEN` makes a new helper look old.
smoke-e2e `webScreenStage` (`SKETERM_SMOKE_E2E_WEB_SCREEN_ONLY=1`)
asserts the real values on sketerm's own display, and with that
variable set asserts the old ones. A monitor's own geometry changing
under a window that stays on it (a mode change) is not watched.

### The MCP headless lane: synthesized geometry (decided 2026-10-14)

A headless view has no monitor and no window, so `webdrive.Engine`
reports SYNTHESIZED geometry through the same frame, computed in ONE
place, `screengeom.headless` (pure, both test roots): `screen` and
`avail` are `[mcp] web_screen` (`[mcp.<name>]` overrides; default
1920x1080) at 0,0; the window is the viewport + 32 x 129 px (headful
Chromium's 945x1060 around 913x931); it sits at 10,10 (Chrome's
WindowSizer default), pulled back toward 0 when it would leave the
screen; the view sits at 16,97 inside it. That offset is MEASURED, not
assumed: the committed reference's `input.screen_offset` is [26,107] at
window 10,10, so the bottom border (32) is not the side border (16). A
window that does not fit the configured screen moves to 2560x1440, then
3840x2160, then a screen of the window's own size. Everything is logical
px; device-scale emulation does not change the report (the lever
mapping above does).

ORDER is what makes the first document see it, and it was measured: a
report sent right after `view_create_url` lost to that create's own
first navigation (the page parsed with the new `screen` but `outer ==
inner` and `screenX` 0, the root rect not yet re-sent). So the helper
now HOLDS a report naming a view that does not exist yet
(`Host.pending_screen`, beside `pending_media`, taken by
`registerViewWith`, dropped with the id or the connection by
`dropPending`) and advertises that as `view-screen-early`; the engine
sends the report BEFORE `view_create*` to such a helper, else right
after the create (a helper with `view-screen` only: best effort, it can
race). A report for a view another client owns is ignored, never held;
a full table (`MAX_POLICY_VIEWS`) refuses. It is resent on
`Engine.resize` and for every adopted popup (its own window, already
created by the engine, so after the fact), each time only when it
differs from the view's `sent_screen`. A helper without `view-screen`
gets nothing (`capabilities.web_screen` is then null);
`web_screen_source` says built_in/config/profile. A mouse event's
screen position needed `get_screen_point` (above), or the click offset
stayed `[0,0]` behind a believable window. smoke-mcp `webScreenStage`
(`SKETERM_SMOKE_MCP_WEBSCREEN_ONLY=1`) proves the values the FIRST
document parses with, a real click's `screenX - clientX`, the resize,
the ladder, the pull-back, both config sources and the old-helper path.

## Keyboard layout map and EyeDropper (investigated 2026-10-12, unchanged)

- **`navigator.keyboard.getLayoutMap()` is empty in every helper, whatever
  the ozone platform.** Blink asks the widget's view
  (`RenderWidgetHostImpl::GetKeyboardLayoutMap` -> the view);
  `CefRenderWidgetHostViewOSR` does not override it, so the base
  `RenderWidgetHostViewBase::GetKeyboardLayoutMap` answers
  `NOTIMPLEMENTED_LOG_ONCE(); return {}`. Aura's view (a windowed browser)
  answers `WindowTreeHost::GetKeyboardLayoutMap()` ->
  `ui::GenerateDomKeyboardLayoutMap()`, which on Wayland ozone is the
  compositor's XKB keymap and on headless ozone the
  `StubKeyboardLayoutEngine` (no keymap of the user's at all). No CEF
  client API carries a layout map, so the GUI cannot supply one. Real
  fixes: a CEF patch overriding `GetKeyboardLayoutMap` in the OSR view
  (a libcef we build ourselves), or a windowed browser on a Wayland
  ozone (the open architecture question).
- **`window.EyeDropper` is off at the FEATURE level, not in Blink.** The
  browser process runs with `--disable-features=...,EyeDropper,...`
  (read off the helper's utility-process command line); it is not in
  CEF's sources at our commit (`DisableFeatureByDefault` there lists
  others), not ours (`cefargs`), and not in Chromium's field-trial testing
  config. Stock `chromium --headless=new` 152 exposes it, and
  `--enable-features=EyeDropper` or `--enable-blink-features=EyeDropperAPI`
  on the helper brings `window.EyeDropper` back (measured). Not enabled:
  the constructor alone would be a lie, since `open()` reaches
  `WebContentsDelegate::OpenEyeDropper`, which CEF's alloy/OSR delegate
  does not implement and no CEF handler forwards to a client, so the
  promise could only fail. A real picker needs a CEF patch adding that
  callback (the GUI could then sample its own presented frame) or the
  windowed Chrome-style browser, whose views eye dropper Chrome ships.

## Cookies and site data: what the engine will and will not do

The 0xC8 block (capability `sitedata`) is served from CEF's cookie
manager plus one request-context verb, and TWO of the four things a
site-data panel wants have no browser-process API at all. Both are
reported to the client in `EvSitedataDone.detail` rather than papered
over, and both are measured, not assumed:

- **A context's jar is an IMMEDIATE child of `root_cache_path`.** CEF's
  chrome runtime resolves `CefRequestContextSettings.cache_path`
  through Chrome's `ProfileManager`, which only accepts a profile
  directory whose PARENT is the user-data dir. The nested
  `{profile_dir}/contexts/{key}` this used to build was refused with a
  bare `ERROR:chrome_browser_context.cc:116 Cannot create profile at
  path` — a LOG LINE, not a failure return — so every named container
  quietly ran with no profile of its own. Nothing above the log said
  so; it was found by writing a cookie in a container and looking for
  it afterwards.
- **Reference ownership across the C API, in BOTH directions: every
  ref-counted struct that crosses the boundary carries exactly one
  reference owned by the RECEIVER.** This is what CEF's translator
  generates, not a convention: `libcef_dll/cpptoc/cpptoc_ref_counted.h`
  `Wrap()` adds "a reference to our wrapper object that will be released
  once our structure arrives on the other side", and its `Unwrap()`
  "Release[s] the reference to our wrapper object that was added before
  the structure was passed back to us"; `tools/make_ctocpp_impl.py`
  emits `CppToC_Wrap(arg)` for every `refptr_diff` argument of a client
  callback (and per ELEMENT of a `refptr_vec_diff_byref_const` such as a
  V8 handler's `arguments`, with no restore), `tools/make_cpptoc_impl.py`
  emits `CppToC_Unwrap(arg)` for every `refptr_same` argument we pass
  and `CppToC_Wrap(_retval)` for every struct we get back. So: an
  argument libcef hands one of our `callconv(.c)` callbacks is OURS to
  release (`releaseArg`, a `defer` per argument at the top of every
  callback; a callback that KEEPS the object, such as a held
  `cef_callback_t` or `on_after_created`'s adopted browser, keeps that
  very reference and adds none), a struct we pass into libcef is
  consumed (add_ref first if we still need it), and a struct returned
  to us is released when we are done. Before 2026-08-29 the callbacks
  released nothing, which measured as ~9 kB of browser-process RSS per
  HTTP request with no plateau, and `wreqConsider`/`adoptBrowser`
  add-ref'd on top of references they already owned.
- **`contextForSpawn` hands out an ADD-REF'd reference.**
  `create_browser_sync` wraps the `cef_request_context_t*` with
  `CefRequestContextCToCpp::Wrap`, which TAKES ownership (CToCpp
  wrappers transfer, they never add — the same rule `visit_url_cookies`
  documents below). Passing the registry's own reference therefore
  freed the context after the FIRST browser, and the second view in the
  same container segfaulted the helper on a freed vtable.
- **CEF 151 cannot combine shared storage with per-context proxy
  routing — this is why a browser route is a whole helper INSTANCE per
  route, not a context inside one profile.**
  `CefRequestContext::CreateContext(other, handler)` returns a distinct C
  API object for which `IsSharingWith(other)` is true, but `IsSame(other)`
  is ALSO true: the two contexts share the preference manager, so a proxy
  set on one reroutes BOTH. Measured with two real SOCKS5 tunnels: after
  installing the second context's proxy, every request — the first
  context's included — traversed that one proxy, and the first context's
  proxy saw nothing at all. There is therefore no way to give two
  storage-sharing contexts two different egress routes, and a route gets
  its own helper process with its own profile and a plain fixed-server
  proxy instead. The probe frames that measured this were removed; they
  live on the `spike/cef-routing-experiments` branch.
- **A routed instance FAILS CLOSED** (`Host.route_refusal`). The proxy
  and the WebRTC policy that keeps UDP inside it (`webrtc.ip_handling_policy
  = disable_non_proxied_udp`, set per request context by `routeContext`)
  are applied to the global context at `install` and to every container
  context at create; the first refusal ends the instance's service: every
  `view_create*` is answered `ev_view_create_failed` with the sentence,
  `requireContext` refuses revivals, popups and background pages, filter
  fetches never start, and each client is told right after `hello_ack`
  (`ev_route_refused`, 0x93) — the GUI fails that route's client with
  the reason, Reload retries with a fresh helper. Before this a refused
  global proxy only logged a line, and every un-containered tab on a Tor
  instance browsed direct. `SKETERM_WEB_FAIL_PROXY` /
  `SKETERM_WEB_FAIL_WEBRTC_POLICY` are the deterministic refusal seams;
  smoke-web's route stage proves both the refusal and, by gathering ICE
  candidates on a routed and a direct helper, that the policy holds.
- **A caller-given proxy is a route of its own (`proxy:<url>`, `Kind.proxy`).**
  `proxy:socks5h://HOST:PORT` or `proxy:http://HOST:PORT`, nothing else:
  `route.ProxyUrl` refuses `socks5://` (local DNS in every client but
  Chromium), credentials, a path, a missing or leading-zero port. The url
  is the instance key, so views on one proxy share a helper. The helper's
  `--proxy` is ALWAYS Chromium's spelling (`ProxyScheme.chromium`:
  `socks5`, which Chromium resolves remotely, or `http`), so an older
  helper given a proxy route applies it correctly; `main.zig` now refuses
  any `--proxy` `ProxyUrl.parseChromium` does not accept, because Chromium
  takes a malformed one and browses direct. A proxy route also passes
  `--proxy-decides-addresses` (`Kind.proxyDecidesAddresses`, proxy only:
  Tor's and `via:`'s proxies are sketerm's plumbing, and `127.0.0.1` via a
  mux host is that host's loopback): every net policy installed on that
  instance skips the LITERAL private-address refusal
  (`Policy.proxy_decides_addresses`, set by the helper, never from the
  wire), since the proxy resolves every page host and is the authority on
  what is reachable. The host allow-list, schemes, budgets and every
  untrusted restriction still apply on top.
- **Untrusted mode takes direct, tor and proxy routes
  (`Kind.untrustedServable`).** The restricted helper's Chromium opens no
  Internet socket (seccomp; `--host-resolver-rules=MAP * ~NOTFOUND`), so
  its broker is its only network. Started with `--proxy`, `main.zig` hands
  the broker the curl spelling (`socks5h://`, never curl's local-DNS
  `socks5://`) through `sk_web_untrusted_start(dir, proxy)`; each job
  resolves the PROXY host itself (before its Landlock, which then admits
  the proxy's port alone and no DNS port), gives curl the numeric proxy url
  with an empty `NOPROXY`, and `sk_open_socket` admits exactly that
  address, family and port, loopback included, and nothing else;
  `allow_private` has no effect there. Curl therefore never resolves a page
  host (the native test interposes `getaddrinfo` and counts zero lookups;
  its `SK_OPEN_SOCKET_OBSERVE` seam records every socket curl asked for).
  An unreachable or refusing proxy fails the load as `untrusted_broker`.
  The Chromium side gets the route's proxy as a preference exactly as any
  routed instance does (`Host.install`/`routeContext`, fail closed via
  `route_refusal`), which is why `buildCefArgv` omits `--no-proxy-server`
  for a routed browser process: it would pin the proxy to direct at
  command-line precedence. That proxy is defence in depth only: what does
  not go through the broker (websocket, prefetch, preconnect, DNS
  prefetch, service workers) is refused by `restrictedRequest`, the
  context prefs (`network_prediction_options`, `dns_prefetching`) and
  ultimately the seccomp filter, so it reaches no network on any route.
  Tor needs no mechanism of its own here; `via:` is not wired in.
- **A malformed proxy preference is NOT protected by `pac_mandatory`.**
  Of the two PAC forms, only `{mode:"pac_script", pac_url:"data:..."}`
  works: it routes per-URL and fails CLOSED when the proxy is
  unreachable. The INLINE `{mode:"pac_script", pac_script:"..."}` key is
  a silent fail-OPEN — `set_preference` RETURNS SUCCESS, Chromium logs
  `Proxy settings request PAC script but do not specify its URL. Falling
  back to direct connection.`, and traffic goes DIRECT despite
  `pac_mandatory:true`. A caller that builds a proxy preference must
  validate its own shape; a success return from `set_preference` proves
  nothing about whether the traffic is actually proxied.
- **The headless MCP client now points `--cache-dir` at a DURABLE
  store**, not at its volatile instance dir: `$XDG_STATE_HOME/sketerm/
  web-profiles/<instance-key>/` (`src/ipc/webprofiles.zig`). No helper
  code changed — CEF simply requires a persistent context's
  `cache_path` to be a child of `root_cache_path`, so the jars can only
  live under the helper's own cache dir. That client refuses a named
  profile outright unless BOTH `contexts` and `contexts-fail-closed`
  are advertised, because with only the first an unknown context
  silently resolves through the shared jar. Context 0 is NOT an
  in-memory jar, although `settings.cache_path` is never set and CEF's
  header calls that "incognito": with `root_cache_path` set, the global
  context's cookies and localStorage land in `<root>/Default` and
  survive a graceful helper restart (measured 2026-10-09; smoke-mcp's
  `webPersistStage` asserts it, and `flushProfileStores` flushes that
  jar too). Only an ephemeral context is a throwaway.
**Enforced network policy (0x86 block, capability `net-policy`).** The
pure decision half lives in `src/web/netpolicy.zig` (std-only, both
test roots); the gate runs it inline in `on_before_resource_load`, so a
refusal cancels a request BEFORE any socket is touched. Enforcement
order on that path is filter engine -> policy -> extension webRequest:
a filter or policy cancel is final and an extension is never asked.
Facts that bound the design, each measured:

- **CEF re-enters `on_before_resource_load` for a server redirect**,
  with the request IDENTIFIER unchanged across the chain (the
  completion callback matches the FIRST ring entry). The ordinary host
  gate therefore IS the redirect defence — no `on_resource_redirect`
  handler exists — and "a live ring entry already carries this id" is
  what names a denial `redirect_host`.
- **Response-side ceilings are real:** headers cannot be held
  (`on_resource_response` has no callback) and a body cannot be
  pre-empted, so `max_bytes` is accounted in
  `on_resource_load_complete` and means "the response that CROSSES the
  cap completes; the NEXT request is refused". The `deadline_ms` sweep
  (`flushNetPolicy`, once per poll) issues one `stop_load` for a load
  already streaming past its deadline.
- **In ORDINARY mode slot-less traffic is unpoliced** (service workers,
  `cef_urlrequest` — and, measured live: CEF's favicon fetcher probes
  through a browserless URLRequest BESIDE the browser-path favicon
  request the gate correctly denies). Untrusted mode closes that lane
  with the per-context
  `cef_request_context_handler_t::get_resource_request_handler` and
  `disable_default_handling`, so browserless loads have no fallback.
- **In ORDINARY mode private-address refusal is LITERAL only**: no
  resolver runs on this path, so a hostname that merely RESOLVES to a
  private address passes — the positive host allow-list is the real
  defence. The literal classifier in `netpolicy.zig` mirrors the C
  connect-time one in `vendor/web_untrusted.c` range for range (a table
  test pins it); the C one is what untrusted mode enforces, on the actual
  socket address, plus this host's own interface addresses.
- The policy install is `net_policy_set` BEFORE the `view_create*`
  naming the view; the slot is found-or-created so the pre-create frame
  sticks — the same fix `intercept_set` needed for a pre-create shield
  toggle. With `net-policy-ack` the install and every replacement are
  answered by a serial-correlated ack, and an untrusted view is created
  only after its install was acknowledged.

- **There is no per-origin cache clear.** `cef_request_context_t` has
  exactly one cache verb, `clear_http_cache`, and it drops the WHOLE
  context. A view in a container therefore loses only that container's
  cache; a view on the shared jar loses every site's. Reported as
  `cache-whole-context`.
- **localStorage / sessionStorage / IndexedDB / Cache Storage have no
  C API.** Chromium clears them through `BrowsingDataRemover`, which
  CEF does not expose, so `Host.clearPageStorage` runs script IN the
  document instead. That only works while the view is still ON the
  origin being cleared; a request for any other origin is reported as
  `storage-skipped-origin` and nothing is claimed. Do not "fix" this by
  navigating the view to the origin first — that would load a page the
  user did not ask for.
- **Deletion goes through the VISITOR, never `delete_cookies(url,…)`.**
  The url-only form of `delete_cookies` is documented to delete host
  cookies and spare DOMAIN cookies, so "clear this site's cookies"
  would silently leave the `.example.com` ones behind. Visiting with
  `deleteCookie = 1` deletes both and yields an exact removed count.
- **`CookieJob` (`cefhost/cookies.zig`) and subscription `FilterFetch`
  (`cefhost/intercept.zig`) are the REALLY refcounted client-side
  structs of the helper** (everything else is a
  process-lifetime static with a no-op refcount). `visit_url_cookies`
  TAKES ownership of the visitor
  reference — CEF's CToCpp wrappers transfer, they never add — and may
  drop it before the call even returns when the manager refuses. The
  job is therefore created with two references and one is released
  after the call, so the return value is still readable when the answer
  is composed. The final release is both the "visiting finished" signal
  and the free, which is why the reply is posted from there and from
  nowhere else.

Cookie VALUES never cross the wire: `ev_cookies` carries names, scopes,
flags and the value's LENGTH. smoke-web stage 31 asserts the value byte
string is absent from the frame, so a future "just add the value, it is
convenient" change fails there.

## Cookie synchronisation across helper instances (0xE0 block, capability "cookie-sync")

A browser ROUTE is a whole helper INSTANCE with its own profile (the
measurement two sections up is why). That buys routing correctness by
construction — a Tor instance has no direct path — and costs a shared
identity, because separate profiles mean separate cookie jars. This block
buys the identity back. The GUI subscribes each client with
`cookie_sync_enable` and fans every observed change out to the others;
the helper never talks to another helper.

Four facts, each measured, each load-bearing:

- **`can_save_cookie` sees `Set-Cookie` RESPONSE HEADERS AND NOTHING
  ELSE.** A `document.cookie` write never touches the network stack, so
  there is no resource request to filter and the filter never fires;
  neither does anything see a script-side DELETE, since no response
  header carries a removal. Measured by running smoke-web stage 42 with
  the reconcile pushed out to 600s: the header phase still passed and the
  script phase failed with "a document.cookie write reached NEITHER
  observer". A header-only implementation therefore loses every
  JS-set token and every logout, silently. Both observers are required.
- **The reconcile is the other half.** A periodic `visit_all_cookies`
  walk per context, diffed against a shadow of last-known state
  (`SKETERM_WEB_COOKIE_SYNC_MS`, default 3s). Header writes are still
  emitted immediately and folded into the same shadow, so the walk does
  not re-emit them.
- **Loop prevention is STRUCTURAL, not a timing window.** An apply marks
  the identity `pending` BEFORE the engine call and settles the shadow in
  the engine's completion callback, so a reconcile landing between the
  two skips that identity — neither ordering of the two async events can
  emit a spurious change. Two normalisations the engine forces: the
  shadow is keyed on the DOTLESS domain (`set_cookie` with a non-empty
  domain reads back with a leading dot, so 140 applies looked like 140
  removals plus 140 adds), and a settled apply sets a one-shot `adopt`
  flag so the engine's own rewriting is learned silently. Measured: 283
  forwarded changes before, 1 after, then zero.
- **Two engine limits that read as bugs in our code.** Chromium CLAMPS a
  cookie expiry to 400 days, so a far-future date comes back as
  today+400d and looks like a dropped expiry; and `set_cookie`
  re-stamps `creation`/`last_access`, so those two do not survive a round
  trip. Everything that matters does: value, `Secure`, `HttpOnly`,
  `SameSite`, priority, path, domain, expiry and persistence.

Deletion goes through `delete_cookies(url, name)` — the NAMED form,
because the url-only form spares domain cookies, which is exactly how a
logout fails to propagate. `cookie_dump_req` is PAGED (`SYNC_DUMP_PAGE`
128 cookies or `SYNC_DUMP_PAGE_BYTES` 512KB, whichever first) so a large
jar seeds a new instance without one enormous frame; the cursor is an
index into the engine's visit order, so a write between pages can shift
the tail by one — it is a seed the change stream then keeps current, not
a transactional snapshot. A value over 4096 bytes is skipped by the
IO-thread mailbox (fixed buffers; nothing allocates on CEF's IO thread)
and picked up by the reconcile instead — late, never truncated.

Nothing streams before `cookie_sync_enable`, and `cookie_sync_enable{0}`
stops both the walk and the IO-thread observer: the reconcile is linear
in jar size per pass, so a client that subscribes and never unsubscribes
pays it forever. smoke-web stage 42 is the proof, across two real
helpers with separate `--cache-dir`s.

## Observers: one client watching another's views (capability "observe", 0xF0 block)

Under `multi-client` a view is OWNER-SCOPED: `find` refuses it to any
other dispatching connection and every view-carrying event routes to
the owner alone. The 0xF0 block is the deliberate hole in that wall,
and it is how the GUI's Watch / Take control on an assistant's browser
works: the GUI connects to the ASSISTANT's helper socket as a second
client and observes the assistant's views, so the assistant's pages
are ordinary `WebFace` pages in a web tab (address bar, page sidebar,
find, everything) rather than a mirror of pixels in a forwarded
window. `src/ui/webwatch.zig` is the GUI side; `webpresence.zig`
resolves the helper socket from the MCP instance layout for both the
GUI and the daemon's `web_helper_connect` (the remote-assistant form).

The shape, and why each part is what it is:

- **Announcements are opt-in** (`observe_enable`): one
  `ev_observe_view{present}` per observable page of every OTHER
  connection (url, title, geometry, owner conn id, opener), then one
  per page spawned (`createViewAt` after a successful spawn, and a
  page popup once its browser is adopted) or destroyed. Observable is
  `Host.observable`: `presentable` (pages, never extension chrome or
  inspectors) AND owned by a real connection.
- **An observer names the target under an ALIAS it minted**
  (`observe_subscribe{view, target}`): `view` is windowed at the edge
  like `view_create`'s id, `target` is the engine-global id from the
  announcement and crosses untranslated. From then on the observer's
  own frames for the alias are re-addressed at the server edge
  (`xlateIn`): `Host.aliasOf` says it is an alias, `protocol.observerAllows`
  gates the tag on the lease, `dispatch_alias` is set and `view` becomes
  the target. `find` admits the foreign view only under `dispatch_alias`,
  and `routeFor` answers the dispatching observer under its alias, so a
  synchronous reply to an observer's request never reaches the owner.
  `view_destroy`/`view_show`/`view_hide` on an alias are served at the
  edge as unsubscribe/resume/pause and never reach the engine.
- **Observers ALWAYS get in-band frames** (`frame_inline`, or encoded
  frames once they ask, below), whatever their own views use: no memfd
  to dup, no dma-buf to share, identical over a bridged remote helper. `shipInline` is the one band encoder for the owner's
  inline path and the observer path (`shipDamage` drains a
  `frameflow.Damage` rect list into it); each subscription keeps a
  merge-and-flush `dirty` list with the same `max_frame_backlog`
  backpressure, refilled per paint in `observeDamage` and drained per
  poll in `flushObservers`. A subscribe (and a resume) seeds the alias
  with the stored nav state, title (`View.title`/`nav_*` exist for
  this) and the whole live surface.
- **Encoded, acknowledged frames replace `frame_inline` on request**
  (capability `frames-encoded`, 0xD2-0xD4). `frame_encode{view,
  codecs}` names an observer alias (allowed whatever the lease: it
  changes only how THIS connection receives pixels it may see) or an
  owned INLINE view (a memfd/dma-buf view is left alone), with the
  vcodec ids the client decodes in its order; empty is lossless only.
  The helper then keeps a `frameenc.Stream` on the `Sub`/`View`
  (`enc`): paints only feed churn and merge damage, and a logical
  frame is cut from the LIVE `View.map` only while fewer than
  `proto.ENCODED_WINDOW` (2) are unacknowledged. The route is
  `surfenc.Surface`'s: hot AND photographic AND a negotiated codec AND
  even dims is ONE whole-surface tile, else pixcodec regions banded
  and split across messages under `ENCODED_MSG_BUDGET`; the final
  message has `last = 1` and `frame_ack` (cumulative, a stale serial
  ignored) answers it. The first lossless frame after video repaints
  the whole surface, so lossy pixels never outlive an animation. A
  new subscription, a resume, a resize and every `frame_encode`
  (re-opt) restart at a keyframe of the whole surface, which is also
  how a client that cannot decode asks for one or drops to lossless.
  The GUI opts in every in-band view once `hello_ack` advertises the
  capability, offering video only when the connection is REMOTE
  (`Client.isRemote`: a bridged observer or a `web_helper_open`
  helper); a local watch gets lossless + the ack window. It decodes
  through `frameenc.Receiver` (the shared `vcodec.StreamDecoder`) and
  acks after applying, whatever became of the frame. A helper without
  the capability, and a client that never asks, keep `frame_inline`
  exactly as before. smoke-web stage enc measures a click through a
  throttled 2 MiB/s relay on a noise page: encoded+video ~150 ms,
  encoded lossless ~1.2 s, legacy `frame_inline` ~3.6 s.
- **Which events fan out is `observedEvent`**: page state (title, nav
  state, load, load error, cursor, favicon, scroll, crash) to every
  subscriber; input answers (context menu, find results) to
  controlling ones; everything else (cert and permission holds,
  downloads, popups, semantic and a11y streams, engine chrome) stays
  the owner's. A controlling observer's own request is still answered
  through `routeFor` whatever the kind.
- **Geometry and identity are the owner's.** `view_resize`, discard,
  zoom, contexts, semantic, a11y and devtools are refused for an alias
  regardless of lease (dropped, the connection kept: `error.ObserveDropped`
  is not a protocol violation). The GUI letterboxes the owner-sized
  frame (`src/web/watchgeom.zig`) and maps input back through the fit.
  A target resize re-posts `ev_observe_state` so the fit follows.
- **Ends are announced, never inferred**: a destroyed target posts
  `ev_observe_state{ended}` per subscription and `ev_observe_view{gone}`
  to every announcing connection; an observer's disconnect drops only
  its subscriptions (`observeDropConn`); an owner's disconnect destroys
  its views through the ordinary sweep, which ends every subscription
  on them. smoke-web stages ob1-ob7 pin all of it, and smoke-e2e's
  assistant web watch stage drives the real GUI through the chip.

## The presenter: watch-along pixels for a session-mode helper (capability "presenter")

**What it is for now (2026-08-30).** Watch / Take control from the
assistant chip and the Session Overview no longer attach the web
session's app session; they open the pages as browser pages through
the observe block above. The presenter's toplevels are therefore NOT
the GUI's watch surface any more. What still rides on the web session
and its presenter: page AUDIO (the helper's `PULSE_SERVER` is the
session's hub, so a viewer hears the assistant's page), the session's
LIFETIME as the assistant's browsing (enumerable, `web_session` in
`capabilities`, the 60s no-client TTL reaping a leaked helper), a
`sketerm mux attach` or `sketerm app` viewer on a host with no GUI
observe path, and smoke-mcp's presenter stage, which is the end-to-end
proof that a session-mode helper renders. Do not delete it on the
strength of the GUI not using it; do not route the GUI back onto it.

`webdrive.zig` starts the MCP's helper as a Wayland CLIENT of a mux
app session so a human can attach to it, but an OSR browser creates no
toplevel, and until 2026-08-29 an attached viewer saw audio and
liveness and no pixels. `src/web/presenter.zig` closes that: it is a
hand-rolled Wayland client (raw `wlhost/wire.zig` framing, no
libwayland -- the helper links libc and CEF only) that mirrors every
PRESENTABLE view (`Host.presentable`: pages, never background pages,
action popups or inspectors) as one `xdg_toplevel` on the hub, app_id
`dev.sker.sketerm.web`, title following the page title. From there the
whole existing app-session machinery applies with no new GUI protocol:
Session Overview lists it, a mux viewer attaches read-only, the pane's
"AI attached" chip and driven accent light up, Take Control hands the
seat over, and remote forwarding carries it like any app.

Rules, each of which was a bug in waiting:

- **Armed by `SKETERM_WEB_PRESENTER=1` and NOTHING else.** A
  `WAYLAND_DISPLAY` is not consent: a helper the GUI spawned inherits
  the user's real compositor, and presenting its hidden panes there
  would put a browser window on the desktop per tab. Only a launcher
  that started the helper as a hub's client sets the flag (webdrive's
  session-mode fork), and smoke-web stage mc1 asserts a helper without
  it never advertises `presenter`. The capability is a REPORTED fact:
  `hello_ack` carries it only after the handshake with the hub
  succeeded, and `capabilities` reports it as `web_watch` from there,
  never from "session mode is on".
- **Startup order.** The presenter arms in `Server.run` right after
  `Host.install`, before the first client is accepted: the first paint
  of the first view must already have a toplevel to land in. Its
  registry/bind roundtrips are bounded (3s) and any failure disarms it
  with one log line; the helper serves exactly as before. The
  `LD_PRELOAD` re-exec preserves the environment, so the flag and
  `WAYLAND_DISPLAY` survive it, and the ozone choice is unaffected: the
  presenter is a second, independent client of the same display that
  CEF's ozone layer talks to.
- **One loop.** The display fd joins `server.step`'s poll set
  (POLLOUT when the outbox backed up) and `Host.presenterPump` runs
  between `watchdog` and `webextPump`. No thread, no blocking read: a
  presenter that cannot write its pool descriptor within 500ms disarms
  rather than stall CEF's message loop.
- **Frame pacing is the hub's.** A paint copies its dirty rects into a
  free buffer of a two-buffer wl_shm pool, damages, requests a frame
  callback and commits; while that callback is outstanding or both
  buffers are held, later paints only widen the pending damage rect
  (`FrameGate`, pure and unit-tested). The next flush copies the union
  from the helper's LIVE frame buffer (`View.map`, the same memory the
  wire client reads), so the newest pixels win and a slow viewer never
  accumulates a queue. The toplevel is pinned to the view's physical
  size with `set_min_size`/`set_max_size`; a viewer cannot resize the
  assistant's viewport, only look at it. A view resize retires the pool
  and the next paint mints a new one; `dropBrowser` (destroy and
  discard alike) takes the toplevel down, and a revived view repaints
  into a fresh one.
- **Input maps onto the wire's own input frames.** Seat events on a
  presenter surface become `Host.pointer`/`scroll`/`key` calls with the
  protocol's vocabulary: surface coordinates divided by the view's
  scale, evdev buttons to the protocol's 0/1/2, xkb modifier masks to
  `mod_*` bits (the presenter mirrors those constants and cefhost
  asserts they match), and keycodes to XKB keysyms through the hub's
  own compiled keymap (received over SCM_RIGHTS, inverted with
  `ipc/xkblayout.zig`) plus a fixed table for the keys no character map
  names. The daemon already drops input from non-controllers, so the
  helper applies whatever reaches it: a viewer with the lease drives the
  assistant's page exactly as the assistant's own trusted input does,
  and the assistant's semantic tools keep working underneath.
- **Why a presenter surface and not a windowed browser.** A windowed
  CEF browser would move the frame source out of `on_paint`, breaking
  the shm/inline frame paths, the MCP screenshots and every rig that
  reads `View.map`; and CEF 151 cannot promote a windowless browser
  anyway (the DevTools section above measured that). Mirroring the
  buffer the helper already owns costs one memcpy of the damaged rows
  per presented frame and changes nothing about how the engine renders.

smoke-mcp's presenter stage is the end-to-end proof against the REAL
helper: `web_open` on a solid-colour loopback page, a viewer attached
to the web session through the mux client with a replica compositor
(`wlhost/compositor.zig` view callbacks), a toplevel whose title is the
page title and whose frame carries the page colour, then a seat click
injected through the viewer that the page answers by changing its title.

## Build and packaging

`zig build web` needs CEF: either `zig build fetch-cef` (the pinned
upstream tarball, checksum-verified into the build cache) or a system
install via `-Dcef-include=/usr/include/cef -Dcef-lib=/usr/lib/cef`.
`-Dcef-runtime-dir` points the rpath and the `LD_PRELOAD` re-exec at the
installed location. The Arch package depends on distro `cef` and builds
against it, which is what the user actually runs — **verify smoke-web
against both**, since upstream ships WITHOUT proprietary codecs (no
H.264/AAC) while the distro build enables them.

## Downloads (0x78 block, capabilities "downloads" + "download-start")

`download-staging` adds the optional trailing `DownloadDecide.stage` byte:
with a non-empty path and `stage=1`, the helper allocates a private file
and reports its absolute path in the optional `EvDownloadProgress.path`.
Failed staging files are removed; completed ones belong to the client's
delivery workflow. The GUI submits a durable daemon transfer from the
helper's host to the chosen destination, consuming staging only after a
verified delivery. Old helpers are never asked to stage. `download-errors`
adds `EvDownloadProgress.interrupt_reason` after that path; it is CEF's
integer interrupt reason, translated by `web/download.zig` without CEF deps.
Legacy frames default both new fields to empty/zero. A download retry starts
the web request over, while a delivery retry reuses the completed file and
the transfer ledger token. Late offers for expired/canceled requests are declined.

Every download's TARGET decision is held for the client: `can_download`
returns 1, `on_before_download` keeps the callback and posts
`ev_download_offer`, and only a `download_decide` naming a path lets the
engine write anything. The client, never the engine, decides where bytes
land — including for a download the client itself asked for.

- **A held offer is now BOUNDED** (`download_hold_ms`, 5 minutes). It
  has to be long enough for a human at a save dialog and finite because
  a client that does not understand these frames leaves Chromium's
  target determiner waiting forever: the page's `a.click()` reports
  success, a temp file appears and is reaped, and no error exists on any
  side. That was the field failure, and the client-side fix (answering
  the frames) does not remove the need for the helper to be safe against
  a client that does not. The expiry takes `download_cancel`'s exact
  path and leaves the entry for the ENGINE's terminal update to retire:
  `cancelDl` continues the held callback into a throwaway `/tmp` path
  the engine has yet to create, so marking the entry failed in the same
  flush unlinked that path before it existed and dropped the cancel
  request with the entry — the download then completed into `/tmp`.
- **`download_start` (0x7C) downloads a url through the view's own
  browser**, so the request carries that browser's cookies, session and
  route. CEF gives no way to correlate `start_download` with the
  `DownloadItem` it produces — not even by url, which redirects rewrite
  — so the join is FIFO per view (`Host.dl_pending` / `dlPendingReq`)
  and the offer carries the client's `req` back in an optional trailing
  field. A page-initiated download racing an asked-for one can take the
  tag; the cost is a mislabelled row, never a lost file.
- **Every start is ANSWERED.** No view, no browser (a discarded view),
  no `start_download` in this build, an allocation failure, a url the
  engine declines to download at all (it navigates instead, or refuses
  the scheme — no callback ever fires, so `dl_start_wait_ms` is the only
  signal there is), and a view destroyed mid-flight all post
  `ev_download_progress{id = 0, failed = 1, req}`. The one shape that
  cannot be routed is a view id belonging to no connection, because this
  wire routes replies BY view; a client only asks for views it holds.
- smoke-web stage 22j covers the held offer, the decided path and the
  cancel; stage 22j2 covers `download_start`, the echoed request id and
  the immediate refusal. smoke-mcp's download stage is the end-to-end
  half (a url fetched to a caller's path, and a page-initiated download
  landing in the XDG download directory).

## Uploads and file choosers (0x7D-0x7F and 0xED-0xEE, capabilities "upload" and "upload-staging")

`cefhost/upload.zig`. A client arms files for a view (`upload_arm`), clicks
the page's upload control with trusted input, and gets `ev_upload` back.
A client driving pages nobody else operates also sends `upload_watch`,
which keeps every chooser of the view intercepted and reports the ones
nobody armed (`ev_upload` with `req` 0). Everything goes through the
view's DevTools session, never through `cef_dialog_handler_t`:

- **A windowless view's file chooser never reaches `get_dialog_handler`**
  (measured on CEF 151, headless and Wayland ozone alike: the getter is
  not called at all). Do not build on `on_file_dialog`.
- **An un-intercepted chooser stalls the page.** After a trusted click on
  an `<input type=file>` the page's timers stop and neither an eval nor a
  navigation is answered again; the helper itself stays responsive. This
  is why `webdrive` sends `upload_watch` for every view it creates: an
  intercepted chooser that gets no files leaves the page running, and
  `web_act`/`web_key` then report `file_chooser`. The GUI sends it too
  (`ui/webface/upload.zig`, once `hello_ack` names the capability) and
  answers each report with sketerm's own file picker.
- The working sequence is `Page.enable`, then
  `Page.setInterceptFileChooserDialog {enabled:true}`, the click,
  `Page.fileChooserOpened` (it names the input's `backendNodeId` and
  `selectSingle`/`selectMultiple`), then `DOM.setFileInputFiles` on that
  node. The page sees trusted `input`/`change` events and is not stalled.
  `Page.enable` is browser-side only; the ban on `Runtime.enable` and
  `Debugger.enable` stands, and the HELPER still attaches nothing by
  default (smoke-web's dt stage): the agent comes with a client's watch
  or arm.
- `upload.sync` is the one place the interception is turned on or off:
  on while a watch or an armed upload wants it, re-sent when the session
  is new (a revived browser) or its agent detached, off otherwise.
- The chooser event has its OWN hook on the session (`Session.chooser`),
  apart from the single `events` sink, so an upload and a trace never
  contend.
- No DevTools method is sent from inside the event callback: an armed
  chooser is recorded there and answered from `upload.pump` (the host
  watchdog); an unarmed one is only posted, at once, so the client sees
  it while the act that opened it is still settling.
- Several files armed for a single-file input set NOTHING
  (`upload_too_many`); a later upload on the same input still works
  (smoke-mcp `webUploadStage` pins that, and the unarmed click).
- An untrusted helper withholds the capability and refuses both frames.
- **A chooser can be answered after the fact.** An unarmed report carries
  `EvUpload.chooser`; `upload_arm` naming it sets the files on that
  chooser's remembered input instead of arming. That is the person's
  path: the GUI cannot know a chooser is coming, so it picks afterwards.
  A stale id answers `upload_failed`.
- **Every client of a view sees every `ev_upload`.** An observer's
  requests carry `upload_req_observer` (the top bit) so its outcome is
  never taken for the owner's; a controlling observer may send
  `upload_arm` (`observerAllows`), a view-only one may not. The GUI shows
  its picker for an OBSERVED page only while it holds control.
- **A folder input cannot be filled, and says so.** `DOM.setFileInputFiles`
  on an `<input webkitdirectory>` answers SUCCESS and sets nothing
  (measured on CEF 151: no change event, the field stays as it was).
  Blink turns it into a directory enumeration that the embedder must
  serve, and a windowless view serves none; a file dropped on one takes
  the same road. So the helper describes the node first
  (`DOM.describeNode`, phase `describing`) and answers
  `upload_folder_input` for one, instead of reporting an upload that did
  not happen. `web_upload` refuses a folder PATH before clicking.
- **The helper reads the files on ITS machine, so a GUI on another host
  delivers them first** (`ui/webface/upload.zig`). `upload_stage` asks
  the helper for a private tree (`<staging>/sketerm-webup-XXXXXX/<i>/`,
  one subdirectory per file so each keeps its name), the GUI's transfer
  service copies every pick into it (`submitDelivery`, the road a staged
  remote download takes in the other direction, visible and cancellable
  in the transfers panel), and only then is the chooser answered with
  the delivered paths. The helper removes the tree WITH THE VIEW, never
  after the set: a page reads a file it was handed lazily. Without
  "upload-staging" the GUI says the other machine needs an update.
  smoke-e2e `webUploadPickerStage(remote)` covers delivery, the page
  reading it, and the removal.

## ERR_NETWORK_CHANGED: retried once, reported as a retry (capability "load-retry")

Chromium's Linux network-change notifier watches netlink and counts ANY
interface coming or going as an IP change; a Docker container starting
adds a `veth` pair and touches a bridge, which is enough. It then
deliberately aborts every in-flight connection with
`ERR_NETWORK_CHANGED` (-21), main-frame navigations included. Measured
2026-09-02 on a host running Testcontainers: a page that had just
passed a Cloudflare challenge died with "Your connection was
interrupted", and in-page `fetch` calls rejected at the same moment.
CEF exposes no way to widen the notifier's hard-coded ignore list, so
the helper heals the one case whose meaning is "nothing about the
request was wrong":

- **`onLoadError` re-issues the main-frame load ONCE on exactly that
  code** and posts `ev_load_retry{view, code, url, msg}` (0x4B) instead
  of `ev_load_error`; the retried load then reports through `ev_load`
  like any other. The retried load failing again, with any code, is
  the ordinary `ev_load_error`. `web/loadretry.zig` is the rule and the
  budget (std-only, both test roots): reset by a client navigation,
  spent by the retry, settled by the retried document's commit. CEF
  fires `on_load_start` only for a COMMITTED document (an error page is
  `on_load_error` and never starts a load), which is what makes "the
  next start is a new document with its own budget" sound.
- **Only the document is healed.** A rejected in-page `fetch` is the
  page's own script failing, and only the caller knows whether running
  it again is safe. Background pages and action popups are not retried
  either; they have no client waiting on a document.
- **Client side, headless only.** `webdrive.View.load_retry` keeps the
  record until THIS client's next navigation request
  (`navfault.navigationRequested`), not the next started load, because
  the retried load's own start is the first thing to follow it. The
  MCP results carry it as `load_retry` beside `load_error` and say so
  in the text lane; it never blocks a settle. The GUI face shows
  nothing: an overlay would flash for the milliseconds the reload
  takes.
- **The proof is stage nc, and it injects the fault.** A real
  interface change needs root, so `SKETERM_WEB_FAULT_NET_CHANGED=<n>`
  arms `onGetResourceHandler` to answer the next `n` main-frame http(s)
  requests with a resource handler whose response is that net error
  (`cef_response_t.set_error`), which fails the navigation through the
  same path a real one takes. One blink: one retry, no error, the
  server sees exactly the retried page request. Two blinks: one retry,
  then the -21 error, nothing reached the server, and the next client
  navigation loads.

## Response-body capture (0x8B-0x8F, capability "capture")

`capture_set` installs a per-view filter + bounded store; the client pulls
metadata (`capture_list_req`) and body chunks (`capture_body_req`), nothing
is streamed. The store is `web/capture.zig` (pure, both test roots); the
engine half is `cefhost/capture.zig`. It hangs off the intercept slot
(`ISlot.cap`), so it shares the log's `seq`, survives navigations and
discards (only `freeView` unregisters the slot), and is found-or-created so
the install can precede `view_create*`. Facts that shaped it, each MEASURED
on CEF 151 by smoke-web stage cap:

- **The response filter sees the DECODED body.** A gzip response arrives
  decompressed, which is exactly "what the page received". The filter is
  pass-through (it never changes a byte) and is handed out only for an
  exchange the capture already matched; every other response gets NO filter.
- **The request body is still readable in `get_resource_response_filter`**,
  so it is read there, after the mime test: nothing an unmatched exchange
  carries is ever buffered.
- **The stream ends BEFORE `on_resource_load_complete`**, and an exchange is
  listed only once BOTH have happened (`Store.settle`), so "complete" is never
  claimed for a body that may still grow, and a failure that cuts a stream
  still arrives as a failure.
- **A body the page never reads keeps its load open**: the filter has seen
  every byte and been released, but load-complete does not fire until the
  renderer drains the body (or the page leaves, which settles it). Such an
  exchange stays in flight, listed only with `flag_in_flight`, its bytes
  readable. Do not "fix" this by finishing on stream end alone.
- **Cursor, not seq, pages the list.** The cursor is assigned at finish, so
  a slow response whose seq sits below one already listed is not skipped;
  `seq` stays the `web_network` join key (the newest ring entry for a
  redirected request, the one whose url is the response's).

Concurrency follows `util/spinlock.zig`: the IO thread takes a store
reference under the intercept lock and works outside it; the store's own
lock never covers an allocation or a big copy (reserve, copy, then link).
Entries and chunks are freed only on the main thread, which is what lets it
read immutable parts outside the lock. A `RespFilter` owns a store reference,
so a reinstall or view destroy never frees memory under a streaming body.

## Eval result size: the cut must be visible

`semantic.js`'s serializer cut every STRING at `EVAL_MAXSTR` (4000)
without a marker, so a 40KB string arrived as ~4046 bytes of perfectly
valid JSON and every consumer downstream believed that was the whole
value. The budget now travels with the request (`SemEval.max_str`,
optional trailing field; `Host.evalMaxStr` clamps it to
`proto.MAX_EVAL_STR`) and a cut is a described placeholder —
`{__kind:"string", text, total_chars, truncated}` — like every other
degradation this serializer performs. Two consequences worth keeping:
the CSP-spliced retry must carry the SAME budget (it is part of
`Pending`, exactly like the await flag and the timeout), and a result
whose JSON exceeds `proto.MAX_EVAL_JSON` is answered as an error naming
its size rather than dropped by `post`'s `catch {}` — a dropped reply
costs the caller its entire 120s deadline and explains nothing.

## Pushed per-view stream (0xF8 block, capabilities "web-stream" + "stream-audio")

`stream_open{view, req, audio}` answers `ev_stream_open{view, req, path,
token, err}` (posted by `server.zig` in the client's own ids, because a
refusal may name no view); `stream_close{view}`; every end of an opened
stream posts `ev_stream_closed{view, reason}` once. The stream itself is
the binary V1 format in `stream.zig` (pure, both test roots) served by
`streamsrv.zig` (sockets, CEF-free, both test roots) with the engine
half in `cefhost/stream.zig`.

- **The poll loop owns every stream.** Stream fds join `server.step`'s
  poll set and `Host.streamPump` services them non-blocking after
  `flushInline`, so an MCP client waiting on a control reply never
  stalls input or paint, and no thread exists.
- **One stream per view, one attempt per token.** The socket is a 0600
  node beside the helper socket with a random name; the first frame must
  be AUTH with the 32-hex token, and that frame spends the token and
  unlinks the socket whether it matched or not. Nobody authenticated
  within `proto.STREAM_CONNECT_MS` also ends it.
- **No frame is ever queued.** Damage unions in `stream.Dirty`; a frame
  is cut from the LIVE `View.map` (plus the `<select>` widget composed
  over it, `View.widget_*`) only when fewer than two frame ends are
  unacknowledged and the bounded transmit buffer takes the next 1MiB
  band. ACK is cumulative and must name an outstanding serial.
- **Stream mods are CEF event-flag bits**, translated to `proto.mod_*`
  by `stream.modsToProto` at the engine seam; key names go through
  `webkeys.parseChord`. A client disconnect, a blur, a view teardown or
  any stream end releases every key and button the client still holds.
- **A streamed view behaves like a window someone is using.** AUTH
  focuses it (`Stream.focused`, set by the glue once the view is awake),
  a FOCUS 0 blurs it, and a press, a key down or TEXT on a blurred view
  refocuses it first (`focusForInput`). KEY frames are typing: a key with
  no client keycode gets the US-keyboard XKB keycode of its keysym
  (`keymap.physKey` over the embedded US keymap), so `KeyboardEvent.code`
  is `KeyA`, never empty. TEXT stays the paste path (`typeText`, CHAR
  events only); MCP `set_value` types through `Host.typeKeys`, a down/up
  per character inside a Shift press where the level needs one.
- **Popups follow a stream that asked** (`stream_open.popups`, capability
  `stream-popups`). `claimPopupBrowser` calls `streamFollowPopup`: the
  popup gets a raw stream under the opener stream's owner (inheriting its
  audio choice and popup-following), the owner an unsolicited
  `ev_stream_open` with `req` 0, and the opener's peer a `POPUP` frame
  (`stream.encodePopup`) queued in `Stream.popup_out` until AUTH and room.
  POPUP is a helper-to-peer tag only such a stream ever sees, because a
  V1 peer ends the connection on an unknown tag.
- **Audio is the engine's loopback capture, and it MUTES the page.**
  Read from the CEF source at the installed commit (708dc14,
  `alloy_browser_host_impl.cc` / `audio_capturer.cc` /
  `audio_loopback_stream_creator.cc`): `GetAudioParameters` is asked
  ONLY when a page turns audible and no capturer exists, the capturer
  lives until the page has been quiet for 2s (`kRecentlyAudibleTimeout`)
  or the browser dies, and the loopback stream is created with
  `mute_source = true`. There is no API to start or stop it on demand.
  Consequences, all deliberate: the audio slot is claimed at
  `stream_open` (not AUTH) so an audible edge in between is caught; a
  page ALREADY audible when the stream opens is captured from its next
  inaudible->audible edge, unless a capture is still live from an
  earlier stream, which the new stream attaches to
  (`AudioTable.captures`); after the stream closes the page stays
  muted until it has been quiet for 2s. "Inaudible" is the audio
  service's own measure (`services/audio/output_stream.cc`): power
  below -72.2 dBFS for more than 100ms, or the page's output stream
  pausing; the 2s only applies while a capturer exists.
  **`set_audio_muted` cannot force an edge** (checked, Chromium
  152.0.7977.83): muting only toggles the controller's LOCAL output
  (`OutputController::ToggleLocalOutput`) while `power_monitor_` keeps
  scanning the rendered data, so a muted page stays audible. `pts` is `capture_time - TimeTicks()` in ms;
  MEASURED on Linux (2026-10-07) it reads as epoch milliseconds, so a
  client must treat it as an increasing capture clock only, never as a
  wall time or a monotonic-clock reading. PCM crosses from CEF's audio thread through
  `streamsrv.audio`, static, bounded (0.5s per stream) and spinlocked;
  a drop or a timestamp jump resets the queue instead of stitching a
  gap, and the loop encodes 20ms Opus with `mux/opuscodec.zig`. The
  open reports audio only when that encoder started.
- **Input is budgeted per poll turn** (`streamsrv.EVENTS_PER_TURN`,
  `TEXT_BYTES_PER_TURN`, reads bounded by `IN_CAP`; a Text frame is at
  most `stream.MAX_TEXT` bytes), so a flooding client cannot starve the
  control sockets or CEF's pump. Held mouse buttons reach the engine as
  CEF button flags reconstructed from `stream.Held`, never from the
  client's mods. Releases never revive a discarded view.
- **Where the sockets go:** `--stream-dir`, else beside `--socket`, else
  (a `--socket-fd` helper) a private `mkdtemp` directory under
  `$XDG_RUNTIME_DIR` (or `/tmp`), removed at exit.
- **GPU helpers refuse streams**: dma-buf frames never enter this
  process, so there is nothing to cut bands from.
- **Encoded streams are opt-in and reuse frameenc** (capability
  `stream-encoded`). `stream_open`'s optional trailing `encoding` +
  `codecs` (written only for an encoded open, so a raw open stays the V1
  bytes) gives the `srv.Stream` a `frameenc.Stream`: the SAME encoder,
  route and ack window as encoded watch-along frames, bounded to the
  stream's 4 MiB frame cap (`frameenc.Limits.within`). Its messages are
  `frame_encoded` payloads under stream tag 7 (`ENCODED`); only the tag
  byte is patched. A logical frame is cut into `enc_out` only once the
  previous one is fully written, and SURFACE waits for that too, so a
  client never sees SURFACE inside a logical frame. Raw DAMAGE/FRAME_END
  never appear on an encoded stream, and its ACK of a serial no longer
  awaited is ignored (frameenc may abandon a frame). The cut reads the
  live map, composing the `<select>` popup over a scratch copy only while
  one shows. smoke-mcp's `streamEncodedStage` decodes a real helper's
  stream and proves the raw fallback with `SKETERM_WEB_DISABLE_STREAM_ENCODED`.

## Recorded-motion replay (0xE8 block, capability "motion-replay")

`web_act` click/hover used to TELEPORT (one move, then press and release
at the same instant), `set_value` typed at machine-flat intervals and a
wheel scroll was one delta. With `motion = replay` the helper replays a
person's RECORDED motion instead. The design is Jelle's (2026-10-12):
the recorder is a native GTK window (`src/ui/motiontrainer.zig`), replay
is opt-in per call with a configurable default (built-in `direct`), and
only the trainer records; live use never is.

- **The client sends the pack, the helper executes.** `motion_pack`
  (0xE8) carries the validated pack file in bounded chunks
  (`proto.MOTION_CHUNK`, whole pack at most `MOTION_PACK_MAX`), once per
  CONNECTION; the completing chunk is parsed with the same pure
  `src/motion/pack.zig` and answered by `ev_motion_pack` (0xE9) with the
  counts, or a refusal that leaves the connection with NO pack. So an
  `on:<host>` helper needs no files on its host, and one client's motion
  is never replayed for another. `webdrive` re-sends it at every
  handshake (`MotionLink`).
- **What a pack may hold is decided in ONE place.** `pack.zig`'s
  `Reach/Burst/Idle.problem`, `durationOk` and the `MAX_*` caps are what
  `parse` refuses AND what the trainer's recorder drops at record time and
  filters again at `Session.write`. A recorder-side check with its own
  threshold is how a 440-reach session became unsaveable (a click 60 s
  after its target appeared); never add one. The trainer can continue an
  installed pack (`Session.load`: one device class, one clock) and
  autosaves drafts to `$XDG_STATE_HOME/sketerm/motion-draft-<name>.json`.
- **Planning is pure, execution is a timer.** `src/motion/replay.zig`
  picks the reach nearest (distance, direction, target width) excluding
  the connection's last `exclusionWindow` picks, warps it with a complex
  multiplier so the start is the pointer and the end exactly the sampled
  landing point, stretches time by the pack's own fitted Fitts ratio and
  jitters every sample from a per-replay `getentropy` seed. The helper
  half (`cefhost/motion.zig`) turns the plan into timed `Step`s on the
  view (`View.motion_run`); `motionPump` emits what is due from
  `server.step`, and the poll timeout is shortened to the next due step
  (`motionWaitMs`). Nothing sleeps, no thread exists, and each recorded
  sample is its own `send_mouse_move_event` (the page's
  `getCoalescedEvents()` sees the device rate).
- **The request rides an OPTIONAL TRAILING byte.** `SemAction.motion` /
  `SemActGuarded.motion` (written only for a replay, so a direct action
  is the legacy bytes) and `SemActResult.motion` + `duration_ms`
  (written only by a replay). `motion_scroll` (0xEA) is a new frame
  answered by `ev_motion_done` (0xEB), because a wheel has no semantic
  result. A replay asked of a connection with no pack is answered `ok=0`
  at once (`motionConnFor`); it never runs direct.
- **Every run is ANSWERED on every exit.** Completion posts the act
  result (or, for typing, runs the ordinary commit read,
  `semCommitTyped`, whose result then carries the motion). `motionCancel`
  answers a superseded run (a new replay on the view), a navigation
  (`semanticNavigationStarted`), the browser going away (`dropBrowser`:
  discard, close, crash) and shutdown (`motionDeinit`), and first
  releases any button or key the run still holds.
- **Live human input stays direct.** It pauses an idle segment and updates
  `View.motion_ptr` in logical coordinates for moves, presses, releases and
  wheels, before any DPI conversion. A leave clears the anchor so idle replay
  cannot move an absent pointer. Semantic/replayed actions and drift update the
  same anchor; the next segment starts from the most recently delivered input.
  A view the pointer never entered is entered from the edge nearest the target.
- smoke-web stage 3d (`SKETERM_SMOKE_WEB_MOTION_ONLY`) proves it on a page
  that logs its own events, with a GENERATED pack (`motion/synth.zig`;
  never a person's): many moves before the press, strictly increasing
  times, a real press duration, the landing inside the target, two
  reaches onto one target that differ, a hover without a press, typing
  whose gaps are not flat, a burst scroll, the superseded and the
  navigation-cut answers, the unchanged direct click and the no-pack
  refusal. `SKETERM_WEB_DISABLE_MOTION_REPLAY` withholds the capability
  for the old-helper path (smoke-mcp).
- **A custom-dropdown `set_value` replays BOTH clicks.** The opening reach
  is a run whose `Done.pick_open` hands over to `semPickOption` (the
  `pickoption` lookup, stamped `Pending.motion_t0_us`); the option's
  `optrect` then starts the second reach (`Done.pick_option`), whose
  completion runs `semPickChosen` with the duration since the FIRST run
  began. Every answer of such an action goes through `postActFor`, so a
  failure between the two still says `motion = replayed`. The direct path
  is the same two handlers with `motion_conn = 0`.
- **Idle drift (0xEC `motion_drift`, capability "motion-drift") is opt-in
  per view.** `View.motion_drift` is null when off, which costs one branch
  per poll turn. On, `pumpDrift` replays a recorded idle segment
  (`replay.planDrift`: unscaled, whole-pixel moves, mirrored at a view
  edge, clamped inside it; any segment in which the pointer moved,
  `Idle.replayable`, however far it went) after a rest (`replay.DriftClock`), one move per
  turn like a run. It is BLOCKED while a run exists, an action `Pending`
  is queued (`Pending.Kind.isAction`, exhaustive so a new kind must pick
  a side), or the view is hidden, discarded or browserless; the rest
  restarts when the block ends. `pushPending`/`takePending` of an action,
  `begin`, live pointer/wheel/key/IME/paste input and navigation call
  `motionDriftYield`. Drift holds no button or key, so stopping it needs
  no release. It is freed by `motion_drift off`, view destroy, the
  connection dropping (`motionDropConn`), a pack cleared or replaced by
  one without drift, and `motionDeinit`. Enabling is refused (`ok=0`) with
  no pack or no replayable segment; `SKETERM_WEB_DISABLE_MOTION_DRIFT`
  withholds the capability, and webdrive refuses to send the frame to a
  helper without it (an older helper would skip it unanswered).
- Not done: replay and drift are headless-MCP only (the GUI's own face
  never sends a pack), and drift is set at `web_open` only (no tool turns
  it on or off for a tab that is already open; the wire frame can).

## Rules that outlive any one change

- The wire protocol is **append-only**: new frame tags and capabilities,
  never a renumbering or a version bump. `protocol.zig` is the source of
  truth, and `protocol.Cap` the one capability list: every client parses
  `hello_ack` through `parseCaps` into a `Caps` set and the helper
  advertises from the same enum, so a new `CAP_*` constant without a
  member is a compile error. `view_create_url` (capability `view-create-url`)
  is the worked example of the rule: the initial url had to be a NEW
  frame, because adding a field to `view_create` would have changed an
  existing frame's layout.
- **`view_discard` destroys the BROWSER, never the view.** The record
  (id, geometry, scale, fps cap, user zoom, url) survives so the client
  sees a reload and nothing else; `dropBrowser` is the shared teardown
  and `spawnBrowser` the shared (re)creation, which is what keeps a
  revived view identical to a fresh one. Two consequences that are
  accepted, not bugs: the NAVIGATION HISTORY is gone (a fresh browser
  has none, and keeping it would mean keeping the browser), and a
  discarded view must ANSWER every request it cannot serve —
  `discarded_msg` for the semantic frames, an empty final
  `ev_find_result` for find — because a client waiting on a reply frame
  has no other way out. Only show/navigate/nav-action/input revive; a
  resize records the new geometry and a `frame_request` is ignored, so
  a background pane cannot resurrect itself.
- **A view opened at a url must not hold about:blank first.**
  `view_create` + `navigate` mints TWO documents, and the blank one
  finishes loading immediately — any client settling on "a url is loaded
  and nothing is in flight" can be answered by it, which is how
  `web_open` once returned a first snapshot of an empty page. Clients
  that create views after the handshake (`webdrive.zig`) use
  `view_create_url`; the GUI face creates its view the moment the socket
  connects, before the `hello_ack` that would advertise the capability,
  so it stays on create-then-navigate and the settle in `mcp_web.zig`
  sees past the blank document instead.
- **Reader semantic ids extend the semantic block at 0x6A-0x6C,
  capability `reader-ids`.** `sem_read_ids` (0x6A) leaves the legacy
  `sem_read` untouched; `sem_read_ids_result` (0x6B) carries the same useful
  markdown plus `doc_gen`, `rev`, and structured section/heading/link/
  item records `{id, guard, kind, text, url}`. The ids are allocated by
  `semantic.View`, exactly the space `sem_act` resolves. `guard` is an
  opaque action fingerprint that includes element identity and the exact
  link target; clients must
  round-trip it but never present or interpret it. `sem_act_guarded`
  (0x6C) solicits a fresh walk, then requires the exact document,
  revision, stable id and guard before delegating to the normal trusted
  action path. Any mismatch answers the existing `sem_act_result` with
  `ok=0` and a stale-reader message, never an action on a lookalike.
  Clients remember every ID ever exposed by rich reader mode for that
  helper view. A later rich read refreshes IDs it contains and marks
  absent reader IDs deliberately stale; snapshots never erase reader
  provenance, and navigation, stop, discard, crash or helper loss
  invalidates the remembered guards without allowing an ordinary
  `sem_act` fallback.
  `mcp_web.zig` chooses this pair only when the capability was
  advertised; otherwise it explicitly uses `sem_read` and reports the
  markdown-only fallback. Never infer a rich envelope from page bytes:
  legacy markdown can itself be valid JSON.
  The allocation was audited against `Tag` and its full git history:
  0x6A was explicitly left unused when `sem_eval` moved to the 0xA0
  debugging block, 0x6B/0x6C were never assigned, and 0xD0-0xD7 stays
  reserved for the remote-helper inline-frame family (0xD2-0xD4 are its
  `frames-encoded` members).
  Semantic requests are navigation-generation stamped: snapshots,
  hints and both read forms are reissued after the fresh main document
  loads, while actions/eval/expand are explicitly failed. Renderer
  replies also carry the browser generation and a per-context document
  token, so a late dying-context reply cannot satisfy the reissued
  request. Every pending request has a 120s helper deadline and is
  answered/freed on timeout, renderer crash, browser drop and teardown.
  `semantic-request-ids` adds `sem_request`/`sem_result` at 0x6D/0x6E:
  an append-only envelope around the unchanged legacy payloads, carrying
  a client operation id end to end. New clients match that id; with an
  older helper, a timed-out operation kind stays quarantined until its
  one uncorrelated late reply is consumed or the connection resets.
- **A held security decision must always be answered.** A certificate
  error (`ev_cert_error`) and a permission prompt (`ev_permission`)
  both keep an engine callback alive in `View` until a
  `cert_decision` / `permission_decision` resolves it, so every exit
  path answers: `freeView` cancels/denies whatever is still held, and
  `on_dismiss_permission_prompt` drops a slot the engine took back
  WITHOUT calling into a spent callback. The engine's own reference is
  released at the same moment. Nothing about a decision is remembered
  helper-side — no cert exception, no allowed origin — because a
  stateless render helper is the wrong owner for a stored security
  decision. The GUI owns them: a permission answer is remembered per
  face and persisted to the daemon's web store through the
  `SiteSettingSink` (`installStoreSiteSink`), and preloaded from it on
  the next visit — except on a PRIVATE page (`WebFace.isPrivate`: an
  incognito container or an observed assistant page), whose answers
  apply to that page alone.
- **A frame may grow only by OPTIONAL TRAILING fields whose decoder
  treats a short payload as "field absent".** `ev_popup_request`'s
  `user_gesture` byte, `NetPolicyReq.serial` and `EvNetPolicy`'s counter
  array (12 legacy counters, or the full set) are the instances. An
  existing field may still never be widened, reordered or removed.
- CEF types stay inside this directory — that seam is what keeps a
  future engine swap to a new helper binary rather than a rewrite.
  `semantic.zig` and `semantic.js` in particular must stay engine-free.
- The semantic layer COALESCES: spontaneous MutationObserver walks fold
  into the live shadow tree and post nothing; a snapshot request answers
  with ONE delta from the client's consumed base to the current tree
  (`semantic.View.consume`), and `SnapMode.history` opts back into the
  bounded per-revision replay. Never reintroduce unsolicited
  `sem_snapshot` pushes or client-side delta-text concatenation — text
  deltas cannot cancel, and the buffered replay measured 64KB where the
  coalesced answer was ~100 bytes (smoke-web stage 13b guards this).
  Intra-document id carry (fingerprint match anchored to a matched
  parent) is what keeps a re-rendered identical row's id stable; the
  parent anchor is the safety property, do not loosen it.
  - **Ids are bound to the ELEMENT for the document's lifetime**
    (`View.eid_sids`), not to membership of the walk. A modal that makes
    the page inert (`aria-hidden`) removes every node from the walk and
    hands them back later; before this they came back renumbered and a
    700-line page was re-sent as `-` plus `+` for a Escape keypress
    (measured 2026-08-27 against a zenit-cms panel: more than half of a
    250-call session's tokens). The consumed base likewise KEEPS entries
    for nodes that left (`present = false`, purged a document later or
    past `ABSENT_CAP`), so a node that returns unchanged is one
    `restored unchanged: [id] role (N nodes)` line, never re-listed;
    one that returns changed is a `~ ... (restored)`. Removals fold to
    subtree roots (`- [id] role "name" (+N descendants)`) and a
    superseded document to `previous document dropped (N nodes)`. The
    full-restatement fallback compares delta LINES against tree size,
    so a page that hid behind a dialog stays a delta; the old "under a
    quarter carried -> full" ratio rule is gone, because a delta never
    re-sends a carried node and so is never longer than the tree (the
    1580-line Settings page with only its chrome carried came back
    full under it).
  - **`SnapMode.peek` (3) folds a walk and answers the revision ONLY,
    consuming nothing.** It is what `web_wait` polls with: its idle
    poll used `auto` and silently ate the delta the caller's next
    snapshot was owed, which read as `unchanged` on a page that had
    just changed. A `sem_query` that arrives before any walk of the
    document solicits one (`Pending.Kind.query`) instead of answering
    "no snapshot yet", so act-by-name right after `web_open
    snapshot:"none"` costs no extra turn.
  - **The previous document's tree is a carry POOL for every walk of
    the new one** (`View.prev`), not only the first: a client-rendered
    shell that appears a moment after the context is created would
    otherwise have nothing to carry from. A claimed pool node stays
    claimed (`prev_used`); one id that two walk nodes end up claiming
    (a hidden element returning beside the look-alike that carried its
    id) is kept by the first in document order and the other minted.
  - **A scoped snapshot ADVANCES the base for that subtree only**
    (`consumeScoped`): the caller saw those nodes, so the next unscoped
    delta owes them nothing and everything outside the subtree still.
    `web_act`/`web_key` take `scope` for the follow-up delta and
    `web_act` takes `within` to bound a name lookup; both exist so a
    click on a row menu can never return more than the menu.
  - **A scope never widens to the whole page.** `consumeScoped` used to
    answer an unknown root with `consume(.full)`, and an act scoped to
    the dialog it closed (or to a region the server re-rendered) came
    back as the entire document: measured 20-25 KB per act, on every
    one of 770 scoped acts in one field session, the useful toast as
    the last line. A lost root is now resolved (`resolveScope`): a
    UNIQUE never-seen node with the same role and non-empty name is
    its replacement, else the nearest live ancestor on the BASE's
    parent chain, else gone; a scope line (`SCOPE_*_FMT`, read back
    only by `parseScopeLine`, whose fixed prefix precedes any page
    text) says which. `scope + SnapMode.auto` is the act follow-up,
    `consumeScopedDelta`: a coalesced delta bounded to the subtree
    (`renderCoalesced(bound)`, full subtree only when not shorter), the
    page's own delta when the ancestor is a document root. An explicit
    `scope + full` (web_snapshot) shows a replacement but otherwise
    answers the scope line alone and consumes nothing. Every coalesced
    delta, scoped or not, leads with one `live:` line per outermost
    `LIVE_ROLES` region whose subtree changed and still has text
    (`writeLiveRegions`), and a bounded commit advances those regions
    too, so a toast is read once. The GUI face accepts a delta reply to
    a scoped `auto` request (`autoSnapshot`'s `want_full`).
  - **`set_value`'s commit carries `want`, the typed text.** The keys
    are queued trusted input and the commit is a renderer IPC, so the
    commit script can run before the keys land; `commitValue` waits
    (bounded, 1.5s) until the value contains `want`. Without it stage
    3c failed about once in a hundred runs with a connected control
    reading "".
- **Repeated siblings are ROWS, without any role on the page.**
  A grid built from divs (FRITZ!OS: 688 divs, zero `<tr>`, no role)
  reached the walk as transparent containers and the reader as
  NOTHING — the one thing on the page was invisible to both readers,
  and the only path to a row's control was an `nth` index over 58
  identical buttons. `semantic.js repeatedRows` recognises >= 3
  siblings sharing a structural signature (tag + classes + child tags;
  a majority of the container, or >= 8) as rows: the container is
  emitted as `list` (so `LIST_CAP` applies), each row as `row` named by
  its cell texts joined with ` / ` (`rowLabel`), and the reader renders
  them as a pipe table (`rowsTable`). The reader also emits a bare
  block's OWN text as a paragraph — but only for a block with no
  structure inside (`hasStructure`: controls, tables, lists,
  headings): a `<label>Owner <input></label>` flattened to a paragraph
  loses its `Owner: jelle` line (stage 12 caught exactly that). Rows
  are what `within_text`, the echo context and the intra-document
  carry lean on: a row's name is the distinctive parent anchor
  identical buttons never had.
- **`within_text` is resolved HERE, from the live tree**
  (`View.queryWithinText`, `SemQuery.within_text`, a JSON `{text, name,
  role}` argument): each candidate's anchor is its nearest
  ancestor-or-self whose subtree text contains `text`; the smallest
  anchor wins; two different anchors of that size are `ambiguous` and
  said so. No row role is needed for it, rows only make the anchors
  small. `SemQuery.form` lists `FORM_ROLES` controls with value, states
  and their `describeContext` row. Both kinds are named through
  `SemQuery.fromName` — the one place the kind vocabulary is parsed,
  for both backends.
- **An action echo names the ROW** (`describeContext`, roles in
  `CONTEXT_ROLES`): `click on button "Edit" in row "PC-5 / LAN 5 /
  10.47.1.30 / Edit" at x,y`. With N identical controls the target
  alone was the identical string for the wrong row and the right one.
  An eval element result carries the same as `context`. And an
  "unknown id" says WHICH kind (`unknownReason`): never issued, a
  truncation marker, the previous document, or an element the page
  replaced since it was listed — the last is what a long-polling admin
  page does between an eval and the act.
- **The browser's idle re-arms a stuck semantic load.**
  `sem_nav.loading` is set by a main-frame `OnLoadStart` and cleared
  ONLY by `semRearm` (main-frame `OnLoadEnd`), a stop, or a crash; a
  navigation shape that starts without ending left every action refused
  as "navigating" while `web_tabs` said `loading:false`.
  `OnLoadingStateChange(false)` fires after every load-end/error, so
  `semnav.State.stuckLoading` there (loading, and not an explicit
  navigation still awaiting its start) re-arms. The four refusal
  strings name `web_navigate action:stop` as the way out.
- **Truncation is VISIBLE, as a `more` node.** A list-ish container
  (`LIST_TAGS` by tag, or an aria list/grid/tree role) past `LIST_CAP`
  children describes its first 50 and then emits one node with role
  `more` naming how many were left out; the global `MAX_NODES` stop
  emits one at the root saying so. Both exist because a silent stop is
  indistinguishable from "the element is not on the page", which is how
  a caller concludes a control does not exist. The marker is NOT in
  `byId` — there is no element behind it — so `web_act` on one answers
  "unknown id" rather than acting on something arbitrary, and its id is
  keyed on the CONTAINER element so a re-walk reuses it instead of
  churning the delta stream with a remove+add every snapshot.
- **The semantic bridge leaves NOTHING page script can see** (P9).
  `onContextCreated` evaluates semantic.js, calls it with
  `execute_function_with_context` and the native `post` as an
  ARGUMENT, and keeps the command handler it RETURNS per V8 context in
  the renderer (`SemHandlers`, dropped in `onContextReleased`).
  Commands are a `sketerm.cmd` process message (`sendCommand`, kind
  json or expr) that `onRenderMessage` hands to that handler. There is
  no V8 extension global, no `window[<slot>]`, no secret on the
  renderer command line and no nonce: page script never holds a
  reference to the handler or to `post`, so it can neither command the
  layer nor forge a reply. MEASURED on claude.ai (2026-10): with the
  old two globals visible its invisible hCaptcha served a challenge
  11/11 runs, with them gone 0/10, and the slot alone was enough to
  trigger it. Smoke-web stage gl fingerprints `window`'s own names and
  symbols, main frame and iframe, against `SKETERM_WEB_SEMANTIC=off`
  (the bare engine); never install anything on `window`, a prototype or
  `Symbol.for` again. A plain `execute_function` in `onContextCreated`
  killed the renderer silently; the `_with_context` call does not.
  The one page-facing hook is `ext_boot_event`, a one-shot listener
  that exists only in `sketerm-extension:` documents (the bootstrap is
  their first script). Channel integrity is guaranteed; page HONESTY
  never can be, so page content is untrusted input to every consumer.
  `SKETERM_WEB_TEST_HOOKS` arms semantic.js's `data-sketerm-delay-*`
  latency hooks for the smoke rig (it was a page-readable window flag).
- **A tree query must describe the CURRENT document** (capability
  `query-live`). A navigation does not clear the shadow tree, and a
  query answered from it whenever `has_tree` held, so `web_query` after
  a `web_navigate` with no snapshot read the PREVIOUS page and a late
  render was never folded without an observer: both came back as a
  plain "0 matches". `semlayer.treeCurrent` (a tree, an observer, and
  the tree's `doc_token` equal to the context's) now gates the answer;
  anything else solicits one walk and arms the observer.
- **Page reading is one query kind, `page` (capability `page-read`).**
  `pageRead` in semantic.js answers scoped text (the reader's own
  markdown walk, with `dropChrome` skipping navigation/banner/
  contentinfo/complementary landmarks), a subtree's markup, links with
  their landmark area and scripts/iframes, all as one JSON reply posted
  whole (`postPageError` for refusals, `MAX_EVAL_JSON` as its budget).
  Its vocabularies live in `pageread.zig`, which a test holds against
  semantic.js's `PAGE_WHAT`/`LINK_AREAS`/`PAGE_ERRORS`. Like the rest of
  the layer it defines nothing on `window` and patches nothing.
- `--keep` must return immediately: a daemon spawning `/proc/self/exe`
  as a display keeper must never get a browser helper instead.
- **Filter-list subscription (0xC4, capability "filter-subscribe")** is
  REPLACE-ALL like the userscript set: the client posts the whole url
  list plus the refresh interval, and the helper reconciles a cache
  directory against it. The HELPER fetches because it is the only
  process here with an HTTPS stack (the daemon is libc-only). Four
  rules, each learned from how a filter list actually breaks:
  a fetched body is written ATOMICALLY and only after
  `filtersub.looksLikeFilterList` accepts it — a captive portal and an
  HTML 404 are both a perfectly successful fetch, and writing one over
  a working list disables blocking with no error anywhere; any failure
  KEEPS the previous copy, because stale rules still block; the
  reconcile deletes only `sub-`-prefixed files, never a list the user
  dropped in by hand; and the decision half (`src/web/filtersub.zig`)
  is PURE and unit-tested in both roots, because these are the choices
  that can overwrite a working file and they should be provable without
  a network. The `cef_urlrequest_client_t` follows `CookieJob`'s
  two-reference rule exactly: CEF's CToCpp wrapper consumes BOTH the
  `cef_request_t` and client references, while the Host owns the returned
  URLRequest handle and the second client reference until a later-loop
  retirement. Releasing the request after create is a double release.
  `ev_intercept_subscribe_done` (0xC5) is the stateful boundary: it is
  posted only after every fetch in the reconcile completed and accepted
  files were reloaded. Empty replace-all therefore has a completion too.
  smoke-web stage 39 proves loopback fetch/reload, duplicate
  reconciliation, a zero-hit blocked resource alongside an arriving
  control request, empty removal, failure-open preservation for HTTP,
  HTML and oversize responses, and cancellation/drain during teardown.
  The feature is inert until `filter_list` is configured, so an
  unconfigured user runs none of it. The user edits the list in the
  Filter Lists manager (`src/ui/webfilters.zig`, verb
  `web_filter_lists`: window menu > Browser, pane menu, page menu,
  palette), which applies the change like Preferences and writes
  config.conf; `filtersub.withAdded/withRemoved` refuse invalid and
  duplicate urls. smoke-e2e `WEB_MANAGERS` drives it from the palette.
- **User content (0xC0 block, capability "userscripts")** is REPLACE-ALL:
  `us_script_set` carries raw `==UserScript==` sources (the helper
  parses metadata via `userscript.zig`), `us_style_set` per-host CSS
  applied instantly to live views. Injection is browser-side
  `execute_java_script` at load start (`injectUserContent`), so
  "document-start" means AT COMMIT, cosmetic hiding can flash, and
  scripts run in the page's MAIN world — no isolated world exists on
  this path. **GM_* is real (capability `userscripts-gm`, smoke-web
  stage 44):** each script is its own object command to the semantic
  bridge (`us-run`) with its SOURCE spliced in as a function literal, so
  a page with `script-src 'none'` still runs it (the old `new Function`
  path ran nothing there, silently). `semantic.js usRun` builds only the
  `@grant`ed functions (an ungranted `GM_x` is `undefined` inside the
  script): values are an inlined snapshot with writes sent back as
  `us-call` and persisted by `gmvalues.zig` (per `@namespace`+`@name`,
  journal+flock merge like `storage.local`); `GM_xmlhttpRequest` is a
  `cef_urlrequest` in the PAGE VIEW's request context (its cookies, its
  route; the `FilterFetch` machinery with `gm` set) and is refused
  unless the target is the page's own host or a `@connect` covers it
  (`userscript.connectAllowed`, strict when `@connect` is absent). A
  `us-call` carries the script's per-set random capability. Cosmetic
  hiding (`filter.zig cosmeticFor`) obeys the SAME per-view shield
  gate as network verdicts. Smoke stages 28-30 assert all of it.
