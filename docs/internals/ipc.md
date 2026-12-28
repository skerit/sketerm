# Remote control, MCP and sub-agents: reference

The rules that always apply are in `src/ipc/CLAUDE.md`.

## The `sketerm mcp` server: modules, tools, backends, the serve loop

`sketerm mcp` (`src/ipc/mcp.zig`: the loop, dispatch and shared result helpers; one module per
tool group — `mcp_panes`, `mcp_app`, `mcp_term` (term + net), `mcp_files`, `mcp_web`, `mcp_ui`,
`mcp_caps`, `mcp_peer` (peer tools and the ONE peer link to the per-user daemon, its fd in the
same poll loop) — reached through `mcp_tools.route`, an exhaustive switch per group, so a table
entry without a handler does not compile) is a Model Context Protocol server on stdio for AI
assistants: JSON-RPC 2.0 NDJSON in/out, tools adapted onto the same socket. Terminal tools
(list_terminals, read_screen, screenshot_pane, send_text, send_keys, run_command, wait_idle,
new_tab, split_pane, focus_pane, close_pane) go through the GUI socket when one is attached;
without one the content tools drive the server's own headless terminals over termdrive
(`mcp_panes.zig` is the ONE implementation behind both the pane tools and their term_* twins —
only the address differs, and results carry `headless`), while the intrinsically-GUI ones
(screenshot_pane, split_pane, focus_pane, close_pane) answer `unavailable`. `run_command
output_only` reports a zone only when the GUI's `completion_seq` moved past its value before the
send; a GUI too old to report it gets `output_only_unavailable`, never an earlier command's
output. GUI refusals carry `error_code` (`protocol.ErrorCode`, append-only); `mcp.guiErrCode`
reads it and falls back to prose only for older GUIs. **Headless GUI-app tools** (`appTool` in
mcp.zig, backed by `src/ipc/appdrive.zig` — a proto-v5 mux client with per-channel replica
compositors, GTK-free) talk to the mux daemon DIRECTLY, so they work with no GUI: launch_app
(cwd/env/wait_for; `xwayland:true` = rootless X11 for the app session —
`SpawnReq.xwayland`+`require_xwayland`, the daemon's Xwayland+xwayland-satellite instance is no
longer gated on `display` sessions, the child gets DISPLAY/XAUTHORITY and the spawn `.ok`
carries `x_display`/`xauthority` (`SpawnMeta`), a missing runtime FAILS the launch (never a
silent Wayland-only session whose X windows never appear), `capabilities.app_xwayland` is the
local preflight; `size:"WxH"` = the virtual output mode via SpawnReq.output_width/height,
confirmed back in the spawn ok and WARNED about when an older daemon ignored it; replies with
the first window's screenshot inline, captured after a `stable_ms` settle — default 500ms — so
it lands past the blank pre-paint frame, with a caption note when still mid-paint or first-frame
+ the daemon-host child pid — a gdb handle; argv-array commands exec directly so the pid IS the
app; `debug:"gdb"|"valgrind"` runs under a wrapper whose crash backtrace/report lands in
app_log; `gdb_commands:[...]` = extra gdb `-ex` commands run AT THE CRASH POINT after the
automatic bt full + info registers — dump the exact state you'd otherwise relaunch for;
client-side only, the wrapper argv rides SpawnReq.argv), get_app_state, screenshot_app
(bounded/downscaled inline PNG; `path` also writes the same capture at FULL resolution to a file
on the MCP host and `inline:false` skips the image block — durable evidence used to be only what
the app itself could save; region crop + integer zoom; wait_change, `stable_ms`
settle-then-capture, `stats_only` cheap diff probe without an image, `burst`=N multi-frame
capture gated on `min_change_pct`), app_output (the app's PTY stdout/stderr — appdrive keeps a
termdrive-style Screen mirror; app_log is the documented source of truth for line output: exit
summaries serve `recent_output` from the pre-exit log-ring stash — unwrapped full lines — with
the grid tail only as fallback; exit decode is complete: -signo → signaled/signal_name +
`crashed`, shell-wrapped 128+N → `likely_signal`, sanitizer output in the log →
`sanitizer_report`, a gdb wrapper's "Program received signal" → `debugger_caught_signal`),
app_log (daemon-side indexed log ring per session, `src/mux/logring.zig`: escape-free lines with
stable increasing ids, bounded 1000 lines/2MB drop-oldest; tail view truncates at 300 chars, any
id re-readable in full; the final log is pushed ahead of `.exit` so post-mortems survive
teardown; **`OSC 5522;label` from the app = a labelled marker line + a client-stashed screenshot
of the window at that instant**, `OSC 5522;+N;label` = the Nth FUTURE commit instead (exit
resolves stragglers — ids never dangle), both fetched via the line id; markers are token-bucket
rate-limited (burst 8, 2/s — a cat'ed escape-laden file can't evict real lines or flood viewers
with encodes; excess counted in the app_log header) — wire frames log_get/log_data/marker,
append-only; a log reply delayed behind heavy frame streaming is refetched over a FRESH side
connection (`appdrive.logGetFresh`: proto-1 hello so no native-channel replay, empty daemon-side
queue so log_data lands right after the attach snapshot — the primary connection's queue grows
without bound between tool calls on a continuously-committing app), then falls back to the last
CACHED snapshot with a [STALE] banner, then the PTY grid mirror; log_get requests are
NONCE-stamped and the daemon echoes the nonce in the reply HEADER (before "lines" — never scan
line text), or a reply buried from an EARLIER request would satisfy a later wait with older
data; `appdrive.logGet` returns `LogFetch{json, stale}`),
app_click/app_drag/app_type/app_key/app_scroll/app_resize (app_click `mark:true` returns the
post-click frame with a crosshair at the click pixel — `src/util/marks.zig`, pure-RGBA
red=click/cyan=move markers with step-number labels, drawn via `appdrive.screenshotPngMarked` in
surface coords) — **click-and-settle**: whenever a post-input screenshot is requested, the
capture waits (bounded, `PostInputWait` in mcp.zig + `appdrive.waitChangeSince`/`FrameRef`) for
a frame committed strictly AFTER the input and the caption states 'repainted Nms after the
input' vs 'NO repaint within Nms' — a dead click is structurally distinct from a not-yet-landed
frame (the old idle-only wait frequently captured the PRE-click frame); an app EXIT during any
of these waits is reported as such with the signal + exit summary, never as a failed screenshot
— the wait primitives bail on exit but return plain bools, so call sites re-check `app.exited`,
and a vanished window pumps briefly (`windowGone`+`settleExit`) because teardown races ahead of
the `.exit` frame; `settle_ms`/`wait_change`/`min_change_pct`/`timeout_ms` on all five input
tools, `screenshot:true` on key/type/drag/scroll too; app_click's marked screenshot is the
DEFAULT reply (mark:false opts out) and captures settle 250ms by default (first post-input
frames are often mid-repaint); on continuously-animating apps the dead/live verdict needs
`min_change_pct` — the schemas say so; **input fidelity**: app_click holds the button `hold_ms`
between press and release (default 100ms, human-like — edge-polling apps collapse a 0ms click
into one sample; `appdrive.clickEx` pumps frames during the hold, and server-synthesized
template/OCR clicks share the default via `clickTuned`), `count:2/3` = real double/triple click
(~80ms apart), `retry:N` re-clicks on a WAITED no-repaint verdict only; app_key `hold_ms`
(`appdrive.pressKeyHold`) drives client-side key-repeat; **env-tunable timing defaults**
(`Tuning` in mcp.zig, loaded at startup from
`SKETERM_MCP_HOLD_MS`/`SKETERM_MCP_SETTLE_MS`/`SKETERM_MCP_TIMEOUT_MS`/`SKETERM_MCP_CLICK_RETRY`,
clamped): the table's descriptions carry `%..._DEF%` tokens rendered per tools/list from the
SAME struct the handlers read (`renderedToolsJson`, which filters first and substitutes into the
survivors) so description and behavior cannot drift, overrides render as "PROJECT OVERRIDE via
<env>, built-in N" and surface in `capabilities` (`input_tuning`); `min_change_pct` is
deliberately NOT env-tunable (it decides the verdict, not a timing bound); a `region:{x,y,w,h}`
on the input tools / app_wait / app_actions wait steps scopes the change percentages to that
rect ("did THIS viewport repaint"), and on screenshot_app the crop region also scopes
stats_only/wait_change/stable_ms/burst diffing (`pctDiffRegion` in appdrive.zig — an
out-of-bounds rect diffs as 0, never a false "changed"), **app_mouse_move** (button-free pointer
motion; x/y absolute or dx/dy RELATIVE — appdrive tracks the injected position per app, the
compositor brain derives `relative_motion` from successive absolute motions, so
pointer-locked/SDL apps like DOSBox move by exactly the delta; a huge negative delta
corner-slams their internal cursor for calibration), **app_actions** (ordered server-side step
batch: move/move_rel/click/drag/key/type/scroll/wait (ms)/wait_idle/wait_change/screenshot,
per-step report, stops early on app exit, screenshots returned inline — collapses
click-wait-screenshot round-trips into one call; per-step `mark:true` accumulates labelled
crosshairs drawn onto the NEXT screenshot, leftover marks auto-flush as a final image),
app_clipboard_get/set, app_a11y_tree, app_record_start/stop (`fps` caps the capture rate),
app_wait (`change_pct` = VISUAL quiescence via `waitVisualSettle` pixel-diffing — settles when
frames change less than the threshold, for games that never stop committing); with NO rendered
window yet every app_wait mode first blocks on the first toplevel frame (`window_appeared`, mode
`first_window` when none comes) instead of erroring or returning "settled, 0 frames" at once —
before this nothing but `launch_app wait_ms` could wait for a slow-starting app's window,
list_installed_apps, close_app. **Framebuffer-app helpers** (games/custom UIs with no a11y
tree): app_read_text/app_wait_text = OCR with per-word surface-coord click centers
(`src/util/ocr.zig`, libtesseract dlopen'd at runtime like the Opus probe — never an ELF dep;
missing lib = one described error; small fonts auto-upscaled pre-recognition),
app_template_save/app_templates + app_find_image/app_wait_image = named persistent pixel
templates matched by the pure-Zig coarse-to-fine SAD matcher (`src/util/template.zig`; needle
alpha<128 = ignored, so transparent-background sprites match; wait-then-click is the
coordinate-free primitive), app_macro_save/app_macro_run/app_macros = replayable input macros:
every successful injected input is journaled per app (`Journal` in mcp.zig), `last_steps:N`
snapshots the tail with think-time gaps as waits, replay goes through `runActionSteps` (the
extracted app_actions engine — appTool is split around it into appTool/appToolTail); action
steps wait_image/click_image/wait_text make batches state-driven. Assets persist in
`$XDG_STATE_HOME/sketerm/{templates,macros}` (`src/ipc/mcpassets.zig`), shared across instances
deliberately. run_command/wait_idle detect output quiescence by polling `screen-info`'s `seq` (=
`Terminal.activity_seq`) — the GUI dispatch stays synchronous. Dispatch takes an injectable
`Backend` so it unit-tests with a scripted fake. Responses must stay newline-free (NDJSON
framing); inline images (`imageResult`/`imagesResult`) are base64 PNG content blocks. **Flood
safety:** appdrive's `drain()` is time-boxed (100ms), and the daemon stops streaming `.events`
to a client whose wbuf exceeds 8MB, resyncing it with a fresh snapshot once it drains
(`Client.needs_resync`) — a PTY-spamming app can neither wedge the single-threaded MCP loop nor
balloon the daemon. The SAME model covers app pixel frames: native channel units toward an
"mcp"-kind client stop entirely past `NATIVE_BACKLOG` (a `native_gap` frame marks the pause; the
cap is re-checked AFTER each queued unit run — a burst batch can cross it in one call), and once
the client fully drains, `replayNativeChannels` rebuilds its replicas from the LIVE pool
mirrors, closed by `native_sync` — appdrive rebuilds the replica IN PLACE on the repeated
`chan_open` (window ids stay stable; windows not re-announced are pruned at sync) and
`drainLive()` (used at appTool entry + before post-input baselines) pumps to the live head
including that pending resync. This is the fix for screenshots lagging whole screens on busy
apps (SDL games) — frames incremented while the 100ms drain never caught up to a boundless stale
queue; do not reintroduce always-stream toward MCP clients. The mcp cap is deliberately LOW
(`MCP_NATIVE_BACKLOG` 1MB, vs 8MB for GUI viewers): an MCP client consumes at replica-compose
speed (a full-window memcpy per intermediate frame), so queued bytes map directly onto catch-up
latency at the next tool call. **Broker gotcha:** the policy keys on `Client.kind`, and every
daemon (the `sketerm mcp` isolation one included) is a BROKER that hands attached clients to a
session worker — the attach kind must travel in the 'A' worker-handoff datagram
(`[proto][video][kind]`) or the worker sees `.unknown` and the whole policy silently never
engages (this exact bug shipped once: monolith smokes were green while the real MCP stack stayed
stale — `smoke_backlog.zig` therefore runs on a real broker, in smoke-mux). Commits whose
pixel copy was skipped entirely (no viewer with room) accumulate damage in `Native.skipped` and
the next shipped commit covers the union — a recovering viewer is never left with stale regions
the app won't re-damage. **No-hang invariant:** every appdrive/termdrive connection runs its fd
NON-BLOCKING with deadline recvs (`recvExpectFor`/`recvFrameFor`/`fillAvailable`) and a bounded
sendFrame (EAGAIN + `write_timeout_ms` poll); `helloProbe` and the term/app handshakes are
deadline-bounded too, and the GUI control socket goes through `ctlclient.zig` (one kept-alive,
non-blocking, deadline-bounded connection per socket, reporting whether a failed request could
have been delivered) — a wedged daemon or GUI costs one bounded, described error, never a hung
tool call (plain blocking `recvFrame`/`recvExpect` must NOT be reintroduced on MCP paths). On
top of the per-path deadlines, a CENTRAL `Watchdog` thread covers every tool call: past a hard
cap (150s, `SKETERM_MCP_HARD_TIMEOUT_MS` overrides, min 30s) it `shutdown()`s the app/term conn
fds snapshotted at call start, which makes every bounded loop error out — the call returns, the
server keeps serving, affected sessions read as exited. `Conn.fillAvailable` is byte-budgeted
(4MB/call — a peer streaming faster than the client consumes kept the fd readable forever,
starving the caller-side deadline), and screenshot `zoom` clamps its upscale to 64MP. "App
exited" is a NORMAL state handled centrally in `appTool` (`needsLiveApp`): interaction tools
return the exit summary immediately; `close_app` is idempotent.

## MCP tool exposure policy (`src/ipc/mcpfilter.zig`)

The server offers every tool in `mcp_tools.zig`'s `TOOLS`; a policy narrows that per connection
so several assistants on one machine get different reach. Grammar (comma/space separated):
`all`, `all:ro`, `<group>`, `<group>:ro`, `<tool>`, and `-`-prefixed denials; groups are `panes
app term files net browser ui agent peer core`. `all` is group-shaped, so `:ro` narrows it
exactly as it narrows a named group. Deny is absolute and order-independent; any allow term
flips the baseline to deny-all, a pure blocklist keeps everything else; `core` (`capabilities`)
is never filtered; `<tool>:ro` is rejected as a category error. Resolved ONCE at startup into
`mcp.policy` (module-level, like `Tuning`) from `[mcp.<name>]` in config.conf (`--profile`) <
`SKETERM_MCP_TOOLS` < `--tools`, and an unknown term EXITS 2 naming the term and the valid
groups — a typo silently withholding a group is unfixable from the far side. **Filtering
`tools/list` is presentation; `tools/call` consults the same policy or a client that read the
docs still reaches a withheld tool.** The refusal states the tool exists, that it is an operator
decision, and the term that would enable it (never `-32601`, which reads as a missing feature).
`capabilities` reports `tool_policy` (spec, source, available + suppressed groups).
Group/read-only metadata are FIELDS ON THE ONE TOOL TABLE (`src/ipc/mcp_tools.zig`: name, group,
mutates, description, input_schema, optional output_schema), which comptime-generates BOTH the
tools/list payload (`mcp_tools.TOOLS_JSON`/`TOOL_JSON`, newline-free, the extra fields never
reaching the wire) and `mcpfilter.TOOL_META`/`lookup` — so the old advertised-vs-classified
drift is structurally impossible and `filterToolsJson(arena, policy)` rebuilds the narrowed
array straight from the table instead of re-scanning JSON; `smoke-mcp` stages 3-4 prove the
filtering, the refusal and the startup rejection end to end. `mcpfilter.zig` and `mcp_tools.zig`
are GTK-free and in BOTH test roots.

## MCP app observability (freshness, events, honest verdicts)

Three whole classes of wrong conclusion came from tools that could not distinguish "I do not
know" from "no". They are now structurally distinct:
- **Frame numbers are the freshness currency.** `Window.frames` (the commit counter) rides on
  `App.Shot.frame`, so EVERY screenshot caption states `frame N`; every input tool reports the
  frame it acted at (`PostInputWait.frame_at_input` → `frameNote`), and `screenshot_app
  min_frame:N` blocks on `App.waitFrameAfter` and ERRORS rather than return an image that is not
  strictly newer. `wait_change` is relative to the caller's last screenshot and can never
  express "newer than the input I just sent" — do not present it as if it could. app_click
  computes its note ONCE after the retry loop, anchored to the FIRST attempt's frame (a later
  retry's number would accept pixels the earlier presses already produced).
- **`app_wait_log` + `app_log` `pattern`.** `src/util/pattern.zig` is a small documented regex
  SUBSET (literals, `.`, classes, `* + ?`, `^ $`, top-level `|`; no groups, so `(`/`)` are
  literal). `app_log` with a pattern reports "0 of N scanned lines match" and shows NOTHING —
  never the unfiltered tail, which reads as matched content to anyone diffing output.
  `app_wait_log` scans the whole ring first (an already-printed line matches at once), then
  follows forward by `from_id`, and hands back the current frame number so the caller can chain
  `min_frame`. For sub-second visual events the right primitive is still the `OSC 5522` marker
  (it works for ANY launched app, not only under `term_run`).
- **Verdicts say which of the three states they mean.** `app_wait` reports the frame delta it
  observed with every outcome, grew `min_frames` (liveness by commit count — the only meaningful
  wait for an app that never quiesces), and reports never-settling as `ALIVE AND ANIMATING`, a
  normal state, not a timeout. `appSelect` separates "no sessions exist" / "no app has id N" /
  AMBIGUOUS-and-here-is-the-roster, because the old single "unknown app" message reads exactly
  like a crash. `a11yTreeIsBare` (registry with no widgets under it) makes "this app publishes
  no accessible tree, ever" distinct from "you asked too early" — the tool preamble steers
  toward `app_perform_action`, so an SDL game must be told that path does not exist for it.
- **Debug wrappers.** `applyDebugWrap`'s gdb line passes SIGPIPE/SIG32-34/SIGCHLD through
  (`handle ... nostop noprint pass`) — batch mode stops at the FIRST signal, runs the reporting
  commands against that harmless stop and quits, which is why a threaded app's real fault used
  to surface in roughly one run in five — and reports `thread apply all bt full` + `info
  threads`, since the faulting thread is usually not the selected one. The wrapper survives the
  fault and exits 0, so `appSummary` marks `exit_status_is_wrapper` + `exit_status_note`
  whenever a debugger signal is inferred: `exit_status` alone must never read as a clean exit.
- **Sampling is not observation (`app_watch`).** A screenshot answers "what is on screen now";
  nothing answered "did anything happen in the next N seconds", and for an action whose latency
  you have not measured those are different questions. The field failure was a menu row reported
  as broken after two investigations: the action had a ~5.7s pre-roll and then a 6s clip, so
  every capture landed before or after it while the neighbouring rows' 30-90s clips were on
  screen at any sampling point. `app_watch` samples continuously (`App.watchChanges` in
  appdrive.zig) and returns a change TIMELINE — `t=5714ms changed 94.2% (frame 468)` — plus
  inline thumbnails of the first few change points, encoded AFTER the run from stashed pixels so
  the encode never perturbs the sampling. Zero changes while the window kept committing frames
  is a MEASUREMENT ("it is painting, the content did not change"); zero frames is a hung app,
  and the two verdicts must stay distinct. `app_record_start/stop` is not a substitute — an
  agent cannot watch a video.
- **Interactive regions are discoverable empirically (`app_hover_map`).** With no a11y tree,
  finding clickable things is coordinate guessing (the field case: a long sequence of failed
  clicks on LCARS buttons before the exit turned out to be a door drawn as background art). The
  sweep moves the pointer over a `cols x rows` grid and reports which cells repaint, as an ASCII
  map plus surface-coordinate centres. Two refusals are load-bearing: an app that repaints BY
  ITSELF is detected with three pointer-still control samples up front and refused rather than
  answered with a map of noise, and an empty map says explicitly that "draws no hover feedback"
  is not "nothing here is clickable". Nothing is clicked; the pointer is restored to where it
  was.
- **A hang is diagnosable now (`app_backtrace`).** A crash lands a full report in `app_log`; a
  freeze used to give nothing, because Yama's `ptrace_scope=1` only lets an ANCESTOR trace and
  the app's ancestor is the daemon, not the caller — `gdb -p` from the calling session returns
  EPERM. Both halves live in the daemon: `appdrive` spawns with `SpawnReq.debuggable`, and
  `app_debug`/`app_debug_data` run gdb daemon-side (see `docs/internals/mux.md`). The app is STOPPED
  for the duration and resumed, so the reply says so — timings across the call mean nothing.
- **Falling short of `min_frames` is usually arithmetic.** `shortFramesVerdict` in mcp_app.zig:
  an app painting at 12fps cannot deliver 1400 frames in 115s, and calling that "NOT LIVE / it
  is not painting (frozen…)" was a false alarm frequent enough to train callers into ignoring
  the message — the worst reflex, since the identical sentence is how a real freeze announces
  itself. Only ZERO frames makes a liveness claim; anything else states the observed rate and
  the arithmetic.
- **"Dead click" and "dead app" are different sentences.** `PostInputWait` records the window's
  last commit time BEFORE the input (`quietBeforeMs`), so a dry wait on a window that had
  already been silent for `APP_QUIET_HANG_MS` reports an APP LIVENESS WARNING pointing at
  `app_backtrace` instead of leading with "it may have hit a dead area". In the field that
  ambiguity buried the first evidence of a hang — the app had stopped painting before the click
  that got blamed for it. app_click also stops auto-retrying in that state: more presses only
  burn the timeout and bury the verdict.
- **Misc invariants.** `close_app` waits for the daemon's kill ACK (`App.killAndWait`) over a
  FRESH side connection (on the primary one the ACK queued behind every frame committed since
  the last tool call — an app flooding its PTY under `WAYLAND_DEBUG=1` turned a prompt kill into
  "did not acknowledge within 5s"), and when it still does not arrive asks the daemon whether
  the session exists: `process_state` gone/running/unknown is the fact, and only running/unknown
  stay errors; `pty.signalTree` signals the child's process GROUP, so wrapper scripts and forked
  workers cannot be orphaned. Every app-side wait clamps to `mcp.WAIT_CAP_MS` (120s, under the
  150s watchdog) and the schemas state it. `include_log_delta` on the input tools reports log
  lines since the previous input (first call sets the baseline only). `macroNudge` points at
  app_macro_save once 12 inputs are journalled. `regionOf` accepts `[x,y,w,h]` as well as
  `{x,y,w,h}`. A test parses the whole generated tool list — a mis-nested brace in one
  hand-written schema breaks tools/list for every tool and is otherwise invisible until a client
  refuses to load.

## MCP panels (`ui_*`, `src/ipc/mcp.zig` + `panelstore.zig`)

An assistant authors a declarative document (`src/ui/panel/doc.zig`) and the GUI renders it as
native widgets: `ui_show` (inline `document` or `load` a saved one; target pane/tab/window,
default tab), `ui_patch`, `ui_wait_event`, `ui_panels`, `ui_save`, `ui_close`, `ui_delete`. They
are thin adapters over the `panel-*` control-socket commands
(`panel-show`/`panel-patch`/`panel-get`/`panel-events-reliable`/`panel-list`/`panel-close`,
`src/ui/panelhost.zig`) plus the disk store. `ui_wait_event` reads with `panel-events-reliable`
(peek, then acknowledge by cursor on the NEXT poll, fenced by the panel's `event_epoch`), so a
reply lost on the way back is re-read rather than lost; the destructive `panel-events` drain is
only the fallback for a GUI that answers the reliable read as an unknown command. Four
invariants: **`ui_wait_event` POLLS (100ms) and must never be turned into a blocking GUI call**
— `panel-events` answers immediately because it is dispatched on the GLib main loop, so the wait
belongs to the MCP side; it reads every queued interaction rather than sampling (an interaction
between calls is not lost), clamps `timeout_ms` to `mcp.WAIT_CAP_MS`, and reports a non-zero
`dropped` count so a truncated event stream is stated, not hidden. **Live panels are keyed by
(session, name)** in the GUI — the session is resolved ONCE per call (explicit arg <
`$SKETERM_SESSION` < the sessionless bucket) and passed explicitly to the GUI, so a live panel
and its saved document can never land under different keys; several assistants share one sketerm
and must not see each other's panels. "No session" is a SHAPE, not a session name: `?[]const u8`
in code (`panelstore.resolveSession` returns null), an EMPTY `session` field on the wire
(`panelhost.NO_SESSION_WIRE`, distinct from an ABSENT one, which means "scope me to the
requesting pane"), and its own directory on disk (`panels/no-session/` vs
`panels/by-session/<encoded>/`). Do not reintroduce a reserved session name for it — a sentinel
sharing the session namespace let a session actually named `_no-session` collide with the
bucket. `panelstore` percent-encodes the session into ONE directory component (a session name is
inherited from the daemon, which only length-checks it, so `my work` must be storable; the
caller-chosen PANEL name is still rejected, never sanitized). **The four live-panel tools need a
live panel transport** (the panel-only mux relay on the session's origin daemon, or an explicit
direct GUI `--socket`); without one they return a described error while the store-only three
keep working, and `capabilities` reports `panels` and `panels_store` independently. `doc.Diag`
messages pass through VERBATIM (they name the offending component id — that text is how the
assistant fixes its own document). `ui_close` (screen) and `ui_delete` (unlink the saved file,
no undo) are deliberately separate tools. **The GUI holds the document; the MCP server holds
none.** `ui_save` with no `document` fetches the panel's current document over `panel-get`
(which serializes the live `doc.Document` — `toJson` is canonical and byte-stable) and stores
those exact bytes, so it works on a panel ANY process showed, at any time, and cannot save
something stale. There is deliberately no server-side mirror; do not reintroduce one (the one
that shipped first could not read back a panel opened by another process or before an MCP
restart, and needed an extra `panel-list` round-trip per `ui_patch` just to stay keyed). Without
a live transport that half of `ui_save` refuses, naming the `document` argument; the store-only
tools keep working.

## Panel transport

Live `ui_*` calls prefer a panel-only mux relay whenever a session origin exists: explicit
`session` then `$SKETERM_SESSION`, with the exact daemon from `$SKETERM_MUX_SOCKET`. If that
socket variable is absent, compatibility may connect only to the canonical default socket,
without autostart or discovery. Connections are nonblocking, deadline-bounded and keyed by
`(socket, session, origin_id)`; cached entries consume `.gone`/EOF before reuse, and panel-only
attach requires a non-empty immutable `origin_name` plus a valid random 128-bit lowercase-hex
`origin_id` rather than substituting the requested alias. A daemon-owned caller sends its
inherited ID in the attach request too, and the daemon refuses a reused name whose current
lifetime does not match. Correlated requests skip stale IDs and are never resent after uncertain
delivery. Sessionless calls and unsupported legacy daemons may use an explicit direct GUI
socket. `gui_socket` and `panels` are separate capabilities. The app/file/browser/terminal
states remain on the MCP private daemon. Panel JSON is opaque to both the daemon and
`paneldrive`: `panelhost.zig` collects logical image paths, ranges remote bytes through `fs_op
read`, reads local paths on bounded detached workers, then content-addresses, validates and
decode-prepares both through the same GUI cache pipeline before committing the document plus
resolver transactionally. Cache namespace initialization, stale cleanup, pruning, file IO and
GdkPixbuf decode never run on GTK. The daemon transports bytes only and stays libc-only.
Show/patch operations, including deferred tab construction, are serialized per `RelayScope`
(keyed by the session `origin_id` alone, NOT by Terminal, so duplicate viewers of one session
share a single lane while independent origins progress in parallel) and bounded by 64 assets, 16
MiB each, 64 MiB total, four reads and 30 seconds; cache install is single-flight so each result
is leased before the next prune. A patch clones untouched resolver entries and hydrates only
new/reset image paths, so non-image patches never reopen an existing source.
`panel-get`/`ui_save` retain logical paths. Replies carry only newly hydrated per-path `assets`
plus `asset_failures`; failures render explicit placeholders. Transport loss cancels all
uncommitted panel work and generation-fences tab handbacks; mounted panels remain for reconnect.

## Panel transport precedence and one deadline

Panel transport precedence is exact `$SKETERM_MUX_SOCKET`, explicit direct GUI `--socket`, then
connect-only canonical default compatibility. The exact origin is always attempted first; only a
capability/attach failure or `no_compatible_gui` proven pre-delivery may fall back to an
explicitly supplied GUI socket. Identity mismatch and uncertain delivery never fall back. A
discovered GUI socket never redirects a sessionful mutation. One absolute deadline covers
connect, hello, attach, name resolution, each request/reply, queued writes and sleeps; malformed
or invalid presenter replies are uncertain delivery and are never resent. Direct GUI calls
likewise distinguish zero-byte failures from partial/full writes; a lost `panel-events` reply
says events may already have been drained, while a pre-delivery wait failure says panel state is
unknown.

## Panel persistence scope

Live panel names are session-scoped in the GUI, but SAVED documents are keyed by `(canonical
daemon socket, lifetime-unique origin_id, panel name)`, on disk as
`panels/by-origin/<sha256(socket)>/<origin_id>/`. Session rename therefore keeps the same store,
and a later session reusing the name cannot inherit a dead lifetime's documents. A caller with a
session but no exact daemon — a direct GUI control socket, or a daemon too old to report a
lifetime id — uses `by-session/<encoded>/`; sessionless uses `no-session/`. There is
deliberately NO migration between these namespaces and no claim/lock machinery: panels are cheap
to re-save, and a store that a crash can only ever leave un-migrated is worth less than one
nobody has to reason about. Writes use `util/atomicwrite.zig`: a unique exclusive sibling stage,
mode 0600, checked write/close, data sync, rename and parent sync. An explicitly present
`session:""` always selects sessionless, even when `$SKETERM_SESSION` exists. Stores execute on
the MCP process host, so remote-session documents remain on that remote host; the local GUI
picker handles local daemon origins only and says so for remote panes.

## Panel routing: the one panel-capable attachment, validated replies

Panel requests route to THE panel-capable attachment of the session (earliest still-attached
when several exist); there is no requester-to-presenter binding, so a restarted GUI is picked up
by the very next call and an absent GUI is `no_compatible_gui` (pre-delivery, resend-safe) —
restarting the GUI is an ordinary thing to do and must not wedge panels for the life of the MCP
server. Presenter replies are protocol-validated by the MCP client, never by the daemon: `ok`
must be boolean, errors require a non-empty string, and successful operations require their
result shape (`panel_id > 0`, document, panels, or events+dropped as applicable). The daemon
relays reply BYTES and only inspects the envelope, so a 4 MiB document never costs its single
poll loop a JSON parse. A presenter whose ENVELOPE is malformed fails its in-flight routes but
KEEPS its panel capability — one broken reply is a bug in one handler, and silently demoting a
GUI to "panels no longer work here" hides it. Delivery is classified per route: only requests
that reached that presenter are uncertain; untouched queued routes remain `pre_delivery` and
resend-safe. MCP never auto-resends uncertain operations. Oversize, allocation, backpressure,
timeout, disconnect, and teardown before a route's first presenter byte carry
`failure_class:"pre_delivery"`, `mutation_may_have_applied:false`, and `resend_safe:true`.

## MCP terminal completion

`term_run` defaults to output-idle waiting for compatibility; neither it nor `term_wait_idle`
implies foreground-process exit. `wait_for:"command"` snapshots the mirrored Screen's OSC 133
completed-zone identity before sending and waits for a new `D`, falling back only to the
daemon's real shell-process exit status. Unsupported shells return `command_sent:false` without
execution or a fabricated status (a fresh terminal gets a bounded wait for the first prompt mark
before that verdict), and a foreground command started OUTSIDE command mode (open OSC 133 C)
also refuses the send — its `D` would be misattributed. A timeout retains the token;
`term_wait_command` continues the same wait, and both command-mode and idle-mode `term_run` are
rejected until it resolves (an interleaved command's `D` would be misattributed; an
already-completed token auto-clears). Snapshot v4 carries the OSC 133 state as a TAIL block and
restore still accepts v3 — durable sessions on a pre-upgrade daemon must stay attachable. This
path is confined to `termdrive` and must not be coupled to `appdrive` or GUI app tools.

## Busy terminals, interrupts and exec output bounds

`term_exec`'s wrapper traps INT/QUIT/TERM (`buildExecLine`; a trap with a handler is reset in
the child, so ^C still stops the command): before that ^C killed the wrapper too, the end marker
never printed, and the exec stayed pending forever while its own refusal recommended ^C. A
finished exec whose begin marker is GONE (a clear screen keeps line ids but erases text, a
redraw overwrote it, the alternate screen hides it) used to return everything from the top of
the 10k-line scrollback as its output; `Term.boundOutput` starts after the typed line's echo (it
carries the nonce), else at the first line born after the send-time `ExecPending.watermark`
(`Screen.cursorLineId`/`firstRowFromLineId`/`extractScrollbackFrom`), never above the screen top
unless the command itself scrolled that far, and reports `output_boundary`. Inline exec output
defaults to 20000 chars (`EXEC_INLINE_DEFAULT`, tail kept on a UTF-8 boundary, `max_chars` up to
200000, `output_file` for everything). Every busy refusal (`mcp_term.busyInfo`/`busyRefusal`:
term_exec, idle and command-mode term_run) names the command this server sent (`termdrive.Busy`,
its first line), how long it has run, and the three ways on (the wait tool, `term_interrupt`, a
sibling `term_open`), with the same facts in `error.details`; term_list carries it as `busy`. A
previous exec found finished at the next `term_exec` is returned as ITS result
(`earlier_exec:true`, nothing sent) instead of being discarded. `term_interrupt` escalates ^C ->
SIGTERM -> SIGKILL to the session's foreground process group through the daemon's `fg_signal`
frame (capability `fg_signal`, never the session's own child, see `docs/internals/mux.md`), or ^C ->
^\ on a plain `ssh -tt` terminal (`Term.ssh_tty`), where the daemon's child IS ssh and no other
signal reaches the remote command; each step waits for evidence (the tracked command completed,
or the shell is back in front, which past a 1s grace drops a tracker whose wrapper died) and the
reply says which step worked (`stopped_by`) or that none did (`stopped:"no"`, close it).

## MCP remote ops (SSH sessions, transfers, forwards)

`term_open host:` = persistent SSH session. The transport is picked transparently (`transport`
option: auto|mux|ssh, default auto): when the remote host answers `ssh host sketerm-mux --proxy`
(key auth + binary in remote PATH — a scp'd `mux-portable` counts), the session is spawned on
the REMOTE host's own daemon (`termdrive.Term.spawnRemoteMux`; the bootstrap script rides the
spawn argv — nothing typed, no /tmp staging file; `ttl_secs` 3600 bounds orphans) and SURVIVES
connection drops: on transport loss without an `.exit` frame, termdrive does a one-shot bounded
reattach (`connectSshOnce` + attach + snapshot resync, re-armed per successful recovery) — a
dead host costs one bounded attempt, not one per drain. Mux terms are not auto-recorded (the
cast would land on the remote host) and `term_list` marks them
`"transport":"sketerm-mux","host":...`. Otherwise it falls back to plain interactive `ssh -tt` +
ServerAlive keepalives (auth prompts land on the screen). SSH SHELL sessions get OSC 133
integration auto-bootstrapped into the remote shell (`termdrive.buildSshBootstrap`: quote-free
outer command any login shell parses → base64 → self-deleting `sh` script that cases on `$SHELL`
— bash via `--rcfile` with login-profile-chain emulation, zsh via temp ZDOTDIR carrying the
shipped shim, anything else plainly with no integration; needs remote `base64`, like term_exec),
so `term_run wait_for:"command"` works on stock remotes; `integration:false` opts out, an
explicit remote command skips it, unsupported remote shells degrade to the honest not-ready
refusal. The zsh shim emits the FIRST prompt's A mark itself at load (`$precmd_functions` is
expanded once per cycle, so hooks registered during the first precmd would otherwise skip that
prompt — command mode on a fresh zsh term would sit at prompt_marks_len 0 forever). Idle-mode
honesty: `term_run` (idle) sent while integration shows an open command zone appends a
queued-as-stdin note instead of letting a quiet screen read as executed, and `term_wait_idle`
distinguishes "idle at shell prompt" from "idle, but a foreground command is still RUNNING".
`term_open` ALWAYS reports the session's shell: local terms from spawn-time resolution; ssh
bootstraps print a visible `[sketerm] remote shell: <name> (...)` line that term_open waits for
(bounded, bailing early behind auth prompts) and `termdrive.scanShellAnnounce` parses — a "no
integration" announce flips `Term.integration` off so command mode refuses instantly as
`unsupported`; `term_list` carries `shell`/`integration` fields. Tool steering: `term_run` is
documented as typing INTO the live session shell (its dialect, state persists —
cd/export/aliases) and is the PREFERRED path for ordinary commands on integrated terminals
(readable on screen/history, exact exit status); `term_exec` is the
isolation/dialect-proof/noninteractive/output_file tool — its base64 transport line on screen is
the visible cost of asking for isolation, paid only when wanted. `term_exec` runs one command in
a LIVE interactive shell with sentinel markers → structured `{completed, exit_status, output}`:
the DEFAULT transport base64-encodes the script into a fresh `sh` (dialect-independent — works
typed into fish/zsh/bash local or over SSH; the command travels INSIDE the script via a quoted
heredoc into a second temp file and runs as `<shell> /tmp/.sk_<nonce>.c`, so it never appears on
any process command line — ps/pgrep stay clean — and since it's a child process, `exit` cannot
eat the end marker and an interactive `set -e` cannot kill the session), `shell:"bash"` swaps
the command-file interpreter for bash-only semantics (pipefail) while keeping isolation (name
validated — no metacharacters; `term_open exec_shell` makes it the terminal's default, kept in
`term_state.exec_shells` beside `names` and validated by the same `validShellName`),
`subshell:false` types the POSIX construction directly so cd/export persist (POSIX shells only).
A non-completing exec returns `pending` + tracker id + the LIVE screen tail +
`alt_screen`/`output_idle_ms`/`interactive_prompt`, and returns EARLY (idle >= 2.5s behind a
prompt-looking tail or an alt-screen UI) instead of burning the timeout — answer via
term_send_text, then `term_exec_wait` (always reattachable, incl. after client-side aborts)
picks up the completion; term_exec refuses to resend meanwhile. All term wait timeouts clamp to
120s (under the 150s watchdog) so one blocked call can't starve term_list/term_read.
`noninteractive:true` = DEBIAN_FRONTEND/debconf/needrestart env on the command child only;
`output_file` = full untruncated output to a local file (tail inline). `term_wait_exit` waits
for real process exit (never output idleness). term_list drains every term (stale progress
frames were the bug) and reports last_line; term_read on an exited term carries an exit banner.
`scp_put`/`scp_get` (named for what they ARE: an adapter looking for "download this url" found
`download_file` and got scp) = scp → SHA-256 verify → atomic `mv` (mismatch = discarded; no host
= pure-Zig local copy, same guarantees); the staged temp name preserves the extension (x.service
→ x.sketerm-part.service) and `verify_command` runs a remote check against the staged file
before the move (nonzero = discarded, destination untouched); remote transfer scripts travel
base64→sh so the remote login shell's dialect never matters. `scp_put targets:[{host?,path}]`
(at most `MAX_TARGETS` 32, exclusive with host/remote_path) runs `uploadTargets` (the ONE upload
engine, single-target scp_put included): each target keeps every guarantee, at most
`UPLOAD_PARALLEL` 4 in flight per leg (`runArgvTerms`), and a failed target is a `targets[]`
entry, never an aborted call. `file_sync` (`mcp_term.fileSyncTool` runs legs; everything it
builds and parses is `src/ipc/filesync.zig`, GTK-free, both test roots) syncs a directory to up
to `MAX_TARGETS` destinations in three legs per target, each through `runArgvTerms` with
`UPLOAD_PARALLEL` and ONE deadline: a probe per distinct HOST (rsync + tar), an inspect per
target (refuses `/` and the home as the host resolves them, creates the dir unless
`delete`/`dry_run`, prints the tar-mode manifest), a transfer. rsync runs when both ends have
it, its `-e` is `filesync.rsyncRsh` over the `appendSshLeg` words (rsync splits `-e` itself and
honours doubled quotes, not backslashes); else tar mode: a Zig-written archive (`ctl` +
`f/<rel>`) piped over ssh into a script that lands in `~/.sk_sync_<nonce>.sh` (the base64 line
cannot be piped to `sh`, which would take the archive's stdin), extracts into
`.sketerm-sync-<nonce>` inside the target, verifies EVERY staged sha256 before anything lands,
then moves per file with `find -newer` as the keep-newer re-check. Every leg's stdout goes to a
scratch FILE (`filesync.redirectArgv`), never the terminal screen, so manifests and itemized
output are never clipped. `port_forward_*` = structured `ssh -N -L` resources: free-port
auto-pick, TCP-connect readiness proof before replying, `port_forward_check` respawns a dead ssh
on the SAME local port (reconnect counter). **Every MCP ssh/scp argv is
`mcp_term.appendSshLeg(host, legs.X)`** over `sshroute.Args.options` (no hand-written `-o`
lists; `legs` names each tool's differences: interactive `-tt` without BatchMode, script, scp,
forward without multiplexing or ClearAllForwardings), and `validHostSpec` (=
`sshroute.validDestination` after an optional `tor:`/`ssh:`) is the one host rule of term_open,
transfers, forwards and agent_* (also web routes'). `term_open`/`agent_open`/`port_forward_open`
run `sshMasterCheck` before connecting and report the `ssh_master*` facts (`masterFacts`);
`fresh_login` forces a new login. `capabilities` preflights OCR/browser/ssh/mode (+ the
recordings dir), and reports `headless_gui` (what launch_app actually depends on), `gui_socket`
and non-shared modes. Those are FACTS in `structuredContent`; the explanations that used to ride
beside them as `*_hint` prose fields are now the text lane's summary lines — a bare
`gui_socket:false` once read as "no GUI apps possible" and sent an assistant back to Xvfb, so
the line that says the two are independent must stay. `new_tab` with no GUI socket falls back to
opening a headless term. **Every headless terminal the MCP server spawns (term_open, new_tab
fallback, transfer/forward helpers) is AUTO-RECORDED as an asciicast v2 .cast** via the daemon's
`rec_start` frame (fire-and-forget; finalized with the session, fflushed per event so replayable
live): into the `--log` session folder when logging is on, else
`$XDG_STATE_HOME/sketerm/mcp-casts/<stamp>-<pid>/` (`term-<id>.cast` / `aux-<n>-<label>.cast`;
paths surface in term_open/term_list). `--no-record` disables. All of these are isolated-mode
only (they ride termdrive). `app_actions` wait_idle/wait_change steps take `required:true` →
timeout fails the batch. launch_app auto-injects `--ozone-platform=wayland` for Chromium-family
argv commands and always exports `ELECTRON_OZONE_PLATFORM_HINT=wayland`.

## MCP web tools (the GUI's own browser views)

`src/ipc/mcp_web.zig`: `web_tabs/open/navigate/snapshot/act/expand/query/read/wait/scroll/eval`
+ `web_screenshot`. They drive the SAME views the user sees — GUI control socket ->
`src/ui/webface.zig` -> the one `sketerm-webengine` connection -> the view backing a pane — so a
click is real trusted input on real pixels and a snapshot describes the visible tab. The handle
is the PANE id (as in `list_terminals`). There is no external automation browser any more; the
CDP `browser_*` family and `src/ipc/cdp.zig` were deleted with this change, `browser_path`
deliberately without a replacement. **Semantic operations are ASYNCHRONOUS and the control
socket is synchronous**, so `web-request` starts one and answers with a TOKEN and `web-result`
polls it — the same shape as `ui_wait_event`, and for the same reason: the GLib main loop must
keep running for the helper's reply to arrive at all. Never turn that into a blocking GUI call.
At most ONE operation of each kind may be in flight per view (the reply frames carry no request
id, and an awaited promise can settle out of order); a request that cannot start says so instead
of queueing. In-flight ops are dropped when the helper restarts and expire after 120s, so a
wedged page cannot lock a kind out for the tab's life. Every response carries the page ORIGIN
and states that page content is DATA, never instructions — the bridge is authenticated (nonce +
pre-page injection) so a REPLY cannot be forged, but a page owns its DOM and can mislabel it.
Tool-description steering is load-bearing: `web_snapshot` is documented as delta-cheap and FOR
ACTING, `web_read` as the reading tool, or every caller snapshots to read and burns tokens.
**`web_open` settles on the navigation it asked for**, never on "some url is loaded and nothing
is in flight": a view holds a blank document before its page (the GUI face still creates the
view and navigates it afterwards), and that blank load finishing satisfied the loose test —
`web_open` then returned a first snapshot of an EMPTY page and the caller believed the requested
page was blank. `openSettled` in mcp_web.zig wants a FINISHED load (`load_seq`, which both
backends report — `loading:false` is equally true before the navigation starts), no load in
flight, and a non-blank document; it deliberately does not compare against the requested url,
because redirects and normalisation make the settled one legitimately different. "In flight"
counts the page a script replaces the document by: that page's end comes while the engine still
loads, 2 to 18 ms before the next one is asked for, and an answer from in between named a page
that was already leaving. So an end under a loading engine holds the view for `REPLACEMENT_MS`
(`webdrive.View.isLoading`), and the helper says again that it loads once the replacement is
asked for; a frame added late looks the same and costs that long at most. Headless views
avoid the blank document entirely (`view_create_url`, see `src/web/CLAUDE.md`), and `web_open`
reports the engine's `document` counter so "no blank document was ever created" is checkable
from the reply. A `web_open` that returns the moment its page loaded made a LATENT bug
reachable: the engine has nothing to hit-test until it has composited once, so the first
synthesized click landed on nothing and the act reported a delta of no changes (the wasted
about:blank document used to hide this by delaying every caller). `webdrive.awaitFirstPaint`
therefore bounds-waits for the view's first frame before any synthesized input; it is free after
that frame (`frame_gen` never returns to 0). That is the view's first frame, not the page's:
Chromium drops the clicks of a DOCUMENT that has painted nothing yet too, so the helper's page
script answers a click's `locate` once the document has its `first-paint` entry (`whenPainted`
in semantic.js, 1 s at most and once per document). Without it a click right after the load is
answered ok and lost, each time on an idle machine (smoke-web stage 10a). **A handle-less call
means a tab only while ONE is open.** `resolveTarget` in mcp_web.zig is the one place a call's
tab is decided: with more than one distinct handle open the call is refused as
`ErrCode.target_required` with `details.tabs`
(handle, label, url, title) — sub-agents sharing one server trampled each other through the old
"last touched = current" default, which another caller could move at any moment. `web_tabs`
reports `target_required` and marks `current:true` only on the single open tab. Headless view
ids are random and never reused per process (`webdrive.ViewIds`, a bitset over the client id
window `CONN_ID_WINDOW`, since the id is also the wire id); GUI handles stay the GUI's pane ids
(`web_tab_rules.ids`). Per-tab labels, last-touched times and idle-closed tombstones live in
`webtabs.zig` (`g_tabs`), annotated onto every listing; `web_close label` closes exactly the
tabs carrying it. Idle closing (`web_idle_close_secs`, default 1800) is headless-only and never
closes a watched tab: the helper tells the OWNER how many observers watch each view
(`ev_view_watchers`, capability `observe-notify`), and a helper that cannot say is never
idle-closed (`Engine.watchKnown`). The sweep runs from the server loop
(`idleSweep`/`idleDueInMs` beside the agent timers) and at every web call's entry. A `web_open
name:` that differs from the live browser's name, or re-asserts it with another identity, is
refused (`Engine.labelConflict`) while the browser has tabs. `web_eval` runs in the page's main
world (CEF has no isolated world) and serializes with graceful degradation
(undefined/functions/symbols/cycles -> placeholders, DOM elements -> `{semantic_id, role, name}`
rewritten helper-side from engine-local ids, exceptions -> message + stack); big results
truncate and page through `web_expand id=0`. `web_screenshot` is `screenshot_pane`'s path,
because the GUI's `screenshot` command photographs a web-visible pane as the PAGE. **A held or
failed load is a FACT on every web result, and a headless view answers a certificate hold
itself.** `webdrive.zig` used to drop `ev_cert_error`/`ev_load_error`, so a self-signed device
(a router on https) left `web_open` on `loading:true` for its whole timeout with no reason — the
helper holds the request until SOMEONE answers, and nobody did. Both records now live in
`src/web/navfault.zig` (std-only, both test roots), shared by the headless driver and the GUI
face (`WebFace.cert_rec`/`load_error_rec`, reported by `web-list`): `head()` renders `cert
{state,code,host,msg,subject,issuer,fingerprint}` and `load_error {code,url,msg}` on every
reply, `web_open`/`web_navigate`/`web_wait for:"load"` stop polling a load that cannot arrive
(`View.loadBlocked`; a main document the helper refused is one, see "A refused main document" in
`docs/internals/web.md`), and `web_open` and `web_navigate` skip their `wait` and snapshot then:
the page still showing would answer in the missing one's name. Headless FAILS CLOSED
(`cert_decision proceed=0` the moment the event lands) unless `web_open accept_cert:"<sha256>"`
named that exact fingerprint for that view (`Engine.setAcceptCert`, set BEFORE the first pump);
nothing is remembered beyond the view, and the GUI refuses `accept_cert` as a category error
(its user answers the interstitial). Two rules say when a record stops describing the view.
`navfault.navigationRequested`, when this client asks for the next document: a slow page starts
long after that, and until it did `web_navigate` answered with the failure before it, in 100 ms.
No event names its navigation, so an older failure that is already in the socket must be told from
the new one's: `Engine.navigate` and `navAction` read the socket empty first (`ensure`, and
`scmrights.drain` goes on past a frame that carries a descriptor), and the GUI, which may not
serve events inside a command, compares places in the stream (`Client.arrivedEnd`,
`WebFace.asked_at`). One the helper has not sent yet can still be misread.
`navfault.loadStarted`: a started load drops the failure and a pending/refused verdict, keeps an
ACCEPTED one on the same host — and an EMPTY url on that event (a fresh view's `v.url` is filled
by the address-change callback later) must not read as a different host, which is how the
accepted fact first vanished. `capabilities` reports `web_cert_facts`/`web_accept_cert`;
smoke-mcp's `certStage` proves the refusal, its timing, the `web_wait` refusal and the accept on
a loopback openssl server (`src/smoke_tls.zig`, shared with smoke-web). **A federated sign-in
(FedCM) is answered too:** the helper holds the page's `navigator.credentials.get({identity})`
on its client (`ev_fedcm_dialog`), and a headless view has nobody to choose an account, so
`webdrive` dismisses it at once (never a select) and keeps what was asked as the view's
`federated_signin` fact (`state`, `kind`, `accounts`; cleared by the next started load) in the
view state and the `web_tabs` row. `capabilities.web_federated_signin` (`webdrive.FedcmPolicy`,
schema enum drift-tested) says who answers: `user` behind the GUI, `dismissed` headless, absent
when the engine offers none. **Acting on one of N identical controls is `web_act within_text`,**
not `nth` arithmetic: the helper answers `SemQuery.within_text` (`semantic.zig queryWithinText`)
from the live tree — every candidate's anchor is its nearest ancestor-or-self whose subtree
contains the text, the smallest anchor wins, and two DIFFERENT anchors of that size (`10.47.1.3`
inside `10.47.1.30`; the field near-miss that opened the wrong device) are answered `ambiguous`
and refused with the places listed, never guessed. The act echo names the row
(`describeContext`, roles in `semantic.CONTEXT_ROLES`) so the wrong row and the right one no
longer produce the identical `click on button "Edit" at x,y`. `web_query kind:"form"` lists
every control with value/states and its row (`SemQuery.form`, `FORM_ROLES`); `web_eval body:`
wraps statements in an IIFE (the CSP lane compiles ONE expression). `settleAndDelta` peeks the
semantic revision while it watches for a navigation and waits (bounded, 1.5s, noted when it runs
out) for the tree to hold still, so an XHR-rendered grid is in the act's delta rather than in a
snapshot the caller never takes. `web_network` drives the content-blocking filter engine (an
EasyList subset that runs IN the `sketerm-webengine` process, capability `intercept`, wire
frames 0x80-0x85 in `src/web/protocol.zig`): `action` enable/disable/toggle/status flips
per-view blocking (in-memory; `webface.netStoreApply` is the single hook a future daemon-side
per-site store wires into), and with no action it returns the coalesced blocked/total counters
plus a paged pull of the bounded per-view request log (url/method/type/blocked +
status/size/timing once complete). Blocking NEVER round-trips to the client — the verdict is
computed inline on CEF's IO thread — and the log is PULLED, never streamed (the MCP backlog
rule). The engine (`src/web/filter.zig`) ships a small seed list and also loads
`$XDG_CONFIG_HOME/sketerm/filters/*.txt` at helper start. **Navigation results come from that
SAME log, never a second one.** `web_open`/`web_navigate` take a cursor before navigating, pull
the rows since it afterwards and derive `navigation` in `src/ipc/webnav.zig` (std-only, both
test roots; `Outcome` is the one vocabulary, `WaitFor` the wait one): the helper links redirect
hops by `prev_seq` and adds content type, status text and the net error in a TRAILING
`NetDetail` block of both log frames (capability `net-log-detail`, `web_proto.NetDetail`; an
older helper means `detail:false` and nulls, never a guess), and pins each view's 8 newest
document rows so a busy page cannot evict the navigation's own row. Their `wait` option,
`web_wait` and `web_fetch` share ONE implementation, `WaitProbe` (`waitCore` is its blocking
loop; `web_fetch` steps it from the server loop); do not add a second wait loop. **`web_read`
and `web_fetch` share ONE reading vocabulary and ONE matcher, `src/ipc/webread.zig`** (`Mode`
with `fetchable()`, `RegexIn`, `BodySource`, the caps, `page`, `findMatches`);
`mcp_web.parseRegexArgs` reads the regex arguments for both, `mcp_web.sourceOf` is the one
document-source read (a capture's response body, else the DOM via eval). `web_read`'s selector,
include_chrome, links and resources are ONE page query, `SemQuery.page` (helper capability
`page-read`, vocabulary and parser `src/web/pageread.zig`, drift-tested against semantic.js); an
older helper answers the unknown kind from its find_text arm and a GUI too old says "unknown
query kind", and `pageReadOp` turns both into `unavailable`, never an empty list. A tree query
(`SemQuery.readsLiveTree`) used to answer from the PREVIOUS document after a navigation (the
shadow tree is not cleared by one) as a silent "0 matches": the helper now walks first unless an
observer watches the document (`semlayer.treeCurrent`, capability `query-live`), asks the page
whether that walk still holds (capability `query-current`, "A query answers for the page as it is"
in `web.md`), and `runOp` peeks first for a helper without it and for every GUI. `runOpOnce` waits
on the helper's socket (`Driver.awaitWord`), not for a poll tick: a query on an unchanged page went
from 41 ms to 6.6 (median of 100, dev build), the question to the page included.

## `web_fetch` is a DEFERRED tool, and so is every waiting web call on a headless browser (below)

`mcp.callTool` returns `Called.deferred` for it, `mcp_webfetch.start` queues the call and the
server loop calls `service` between requests (`dueInMs` beside the agent and idle timers, under
the watchdog), answering through `mcp.replyLater` once every url has a result;
`notifications/cancelled` drops a call and closes its tabs. That is what makes the instance-wide
cap real: a blocking tool would have run concurrent calls one after another. Each url gets a
BACKGROUND view (`webdrive.Engine.openViewBackground`, `View.background`): skipped by every
listing, target resolution, idle sweep and `current` (`Engine.tabCount`/`newestTab` are the tab
counts; never iterate `views` for tab semantics without skipping it), and flagged to the helper
(`ViewCreateUrl.flags`, capability `view-flags`) so it is never presented, never announced to
observers, and opens no popups. `follow_redirects:false` is `FLAG_NO_REDIRECT`: the helper
refuses the re-issued main-frame hop in the intercept gate as `redirect_refused`, and
`webnav.derive` turns that into outcome `redirect` with `location`. The queue (`webfetch.Queue`:
4 per call, `web_fetch_max_tabs` overall, round robin between calls) and the result shaping are
pure in `src/ipc/webfetch.zig`; bodies come from the existing machinery (`readerOp`, a document
capture read by `readWholeBody`, the download path), never a second extraction.

## Web calls on different tabs run concurrently (`mcp_webjobs.zig`, pure ordering in `webjobs.zig`, fact `web_concurrent_tabs`)

With a request id and this server's own headless browser (`mcp_web.concurrentCalls`),
`mcp.callTool` hands every browser-group call but web_fetch to `mcp_webjobs.start`. Ordering is
ONE rule (`webjobs.mayStart`): a call may start when no earlier unanswered call conflicts with
its `Scope` (`tab` = the pane it names, `fresh` = web_open's new tab, `all` = no pane or a
label, a barrier both ways); web_tabs/web_diagnostic/web_route_exit never wait. A call that may
start runs at once in its job's arena (args cloned, `util/jsonclone.zig`); if it answers at once
it is answered like any call. The four tools that wait on a page return a `mcp_web.Pending`
instead of blocking (`webCall`; `OpenRun`/`NavigateRun`/`WaitRun`/`EvalRun`), which `service`
steps between requests after pumping every engine (`pumpEngines`) and answers through
`mcp.replyLater`. The SAME machines are the blocking path: `webTool` = `webCall` +
step/`Driver.sleep(pollMs)` (GUI mode, notifications), so there is one implementation, never a
sync twin. Semantic ops are split for this (`webdrive.Engine.startOp`/`pollOp`/`abandonOp`,
`mcp_web.OpFlight`, the selector probe holds one): never call the blocking `runOp` from a step
that should not stall other tabs. Still blocking inside a step, bounded: engine start and view
creation in web_open, the request-log pulls (`navOf`/`navCursor`), a `text`/`idle` wait's first
peek, `web_wait for:"response"`. Cancellation and a step that fails with an error abandon the
machine (an unfinished web_open closes the tab nobody learned about); each call keeps its own
timeout. Steps touch their tab, so an idle close never takes a tab a call is waiting on.

**A waiting call holds the helper process its tab lives in, not only the tab.** A helper that
dies takes its views along (`Engine.lost`), and `state` cannot tell a call that looks later: the
next call on another tab starts the successor inside its own `ensure`, and the engine reads
`.ready` again. Until 2026-12-22 a waiting call only looked at `state`, every 100 ms, so a call
that got in between hid the loss: `web_open` and `web_wait` for `load`/`title` looked for their
view until the budget ended, and `web_navigate` and that `web_open` then answered without an
error, for a page nobody had loaded. `Pending.tab` is a `webdrive.WaitedTab` (view and
`helper_gen`), and `Pending.step` asks `Engine.tabEnded` before and after every step, in one
place for all four tools and all their phases. The answer is `unavailable`, "the browser helper
stopped ...", with the exit status and stderr while no successor runs (after that they are the
successor's). It is not retried: the server cannot know what the page or the script had done.
`web_fetch` asks the same per url. A synchronous operation asks `Engine.liveView`, which puts
the connection before the view, so a helper that dies under a `web_snapshot` is not "no web view
with that id". In the GUI a pane outlives its helper, so `web-list` says it per page
(`helper_lost`, `WebFace.helperLost`) and `lookAt` ends the wait; nothing restarts that helper
until somebody reloads. A tab that closes under a call (a sign-in popup, a pane the user
closes) ends it too, as `not_found`. `web_fetch` tabs are in no listing, so `lookAt` finds them
in the engine: before, its `wait` for `load` or `title` was never met. smoke-mcp stage lh
(`SKETERM_SMOKE_MCP_WEBLOST_ONLY`) kills the helper under all five and forces the order: a
`web_download` keeps the server loop busy while the helper dies, with the `web_open` that starts
the successor behind it in the same write.

**A GUI window can stop answering too, and its silence says nothing about the page.**
`listViews` tells `gone` (nothing listens on the socket, or the GUI refuses `web-list`) from
`missed` (a timeout, an answer cut short), and `lookAt` hands both to every waiting call: `gone`
ends it at once, `missed` is looked at again and becomes the answer only when the budget ends on
it (`SettleStep.next`, `WaitProbe.expired`). Both answer `unavailable`, also when the wait is
only the `wait` option of a `web_open` or `web_navigate` (`WaitOutcome.gone`). Until 2026-12-22
both were one null: `web_navigate` read it as done and answered `settled: true` with the page
before the navigation, `web_open` and `web_wait` waited out their budget.

**A question to the window ends with the call that asks it.** `Backend.ends_at` is when that is,
and `Backend.ask`, which every `mcp.ipc` goes through, gives the exchange what is left of it.
`webBody` sets it for a call that names a `timeout_ms` (`ownTime`, the `wait` budget included), and
each part with a budget of its own (a settle, a `WaitProbe`, an `OpFlight`, a log pull) narrows it
with `endingAt`; the nearest end counts. A call without a timeout keeps `Backend.TALK_TIMEOUT_MS`.
`LAST_ASK_MS` is the floor: a waiting call looks once more when its budget ends and pulls the
request log after it, which a working window answers in milliseconds. A cut-off request may still
be carried out, so `guiChangeUnknown` says so for an act, a navigation, an open and a close.

## Closing stdin ends the server at once, a call in flight included (`stdinrelay.zig`, `Watchdog.hangup`, fact `stdin_eof_ends_session`)

The serve loop never reads fd 0 itself: a relay thread copies stdin into a pipe the loop polls,
and reports EOF the moment it reads it, ahead of any bytes still queued. `Watchdog.hangup` then
sets `caller_gone` and aborts the in-flight call's connections exactly as the hard timeout does;
a call started after it is aborted at `begin`, `RealBackend.talkFor` refuses GUI round trips,
and `webTool`'s blocking loop abandons its Pending. Lines received before the EOF are still
dispatched, so a piped batch of quick requests (`initialize`, `tools/list`) is still answered;
anything that would WAIT is not. Before this a client that died during a 60s `web_wait` (or a
step blocked in a first snapshot peek) left the server and its browser view alive until the call
answered by itself. Do not read stdin anywhere else in the server. `web_eval`'s `timeout_ms` is
the whole call's deadline (fact `web_eval_timeout_exact`): the page-side await timer runs a
fifth inside it (at most 500ms, `evalPageTimeout`) so its report lands first, and that report is
code `timeout`, not `failed`.

## Request-log facts consumers build on

Log urls are whole up to `web_proto.LOG_URL_MAX` (8192, the gate's own read bound; capability
`net-log-long-urls`, fact `web_log_url_max`) and a longer one is flagged `url_truncated` through
`NetDetail.URL_TRUNCATED`, never cut silently; the snapshot that copies a ring out is ~1 MiB and
lives on the heap. `web_network` asks the helper for the WHOLE ring above the cursor and pages
it itself (`pageLog`): `next_seq` is the newest seq the reply covered, so `since=next_seq` lists
exactly what came after (the helper's wire `next_seq` stays one past its newest; only the tool
surface changed, fact `web_network_cursor_exact`). `web_navigate` settles with `navSettled` (the
view's `load_seq` moved past its value before the call), the same rule as `web_open`; "was
loading, now is not" missed loads that finished between polls. An idle view proves nothing by
itself: until 2026-12-22 one that showed nothing of the navigation when the budget ended, or at the
first look after a reload or a step back, was reported as `settled: true` with the url from before.
`NavigateRun.seen` is what it takes: a sign in the view, or nothing to show for it (`asks`). A
view that was still loading at the call gives no such sign, because that load can end after the
navigation was sent, and the engine then reports no second loading state for the document it is
still waiting for (measured, stage wn). There, and when the budget ends without a sign, `landed`
asks the request log, which names every document asked for since the call. `settleAndDelta` asks it
the same (`documentPending`) for an act on a page that was still loading. A `wait` is held back
until the page asked for is there (`PageWait`), on `web_open` too, whose blank first document is
idle by any measure. A selector wait decides validity
from the page's own `SyntaxError` (`SELECTOR_PROBE`), never from an eval the helper refused
while navigating.

## An action's follow-up is bounded, and never a page dump

Every reply after an input (`web_act`, `web_key`: `settleAndDelta` -> `renderAfter`) carries the
tree change in `delta`, and that reply arrives after EVERY step of a walk, so its size is the
walk's cost: one field session of 1,091 acts paid 20-25 KB per scoped act because a scope the
act removed (the alertdialog the click closed, a region the server live-replaced) fell back to
the whole document, and every scoped act was a full subtree, never a diff. Now: `scope` is a
coalesced delta of the subtree (`semantic.View.consumeScopedDelta`, see `src/web/CLAUDE.md`); a
lost scope is re-resolved (`scope_state` replaced/ancestor/gone + `scope_resolved`, parsed from
the helper's scope line by `semantic.parseScopeLine`, and only reported `live` when the header
names the scope, so an older helper's silent widening never reads as live); changed live regions
(status/alert/log, the toast that IS the act's answer) lead every delta as `live:` lines;
`snapshot:"none"|"delta"|"full"` and `max_chars` (default `ACT_DELTA_CHARS` 8000, at most
`TREE_INLINE_CHARS`) shape it, validated BEFORE the act (`followUpArgs`), and the shared schema
fragments are `ACT_FOLLOW_ARGS`/`ACT_FOLLOW_FACTS` (web_key's schema had lacked `scope` and the
truncation facts it emitted). An explicit `web_snapshot scope:` stays the full subtree (it sends
mode `full` unless the caller passes one) and a vanished scope there is `not_found` naming its
surviving ancestor. A truncation note says the cut part counts as SEEN (the base advanced past
it) and names the reads that restate it. The scope line and the `live:` lines ride inside
`delta`, so both lanes carry them, and a scope that is not live gets a text line of its own.
(Claude Code shows a model only `structuredContent` when a result has one: that is why the facts
lane is opt-in, and why a fact an agent needs must also be in the text.)

## A headless `web_screenshot` is a frame drawn after the call began (`webdrive.Engine.screenshotPng`, fact `web_screenshot_repaint`, result fact `repainted`)

With the helper's `frame-repaint` the engine sends `frame_repaint` and returns the buffer when
ITS token is answered `painted` (see `docs/internals/web.md`): about 30 ms on a still page instead
of the old 500 ms grace, and every DOM change finished before the call is in the pixels. Any
other answer, or an older helper, takes the old grace and says so (`repainted:false`, and a text
note, because a frame that may predate the call must never read as fresh). `frameAfter` (the
long-poll frame source) and the GUI path (`paneScreenshotPng`, the widget's texture at once, no
wait) are untouched: neither waited out a grace.

## Web downloads and result size: the two ways bytes leave a page

**MCP web downloads and result size — the two ways bytes leave a page.**
A signed-in browser could SEE a file and there was no working way to get
it onto disk: three routes were tried in the field and all three failed,
and the fallback (relaying data out through `web_eval`) hit a silent cap
of its own. Both halves are fixed and both are rig-proven.

## `web_download` and the other result-size rules

- **`web_download` (`downloadTool` in mcp_web.zig)** fetches a url
  INSIDE a view's browser — its cookies, its session, its route — and
  the helper writes the file. `url`+`path` for one, `urls`+`dir` for up
  to `MAX_DOWNLOAD_BATCH` (64) run ONE AT A TIME, because the engine
  offers downloads in its own order and FIFO is the only join CEF leaves
  between `start_download` and the item it produces. The reply carries
  `path`/`bytes`/`sha256` per file and NOTHING of the content, which is
  what makes a 348-file job cost no context. A `dir` name comes from the
  url's last segment, percent-decoded (`nameFromUrl`), and is made
  unique against the batch AND the files already in `dir` (`batchPath`,
  ` (n)` before the extension, the GUI's `uniquePath` shape) — two urls
  ending in `report.pdf` used to write one file and report two, and a
  second call into the same `dir` overwrote the first's. Only an
  explicit `path` overwrites.
  With no url it LISTS the view's downloads — the page-initiated ones
  included.
- **A download the PAGE starts is answered too, in both backends.** The
  helper HOLDS every download's target decision until a client answers
  it; `webdrive.zig` ignored those frames entirely, so the engine held
  the decision forever, `a.click()` reported success, a Chromium temp
  file appeared and was reaped, and no error existed anywhere. Headless
  now answers into the user's XDG download directory
  (`fsserve.downloadDir`, the ONE home for that answer — the GUI's
  auto-accept had hard-coded `$HOME/Downloads` and wrote into a
  directory the user did not have). Belt and braces helper-side: an
  offer nobody answers within `download_hold_ms` (5 min, long enough
  for a human save dialog) is cancelled rather than held for the life
  of the process.
- **Wire (0x78 block):** `download_start` (0x7C, capability
  `download-start`) asks the engine to download a url; the resulting
  `ev_download_offer` echoes the client's `req` in an OPTIONAL TRAILING
  field, and so does `ev_download_progress`, which ALSO carries the one
  shape a start can fail in before any download exists (`id = 0`,
  `failed = 1`, `req` naming the request). That failure frame exists
  because a caller waiting on a file must never be waiting on silence.
  The GUI side is `web-download` / `web-downloads` /
  `web-download-cancel` on the control socket, and an asked-for
  download skips the save dialog (the caller named the path) while
  still appearing on the pane's download strip, so the user sees and
  can cancel what an assistant is fetching.
- **`web_eval`'s result size is now honest end to end.** The page-side
  serializer cut every string at 4000 characters SILENTLY: a 40511-char
  string came back as 4046 bytes of valid JSON, so `total_chars`
  reported the cut length, `strict:true` never fired, and
  `web_expand id=0` paged the capture — the remaining 36KB was
  unreachable by any route. `SemEval.max_str` (optional trailing field)
  now carries the caller's budget, a cut is MARKED
  (`{__kind:"string", text, total_chars, truncated}`), and the MCP layer
  asks for `EVAL_PAGE_CHARS` (256000) so what does not fit inline really
  is behind `web_expand`. Markers can sit at ANY depth of the value, so
  every reply counts them (`cuts`, `web/evalcuts.zig`; `cut_strings` is
  its older part) — a cut field inside an object is otherwise a
  placeholder the caller reads as the field's data. `out_file` and
  `strict` ask for the whole value (`Op.whole`, `eval_flag_whole`), a
  window's within half of `ctlclient.MAX_REPLY`. `out_file:"/abs/path"`
  writes the whole result to disk (a string value as ITSELF, anything
  else as JSON) and answers with `path`/`bytes`/`sha256`/`format` — the generic escape for every
  bulk-data case. A result too large to FRAME is answered as an error
  naming its size, never dropped (`post` swallows the encode error, and
  a dropped reply costs the caller its whole deadline).
- **`body` is wrapped in an ASYNC IIFE and its promise is always
  awaited.** The tool advertises `await`, so top-level `await` in a body
  has to work; wrapped in a plain function it failed with "await is only
  valid in async functions" and cost every caller a wasted call.
- **`capabilities` reports arm-time state AS arm-time state.** The
  headless engine spawns at the first web call, so before that
  `web_backend` is `not_yet_determined` and `web_watch` is `null`, with
  `web_engine_started:false` beside them. Reporting the intent as fact
  once sent a session down an entire panel-mirroring workaround built on
  a `web_watch:false` that flipped to true the moment a view opened. Its
  text lane also carries a short capability INDEX (move bytes / read a
  page / run something / files here / files over SSH), because a
  ~100-tool surface invites "there must be a tool for this" searching
  over "what is the simplest path".

## MCP web routes and watch-along

A tab's network route (`src/web/route.zig`, grammar `webroute.GRAMMAR`: `direct | tor |
via:<host> | on:<host> | proxy:socks5h://<host>:<port> | proxy:http://<host>:<port>`, one home
shared by config `web_route`, the CLI and MCP, and the ONE spelling every refusal quotes) is a
whole helper instance; `web_open route:` is validated with `Spec.validText` BEFORE any I/O (a
bad `proxy:` url is refused with `Spec.proxyRefusal`'s reason), the GUI backend passes it
through `web-open`'s `route` field, and the headless backend keeps one `webdrive.Engine` per
route slug (direct, tor, `via:`, whose proxy is a loopback SOCKS5 bridge to its mux host,
`socksbridge.routeProxy`, and `proxy:<url>`, keyed by the url; `on:` is refused naming
`web_backend`, never faked). An untrusted open may take direct, tor or `proxy:`
(`Kind.untrustedServable`, refused otherwise before any engine exists) and gets that route's own
restricted engine; `capabilities.web_route_proxy` (available, grammar, schemes from
`ProxyScheme`, untrusted) and `web_untrusted_routes` (route words, schema enum derived from
`Kind.word`) are the preflight, and `web_policy.enforced.http_broker` reads `route-proxy-only`
for a routed untrusted view. `web_route_exit` (`src/ipc/routeexit.zig`, fact `web_route_exit`)
hands a client OUTSIDE the browser a route's proxy without starting one: `via:` gets its own
per-host `socksbridge.Egress` kept for the server's life (max 16, a stopped one replaced on the
next ask via `Egress.isServing`), tor/`proxy:` their named proxy in `socks5h://` spelling,
direct null, `on:` refused. Hand out `Egress.port()` (bound at create), never `bridge.port`,
which the worker zeroes when it stops. Size a route-text buffer with `webroute.MAX_TEXT` (a
proxy url is far longer than a host): a format that does not fit must never read as "direct", so
`Engine.routeText` falls back to the kind's word with per-engine socket/presence/lock/cache
paths where the direct route keeps its historical paths byte-for-byte. `route` is a fact on
EVERY web result (`head()`) and per tab in `web_tabs`; `capabilities.web_routes` is the enum
(`none|gui|headless`) drift-tested against `mcp_web.RouteSupport`. Watch-along: in session mode
`webdrive` sets `SKETERM_WEB_PRESENTER=1` and the helper presents each view as a Wayland
toplevel on the app session (`src/web/presenter.zig`), reported as hello_ack capability
`presenter`; `capabilities` carries `web_watch` (bool), `mux_socket` (the instance's private
daemon) and `web_session`, and the text lane says where the user can watch. **The GUI's Watch /
Take control on a web session does NOT attach that app session**: it joins the assistant's
helper as a second client and shows the pages as ordinary browser pages (helper capability
`observe`, `src/ui/webwatch.zig`; `capabilities` reports it as `web_observe` plus `web_socket`,
the helper socket a GUI joins). The helper socket is resolved from the instance layout by
`src/web/webpresence.zig` (the `web*.json` presence file naming the session, else `web.sock`),
locally by the GUI and on a remote host by that host's daemon (`web_helper_connect`, the
connect-to-existing sibling of `web_helper_open`). The app session keeps its other jobs (audio,
lifetime, mux viewers); see `src/web/CLAUDE.md`. The GUI discovers assistants through
`src/ipc/mcp_registry.zig` alone (`mcp-servers/<pid>.json` + flock liveness;
`src/ui/assistants.zig` is its only GUI consumer, and Computers and Sessions shows that roster) --
never by scanning `mcp-*` dirs or `web.json`, and never through `--shared`. The record also
publishes the server's sub-agents and where each runs (`mcp_agent_index.publishAgents`, called
at every entry-list mutation), and every daemon reports its host's records in its list reply
(`assistants`), which is how a viewer on another host finds them; routes to watch them come from
`sshroute.watchSpec` (see `docs/internals/mux.md`). **Remote assistants in the GUI**
(`assistants.zig` again, the one discovery home): the roster reads the `assistants` report of
every REMOTE per-user daemon a pane or app session talks to (`reportsRemote`: never
null/`sock:`, the local registry covers this machine; never a route ending in `#instance`), over
that host's pooled idle connection (`editorio.pool`) every 6 s, and the Overview hands in the
list replies it already fetched (`applyHostReport`, only from a connection advertising the
capability). A remote server is keyed by its derived instance route (`route:A#key`), so two
specs reaching one machine list it once; its own daemon is listed through that route ONLY while
the popover is open (the Overview polls it itself while open), otherwise its rows are its
reported agents, a `host:B` agent's attaching at `route:A/B`. Watch/Take control on them is the
same `AttachJob` as local, and a refused route reaches the user as a toast naming the hop
(`AttachJob` copies `client.routeFailure()` on the dialing thread). A terminal Watch is an input
gate on both sides: the GUI attaches it `view_only`, withholds keys, pastes, mouse reports and
resizes itself, and keeps its grid at the session's size; the daemon drops them too (see
`docs/internals/mux.md`, controller lease). The pane's lease chip says "View only" with Take
control, or "not enforced by this daemon" when the session's daemon never echoed `view_only`.
Route-attached connections never attempt the background UDP upgrade
(`client.udpUpgradeEligible`), so they print no "UDP unavailable" notice.

## MCP web profiles (headless identities)

`web_open profile:"work"` opens a view in a NAMED persistent browsing identity with its own
cookie jar and cache; `ephemeral:true` opens a throwaway one; `web_profiles` lists them,
`web_profile_reset` erases one, `web_close` closes a view (GUI-attached it closes ONE PAGE of
the pane through the `web-close` control verb — the pane's active page, the one a pane handle
means — and the pane only with its last page; an older GUI without the verb gets the old
whole-pane `close-pane`). The mechanism is `src/ipc/webprofiles.zig` + `webdrive.openViewIn`,
and four facts shape all of it. **(1) The ids are the storage.** The helper derives a persistent
context's jar from `{profile_dir}/{sanitized_name}-{id}` (an IMMEDIATE child of the root,
`profile-<name>-<id>`) where `id` is the CLIENT-allocated `context_create.id`, so re-minting ids
across MCP restarts would silently hand a profile an EMPTY jar — `profiles.json` persists the
name→id table exactly as the GUI does for its containers (`src/mux/webstore.zig`). **(2) The
store root IS the helper's `--cache-dir`,** because CEF requires a context `cache_path` to be a
child of `root_cache_path`; it therefore moved off the volatile instance dir to
`$XDG_STATE_HOME/sketerm/web-profiles/<instance-key>/` (NOT the GUI's own web cache — two CEF
processes must never share a `root_cache_path`). One process owns that root, so `Store.open`
takes an flock on `<root>/lock` and REFUSES rather than sharing; a refusal names the owning pid
and suggests `--name`, the engine keeps its old volatile cache dir, and every profile request
answers with that sentence. **(3) Fail closed, in three places:** both `contexts` AND
`contexts-fail-closed` must be advertised (with only the first, an old helper resolves an
unknown context through the SHARED jar and never says so), the store must be open, and no
`ev_view_create_failed` may arrive for the new view — that event is the ONLY creation-failure
signal, since `context_create` has no ack, and frame ORDER on the one stream is what guarantees
the helper sees the create before the view naming it. A refusal opens nothing and loads no page,
ever; there is deliberately no shared-jar fallback, and `capabilities` reports
`web_profiles`/`web_profile_store` so a refusal is explicable from inside the session. **(4)
Reset RETIRES the id:** the entry is dropped and the jar removed, so the next use mints a fresh
id and therefore a fresh directory — a half-failed removal can never resurface as that profile's
cookies. Orphan jars (a SIGKILL between the save and the removal) are swept at the next open,
and a corrupt `profiles.json` is rebuilt from the `profile-*` jar directories rather than
starting empty, which would mint id 1 straight onto an existing jar. **(5) Teardown is GRACEFUL
or nothing persists:** `Engine.deinit` closes the helper's socket and waits (4s) for it to exit
on its OWN, because that exit path — close every browser, `cef_shutdown` — is the only thing
that flushes a profile's cookie store to disk. The old immediate SIGTERM cost every profile the
session just written into it: the jar was durable and always came back empty. Signalling stays
as the escalation, not the first move. Two helper bugs had to be fixed for any of this to work
at all (both in `docs/internals/web.md`, both silently broke the GUI's containers too): a context's
jar must be an IMMEDIATE child of `root_cache_path`, and `create_browser_sync` CONSUMES the
request-context reference. Context 0 is untouched by the profile machinery, but it is NOT
in-memory: with the store as the helper's `root_cache_path`, the default identity's jar is
`<root>/Default` and its cookies and localStorage survive a graceful helper restart (measured by
smoke-mcp's `webPersistStage`; CEF's header calls an empty `cache_path` "incognito", which is
not what happens). Only `ephemeral:true` is a throwaway, and Chromium never persists SESSION
cookies, which the `web_open` description states. **Every tab-scoped reply says so
(`persistence`, `src/ipc/webpersist.zig`):** `mcp_web.tabEcho` writes it from
`View.persistence`, which feeds `webpersist.derive` the view's identity and
`webdrive.Engine.dataRoot` (the `--cache-dir` choice `ensure` made: the store root, the instance
dir's `web-cache` when the store was refused, the private untrusted root, or unknown for an
adopted engine without a broker store); `web_tabs`, `web_fetch` (its tabs use context 0),
`web_profiles` and `web_profile_save` use the same function, `webpersist.Identity`/`Flush` are
the one vocabulary (schema enums derived, `profile_kind` is the headless members), and a file a
call wrote carries `outlives_instance` from `webpersist.outlivesInstance` through
`mcp_web.fileFacts`/`outlives`. **Privacy:** the store root and every jar are 0700, but a
profile store is NOT a secret store — Chromium's Linux cookie encryption falls back to a FIXED
key when no keyring is available, which is exactly the headless case. Treat a profile's contents
as readable by anyone who can read the directory. Profiles are refused with a GUI attached
(`invalid_args`): the GUI's containers are user-visible, coloured, named identities the person
owns, and minting one from an MCP call would surprise them.

## MCP enforced network policy (headless only)

`web_open`'s `policy` object installs an ENFORCED per-view network policy — host allow-lists
(`hostWithin` semantics), scheme/resource-type masks, literal private-address refusal, and
latching request/byte/navigation/deadline budgets — decided inside the browser engine before a
request leaves the process (`src/web/netpolicy.zig` + the gate in cefhost; the wire is the 0x86
block behind capability `net-policy`). The client contract: FAIL CLOSED (a policied open on a
helper without the capability, or past `MAX_POLICY_VIEWS`, refuses with nothing minted — there
is no unpoliced fallback); the install frame travels STRICTLY before the `view_create*` naming
the view, so the policy governs the view's very first request; budgets LATCH — once one trips,
`web_navigate`/`web_act`/`web_eval`/`web_wait for:"load"` answer `.refused` with the numbers in
the sentence, while every read tool keeps answering and carries `policy_exhausted` +
`policy_exhausted_reason` as facts (a caller can never be handed a truncated page silently;
`web_policy` is the machine-readable accounting). A live policy can only TIGHTEN
(`web_policy_set`: host lists shrink, budgets lower, blocked types grow, `allow_private` only
turns off) — a pure loosening is `.refused` naming every ignored field, so "ignored" can never
read as "applied". The update is a PATCH (`webdrive.NetPolicyPatch`, presence-carrying on EVERY
field, host lists and block_types included — a comptime check pins the patch to `NetPolicy`'s
exact field set, optional-wrapped, null-defaulted, and `effective()` is generic over the fields,
so a policy field without a patch counterpart or a patch field written "empty = absent" style is
a compile error): a field the call omits is left exactly as it was, never reset to its open-time
default — `parsePolicy` produces the patch, `effective()` fills defaults for `web_open`/profile
registration only, and `tightenViewPolicy` reads presence. A PRESENT empty `allow_hosts`
therefore means what it says: at open it still defaults to the url's host, at tighten it narrows
the view to no hosts. A `NetPolicy{}` passed as an update once silently narrowed schemes to
http+https and turned `allow_private` off; do not route an update through the full value again.
`web_policy_set profile:"name"` registers a SESSION-DEFAULT a later `web_open profile:"name"`
applies; it is in-memory BY DESIGN (`durable:false`) — persisting it in `profiles.json` would
let the store's corrupt-rebuild path silently loosen a profile. `block_ads` is sugar over the
existing per-view `intercept_set` shield switch. Documented limitations (measured, in
`docs/internals/web.md`): slot-less traffic (service workers, the favicon fetcher's browserless
probe) and WebSockets are unpoliced, private-address refusal is literal-only, and `max_bytes`
stops the NEXT request after the crossing response completes.

`public_subresources` (files from any public host) selects a helper of its own by
`Engine.Mode.of(policy, route)`, keyed beside the route's slug: `public_only` on `direct` and
`via:`, where sketerm resolves the names and can check every address, `ordinary` on `tor` and
`proxy:`, where nobody here can and `web_policy`'s `address_check` says `checked:false`. An
ordinary view never opens in a public-only engine nor the other way round
(`error.PublicModeConflict`). On `via:` the open WAITS for the bridge to reach the far daemon
(`Egress.awaitReached`): a daemon without `stream_open_public` would ignore the field and
connect anywhere, so the open is refused before a helper starts, and the bridge refuses each
CONNECT again on its own. Such a `via:` helper is never shared between servers: its files carry
this process's pid (`Engine.routePathZ`), because it dials this process's bridge and would go on
dialing that port after another program had taken it.

`web_open languages` and `timezone` also select a helper of their own, by value
(`pagelocale.Locale`, `Engine.locale`), beside route and mode, with which they combine freely.
`Engine.dedicated` covers these and the policy modes: such an engine never serves an ordinary open,
never answers for "the" browser of this server, and never takes the broker lane. It has no profile
store, so only `ephemeral:true` opens in it. Its files carry this process's pid and a serial
(`Engine.private`): two servers never share one, and they go with it. It ends when its last view
closes and no download runs (`Engine.stopUnusedLocale`, from `closeView`, a failed open and
`idleSweep`), because clients can ask for any number of combinations; at most
`MAX_LOCALE_BROWSERS` run at once. The `Engine` struct stays, since suspended calls hold pointers to
it, and the next combination on that route takes it over (`Engine.retune`).

## MCP response-body capture (headless only)

`web_open`'s `capture` object (`parseCapture` in mcp_web.zig: fail closed on every unknown name,
a pattern compiled exactly as the engine will, caps refused never clamped) installs a per-view
capture STRICTLY before the `view_create*` naming the view, like a policy; a helper without the
`capture` capability, or a GUI, refuses the open with nothing minted, and a helper `refused`
answer closes the view (`View.cap_install_failed`). `web_capture` pages finished exchanges by a
FINISH-order cursor (`since`/`next_since`/`head_cursor`; each exchange carries its `web_network`
`seq`), reads one body (`seq`, `part`, inline with `max_bytes` or whole to `out_file`) or writes
every listed body to `out_dir`; text is UTF-8 (single-byte charsets transcoded), binary is
base64 inline and raw on disk. `web_capture_set` only NARROWS (`clear` up to a cursor,
`disable`); any other action is `invalid_args`. `web_wait for:"response"` waits from `since`
(default: head at call start, so read `head_cursor` BEFORE an action to avoid the race) or
`after_seq`. Nothing is cut silently: capture truncation, drops and inline prefixes are all
facts. The schemas share one exchange shape (`EXCHANGE_ITEM_Z`). smoke-mcp stage wc is the
end-to-end proof; see `docs/internals/web.md` for the engine facts.

## MCP isolation (default)

`sketerm mcp` runs its app tools against a PRIVATE daemon instance
(`$XDG_RUNTIME_DIR/sketerm/mcp-tmp-<pid>/mux.sock`, torn down on exit incl. SIGTERM; orphans
from a SIGKILL are swept by each later server at its start and at its end, which never waits
for one: a folder that could not be removed once held up `initialize` for 2 s at every start).
`--durable` / `--name <n>` = named persistent
instance (`mcp-<n>/`; bare `--durable` IS `--name default`, resolved in `Opts.parse` — a
nameless durable instance would live in the pid-based `mcp-tmp-<pid>` dir, which no later run
can name and which the startup orphan sweep reaps, i.e. the opposite of durable) — the daemon
and its apps survive MCP restarts, and a reconnecting `sketerm mcp --name <n>` auto-reattaches
to the still-running app sessions (`App.attachExisting` + `listAppSessions` in appdrive.zig;
`App.detach` frees client state without killing the session). `--shared` opts into the user's
real per-user daemon + running GUI (the only mode where terminal tools auto-discover the GUI
socket; isolated mode requires an explicit `--socket`). **The `web_gui` grant
(`src/ipc/mcp_webgui.zig`) is the web-only exception**: `web_gui = true` in config.conf's
`[mcp]` / `[mcp.<name>]` < `SKETERM_MCP_WEB_GUI` < `--web-gui` lets the `web_*` tools alone use
the user's own browser, on their OWN socket state (never `guiSocketAttached()`, which would hand
every tool the GUI): discovered lazily at the first web call (`client.discoverGuiSocket(.any)`),
else `sketerm web` spawned detached (`SKETERM_GUI_BIN` overrides the executable; stdio on
/dev/null, `SKETERM_MUX_IDLE_EXIT` unset so the user's real daemon never inherits the
private-instance retirement), re-found when the GUI goes away, and FAIL CLOSED (`unavailable`,
never the headless jar). `mcp_web.guiDrivesWeb()` is the one "GUI-backed?" predicate for the web
tools; `capabilities` reports `web_gui`/`web_gui_source`/`web_gui_transport` (enums
drift-tested); smoke-mcp's `webGuiGrantStage` proves every source, the spawn path and the
refusal with a fake `sketerm web` (the smoke binary under `SKETERM_SMOKE_FAKE_GUI`). Plumbing:
`Conn.connectLocalAutostartAt(alloc, sock)` spawns `sketerm-mux --broker --socket <path>`; the
daemon derives all aux paths (Wayland hub, a11y dirs) from the socket's directory, so an
instance is fully contained in its dir. **Every isolated instance's daemon retires itself**
(`--idle-exit 120`, appended by muxclient whenever `SKETERM_MUX_IDLE_EXIT` is set in the
autostarting process, which `sketerm mcp` does for its private instances and never for
`--shared`): once it has held no session (broker: no worker) and no client for that long, it
exits. Nothing is lost -- a durable instance's apps ARE sessions and keep it alive, web profiles
live under `$XDG_STATE_HOME`, and the next tool call autostarts a fresh broker -- but without it
every `--name` ever used left an idle `sketerm-mux --broker` behind until reboot (one consumer
minted a named instance per data source and accumulated one broker each). **One named instance =
one `sketerm mcp` process at a time for the web tools:** the profile store is flock'd per
instance key and `startHelper` unlinks `<dir>/web.sock`, so a second concurrent process on the
same name gets every profile request refused and clobbers the first's helper socket; the daemon
itself is multi-client, so app tools do share. Route concurrent work through ONE server process
(many views, `profile:` per identity) or serialize.

## MCP sub-agents (`agent_*`, `src/ipc/mcp_agent.zig` and its `mcp_agent_*.zig` siblings)

Claude Code / opencode run as sub-agents through `src/agent/` (adapters, engines, the event
queue); docs/mcp.md "Sub-agents" is the reference. Files: `mcp_agent.zig` keeps the shared state
(`state`, `Entry`), the dispatch (`agentTool`) and the public entry points (re-exported, so
callers keep `mcp_agent.*`); `_loop` the server loop (`pollFds`/`dueInMs`/`service`), `pump` and
the waits, reconnection, retry and `sweep`; `_open` agent_adapters, agent_open and the spawn
path; `_act` prompts, `submitPrompt`, recipes, relaunch and the template tools; `_talk` the
tools on a running agent; `_results` result writing (`finish`, `writeSelection`); `_waiter` push
and the waiter socket; `_index` the per-user index, ownership and reattach; `_hosts` host stats,
caps and facts; `_testkit` the test rigs the others share. Invariants: **the loop is a poll, not
a getline** (`mcp.run` -> `waitInput`: stdin + `mcp_agent.pollFds`, timeout from
`mcp_agent.dueInMs`), so agents are observed between requests, and every agent wait pumps ALL
agents and the waiter socket; never reintroduce a blocking read of stdin. **Turn detection stays
content-based** — a backlog observed late (another tool blocked the loop) must read the same;
`observeScreen` is the one feed path and its late-backlog test is the proof. A snapshot swap is
a wipe (`Term.snapshots` counter -> `noteResync`). **Delivery is ONE state per agent, for events
and for records.** Events: `Event.delivered` on the agent's one queue, shared by every agent_*
result, `agent_wait` and every waiter (`events.Cursor.take` marks what it returns; a cursor only
remembers which opt-in events IT examined, so a message one consumer did not want is left for
one that did; `Cursor.replayFrom` is the explicit `--since`): a waiter's line lands in the same
assistant's context, so nothing it printed is handed out again and two waiters on one agent wake
once between them. A tool call on an agent HOLDS that agent's waiters while it runs
(`hold`/`isHeld`, reset per call in `agentTool`), or the waiter, serviced inside the call's own
wait, would win every done and the call would time out. Records: `select.Handed` per entry; the
default `agent_read` and every done result (`finish`) return only selected records not handed
out before and mark what they return (one `jobs[].earlier` pointer instead of a repeat); `since`
and `detail:"all"` re-read; the waiter marks only what it prints in full (below). **Push routes
are consumers of that same state, never a second one** (`src/ipc/agentpush.zig`: the route, the
channel detection and the ONE content composer, `compose`): a Claude Code channel
(`notifications/claude/channel`, capability `claude/channel` declared whenever the agent or peer
tools are offered; `mcp_agent_waiter.servicePush` per entry through `Entry.push_cursor`,
skipping held agents) and an `agent-wait --server` follower (every agent, later ones included;
the opencode plugin `data/opencode/sketerm-agents.js` runs one found by `--parent`, the
registry's `ppid` + `agent_socket`). Both wake for the filter of the agent's last
`watch_command` (`rememberFilter`) and carry what the line cuts short (a done's answer or a
message under `ANSWER_MAX_CHARS`, marking THAT record handed; a prompt's options; an error's
whole text), and the plain waiter prints exactly that text too, never a second composer: its CLI
sends `Subscribe.content` and `serviceSub` composes for it as for `--server` (a CLI that
predates `content` gets the bare line and nothing is marked, so no record is handed out unseen).
A peer message (`mcp_peer.zig`) rides the same two routes through `mcp_agent_waiter.pushLoose`
with text from `agentpush.composePeer`; its ONE delivery state is `mcp_peer.Mailbox` (pending
until a route or `peer_read` hands it, acked to the broker only then, a redelivered handed id
acked again and never shown; a `peer_recall` takes a pending item out for good or says when it was
handed, `Mailbox.recall`: `docs/internals/mux.md`, "Peers"). Claude Code tells a server nothing
about channels and drops an unregistered notification, while a push marks events delivered, so the
channel route is armed only for client `claude-code` with an ancestor argv naming
`server:<--channel-name>` (default `sketerm`) after a channel option, and goes live at the first
`tools/call` (the listener registers after the handshake); never arm it on a guess. Not persisted
(record ids restart on a durable reattach). **`done` means settled**: idle, no subagents, no
background tasks (`screen.background`, the mode line whose numbers are summed: shells and monitors;
`screen.background_agent`, one row per background subagent; never the footer, which keeps saying
what ran -> `waiting_background`, `State.takesPrompt` keeps it promptable; the segment final is
flagged at the idle via `select.markFinal` and the done waits; at
`select.BACKGROUND_DONE_CAP_MS` a QUIET done fires once with `background_tasks`:
`events.Quiet.background`, opted into exactly like a retrying error through the one
`Filter.wantsQuiet` (filter `background`, waiter `--background`), it settles nothing, and the
engine takes its answer from `select.Waker.peek`, never `segmentEnd`, so the done that settles
the turn still wakes as the job's first); a compaction summary is never a record or event
(opencode: `summary: true` messages dropped, a `compaction` request message opens no job); an
`error` whose class is not `ErrorClass.wakesByDefault` (retrying) wakes only an opted-in filter.
`agentwait.zig` is the one home of the waiter wire (`agents` beside `agent` for `--any`, `all`
for `--all`, `retrying`), the CLI grammar AND the exact `watch_command` (`sketerm mcp
agent-wait`; `sketerm-mcp` skips a leading `mcp`, so the same command works with either binary).
Secrets (opencode's password) ride `SpawnOpts.env` locally and are TYPED remotely
(`launch.remoteScript` reads them off the session's own terminal with echo off after
`launch.SECRET_PROMPT`; `typeSecret` answers it), never argv, never the ssh command line
(`termdrive.sshScriptCommand`'s base64 is on argv); `unset_env` is applied in the child by
`launch.withUnsetEnv` (a POSIX sh wrapper), because the child inherits the DAEMON's environment.
**A wrapper is `binary` + `args` + `env`**: `launch.checkExtra` is the ONE rule for both
(refuse, never sanitize; every path, a reattached descriptor included, goes through it) and
`launch.startArgv` the ONE argv (`args` right after the binary on every start of it: claude's
process and its relaunches, opencode's `serve` and its attached TUI); `env` values ride the
spawn request locally and on a remote daemon, the plain-ssh start script otherwise
(`remoteScript .env`, so NOT for secrets), and `withUnsetEnv` spares their names, which is how
they read as applied after `unset_env`. They live on `Entry.extra` and in the descriptor so a
relaunch after a reattach still uses them (`restartOf`). Agent ids are machine-unique
(`<app>-xxxx`, `agentindex.mint`) and sessions are `agent-<id>` (+`-server`; the `-forward` is
this server's own, on its private daemon) on the PER-USER daemon of their host, spawned with
`ttl_secs` = `mcp_agent_idle_ttl_hours`, so **agents outlive their MCP server**: `shutdown` only
detaches. Every agent has a descriptor in the per-user index (`src/ipc/agentindex.zig`,
`$XDG_STATE_HOME/sketerm/agents/`: live agents, plus ended ones `canRelaunch` accepts, stamped
`gone_ms` and swept by `sweepIndex` after the idle TTL; `retireDescriptor` is the ONE
keep-or-remove rule for a gone descriptor, used by the attach, the startup sweep and the durable
reattach, and `service` stamps an attached agent whose app exited the same way) and
`agent_attach {agent}` resumes it from any server (`reattached` / `gone` with the daemon's
tombstone reason and `relaunchable` / `unreachable`); `relaunch: true` on a gone one goes
through `relaunchFrom` -> `startAgent`, the SAME start agent_open runs (`OpenOpts.keep_id` keeps
the id, the descriptor's launch values, wrapper and conversation, claim moved in), never a
second spawn path. Ownership is a held flock on `<id>.lock`, never a pid; `takeover` replaces
the lock FILE and the loser notices in `sweep`, which runs between requests only (it frees
entries; `service` runs inside tool calls that hold entry pointers). No auto-reattach for
isolated servers; a durable instance reattaches what it opened (and migrates its legacy
`<instance>/agents/` descriptors). A lost remote link is retried by a detached thread
(`ReconnectJob`, freed only by the loop once done) with 2-60 s backoff, never inline, but only
while the host does not answer: a retry the daemon REFUSES (the attach `.err`: no such session
for that lifetime, closed/expired, or a fresh daemon after a reboot) is `gone`, never
`disconnected` forever: `askWhyGone` (the one tombstone rule, shared with agent_attach) gives
the reason, `goneOnReconnect` marks the Term gone (`Term.markGone`, so nothing retries) and
pushes ONE `exited` with the reason through `Agent.noteGone` (API sources: only the server's
term ends the agent), and results/agent_list carry `gone_reason` + `relaunchable`
(`relaunchableOf`, i.e. `ended_ms`, exactly agent_attach's answer); `auto` never falls back to
plain `ssh -tt` for agents (the portable mux is deployed by `deploy.zig` through `connectSsh`).
Every schema enum is derived from `src/agent/vocab.zig` (`enumItems` in mcp_tools.zig); the
`transport` argument/fact of term_open and agent_* is `src/ipc/transport.zig`. **A recipe never
claims success it did not see**: `command` steps (the adapter's own `/model`) are hidden turns
whose picker the recipe adopts (`Engine.beginCommand`/`endCommand`, which announces a picker
left open), `confirm` waits for the app's confirmation below the command, `wait: answered` for
an answered prompt to go. **Claude Code's effort is a relaunch** (`relaunch` step:
`launch.exit`, then the same session name with `resume_args` and every launch value; its
`/effort` writes `~/.claude/settings.json` even under `--effort`), so every claude agent gets
its own `--session-id` and never `--continue`s the calling assistant's conversation; a relaunch
sets `Entry.relaunching` so the old terminal's exit is never the agent's. **SSH (`host`)**: one
probe (`launch.probeScript` over `remoteShArgv`) resolves the binary on the host from the
candidates, by default in the remote LOGIN shell's environment (`$SHELL -l -c` re-entering sh
through `$SKETERM_LOGIN_SCRIPT`, bounded by `LOGIN_PROBE_SECS`, whole-line markers only, plain
fallback reported as `login_shell:false`), with `path_prepend` and the adapter's `version_args`
line (`binary_version`); every remote start runs the same way (`launch.remoteScript .login`; on
the host's daemon `env` rides the spawn as `ENV_RELAY_PREFIX` names restored after the
profiles); sessions go through `spawnOn` (remote daemon via `Term.spawnRemoteMux` with
name/env/cwd, else `ssh -tt` via `mcp_term.appendSshTt`); a remote opencode server is reached
through a per-agent `ssh -L` forward that `service` respawns; a lost remote-mux link
(`Term.lost`, distinct from an exit) is `connection_lost`, retried by `reconnectIfLost` on the
agent's next call and re-synced as a wipe. **What is read back is selected per JOB, in ONE home:
`src/agent/select.zig`** (a job = one user prompt and everything until the next, turns the agent
starts on its own included; `Record.job`). The thresholds, the selection, the cap, the
per-record handed-out state, the background cap, the answer a `done` carries and the re-wake
rule (`Waker.segmentEnd`, called by both sources exactly where they used to push `done`: it
flags `Record.segment_final`, which `replaceLast` keeps across re-captures like `announced`, and
decides whether the done is pushed) live there and nowhere else; `agent_read`, every done result
(`finish` -> `writeSelection`) and `capabilities.agent_read_select`/`agent_done` read them. A
job's first `done` always wakes; a later one only with a new substantive message. **"Sent" means
the app took it, never "typed"**: `submitPrompt` (every send path: agent_send one and `agents`,
agent_open's prompt, `timeout_ms: 0`, queued sends, a retry's continue) ends in
`confirmDelivery`, which waits at most `DELIVERY_CONFIRM_MS` for `agent_mod.Uptake.tookBy` (a
new OSC 133 turn or user record, a queue preview for a queued prompt, else a state that left the
prompt-taking ones) and otherwise fails `not_delivered` (`mcp.ErrCode`, never retyped: a late
uptake would submit twice; `sent_seq` stays unset); an API source's 2xx is its evidence, and
every prompt it sends carries a client message id (`opencode_dialect.newMessageId`,
`agent_mod.Prompt.id`), so a POST whose answer does not come in time is looked up by that id
(`Api.lookUpUnanswered`, routes `message_get`/`inbox` as data) while the request stays open (2.x
drops a request whose client went away), instead of trusted or resent: found =
`Took.confirmed_late` -> the `delivery_confirmed_late` fact, absent = `not_delivered`; a re-send
(`requeueDropped`) reuses the first id and sends nothing when the session holds it. A wedged
Claude Code once reported three `sent` prompts that never arrived. **A busy agent takes prompts
into its app's OWN queue** (`State.queuesPrompt`, the adapter's `actions.queue` recipe: no
`clear_input`, whose Escape would interrupt; refused when Claude's input box is not empty, a
human's half-typed text); Claude's preview (`screen.queued` line, `grammar.markQueued`) is live,
never a record, and holds the state `working`; opencode 1.x attributes an answer to the prompt
it answers by `parentID` (a queued prompt's message exists before the earlier answer ends); a
2.x prompt queued behind a turn waits in the session inbox and becomes a message only when it is
delivered, so it opens its job then, and an interrupt parks it there (never dropped, so never
typed again). The superseded job raises no `done`: `Waker.segmentEnd` reports `first_job` (every
job since the last waking done) and `finish` selects that range, so its final rides with the
queued job's done. **Free text** (`agent_answer text`) is `Interaction.free_text`: declarative
for screen apps (`screen.text_options` + `actions.answer_text`, which go together), opencode's
reject `message` / question custom answer; no route = `invalid_args`, never a guessed option.
Events the recipe's own steps cause ride in the result before the wait (`joinDeliveries`).
Claude Code's wake turn prints below the PREVIOUS footer before it answers, so
`footerBelowRecords` accepts a footer only when nothing but chrome is below it; the old "only a
record stops the scan" rule captured the wake turn before its answer and pushed an empty done.
**A record has one id and one job however often the app draws it**: Claude Code reprints older
turns below the transcript (their old copies trimmed from the parse), places a prompt taken
mid-turn at different points of different renderings, and a redraw of a live region taller than
the screen leaves a stale copy in history; `foldTurn` folds a reprinted turn into the captured
one it matches by prompt and content (`turnReprintedBy`: a copy, most of the same records, or
the same opening three), `knownRuns` leaves a run of 3+ records an earlier job holds in that
job, and `grammar.dropStaleCopies` drops a redraw's stale copy inside a turn; `select.Handed`'s
content key collapses whitespace runs (a reprint at another width re-wraps). **Several agents in
one call.** "Settled" has ONE definition, `settleOf` (`vocab.State.settled` AND no prompt in
flight: `Entry.sent_seq`, the queue's `next_seq` when a prompt last went in, set by
`submitPrompt` and the answer paths, must be followed by an event that `Event.settlesTurn`,
found by `Queue.lastSettle` delivered or not), and both `agent_wait all` and the `--all` waiter
(`serviceAll`, a closed target counts as `closed`) read it; a state-only rule would wake on an
agent that has not started on its prompt yet. `agent_send interrupt` goes through `stopForSend`
(interrupt every busy one at once, then ONE bounded wait for them to take prompts; one that does
not is a failure that sent nothing) and then `submitPrompt` with `no_queue`, so an interrupted
agent never gets the text queued behind its turn; `agent_send agents` does not wait for turns
and its results carry each agent's pending events, so nothing it takes is lost; `agents: "*"`
(`mcp_tools.AGENTS_EVERY`, resolved by `agentsList` for agent_send and agent_wait alike) is
every live agent of the server, and it must not service the loop before the call holds them (a
waiter would take what the call's own wait is for). `agent_read final` is
`select.Options.final_only` (the newest job's answer, the message its done named, same
handed-out state), and `agent_list` is compact unless `detail` (`listCompact`, whose `preview`
is the newest job's answer through `select.newestFinal`: a glance, never a delivery, so it marks
nothing handed). agent_open's `timeout_ms: 0` only drops the TURN wait: the spawn and, with a
prompt, the readiness wait keep the default bound (`StartBounds`), which is also why an opencode
open with `timeout_ms: 0` no longer times out its own health wait. `agent_interrupt` reports
`queued_dropped` (Claude's Escape discards its queue), and the waiter's printed line cuts a long
text between words with ` ...` (`agentwait.writeClipped`). A same-prompt turn whose answer
differs is still new. **`conversation` is a fact of every per-agent result and `agent_list`**
(`conversationOf`: the screen app's session id, opencode's API session), and a `resume` id the
app does not know fails the open (opencode: `Api.sessionExists` after the readiness probe, 404 =
`not_found`, the spawn's errdefers stop the server; Claude Code: the adapter's
`screen.resume_refused` line, `No conversation found with session ID: <id>` before it exits 1,
measured, then `discard`). **opencode's server generations are data**: `api.generations` in the
adapter (name, `adapter.Dialect`, probe path, the TUI's `attach_args`, every route as `"METHOD
/path"` with `{session}`/`{request}`/`{limit}` holes), newest first;
`src/agent/opencode_dialect.zig` is the ONE home of the shapes (bodies, replies, events) and
translates 2.x into the 1.x vocabulary `Source` reads, so turns/done/records stay one state
machine. The generation is detected ONCE from the running server (`Api.probeReady`: each probe
in declared order, the first 200 with a JSON object wins, since 2.x answers every unknown path
with its web UI's HTML; every probe answered without a match is `UnknownApi`, refused at once),
never from `--version`, and reported as `api_version` (`capabilities.agent_api_versions`). Never
branch on a version at a call site: a generation that moves routes is a data edit, one that
reshapes a body is a `Dialect` member. **opencode's attached TUI is optional and off by
default** (`launch.attach_default` in the adapter JSON, never an opencode branch in Zig;
`OpenOpts.tui`, `Entry.tui`, the descriptor's `tui`): without it `visible` is null and `session`
is the server's; `spawnTui` is the ONE TUI start (agent_open and `setTui` for `agent_set tui`),
and `reattachOne` treats a TUI it cannot attach as absent for an API source (the server is the
agent). `server_args`/`tui_args` are `launch.Extra` fields beside `args` (one validation home,
`checkExtra`, which refuses them for a one-process app; `startArgv` puts them after `args` on
`.main`/`.attach`; kept in the descriptor). An API server that exits before it is ready is
reported by `exitedEarly` (status, the app argv, `launch.startFailure`'s error lines without the
parser's usage text). **The per-user daemon an MCP server autostarts never inherits the
assistant's environment**: `sketerm mcp` sets `muxclient.Conn.scrub_user_daemon_env`, and the
autostart child drops `Conn.USER_DAEMON_SCRUB` (one declared list: `CLAUDE*`, `AI_AGENT`,
`SKETERM_MCP_*`, the idle-exit knob, the lifetime fence) with `platform.dropEnvironment` (in
place, no lock, safe after fork) before exec; private instance daemons are untouched.
**`permissions` is a `launch.Extra` field** (validated by `checkExtra`, kept in the descriptor)
that `launch.applySettings` turns into the adapter's declared mechanism at EVERY start
(`spawnScreen`, `spawnApi`, `restartOf`): `launch.permissions` in the adapter JSON (names +
patterns, `by_name`/`by_action` shape, path, exactly one of `env` or `arg`), never a per-app
branch in Zig; an env document is MERGED into the caller's own value, an arg the caller already
passes is refused, never overwritten. **Facts (`facts`, `capabilities.agent_facts`) are
declared, never coded**: the vocabulary is `data/agents/facts.json` alone (embedded beside the
adapters as `agent_adapters.facts_json`, parsed and validated by `src/agent/facts.zig`: types,
meanings, a `derive.ratio` for a percent no path gives, a `compact` label for agent_list's one
line), an adapter's `facts.map` names facts and dotted JSON paths (a list sums) and an
undeclared name fails the adapter's load; `facts.read` is the ONE extraction (null, absent or a
wrong kind is unknown and left out, never 0) and `facts.compactLine` the ONE summary, so no Zig
names a fact. A screen app's source is `facts.status_command` (Claude Code's `statusLine`, which
`--ax-screen-reader` runs at startup and after every turn): `statusline.COMMAND` (POSIX sh, no
quote or backslash so it survives any shell) goes into the SAME settings document as the
permissions (`applySettings` takes a `launch.Status`; `settingsArgTaken` is the one
caller-holds-`--settings` check, and then no status command is set up, never a refusal), saves
stdin through temp+rename to `$SKETERM_AGENT_FACTS` and pipes the same JSON to the user's own
command (`$SKETERM_AGENT_STATUS`, found at each start on the agent's host from the adapter's
`user_settings` in precedence order, `dir_env` honoured as the app sees its environment:
`statusline.localPaths` here, `probeSnippets` inside the remote launch probe's `files`), so the
user's screen is unchanged. `Entry.facts_file`/`status_user` live in the descriptor so
`restartOf` builds the same command. Reading never blocks (`factsOf`): a local file directly, a
remote one from its host's `HostProbe` output (`facts.probeScript` appended to
`hoststats.SCRIPT`, same cache and `HOST_LIST_WAIT_MS` bound, `readHosts` once per agent_list),
opencode from `Api.factsDocument` (latest answer's `tokens` + its model catalog entry,
`routes.models`). No wire change: the file path and the user's command ride the spawn env like
`env`. **`retry_on_overload` is `src/agent/retry.zig`'s `Tracker`** on `Entry.retry`, advanced
by `serviceRetries` at the end of `service`: it HOLDS (`events.Event.held`) an `overloaded`
error and its turn's done while a retry is pending (held events wake nobody and settle nothing;
a held error is never folded into by a repeat), types the adapter's `retry.prompt` through
`submitPrompt` under `state.retry_busy` (the guard against re-entering itself from the recipe's
pumps, and what keeps it from counting as the caller's prompt, which resets the budget) and
never while `Entry.acting` (a recipe or API action on the agent) or a relaunch runs; recovery
rewrites the done's `first_job`, a give-up releases what it held.

## Relaunch, hosts, interrupts (2026-10-03)

A relaunch from THIS server's gone entry MOVES that entry's claim into `relaunchFrom` (never
released and re-claimed; `takeover` stays the only way past another live server), and its
`select.Handed.texts` ride along (`OpenOpts.handed`). The opencode forward is this server's own
ssh: `Entry.destroy` always ends it whatever `kill` says, and `spawnForward` is the ONE start
(used by `spawnApi` and `reattachOne`; it ends a session still holding `agent-<id>-forward`
first). A resumed start opens the history window (`Entry.history`): until `act` sends a prompt
or answer (`closeHistory`) or the app starts a turn itself, `service` folds whatever appears
(`foldHistory`: records handed out, `Queue.deliverAnnounced` for done/message events); never
fold outside it, or a real answer is swallowed. `sshroute.Args.options` carries `ConnectTimeout`
(`CONNECT_TIMEOUT_SECS`) on every leg and `sshroute.unreachableLine` is the ONE "ssh could not
reach the host" classifier: direct connects capture ssh's stderr (`client.sshUnreachable()`,
threadlocal like `routeFailure`), stop retrying, and MCP answers `ErrCode.host_unreachable`
through `mcp_term.hostUnreachable`/`unreachableMsg`. `agent_send interrupt` retypes ONLY
`Entry.queued_sent` (prompts this server queued, pruned in `service` as the app's queue shrinks)
via `requeueDropped`, after the urgent prompt and before the wait. Host stats are
`src/agent/hoststats.zig`'s one script, run asynchronously by `HostProbe` terminals (cached
`HOST_STATS_TTL_MS`, waited at most `HOST_LIST_WAIT_MS`/`HOST_CAP_WAIT_MS`, unknown never fails
anything); the caps (`capCheck`) gate agent_open only. Claude Code's paste collapse is declared,
never coded: `screen.paste` in the adapter, applied by `agent.zig planSteps` to the step that
types exactly `{text}`.

## Stall alarm

`stall_after_min` is `src/agent/stall.zig`'s `Tracker` on `Entry.stall`, checked in `service`
after the retries and counted in `dueInMs`: ONE always-on `stalled` (settles no turn) per
silence of the agent's `lastActivityMs` while `vocab.State.stallWatched`, re-armed only by newer
activity (`fired_at`), never by a timer; silence only, never process inspection. Its text names
the last activity's wall time and the last tool (`Tracker.Last`), worked out only when it fires
(`isDue`): `Agent.recentTools` is the ONE "what did it call lately" read, shared with
`agent_read detail:"activity"`; a screen app's busy turn is captured into records only at its
end, so its calls come from a read-only parse of the screen (`Engine.liveTools`), never from
capturing early. It lives in the descriptor like the other launch values (`stall_after_min`,
`OpenOpts.stall`), so `restartOf`/relaunch/reattach keep it.

## Side questions (`agent_ask`)

Claude Code's `/btw` is declared, never coded: `screen.side_question` + `actions.side_question`
(they go together; `wait: side_asked` is the delivery evidence, `wait: side_answer` reads the
settled answer under the call's whole deadline, `close_side` keys are sent ONLY while the
panel's footer shows, because Escape anywhere else interrupts the turn and drops Claude's queue;
`runSteps` closes a panel a failed recipe left open the same way). The panel is LIVE state
(`grammar.findSidePanel`, marked in `readRows`): never a record, an error or status rows (its
footer is chrome), its idle `you: /btw` echo is chrome before every record rule, a turn end
waits for it to close before it is captured, and every send path refuses while it shows (it has
the keyboard). A side question takes NO event and touches neither `select.Handed` nor the
remembered waiter filter (`askTool` writes its own result, never `finish`), and it never changes
the state; an adapter without the action (opencode: `agent.apiPerforms`) is `invalid_args`.

## Agent brief templates

Templates are a third `mcpassets.Kind` (`agent_template`, `agent-templates/<name>.json`, 0600,
`validName` refuses, never sanitizes); `src/agent/brief.zig` is the ONE home of their grammar
(`{var}`, `{{`/`}}` literal, any other brace refused at save so a placeholder can never render
as text), defaults and the stored form, re-checked on every load. `promptFrom` in
mcp_agent_act.zig is the one place a prompt is assembled (the rendered template, then the
caller's text); every send path takes a `Prompt` into `submitPrompt`, so typing, queueing and
interrupt rules apply unchanged, and results name the template (`Watch.template`, the call that
sent it) but never echo the rendered text.

## AT-SPI accessibility (`app_a11y_tree`)

Daemon-side so it works wherever the app runs. `src/mux/a11yhub.zig` spawns a PRIVATE
`dbus-daemon` + `at-spi2-registryd` per app session (private `XDG_RUNTIME_DIR` so the a11y bus
is per-session), sets `GTK_A11Y=atspi` (NOT `=1`) + `org.a11y.Status.IsEnabled` BEFORE the app
starts (toolkits don't retry a11y registration — ordering is load-bearing, `Hub.setup` blocks on
a readiness poll), then walks the tree with a pure-Zig D-Bus client (`src/mux/dbus.zig`, no
libdbus, musl-clean — SASL EXTERNAL wants the uid as DECIMAL hex-encoded byte-by-byte). Wire:
`app_a11y`/`app_a11y_tree` frames. `SKETERM_NO_A11Y=1` disables. Distinct from `src/a11y/` which
is TUI-grid a11y for sketerm's own panes.

The walk asks sixteen siblings at once and has 30 s in all. A program that owes an answer for a
second is asked nothing more until it gave that, and the others are. Nothing is asked twice: an
answer counts however late it comes, or a program that always needs over a second would never be
done. So one that hangs is a single empty node (role 0), a slow one is listed in full.
The request says how long its client waits (`wait_ms`, optional), and the daemon answers after four
fifths of that at the latest. A node with open questions carries `"unanswered":true`, from which
the tool makes its `unanswered` fact; such a tree is never `bare`.

## smoke-mcp: short timers, and waits that prove something

612 s of parts became about 300 (December 2026) without a check less: nearly all of it had been
settle times and pauses. What keeps it that way:

- **A held page or command, never a slow one.** The rig's HTTP servers park a request until the
  stage answers it (`Parked`), a shell command waits for a file (`Gate`), the fake Claude Code for
  its markers (`FC_TOLD`, `FC_ENDED`). Two calls overlap when both are seen waiting, one waits
  when nothing came while its page was held: no wall clock decides.
- **Product timers a rig would sit out come from the environment**, through `util/env.zig`'s
  `millis`; a unit test asserts each shipped value: `SKETERM_MCP_AGENT_CONFIRM_MS` (10 s),
  `SKETERM_MCP_AGENT_RECONNECT_MS` (caps the backoff, 60 s), `SKETERM_MCP_HOST_STATS_TTL_MS`
  (15 s), `SKETERM_UI_RELAY_CALL_MS` (40 s), `SKETERM_MCP_GUI_SPAWN_WAIT_MS` (15 s).
- **An adapter's pauses are data**: `quickClaude` writes the shipped `claude.json` with shorter
  ones into the part's config folder and fails when the shipped values change. AGENTOC runs the
  shipped adapter as it is.
- `SKETERM_SMOKE_CALLS=1` prints every tool call with when it began and how long it took: look
  there first when a part gets slow.
- WEBFPS, HANGUP, WEBPERF, WEBREFUSED and WEBSTREAM measure time or processor use: a machine that
  is too busy can fail them.
- **Chromium draws a page that changed nothing once more, whole, four seconds after it came**
  (4.1 to 4.4 s in 60 runs, with or without a screenshot). WEBSTREAM lets that frame
  pass (`streamLateRepaint`) before it measures damage; anything else that counts frames of a
  still page must do the same.
- A port that must refuse is `tcpserver.RefusingPort`: bound, never listening. One that was closed
  again belongs to another program a moment later.
