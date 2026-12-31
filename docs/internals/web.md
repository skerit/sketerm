# The CEF browser helper: reference

The rules that always apply are in `src/web/CLAUDE.md`.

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

**The helper's loop sleeps when nothing happens (`enginewake.zig`).** It
used to turn the engine every 5 ms for as long as a page was open, which
was all of the browser's idle processor use. It still does while anything
goes on; 30 ms after the last thing it waits, at most 100 ms, for the
clients AND for the descriptors of the engine's own pump, a source of
GLib's default main context. `external_message_pump` would tell the times
of delayed tasks as well, but it cuts nested runs into slices
(`docs/cef-macos.md`), so it stays off. smoke-web stage 20 counts the
wake-ups.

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
  no frame buffer, never announced to the client, marked `was_hidden`
  except on macOS. There Chromium runs the process of a hidden page at
  background priority (`ps -o pri`: 4 instead of 37), and with the machine
  busy (load 40 on 8 cores) it got 0.04 s of processor time in 20 s:
  messages went unanswered (smoke-web stages 33 and 35a, 3 runs of 3
  hidden, none of 3 unhidden) and requests passed a blocker undecided
  (stage 34a, once).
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
  - **A message for a background page waits until its scripts have run**
    (`sendToBackground`, held from load start to `ext-ready`). The
    empty document a browser starts with takes the command and drops it,
    and the sender's Promise then sat out `route_reply_timeout_ms`: a
    content script that asked its background page something while the
    extension was still starting hung for 30 seconds. smoke-web's stage
    33 lost that race in half its runs on a busy machine. The page says
    `ext-ready` itself, at DOMContentLoaded (`extTellReady` in
    semantic.js): the load event also waits for the last image, and one on
    a host that never answers left every message unanswered (stage 33d).
    A script that never arrives holds DOMContentLoaded back as well, so
    after 5 s a message listener is enough, and after 10 s nothing is
    waited for. A held message whose sender was told that nobody answered
    is dropped (`failReply`), for senders ask again. Events
    (`tabs.on*`, `webNavigation.*`, a click on the action) go out at once
    all the same: nobody waits for one, and the tabs a starting page
    missed the events of are in what its `tabs.query` answers.
    A Port and its traffic wait in the same row (`sendPort`): one opened
    while the page starts is not closed by the load start, for it is meant
    for that very document. A Port of a page that was up dies with it.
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
(`SKETERM_SMOKE_WEB_DT_ONLY`) asserts the warm ratio (min of forty rounds,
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
  handler and no renderer domain. The chooser interception (`Page.enable`,
  `Page.setInterceptFileChooserDialog`, see "Uploads and file choosers") is
  the only other thing sent by default. Add nothing to these three without
  a dt run, and never `Runtime.enable`.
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
reference with `SKETERM_SMOKE_MCP_HEADFUL_REFERENCE=/abs/out.json
SKETERM_SMOKE_MCP_HEADFUL_ONLY=1` in the environment of `zig-out/dev-bin/smoke-mcp`
(without the second every part of the rig captures one at the same time;
`SKETERM_SMOKE_MCP_HEADFUL_BROWSER` picks the browser, default `chromium`) and
review the diff before committing it. To add a check: add it
to the page with a NORMALISED value, classify it in `TABLE` (a non-
`must_match` class needs its `why`), refresh the reference, run the stage.
Unset `HTTPS_PROXY`/`SSL_CERT_FILE` first (the proxy note above).
A value must hold for the pinned CEF 151 AND the 158 of distributions: what
Chromium itself changed in between (`image/jxl` in `Accept`, the ad auction
functions) is left out in the page, and is no known difference.

Measured 2026-10-12 (CEF 151 helper vs Chromium 152, this GPU-less host),
identical in both configs, re-measured 2026-10-14 after the headless lane
got synthesized geometry and 2026-12-31 with CEF 158 against Chromium 159.
Four `must_match` checks differ and stay that way without a patched CEF. `TABLE` records the exact value each reports instead
(`known`), so that difference passes and any other one still fails:

- `kbd.layout_map`: `navigator.keyboard.getLayoutMap()` is empty (48
  entries in Chromium, from the Wayland keymap). See "Keyboard layout map
  and EyeDropper" below.
- `win.features`: no `window.EyeDropper` (Chromium has it). Same section.
- `ctx.hdr_order_cookie`: every request that carries a cookie has its `Cookie`
  header after `Accept` and before `Sec-Fetch-*`, where Chromium sends it
  last. CEF's request proxy loads the cookies itself for every client with a
  resource handler, to show them in the request, and writes the header in
  before the network stack adds the rest (`ContinueWithLoadedCookies` in
  `resource_request_handler_wrapper.cc`). For a request the network then
  serves it takes back the `Accept-Language` it inserted
  (`ContinueShouldInterceptRequest`), and not this one: removing `kCookie`
  there too, unless there is a cookie filter, is the whole repair. Proven by a
  libcef with one byte changed (`AllowCookieAlways` answering no): the order
  was Chromium's for every kind of request. A client cannot do it: a changed
  header map comes back sorted, and a filter that refuses to send switches the
  network stack's own cookies off. The checks of 2026-10 asked only requests
  without a cookie, which is how this was missed.
- `media.device_names`: `enumerateDevices()` tells every page the names and ids
  of the host's audio devices, which Chromium keeps until a permission is
  given. CEF answers each silent permission check with yes
  (`CheckMediaAccessPermission`). A host without devices has none to tell.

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

### What a robot check goes by (measured 2026-12-31, Cloudflare's, two public pages)

Stock Chromium in a window passes both pages; the helper's tick was accepted
and the check came back for ever. Eight visits of the helper, with the same
clicks and one thing or two changed at a time, name TWO things of ours that do
that, and either is enough:

- **Software WebGL.** SwiftShader (`auto` on a host without a GPU) failed 3 of
  3, no WebGL at all passed 4 of 4, two of those (one a page) with nothing else
  changed on the helper as shipped with CEF 158. Chromium on such a host offers no WebGL either, so `web_webgl =
  hardware` (`sketerm mcp --web-webgl hardware`) is the honest setting for a
  browser that has to be believed.
- **Our scripts in its page while it runs.** With WebGL off, a `web_eval` every
  0.4 s made it fail again (one visit, and one of the day before). Everything that looks at a page (`web_snapshot`,
  `web_read`, `web_query`, `web_eval`, `web_inspect`, `web_act`) runs in the
  page's own world and calls functions the page may have replaced.

It passes with the empty keyboard map (which the check does read), with the
cookie in its wrong place, with a throwaway profile and with a plain, uneven
path of the pointer, so none of those is a cause. Watch the traps of such a test: `--remote-debugging-port=0` makes
Chromium say `navigator.webdriver = true`, and `--log-net-log` shows a warning
bar that moves the page down.

So while a check stands, use what the page cannot see: `web_tabs` for the title
and address, `web_screenshot`/`web_frame`, `web_iframes` for where the box is,
`web_input` for the click. smoke-mcp's WEBUNSEEN part holds them to it.

## What the engine says of a view (0xD8 block, capability "engine-facts")

`engine_facts_req` asks the ENGINE over the view's DevTools session
(`cefhost/enginefacts.zig`; the reading is pure, `enginefacts.zig`), so no
script runs in the page, nothing is enabled that a page can notice, and a
closed shadow root hides nothing. One question a view at a time, each answered,
also when its browser goes away.

- **`frames`** (`web_iframes`): `DOM.getFlattenedDocument` with `pierce`, then
  `DOM.getBoxModel` per frame element, whose content quad is in the viewport's
  pixels however deep the frame sits. NOT `DOM.getDocument`: its nested answer
  fails with "CBOR: stack limit exceeded" on a page some 150 elements deep. The
  flat one needs `DOM.enable` first; the domain is switched off again, or it
  reports every change of the page. The root element of a document has a frame
  id too, so only `iframe`, `frame`, `object`, `embed` and `fencedframe` count.
  A frame is listed as soon as its element is laid out, which is before it can
  be clicked: input for a frame of another site is lost until that frame has
  been drawn (measured: 0 of 5 clicks land right after `load`, 5 of 5 after a
  `web_screenshot`, whose repaint fence waits for it).
  What stands inside a frame of another site is another target and not listed.
- **`cookies`** (`web_cookies`): `Network.getCookies`, HttpOnly and partitioned
  ones included, matched to the address by the engine. NEVER
  `Storage.getCookies`: from a view's session it answers for the engine's
  DEFAULT profile, whatever context the view is in, so it would hand one
  identity's cookies to another (measured). Of the partitioned ones the engine
  names those of the site the view shows. Values are secrets: they go to the
  asking client alone (no observer, no GUI), the DevTools trace logs sizes
  only, and `mcp.keepReplyOutOfLog` keeps the reply out of `--log`.

## Chromium's own extensions are off for assistants (found 2026-12-22)

Chromium installs what `/usr/share/chromium/extensions/*.json` lists into
every new profile, downloading it from the web store, and CEF asks nobody.
KDE's `plasma-browser-integration` package lists its extension there: it
reads history and downloads, talks to a desktop process, and its page
script replaces `document.createElement` (and more) in every page. All 47
fresh rig profiles on a KDE host had it, and so had the durable ones; the
audit's `lie.native_scan` saw it once in about 40 rounds, because the
download usually loses against a 12 s test.

Both spawns of an assistant's helper (`webdrive.zig`,
`daemon_webengine.zig`) therefore pass `cefargs.no_extensions`, which also
keeps an installed one from loading. The engine's own component extensions
(the PDF viewer) and sketerm's WebExtensions host are not affected. The
GUI's helper does NOT pass it: there the host's extension is the user's
own choice, and it gives KDE media controls for tabs. The audit stage
fails when a profile has an `Extensions` directory.

## Shared memory in a container (found 2026-12-22)

Chromium 151, the version the headless bundle ships, keeps what its processes share
(tiles, decoded pictures) in files under `/dev/shm`; Chromium 158 uses memfds and is not
affected. `docker run` gives a container 64 MB there. A page of large pictures was measured
at 595 MB: with 64 MB its renderer dies and the tool answers "the renderer crashed".

The helper therefore adds `--disable-dev-shm-usage` itself (`needsTmpShm` in `main.zig`,
decided by `cefargs.shmTooSmall`) when `/dev/shm` is under 1 GiB, or cannot be written, and
the temporary directory has more room. It says so once on stderr. `--shm-size=1g` keeps
`/dev/shm` in use. smoke-web's "small /dev/shm" stage runs the helper in a mount namespace
with a 64 MB one (`SKETERM_SMOKE_WEB_SHM_ONLY=1` runs it alone); against a build without the
switch it fails.

## The languages and time zone of a page (capability "page-locale", measured 2026-12-24)

A helper started with `--languages nl-BE,nl,en` and `--timezone Europe/Brussels`
(`main.takeLocale`, `web/pagelocale.zig`) gives them to every page. All on CEF 158, Linux, each
measured in the page, a frame of another site, a dedicated, a shared and a service worker, which
never disagreed: these are properties of the process tree.

- **The time zone is `TZ`**, set before the zygotes fork. ICU has its own zone database, so a
  machine without `/usr/share/zoneinfo` is fine, and with a name it does not know it goes on in
  UTC, as `Etc/Unknown`: hence the list in `timezones.txt`. Every name in it was accepted by `Intl`
  and every name `Intl.supportedValuesOf` gives is in it. `Intl` answers some by an older name
  (`Asia/Kolkata` is `Asia/Calcutta`), 148 of 597.
- **Header and `navigator` are `CefSettings.accept_language_list`**, which every request context
  takes over.
- **A throwaway identity with two languages or more is an ordinary profile in a folder**
  (`PageLanguage.needsFiles`, `<cache>/throwaway-<id>`), not an in-memory one. Chromium replaces the
  list of every off-the-record profile (`language::GetIncognitoLanguageList`, no switch, no
  preference): `nl-BE,nl,en` became `nl-BE,en-US,en` and `nl,nl-BE` `nl-NL,nl,en-US,en`; one
  language alone stays. The folder is deleted 5 s after the identity is destroyed
  (`sweepThrowaways`) and with the browser's whole folder at its end. An untrusted identity has to
  be in memory (`untrusted.configureContext` sets it up before it opens), so it takes one language.
- **`Intl` is the engine's own language**, and on Linux that is neither `--lang` nor
  `CefSettings.locale` but `LANGUAGE`, and only as far as `locales/<tag>.pak` exists: with
  `LANGUAGE=nl-BE` it became `nl`, whose dates read 1-1-1970 where a Belgian's read 1/1/1970. So
  the helper gets a words folder of its own (`locales_dir_path`) with links to the nearest language
  under exactly the name asked for. Any well-formed tag works that way, also one Chromium has no
  words for (`is-IS`), except a code ICU renames (`nld`, `iw`, `en-UK`): it looks for the file under
  the new name, finds none and falls back to `en-US`.
- **What the engine took is read back** from the `--lang` it gives each child
  (`PageLanguage.onChildLaunch`). The first one, the network service, starts inside
  `cef_initialize`, before a client is served. Another language than asked for refuses everything
  (`route_refusal`), so an engine that changes these rules cannot open a page that contradicts
  itself. `SKETERM_WEB_FAIL_LANGUAGE=1` makes it happen.
- DevTools' `Emulation.setLocaleOverride` and `setTimezoneOverride` were not used: they hold for one
  target and its renderer, a frame of another site and each worker is another target, and the first
  script can run before the override lands.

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
smoke-e2e `webScreenStage` (`SKETERM_SMOKE_E2E=WEB_SCREEN`)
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
- **A saved profile opens when the engine says so, and its views wait for
  that.** CEF opens a profile with a cache path asynchronously, and
  `cef_browser_host_create_browser_sync` answers null in it until
  `on_request_context_initialized`: 6 to 10 ms after `create_context`
  returned on a quiet machine, 125 ms measured under load, and as long as
  the disk takes when it is slow. `Host.profileOpening(id)` is that fact. A
  throwaway context never touches the disk and is usable at once.
  - The SERVER waits, never the helper loop. `xlateIn`, where every
    inbound id passes, asks `Server.mustQueue`: the `view_create*` that
    names an opening profile is parked (`Conn.parked`, whole frames in the
    order they came), and so is every later frame of that connection that
    names the view or the profile, a wrapped `sem_request` included.
    Everything else is served meanwhile, on that connection and on every
    other. `resumeParked` runs after each pump and serves what was parked
    through the same `dispatchFrames`.
  - A view waits `PROFILE_OPEN_WAIT_MS` (10 s) from its own creation. Then
    its creation is let through and `createViewFull` refuses it with
    `ev_view_create_failed`: "the saved profile was still opening after
    10 s". The context stays: the profile may open yet, and a later view
    in it then works.
  - What this replaced slept in `createViewFull`, 300 ms at a time and up
    to 1.5 s, with every client and view standing still, and then refused
    the view. It did so for every profile, the default one (context 0)
    too, and its comment blamed "profile recovery" after a killed
    predecessor. That was not seen. Measured on CEF 158, 2026-12-22, on 16
    cores: the helper killed with `SIGKILL` at a random moment, its
    successor started and asked for a page at once.
    - A saved profile, 130 kills, part of them on a loaded machine: no
      creation was refused once the callback had come.
    - The default profile, its jar on disk in the instance's store, 120
      kills under 24 to 60 busy processes: no creation was refused. It has
      no entry in `Host.contexts` and nothing waits for it: the helper
      listens only after `cef_initialize` has returned.
    - Not measured: a routed browser's default profile, an untrusted
      helper, macOS.

    So a null is a real failure, in any profile, and is not retried.
  - Smoke-web stage sp holds an opening back without a switch in the
    helper: the profile's `Preferences` file is a FIFO, which the engine's
    reader blocks on until the rig writes `{}` to it.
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
- **A route is on the engine's command line, so it holds from process
  start.** `cefargs.appendRoute` turns the helper's `--proxy` into
  `--proxy-server`, `--proxy-bypass-list=<-loopback>` and
  `--webrtc-ip-handling-policy=disable_non_proxied_udp`. Chromium's
  `ChromeCommandLinePrefStore` fills the browser-wide settings (Local
  State) AND every profile's from those, so the browser's own requests,
  the default profile, a throwaway context and a saved profile that opens
  later all have the route before they can open a socket. Do not go back
  to `set_preference` per context, which is what this replaced:
  - CEF opens a profile with a cache path asynchronously and refuses every
    preference until it is open, without a word. Setting the proxy right
    after `create_context` therefore refused every SAVED profile on every
    route.
  - No request context reaches the browser-wide network context. Its time
    check (`http://clients2.google.com/time/1/current`) and component
    updater (`https://update.googleapis.com/service/update2/json`) went out
    directly, DNS lookup included, at every start of a routed helper.
  A command-line value also outranks a stored one, so `set_preference` on
  the proxy or the WebRTC policy is refused on a routed helper.
- **What the browser asks for itself goes through the route; it is not
  switched off.** The component updater is what brings the Widevine CDM and
  Chromium's certificate and safety lists (all seen arriving over a route).
  The price: a fresh cache directory pulled 17 to 39 MB through the proxy in
  its first 75 s (measured 2026-12-22), and a proxy with an allow-list sees
  those hosts asked for.
- **How that was measured, and how to repeat it.** Smoke-web stage 26s
  sends every host name to a local listener and finds nothing there but the
  direct control; 26p does the page and service worker of a saved profile.
  Neither can see a lookup nobody connects on, or UDP. For those, run the
  helper in a network namespace whose default route is a captured dummy
  interface, and hide `/run/systemd/resolve`: `nss-resolve` asks
  systemd-resolved over a unix socket, which crosses namespaces, so the
  lookups are otherwise invisible. Measured so on 2026-12-22, CEF 158, from
  process start through 75 s and shutdown, on a page that tries STUN, TURN,
  WebTransport, DNS prefetch, preconnect, a WebSocket and a service worker:
  no TCP, UDP or DNS packet off loopback on `proxy:http`, `proxy:socks5h`
  and `tor`. What remains is an IGMP report for 224.0.0.251 when a page
  makes an `RTCPeerConnection` (Chromium's mDNS responder joins the group
  and sends nothing on it); it stays on the local link.
- **A routed instance FAILS CLOSED** (`Host.route_refusal`). A switch is no
  proof: a managed policy outranks the command line, and Chromium drops a
  value it cannot use without a word. So `Host.install`, before any client
  is served, reads the settings IN FORCE back (`routeMismatch`): the proxy
  from the browser-wide settings and from the default profile, the WebRTC
  policy from the profile. Anything but exactly the route's refuses it, and
  the helper's log says what the engine answered. On a refused instance
  every `view_create*` is answered `ev_view_create_failed` with the
  sentence, no context is opened, `requireContext` refuses revivals, popups
  and background pages, page and filter fetches never start, and each
  client is told right after `hello_ack` (`ev_route_refused`, 0x93): the
  GUI fails that route's client with the reason, and Reload retries with a
  fresh helper. Two limits of a refusal at start:
  - The client can still work on the DEFAULT jar, context 0:
    `cookie_dump_req` reads it, `cookie_apply` sets or removes a cookie in
    it, `cookie_sync_enable` reports its changes and `flush_req` writes it
    to disk. That leaks nothing. Each works on this route's own store and
    answers over the local socket to the client that owns the profile, and
    no page can open to send those cookies anywhere. Requests that name a
    VIEW (`cookies_req`, `cookie_delete`, `cookies_clear`,
    `sitedata_clear`) fail, because there is none.
  - It stops what the helper starts, not what Chromium does by itself. The
    time check and the component updater follow whatever setting won (a
    managed policy's, for one), so they can go direct, and they can begin
    before the read-back, because the engine is up before `install` runs.
  The same field refuses in two more cases: an untrusted helper whose
  context restrictions did not take effect, and any helper whose network
  policy table and list of refused views are both full (`intercept.zig`).
  A refusal that comes that late stops new contexts, views, revivals and
  fetches; a view that is already open keeps running. Our own switches are
  checked before all this: `cefargs.misusedSwitch` ends the start when one
  that decides egress or confinement is spelled so that the parser would
  pass over it (`--proxy=URL`, or `--proxy` as the last argument), because
  such a helper would run direct. Seams: smoke-web passes `--no-proxy-server`,
  which really takes the engine off the route, and
  `SKETERM_WEB_FAIL_WEBRTC_POLICY` launches it without the policy. Its route
  stages also gather ICE candidates on a routed and a direct helper, to
  prove that the policy holds.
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
  The Chromium side gets the route's switches and read-back exactly as any
  routed instance does (fail closed via `route_refusal`), which is why
  `buildCefArgv` omits `--no-proxy-server` for a routed browser process: it
  beats `--proxy-server`. That proxy is defence in depth only: what does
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
  `pac_mandatory:true`. Nothing builds a proxy preference any more; one
  that does must validate its own shape, because a success return from
  `set_preference` proves nothing about whether the traffic is proxied.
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
  gate therefore IS the redirect defence, and "a live ring entry already
  carries this id" is what names a denial `redirect_host`.
- **A refused main document is told to the client that asked for it, at
  once.** CEF ends a cancelled document in `on_load_error` ERR_ABORTED and
  commits nothing, exactly as for a load that a newer one displaced, so
  `onLoadError` can report neither; until 2026-12 a `web_open` on a
  refused host or redirect waited out its whole budget. The gate knows, so
  the refusal is kept in the view's slot (`recordNavigationRefusal`) and
  posted as `ev_load_error` ERR_BLOCKED_BY_CLIENT with the refused url and
  the reason, whoever refused: the filter, the policy, the navigation
  guard, a spent budget, or a deadline that stops a document still on its
  way. Five things it has to get right:
  - *Whose navigation it was.* `navigationAsker` reads it off the request
    in `on_before_browse`: an address load (`load_url`, a view created at
    its url) carries `TT_DIRECT_LOAD_FLAG`, on every redirect hop too, and
    a link, a form or a script never does (traced on CEF 158). Back,
    forward and reload look the same from a script, so there the client
    must also be waiting for one. A navigation the PAGE started is refused
    without a word to the client: its document stands and did not fail.
    Not so on a view with a navigation guard. Its client reads the refused
    url (an OAuth callback), so it is told of the page's own refusals too,
    in the same two events, `ev_load` failed and `ev_load_error`, although
    the document before it stands there as well.
  - *News that was not told yet.* The gate records on the IO thread and the
    next poll iteration posts. A navigation the page starts in between,
    allowed or refused, does not take the news away
    (`navigationAllowed`, `navigationRefused`); a newer one of the client's
    own does. On the way to the client the same mix-up is the client's to
    avoid: see `navfault.navigationRequested` in `docs/internals/ipc.md`.
  - *A blank document that commits late.* A fresh view's own about:blank
    can start after the refusal, and a client drops its failure on
    load-start, so the refusal is posted again then. Any other document
    ends it, one the back/forward cache restores included: that one
    reaches `on_load_start` with no `on_before_browse` before it.
  - *The semantic layer.* A client navigation leaves it waiting for a
    load-start; `onLoadError` re-arms it on a refusal, or every read of
    the page still standing would queue until its 120 s deadline.
  - *The request log.* A hop refused in `on_before_browse` (guard,
    budget) never reaches the gate, so `navigationRefused` writes its row,
    linked to the redirect before it. Without one the reply called such a
    navigation a `page` with status 302.
  A redirect a `FLAG_NO_REDIRECT` view does not follow is no refusal to
  report: it is what its caller asked for, read from the log. An extension
  that cancels a main document (`webRequest`) is not reported either.
  Smoke-web and smoke-mcp stages rd.
- **A document the page fetches AHEAD OF TIME is no document of the view.**
  A speculation rule (`<script type="speculationrules">`, or the
  `Speculation-Rules` header) has Chromium's browser process fetch a page
  nobody has opened, and that request reaches the gate typed RT_MAIN_FRAME
  with `top_host` for its refusal. Until 2026-12 it was logged as one, and
  the page that announced it was reported by it: `blocked` when it was
  refused, `replaced` when it was not, a `load_error` when it was refused
  while the client waited for its next page, a visit off `max_navigations`
  each time, and the whole budget latched when that was the last one. Seen
  first on Bing's result pages. Read in CEF 158.0.7 / Chromium
  158.0.8127.108 (and 151, the pinned one) and measured on 158:
  - *What tells it apart.* Not the resource type, the frame or the
    transition: those are a navigation's. `Sec-Purpose: prefetch` is there,
    but a header is no ground for a decision about a gate. The engine says
    it: a navigation's loader is made as `URLLoaderFactoryType::kNavigation`,
    this one as `kPrefetch` (`prefetch_url_loader_factory_utils.cc`), and CEF
    hands that on as `is_navigation` of `get_resource_request_handler`
    (`chrome_content_browser_client_cef.cc`). `intercept.callbacksFor` picks
    `ahead_request_handler` by it. `on_before_browse` never fires for one.
  - *The verdict stays a document's*: the filter's `$document` rules, the
    top-level host list, the guard, every budget. It gets no further than
    opening it would. Only what is said about the VIEW changes: it is logged
    and captured as `other`, never reaches `recordNavigationRefusal`, and
    counts as a request but as no visit. One refused for `nav_cap` ends
    nobody's budget (`netpolicy.count`).
    An extension's blocking listener is asked about it as a `main_frame`, as
    in Chrome; the response events say `other`, because a main frame's
    response is where an extension injects into the tab's next document.
  - *All of them are request 0* (`PrefetchStreamingURLLoader::Start`), so the
    log took one for the redirect of another. `requestKey` puts their url in
    the id's place, and `rekey` carries it over a redirect, a server's or an
    extension's (CEF reports the latter with the url already changed). A row
    left open under the old url would keep the page from ever being idle.
  - *Opened after all*, it is a navigation: `on_before_browse` fires, and
    Chromium serves the bytes it has through a factory of the navigation kind
    (`PrefetchURLLoaderInterceptor::OnGetPrefetchComplete`), so the gate
    judges it again, counts the visit, and refuses it when the policy was
    narrowed meanwhile.
  - *Prerendering does not exist here.* CEF answers `IsPrerender2Supported`
    with no, and a `prerender` rule becomes a prefetch. An engine that did
    prerender would activate the page past every navigation gate, as the
    back/forward cache does; smoke-mcp's stage pf fails on the first one.
  - *`<link rel=prerender>` is something else*: Chromium loads the link in a
    hidden page of its own (NoStatePrefetch), with no CEF browser. Such a
    request passed every policy, filter and guard, in no log, and in the
    default profile (which has no request context handler) no callback of
    ours was asked at all. `net.network_prediction_options` does not stop it.
    The helper starts the engine with `NoStatePrefetchHoldback`
    (`cefargs.enable_features`), so nothing is requested; and the gate refuses
    a document without a browser wherever it is asked.
  - `<link rel=prefetch>`, also with `as=document`, and the `Link` header come
    typed RT_PREFETCH and were `other`, with `sub_host`, all along.
  - `net.network_prediction_options = 2` would stop the speculation rules, as
    it does in the untrusted helper. It stays on elsewhere: a person's next
    page opens faster for it, and under a policy a refused one costs nothing.
  Smoke-mcp stage pf.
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
- **`public_subresources` is enforced by a proxy, not by the gate**
  (`publicproxy.zig`, helper argument `--public-only`). The gate says what
  a page may ask for; it never sees an address, a service worker's request
  or a WebSocket (measured: `on_before_resource_load` is not called for
  `ws:`, nor for `data:`/`blob:` except as an iframe's document). So the
  helper binds a loopback SOCKS5 listener before CEF starts and hands
  itself to Chromium as the route's proxy, through the same
  `appendRoute`/`routeMismatch` path as any other: what is measured there
  about lanes holds here. Per connection it resolves, judges and connects
  (`util/publicdial.zig`); with `--proxy`, which must be `socks5`, it
  passes the name on instead, and the `via:` bridge asks its daemon for a
  `public` stream.
  - *Why in this process:* it knows what it refused before Chromium learns
    that anything failed. Chromium reports every proxied failure as
    `ERR_SOCKS_CONNECTION_FAILED`; `Ledger` turns that into
    `resolved_private_address`, or into the net error a direct connection
    would have had (`egressFailure`, used by the log and `onLoadError`).
  - *Why a helper of its own:* the proxy belongs to the process (see "A
    route is realized as a whole helper instance"), so ordinary views and
    ones that need the check cannot share it (`Engine.Mode`,
    `web.public.sock`).
  - `NetPolicySet.flag_public_sub` is refused by a helper that is not
    `--public-only`, unless the client sets `flag_proxy_resolves`, which
    only a routed helper accepts: a client that mixes up its engines gets a
    refusal, never an unchecked page.
  - *What does not take the proxy.* Looking for Cast and DIAL devices is
    multicast from the browser process, then direct connections to what
    answers; `video.remote.watchAvailability()` on any page starts it
    (measured on 158: UDP to 239.255.255.250:1900 and 224.0.0.251:5353).
    `cefargs.local_discovery` disables it here. `chrome://inspect` probes
    this machine's debugger ports and never reaches the resource gate, so
    `navigationGuardReason` refuses every page of a scheme the policy does
    not allow. A CEF upgrade can bring another such lane: the sniffer in
    `test_08` is what notices.
  - *A page may be hostile.* A tunnel ends at most `LINGER_MS` after the
    browser's side of it, and a connection still being made ends with it:
    a server that never closes would otherwise hold its slot for ever.
    macOS's `poll` misses a hang-up that comes while it waits if bytes lie
    unread in the socket (measured, unix and TCP, close and half-close);
    a new `poll` sees it. So while the browser's end is watched but not
    read, `relay` looks again every `LOOK_AGAIN_MS` there.
  - End to end: `dist/test-web-public.py` (`zig build smoke-web-public`),
    three network namespaces with their own name server and a sniffer on
    each LAN. Chromium's own Local Network Access check is off there: it
    refuses some of the same requests on a direct connection, which would
    make the control prove nothing.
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
  encoded lossless ~1.2 s (legacy `frame_inline` took ~3.6 s).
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
assistant chip and Computers and Sessions no longer attach the web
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
Computers and Sessions lists it, a mux viewer attaches read-only, the pane's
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
- **Every staged download gets a directory of its own** (`download.zig`
  `Stage`), local and helper-side alike. Chromium does not write "the
  target": it writes `name (1)` beside an existing one, gives the result
  that file's mode, and keeps a resumable partial next to it. So never
  pre-create the target, let the engine have the empty directory, and
  remove the directory whole; the inode is compared first, so only the
  one we made is ever emptied. The helper moves a finished stage to
  `/tmp/sketerm-webdl-XXXXXX.data` (0600) and names it only on `done`.
- **A finished stage nobody will deliver is deleted by the row that
  leaves** (`orphanedStage`, `RemoteUnlink`): a cancel can lose the race
  against the last bytes, and only the client knows the file then. It
  deletes nothing but a path shaped like the helper's own stage
  (`download.isHelperStage`), and nothing once a delivery is recorded.
- **An auto-accepted remote download never replaces a file**: its
  delivery asks for `no_replace` and takes the next free name, at most 20
  times. A name the user picked is delivered as picked.
- smoke-web stage 22j covers the held offer, the decided path and the
  cancel; stage 22j2 covers `download_start`, the echoed request id and
  the immediate refusal. smoke-mcp's download stage is the end-to-end
  half (a url fetched to a caller's path, and a page-initiated download
  landing in the XDG download directory).

## Uploads and file choosers (0x7D-0x7F and 0xED-0xEE, capabilities "upload" and "upload-staging")

`cefhost/upload.zig`. A client arms files for a view (`upload_arm`), clicks
the page's upload control with trusted input, and gets `ev_upload` back.
A client that wants to hear of choosers nobody armed sends `upload_watch`
and gets them as `ev_upload` with `req` 0. Everything goes through the
view's DevTools session, never through `cef_dialog_handler_t`:

- **A windowless view's file chooser never reaches `get_dialog_handler`**
  (measured on CEF 151, headless and Wayland ozone alike: the getter is
  not called at all). Do not build on `on_file_dialog`.
- **An un-intercepted chooser ends the HELPER, every tab in it included.**
  Chromium's `FileSelectHelper::RunFileChooserOnUIThread` asks the page's
  native window for its toplevel and a windowless view has none: SIGSEGV in
  `aura::Window::GetToplevelWindow` (CEF 151, 3 of 3 trusted clicks on an
  `<input type=file>`). So the helper intercepts for every windowless view's
  whole life, whatever its clients ask (`upload.sync`, driven by `pump`);
  `upload_watch` only decides who hears of it. Until 2026-12-22 the watch
  WAS the switch, and a view nobody watched (any view of an untrusted
  helper, which withholds the capability, or of an older client) took the
  helper down. An intercepted chooser that gets no files leaves the page
  running. smoke-web's ob4a stage clicks one unwatched.
- Both clients watch every view they create: `webdrive`, whose
  `web_act`/`web_key` then report `file_chooser`, and the GUI
  (`ui/webface/upload.zig`, once `hello_ack` names the capability), which
  answers each report with sketerm's own file picker.
- The working sequence is `Page.enable`, then
  `Page.setInterceptFileChooserDialog {enabled:true}`, the click,
  `Page.fileChooserOpened` (it names the input's `backendNodeId` and
  `selectSingle`/`selectMultiple`), then `DOM.setFileInputFiles` on that
  node. The page sees trusted `input`/`change` events and is not stalled.
  `Page.enable` is browser-side only as far as the page can tell (the dt
  stage); the ban on `Runtime.enable` and `Debugger.enable` stands.
- `upload.sync` is the one place the interception is turned on: once per
  view, and again when the session is new (a revived browser) or its agent
  detached. It is never turned off.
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
- An untrusted helper withholds the capability and refuses both frames; its
  pages' choosers are intercepted all the same and get no files.
- **A chooser can be answered after the fact.** An unarmed report carries
  `EvUpload.chooser`; `upload_arm` naming it sets the files on that
  chooser's remembered input instead of arming. That is the person's
  path: the GUI cannot know a chooser is coming, so it picks afterwards.
  A stale id answers `upload_failed`.
- **`showOpenFilePicker()`, `showSaveFilePicker()` and
  `showDirectoryPicker()` are intercepted too, and cannot be answered.** The
  page's promise rejects with an `AbortError`, the event names no node, so
  the report carries `chooser` 0 and the GUI says why nothing opens instead
  of offering a picker whose pick would go nowhere.
- **A page popup inherits its opener's watch** (`Host.inheritOpener`): its
  page can open a chooser before any client has named the popup. Both
  clients also ask for it themselves, for an older helper.
- **The owner and the observers in control see every `ev_upload`**, a plain
  watcher none. An observer's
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
- **An error page does END** (`on_load_end`, up to a second after the
  error on a busy machine, so behind the client's next navigation, and
  now and then behind that page's start). It is not told: `cefhost.zig`'s `ErrorPage` drops
  it, or holds an end that may be either's until nothing loads. Told as
  `finished` it settled the NEXT `web_navigate` early, as "pending" on
  the old page: 1 of 6 retries of a refused page that then took a second.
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

## The untrusted loader's queue: 16 jobs, and a queue per view

`vendor/web_untrusted.c` runs 16 broker jobs for the whole helper. What does
not fit waited in one queue of 256 for all views, and its 15 s ran from the
moment it was opened. A page of 16 frames asks for some 580 files at once:
those past 272 were refused `untrusted_queue_full` with the view's own budget
hardly touched, and a longer queue alone would have turned them into
`untrusted_timeout`. Since 2026-12-26:

- **A queue belongs to a view** (`struct sk_view`), and holds what its policy
  lets it ask for (`proto.untrustedQueueCap`). What bounds an evil page is
  `UNTRUSTED_QUEUE_BYTES`: a waiting load is a few KB, but a POST carries up to
  1 MiB. The buffer for request headers is cut to size for the same reason.
- **A free job goes to the view with the fewest active ones** (`sk_adopt`), the
  one served longest ago among equals. One queue in order of arrival would let a
  page with hundreds of slow loads keep every other view out for minutes.
- **The 15 s start with the job.** The wait has its own end (`wait_ms`: 60 s, or
  what is left of the policy's deadline). No timer watches it: a worker looks when
  its job ends, which is within 15 s, and answers those that waited too long first.
  Such a load was never sent, so its denial says `unsent` and its row is blocked.
- **`cancelWaitingLoads`** empties the queue of a view that closes
  (`dropBrowser`) or whose loads end (`stopLoads`: its time ran out, its policy
  was refused, the client asked). CEF cancels those loads as well, but by way of
  the renderer, which may be busy. It runs BEFORE `stop_load` or `close_browser`:
  a released callback tells CEF that the load failed to open, and CEF aborts the
  whole helper (SIGTRAP) when the renderer has given the request up but not yet
  its loader (1 run in 50 of `test_35`, 2 in 30 for a refused policy, whose view
  the client closes at once). So `stop_load` is called by `stopLoads` alone. A
  load that queues after it is let go by CEF (`sk_cancel`), which listens to its
  callback no more by then. Callbacks are released one at a time and outside the
  lock, since that may re-enter CEF.
- The table of announced navigations (`sk_navigations`, 8 KB each) has a size
  of its own.

Tests: `queueing` and `queue_deadline` in `dist/test-web-untrusted.c`;
`SKETERM_SMOKE_WEB_UNTRUSTED_QUEUE_ONLY` for a page of 608 images.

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

The same silence was left for lists, keys and depth until 2026-12-25: 200
entries and 6 levels, for an `out_file` too, with a marker in the value and
`truncated:false` beside it. Now (capability `eval-whole`):

- `eval_flag_whole` takes the limits off strings, lists and keys. `max_str`
  is then the budget of the whole JSON text in bytes, at most
  `MAX_EVAL_WHOLE` (14 MiB, under the frame's 15), and nesting ends at 100.
  An older helper ignores the bit and cuts as before.
- **The byte budget holds for every eval.** `encodeVal` pays from
  `lim.left` for what it writes, so a list of 200 lists of 200 lists, or an
  object that names one other twice at every level, ends in a counted cut
  instead of filling the renderer.
- Every cut leaves one of four markers, and `evalcuts.zig` counts them in
  the TEXT (a quote inside a JSON string is escaped, so a marker is never
  part of one); a test holds its spellings against semantic.js.
- Nothing parses a whole value to a tree, which is many times its text:
  `semantic.View.rewriteNodeRefs` (element ids) and `evalToFile` work on
  the text, which also keeps every number as the page wrote it. At the
  limit (3 million small objects) the helper's peak grew by 120 MB and the
  MCP server's by 50, in 6 s.
- `encodeVal` builds objects without a prototype: a key `__proto__` set
  the prototype of a plain one and was gone.

## A query answers for the page as it is (capability "query-current")

`query-live` kept a tree query from answering for the previous DOCUMENT,
and took the tree of a watched document for current. It was not: the
observer's walk comes 120 ms after a mutation (`QUIESCE_MS`), so all of 30
queries sent right after a `web_eval` answered from before it, and what is
no mutation of the document was never seen at all: a field's `value` or
`checked` set by script, anything in a shadow root (an observer of the
document hears nothing from one), a popover, a stylesheet that arrives, a
transition that ends.

- **Every tree query asks the page first**: op `current` with the number of
  the walk the helper last folded (`semantic.View.walk`). The page answers
  `current` when nothing can have changed since, and with a walk
  otherwise, which also covers a walk whose message got lost. One message
  each way; no time is waited.
- What can have changed is `changed` in semantic.js: set by the observer,
  by every eval, and by the events that show or hide parts without a
  mutation. A field's value and states and the focus have no event when
  script sets them, so `current` compares them with what the walk saw
  (`walkControls`, `walkFocus`).
- A walk watches each shadow root it goes into, and the observer is armed
  BEFORE the walk it is to keep current (`armObserver`).
- Left out: a style rule the page inserts from a timer of its own with no
  DOM change beside it. The next mutation, event or eval brings it in.
- A page whose script blocks now holds a query up like it holds a
  snapshot, where the old answer came at once from the tree before.
- `Driver.liveQueries` reads this capability, so with an older helper the
  server walks before each query, as it does for a window.

## Half of a surrogate pair in a page's strings (capability "lone-surrogates")

A JavaScript string may hold one half of a surrogate pair: a site cut its
text through the middle of an emoji, or semantic.js did (it cuts names and
values by code units). `JSON.stringify` writes such a half as the escape
`\ud835`, and std.json refuses the WHOLE text for it. Until 2026-12-25 one
half anywhere in a page therefore lost every answer that held it:
`onScriptMessage` could not parse the message, dropped it without a word,
and the client waited out its deadline. `web_snapshot`, `web_read`,
`web_query` and `web_act` by name ended in `timeout`, `web_wait for:"idle"`
never held (its probe is a snapshot), and an extension's message or a
userscript's `GM_setValue` was never answered. An eval result is JSON
inside a string of that message, so it did arrive, and the client's parser
refused it instead.

- `util/jsonhalves.zig` `mend` writes `\ufffd` over the escape, in place:
  the two are equally long. It knows a whole pair and an escaped backslash
  (`\\ud835` is text ABOUT a half) and leaves both.
- **`semPayload` is the one door for what the page's script says, and
  `mend` runs there**, not in semantic.js: the page can replace what a
  repair in its world would call. JSON that travels as a string inside
  other JSON needs its own `mend` once it is out; the eval result is the
  only one today.
- The DevTools door is `devtools_session.zig` (`deliver`, `onEvent`): the
  engine escapes a half the same way there. A staged result (a profile)
  goes to its file as it came.
- Strings that come through CEF's own conversion to UTF-8 (console lines,
  titles, urls) already hold U+FFFD.
- semantic.js cuts with `clip`/`wholeEnd` where a reader puts pieces
  together or shows them (an expansion, a cut eval string, names, values),
  so our own cut makes no halves out of a whole pair.
- A client gets an eval result it cannot parse from an older helper only;
  `web_eval` answers `failed` for it and never hands the envelope on.

## A document that may run no scripts (capability "scripts-blocked")

A document sandboxed without `allow-scripts` runs no script of ours either.
Until 2026-12-24 every semantic request to one was dropped in the renderer
without a word, and the client waited out its deadline: 10 s for an eval,
20 s for the opening snapshot. What happens there, read in the sources of
CEF 151 and 158 (`libcef/renderer/blink_glue.cc`, `v8_impl.cc`) and matched
by the number of console lines each command leaves:

- `get_v8_context` works and makes the context, so `onContextCreated` runs.
- `ctx.eval` runs the code (CEF asks with `kExecuteScriptWhenScriptsDisabled`),
  but `execute_function_with_context` calls nothing and returns null without
  an exception: `CallV8Function` wants `LocalDOMWindow::CanExecuteScripts`.
  So semantic.js was evaluated and its factory never called.
- Every question of that kind, and every `cef_v8_context_t` made for such a
  document, logs "Blocked script execution in ..." to the page's console.
  There is no quiet way to ask, so the helper asks once per document.

`mayRunScripts` is that question: a call of the native `post` with nothing
to post. It is the engine's own state, so a header, an iframe attribute and
what a popup inherits are all covered, and a CSP `script-src` is not taken
for a sandbox. A context that may not is kept in `SemHandlers` without a
handler, and semantic.js is not evaluated in it. A command for it is refused
with the process message `sketerm.blocked`, which names the command's
navigation generation; the browser half (`semnav.State.blockScripts`)
believes it for that generation only, answers everything pending with
`SemResult.refusal`, and sends that document no further command. A command
with generation 0 (an extension's) is dropped as before.

The refusal is a trailing field of the `sem_result` envelope and no text to
be recognised: replies of the older kinds carry page text in the same field
as our sentences. A client without request ids gets the sentence only.

smoke-web stage 22n (part VIEWS) and smoke-mcp's
stage wn (`SKETERM_SMOKE_MCP_WEBSCRIPTLESS_ONLY`) prove it with the header
of the first report, share `src/smoke/scriptless.zig`, and fail when a
renderer dies.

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
  refocuses it first (`focusForInput`); which page has it after that is
  "Focus outlives the page". KEY frames are typing: a key with
  no client keycode gets the US-keyboard XKB keycode of its keysym
  (`keymap.physKey` over the embedded US keymap), so `KeyboardEvent.code`
  is `KeyA`, never empty. On macOS it gets the Mac's key code instead, and
  more than that (`keymap.macEdge`, see *Keys* in docs/cef-macos.md).
  TEXT stays the paste path (`typeText`, CHAR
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

## Focus outlives the page (capability "focus-kept")

`input_focus` and a stream's FOCUS speak of a VIEW: what a window last said
there (`State.said`) decides about every page the view shows next. The
engine keeps focus on the widget of ONE page, and every main-frame navigation
brings a new widget, same site or not. Until 2026-12-30
only the first page had it: typing worked on the next ones, but
`document.hasFocus()` was false, no text cursor was painted and no element
heard `focus`. A client that thinks its view is focused has no reason to say
so again. Read in the sources and measured on CEF 151.3.16 and 158.0.7
(`cefhost/focus.zig`):

- **The cause is `CefRenderWidgetHostViewOSR::HasFocus`, a plain `false` up
  to CEF 154.** Chromium asks the old view (`RenderFrameHostManager::
  CommitPending`) whether to focus the new one. CEF 156 answers it, so there
  a navigation keeps the focus by itself. `on_main_frame_changed` gives it to
  the new page on every version; a page that has it hears nothing.
- **An assistant's click or typing focuses the page it acts on, whoever has
  the keyboard** (`focus.grant`), as a click into a window does: without it no
  element hears `focus`. No window's word changes, so on a view its window
  left the NEXT page is blurred again. The actions grant it themselves;
  `web_key`, typed text and a `web_input` press send `input_focus` with
  `InputFocus.FOR_INPUT` first, which an older helper takes for a plain 1.
  While no window has said a word, the assistant's grant counts as one
  (`State.acted`), or its typing would be lost on the page after a navigation.
- **A page comes back from the back/forward cache with the focus it had when
  it was left**, whatever was said since, so `on_frame_attached` takes it from
  a view its window left. Chromium 151 brings such a page back half focused:
  the focus is on, and no frame has it. Giving it again changes nothing
  (`FocusController::SetFocused` returns early), which is why a lone FOCUS 1
  did not help there; taking it first does, and reaches no script because no
  frame has it. Chromium 152 keeps the frame, and there the page would hear a
  blur, so that is done on 151 only. `reattached` does not tell such a page:
  CEF sets it for a connection it had to retry as well, so the helper
  remembers which main frames it has seen. With no word at all the page is
  left as it is.
- **`load_url` focuses the page by itself** (`FOCUS_SOURCE_NAVIGATION`). On
  151 that was lost with the old page, since 156 it is handed on, so a
  blurred stream had the focus back after the next address. `on_set_focus`
  refuses what the engine asks while the last word is a blur, and never the
  helper's own `set_focus`, which calls it before it returns. The focus source
  tells nothing: CEF 158 hands on as SYSTEM, the same as ours. Without any
  word the engine has its choice: an assistant's page nobody looks at has the
  focus on CEF 158, and on 151 every page but the first has none until the
  first click, key or text.
- **What a page hears**: the first page and a page after it `focus` on
  `window`, once or twice (Chromium's own double), or nothing when it has the
  focus before its first script. A restored page heard a `blur` when it was
  left (151 only) and hears `focus` after `pageshow`. Navigations that bring
  no page (204, a download, a cancelled one) are silent.
- **A word goes with the window that gave it.** The owner's is kept apart
  from that of a guest, a stream's peer or an observer in control, and the
  newest counts. A stream that ends, an observer that closes or gives up
  control takes its own word along (`focus.ended`), never a newer one, and
  the owner's is the last again. smoke-web's stage ob4c closes one.
- The GUI says what it knows when it creates a view (`WebFace.page_focused`):
  the page area often has the keyboard before the helper has the view, and a
  restarted helper has forgotten it. smoke-e2e's WEB_KEYS asks its pages.

smoke-mcp's WEBSTREAM walks one stream, focused and then blurred, through a
link, another site, back, forward, a reload, a 204, a download, a failed load
and two crashes, and waits for the text cursor to blink. On CEF 151 it fails
without either handler of the page change, on 158 without the refusal. Then an
assistant clicks, focuses, sets a value, presses and types on a blurred
stream, with a new page after each, and goes back and forward in a view nobody
focused. smoke-e2e's WEB_LEFT clicks in a page whose user is back in the
terminal.
smoke-web's stage 22e does the same for a view that was discarded.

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
- **A click needs no node** (0xEF `motion_click`, capability "motion-click",
  `web_input` type `click`): a box of the viewport, or a point as a box of one
  pixel, goes into the same reach. It is what reaches a frame of another site,
  which the page tree leaves out. Answered by `ev_motion_done`, like a scroll;
  a box wholly outside the viewport is refused.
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

## The client's share of a windowless page (capabilities "fullscreen", "desktop-scheme", "hover-text", "key-unused", "site-icon")

A browser with a window does these itself; an OSR engine only tells its
client. smoke-web stage 22s drives them, `WEB_KEYS` of smoke-e2e the GUI.

- **Full screen** (`ev_fullscreen` 0x4C, `fullscreen_exit` 0x1B): the page
  fills its view and nothing else happens. `ui/webfull.zig` hides the bars
  and asks GTK for the screen; Escape goes back as `fullscreen_exit`.
- **The desktop's colours** (`--dark`, `desktop_scheme` 0x1C). MEASURED on
  CEF 158: a windowless page is light whatever the settings portal says;
  `set_chrome_color_scheme` changes nothing for it;
  `--blink-settings=preferredColorScheme=0` on a renderer's command line
  holds under ozone wayland and is lost under headless. `--force-dark-mode`
  on the browser process holds under both, frames of other sites included,
  and inverts no page. A desktop that changes later reaches an open page as
  `Emulation.setEmulatedMedia`, which leaves out those frames until the
  helper starts again.
- **What the pointer is over** (`ev_hover_text` 0x4D): a link's address and
  a `title`.
- **Keys the page left alone** (`InputKey.ask`, `ev_key_unused` 0x4E): find,
  history, downloads, print and bookmark (`page_first` in
  `web/commands.zig`) go to the page first, and act when they come back.
- **Going to the match of a search** (`cefhost/find.zig`, `find.js`).
  MEASURED on CEF 158: the engine marks and counts the matches and moves the
  active one, whose rectangle comes with the result. On a busy machine a
  windowless page then stays where it is; on a calm one the engine scrolls
  it, a moment after that rectangle was told, so the rectangle may be old.
  The helper runs a script that goes to the match by its number in the
  page's text, and by its place only when the counts differ (a field). It
  scrolls a box in the page too, but not inside a frame that scrolls. A new
  search is at no match until it is stepped (`active` 0), so the GUI takes
  the first step itself.
- **Site icons** (`ev_favicon` 0x43, `site_icon_req` 0x1D, `ev_site_icon`
  0x4F): the helper says that a page has one, and fetches it only when it is
  asked to, with the engine's `download_image`: in the page's renderer, over
  its route and identity, without cookies. The client gets at most 64 by 64
  raw pixels and checks that (`EvSiteIcon.valid`), so a picture a site chose
  is decoded nowhere but in that site's own process. The GUI keeps them in
  memory (`ui/webface/siteicon.zig`), asks once a second at most, and draws a
  tab's colour or container into the corner. Chromium keeps a `Favicons`
  database of its own in a profile on disk; a private page leaves nothing.
- **Links the user sends elsewhere**: a middle or Ctrl click arrives in
  `on_open_url_from_tab`. A client that set `PopupPolicySet.links` gets
  `Disposition.link_background/link_tab/link_window`; for others the page
  follows the link, as before.

## Filling in a login

`ui/webface/password.zig`. `login.js` finds the fields and moves the cursor;
the password goes in as key presses, so no script, log or eval result ever
has it. Nothing is typed when the page is no longer the site the login was
asked for: the script names its origin, and the address the browser process
reported last has to agree, because a page can replace `eval`. Keys are
slower than an eval: before it moves on to the password, the script waits
until the name has arrived in its field.

A running KeePassXC is asked over its own socket (`web/keepassxc.zig`, the
protocol of its browser extension: one NaCl box per message; checked against
KeePassXC 2.8.0), else the Secret Service. **A test must never dial the
socket below the real `$XDG_RUNTIME_DIR`**: it is the owner's own KeePassXC.
`WEB_LOGIN` of smoke-e2e has a fake one in the rig's runtime folder.

A one-time code is asked when the page's field for it has been found, by the
`uuid` of the login (`get-totp`), never taken from the answer with the
logins: that one can be a menu and half a minute old.

## Offering to save a login (capability "login-watch")

`login_watch` 0x5E, per view and off unless asked for, makes the helper say
which login somebody typed into the page and sent: `ev_login_used` 0x5F with
origin, name and password. It goes to the view's owner alone, and an
untrusted helper has neither.

`loginwatch.js` hears it in an isolated world of the main frame
(`Page.createIsolatedWorld`) and says it through a binding made for that
world alone (`Runtime.addBinding` with `executionContextName`), so the page
sees neither, and `Runtime.enable` is not needed. It is put there at the
first key of a document (`cefhost/loginwatch.zig`): a page nobody types into
has no script. `Runtime.bindingCalled` goes to one sink and never to a trace.

A login is said twice. At Enter, a click on a button or `submit` the helper
gets it and keeps it: afterwards is too late, because a login that leads to
another site changes the renderer, and the session with it. The client hears
it when the page goes on, which is another main document within 30 seconds or
a password field that is gone. So a login that the page refuses in place is
not offered; one that is refused with a new page is. An address the user
opens himself drops it. The message can also come after the next document
has begun; it counts for the document its script was put into.

The site comes from the browser process and has to match what the script
says. Not seen: a form in a frame, and a popup that closes itself after the
login.

The GUI asks for it only while a KeePassXC is running, so that no password
leaves a page for nothing, and looks again at every page.

The GUI (`webface/savelogin.zig`) asks its user first and KeePassXC after
Save, because `get-logins` can bring up KeePassXC's window. An entry of the
same name gets the new password (`set-login` with its `uuid`; KeePassXC 2.8.0
answers it with `"entries": 0`, not the `null` of its protocol text); an empty list
means its user kept the entries from us, and then nothing is saved, or there
would be two. Tests: smoke-web `LOGIN`, smoke-e2e `WEB_LOGIN`.

## Back and forward beyond the engine (capability "nav-history")

CEF lists its back and forward entries (`get_navigation_entries`) and takes
none, so a page that is loaded again has no history: a reopened tab, a page
that was discarded, one whose helper was restarted. The helper keeps a list
per view beside the engine's (`navhistory.zig`, `cefhost/pasthost.zig`):
what lies before the engine's first entry and after its last.

`nav_history_set` 0x1E gives a view its list, `visits[at]` being the page the
client navigates to itself, and asks for `ev_nav_history` 0x1F, the whole list
whenever it changes (25 pages back, 10 forward). `can_back` and `can_fwd` of
`ev_nav_state` count both. Back and Forward use the engine as long as it can.
Beyond it a kept page is loaded as a new document, and the engine's list is
emptied then (`Page.resetNavigationHistory`), or the page left behind would be
in it a second time. A link ends what is ahead, as everywhere. A page that
came from a form is loaded without it, and where a page was scrolled to is
not kept.

The GUI keeps the list in the session file with the tab
(`PageState.history`, `webface/past.zig`); a private tab is in neither.
Tests: smoke-web `PAST`, smoke-e2e `WEB_KEYS` and `WEB_SESSION`.

## A page that hangs (capability "page-hung")

`on_render_process_unresponsive` never comes here (measured on CEF 158, 60 s
of an endless loop): Chromium ignores a hang while a DevTools session is
attached, and `fedcm.zig` attaches one to every page somebody presents. So
the helper asks for itself (`cefhost/hung.zig`): after a click, a key or a
scroll it sends `Page.getLayoutMetrics`, which the page's main thread
answers, at most once a second. No answer for 10 seconds is `ev_page_hung`
0x5C with `hung` 1; `hung` 0 follows when the page answers after all.

`page_hung_answer` 0x5D: `stop` 0 starts the 10 seconds over. `stop` 1 sends
`Runtime.terminateExecution`, which interrupts a busy renderer: the script
ends and the page stays, with what was typed into it. If it does not answer
within 3 seconds, or the same document hangs a second time, `Page.crash` ends
its process and `ev_crashed` follows. Only the view's owner is told and may
answer. A view without a session (a page only an assistant drives) is never
asked: opening one for this would show in what the page can see of the engine.

The GUI shows a strip with Wait and Stop (`webface/hung.zig`). Pages of one
site can share a process, so another tab of it can end with it. Tests:
smoke-web `HUNG`, smoke-e2e `WEB_HUNG`.

A rig that has to see a wait of the helper end shortens it in the helper's
environment (`cefhost.waitsReadEnv`, whose unit test holds the shipped values):
`SKETERM_WEB_HUNG_MS` (10 s), `SKETERM_WEB_PROFILE_WAIT_MS` (10 s, a saved
profile that does not open), `SKETERM_WEB_FEDCM_GRACE_MS` (3 s, a sign-in
popup that closed) and `SKETERM_WEB_DRIFT_REST_MS` (4 s, a page that moves
under a resting pointer).
