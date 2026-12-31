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
| `cefhost/find.zig` | find in page; `find.js` scrolls to the match |
| `cefhost/siteicon.zig` | the icon of a page's site, as pixels |
| `cefhost/usercontent.zig` | userscripts/userstyles injection, GM_* calls |
| `cefhost/observe.zig` | presenter + observer subscriptions |
| `cefhost/a11y.zig` | AX tree/location decoding |
| `cefhost/focus.zig` | a view's keyboard focus, on every page it shows |
| `cefhost/enginefacts.zig` | frames and cookies of a view, asked of the engine and not of its page |

The moved `Host` methods are free functions taking `*Host`, and `Host`
re-exports each one under its old name (`pub const x = host_mod.x;`), so
`host.cookiesReq(...)` and every call site in `server.zig` stand as
they were. Add a new method next to its feature, then alias it in
`Host` if something outside that module calls it. Test blocks in a
`cefhost/` module are imported by `src/webengine.zig` only (the
`test-web` root); `dist/test-test-roots.sh` classifies `web/cefhost/*`
as CEF-only.

## A verb of a page is a command

`commands.zig` here is the GTK-free list: every command's name, icon and
keys, and the main menu made of them. `ui/webface/commands.zig` runs one
and says whether it can act. The main menu, the page's context menu, the
key handlers, the toolbar's tooltips and the Keyboard Shortcuts window
all read that list: add a verb there, never a row or a key of its own.
Tests check that every command is in the menu or on a button, that no two
share a key, and that the menu's top level stays short.

The window's key table goes first (`WindowKeys.claim`): a key the user
gave to a window action is that action's over a page too. The one default
that gives way is in `shadowed`.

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

The GUI's own launch (no `FRAMES`) leaves `Choice.webgl` null. On software
mux displays (`LIBGL_ALWAYS_SOFTWARE=1`), `ozone.choose` vetoes shared
textures only. Measured with the focused popup smoke: a host render node
and reachable Wayland still gave a blank page and a first-frame allocation
error, even with the variable cleared inside the helper. Turning off shared
textures alone restored the pixels. The untrusted helper keeps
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

## Build and packaging

`zig build web` needs CEF: either `zig build fetch-cef` (the pinned
upstream tarball, checksum-verified into the build cache) or a system
install via `-Dcef-include=/usr/include/cef -Dcef-lib=/usr/lib/cef`.
`-Dcef-runtime-dir` points the rpath and the `LD_PRELOAD` re-exec at the
installed location. The Arch package depends on distro `cef` and builds
against it, which is what the user actually runs — **verify smoke-web
against both**, since upstream ships WITHOUT proprietary codecs (no
H.264/AAC) while the distro build enables them.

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
- **A route belongs to the whole PROCESS, from its first instant.**
  `--proxy` becomes Chromium's own switches (`cefargs.appendRoute`), and
  `Host.install` refuses the route unless the engine reads back exactly
  that proxy and WebRTC policy. Never put a proxy on a context or a
  profile: a saved profile refuses settings until it has opened, and the
  browser's own requests belong to no profile. A change that adds traffic
  keeps smoke-web 26s (nothing direct from process start) and 26p (a saved
  profile on a route) green; what they cannot see is in "Cookies and site
  data".
- **`public_subresources` is checked where the connection is made, in
  `publicproxy.zig`, and nowhere else.** The gate sees names, and neither
  WebSockets nor service workers. So a `--public-only` helper has no way out
  but its own proxy, and a new lane needs no check of its own as long as it
  goes through Chromium. Never open a socket for page content beside it, and
  never let a client report a check that nobody made (`address_check`).
  `zig build smoke-web-public` proves it with real addresses.
- **A page's language and time zone belong to the whole PROCESS too**
  (`--languages`, `--timezone`, `pagelocale.zig`). Never set either for one
  view: header, page, foreign frames and workers would disagree.
- **The helper loop never sleeps for the engine.** One loop serves every
  client and view. What has to wait for an engine callback is parked and
  resumed when it comes (`Conn.parked` for a saved profile that is still
  opening), with a deadline and an error that names the cause.
- **A refused main document must reach `recordNavigationRefusal`.** The
  engine reports it as ERR_ABORTED, which means nothing by itself, so a
  new path that cancels one without recording it leaves the client waiting
  for its whole budget. Never report one the PAGE started, except on a
  guarded view: its document stands. Detail in "Cookies and site data",
  under the network policy.
- **A main-document request is the view's own only when a navigation made
  it.** The engine types a speculation rule's prefetch as RT_MAIN_FRAME
  too; `intercept.callbacksFor` tells it apart by the engine's
  `is_navigation`, never by a header. Judge it as strictly as a document,
  and say nothing about the page for it. Key a request by `requestKey`:
  all those prefetches are request 0. A document request with no browser
  is Chromium's hidden page for a link, which no policy sees: keep it
  refused. Detail in the same place.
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
    (bounded, 1.5s) until the value contains `want`.
  - **A click is answered when it was SENT, not when the page has it.**
    The script of the next action overtakes it, so the press took the
    focus from the field `set_value` had just focused and the text went
    to the clicked link: `ok, value=""` about once in twenty fast pairs.
    `locate` with `click` counts a press as due and `afterPress` holds
    `setvalue` and `act` until the page saw its release (at most 1.5s).
    When the text is not in the field, the result says where the focus
    is (`focusElsewhere`).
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
- **A command to a page is answered or refused, never dropped.** A document
  sandboxed without `allow-scripts` runs none of ours: the renderer asks the
  engine (`mayRunScripts`) and refuses with `sketerm.blocked`, the browser
  half answers every request `SemResult.refusal` (capability
  `scripts-blocked`), and the state is that document's alone
  (`semnav.State`). A CSP `script-src` is no such case. Detail in "A
  document that may run no scripts".
- **A tree query answers for the page AS IT IS** (capabilities
  `query-live`, `query-current`). Each asks the page first, with the
  number of the last walk folded: it says that walk still holds or sends
  a new one. Never answer one from the shadow tree alone: a navigation
  does not clear it, the observer's walk trails a mutation by 120 ms, and
  a field's value, a shadow root or a popover change without one. What
  semantic.js takes for a change is in "A query answers for the page as
  it is".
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
  `web_filter_lists`: window menu > Browser, a page's main menu >
  Tools and its context menu, pane menu, palette), which applies the
  change like Preferences and writes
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

## Reference: `docs/internals/web.md`

The measured detail, wire behaviour and hard-won reasons live there, one
section per title below. **Read the section before changing the code it
covers** (`grep -n '^## ' docs/internals/web.md`, then read that range), and
put new detail there rather than here.

- Pacing: the engine paces itself
- DevTools cannot be an OSR view on CEF 151 (measured)
- Accessibility (0x70 block, capability "a11y")
- DRM: what smoke-web pins, and what it cannot
- WebExtensions (0xB0 block, capability "webext")
- Blocking webRequest (MV2) — where the decision goes, and what it costs
- Measuring anything here
- "DevTools open" verdicts are load, not the engine (measured 2026-10-12)
- The DevTools session and perf ops (0xA6/0xA7, capabilities "web-perf", "web-trace")
- Federated sign-in (FedCM, 0x59-0x5B, capability "fedcm")
- The headful audit: "looks headful" is a gate (smoke-mcp)
- Chromium's own extensions are off for assistants (found 2026-12-22)
- Shared memory in a container (found 2026-12-22)
- The languages and time zone of a page (capability "page-locale", measured 2026-12-24)
- Real geometry for GUI views (`view_screen`, capability "view-screen")
- Keyboard layout map and EyeDropper (investigated 2026-10-12, unchanged)
- Cookies and site data: what the engine will and will not do
- Cookie synchronisation across helper instances (0xE0 block, capability "cookie-sync")
- Observers: one client watching another's views (capability "observe", 0xF0 block)
- The presenter: watch-along pixels for a session-mode helper (capability "presenter")
- Downloads (0x78 block, capabilities "downloads" + "download-start")
- Uploads and file choosers (0x7D-0x7F and 0xED-0xEE, capabilities "upload" and "upload-staging")
- ERR_NETWORK_CHANGED: retried once, reported as a retry (capability "load-retry")
- Response-body capture (0x8B-0x8F, capability "capture")
- The untrusted loader's queue: 16 jobs, and a queue per view
- Eval result size: the cut must be visible
- A query answers for the page as it is (capability "query-current")
- Half of a surrogate pair in a page's strings (capability "lone-surrogates")
- A document that may run no scripts (capability "scripts-blocked")
- Pushed per-view stream (0xF8 block, capabilities "web-stream" + "stream-audio")
- Focus outlives the page (capability "focus-kept")
- Recorded-motion replay (0xE8 block, capability "motion-replay")
- The client's share of a windowless page (capabilities "fullscreen", "desktop-scheme", "hover-text", "key-unused", "site-icon")
- Filling in a login
- Offering to save a login (capability "login-watch")
- Back and forward beyond the engine (capability "nav-history")
- A page that hangs (capability "page-hung")
