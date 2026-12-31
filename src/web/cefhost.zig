//! CEF containment: this file and the modules under `cefhost/` are the
//! ONLY code in sketerm-web that sees a CEF type.
//!
//! It owns the browser fleet (one windowless browser per protocol view),
//! turns OnPaint into memfd + `frame_damage`, turns CEF notifications
//! into protocol events, and turns protocol input frames into trusted
//! CEF input. Everything crosses the boundary as `protocol.zig` values,
//! so swapping engines means replacing this file and `cefhost/` and
//! nothing else. Feature sections of `Host` (semantic layer, webext,
//! webRequest, interception, cookies, downloads, prompts, user content,
//! observers, a11y) live in `cefhost/*.zig` as free functions taking
//! `*Host`; `Host` re-exports each under its old name. The table is in
//! src/web/CLAUDE.md ("Where the CEF code lives").
//!
//! THREADING: `multi_threaded_message_loop = 0` and
//! `external_message_pump = 0`, so every callback below arrives on the
//! thread that calls `pump()` — the single process thread. There is
//! therefore no lock, no atomic and no queue-to-main-thread anywhere in
//! sketerm-web, and adding a thread would invalidate all of it.
//!
//! REFCOUNTS: the static handler structs use no-op add_ref/release.
//! That is sound ONLY because they are process-lifetime statics that CEF
//! may never free; it is NOT a general pattern. Objects CEF hands US
//! (browser, host, frame) are returned with a reference held, and every
//! one of them is released here after use.
//!
//! SEMANTIC LAYER PROCESS FLOW: `sketerm-web` is also its own CEF
//! RENDERER subprocess (cef_execute_process re-enters this binary), so
//! the render-process half lives in this file too and is reached only
//! through `app.get_render_process_handler`. A command travels
//!   browser: Host.sendScript -> sendCommand -> process message
//!            `sketerm.cmd` (PID_RENDERER)
//!   render : onRenderMessage -> the frame's stored handler (`SemHandlers`)
//! and a reply travels back
//!   render : semantic.js -> post(json) -> onSemPost
//!            -> frame.send_process_message(PID_BROWSER)
//!   browser: onProcessMessage -> Host.onScriptMessage -> semantic.zig.
//! The handler and `post` exist only as V8 values held by the renderer
//! and as arguments/closure variables of semantic.js: nothing is
//! installed on `window` or any other object page script can reach, so
//! a page can neither call the handler, forge a reply, nor see that the
//! layer is there. Both halves are single-threaded within their own
//! process; nothing is shared between them but the message strings.

const std = @import("std");
const reflect = @import("../util/reflect.zig");
const host_obs = @import("cefhost/observe.zig");
const host_us = @import("cefhost/usercontent.zig");
const host_sec = @import("cefhost/security.zig");
const host_hung = @import("cefhost/hung.zig");
const host_login = @import("cefhost/loginwatch.zig");
const host_past = @import("cefhost/pasthost.zig");
const host_dl = @import("cefhost/downloads.zig");
const host_upload = @import("cefhost/upload.zig");
const host_fedcm = @import("cefhost/fedcm.zig");
const host_a11y = @import("cefhost/a11y.zig");
const host_icpt = @import("cefhost/intercept.zig");
const host_cap = @import("cefhost/capture.zig");
const host_sem = @import("cefhost/semlayer.zig");
const host_wreq = @import("cefhost/webrequest.zig");
const host_webext = @import("cefhost/webext.zig");
const host_cookies = @import("cefhost/cookies.zig");
const host_stream = @import("cefhost/stream.zig");
const host_motion = @import("cefhost/motion.zig");
const host_dragdrop = @import("cefhost/dragdrop.zig");
const streamsrv = @import("streamsrv.zig");
pub const untrusted = @import("cefhost/untrusted.zig");
const publicproxy = @import("publicproxy.zig");
const emulation = @import("cefhost/emulation.zig");
const devtools_session = @import("cefhost/devtools_session.zig");
const host_perf = @import("cefhost/perf.zig");
const host_repaint = @import("cefhost/repaint.zig");
const host_facts = @import("cefhost/enginefacts.zig");
const host_focus = @import("cefhost/focus.zig");
const host_find = @import("cefhost/find.zig");
const host_icon = @import("cefhost/siteicon.zig");
const SpinLock = @import("../util/spinlock.zig").SpinLock;
const builtin = @import("builtin");
const cef = @import("cef");
const c = @import("cbindings");
const cefargs = @import("cefargs.zig");
const proto = @import("protocol.zig");
const screengeom = @import("screengeom.zig");
const frameflow = @import("frameflow.zig");
const frameenc = @import("frameenc.zig");
const surfenc = @import("../wlhost/surfenc.zig");
const vcodec = @import("../wlhost/vcodec.zig");
// The raw-deflate codec pool updates on the native app pipe use
// (src/wlhost/zpool.zig), mapped in as a named module because the
// helper's module root is src/web/.
const zpool = @import("zpool");
const keymap = @import("keymap.zig");
const strz = @import("../util/strz.zig");
const xkblayout = @import("../ipc/xkblayout.zig");
const presenter = @import("presenter.zig");
const platform = @import("../util/platform.zig");
const semantic = @import("semantic.zig");
const semnav = @import("semnav.zig");
const loadretry = @import("loadretry.zig");
const filter = @import("filter.zig");

comptime {
    // The std-only rule names the code by value; the binding is the truth.
    std.debug.assert(loadretry.ERR_NETWORK_CHANGED == cef.ERR_NETWORK_CHANGED);
}
const filtersub = @import("filtersub.zig");
const netpolicy = @import("netpolicy.zig");
const webroute = @import("route.zig");
const pathz = @import("../util/pathz.zig");
const jsonhalves = @import("../util/jsonhalves.zig");
const atomicwrite = @import("../util/atomicwrite.zig");
const userscript = @import("userscript.zig");
const gmvalues = @import("gmvalues.zig");
const webexthost = @import("webext/host.zig");
const extinstall = @import("webext/install.zig");
const extmatch = @import("webext/match.zig");
const extmanifest = @import("webext/manifest.zig");
const webrequest = @import("webext/webrequest.zig");
const extassets = @import("webext/assets.zig");
const extorigins = @import("webext/origins.zig");
const bgpage = @import("webext/bgpage.zig");
const exttabs = @import("webext/tabs.zig");
pub const manifestRunAt = extmanifest.RunAt;
pub const manifestContentScript = extmanifest.ContentScript;

/// The content script: a function expression the renderer calls with the
/// native reply function and returns its command handler from (see
/// `onContextCreated`).
const semantic_js = @embedFile("semantic.js");

/// Process-message name carrying a script REPLY (render -> browser);
/// the payload is always a single JSON string argument.
const sem_msg = "sketerm.sem";

/// Process-message name carrying a COMMAND (browser -> render), and its
/// argument layout. A command is either JSON data or, for the CSP lane,
/// the source of one object-literal expression whose function members
/// are compiled with the command itself.
pub const sem_cmd_msg = "sketerm.cmd";
pub const SemCmd = struct {
    pub const arg_payload: usize = 0;
    pub const arg_gen: usize = 1;
    pub const arg_kind: usize = 2;
    pub const arg_count: usize = 3;
    pub const Kind = enum(c_int) { json = 0, expr = 1 };
};

/// Process-message name of a REFUSED command (render -> browser): the
/// frame's document may run no scripts. Its one integer argument is the
/// command's navigation generation.
const sem_blocked_msg = "sketerm.blocked";

// The event-flag values keymap.zig hardcodes to stay CEF-free.
comptime {
    std.debug.assert(keymap.flag_shift == cef.EVENTFLAG_SHIFT_DOWN);
    std.debug.assert(keymap.flag_control == cef.EVENTFLAG_CONTROL_DOWN);
    std.debug.assert(keymap.flag_alt == cef.EVENTFLAG_ALT_DOWN);
    std.debug.assert(keymap.flag_command == cef.EVENTFLAG_COMMAND_DOWN);
    std.debug.assert(keymap.flag_caps_lock == cef.EVENTFLAG_CAPS_LOCK_ON);
    std.debug.assert(keymap.flag_num_lock == cef.EVENTFLAG_NUM_LOCK_ON);
    std.debug.assert(keymap.flag_is_key_pad == cef.EVENTFLAG_IS_KEY_PAD);
    std.debug.assert(keymap.flag_left_mouse == cef.EVENTFLAG_LEFT_MOUSE_BUTTON);
    // The presenter mirrors the protocol's modifier vocabulary so it can
    // stay protocol-free; the two must never drift.
    std.debug.assert(presenter.mod_shift == proto.mod_shift);
    std.debug.assert(presenter.mod_ctrl == proto.mod_ctrl);
    std.debug.assert(presenter.mod_alt == proto.mod_alt);
    std.debug.assert(presenter.mod_super == proto.mod_super);
    std.debug.assert(presenter.mod_capslock == proto.mod_capslock);
    std.debug.assert(presenter.mod_numlock == proto.mod_numlock);
}

/// memfd_create hides behind _GNU_SOURCE, which translate-c does not
/// define — declared here, resolved at link (Linux-only helper; the
/// macOS side of `createMemfdSystem` goes through platform.anonFileFd,
/// so this symbol is never referenced there).
extern fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;
const MFD_CLOEXEC: c_uint = 1;

const FrameMap = []align(std.heap.page_size_min) u8;

/// Wraps fallible browser-spawn calls so CEF-gated tests can inject failures without starting the engine.
const BrowserSpawnOps = struct {
    ctx: ?*anyopaque = null,
    create_browser: *const fn (?*anyopaque, *Host, *View, []const u8) ?*cef.cef_browser_t = Host.createBrowserSystem,
    create_memfd: *const fn (?*anyopaque) ?c_int = Host.createMemfdSystem,
    truncate: *const fn (?*anyopaque, c_int, usize) bool = Host.truncateSystem,
    map: *const fn (?*anyopaque, usize, bool, c_int) ?FrameMap = Host.mapSystem,
    announce: *const fn (?*anyopaque, *Host, *View, c_int) anyerror!void = Host.announceBufferSystem,
};

const system_browser_spawn_ops: BrowserSpawnOps = .{};

/// Wraps the one engine call `contextCreate` makes, so CEF-gated tests can
/// drive its refusal and rollback paths without starting the engine.
const ContextCreateOps = struct {
    ctx: ?*anyopaque = null,
    create: *const fn (?*anyopaque, *const cef.cef_request_context_settings_t) ?*cef.cef_request_context_t =
        Host.createRequestContextSystem,
};

const system_context_create_ops: ContextCreateOps = .{};

/// How long a view waits for the saved profile it was asked for in
/// (`Host.profileOpening`) before it is refused.
pub const PROFILE_OPEN_WAIT_MS: i64 = 10_000;
/// `waitsReadEnv` changes it.
pub var profile_open_wait_ms: i64 = PROFILE_OPEN_WAIT_MS;
const profile_opening_msg = std.fmt.comptimePrint("the saved profile was still opening after {d} s", .{@divExact(PROFILE_OPEN_WAIT_MS, 1000)});

/// Cap on damage rects forwarded per paint; beyond it a single
/// full-view rect is cheaper than the bookkeeping.
///
/// Raising it to 128 was MEASURED to change nothing for a scrolling page
/// at 3840x2160 (1.14 GB/s either way): Chromium reports full-viewport
/// damage there, it is not the cap collapsing a long list.
const max_rects = 32;

/// First helper-minted view id for a WebExtensions background page.
/// Above `ENGINE_VIEW_BASE` (0x4000_0000) so the three id ranges
/// (client, inspector, background) never collide.
const webext_bg_view_base: u32 = 0x5000_0000;

/// A per-content-script asset is bounded so a pathological manifest
/// cannot make one `ext-inject` command unbounded.
pub const webext_max_asset: usize = 4 * 1024 * 1024;

/// `sem_expand_result` carries a `str`, so one expand cannot exceed
/// what a u16 length can describe.
pub const max_expand: u32 = 60_000;

/// What every semantic request for a DISCARDED view is answered with.
///
/// Answering at all is the point: those requests have no page to reach
/// and no reply would ever arrive on its own, so a client that waits
/// for one (`webdrive`, the `web_*` MCP tools) would sit out its whole
/// timeout on what is really a one-line explanation.
pub const discarded_msg = "view discarded: its browser was destroyed to free memory. Show or navigate the view to bring the page back.";

/// What a semantic request is answered with when the document may run no
/// scripts (`SemResult.refusal`, for a client that shows only the text).
pub const scripts_blocked_msg = "this page may run no scripts (its document is sandboxed without allow-scripts), so it cannot be read or driven through one";

/// Ceiling on the engine's own scheduler (and, on the accelerated
/// path, the minimum capture period of the frame-sink video capturer —
/// MEASURED at 3840x2160: 60 gives 59.7 dma-buf paints/s, 240 gives
/// 150). 240 is CEF's maximum; the REAL pacing lever is the client's
/// `view_max_fps` (its `browser_max_fps` clamped to the display's
/// refresh), applied through `set_windowless_frame_rate` per view.
const windowless_fps: c_int = proto.MAX_VIEW_FPS;

/// The `windowless_frame_rate` for a view whose client cap is
/// `max_fps` (0 = uncapped): the cap clamped into CEF's valid 1-240
/// band. `SKETERM_WEB_WFPS` only overrides an uncapped view (measurement knob).
fn effectiveWindowlessFps(max_fps: u16) c_int {
    if (max_fps != 0) return std.math.clamp(@as(c_int, max_fps), 1, windowless_fps);
    if (c.getenv("SKETERM_WEB_WFPS")) |v| {
        const n = std.fmt.parseInt(c_int, std.mem.span(v), 10) catch 0;
        if (n > 0) return n;
    }
    return windowless_fps;
}

test "explicit view caps override the measurement knob without changing uncapped GUI defaults" {
    var saved: @import("../util/env.zig").Saved = .{};
    try saved.take("SKETERM_WEB_WFPS");
    defer saved.restore();
    try std.testing.expectEqual(@as(c_int, 240), effectiveWindowlessFps(0));
    _ = c.setenv("SKETERM_WEB_WFPS", "240", 1);
    for ([_]u16{ 15, 30, 60, proto.MAX_VIEW_FPS }) |fps|
        try std.testing.expectEqual(@as(c_int, fps), effectiveWindowlessFps(fps));
}

/// How long a `devtools_show` may go without the engine producing the
/// browser it promised before the client is told nothing opened.
const adopt_timeout_ms: i64 = 8000;

// ---------------------------------------------------------------------
// GPU (accelerated / dma-buf) mode
// ---------------------------------------------------------------------

/// Whether this process runs its browsers with `shared_texture_enabled`,
/// i.e. whether `on_accelerated_paint` can fire at all. Decided ONCE at
/// startup by `main.zig` (the ozone platform is a process-wide
/// command-line choice) and read from here by everything that has to
/// behave differently.
///
/// MEASURED (2026-08-10, CEF 150, Arch, hybrid-GPU laptop):
///   the default `--ozone-platform=headless` software compositor delivers
///   CPU paints; a SwiftShader WebGL process does not imply shared textures;
///   `--ozone-platform=wayland` gets a GPU process that holds
///   /dev/dri render nodes and delivers 1-plane BGRA dma-bufs.
var accelerated: bool = false;
/// What `main.zig`'s WebGL decision selected (`ozone.Choice.webgl`);
/// advertised as `webgl-gpu` / `software-webgl` / `webgl-off`. A launch policy, not a
/// page-level guarantee that a context can be allocated.
pub var webgl: ?@import("ozone.zig").Webgl = null;

/// Called by `main.zig` before `Host.install`.
pub fn setAccelerated(on: bool) void {
    accelerated = on;
}

pub fn isAccelerated() bool {
    return accelerated;
}

/// externalPacingLatency — why the DEFAULT is the engine's own
/// scheduler, in numbers. Client-driven external begin frames shipped
/// first on a throughput/idle-cost table (kept below); what they turned
/// out to cost is INPUT LATENCY, which outranks both.
///
/// MEASURED 2026-08-11, hover probe (`SKETERM_WEB_LAT`, src/ui/webface
/// `Lat`): pointer-move sent -> paint arrived / -> hover pixel in OUR
/// framebuffer, software (memfd) path, 60Hz session, idle start:
///
///   external begin frames   input->paint 39ms CONSTANT (->pixel 52ms)
///   internal scheduler      input->paint 5-19ms       (->pixel 16-26ms)
///
/// The external 39ms is a fixed property of Chromium's external-begin-
/// frame mode, not of our pacing: it survives an immediate begin frame
/// on input, a burst of begin frames 0.3/5/10/15ms after input, and
/// every `windowless_frame_rate` from 60 to 1000. The helper-side trace
/// (`hostlat:`) showed the paint landing only after the 2nd-3rd begin
/// frame REGARDLESS of their spacing. That constant is 2-3 refresh
/// periods of added latency on every interaction — the user-facing
/// "hover takes a few frames" bug — so internal pacing wins and the
/// client's cap now travels as `view_max_fps` instead of as request
/// spacing. The external mode (and its `SKETERM_WEB_EXTERNAL_BEGINFRAME`
/// switch, the self-pacing watchdog and the GUI's pacer) was removed
/// once no reachable helper could run it: every helper with
/// `frames-inline` (2026-08-12) or `multi-client` already paced itself.
/// `frame_request` stays on the wire for older clients and is ignored.
///
/// What the old external default bought, and where that went:
/// - cap enforcement: now `set_windowless_frame_rate` (view_max_fps).
/// - idle cost: the internal scheduler only paints on damage; a static
///   page produces nothing. Verified by the stats line reading 0 fps
///   on an untouched page.
/// - background tabs: `view_hide`/`was_hidden` still stops everything.
/// - a window the compositor stops PRESENTING while it animates keeps
///   painting under internal pacing (external stopped asking when the
///   GUI's ticks stopped). Known, accepted: latency outranks it, and
///   the frames are dropped helper-side without ever crossing the
///   socket when the backlog cap bites.
///
/// The historical throughput table (GSK `ngl`, 3840x2160 physical pane,
/// scale 1.5, GPU hardware), kept because its PRESENTED column is what
/// settled the earlier round:
///
///   animating page      delivered  presented  per-frame  uploaded
///     GPU     external    98-106      ~180/s     0.2 us    0 MiB/s
///     GPU     internal       240      ~120/s     2.0 us    0 MiB/s
///     memfd   external     79- 82      ~100/s     101 us   23 MiB/s
///     memfd   internal        90         8/s      100 us   35 MiB/s
///
///   scrolling a heavy page
///     GPU     external    73-110      ~130/s     0.2 us    0 MiB/s
///     GPU     internal       240      ~120/s     0.2 us    0 MiB/s
///     memfd   external        44        46/s     1.93 ms 1244 MiB/s
///     memfd   internal      8-9          0/s      109 ms  250 MiB/s
///
/// (The two poor `memfd internal` rows were measured with NO frame-rate
/// cap; `view_max_fps` now clamps the internal scheduler to the
/// display's refresh, which is exactly the spacing external requests
/// used to impose.)
/// How the engine is told what DPR to lay out at; `main.zig` hands over
/// the ozone decision's answer (`setScaleLever`).
pub const ScaleLever = @import("ozone.zig").ScaleLever;
var scale_lever: ScaleLever = .zoom;

/// Called by `main.zig` before `Host.install`.
pub fn setScaleLever(lever: ScaleLever) void {
    scale_lever = lever;
}

/// CEF's zoom LEVEL for a device scale factor: zoom factor = 1.2^level.
fn zoomLevelFor(scale_x1000: u16) f64 {
    const f = @as(f64, @floatFromInt(scale_x1000)) / 1000.0;
    return @log(f) / @log(@as(f64, 1.2));
}

// Latency tracing (`SKETERM_WEB_LAT`, measurement harness): stamps the
// input/paint path so the GUI's probe deltas decompose.
var g_lat_trace: enum { unknown, off, on } = .unknown;

fn latTrace() bool {
    if (g_lat_trace == .unknown)
        g_lat_trace = if (c.getenv("SKETERM_WEB_LAT") != null) .on else .off;
    return g_lat_trace == .on;
}

fn latStamp(tag: []const u8) void {
    if (!latTrace()) return;
    const ms = @as(f64, @floatFromInt(@import("../util/clock.zig").nowNs())) / 1e6;
    std.debug.print("hostlat: {s} {d:.2}\n", .{ tag, ms });
}

const nowMs = @import("../util/clock.zig").nowMs;

const nowUs = @import("../util/clock.zig").nowUs;

/// Physical pixels for `logical` at `scale_x1000`, per the protocol's
/// scale contract: `ceil(logical * scale)`, never 0.
pub fn physicalOf(logical: u16, scale_x1000: u16) u16 {
    const n = (@as(u32, logical) * @as(u32, scale_x1000) + 999) / 1000;
    return @intCast(std.math.clamp(n, 1, std.math.maxInt(u16)));
}

// ---------------------------------------------------------------------
// Per-view state
// ---------------------------------------------------------------------

/// One protocol view: a windowless browser plus its shared frame buffer.
pub const View = struct {
    id: u32,
    /// Connection that created the view (multi-client serving); 0 when
    /// the host runs without a router (unit tests, legacy single
    /// client). Owner-scoped: every view-carrying event routes to this
    /// connection only, and `find` refuses the view to any OTHER
    /// dispatching connection.
    owner: u32 = 0,
    /// The owning connection asked for inline frames (`frame_mode`),
    /// per-connection where `Host.inline_mode` is the process-wide
    /// `--frames-inline` force. Latching like the global flag: never
    /// turned back off (an anonymous buffer was never announced).
    inline_view: bool = false,
    /// Latest scroll offset Chromium reported, and the last pair
    /// actually posted — the difference is what the throttle owes the
    /// client, so a scroll that STOPS still gets its resting position
    /// out (see onScrollOffsetChanged / flushScroll).
    scroll_x: i32 = 0,
    scroll_y: i32 = 0,
    scroll_sent_x: i32 = 0,
    scroll_sent_y: i32 = 0,
    scroll_posted_ms: i64 = 0,
    /// CEF's own browser id, the key callbacks are resolved through.
    cef_id: c_int = 0,
    /// Owned reference from create_browser_sync; released on destroy.
    browser: ?*cef.cef_browser_t = null,
    /// LOGICAL (DIP) size: what input coordinates are in and what the
    /// client sends on the wire.
    w: u16,
    h: u16,
    /// Device scale factor x1000, carried to the engine as zoom so the
    /// PAGE lays out at that DPR (see `zoomLevelFor`).
    scale_x1000: u16,
    media: proto.ViewEmulation = .{ .view = 0 },
    /// The real screen, window and view position the owning client
    /// reported (`view_screen`); null keeps the engine's view-is-the-
    /// screen answer, which is what every client without the frame gets.
    screen: ?proto.ViewScreen = null,
    /// Media override acknowledgment, read from `devtools`.
    media_ack: ?emulation.Media = null,
    /// The view's one DevTools session, created by the first feature that needs it.
    devtools: ?*devtools_session.Session = null,
    perf: host_perf.State = .{},
    /// `frame_repaint` fences awaiting the engine.
    repaint: host_repaint.State = .{},
    /// The `engine_facts_req` the engine is being asked.
    engine_facts: host_facts.State = null,
    /// Main-view paints of this view, counted for the perf metrics.
    paints: u32 = 0,
    media_generation: u64 = 0,
    /// Bootstrap blank callbacks cannot settle the deferred requested document.
    initial_url: ?[]u8 = null,
    initial_submitted: bool = false,
    /// `initial_url` is a navigation deferred behind a LIVE media change, not the view's first document.
    initial_live: bool = false,
    /// PHYSICAL size: the frame buffer's real pixel dimensions, what
    /// `frame_buffer` announces, what `get_view_rect` reports, and the
    /// size CEF's OnPaint delivers.
    pw: u16,
    ph: u16,
    buf_id: u32 = 0,
    /// Writable mapping of the memfd announced by `frame_buffer`. The
    /// fd itself is handed to the client and closed by the sender: a
    /// mapping outlives its descriptor.
    map: []align(std.heap.page_size_min) u8 = &.{},
    /// The mapping was just (re)allocated and is still all zeroes, so
    /// its contents are UNKNOWN: the next paint must be copied WHOLE,
    /// however little the engine says is damaged. Without this a paint
    /// that reports only what changed leaves the rest of a freshly
    /// zeroed buffer black forever on a page that never repaints again
    /// — and a first paint arriving before the buffer existed is
    /// dropped outright by the `map.len == 0` guard in `onPaint`.
    buf_unpainted: bool = false,
    gen: u32 = 0,
    hidden: bool = false,
    focus: host_focus.State = .{},
    /// Client-set frame-rate cap (`view_max_fps`), 0 = uncapped.
    max_fps: u16 = 0,
    /// Last address CEF reported, owned; the `ev_nav_state` payload,
    /// and — after a `view_discard` — the address the browser comes
    /// back at.
    url: []u8 = &.{},
    /// Last title CEF reported, owned. Kept for the observe family: a
    /// subscriber arriving mid-life is seeded with it, and the
    /// announcement carries it, where the owner already learnt it from
    /// the `ev_title` that stored it.
    title: []u8 = &.{},
    /// Last navigation state posted (`ev_nav_state`), for the same
    /// seeding; `postNavState` reads the engine, this is what a
    /// subscriber is told between two of its calls.
    nav_back: bool = false,
    nav_fwd: bool = false,
    nav_loading: bool = false,
    /// The page ended (`EvLoad` finished) and the engine loads on.
    ended_loading: bool = false,
    /// `view_discard` destroyed this view's browser; the record (id,
    /// geometry, scale, address, fps cap) is all that is left. Any
    /// frame that must show, navigate or reach the page revives it
    /// through `findWake`. The revived browser starts a fresh session at
    /// `url`; where back and forward go is kept in `past`.
    discarded: bool = false,
    /// A refused discard still made the client release its frame mapping.
    discard_remap: bool = false,
    /// The one-shot `ERR_NETWORK_CHANGED` reload budget (see
    /// `loadretry.zig`): reset by a client navigation, spent by the
    /// retry, settled by the retried document's commit.
    load_retry: loadretry.State = .idle,
    error_page: ErrorPage = .none,
    /// USER zoom (`set_zoom`), as the engine's log-scale level x100.
    /// Added on top of the DPR zoom in `applyZoom`, and re-applied on
    /// every load start because Chromium resets zoom per navigation.
    user_zoom_x100: i32 = 0,
    /// `tabs.executeScript({runAt:"document_start"})` commands aimed at
    /// the document this view is navigating TO (a main-frame response
    /// has started, the document has not committed): run at the next
    /// main-frame load start. `exec_nav_pending` is that window.
    exec_at_start: std.ArrayList([]u8) = .empty,
    exec_nav_pending: bool = false,
    /// Identity context this view was created in (0 = shared default).
    /// Kept so a post-discard revival re-uses the same request context
    /// and its cookie jar / egress; resolved to a pointer per spawn.
    context: u32 = 0,

    /// The client asked for accessibility streaming (`a11y_enable`).
    /// Survives a discard: the revived browser re-enables engine-side
    /// accessibility in `spawnBrowser`.
    a11y: bool = false,
    /// The engine's tree-id token this view's AX stream was last
    /// attributed by (owned). The accessibility callbacks carry NO
    /// browser pointer — only this token — so it is the join key; see
    /// `axResolveView` for how it gets (re)bound.
    ax_tree: []u8 = &.{},
    /// Last caret/selection sent, so a repeated tree_data does not
    /// re-post an unchanged caret. `ax_caret_sent` distinguishes
    /// "never sent" from "sent an all-zero caret".
    ax_caret: proto.EvA11yCaret = .{ .view = 0, .anchor_id = 0, .anchor_offset = 0, .focus_id = 0, .focus_offset = 0 },
    ax_caret_sent: bool = false,

    /// The engine's callback for a certificate error whose request is
    /// HELD, waiting for a `cert_decision`. At most one per view: a
    /// second error arriving while one is pending takes CEF's default
    /// handling (the load fails) rather than queueing, because the
    /// client shows one interstitial per view and could not answer two.
    /// The reference is owned and released when it is resolved.
    cert_cb: ?*cef.cef_callback_t = null,
    hung: host_hung.State = .{},
    login: host_login.State = .{},
    past: host_past.State = .{},
    /// Permission prompts held for this view (see `PendingPerm`).
    perms: [max_pending_perms]PendingPerm = @splat(.{}),
    /// Files a client armed for this view's next file chooser.
    upload: host_upload.State = .{},
    /// Federated sign-in: the FedCm DevTools domain, the dialog the client holds, the provider's sign-in popup.
    fedcm: host_fedcm.State = .{},

    /// Semantic-layer state: the shadow tree plus the requests waiting
    /// on a reply from the injected script.
    sem: semantic.View = undefined,
    /// Set once the client asked for a snapshot; from then on mutation
    /// batches keep arriving and fold into the live shadow tree
    /// (nothing is pushed for them — the next snapshot request answers
    /// with one coalesced delta).
    sem_observing: bool = false,
    /// Observation is a client preference that survives navigation;
    /// `sem_observing` says only whether this document was armed.
    sem_want_observer: bool = false,
    /// Detail level of the last request, replayed after a navigation.
    sem_detail: u8 = 1,
    sem_next_req: u32 = 1,
    /// Main-document generation and load/stop transitions.
    sem_nav: semnav.State = .{},
    /// Renderer token of the current main-frame V8 context. Every
    /// semantic reply carries it; mismatches are late old-context data.
    sem_context_doc: u32 = 0,
    /// An explicit navigate/back/forward/reload has advanced the
    /// generation before CEF's matching load-start callback arrives.
    pending: std.ArrayList(Pending) = .empty,
    /// The recorded-motion replay running on this view (cefhost/motion.zig).
    motion_run: ?*host_motion.Run = null,
    /// Where this view's pointer is, logical px, after semantic/replayed or
    /// live input. Leaving the view clears it; the next replay starts here.
    motion_ptr: ?[2]f64 = null,
    /// Opt-in idle drift (`motion_drift`, cefhost/motion.zig); null =
    /// off, which costs one branch per poll turn.
    motion_drift: ?*host_motion.Drift = null,

    /// The view id of this view's OPEN inspector, 0 when it has none.
    /// Set on the SOURCE view; destroying it takes the inspector with
    /// it, because an inspector whose target is gone shows nothing and
    /// nobody would ever close it.
    devtools_view: u32 = 0,
    /// The source view this view INSPECTS, 0 for an ordinary view.
    devtools_of: u32 = 0,
    /// An inspector the engine insisted on giving its OWN WINDOW. It is
    /// tracked as a view only so somebody owns the browser and closes
    /// it — it paints nothing, is never announced to the client, and
    /// takes no frames.
    windowed: bool = false,
    /// Created with `ViewCreateUrl.FLAG_BACKGROUND` (a fetch the client
    /// reads and closes): never presented, never announced to
    /// observers, and every popup it asks for is refused.
    background: bool = false,

    /// dma-buf pool identity (accelerated mode only). The engine renders
    /// into a handful of buffers and cycles through them, handing the
    /// same underlying object back under a fresh descriptor every time;
    /// keying on the object's inode turns that into a stable `buf_id`,
    /// which is what lets the client import each pool member ONCE
    /// instead of once per frame.
    pool: [max_pool]PoolEntry = @splat(.{}),
    next_buf_id: u32 = 0,

    /// Inline mode only: damage accumulated since the last posted
    /// `frame_inline`. Damage is merged rather than queued so a slow
    /// link coalesces bursts instead of ballooning the outbox; the
    /// flush (`flushInlineView`) takes it.
    inline_dirty: frameflow.Damage = .{},
    /// The owner asked for encoded frames (`frame_encode`, inline views
    /// only): set, it replaces `inline_dirty` and `frame_inline` for good.
    enc: ?*frameenc.Stream = null,
    /// A hidden WebExtensions background page: a 1x1 windowless browser
    /// that hosts the extension's background scripts and never paints or
    /// is announced to the client. It has no frame buffer, so `onPaint`
    /// posts nothing for it.
    webext_bg: bool = false,
    /// Its scripts have run, so their listeners are there (`ext-ready`).
    webext_bg_up: bool = false,
    /// Messages routed to it before that, in order (`sendToBackground`).
    webext_held: std.ArrayList(Host.HeldMessage) = .empty,

    /// The page's current selection, UTF-8, gpa-owned. Kept because
    /// the client cannot ask the engine for it on demand: CEF's C API
    /// has no clipboard or selection getter, only the
    /// `on_text_selection_changed` push.
    sel_text: []u8 = &.{},
    finding: host_find.State = .{},
    icon: host_icon.State = .{},

    /// A popup the ENGINE opened for `opener_view`, keeping the
    /// `window.opener` relationship the client could never recreate by
    /// opening a tab at the same url.
    page_popup: bool = false,
    opener_view: u32 = 0,
    /// Per-view popup policy override (`popup_policy_set`), or null to
    /// follow the connection default.
    popup_allow: ?bool = null,
    /// The client opens links the user sends elsewhere (`onOpenUrlFromTab`).
    links_out: bool = false,
    /// The last key the client wants back when the page leaves it alone, with
    /// the code the engine names it by.
    key_ask: ?struct { code: c_int, keyval: u32, mods: u32 } = null,
    popup_disposition: u8 = 0,
    /// The page asked for a popup-SHAPED window, so the client can
    /// present it as one rather than as a full-size tab.
    popup_chromeless: bool = false,
    /// A client frame has named this popup, so it is presented
    /// somewhere. Until then the watchdog owns it — a browser nobody
    /// closes HANGS `cef_shutdown`.
    popup_answered: bool = false,
    /// When the popup's browser was claimed, for that watchdog.
    popup_opened_ms: i64 = 0,

    /// The engine's popup WIDGET (a `<select>` dropdown), which OSR
    /// paints as its own `PET_POPUP` buffer: shown flag, position in view
    /// coordinates (`on_popup_size`), physical size and a copy of its
    /// pixels. Only the stream composes it (`cefhost/stream.zig`).
    widget_shown: bool = false,
    widget_x: c_int = 0,
    widget_y: c_int = 0,
    widget_w: u32 = 0,
    widget_h: u32 = 0,
    widget_map: []u8 = &.{},
    /// The page's current cursor, kept whether or not a stream exists so
    /// a stream starts from it (freed in `freeView`).
    cursor: streamsrv.CursorCache = .{},

    /// A browser-action popup: real extension document and ordinary
    /// frame/input path, but no tab/navigation chrome on the client.
    webext_popup: bool = false,
    popup_owner: u32 = 0,
    popup_ext: [extmanifest.MAX_ID_LEN]u8 = @splat(0),
    popup_ext_len: usize = 0,

    /// The background page was spawned AT its `chrome-extension://`
    /// origin, so the engine loads its scripts and nothing is injected.
    ///
    /// A separate flag rather than a test on `url`, because `url` is
    /// fed by `onAddressChange`, which deliberately ignores background
    /// views (they face no client) and so leaves it empty forever.
    webext_origin: bool = false,

    /// CEF frame identifiers seen on this view, in the order seen. The
    /// INDEX is MV2's `frameId`, so the main frame is 0 by construction
    /// (it is always the first frame a view has). CEF's own identifier
    /// is an opaque string and no use to an extension.
    frame_ids: std.ArrayList([]u8) = .empty,

    /// The frame the message being dispatched RIGHT NOW arrived on.
    ///
    /// Set by `onProcessMessage` immediately before `onScriptMessage`
    /// and meaningless outside that call. The whole path is synchronous
    /// and on one thread, so a field carries it; threading a frame id
    /// through every `ext-*` handler's signature would buy nothing and
    /// touch a dozen call sites.
    cur_frame_id: u32 = 0,

    const PoolEntry = struct { ino: u64 = 0, id: u32 = 0, seen: u64 = 0 };

    /// MV2 `frameId` for a CEF frame identifier, minting one on first
    /// sight. Bounded: a page that mints frames forever gets `-1`-style
    /// fallback 0 rather than an unbounded table.
    fn frameIdFor(self: *View, gpa: std.mem.Allocator, ident: []const u8) u32 {
        for (self.frame_ids.items, 0..) |f, i| {
            if (std.mem.eql(u8, f, ident)) return @intCast(i);
        }
        if (self.frame_ids.items.len >= 512) return 0;
        const copy = gpa.dupe(u8, ident) catch return 0;
        self.frame_ids.append(gpa, copy) catch {
            gpa.free(copy);
            return 0;
        };
        return @intCast(self.frame_ids.items.len - 1);
    }

    fn forgetFrames(self: *View, gpa: std.mem.Allocator) void {
        for (self.frame_ids.items) |f| gpa.free(f);
        self.frame_ids.deinit(gpa);
        self.frame_ids = .empty;
    }

    fn stride(self: *const View) u32 {
        return @as(u32, self.pw) * 4;
    }

    /// Stable id for the dma-buf object behind `ino`, minting one on
    /// first sight and evicting the least recently used entry when the
    /// pool table is full (a resize retires a whole generation).
    fn poolId(self: *View, ino: u64, now: u64) u32 {
        var lru: usize = 0;
        for (&self.pool, 0..) |*e, i| {
            if (e.ino == ino and e.id != 0) {
                e.seen = now;
                return e.id;
            }
            if (e.seen < self.pool[lru].seen) lru = i;
        }
        self.next_buf_id +%= 1;
        if (self.next_buf_id == 0) self.next_buf_id = 1;
        self.pool[lru] = .{ .ino = ino, .id = self.next_buf_id, .seen = now };
        return self.next_buf_id;
    }

    fn forgetPool(self: *View) void {
        self.pool = @splat(.{});
    }
};

/// Pool entries tracked per view. Chromium's OSR pool is 2-3 deep; 8
/// leaves room for a resize's overlap without ever growing.
const max_pool = 8;

/// Permission prompts a view may hold at once. A page can legitimately
/// ask for two things at once (notifications on load, geolocation on a
/// click); beyond this the engine's default handling answers, which
/// denies under alloy style.
const max_pending_perms = 4;

/// One permission request whose engine callback is HELD until the
/// client answers with `permission_decision`.
///
/// CEF has two of these and they are not interchangeable: a prompt
/// carries an engine-minted `prompt_id` and a
/// `cef_permission_prompt_callback_t`, while a media (camera/mic)
/// request carries NO id at all and a `cef_media_access_callback_t`
/// whose `cont` takes back the bits it may grant. Media requests
/// therefore get an id minted here, in a disjoint id space (bit 63 set)
/// so the two can never collide on the wire.
pub const PendingPerm = struct {
    id: u64 = 0,
    /// Exactly one of these is non-null while `id != 0`.
    prompt_cb: ?*cef.cef_permission_prompt_callback_t = null,
    media_cb: ?*cef.cef_media_access_callback_t = null,
    /// CEF media bits as asked for, handed back verbatim on an allow.
    media_bits: u32 = 0,

    pub fn busy(self: *const PendingPerm) bool {
        return self.id != 0;
    }
};

/// Bit marking a media-access id as helper-minted; see `PendingPerm`.
pub const media_id_bit: u64 = 1 << 63;

/// Queued messages past which a GPU frame is dropped rather than
/// enqueued — see `Host.postDmabuf`.
pub const max_frame_backlog = 8;

/// The key that types one character (`Host.keystroke`).
pub const Keystroke = struct {
    keysym: u32,
    shift: bool,
    text: [4]u8 = undefined,
    text_len: u8 = 0,
};

/// One in-flight round trip to the injected script.
///
/// Actions are multi-step on purpose: a click first asks the script
/// where the element IS, and the click itself is then synthesized
/// through the ordinary input path so the page sees `isTrusted`.
pub const Pending = struct {
    req: u32,
    kind: Kind,
    /// Client operation id from `sem_request`; 0 for legacy frames.
    client_request: u32 = 0,
    nav_gen: u32 = 0,
    deadline_ms: i64 = 0,
    /// Reissue in the fresh context when the navigation settles.
    rearm: bool = false,
    /// This and every later phase originated from `sem_act_guarded`.
    guarded: bool = false,
    sid: u32 = 0,
    mode: u8 = 0,
    detail: u8 = 0,
    scope: u32 = 0,
    /// Owned copy of a `sem_act` argument (the text to type), or of an
    /// `eval` request's code so a CSP refusal can re-send it spliced.
    arg: []u8 = &.{},
    off: u32 = 0,
    guard: u64 = 0,
    /// Eval-only: the await flag and timeout travel with the code so
    /// the CSP re-send is byte-equivalent, and `eval_retried` makes the
    /// fallback single-shot.
    eval_await: bool = false,
    eval_timeout_ms: u32 = 0,
    eval_retried: bool = false,
    /// Eval-only: the caller's per-string serialization budget
    /// (`SemEval.max_str`, 0 = the page-side default). It travels with
    /// the code for the same reason the two above do — the CSP re-send
    /// must be byte-equivalent, budget included.
    eval_max_str: u32 = 0,
    /// `proto.eval_flag_whole`: `eval_max_str` is then a budget in bytes.
    eval_whole: bool = false,
    /// Nonzero: the action asked for motion replay, from this connection's pack.
    motion_conn: u32 = 0,
    /// A commit after replayed typing: the replay's duration, reported
    /// with `motion = replayed` on the action's result.
    motion_ms: ?u32 = null,
    /// A replayed custom-dropdown pick (`choose_pick`): when its opening
    /// replay began, so the reply's duration covers both clicks.
    motion_t0_us: i64 = 0,

    pub const Kind = enum {
        snapshot,
        /// A `sem_query` of kind `visible` (link hints): answered from
        /// the live tree AFTER the fresh walk this request solicits,
        /// because scrolling moves every rect without one DOM mutation.
        /// `arg` holds the "<vw> <vh>" viewport string.
        hints,
        /// A `sem_query` that arrived before any walk (a view opened
        /// with the first snapshot skipped, then act-by-name): it
        /// solicits one walk and answers from the live tree, without
        /// consuming the base. `mode` is the query kind.
        query,
        review,
        /// A `sem_query` of kind `page` (capability `page-read`): its
        /// JSON answer comes straight from the page.
        page,
        click,
        hover,
        act,
        set_value,
        commit,
        expand,
        read,
        read_ids,
        guarded_act,
        eval,
        /// A custom dropdown was clicked open; waiting for the option's
        /// rect so the pick itself can be a trusted click too.
        choose_pick,
        /// The option was clicked; waiting for what the control reads
        /// as now.
        choose_done,

        /// Whether the request is an ACTION in flight (input is about
        /// to reach the page, or did and is being read back), which no
        /// idle drift may run beside.
        pub fn isAction(self: Kind) bool {
            return switch (self) {
                .snapshot, .hints, .query, .review, .page, .expand, .read, .read_ids, .eval => false,
                .click, .hover, .act, .set_value, .commit, .guarded_act, .choose_pick, .choose_done => true,
            };
        }
    };
};

pub const semantic_request_timeout_ms: i64 = 120_000;

/// How long a download's target decision is HELD for the client before
/// the helper cancels it itself. Generous, because the GUI's answer can
/// be a human in a save dialog; bounded at all, because a client that
/// does not understand the download frames (every client before this
/// wire grew them) otherwise leaves the engine's target determiner
/// waiting forever — the page's download then never lands anywhere and
/// nothing anywhere says so. That was the field failure: a clicked
/// download reported success, a temp file appeared and was reaped, and
/// no error existed on any side.
pub var download_hold_ms: i64 = 300_000;

/// `SKETERM_WEB_DOWNLOAD_HOLD_MS=<n>` shortens the hold so the smoke
/// rig can watch it expire; the operator-facing shape of
/// `wreqReadTimeoutEnv`.
pub fn dlReadHoldEnv() void {
    const v = c.getenv("SKETERM_WEB_DOWNLOAD_HOLD_MS") orelse return;
    const n = std.fmt.parseInt(i64, std.mem.span(v), 10) catch return;
    if (n > 0) download_hold_ms = n;
}

/// The waits a rig shortens to see them end; nobody else sets these.
pub fn waitsReadEnv() void {
    profile_open_wait_ms = envMs("SKETERM_WEB_PROFILE_WAIT_MS", PROFILE_OPEN_WAIT_MS);
    host_hung.hung_ms = envMs("SKETERM_WEB_HUNG_MS", host_hung.HUNG_MS);
    host_fedcm.abandon_grace_ms = envMs("SKETERM_WEB_FEDCM_GRACE_MS", host_fedcm.ABANDON_GRACE_MS);
    const rest = (@import("../motion/replay.zig").DriftClock{}).rest_ms;
    const most: f64 = @floatFromInt(envMs("SKETERM_WEB_DRIFT_REST_MS", @intFromFloat(rest[1])));
    host_motion.drift_rest_ms = .{ @min(rest[0], most), most };
}

fn envMs(name: [*:0]const u8, default: i64) i64 {
    const v = c.getenv(name) orelse return default;
    const n = std.fmt.parseInt(i64, std.mem.span(v), 10) catch return default;
    return if (n > 0) n else default;
}

test "only a rig's environment changes how long a hanging page, a slow profile and a resting pointer wait" {
    waitsReadEnv();
    try std.testing.expectEqual(10_000, profile_open_wait_ms);
    try std.testing.expectEqual(10_000, host_hung.hung_ms);
    try std.testing.expectEqual(3_000, host_fedcm.abandon_grace_ms);
    try std.testing.expectEqual([2]f64{ 900, 4000 }, host_motion.drift_rest_ms);
    _ = c.setenv("SKETERM_WEB_HUNG_MS", "2000", 1);
    _ = c.setenv("SKETERM_WEB_PROFILE_WAIT_MS", "soon", 1);
    _ = c.setenv("SKETERM_WEB_DRIFT_REST_MS", "400", 1);
    defer {
        for ([_][*:0]const u8{ "SKETERM_WEB_HUNG_MS", "SKETERM_WEB_PROFILE_WAIT_MS", "SKETERM_WEB_DRIFT_REST_MS" }) |name| _ = @import("../util/env.zig").unset(name);
        waitsReadEnv();
    }
    waitsReadEnv();
    try std.testing.expectEqual(10_000, profile_open_wait_ms);
    try std.testing.expectEqual(2_000, host_hung.hung_ms);
    try std.testing.expectEqual([2]f64{ 400, 400 }, host_motion.drift_rest_ms);
}

/// How long a `download_start` waits for the engine to offer ITS
/// download before the request is answered as failed. A url the engine
/// declines to download at all (it navigates instead, or refuses the
/// scheme) produces no callback whatsoever, so silence is the only
/// signal there is.
pub const dl_start_wait_ms: i64 = 15_000;
/// How long a routed runtime/tabs.sendMessage may wait for `ext-reply`
/// before the sender's Promise is settled with an error. Same expiry
/// tick as the semantic Pending deadlines (`semanticPump`). A background
/// page that still starts is no reason for it: `host_webext.sendToBackground`.
pub const route_reply_timeout_ms: i64 = 30_000;
pub const stale_reader_msg = "stale reader id: the page changed since web_read; read the page again";

fn semanticResult(comptime T: type) bool {
    return switch (T.tag) {
        .sem_snapshot,
        .sem_act_result,
        .sem_expand_result,
        .sem_query_result,
        .sem_read_result,
        .sem_read_ids_result,
        .sem_eval_result,
        => true,
        else => false,
    };
}

// ---------------------------------------------------------------------
// Host
// ---------------------------------------------------------------------

/// The browser fleet plus its outbound protocol queue.
///
/// A single instance per process, reachable from the C callbacks
/// through `g_host` — CEF handlers take no user-data pointer, and the
/// single-threaded loop makes a global sound here.
/// Multi-client routing seam, provided by the server that owns the
/// connections. The host resolves an owning connection's outbound
/// queue through it; when unset (unit tests, the pre-multi-client
/// single-client shape) every post lands in `Host.out`.
pub const Router = struct {
    ctx: *anyopaque,
    /// Outbox of connection `conn_id`, or null when that connection is
    /// gone — the post is then dropped, exactly like a dead socket.
    route: *const fn (ctx: *anyopaque, conn_id: u32) ?*proto.Outbox,
    /// Live connection count + indexed access, for the rare broadcast
    /// (viewless event with no dispatching connection).
    count: *const fn (ctx: *anyopaque) usize,
    at: *const fn (ctx: *anyopaque, i: usize) ?*proto.Outbox,
    /// Client-namespace view id -> engine-global id for `conn_id`, 0
    /// when invalid. The edge translates every TOP-LEVEL frame; this
    /// exists for the one place a view id hides INSIDE a payload the
    /// edge cannot see — `sem_request`'s wrapped inner frame.
    mapView: *const fn (ctx: *anyopaque, conn_id: u32, id: u32) u32,
};

/// One popup allowed in `on_before_popup` and awaiting its browser.
///
/// Keyed rather than a single slot because several popups can be in
/// flight at once, and matched on the OPENER's cef id: `popup_id`
/// appears on `on_before_popup`/`on_before_popup_aborted` only, never
/// on `on_after_created`, so within one opener the match is FIFO.
const PendingPopup = struct {
    popup_id: c_int = 0,
    opener_cef_id: c_int = 0,
    view: ?*View = null,
    armed_ms: i64 = 0,
};

/// A resolved outbound target: where to post, and the id-window base
/// to subtract so the frame carries the CLIENT's namespace again.
const RouteTo = struct {
    out: *proto.Outbox,
    base: u32,
    /// Non-zero: the receiver is an OBSERVER and knows the view under
    /// this alias id (its own namespace); `view` is replaced with it
    /// instead of window-shifted.
    alias_view: u32 = 0,
};

/// One observer subscription (capability "observe"): connection `conn`
/// sees the view `target` under the engine-global alias id `alias`
/// (in `conn`'s own id window). Frames toward the observer are ALWAYS
/// inline; `dirty` is the damage not yet shipped, the same
/// merge-and-flush backpressure the owner's inline path uses.
pub const Sub = struct {
    conn: u32,
    alias: u32,
    target: u32,
    control: bool,
    /// `view_hide` from the observer: nothing is shipped until its
    /// `view_show`, which re-seeds the whole surface.
    paused: bool = false,
    dirty: frameflow.Damage = .{},
    /// The observer asked for encoded frames (`frame_encode` on the
    /// alias): set, it replaces `dirty` and `frame_inline`.
    enc: ?*frameenc.Stream = null,

    /// Pixels are waiting AND may be sent now.
    pub fn pending(self: *const Sub) bool {
        if (self.enc) |st| return st.ready();
        return self.dirty.pending();
    }

    pub fn deinit(self: *Sub, gpa: std.mem.Allocator) void {
        if (self.enc) |st| {
            st.deinit();
            gpa.destroy(st);
        }
        self.enc = null;
    }
};

/// The proxy every connection of a `--public-only` helper goes through; null in any other. Set by `main` before
/// CEF starts and never changed; `Host.instance_proxy` is its url.
pub var public_proxy: ?*publicproxy.Proxy = null;

/// The languages this helper's pages were promised (`--languages`), and what the engine made of the first.
pub const PageLanguage = struct {
    /// Chromium reads its language from the environment on Linux only.
    pub const supported = builtin.target.os.tag == .linux;

    /// `pagelocale.Locale.languages()`; empty: the engine's own. Set by `main` before CEF starts, like the rest.
    list: []const u8 = "",
    first: []const u8 = "",
    /// Holds the word files `pagelocale.linkWords` made.
    words_dir: []const u8 = "",
    /// The other language the engine was seen to take. Written once, on whichever thread starts that child.
    other_buf: [32]u8 = undefined,
    other_len: std.atomic.Value(u8) = .init(0),
    other_claimed: std.atomic.Value(bool) = .init(false),

    /// Whether a throwaway identity has to be an ordinary profile in a folder that goes with it. In an in-memory
    /// (incognito) one Chromium replaces every list of two languages or more by the first and its own, `nl-BE,nl,en`
    /// by `nl-BE,en-US,en` (`GetIncognitoLanguageList`), so that pages cannot tell people apart by it.
    fn needsFiles(self: *const PageLanguage) bool {
        return std.mem.indexOfScalar(u8, self.list, ',') != null;
    }

    /// Every child is told the language the engine took, `Intl`'s one, and the first child (the network service)
    /// starts before any client is served.
    fn onChildLaunch(_: [*c]cef.cef_browser_process_handler_t, command_line: [*c]cef.cef_command_line_t) callconv(.c) void {
        defer releaseArg(command_line);
        const get = command_line.*.get_switch_value orelse return;
        var key = std.mem.zeroes(cef.cef_string_t);
        defer cef.cef_string_utf16_clear(&key);
        setStr("lang", &key);
        const self = &page_language;
        var buf: [32]u8 = undefined;
        const took = userfreeInto(get(command_line, &key), &buf);
        if (took.len == 0 or std.mem.eql(u8, took, self.first)) return;
        if (self.other_claimed.swap(true, .acq_rel)) return;
        @memcpy(self.other_buf[0..took.len], took);
        self.other_len.store(@intCast(took.len), .release);
    }

    fn other(self: *const PageLanguage) ?[]const u8 {
        const len = self.other_len.load(.acquire);
        return if (len == 0) null else self.other_buf[0..len];
    }
};
pub var page_language: PageLanguage = .{};

/// The engine closes a profile's files in its own time after its last browser.
const THROWAWAY_CLOSE_MS = 5_000;

pub const Host = struct {
    gpa: std.mem.Allocator,
    out: *proto.Outbox,
    /// Multi-client routing; null = single-outbox legacy behaviour.
    router: ?Router = null,
    /// Connection whose inbound frame is being dispatched (0 = none:
    /// a CEF callback, a flush, a drain). Set by the server around
    /// `dispatch`, consumed by `find`'s ownership check, view creation
    /// stamping, and viewless-post routing.
    dispatch_conn: u32 = 0,
    /// The dispatching connection's inline-frame latch, stamped onto
    /// views it creates.
    dispatch_inline: bool = false,
    /// Non-zero while the frame being dispatched named an observer
    /// ALIAS (capability "observe"): the engine-global alias id. `find`
    /// then admits the foreign target and `routeFor` answers the
    /// dispatching observer under that id, so a synchronous reply to
    /// an observer's own request never reaches the owner.
    dispatch_alias: u32 = 0,
    /// Observer subscriptions, and the connections that asked for
    /// page announcements (`observe_enable`).
    subs: std.ArrayList(Sub) = .empty,
    observers: std.ArrayList(u32) = .empty,
    views: std.ArrayList(*View) = .empty,
    /// Destroyed throwaway identities whose folders are still there, oldest first.
    throwaways: std.ArrayList(struct { id: u32, due_ms: i64 }) = .empty,
    /// Per-connection motion packs (capability "motion-replay").
    motion_packs: std.ArrayList(*host_motion.ConnPack) = .empty,
    /// The view a create_browser_sync call is currently building, for
    /// the callbacks CEF fires BEFORE it returns the browser pointer.
    pending: ?*View = null,
    /// Correlated semantic request being dispatched or completed. The
    /// generic `post` wrapper turns only semantic replies into
    /// `sem_result` while this is non-zero.
    active_sem_request: u32 = 0,
    /// Set while a semantic reply that `post` sends is a refusal.
    sem_refusal: proto.SemRefusal = .none,
    /// The view waiting for a browser CEF creates on its own schedule:
    /// `show_dev_tools` returns void and the inspector browser appears
    /// in a later `on_after_created`, so unlike `pending` this cannot
    /// be scoped to one call. It is consulted only for a browser no
    /// view claims by cef id, and cleared the moment one is adopted.
    adopting: ?*View = null,
    /// The US layout behind `physKey`, parsed on first use.
    us_layout: ?xkblayout.Layout = null,
    /// When `adopting` was armed. An engine that answers a
    /// `show_dev_tools` with no browser at all would otherwise leave a
    /// client waiting for a reply that never comes — see `watchdog`.
    adopting_ms: i64 = 0,
    /// Connection-default popup policy, pushed by the client with
    /// `popup_policy_set{view=0}`. BLOCK unless told otherwise, so a
    /// client that never pushes keeps the old cancel-everything
    /// behaviour exactly.
    popup_default: bool = false,
    /// Popups allowed in `on_before_popup` and not yet claimed in
    /// `on_after_created`, keyed by the engine's own popup id and the
    /// opener's cef id. NOT `adopting`, whose docblock explains it
    /// cannot be scoped to one call — several popups can be in flight.
    pending_popups: [8]PendingPopup = @splat(.{}),
    /// Next helper-minted view id (inspectors and page popups). Client
    /// ids come from the client and start at 1; see
    /// `proto.ENGINE_VIEW_BASE`.
    next_engine_view: u32 = proto.ENGINE_VIEW_BASE,
    /// Prints the engine has not finished yet. `path` is owned and is
    /// also the correlation key: CEF's callback hands back the path,
    /// not a request id.
    prints: std.ArrayList(Print) = .empty,
    /// Downloads the engine has told us about (capability "downloads").
    /// Owned by the HOST, not by a view, because the engine's update
    /// callbacks outlive our target decision — but every entry still
    /// names the view it came from, and `dropBrowser` cancels that
    /// view's entries when the browser goes.
    downloads: std.ArrayList(Dl) = .empty,
    /// `download_start` requests whose engine download has not been
    /// offered yet, oldest first — the only join CEF leaves between a
    /// `start_download` call and the item it produces (`dlPendingReq`).
    dl_pending: std.ArrayList(DlPending) = .empty,

    /// Inline frame mode (capability "frames-inline"): paint pixels ride
    /// the protocol socket as `frame_inline` payloads and NO memfd or
    /// dma-buf ever crosses it — the frame family a remote (bridged)
    /// helper must use. Set by the client's `frame_mode` frame or forced
    /// from spawn by `--frames-inline`; buffers allocated while it is on
    /// are anonymous mappings and are never announced.
    inline_mode: bool = false,

    /// Per-tab identity contexts (`context_create`). A view names one by
    /// id; id 0 is the shared default (a null request context) and never
    /// appears here.
    contexts: std.ArrayList(Ctx) = .empty,
    /// In-flight `flush_req` bookkeeping: completions arrive through ONE
    /// anonymous static callback, so each is charged to the OLDEST entry
    /// — conservative (a later flush completing means the stores are at
    /// least as fresh), and per-request state without a per-request CEF
    /// object. Entries with `conn == 0` are the engine's own periodic
    /// flushes: tracked so their completions cannot release a client's
    /// pending answer early, but answered to nobody.
    pending_flushes: std.ArrayList(PendingFlush) = .empty,

    // -- cross-instance cookie sync (capability "cookie-sync") --------
    //
    // Nothing here runs until a connection subscribes: `g_cksync.on` is
    // the IO thread's fast path out of `can_save_cookie`, and an empty
    // `cookie_sync_conns` is the main thread's fast path out of the
    // reconcile. A helper nobody asked to synchronise pays one relaxed
    // atomic load per saved cookie and nothing else.

    /// Connections subscribed via `cookie_sync_enable`. Ids, not
    /// outboxes: a connection can die between subscribing and the next
    /// reconcile, and the router answers null for it then.
    cookie_sync_conns: std.ArrayList(u32) = .empty,
    /// Last-known state of every jar this helper synchronises, keyed by
    /// (context, domain, path, name). The reconcile emits on a DIFF
    /// against it, which is also what makes loop prevention structural:
    /// an applied cookie updates the shadow as part of writing the jar,
    /// so there is no diff left to emit for it.
    cookie_shadow: std.ArrayList(CookieShadow) = .empty,
    /// Monotonic ms of the last reconcile pass.
    cookie_reconcile_ms: i64 = 0,
    /// Reconcile visits outstanding (one per context). A second round
    /// must not start while any of them is still walking, or the same
    /// jar is diffed twice against a shadow one of them is mid-update.
    cookie_reconcile_busy: u32 = 0,
    /// The shadow has never been filled for at least one context. The
    /// FIRST reconcile of a context is SILENT — it learns the jar
    /// rather than replaying every cookie already in it as a change,
    /// the same reason `a11y/webproj.zig`'s first publish is silent.
    cookie_shadow_seeded: std.ArrayList(u32) = .empty,
    /// When a response header or an apply last removed a cookie.
    cookie_removed_ms: i64 = std.math.minInt(i64),

    /// WebExtensions host: the loaded-extension registry, storage and
    /// browser.* dispatch. Content-script injection and background-page
    /// hosting are driven from here through the existing semantic bridge.
    webext: webexthost.Host = undefined,
    /// Next helper-minted view id for a background page. Kept far above
    /// both client ids (from 1) and inspector ids (ENGINE_VIEW_BASE).
    next_bg_view: u32 = webext_bg_view_base,
    /// Cross-frame runtime.sendMessage routing: a content script's
    /// message gets a process-global id here so the background's reply
    /// can find its way home. Bounded — the oldest is dropped.
    webext_replies: std.ArrayList(PendingReply) = .empty,
    webext_next_gid: u32 = 1,
    webext_ports: std.ArrayList(Port) = .empty,
    webext_next_port: u32 = 1,
    /// Extension ids awaiting a `runtime.reload`, performed on the next
    /// poll turn rather than inside the call that asked for it.
    webext_reload: std.ArrayList([]u8) = .empty,
    /// Root cache directory (the `--cache-dir`), under which a persistent
    /// context's own cache dir is minted. Set by the server before `run`.
    profile_dir: []const u8 = "",
    /// This instance's route proxy url ("" = direct), from `--proxy`.
    /// The engine was LAUNCHED on it (`cefargs.appendRoute`), so the
    /// browser itself and every profile have it before they can open a
    /// socket; `install` checks that the engine agrees.
    instance_proxy: []const u8 = "",
    /// `--proxy-decides-addresses`: the instance proxy is a route the
    /// CALLER runs as its egress policy (`webroute.Kind.proxy`), so the
    /// net policy's literal private-address refusal steps aside and the
    /// proxy decides what a page reaches. Every policy installed here
    /// carries it (`Policy.proxy_decides_addresses`).
    proxy_decides_addresses: bool = false,
    pending_media: [proto.MAX_POLICY_VIEWS]proto.ViewEmulation = @splat(.{ .view = 0 }),
    /// `view_screen` reports that named a view before it existed
    /// (capability "view-screen-early"); `registerViewWith` takes one
    /// into its view, so the first document is laid out on it. A slot
    /// with view 0 is free.
    pending_screen: [proto.MAX_POLICY_VIEWS]proto.ViewScreen = @splat(std.mem.zeroes(proto.ViewScreen)),
    next_media_generation: u64 = 0,
    /// Why this instance serves nothing (empty while it serves). Set by
    /// - `install`, on a ROUTED instance whose engine is not on the
    ///   route's proxy, or not on the WebRTC policy that keeps UDP inside
    ///   it: a routed tab that cannot prove its traffic takes the route
    ///   must not load at all;
    /// - `contextCreateWith`, on an untrusted helper whose context
    ///   restrictions did not take effect;
    /// - `intercept.zig`, on any helper, when a network policy fits
    ///   neither its table nor the list of refused views;
    /// - `refuseOtherLanguage`, on a helper started with `--languages`.
    /// From then on no context, browser, background page or fetch is
    /// created, every new view is refused with this sentence, and every
    /// client is told at its handshake (`ev_route_refused`). A view that
    /// is already open keeps running. Static text or `route_refusal_buf`.
    route_refusal: []const u8 = "",
    route_refusal_buf: [256]u8 = undefined,
    /// The Wayland presenter (capability "presenter"): every presentable
    /// view is mirrored as a toplevel on the session hub. Null when the
    /// helper was not started as a session client, or once it disarmed.
    presenter: ?*presenter.Presenter = null,
    /// Pushed per-view streams (capability "web-stream"), and the
    /// directory their sockets are created in (the helper socket's).
    streams: std.ArrayList(*streamsrv.Stream) = .empty,
    stream_dir: []const u8 = "",
    /// Set while `streamPump` services the streams; defers reaping.
    stream_busy: bool = false,

    /// User content (capability "userscripts"): the enabled userscript
    /// and userstyle sets, replaced whole by `us_script_set` /
    /// `us_style_set` and injected per navigation in `onLoadStart`
    /// (see `injectUserContent` for the timing/world limitations).
    /// Each set owns ONE arena so a replace frees the old set whole
    /// without invalidating the other's slices.
    us_script_arena: ?std.heap.ArenaAllocator = null,
    us_scripts: std.ArrayList(ScriptRec) = .empty,
    /// GM_setValue storage (see `gmvalues.zig`).
    gm_values: gmvalues.Values = undefined,
    us_style_arena: ?std.heap.ArenaAllocator = null,
    us_styles: std.ArrayList(StyleRec) = .empty,

    /// Client-loaded extra filter-list paths (owned), remembered so a
    /// subscription reconcile's reload cannot silently drop them.
    intercept_extra: std.ArrayList([]const u8) = .empty,

    /// Host-owned subscription state and URLRequests. CEF owns a
    /// separate transferred client reference for each live request.
    filter_sub_urls: std.ArrayList([]u8) = .empty,
    filter_fetches: std.ArrayList(*FilterFetch) = .empty,
    filter_sub_hours: u32 = 0,
    filter_sub_serial: u32 = 0,
    filter_sub_active: u16 = 0,
    filter_sub_fetched: u16 = 0,
    filter_sub_updated: u16 = 0,
    filter_sub_failed: u16 = 0,
    filter_sub_pending: u16 = 0,
    filter_sub_reload: bool = false,
    filter_sub_batch_open: bool = false,
    filter_sub_stopping: bool = false,
    filter_sub_next_ms: i64 = std.math.maxInt(i64),

    pub const ScriptRec = struct {
        id: u32,
        meta: userscript.Meta,
        source: []const u8,
        /// Random per `us_script_set`: what a `us-call` must present.
        /// The id alone is guessable by any page.
        cap: [32]u8 = @splat('0'),
        /// `gmvalues.keyFor(@namespace, @name)`.
        key: [16]u8 = @splat('0'),
    };
    pub const StyleRec = struct {
        id: u32,
        /// "" = every page; otherwise the host and its subdomains.
        host: []const u8,
        css: []const u8,
    };
    /// The command of a routed message, and the `PendingReply.gid` its
    /// sender waits on; null for a Port's traffic.
    pub const HeldMessage = struct { gid: ?u32, json: []u8 };

    /// One extension-API Promise parked on somebody else's answer.
    ///
    /// The two kinds are the same problem with different recipients — a
    /// `runtime`/`tabs.sendMessage` waiting for another FRAME's
    /// `ext-reply`, and a `browserAction.openPopup` waiting for the
    /// GUI's `webext_open_popup_result` — so they share one table, one
    /// abandon sweep and one expiry pass. They were separate once, and
    /// the copy without the deadline could park a Promise forever when
    /// the correlated reply simply never arrived.
    pub const PendingReply = struct {
        kind: Kind,
        /// Correlation id minted here: the `gid` in the `ext-message`
        /// command, or the `req` on the `webext_open_popup` frame.
        gid: u32,
        /// The view whose JS is waiting, and the request id it waits on.
        origin_view: u32,
        origin_req: u32,
        /// The view expected to produce the answer.
        reply_view: u32,
        ext: []u8,
        deadline_ms: i64,

        pub const Kind = enum {
            message,
            popup,
            /// `tabs.executeScript` / `insertCSS` / `removeCSS`: the
            /// target frame answers with `ext-exec-result`.
            exec,

            /// What the waiting Promise is rejected with when its
            /// recipient goes away.
            pub fn gone(self: Kind) []const u8 {
                return switch (self) {
                    .message => "message recipient is gone",
                    .popup => "popup target is gone",
                    .exec => "the tab's document went away before the script ran",
                };
            }

            /// ... and when it simply never answers.
            pub fn expired(self: Kind) []const u8 {
                return switch (self) {
                    .message => "message recipient did not reply",
                    .popup => "native popup was never acknowledged",
                    .exec => "the script did not run (it may not have compiled)",
                };
            }
        };
    };

    /// One `runtime.connect` Port, from the browser process's point of
    /// view: two views and the extension they belong to.
    ///
    /// The browser process mints the id because it is the only side that
    /// can see both ends. Frames key their own Port objects on the same
    /// id, so a message needs no translation — just "send it to the
    /// other view".
    pub const Port = struct {
        gid: u32,
        ext: []u8,
        a_view: u32,
        b_view: u32,

        pub fn peerOf(self: *const Port, view: u32) u32 {
            if (self.a_view == view) return self.b_view;
            if (self.b_view == view) return self.a_view;
            return 0;
        }
    };

    /// One `print_pdf` in flight. `path` is the client's (the answer's
    /// correlation key); `staged`, when set, is where the engine really
    /// writes.
    const Print = struct {
        view: u32,
        path: []u8,
        staged: ?[:0]u8 = null,

        pub fn target(self: *const Print) []const u8 {
            return if (self.staged) |s| s else self.path;
        }

        pub fn deinit(self: *Print, gpa: std.mem.Allocator, unlink_staged: bool) void {
            if (self.staged) |s| {
                if (unlink_staged) _ = c.unlink(s.ptr);
                gpa.free(s);
            }
            gpa.free(self.path);
        }
    };

    /// One engine download. `before_cb` is the HELD target decision
    /// (`ev_download_offer`'s other half); `item_cb` is the latest
    /// cancel handle the engine offered, kept so a `download_cancel`
    /// (or a dying view) can abort the transfer. Both references are
    /// owned and released exactly once, same discipline as `cert_cb`.
    pub const Dl = struct {
        id: u32,
        view: u32,
        /// The `download_start.req` this download answers; 0 when the
        /// page started it by itself.
        req: u32 = 0,
        /// When the offer was posted, so an offer nobody ever answers
        /// is cancelled rather than held for the life of the helper
        /// (`download_hold_ms`).
        offered_ms: i64 = 0,
        before_cb: ?*cef.cef_before_download_callback_t = null,
        item_cb: ?*cef.cef_download_item_callback_t = null,
        /// The offer was posted (an entry can exist earlier: the engine
        /// reports progress before `on_before_download`).
        offered: bool = false,
        /// The client answered with a path; progress frames flow.
        decided: bool = false,
        cancel_requested: bool = false,
        received: u64 = 0,
        total: u64 = 0,
        done: bool = false,
        failed: bool = false,
        interrupt_reason: i32 = 0,
        /// Where a download the CLIENT fetches lands (`DownloadDecide.stage`).
        stage: @import("download.zig").Stage = .{},
        /// Counters moved since the last flush (the intercept_status
        /// coalescing pattern: one frame per poll iteration at most).
        dirty: bool = false,
        /// Throwaway path a CANCELLED offer was continued into (see
        /// `cancelDl`: the engine's held target callback must always
        /// run, or shutdown hangs on the download manager). Unlinked
        /// when the entry is dropped.
        trash: [128:0]u8 = @splat(0),
        trash_len: usize = 0,

        pub fn terminal(self: *const Dl) bool {
            return self.done or self.failed;
        }

        pub fn dropTrash(self: *Dl, gpa: std.mem.Allocator) void {
            // A completed stage the client was told about is the client's.
            if (self.done and !self.cancel_requested) self.stage.release(gpa) else self.stage.discard(gpa);
            if (self.trash_len == 0) return;
            self.trash[self.trash_len] = 0;
            _ = c.unlink(@ptrCast(&self.trash));
            self.trash_len = 0;
        }

        pub fn releaseCbs(self: *Dl) void {
            if (self.before_cb) |cb| release(&cb.base);
            self.before_cb = null;
            if (self.item_cb) |cb| release(&cb.base);
            self.item_cb = null;
        }
    };

    /// A live identity context: our owned reference to the engine's
    /// request context, keyed by the client's id.
    pub const Ctx = struct {
        id: u32,
        rc: *cef.cef_request_context_t,
        ephemeral: bool,
        /// A saved profile the engine is still reading from disk
        /// (`profileOpening`).
        opening: bool = false,
        /// Creating connection (multi-client), 0 without a router.
        owner: u32 = 0,
        /// Untrusted mode: the one view this context was dedicated to; never released, so a jar is never reused.
        claimed_view: u32 = 0,
    };

    const PendingFlush = struct { token: u32, conn: u32, outstanding: u32 };

    /// One asked-for download waiting for the engine to offer it.
    const DlPending = struct { view: u32, req: u32, at_ms: i64 };

    pub fn init(gpa: std.mem.Allocator, out: *proto.Outbox) Host {
        return .{ .gpa = gpa, .out = out, .webext = webexthost.Host.init(gpa), .gm_values = gmvalues.Values.init(gpa) };
    }

    pub fn deinit(self: *Host) void {
        self.streamCloseAll();
        self.destroyAll();
        self.motionDeinit();
        // After every view is gone: a teardown can still release held keys.
        if (self.us_layout) |*l| l.deinit(self.gpa);
        self.us_layout = null;
        if (self.presenter) |p| {
            p.deinit();
            self.presenter = null;
        }
        self.views.deinit(self.gpa);
        self.throwaways.deinit(self.gpa);
        for (self.subs.items) |*s| s.deinit(self.gpa);
        self.subs.deinit(self.gpa);
        self.observers.deinit(self.gpa);
        self.webext.deinit();
        self.gm_values.deinit();
        for (self.webext_replies.items) |r| self.gpa.free(r.ext);
        self.webext_replies.deinit(self.gpa);
        for (self.webext_ports.items) |p| self.gpa.free(p.ext);
        self.webext_ports.deinit(self.gpa);
        for (self.webext_reload.items) |p| self.gpa.free(p);
        self.webext_reload.deinit(self.gpa);
        extorigins.clear();
        // Nobody will fetch a staged print that never finished.
        for (self.prints.items) |*p| p.deinit(self.gpa, true);
        self.prints.deinit(self.gpa);
        // destroyAll's dropBrowser sweep already cancelled and freed
        // per-view entries; whatever is left never named a live view.
        for (self.downloads.items) |*d| {
            d.releaseCbs();
            d.cancel_requested = true;
            d.dropTrash(self.gpa);
        }
        self.downloads.deinit(self.gpa);
        self.dl_pending.deinit(self.gpa);
        for (self.contexts.items) |ctx| release(&ctx.rc.base.base);
        self.contexts.deinit(self.gpa);
        self.pending_flushes.deinit(self.gpa);
        self.cookie_sync_conns.deinit(self.gpa);
        for (self.cookie_shadow.items) |*sh| sh.free(self.gpa);
        self.cookie_shadow.deinit(self.gpa);
        self.cookie_shadow_seeded.deinit(self.gpa);
        self.us_scripts.deinit(self.gpa);
        if (self.us_script_arena) |*a| a.deinit();
        self.us_styles.deinit(self.gpa);
        if (self.us_style_arena) |*a| a.deinit();
        filterSubAbandon(self);
        for (self.intercept_extra.items) |p| self.gpa.free(p);
        self.intercept_extra.deinit(self.gpa);
        for (self.filter_sub_urls.items) |u| self.gpa.free(u);
        self.filter_sub_urls.deinit(self.gpa);
        self.filter_fetches.deinit(self.gpa);
        if (g_host == self) g_host = null;
    }

    pub fn lookupContext(self: *Host, id: u32) ?*cef.cef_request_context_t {
        if (id == 0) return null;
        for (self.contexts.items) |ctx| {
            if (ctx.id == id) return ctx.rc;
        }
        return null;
    }

    /// Whether `id` names a saved profile the engine has not opened yet.
    ///
    /// CEF opens a profile with a cache path asynchronously and refuses
    /// every browser in it until `on_request_context_initialized`. That
    /// takes milliseconds or, on a loaded machine, seconds. A profile
    /// whose helper was killed opened in the same way and refused nothing
    /// afterwards, and neither did the default profile (0), which is not
    /// in `contexts` (what was measured: "A saved profile opens when" in
    /// `docs/internals/web.md`). The server keeps a view's creation
    /// back meanwhile (`Conn.parked`); one that reaches the host all the
    /// same is refused by name, never handed to an engine that would
    /// answer it with a bare null.
    pub fn profileOpening(self: *const Host, id: u32) bool {
        for (self.contexts.items) |ctx| {
            if (ctx.id == id) return ctx.opening;
        }
        return false;
    }

    /// The engine finished opening `rc`'s profile.
    fn profileOpened(self: *Host, rc: *cef.cef_request_context_t) void {
        for (self.contexts.items) |*ctx| {
            if (ctx.opening and sameRequestContext(ctx.rc, rc)) ctx.opening = false;
        }
    }

    /// The request context a view's browser must be created in.
    ///
    /// A NULL context means CEF's GLOBAL one -- no proxy, the shared
    /// cookie jar -- so a view that asked for a container and whose
    /// container is gone must REFUSE, never fall back. The container may
    /// carry the SOCKS egress the page's traffic is supposed to leave
    /// by, and a silent fall back to direct traffic is exactly the
    /// privacy failure the create-time check was added to remove. Every
    /// browser creation for a client view resolves its context here.
    ///
    /// The returned reference is ADD-REF'd: `create_browser_sync` wraps
    /// the pointer with `CefRequestContextCToCpp::Wrap`, which TAKES
    /// ownership (CEF's CToCpp wrappers transfer, they never add), so
    /// handing it the registry's own reference freed the context after
    /// the FIRST browser and the second view in the same container
    /// crashed the helper on a freed vtable. Callers pass the result
    /// straight to a create_browser call and must not release it.
    ///
    /// Call it ONLY where the reference is about to be handed to such a
    /// call; a pre-flight refusal wants `requireContext`, which answers
    /// the same question without minting a reference nobody consumes.
    pub fn contextForSpawn(self: *Host, v: *const View) SpawnRefusal!?*cef.cef_request_context_t {
        try self.requireContext(v);
        if (v.context == 0) return null;
        const rc = self.lookupContext(v.context).?;
        if (rc.base.base.add_ref) |add| add(&rc.base.base);
        return rc;
    }

    const SpawnRefusal = error{ ContextGone, RouteRefused };

    /// `contextForSpawn`'s refusal without its reference: this instance
    /// still serves its route, and the container a view names still
    /// exists (or it never named one).
    ///
    /// Untrusted mode also CLAIMS the context for `v`: a fresh context is
    /// ephemeral and dedicated to exactly one view for its whole life,
    /// so a second view (or a destroyed view's successor) can never
    /// inherit another hostile page's jar.
    pub fn requireContext(self: *Host, v: *const View) SpawnRefusal!void {
        self.refuseOtherLanguage();
        if (self.route_refusal.len != 0) return error.RouteRefused;
        if (untrusted.enabled) {
            if (!host_icpt.untrustedPolicyPresent(v.id) or v.context == 0) return error.RouteRefused;
            var fresh = false;
            for (self.contexts.items) |*ctx| if (ctx.id == v.context) {
                if (ctx.ephemeral and (ctx.claimed_view == 0 or ctx.claimed_view == v.id)) {
                    ctx.claimed_view = v.id;
                    fresh = true;
                }
            };
            if (!fresh) return error.RouteRefused;
        }
        if (v.context == 0) return;
        if (self.lookupContext(v.context) == null) return error.ContextGone;
    }

    /// Mint a per-tab identity context (its own cookie jar / cache). It
    /// needs no routing: every profile takes the instance's route from
    /// the engine's command line, a saved one that opens later too. An
    /// ephemeral context gets an EMPTY cache path — CEF's in-memory
    /// incognito store, wiped with the context, so nothing has to be
    /// scrubbed off disk.
    pub fn contextCreate(self: *Host, req: proto.ContextCreate) void {
        return self.contextCreateWith(req, &system_context_create_ops);
    }

    fn contextCreateWith(self: *Host, req: proto.ContextCreate, ops: *const ContextCreateOps) void {
        if (req.id == 0 or self.lookupContext(req.id) != null) return;
        // A refused helper opens no context, whatever refused it
        // (`route_refusal`): a profile can load by itself (a service
        // worker), and every view asked for in it is refused anyway.
        if (self.route_refusal.len != 0) return;
        if (untrusted.enabled and req.ephemeral == 0) return;

        var settings = std.mem.zeroes(cef.cef_request_context_settings_t);
        settings.size = @sizeOf(cef.cef_request_context_settings_t);
        // Persistent context: a distinct cache dir under the profile
        // dir, keyed by the sanitized name so cookies follow a named
        // container across helper restarts. Ephemeral leaves it empty.
        //
        // It must be an IMMEDIATE child of `root_cache_path`. CEF's
        // chrome runtime resolves a context cache_path through Chrome's
        // ProfileManager, which only accepts a profile directory whose
        // parent IS the user-data dir; a nested `contexts/<key>` was
        // refused with "Cannot create profile at path" (an ERROR log,
        // no failure return), and every container silently ran without
        // its own profile.
        var path_buf: [1024]u8 = undefined;
        var name_buf: [256]u8 = undefined;
        if (req.ephemeral == 0 and self.profile_dir.len != 0) {
            const dir_key = sanitizeContextName(req.name, self.ownerCtxId(req.id), &name_buf);
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ self.profile_dir, dir_key }) catch return;
            setStr(path, &settings.cache_path);
        } else if (page_language.needsFiles()) {
            const path = self.throwawayDir(req.id, &path_buf) orelse return;
            pathz.removeTree(path);
            setStr(path, &settings.cache_path);
        }
        defer cef.cef_string_utf16_clear(&settings.cache_path);

        const rc: *cef.cef_request_context_t = ops.create(ops.ctx, &settings) orelse return;
        if (untrusted.enabled and !untrusted.configureContext(rc)) {
            release(&rc.base.base);
            self.refuseRoute("untrusted context restrictions were not effective");
            return;
        }

        // The global registration does not reach this context.
        registerExtSchemeOn(rc);

        self.contexts.append(self.gpa, .{
            .id = req.id,
            .rc = rc,
            .ephemeral = req.ephemeral != 0,
            // The engine posts its answer, so it cannot have come yet.
            .opening = settings.cache_path.length != 0,
            // A persisted context (id below the partition line) is
            // ENGINE-GLOBAL: its id came from the one profile store
            // this engine serves, other connections may name it to
            // share the live session, and owner 0 keeps `dropConn`
            // from destroying it when its first publisher leaves.
            .owner = if (req.ephemeral == 0 and req.id < proto.EPHEMERAL_CTX_BASE)
                0
            else
                self.dispatch_conn,
        }) catch {
            release(&rc.base.base);
            return;
        };
    }

    fn createRequestContextSystem(
        _: ?*anyopaque,
        settings: *const cef.cef_request_context_settings_t,
    ) ?*cef.cef_request_context_t {
        return cef.cef_request_context_create_context(settings, if (untrusted.enabled) untrusted.contextHandler() else &context_resource_handler);
    }

    /// The id the OWNING CLIENT minted for an engine-global context id.
    ///
    /// Persisted ids now cross the wire untranslated (the shared
    /// namespace), so this is normally the identity — but it stays as
    /// the belt for any windowed id reaching a jar path: the persistent
    /// jar directory is named by the id the STORE persisted
    /// (`profile-<name>-<id>`, reconstructed from directory names), and
    /// keying it on a window-shifted id would move a named profile's
    /// cookies into a fresh, empty jar and leave the old one an orphan
    /// the store then sweeps away.
    fn ownerCtxId(self: *const Host, id: u32) u32 {
        const base = self.dispatch_conn *| proto.CONN_ID_WINDOW;
        return if (id >= base) id - base else id;
    }

    /// Drop our reference to a context. Live browsers on it keep their
    /// own references, so their pages survive; no NEW view may name the
    /// id afterwards. An ephemeral (in-memory) context's storage is
    /// released once the last reference goes.
    pub fn contextDestroy(self: *Host, id: u32) void {
        for (self.contexts.items, 0..) |ctx, i| {
            if (ctx.id != id) continue;
            release(&ctx.rc.base.base);
            if (ctx.ephemeral and page_language.needsFiles())
                self.throwaways.append(self.gpa, .{ .id = id, .due_ms = nowMs() + THROWAWAY_CLOSE_MS }) catch {};
            _ = self.contexts.swapRemove(i);
            // Its jar died with it: keeping shadow entries would make
            // the next reconcile of a REUSED id emit deletions for
            // cookies nothing ever had.
            self.cookieSyncForgetContext(id);
            return;
        }
    }

    /// A throwaway identity's folder (`PageLanguage.needsFiles`), a child of the root like every profile's.
    fn throwawayDir(self: *const Host, id: u32, buf: []u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}/throwaway-{d}", .{ self.profile_dir, id }) catch null;
    }

    /// Delete the folders of throwaway identities that are gone. What one still writes afterwards goes with the
    /// browser's whole folder.
    pub fn sweepThrowaways(self: *Host, now_ms: i64) void {
        while (self.throwaways.items.len != 0 and self.throwaways.items[0].due_ms <= now_ms) {
            const gone = self.throwaways.orderedRemove(0);
            var buf: [1024]u8 = undefined;
            if (self.throwawayDir(gone.id, &buf)) |dir| pathz.removeTree(dir);
        }
    }

    /// Publish this host to the CEF callbacks and build the handler set.
    pub fn install(self: *Host) void {
        g_host = self;
        installHandlers();
        if (self.instance_proxy.len != 0) {
            const browser: ?*cef.cef_preference_manager_t = cef.cef_preference_manager_get_global();
            defer if (browser) |b| release(&b.base);
            const global: ?*cef.cef_request_context_t = cef.cef_request_context_get_global_context();
            defer if (global) |g| release(&g.base.base);
            if (routeMismatch(browser, if (global) |g| &g.base else null, self.instance_proxy)) |why| self.refuseRoute(why);
        }
    }

    /// Stop serving (`route_refusal`) when the engine took another language than `PageLanguage.first`: its pages'
    /// scripts would contradict the header they were asked for with.
    pub fn refuseOtherLanguage(self: *Host) void {
        if (self.route_refusal.len != 0) return;
        const other = page_language.other() orelse return;
        self.route_refusal = std.fmt.bufPrint(
            &self.route_refusal_buf,
            "this browser serves nothing, because its engine does not know the language '{s}' by that name (it took '{s}') and scripts would contradict the Accept-Language header",
            .{ page_language.first, other },
        ) catch "this browser serves nothing, because the engine took another language than its pages were to have";
        std.debug.print("sketerm-web: {s}\n", .{self.route_refusal});
    }

    /// Stop serving: see `route_refusal`. Idempotent; the first reason
    /// is the one clients are told.
    fn refuseRoute(self: *Host, why: []const u8) void {
        if (self.route_refusal.len != 0) return;
        self.route_refusal = std.fmt.bufPrint(
            &self.route_refusal_buf,
            "this route's browser serves nothing, because {s} (it fails closed rather than browse outside the route)",
            .{why},
        ) catch "this route's browser serves nothing (it fails closed rather than browse outside the route)";
        std.debug.print("sketerm-web: {s}\n", .{self.route_refusal});
    }

    pub const streamOpen = host_stream.streamOpen;
    pub const streamFollowPopup = host_stream.streamFollowPopup;
    pub const StreamEncoded = host_stream.Encoded;
    pub const streamClose = host_stream.streamClose;
    pub const streamPump = host_stream.streamPump;
    pub const streamPollFds = host_stream.streamPollFds;
    pub const streamCloseAll = host_stream.streamCloseAll;
    pub const presenterStart = host_obs.presenterStart;
    pub const presenterActive = host_obs.presenterActive;
    pub const presenterFd = host_obs.presenterFd;
    pub const presenterWantsWrite = host_obs.presenterWantsWrite;
    pub const presenterPump = host_obs.presenterPump;
    pub const aliasOf = host_obs.aliasOf;
    pub const isObserver = host_obs.isObserver;
    pub const aliasWire = host_obs.aliasWire;
    pub const observerOut = host_obs.observerOut;
    pub const announceTo = host_obs.announceTo;
    pub const observeEnable = host_obs.observeEnable;
    pub const observeViewPresent = host_obs.observeViewPresent;
    pub const observeViewGone = host_obs.observeViewGone;
    pub const postObserveState = host_obs.postObserveState;
    pub const observeSubscribe = host_obs.observeSubscribe;
    pub const seedObserver = host_obs.seedObserver;
    pub const observeControl = host_obs.observeControl;
    pub const observeUnsubscribe = host_obs.observeUnsubscribe;
    pub const observePause = host_obs.observePause;
    pub const observeGeometry = host_obs.observeGeometry;
    pub const observeDropConn = host_obs.observeDropConn;
    pub const observeDamage = host_obs.observeDamage;
    pub const flushSub = host_obs.flushSub;
    pub const flushObservers = host_obs.flushObservers;
    pub const presentPaint = host_obs.presentPaint;
    pub const presentTitle = host_obs.presentTitle;

    /// View lookup, and the multi-client ownership chokepoint: while a
    /// connection's frame is being dispatched, another connection's
    /// view does not exist. Regular ids cannot cross namespaces (the
    /// server's window arithmetic keeps them apart); this check is the
    /// belt for engine-minted ids (inspectors and page popups), which
    /// pass the edge untranslated.
    ///
    /// A client frame naming a page popup is also what marks it
    /// ANSWERED: the popup is now presented somewhere, so the watchdog
    /// stops owning it and it may outlive its opener.
    pub fn find(self: *Host, id: u32) ?*View {
        const v = self.findAny(id) orelse return null;
        // An observer's frame arrives with its alias already resolved
        // to the target by the server edge, which also applied the
        // lease gate; `dispatch_alias` is the proof that this foreign
        // view is the one it subscribed to.
        if (self.dispatch_alias != 0) {
            if (self.aliasOf(self.dispatch_conn, self.dispatch_alias)) |sub| {
                if (sub.target == v.id) return v;
            }
            return null;
        }
        if (self.dispatch_conn != 0 and v.owner != 0 and v.owner != self.dispatch_conn) return null;
        if (self.dispatch_conn != 0 and v.page_popup) v.popup_answered = true;
        return v;
    }

    /// Lookup without the ownership check — for the host's own routing
    /// and cleanup, never for dispatching a client's frame.
    pub fn findAny(self: *Host, id: u32) ?*View {
        for (self.views.items) |v| {
            if (v.id == id) return v;
        }
        return null;
    }

    fn findCef(self: *Host, cef_id: c_int) ?*View {
        for (self.views.items) |v| {
            if (v.cef_id == cef_id) return v;
        }
        return null;
    }

    pub fn viewCount(self: *const Host) usize {
        return self.views.items.len;
    }

    /// `view_screen`: the real geometry the page reads as `screen.*`,
    /// `outer*` and `screenX/Y`. A change reaches the engine as a screen
    /// info change (which also re-sends the window rect to the renderer)
    /// plus a resize, since the view's own origin may have moved. With
    /// `hold_early`, a report naming a view that does not exist yet is
    /// held until it is created; a view another client owns is ignored.
    pub fn setScreen(self: *Host, req: proto.ViewScreen, hold_early: bool) !void {
        if (!req.valid()) return error.InvalidScreen;
        const v = self.find(req.view) orelse {
            if (hold_early and req.view != 0 and self.findAny(req.view) == null) try self.holdScreen(req);
            return;
        };
        if (v.screen) |s| if (std.meta.eql(s, req)) return;
        v.screen = req;
        if (v.discarded) return;
        withHost(v, struct {
            fn f(host: *cef.cef_browser_host_t) void {
                if (host.notify_screen_info_changed) |ns| ns(host);
                if (host.was_resized) |wr| wr(host);
            }
        }.f);
    }

    fn holdScreen(self: *Host, req: proto.ViewScreen) !void {
        for (&self.pending_screen) |*slot| if (slot.view == req.view) {
            slot.* = req;
            return;
        };
        for (&self.pending_screen) |*slot| if (slot.view == 0) {
            slot.* = req;
            return;
        };
        return error.TooManyPendingScreens;
    }

    /// Drop every pre-create record (`pending_media`, `pending_screen`)
    /// naming a view id in `lo..hi`, inclusive.
    fn dropPending(self: *Host, lo: u32, hi: u32) void {
        for (&self.pending_media) |*slot| if (slot.view != 0 and slot.view >= lo and slot.view <= hi) {
            slot.* = .{ .view = 0 };
        };
        for (&self.pending_screen) |*slot| if (slot.view != 0 and slot.view >= lo and slot.view <= hi) {
            slot.view = 0;
        };
    }

    /// The desktop turned dark or light. A page hears it over DevTools, which
    /// leaves out its frames of other sites; those have the scheme the engine
    /// started with.
    pub fn setDesktopScheme(self: *Host, dark: bool) void {
        if (dark == desktop_dark) return;
        desktop_dark = dark;
        for (self.views.items) |v| applyDesktopScheme(v);
    }

    /// Nobody waits for the answer: a page that hangs keeps its colours. A
    /// scheme the client asked this page to have goes before the desktop's.
    fn applyDesktopScheme(v: *View) void {
        const browser = v.browser orelse return;
        if (v.windowed or v.media.color_scheme != 0) return;
        _ = emulation.apply(browser, .{
            .view = v.id,
            .color_scheme = if (desktop_dark) 2 else 1,
            .reduced_motion = v.media.reduced_motion,
        });
    }

    pub fn setEmulation(self: *Host, req: proto.ViewEmulation) !void {
        if (!req.valid()) return error.InvalidEmulation;
        if (self.find(req.view)) |v| {
            const merged = emulation.merge(v.media, req);
            const media_changed = merged.color_scheme != v.media.color_scheme or merged.reduced_motion != v.media.reduced_motion or merged.scrollbars != v.media.scrollbars;
            v.media = merged;
            if (req.scale_x1000 != 0) self.resizeView(.{
                .view = v.id,
                .w = v.w,
                .h = v.h,
                .scale_x1000 = merged.scale_x1000,
            }) catch {
                self.failView(v.id, "could not apply emulated device scale");
                return;
            };
            if (media_changed and v.browser != null) self.submitEmulation(v) catch {
                self.failView(v.id, "could not register or submit media emulation");
            };
            return;
        }
        for (&self.pending_media) |*slot| {
            if (slot.view == req.view) {
                slot.* = emulation.merge(slot.*, req);
                return;
            }
        }
        for (&self.pending_media) |*slot| {
            if (slot.view == 0) {
                slot.* = req;
                return;
            }
        }
        return error.TooManyEmulatedViews;
    }

    fn submitEmulation(self: *Host, v: *View) !void {
        if (!emulation.hasMedia(v.media)) return;
        const browser = v.browser orelse return error.EmulationRefused;
        const session = self.devtoolsFor(v) catch return error.EmulationRefused;
        if (v.media_ack == null) v.media_ack = .{ .view = v.id, .generation = v.media_generation, .browser_id = v.cef_id };
        if (!v.media_ack.?.submit(session, browser, v.media, nowMs())) return error.EmulationRefused;
    }

    /// The view's DevTools session, registered on first use.
    pub fn devtoolsFor(self: *Host, v: *View) !*devtools_session.Session {
        if (v.devtools) |s| return s;
        const browser = v.browser orelse return error.DevToolsRefused;
        v.devtools = try devtools_session.Session.create(self.gpa, browser, v.id);
        return v.devtools.?;
    }

    pub const perfReq = host_perf.perfReq;
    pub const frameRepaint = host_repaint.request;
    pub const engineFacts = host_facts.request;

    /// Post while ownership still exists, then retire only this view.
    pub fn failView(self: *Host, id: u32, reason: []const u8) void {
        const context = if (self.findAny(id)) |v| v.context else 0;
        self.post(proto.EvViewCreateFailed{ .view = id, .context = context, .reason = reason });
        if (self.findAny(id)) |v| {
            self.clearInitialUrl(v);
            if (v.media_ack) |*m| m.active = false;
        }
        self.destroyView(id);
    }

    /// Create a windowless browser showing a blank document.
    pub fn createView(self: *Host, req: proto.ViewCreate) !void {
        return self.createViewAt(req, "");
    }

    /// Requested media overrides are acknowledged before the initial URL is loaded.
    pub fn createViewUrl(self: *Host, req: proto.ViewCreateUrl) !void {
        if (req.flags & proto.ViewCreateUrl.FLAG_NO_REDIRECT != 0 and req.view != 0 and self.find(req.view) == null) {
            // Held in the view's intercept slot BEFORE the browser
            // exists, so its very first redirect is already refused;
            // a full table refuses the view rather than follow.
            if (!host_icpt.refuseRedirects(self.gpa, req.view)) {
                self.post(proto.EvViewCreateFailed{ .view = req.view, .context = req.context, .reason = "the intercept table is full; a view that must not follow redirects cannot be held" });
                return;
            }
        }
        return self.createViewFull(.{
            .view = req.view,
            .w = req.w,
            .h = req.h,
            .scale_x1000 = req.scale_x1000,
            .context = req.context,
            .max_fps = req.max_fps,
        }, req.url, &system_browser_spawn_ops, .{ .background = req.flags & proto.ViewCreateUrl.FLAG_BACKGROUND != 0 });
    }

    /// What a creation sets beyond the `ViewCreate` geometry.
    const CreateOpts = struct { background: bool = false };

    /// Create a windowless browser for `id`. A duplicate id is ignored
    /// (view ids are client-allocated and never reused). An empty
    /// `initial_url` means a blank document.
    fn createViewAt(self: *Host, req: proto.ViewCreate, initial_url: []const u8) !void {
        return self.createViewAtWith(req, initial_url, &system_browser_spawn_ops);
    }

    fn createViewAtWith(self: *Host, req: proto.ViewCreate, initial_url: []const u8, ops: *const BrowserSpawnOps) !void {
        return self.createViewFull(req, initial_url, ops, .{});
    }

    fn createViewFull(self: *Host, req: proto.ViewCreate, initial_url: []const u8, ops: *const BrowserSpawnOps, opts: CreateOpts) !void {
        if (req.view == 0 or self.find(req.view) != null) return;
        if (req.max_fps > proto.MAX_VIEW_FPS) {
            self.post(proto.EvViewCreateFailed{ .view = req.view, .context = req.context, .reason = "frame rate exceeds the CEF cap" });
            return;
        }
        if (self.route_refusal.len != 0) {
            self.post(proto.EvViewCreateFailed{ .view = req.view, .context = req.context, .reason = self.route_refusal });
            return;
        }
        if (req.context != 0 and self.lookupContext(req.context) == null) {
            self.post(proto.EvViewCreateFailed{
                .view = req.view,
                .context = req.context,
                .reason = "requested browser context does not exist",
            });
            return;
        }
        if (self.profileOpening(req.context)) {
            self.post(proto.EvViewCreateFailed{ .view = req.view, .context = req.context, .reason = profile_opening_msg });
            return;
        }
        if (host_icpt.policyRefusedView(req.view)) {
            self.post(proto.EvViewCreateFailed{ .view = req.view, .context = req.context, .reason = "network policy table is full; this view was refused its policy" });
            return;
        }
        if (untrusted.enabled and (!host_icpt.untrustedPolicyPresent(req.view) or req.context == 0)) {
            self.post(proto.EvViewCreateFailed{ .view = req.view, .context = req.context, .reason = "untrusted view requires an installed untrusted policy and fresh context" });
            return;
        }
        const v = try self.registerViewWith(req, opts);
        // registerView transferred ownership to Host.views. From here on
        // every failure leaves cleanup to that owner, never to spawnBrowser.
        errdefer self.destroyView(v.id);
        // A refusal by the engine is a DESCRIBED failure, never a cut
        // connection. It is not retried: the one passing refusal ever
        // seen was that of a profile still opening (`profileOpening`).
        const refused = initial_url.len > 0 and host_icpt.noFirstPage(v.id, initial_url);
        self.spawnBrowserWith(v, if (refused) "" else initial_url, ops) catch |err| switch (err) {
            error.BrowserCreateFailed => {
                std.debug.print("sketerm-web: browser create failed for view {d} (context {d})\n", .{ v.id, v.context });
                return self.failView(v.id, "the engine could not create a browser");
            },
            error.EmulationRefused => return self.failView(v.id, "could not register or submit media emulation before initial navigation"),
            else => return err,
        };
        if (refused) _ = self.refuseNavigation(v, .{ .url = initial_url, .by = .client });
        self.observeViewPresent(v);
    }

    /// Construct a view and transfer ownership only after it is in the list.
    fn registerView(self: *Host, req: proto.ViewCreate) !*View {
        return self.registerViewWith(req, .{});
    }

    fn registerViewWith(self: *Host, req: proto.ViewCreate, opts: CreateOpts) !*View {
        const v = try self.gpa.create(View);
        errdefer self.gpa.destroy(v);
        const scale: u16 = if (req.scale_x1000 == 0) 1000 else req.scale_x1000;
        const lw = @max(req.w, 1);
        const lh = @max(req.h, 1);
        v.* = .{
            .id = req.view,
            .owner = self.dispatch_conn,
            .inline_view = self.dispatch_inline,
            .w = lw,
            .h = lh,
            .scale_x1000 = scale,
            .pw = physicalOf(lw, scale),
            .ph = physicalOf(lh, scale),
            .context = req.context,
            .sem = semantic.View.init(self.gpa),
            .max_fps = req.max_fps,
            .background = opts.background,
        };
        for (&self.pending_media) |*slot| {
            if (slot.view == req.view) {
                v.media = slot.*;
                slot.* = .{ .view = 0 };
                if (v.media.scale_x1000 != 0) {
                    v.scale_x1000 = v.media.scale_x1000;
                    v.pw = physicalOf(lw, v.scale_x1000);
                    v.ph = physicalOf(lh, v.scale_x1000);
                }
                break;
            }
        }
        for (&self.pending_screen) |*slot| if (slot.view == req.view) {
            v.screen = slot.*;
            slot.view = 0;
            break;
        };
        errdefer v.sem.deinit();
        try self.views.append(self.gpa, v);
        return v;
    }

    /// Mint the next helper-owned view id. One counter for inspectors
    /// and popups alike, so the two can never collide.
    fn nextEngineView(self: *Host) u32 {
        self.next_engine_view +%= 1;
        if (self.next_engine_view < proto.ENGINE_VIEW_BASE) self.next_engine_view = proto.ENGINE_VIEW_BASE + 1;
        return self.next_engine_view;
    }

    /// Make `pv` a page popup of `opener`, with what it must share with it.
    fn inheritOpener(pv: *View, opener: *const View) void {
        // `registerView` derives these from dispatch state, which is
        // zero inside a CEF callback. An owner of 0 also disables the
        // cross-client ownership guard in `find`, so a popup must
        // inherit the opener's.
        pv.owner = opener.owner;
        pv.inline_view = opener.inline_view;
        pv.page_popup = true;
        pv.opener_view = opener.id;
        pv.popup_allow = opener.popup_allow;
        pv.links_out = opener.links_out;
        // Its page can open a file chooser before any client asks for
        // the watch, and one nobody intercepts stalls the page.
        pv.upload.watch = opener.upload.watch;
    }

    /// Prepare a REAL popup for the engine to create.
    ///
    /// Runs inside `on_before_popup`, which must answer synchronously,
    /// so everything here is bookkeeping plus writing the window info;
    /// the browser itself arrives later in `on_after_created`.
    /// @return false when the popup could not be prepared, leaving the
    /// caller to fall back to cancelling and telling the client.
    fn openPopupFor(
        self: *Host,
        opener: *View,
        popup_id: c_int,
        window_info: [*c]cef.cef_window_info_t,
        features: [*c]const cef.cef_popup_features_t,
        d: proto.Disposition,
        user_gesture: c_int,
        url: []const u8,
        frame_name: []const u8,
    ) bool {
        const slot = self.freePopupSlot() orelse return false;
        var w = opener.w;
        var h = opener.h;
        var chromeless = false;
        if (features != null) {
            if (features.*.widthSet != 0 and features.*.width > 0) w = @intCast(@min(features.*.width, 32767));
            if (features.*.heightSet != 0 and features.*.height > 0) h = @intCast(@min(features.*.height, 32767));
            chromeless = features.*.isPopup != 0;
        }
        const pv = self.registerView(.{
            .view = self.nextEngineView(),
            .w = w,
            .h = h,
            .scale_x1000 = opener.scale_x1000,
            // Bookkeeping only: CEF gives a popup its opener's request
            // context itself, and `on_before_popup` has no out-param
            // for one.
            .context = opener.context,
            .max_fps = opener.max_fps,
        }) catch return false;
        inheritOpener(pv, opener);
        pv.popup_disposition = @intFromEnum(d);
        pv.popup_chromeless = chromeless;
        _ = user_gesture;
        _ = url;
        _ = frame_name;
        // Inherit the opener's shield and enforced policy: without a
        // slot of its own the popup's requests FAIL OPEN, because the
        // whole policy block sits behind `if (slot)`.
        host_icpt.inheritPopupPolicy(self.gpa, pv.id, opener.id) catch {
            self.destroyView(pv.id);
            return false;
        };
        window_info.* = windowlessInfo();
        slot.* = .{
            .popup_id = popup_id,
            .opener_cef_id = opener.cef_id,
            .view = pv,
            .armed_ms = nowMs(),
        };
        return true;
    }

    /// Open a page popup the ENGINE asked for outside `on_before_popup`, at `url`, announced and presented as
    /// any page popup is. It has no `window.opener`: the engine opened it, not a script.
    /// @return the popup's view id, or 0 when it could not be opened.
    pub fn openEnginePopup(self: *Host, opener: *View, url: []const u8, w: u16, h: u16) u32 {
        const pv = self.registerView(.{
            .view = self.nextEngineView(),
            .w = @min(w, opener.w),
            .h = @min(h, opener.h),
            .scale_x1000 = opener.scale_x1000,
            .context = opener.context,
            .max_fps = opener.max_fps,
        }) catch return 0;
        inheritOpener(pv, opener);
        pv.popup_disposition = @intFromEnum(proto.Disposition.popup);
        pv.popup_chromeless = true;
        const id = pv.id;
        host_icpt.inheritPopupPolicy(self.gpa, id, opener.id) catch {
            self.destroyView(id);
            return 0;
        };
        // The id goes out before the frame buffer `spawnBrowser` announces, as in `claimPopupBrowser`.
        self.announcePagePopup(pv, url) catch {
            self.destroyView(id);
            return 0;
        };
        self.spawnBrowser(pv, url) catch |err| {
            logLine("engine popup for view {d}: {s}", .{ opener.id, @errorName(err) });
            self.destroyView(id);
            return 0;
        };
        pv.popup_opened_ms = nowMs();
        self.observeViewPresent(pv);
        self.streamFollowPopup(pv);
        return id;
    }

    /// Tell the opener's owner that page popup `v` exists, with the policy it inherited.
    fn announcePagePopup(self: *Host, v: *View, url: []const u8) !void {
        const policy = try host_icpt.popupPolicySnapshot(self.gpa, v.id);
        defer self.gpa.free(policy.bytes);
        self.post(proto.EvPagePopup{
            .owner_view = v.opener_view,
            .popup_view = v.id,
            .state = proto.page_popup_opened,
            .disposition = v.popup_disposition,
            .user_gesture = 1,
            .chromeless = if (v.popup_chromeless) 1 else 0,
            .w = v.w,
            .h = v.h,
            .url = url,
            .frame_name = "",
            .policy = .{ .s = policy.bytes },
            .block_ads = policy.block_ads,
        });
        // Earlier dirty-accounting pushes can precede adoption and be
        // ignored; send a current snapshot after announcing the view.
        self.post(host_icpt.netPolicyFrame(v.id));
    }

    fn freePopupSlot(self: *Host) ?*PendingPopup {
        for (&self.pending_popups) |*p| {
            if (p.view == null) return p;
        }
        return null;
    }

    /// Claim the pending record for a popup that has arrived or been
    /// aborted. `popup_id` is not passed to `on_after_created`, so a
    /// zero id matches the oldest pending popup of that opener.
    fn takePendingPopup(self: *Host, popup_id: c_int, opener_cef_id: c_int) ?*View {
        var best: ?*PendingPopup = null;
        for (&self.pending_popups) |*p| {
            const v = p.view orelse continue;
            if (p.opener_cef_id != opener_cef_id) continue;
            if (popup_id != 0 and p.popup_id != popup_id) continue;
            _ = v;
            if (best == null or p.armed_ms < best.?.armed_ms) best = p;
        }
        const hit = best orelse return null;
        const v = hit.view.?;
        hit.* = .{};
        return v;
    }

    /// Register the inspector view for `src`.
    ///
    /// Through `registerView`/`destroyView` like every other view, so
    /// `Host.views` stays the single owner: this used to append by hand
    /// and unwind with `views.pop()`, which drops whatever a
    /// `swapRemove` moved into the last slot rather than the view it
    /// meant.
    fn registerDevtoolsView(self: *Host, src: *View) !*View {
        const v = try self.registerView(.{
            .view = self.nextEngineView(),
            // The client resizes it the moment its surface is laid out;
            // this is only what the first layout happens at.
            .w = src.w,
            .h = src.h,
            .scale_x1000 = src.scale_x1000,
            // The inspector is engine UI, never a container's page.
            .context = 0,
        });
        v.devtools_of = src.id;
        src.devtools_view = v.id;
        return v;
    }

    /// Give an EXISTING view record a windowless browser at
    /// `initial_url`, plus the frame buffer that makes it visible.
    ///
    /// Both the first creation and a post-discard revival come through
    /// here, which is what makes a revived view identical to a fresh one
    /// in everything but its id: same window info, same per-browser
    /// opaque background, same zoom-carried scale, same buffer
    /// announcement. The caller owns the view record throughout and
    /// decides whether a failure destroys it or leaves it discarded.
    fn spawnBrowser(self: *Host, v: *View, initial_url: []const u8) !void {
        return self.spawnBrowserWith(v, initial_url, &system_browser_spawn_ops);
    }

    fn spawnBrowserWith(self: *Host, v: *View, initial_url: []const u8, ops: *const BrowserSpawnOps) !void {
        // Refuse BEFORE the engine is asked: a vanished container must
        // never resolve to the global context. This covers the revival
        // of a discarded view, whose container can be destroyed while it
        // holds no browser at all. The reference the engine consumes is
        // minted by `createBrowserSystem`; taking one here as well leaked
        // it per spawn, and an ephemeral context that never reaches zero
        // never wipes its in-memory jar.
        try self.requireContext(v);
        const deferred = emulation.hasMedia(v.media);
        if (deferred) {
            v.initial_url = self.gpa.dupe(u8, if (initial_url.len != 0) initial_url else "about:blank") catch return error.EmulationRefused;
            v.initial_submitted = false;
            v.initial_live = false;
            v.nav_loading = true;
        }
        errdefer self.clearInitialUrl(v);
        const browser = ops.create_browser(ops.ctx, self, v, if (deferred) "" else initial_url) orelse return error.BrowserCreateFailed;
        v.browser = browser;
        v.cef_id = browserInt(browser, "get_identifier");
        self.next_media_generation +%= 1;
        v.media_generation = self.next_media_generation;
        interceptRegister(self.gpa, v.id, v.cef_id);
        try self.submitEmulation(v);
        if (desktop_dark != started_dark) applyDesktopScheme(v);
        applyZoom(v);
        // A revived (or freshly created) browser knows nothing of the
        // client's earlier `a11y_enable`; re-apply it. ALWAYS, including
        // the off case: leaving the engine at STATE_DEFAULT lets it turn
        // accessibility on by ITSELF whenever the platform looks like it
        // wants it (an at-spi bus on the session, i.e. every GNOME/KDE
        // desktop with toolkit-accessibility set). The whole a11y block
        // is opt-in per view — a view that never asked must not have the
        // engine's AX machinery running behind the client's back.
        applyA11yState(v);
        try self.allocBufferWith(v, ops);
        if (deferred) self.postNavState(v);
    }

    fn createBrowserSystem(_: ?*anyopaque, self: *Host, v: *View, initial_url: []const u8) ?*cef.cef_browser_t {
        var winfo = windowlessInfo();
        var bsettings = windowlessSettings(v);

        var url = std.mem.zeroes(cef.cef_string_t);
        setStr(if (initial_url.len != 0) initial_url else "about:blank", &url);
        defer cef.cef_string_utf16_clear(&url);

        self.pending = v;
        defer self.pending = null;
        const browser = cef.cef_browser_host_create_browser_sync(
            &winfo,
            &client,
            &url,
            &bsettings,
            null,
            self.contextForSpawn(v) catch return null,
        );
        return browser;
    }

    fn createMemfdSystem(_: ?*anyopaque) ?c_int {
        // Darwin has no memfd_create; `platform.anonFileFd` is the one
        // place that difference lives (shm_open + immediate unlink
        // there). Size 0 means "create, do not size": a macOS shm object
        // accepts ftruncate EXACTLY ONCE, and `truncateSystem` needs
        // that one call to set the view's real dimensions. Sizing it to
        // 0 here instead cost the whole browser — the second ftruncate
        // returned EINVAL, the frame buffer stayed empty and the helper
        // gave up the socket right after the handshake.
        if (builtin.target.os.tag == .macos) {
            const fd = platform.anonFileFd(0);
            return if (fd >= 0) fd else null;
        }
        const fd = memfd_create("sketerm-web-view", MFD_CLOEXEC);
        return if (fd >= 0) fd else null;
    }

    fn truncateSystem(_: ?*anyopaque, fd: c_int, size: usize) bool {
        return c.ftruncate(fd, @intCast(size)) == 0;
    }

    fn mapSystem(_: ?*anyopaque, size: usize, shared: bool, fd: c_int) ?FrameMap {
        const flags = if (shared) c.MAP_SHARED else c.MAP_PRIVATE | c.MAP_ANONYMOUS;
        const addr = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, flags, fd, 0);
        if (addr == c.MAP_FAILED) return null;
        const bytes: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(addr));
        return bytes[0..size];
    }

    fn announceBufferSystem(_: ?*anyopaque, self: *Host, v: *View, fd: c_int) !void {
        const r = self.routeFor(v.id) orelse return error.OwnerGone;
        try r.out.post(toClientIds(proto.FrameBuffer{
            .view = v.id,
            .buf_id = v.buf_id,
            .w = v.pw,
            .h = v.ph,
            .stride = v.stride(),
        }, r.base), fd);
    }

    /// Enumerated exits for everything that could wait on `id` forever.
    ///
    /// Held webRequests (a page whose requests are held, or a background
    /// page that was going to answer them), runtime.connect Ports (the
    /// surviving peer must get onDisconnect), routed sendMessage slots
    /// and openPopup waits all resolve here; EVERY path that removes a
    /// view from the table must run these sweeps.
    fn abandonViewWaiters(self: *Host, id: u32) void {
        wreqAbandonView(id);
        self.portsAbandonView(id);
        self.repliesAbandonView(id);
    }

    pub fn destroyView(self: *Host, id: u32) void {
        self.retireView(id, .{});
    }

    const Retirement = struct {
        close_browser: bool = true,
        reason: []const u8 = "the owner destroyed the view",
        notify_popup: bool = true,
    };

    /// Retire every view-owned resource without re-closing a browser already in its close callback.
    pub fn retireView(self: *Host, id: u32, opts: Retirement) void {
        self.dropPending(id, id);
        self.abandonViewWaiters(id);
        // Its stream ends while the record exists, so the stream
        // client's held keys and buttons are released into the page.
        if (!opts.close_browser) host_stream.streamBrowserGone(self, id);
        host_stream.streamDropView(self, id);
        // A page owns every browser-action popup it opened. Close those
        // first so no floating extension page survives its toolbar.
        while (self.popupForOwner(id)) |popup| self.destroyView(popup.id);
        // A page popup the client never claimed belongs to nobody once
        // its opener goes, and a browser nobody closes hangs
        // `cef_shutdown`. An ANSWERED popup is the user's own tab and
        // outlives its opener, as it does in every browser.
        while (self.unansweredPopupOf(id)) |popup| self.destroyView(popup.id);
        // Drop any record still armed for a popup of this view: the
        // browser will never arrive to claim it.
        for (&self.pending_popups) |*p| {
            const pv = p.view orelse continue;
            if (pv.id == id or pv.opener_view == id) p.* = .{};
        }
        for (self.views.items, 0..) |v, i| {
            if (v.id != id) continue;
            _ = self.views.swapRemove(i);
            self.observeViewGone(v, opts.reason);
            // An inspector outliving its target inspects nothing and
            // has no client surface left to close it, so it goes too;
            // an inspector being closed simply frees its target's slot.
            const inspector = v.devtools_view;
            if (v.devtools_of != 0) {
                if (self.findAny(v.devtools_of)) |src| src.devtools_view = 0;
            }
            if (self.adopting == v) self.adopting = null;
            if (self.pending == v) self.pending = null;
            if (opts.notify_popup and v.page_popup) self.post(proto.EvPagePopup{
                .owner_view = v.opener_view,
                .popup_view = v.id,
                .state = proto.page_popup_closed,
                .disposition = v.popup_disposition,
                .user_gesture = 0,
                .chromeless = if (v.popup_chromeless) 1 else 0,
                .w = v.w,
                .h = v.h,
                .url = "",
                .frame_name = "",
            });
            if (opts.notify_popup and v.webext_popup) self.post(proto.EvWebextPopup{
                .owner_view = v.popup_owner,
                .popup_view = v.id,
                .state = proto.webext_popup_closed,
                .detail = "",
            });
            self.freeView(v, opts.close_browser);
            if (inspector != 0) self.destroyView(inspector);
            return;
        }
        // Policy ACK failures can destroy a reserved id before any browser exists.
        interceptUnregister(self.gpa, id);
    }

    /// A page popup of `owner` that no client frame has named yet.
    fn unansweredPopupOf(self: *Host, owner: u32) ?*View {
        for (self.views.items) |v| {
            if (v.page_popup and !v.popup_answered and v.opener_view == owner) return v;
        }
        return null;
    }

    pub fn popupForOwner(self: *Host, owner: u32) ?*View {
        for (self.views.items) |v| {
            if (v.webext_popup and v.popup_owner == owner) return v;
        }
        return null;
    }

    /// Bind a popup browser CEF just created to the View armed for it
    /// in `on_before_popup`.
    ///
    /// Runs the SPAWN sequence rather than `adoptBrowser`: that one
    /// registers no intercept slot, re-applies no a11y state, and
    /// hardwires an `ev_devtools_view` answer.
    /// @return true when the callback's browser reference was kept.
    fn claimPopupBrowser(self: *Host, b: *cef.cef_browser_t) bool {
        const opener_cef = browserHostInt(b, "get_opener_identifier");
        const v = self.takePendingPopup(0, opener_cef) orelse return false;
        v.browser = b;
        v.cef_id = browserInt(b, "get_identifier");
        // The engine may refuse windowless rendering, as it does for
        // DevTools. A windowed popup has no frames to present, so close
        // it and let the client open its own openerless tab instead of
        // showing a blank pane.
        if (!isWindowless(v)) {
            self.post(proto.EvPopupRequest{
                .view = v.opener_view,
                .url = "",
                .disposition = v.popup_disposition,
                .user_gesture = 1,
            });
            self.destroyView(v.id);
            return true;
        }
        v.popup_opened_ms = nowMs();
        interceptRegister(self.gpa, v.id, v.cef_id);
        applyZoom(v);
        applyA11yState(v);
        // THE ID GOES OUT FIRST, before the frame buffer: a client
        // drops a `frame_buffer` for a view it has never heard of and
        // then waits for a repaint only a geometry change produces.
        self.announcePagePopup(v, if (v.url.len != 0) v.url else "") catch {
            self.destroyView(v.id);
            return true;
        };
        // The popup is already announced; without a buffer it never paints.
        self.allocBuffer(v) catch |err| logLine("popup view {d}: frame buffer allocation failed ({s}); it cannot paint", .{ v.id, @errorName(err) });
        self.observeViewPresent(v);
        self.streamFollowPopup(v);
        return true;
    }

    pub fn destroyAll(self: *Host) void {
        self.adopting = null;
        while (self.views.items.len != 0) self.destroyView(self.views.items[self.views.items.len - 1].id);
    }

    /// One connection is gone: destroy ITS views and contexts, leave
    /// everyone else's alone. The engine keeps running for the clients
    /// that remain; the last connection leaving is the server's cue to
    /// exit through the ordinary destroyAll + drain path — the ONLY
    /// path that reaches `cef_shutdown`, which is what flushes a
    /// persistent profile's cookie jar to disk.
    pub fn dropConn(self: *Host, conn_id: u32) void {
        if (conn_id == 0) return;
        self.cookieSyncDropConn(conn_id);
        self.motionDropConn(conn_id);
        self.observeDropConn(conn_id);
        // Its tabs leave with it, as onRemoved, or an extension keeps
        // per-tab state for a window that no longer exists.
        if (self.webext.tabs.dropOwner(self.gpa, conn_id)) |gone| {
            defer self.gpa.free(gone);
            for (gone) |id| {
                self.postTabRemoved(id);
                for (self.webext.exts.items) |*e| e.action.removeTab(self.gpa, id);
            }
        } else |_| {}
        // destroyView mutates the list (and closes popup/inspector
        // dependents itself), so collect ids first and re-check each.
        while (true) {
            var target: u32 = 0;
            for (self.views.items) |v| {
                if (v.owner == conn_id) {
                    target = v.id;
                    break;
                }
            }
            if (target == 0) break;
            self.destroyView(target);
        }
        while (true) {
            var ctx_id: u32 = 0;
            for (self.contexts.items) |ctx| {
                // Persisted contexts carry owner 0 (engine-global, the
                // shared-profile namespace) and survive any one
                // client's exit; the engine's own teardown releases
                // them, and that exit path (`cef_shutdown`) is what
                // flushes their jars.
                if (ctx.owner == conn_id) {
                    ctx_id = ctx.id;
                    break;
                }
            }
            if (ctx_id == 0) break;
            self.contextDestroy(ctx_id);
        }
        // Bare policy slots: `net_policy_set` before `view_create`
        // reserves a slot the view sweep above cannot see (no view
        // exists). Without this, a client that policied ids it never
        // opened would pin slots from the shared MAX_POLICY_VIEWS pool
        // until engine exit.
        const base = conn_id *| proto.CONN_ID_WINDOW;
        self.dropPending(base, base +| (proto.CONN_ID_WINDOW - 1));
        var slot_ids: [proto.MAX_POLICY_VIEWS]u32 = undefined;
        var n: usize = 0;
        {
            host_icpt.g_int.acquire();
            defer host_icpt.g_int.release();
            for (&host_icpt.g_int.slots) |*s| {
                if (!s.used) continue;
                if (s.view_id < base or s.view_id >= base + proto.CONN_ID_WINDOW) continue;
                slot_ids[n] = s.view_id;
                n += 1;
            }
        }
        for (slot_ids[0..n]) |vid| {
            if (self.findAny(vid) != null) continue;
            interceptUnregister(self.gpa, vid);
        }
    }

    /// `view_discard`: destroy the browser, keep the view.
    ///
    /// The record — id, logical geometry, scale, fps cap, USER ZOOM and
    /// the address in `v.url` — survives; the browser, its render
    /// process, the frame buffer and the whole semantic shadow tree do
    /// not. The revival therefore re-applies the zoom itself
    /// (`spawnBrowser` -> `applyZoom`) and the client never re-sends
    /// one, unlike the helper-restart path where the record is gone
    /// too. Sending this for a view that is already discarded (or
    /// unknown) does nothing.
    pub fn discardView(self: *Host, id: u32) void {
        const v = self.find(id) orelse return;
        if (v.discarded) return;
        // A revival goes through `create_browser_sync`, which makes a
        // fresh TOP-LEVEL browser — silently re-breaking the opener
        // relationship this popup exists for.
        if (v.page_popup or host_dl.hasActiveDownloads(self, id)) {
            v.discard_remap = true;
            return;
        }
        if (v.initial_url != null and !v.initial_live) {
            self.failView(id, "view discarded before initial media emulation navigation completed");
            return;
        }
        // A live media change still awaiting its ACK is kept in `v.media`
        // and resubmitted by the revival; a navigation deferred behind it
        // becomes the address the view comes back at.
        if (v.initial_url) |url| {
            self.setUrl(v, url);
            self.clearInitialUrl(v);
        }
        host_past.keep(self, v);
        self.dropBrowser(v, true);
        v.discarded = true;
        // The engine is gone, so nothing may be asked of it: hidden is
        // what keeps the watchdog and every paint path off this view
        // until it is revived.
        v.hidden = true;
    }

    /// Bring a discarded view's browser back at the address it held.
    ///
    /// The client is told nothing: the id, the geometry and the scale
    /// are the ones it already knows, and the only thing it observes is
    /// a fresh `frame_buffer` plus the load of the same url — i.e. a
    /// reload. Where it can go back to is kept beside the engine
    /// (`cefhost/pasthost.zig`).
    fn reviveView(self: *Host, v: *View, ops: *const BrowserSpawnOps) void {
        if (!v.discarded) return;
        // `spawnBrowser` can reach `setUrl` through an address-change
        // callback fired inside create_browser_sync, which would free
        // the very slice it is loading; the copy costs one url.
        const url = self.gpa.dupe(u8, v.url) catch return;
        defer self.gpa.free(url);
        self.reviveAtWith(v, url, ops);
    }

    /// Revive a discarded view AT `url` — the same single document a
    /// fresh `view_create_url` produces, which is why a navigation into
    /// a discarded view does not first load the address it had.
    fn reviveAt(self: *Host, v: *View, url: []const u8) void {
        return self.reviveAtWith(v, url, &system_browser_spawn_ops);
    }

    fn reviveAtWith(self: *Host, v: *View, url: []const u8, ops: *const BrowserSpawnOps) void {
        const id = v.id;
        v.discarded = false;
        v.hidden = false;
        self.spawnBrowserWith(v, url, ops) catch |err| {
            // Browser creation used to leave the retained record
            // discarded, while a later frame-buffer failure destroyed it.
            // Keep that distinction while making this owner perform both.
            // A vanished container joins the first group: the record is
            // worth keeping (the client still knows the id) and the page
            // must not come back on the global context.
            if (err == error.EmulationRefused) {
                self.failView(id, "could not restore media emulation before navigation");
            } else if (err == error.BrowserCreateFailed or err == error.ContextGone or err == error.RouteRefused) {
                v.discarded = true;
            } else {
                self.destroyView(id);
            }
        };
    }

    /// The view a SHOW/navigation/input frame names, revived first if it
    /// was discarded — those frames are exactly the ones that mean
    /// "somebody is using this page again". Null when the id is unknown
    /// or the revival failed, which every caller treats as "ignore".
    pub fn findWake(self: *Host, id: u32) ?*View {
        return self.findWakeWith(id, &system_browser_spawn_ops);
    }

    fn findWakeWith(self: *Host, id: u32, ops: *const BrowserSpawnOps) ?*View {
        var v = self.find(id) orelse return null;
        if (v.discarded) {
            self.reviveView(v, ops);
            // A failed revival is `reviveAt`'s to own, and everything but
            // `BrowserCreateFailed` DESTROYS the record, so the pointer
            // is re-established from the table rather than dereferenced
            // again. Reading `v.discarded` off freed memory returned the
            // dangling view to callers that then wrote through it.
            v = self.find(id) orelse return null;
        }
        if (v.discarded) return null;
        if (!self.restoreDiscardedBuffer(v, ops)) return null;
        return v;
    }

    fn restoreDiscardedBuffer(self: *Host, v: *View, ops: *const BrowserSpawnOps) bool {
        if (!v.discard_remap) return true;
        // A discard has no ACK on the legacy wire: even when the browser
        // stays alive, the client dropped its mapping and dma-buf pool.
        v.forgetPool();
        self.allocBufferWith(v, ops) catch {
            self.failView(v.id, "could not restore the frame buffer after a refused discard");
            return false;
        };
        return true;
    }

    // -- devtools ------------------------------------------------------

    /// Open the engine's inspector for a view, AS ANOTHER VIEW.
    ///
    /// `show_dev_tools` with a windowless `cef_window_info_t` and our
    /// own client makes the inspector an ordinary OSR browser: it
    /// paints through the same `on_paint`/`on_accelerated_paint`, takes
    /// the same input frames, and is closed with `view_destroy`. That
    /// is the whole reason no remote debugging PORT is involved.
    ///
    /// The browser does NOT exist when this returns — CEF creates it on
    /// its own schedule and announces it in `on_after_created`, which
    /// is where the view is finished and `ev_devtools_view` is posted.
    /// Every path answers exactly once, so a client can always wait for
    /// one reply.
    pub fn devtoolsShow(self: *Host, req: proto.DevToolsShow) !void {
        const src = self.find(req.view) orelse {
            self.post(proto.EvDevToolsView{ .view = req.view, .devtools = 0, .reason = "no such view" });
            return;
        };
        var point = cef.cef_point_t{ .x = 0, .y = 0 };
        const inspect = req.x != 0 or req.y != 0;
        if (inspect) {
            const pt = viewPoint(src, req.x, req.y);
            point = .{ .x = pt.x, .y = pt.y };
        }
        const at: [*c]const cef.cef_point_t = if (inspect) &point else null;
        // Already open: the client gets the id it has, not a second
        // inspector for the same page — or, for the engine-window
        // fallback, the same "no view, it is a window" answer.
        if (src.devtools_view != 0) {
            if (self.find(src.devtools_view)) |dev| {
                if (dev.windowed) {
                    focusDevTools(src, at);
                    self.post(proto.EvDevToolsView{ .view = req.view, .devtools = 0, .reason = "windowed" });
                } else {
                    self.post(proto.EvDevToolsView{ .view = req.view, .devtools = src.devtools_view, .reason = "" });
                }
                return;
            }
            src.devtools_view = 0;
        }
        const host = browserHost(src) orelse {
            self.post(proto.EvDevToolsView{ .view = req.view, .devtools = 0, .reason = "no browser" });
            return;
        };
        defer release(&host.base);
        const show = host.show_dev_tools orelse {
            self.post(proto.EvDevToolsView{ .view = req.view, .devtools = 0, .reason = "unsupported" });
            return;
        };
        // An inspector this helper does NOT track as a view: the
        // engine-window fallback below already gave this page one.
        // `show_dev_tools` then only FOCUSES it and creates no browser,
        // so nothing would ever announce it — answer here instead, and
        // let the call through so the focus still happens.
        const has = if (host.has_dev_tools) |f| f(host) != 0 else false;
        if (has) {
            show(host, null, null, null, at);
            self.post(proto.EvDevToolsView{ .view = req.view, .devtools = 0, .reason = "windowed" });
            return;
        }

        const v = try self.registerDevtoolsView(src);
        errdefer self.destroyView(v.id);

        var winfo = windowlessInfo();
        var bsettings = windowlessSettings(v);
        self.adopting = v;
        self.adopting_ms = nowMs();
        show(host, &winfo, &client, &bsettings, at);
    }

    /// Finish an inspector view once CEF hands over its browser, and
    /// tell the client which view id it may drive. Called from
    /// `on_after_created` for a browser no view claims.
    fn adoptBrowser(self: *Host, v: *View, browser: *cef.cef_browser_t) void {
        self.adopting = null;
        // `on_after_created`'s browser arrives with a reference the
        // callback OWNS (libcef wraps every argument with a reference for
        // the receiver); adopting keeps that reference as `v.browser`, the
        // same one `create_browser_sync` returns on the other path, and
        // `freeView` releases it either way.
        v.browser = browser;
        v.cef_id = browserInt(browser, "get_identifier");
        // DID THE ENGINE HONOUR THE WINDOWLESS REQUEST?
        //
        // MEASURED (CEF 151.3.16, the Arch `cef` package and the pinned
        // upstream build alike): it does NOT. `show_dev_tools` with a
        // windowless `cef_window_info_t` logs "Windowless rendering is
        // not supported for this DevTools window" from
        // chrome_browser_delegate.cc and creates an ORDINARY WINDOWED
        // DevTools browser instead — `is_window_rendering_disabled()`
        // on it answers 0. Nothing in the window info moves that:
        // runtime_style is already ALLOY (what `SetAsWindowless` sets)
        // and the inspected browser is itself windowless.
        //
        // The window it made is real, working DevTools, so it is LEFT
        // OPEN and the client is told there is no VIEW to present
        // (`devtools = 0` plus the reason). The client turns that into
        // "DevTools opened in its own window" rather than an empty
        // pane. Everything below is the path an engine that honours the
        // request takes, and it runs the moment one does.
        if (!isWindowless(v)) {
            // The view stays in the table WITHOUT a frame buffer: it is
            // how the window gets closed when its target goes away, and
            // how `cef_shutdown` finds no browser left open (it aborts
            // the process otherwise — that is how this was found).
            v.windowed = true;
            self.post(proto.EvDevToolsView{
                .view = v.devtools_of,
                .devtools = 0,
                .reason = "windowed",
            });
            return;
        }
        if (desktop_dark != started_dark) applyDesktopScheme(v);
        applyZoom(v);
        // THE ID GOES OUT FIRST, before the view's `frame_buffer`.
        // A client learns which view an inspector is from this frame
        // alone, and one that has not seen it yet has nowhere to put
        // the buffer — the GUI drops a frame for an unknown view and
        // would then wait for a repaint that only a geometry change
        // produces.
        self.post(proto.EvDevToolsView{ .view = v.devtools_of, .devtools = v.id, .reason = "" });
        // A view with no frame buffer can never be seen. Nothing but
        // OOM gets here, and the client's pane simply stays blank
        // until it is closed; a second `devtools_show` mints a fresh
        // inspector, because destroying this one frees the slot.
        self.allocBuffer(v) catch self.destroyView(v.id);
    }

    // -- print to PDF --------------------------------------------------

    /// Render a view to a PDF file. The answer is always exactly one
    /// `ev_print_pdf_done`, including for a view that does not exist —
    /// a client waiting on a save must never wait forever.
    pub fn printPdf(self: *Host, req: proto.PrintPdf) void {
        const refuse = proto.EvPrintPdfDone{ .view = req.view, .ok = 0, .path = req.path };
        const v = self.find(req.view) orelse return self.post(refuse);
        const host = browserHost(v) orelse return self.post(refuse);
        defer release(&host.base);
        const print = host.print_to_pdf orelse return self.post(refuse);
        const owned = self.gpa.dupe(u8, req.path) catch return self.post(refuse);
        var entry: Print = .{ .view = v.id, .path = owned };
        // Staged: the client is on another host and fetches the file
        // afterwards, so the engine writes a private file of ours and the
        // request path only correlates the answer.
        if (req.stage != 0) {
            var buf: [STAGING_PATH_MAX:0]u8 = undefined;
            const staged = stagingFile(&buf, "webpdf") orelse {
                self.gpa.free(owned);
                return self.post(refuse);
            };
            entry.staged = self.gpa.dupeSentinel(u8, staged, 0) catch {
                _ = c.unlink(staged.ptr);
                self.gpa.free(owned);
                return self.post(refuse);
            };
        }
        self.prints.append(self.gpa, entry) catch {
            entry.deinit(self.gpa, false);
            return self.post(refuse);
        };

        var settings = std.mem.zeroes(cef.cef_pdf_print_settings_t);
        settings.size = @sizeOf(cef.cef_pdf_print_settings_t);
        settings.landscape = if (req.flags & proto.print_flag_landscape != 0) 1 else 0;
        settings.print_background = if (req.flags & proto.print_flag_background != 0) 1 else 0;
        if (proto.paperInches(req.paper)) |sheet| {
            settings.paper_width = sheet.w;
            settings.paper_height = sheet.h;
        }
        if (req.sheet_w != 0 and req.sheet_h != 0) {
            settings.paper_width = @as(f64, @floatFromInt(req.sheet_w)) / 254;
            settings.paper_height = @as(f64, @floatFromInt(req.sheet_h)) / 254;
        }
        if (req.flags & proto.print_flag_css_page_size != 0) settings.prefer_css_page_size = 1;
        if (req.flags & proto.print_flag_no_margins != 0) settings.margin_type = cef.PDF_PRINT_MARGIN_NONE;
        var path = std.mem.zeroes(cef.cef_string_t);
        setStr(entry.target(), &path);
        defer cef.cef_string_utf16_clear(&path);
        print(host, &path, &settings, &pdf_callback);
    }

    /// The engine finished writing (or failed to write) a PDF. The
    /// path it wrote is the correlation key: CEF's callback carries no
    /// request id, and a client may have several prints in flight.
    fn onPrintDone(self: *Host, path: []const u8, ok: bool) void {
        for (self.prints.items, 0..) |p, i| {
            if (!std.mem.eql(u8, p.target(), path)) continue;
            var done = self.prints.orderedRemove(i);
            // A failed staging file is ours to remove; a written one now
            // belongs to the client's delivery.
            defer done.deinit(self.gpa, !ok);
            self.post(proto.EvPrintPdfDone{
                .view = done.view,
                .ok = if (ok) 1 else 0,
                .path = done.path,
                .staged = if (ok) (done.staged orelse "") else "",
            });
            return;
        }
    }

    pub const requestContextFor = host_cookies.requestContextFor;
    pub const cookieManagerFor = host_cookies.cookieManagerFor;
    pub const flushProfileStores = host_cookies.flushProfileStores;
    pub const flushCompleted = host_cookies.flushCompleted;
    pub const postFlushed = host_cookies.postFlushed;
    pub const cookiesReq = host_cookies.cookiesReq;
    pub const postNoCookies = host_cookies.postNoCookies;
    pub const cookieDelete = host_cookies.cookieDelete;
    pub const cookiesClear = host_cookies.cookiesClear;
    pub const deleteCookies = host_cookies.deleteCookies;
    pub const postSiteFail = host_cookies.postSiteFail;
    pub const sitedataClear = host_cookies.sitedataClear;
    pub const cookieSyncEnable = host_cookies.cookieSyncEnable;
    pub const cookieSyncDropConn = host_cookies.cookieSyncDropConn;
    pub const cookieSyncArm = host_cookies.cookieSyncArm;
    pub const cookieSyncOn = host_cookies.cookieSyncOn;
    pub const postSyncTo = host_cookies.postSyncTo;
    pub const postSyncAll = host_cookies.postSyncAll;
    pub const cookieManagerForContext = host_cookies.cookieManagerForContext;
    pub const cookieSyncContexts = host_cookies.cookieSyncContexts;
    pub const cookieSyncPump = host_cookies.cookieSyncPump;
    pub const drainSavedCookies = host_cookies.drainSavedCookies;
    pub const noteCookie = host_cookies.noteCookie;
    pub const shadowFind = host_cookies.shadowFind;
    pub const shadowInsert = host_cookies.shadowInsert;
    pub const shadowRemove = host_cookies.shadowRemove;
    pub const cookieSyncForgetContext = host_cookies.cookieSyncForgetContext;
    pub const shadowSeeded = host_cookies.shadowSeeded;
    pub const markShadowSeeded = host_cookies.markShadowSeeded;
    pub const cookieApply = host_cookies.cookieApply;
    pub const settleApply = host_cookies.settleApply;
    pub const postApplyDone = host_cookies.postApplyDone;
    pub const cookieDump = host_cookies.cookieDump;
    pub const postDumpFail = host_cookies.postDumpFail;

    /// Wipe the document's own storage. Fire-and-forget on purpose:
    /// every API involved is either synchronous or a promise nobody can
    /// await from the browser process, and a failure to clear one of
    /// them must not stop the others.
    /// Flush a resting scroll position the throttle above held back. Called
    /// from the same watchdog turn that services the other per-view timers.
    pub fn flushScroll(self: *Host) void {
        const now = nowMs();
        for (self.views.items) |v| {
            if (v.scroll_x == v.scroll_sent_x and v.scroll_y == v.scroll_sent_y) continue;
            if (now - v.scroll_posted_ms < SCROLL_POST_MS) continue;
            v.scroll_posted_ms = now;
            v.scroll_sent_x = v.scroll_x;
            v.scroll_sent_y = v.scroll_y;
            self.post(proto.EvScroll{ .view = v.id, .x = v.scroll_x, .y = v.scroll_y });
        }
    }

    /// Put a page back where it was. `window.scrollTo` rather than a CEF
    /// call because the capi has no scroll setter at all; the numbers are
    /// the engine's own from `EvScroll`, so no unit conversion happens on
    /// either leg.
    pub fn scrollTo(self: *Host, req: proto.ScrollTo) void {
        const v = self.find(req.view) orelse return;
        const b = v.browser orelse return;
        const get_frame = b.get_main_frame orelse return;
        const frame: *cef.cef_frame_t = get_frame(b) orelse return;
        defer release(&frame.base);
        var buf: [128]u8 = undefined;
        const js = std.fmt.bufPrint(&buf, "window.scrollTo({d},{d});", .{ req.x, req.y }) catch return;
        runJs(frame, js);
    }

    pub fn clearPageStorage(_: *Host, v: *View) void {
        const b = v.browser orelse return;
        const get_frame = b.get_main_frame orelse return;
        const frame: *cef.cef_frame_t = get_frame(b) orelse return;
        defer release(&frame.base);
        runJs(frame, clear_storage_js);
    }

    /// Tear down a view's browser and everything that belonged to its
    /// document, leaving the record itself untouched. Shared by
    /// `freeView` (which then frees the record) and `discardView`
    /// (which keeps it). `close` is false only when the engine already
    /// closed the browser itself, where asking
    /// it to close again would re-enter a teardown in progress.
    fn dropBrowser(self: *Host, v: *View, close: bool) void {
        self.motionCancel(v, "the view's browser went away during the motion replay");
        // Only a view still creating its first document failed to be
        // created; a live media change awaiting its ACK is not a creation.
        if (v.initial_url != null and !v.initial_live) self.post(proto.EvViewCreateFailed{
            .view = v.id,
            .context = v.context,
            .reason = "view torn down before initial media emulation navigation completed",
        });
        self.clearInitialUrl(v);
        var browser_closed = false;
        v.media_ack = null;
        host_perf.browserGone(self, v);
        host_repaint.browserGone(self, v);
        host_facts.browserGone(self, v);
        host_upload.browserGone(self, v);
        host_fedcm.browserGone(self, v);
        if (v.devtools) |session| {
            v.devtools = null;
            browser_closed = session.browser_closed;
            session.stop();
        }
        // The toplevel mirrors THIS browser's frame buffer, which goes
        // away below; a revived view paints again and gets a new one.
        if (self.presenter) |p| p.dropView(v.id);
        // Held requests belong to a browser that is going away:
        // answering them now is what stops the engine waiting on a
        // decision the client can no longer make. Cancel, never
        // proceed.
        resolveCert(v, false);
        host_hung.reset(self, v);
        v.login.clear(self.gpa);
        for (&v.perms) |*p| resolvePerm(p, false);
        self.dropDownloadsOf(v.id);
        // Before the browser goes, as in `stopLoads`. One that still comes in
        // between is let go by CEF itself, which has dropped its request by then.
        host_icpt.cancelWaitingLoads(v.cef_id);
        if (close and !browser_closed) {
            if (browserHost(v)) |host| {
                // force_close: a windowless browser has no user to
                // prompt and no unload dialog anybody could answer.
                if (host.close_browser) |cb| cb(host, 1);
                release(&host.base);
            }
        }
        if (v.browser) |b| release(&b.base);
        v.browser = null;
        // `close_browser` is ASYNCHRONOUS: CEF may still run callbacks
        // for this browser after it returns. Clearing the id is what
        // stops `viewOf` resolving them onto a view whose buffer is
        // gone (browser ids start at 1, so 0 matches nothing).
        v.cef_id = 0;
        if (v.map.len != 0) {
            _ = c.munmap(v.map.ptr, v.map.len);
            v.map = &.{};
        }
        v.buf_unpainted = false;
        host_stream.popupForget(self, v);
        // The browser that held the stream client's keys and buttons is
        // gone; there is nothing left to release them into.
        host_stream.streamBrowserGone(self, v.id);
        v.forgetPool();
        for (v.pending.items) |p| self.failPending(v, p, "semantic request canceled because the browser closed");
        v.pending.clearRetainingCapacity();
        // The shadow tree described a document that no longer exists;
        // its ids must not be answerable after this.
        v.sem.invalidateDocument();
        v.sem_observing = false;
        v.sem_want_observer = false;
        v.sem_nav.rearmed();
        v.sem_context_doc = 0;
        // The AX tree token named a document of the dead browser; a
        // revived one mints fresh ids and rebinds via `axResolveView`.
        if (v.ax_tree.len != 0) {
            self.gpa.free(v.ax_tree);
            v.ax_tree = &.{};
        }
        // Same reasoning for the caret: its node ids died with the
        // document, so the next one must be sent even if it looks
        // identical to the last.
        v.ax_caret_sent = false;
    }

    /// `close`: whether the browser goes down with the view — false
    /// only when the engine closed it already (see `dropBrowser`).
    fn freeView(self: *Host, v: *View, close: bool) void {
        // Frees the browser, the mapping, every pending request's arg
        // and the shadow tree; what is left is the record's own memory.
        interceptUnregister(self.gpa, v.id);
        self.dropBrowser(v, close);
        self.motionDriftFree(v);
        v.upload.clear(self.gpa);
        v.fedcm.clear(self.gpa);
        v.past.deinit();
        if (v.url.len != 0) self.gpa.free(v.url);
        if (v.title.len != 0) self.gpa.free(v.title);
        if (v.sel_text.len != 0) self.gpa.free(v.sel_text);
        v.finding.deinit(self.gpa);
        v.icon.deinit(self.gpa);
        for (v.webext_held.items) |m| self.gpa.free(m.json);
        v.webext_held.deinit(self.gpa);
        v.cursor.deinit(self.gpa);
        v.pending.deinit(self.gpa);
        for (v.exec_at_start.items) |js| self.gpa.free(js);
        v.exec_at_start.deinit(self.gpa);
        v.forgetFrames(self.gpa);
        v.sem.deinit();
        if (v.enc) |st| {
            st.deinit();
            self.gpa.destroy(st);
        }
        self.gpa.destroy(v);
    }

    /// (Re)allocate the view's shared frame buffer and announce it.
    ///
    /// The memfd is handed to the client through the outbox and closed
    /// by the sender; the write mapping made here survives that close.
    /// The buffer is PHYSICAL: stride is exactly pw*4 — no padding, per
    /// the spec — and the announced w/h are pw/ph.
    pub fn allocBuffer(self: *Host, v: *View) !void {
        return self.allocBufferWith(v, &system_browser_spawn_ops);
    }

    fn allocBufferWith(self: *Host, v: *View, ops: *const BrowserSpawnOps) !void {
        if (v.map.len != 0) {
            if (self.presenter) |p| p.forgetPixels(v.id);
            _ = c.munmap(v.map.ptr, v.map.len);
            v.map = &.{};
        }
        const size: usize = v.stride() * @as(usize, v.ph);
        if (self.viewInline(v)) {
            // Inline mode: the buffer is helper-private (the client gets
            // pixels in-band), so an anonymous mapping replaces the
            // memfd and nothing is announced — the first frame_inline
            // carries the new geometry instead.
            v.map = ops.map(ops.ctx, size, false, -1) orelse return error.MmapFailed;
            v.buf_unpainted = true;
            v.buf_id +%= 1;
            if (v.buf_id == 0) v.buf_id = 1;
            v.inline_dirty.clear();
            v.discard_remap = false;
            if (!v.hidden) withHost(v, struct {
                fn f(host: *cef.cef_browser_host_t) void {
                    if (host.invalidate) |inv| inv(host, cef.PET_VIEW);
                }
            }.f);
            return;
        }
        const fd = ops.create_memfd(ops.ctx) orelse return error.MemfdFailed;
        var keep_fd = false;
        defer if (!keep_fd) {
            _ = c.close(fd);
        };
        if (!ops.truncate(ops.ctx, fd, size)) return error.FtruncateFailed;
        v.map = ops.map(ops.ctx, size, true, fd) orelse return error.MmapFailed;
        @memset(v.map, 0);
        v.buf_unpainted = true;
        v.buf_id +%= 1;
        if (v.buf_id == 0) v.buf_id = 1;
        try ops.announce(ops.ctx, self, v, fd);
        keep_fd = true;
        v.discard_remap = false;
        // Ask for a repaint INTO the buffer just installed (the fields
        // above already point at it, so this cannot land in the old
        // one). A view whose very first paint raced the buffer into
        // existence has no other way to get one: nothing else damages a
        // static page. A hidden view is not painted at all — `showView`
        // invalidates when it comes back, and `buf_unpainted` makes
        // that first paint a whole-buffer copy.
        if (!v.hidden) withHost(v, struct {
            fn f(host: *cef.cef_browser_host_t) void {
                if (host.invalidate) |inv| inv(host, cef.PET_VIEW);
            }
        }.f);
    }

    /// A resize OR a scale change (the window moved to a differently
    /// scaled output). A scale change must reach the engine through
    /// `notify_screen_info_changed` BEFORE `was_resized`, or the page
    /// re-lays out at the old DPR and the next paint arrives at the old
    /// physical size — which the paint guard then drops.
    pub fn resizeView(self: *Host, req: proto.ViewResize) !void {
        const v = self.find(req.view) orelse return;
        const w = @max(req.w, 1);
        const h = @max(req.h, 1);
        const scale: u16 = if (req.scale_x1000 == 0) 1000 else req.scale_x1000;
        const scale_changed = scale != v.scale_x1000;
        if (v.w == w and v.h == h and !scale_changed) return;
        v.w = w;
        v.h = h;
        v.scale_x1000 = scale;
        // A discarded view records the new geometry and stops there: a
        // background pane the window resized must NOT cost a revived
        // browser, and the revival lays out at these numbers anyway.
        if (v.discarded) {
            v.pw = physicalOf(w, scale);
            v.ph = physicalOf(h, scale);
            return;
        }
        const pw = physicalOf(w, scale);
        const ph = physicalOf(h, scale);
        const buffer_changed = pw != v.pw or ph != v.ph;
        v.pw = pw;
        v.ph = ph;
        if (buffer_changed) {
            // The old dma-buf pool is retired with the old geometry; its
            // ids must not be reused for differently sized buffers.
            v.forgetPool();
            try self.allocBuffer(v);
        }
        if (scale_changed) applyZoom(v);
        // Without a client report the window is the view (`onGetRootScreenRect`), and on a Mac the engine
        // does not tell the page that it changed with it.
        const window_changed = builtin.os.tag == .macos and v.screen == null;
        if (scale_changed or window_changed) withHost(v, struct {
            fn f(host: *cef.cef_browser_host_t) void {
                if (host.notify_screen_info_changed) |ns| ns(host);
            }
        }.f);
        withHost(v, struct {
            fn f(host: *cef.cef_browser_host_t) void {
                if (host.was_resized) |wr| wr(host);
            }
        }.f);
        self.observeGeometry(v);
    }

    /// `view_show` / `view_hide`. A SHOW revives a discarded view — it
    /// is the frame that means the pane is on screen again, and the
    /// revived browser is created visible, so the calls below then only
    /// re-state what is already true.
    pub fn showView(self: *Host, id: u32, show: bool) void {
        const v = if (show) self.findWake(id) orelse return else self.find(id) orelse return;
        if (v.discarded) return;
        v.hidden = !show;
        // A view coming back repaints everything (the invalidate): its
        // pixels may be stale from before it was hidden.
        withHost(v, if (show) struct {
            fn f(host: *cef.cef_browser_host_t) void {
                if (host.was_hidden) |wh| wh(host, 0);
                if (host.invalidate) |inv| inv(host, cef.PET_VIEW);
            }
        }.f else struct {
            fn f(host: *cef.cef_browser_host_t) void {
                if (host.was_hidden) |wh| wh(host, 1);
            }
        }.f);
    }

    // -- periodic duties -----------------------------------------------

    /// Everything that has to happen on time rather than on an event:
    /// filter-list fetches, a stopped scroll's resting position, and the
    /// deadlines of engine promises nobody else would ever answer.
    /// Called once per poll iteration.
    pub fn watchdog(self: *Host, now_ms: i64) void {
        // Observer callbacks only record outcomes; navigation and retirement
        // happen here, never by recursively pumping CEF from a callback.
        var mi: usize = 0;
        while (mi < self.views.items.len) {
            const v = self.views.items[mi];
            if (v.devtools) |session| if (v.media_ack) |*m| {
                m.refresh(session);
                // A detached agent took the override with it; the live browser gets it back, the view goes on.
                if (m.reapply) self.submitEmulation(v) catch {
                    self.failView(v.id, "could not re-apply media emulation after the DevTools agent detached");
                    continue;
                };
            };
            const observer = v.media_ack orelse {
                mi += 1;
                continue;
            };
            if (observer.view != v.id or observer.generation != v.media_generation or observer.browser_id != v.cef_id) {
                self.failView(v.id, "media emulation browser generation changed");
                continue;
            }
            if (observer.failure.len != 0 or observer.expired(now_ms)) {
                self.failView(v.id, if (observer.failure.len != 0) observer.failure else "media emulation execution acknowledgment timed out");
                continue;
            }
            if (observer.acknowledged and !v.initial_submitted) {
                if (v.initial_url) |url| {
                    v.initial_submitted = true;
                    self.semanticNavigationStarted(v);
                    v.sem_nav.waiting_load_start = true;
                    if (!self.loadUrl(v, url)) {
                        self.failView(v.id, "could not navigate after media emulation acknowledgment");
                        continue;
                    }
                }
            }
            mi += 1;
        }
        host_perf.pump(self, now_ms);
        host_repaint.pump(self);
        host_facts.pump(self);
        host_upload.pump(self);
        host_fedcm.pump(self, now_ms);
        host_hung.pump(self, now_ms);
        host_login.pump(self, now_ms);
        filterSubPump(self, now_ms);
        filterSubTick(self, now_ms);
        // A scroll that STOPPED left its resting position behind the
        // throttle; this is where it gets out.
        self.flushScroll();
        // An inspector the engine never created. Answering is not
        // optional: a client blocks a menu item on this reply.
        if (self.adopting) |v| {
            if (now_ms - self.adopting_ms > adopt_timeout_ms) {
                const src_id = v.devtools_of;
                self.adopting = null;
                self.destroyView(v.id);
                self.post(proto.EvDevToolsView{ .view = src_id, .devtools = 0, .reason = "timeout" });
            }
        }
        // A popup the client never claimed: it has no surface, nobody
        // will ever close it, and an open browser hangs `cef_shutdown`.
        var pi: usize = 0;
        while (pi < self.views.items.len) {
            const v = self.views.items[pi];
            pi += 1;
            if (!v.page_popup or v.popup_answered) continue;
            if (v.browser == null) continue;
            if (now_ms - v.popup_opened_ms <= adopt_timeout_ms) continue;
            self.destroyView(v.id);
            pi = 0;
        }
    }

    /// `view_max_fps`: the client's cap (its `browser_max_fps` clamped
    /// to the display's real refresh; 0 = uncapped). On the default
    /// internal scheduler this IS the pacing lever —
    /// `set_windowless_frame_rate` takes effect immediately.
    pub fn setMaxFps(self: *Host, req: proto.ViewMaxFps) void {
        const v = self.find(req.view) orelse return;
        if (v.max_fps == req.fps) return;
        v.max_fps = req.fps;
        const rate = effectiveWindowlessFps(v.max_fps);
        withHostArgs(v, struct {
            fn f(host: *cef.cef_browser_host_t, r: c_int) void {
                if (host.set_windowless_frame_rate) |sw| sw(host, r);
            }
        }.f, .{rate});
    }

    pub const interceptSet = host_icpt.interceptSet;
    pub const interceptLists = host_icpt.interceptLists;
    pub const interceptSubscribe = host_icpt.interceptSubscribe;
    pub const interceptStatus = host_icpt.interceptStatus;
    pub const statusFrame = host_icpt.statusFrame;
    pub const interceptLog = host_icpt.interceptLog;
    pub const netPolicySet = host_icpt.netPolicySet;
    pub const netPolicyStatus = host_icpt.netPolicyStatus;
    pub const netLog = host_icpt.netLog;
    pub const captureSet = host_cap.captureSet;
    pub const captureList = host_cap.captureList;
    pub const captureBody = host_cap.captureBody;
    pub const flushNetPolicy = host_icpt.flushNetPolicy;
    pub const flushInterceptStatus = host_icpt.flushInterceptStatus;
    pub const usScriptSet = host_us.usScriptSet;
    pub const usStyleSet = host_us.usStyleSet;
    pub const applyStylesNow = host_us.applyStylesNow;
    pub const injectUserContent = host_us.injectUserContent;
    pub const injectUserscript = host_us.injectUserscript;
    pub const usCall = host_us.usCall;
    pub const usXhrReply = host_us.usXhrReply;
    pub const findDl = host_dl.findDl;
    pub const downloadDecide = host_dl.downloadDecide;
    pub const cancelDl = host_dl.cancelDl;
    pub const downloadCancel = host_dl.downloadCancel;
    pub const downloadStart = host_dl.downloadStart;
    pub const uploadArm = host_upload.uploadArm;
    pub const uploadWatch = host_upload.uploadWatch;
    pub const uploadStage = host_upload.uploadStage;
    pub const fedcmDecision = host_fedcm.decision;
    pub const dlPendingReq = host_dl.dlPendingReq;
    pub const expireDlPending = host_dl.expireDlPending;

    /// Largest RAW band one `frame_inline` rect may describe. Bands keep
    /// every message far under proto.MAX_FRAME (a 4K full frame is 33MB
    /// raw) and bound the compressor's working set; a paint larger than
    /// this simply arrives as several self-contained messages.
    const inline_band_raw_max: usize = 2 << 20;

    /// Client turned inline mode on (or spawn forced it). Never turned
    /// back off mid-connection: existing anonymous buffers were never
    /// announced, so a client flipping back would wait for a
    /// `frame_buffer` nobody re-sends.
    pub fn setInlineMode(self: *Host, on: bool) void {
        if (!on or self.inline_mode) return;
        self.inline_mode = true;
    }

    /// Latch inline mode onto every view a connection owns — the
    /// per-connection `frame_mode`, where `setInlineMode` is the
    /// process-wide spawn force. Buffers allocated afterwards are
    /// anonymous; existing announced memfds keep painting until their
    /// next reallocation, same as the global latch always behaved.
    pub fn latchInlineForConn(self: *Host, conn_id: u32) void {
        for (self.views.items) |v| {
            if (v.owner == conn_id) v.inline_view = true;
        }
    }

    pub fn viewInline(self: *const Host, v: *const View) bool {
        return self.inline_mode or v.inline_view;
    }

    /// Post accumulated inline damage for every view — the drain-side
    /// half of the union-and-flush backpressure. Called once per poll
    /// iteration, like `flushInterceptStatus`.
    pub fn flushInline(self: *Host) void {
        for (self.views.items) |v| {
            if (self.viewInline(v)) self.flushInlineView(v);
        }
        self.flushObservers();
    }

    /// Encode `v.inline_dirty` (if any) into banded `frame_inline`
    /// messages, unless the outbox is already backed up — then the
    /// damage stays accumulated and a later flush ships it merged.
    fn flushInlineView(self: *Host, v: *View) void {
        const pending = if (v.enc) |st| st.ready() else v.inline_dirty.pending();
        if (!pending) return;
        if (v.map.len == 0) {
            v.inline_dirty.clear();
            if (v.enc) |st| st.damage.clear();
            return;
        }
        const route = self.routeFor(v.id) orelse {
            v.inline_dirty.clear();
            if (v.enc) |st| st.damage.clear();
            return;
        };
        const wire_view = if (route.alias_view != 0) route.alias_view else v.id - route.base;
        if (v.enc) |st| return cutEncoded(v, st, route.out, wire_view);
        if (route.out.pending() >= max_frame_backlog) return;
        self.shipDamage(v, &v.inline_dirty, route.out, wire_view);
    }

    /// Cut `st`'s next logical frame from `v`'s live surface onto `out`
    /// (the ack window and the merged damage decide whether there is
    /// one); the one drain for owner-inline and observer encoded frames.
    pub fn cutEncoded(v: *View, st: *frameenc.Stream, out: *proto.Outbox, wire_view: u32) void {
        st.cut(out, wire_view, v.gen, v.map, v.pw, v.ph);
    }

    /// `frame_encode` (capability "frames-encoded"): this connection's
    /// in-band pixels of the named view, owned inline view or observer
    /// alias, become encoded, acknowledged frames from the whole surface
    /// on. A view whose owner receives memfd/dma-buf frames is left alone:
    /// there are no in-band pixels to encode.
    pub fn frameEncode(self: *Host, req: proto.FrameEncode) void {
        const v = self.find(req.view) orelse return;
        const slot: *?*frameenc.Stream = if (self.dispatch_alias != 0) blk: {
            const sub = self.aliasOf(self.dispatch_conn, self.dispatch_alias) orelse return;
            sub.dirty.clear();
            break :blk &sub.enc;
        } else blk: {
            if (!self.viewInline(v)) return;
            v.inline_dirty.clear();
            break :blk &v.enc;
        };
        if (slot.* == null) {
            const st = self.gpa.create(frameenc.Stream) catch return;
            st.* = frameenc.Stream.init(self.gpa, surfenc.openNegotiated);
            slot.* = st;
        }
        slot.*.?.configure(req.codecs, vcodec.encodableHere(), v.pw, v.ph);
        self.flushEncodedFor(v);
    }

    /// `frame_ack`: retire the serial and cut what waited for the window.
    pub fn frameAck(self: *Host, req: proto.FrameAck) void {
        const v = self.find(req.view) orelse return;
        if (self.dispatch_alias != 0) {
            const sub = self.aliasOf(self.dispatch_conn, self.dispatch_alias) orelse return;
            (sub.enc orelse return).ack(req.serial);
        } else (v.enc orelse return).ack(req.serial);
        self.flushEncodedFor(v);
    }

    /// The dispatching connection's stream of `v` may have room or work.
    fn flushEncodedFor(self: *Host, v: *View) void {
        if (self.dispatch_alias != 0) {
            const sub = self.aliasOf(self.dispatch_conn, self.dispatch_alias) orelse return;
            if (!sub.paused) self.flushSub(sub, v);
        } else self.flushInlineView(v);
    }

    /// Take `d` against `v`'s live surface and ship each rect with
    /// `shipInline`; the one drain for owner-inline and observer damage.
    pub fn shipDamage(self: *Host, v: *View, d: *frameflow.Damage, out: *proto.Outbox, wire_view: u32) void {
        var rects: [frameflow.Damage.MAX_RECTS]frameflow.Rect = undefined;
        for (d.take(v.pw, v.ph, &rects)) |r| self.shipInline(v, r, out, wire_view);
    }

    /// Encode `d` of `v`'s live buffer into banded `frame_inline`
    /// messages on `out`, carrying `wire_view` (the RECEIVER's id for
    /// the view). Shared by the owner's inline path and the observer
    /// path, so both ship byte-identical frames.
    pub fn shipInline(self: *Host, v: *View, d: frameflow.Rect, out: *proto.Outbox, wire_view: u32) void {
        const stride: usize = v.stride();
        // Clamp against the live buffer: a dirty rect can predate a
        // resize by one poll iteration.
        const x: u16 = @min(d.x, v.pw -| 1);
        const y0: u16 = @min(d.y, v.ph -| 1);
        const w: u16 = @min(d.w, v.pw - x);
        const total_h: u16 = @min(d.h, v.ph - y0);
        if (w == 0 or total_h == 0) return;
        const row_bytes: usize = @as(usize, w) * 4;
        const band_rows_max: u16 = @intCast(@min(
            @as(usize, total_h),
            @max(@as(usize, 1), inline_band_raw_max / row_bytes),
        ));
        // Scratch for one band: gathered raw rows + the deflate output.
        const raw = self.gpa.alloc(u8, row_bytes * band_rows_max) catch return;
        defer self.gpa.free(raw);
        const zbuf = self.gpa.alloc(u8, row_bytes * band_rows_max) catch return;
        defer self.gpa.free(zbuf);
        var y: u16 = y0;
        const y_end: u32 = @as(u32, y0) + total_h;
        while (y < y_end) {
            const rows: u16 = @intCast(@min(@as(u32, band_rows_max), y_end - y));
            var r: usize = 0;
            while (r < rows) : (r += 1) {
                const src_off = (@as(usize, y) + r) * stride + @as(usize, x) * 4;
                @memcpy(raw[r * row_bytes ..][0..row_bytes], v.map[src_off..][0..row_bytes]);
            }
            const band_raw = raw[0 .. row_bytes * rows];
            var rect = proto.InlineRect{
                .x = x,
                .y = y,
                .w = w,
                .h = rows,
                .enc = proto.inline_enc_raw,
                .data = band_raw,
            };
            if (zpool.compress(band_raw, zbuf)) |z| {
                rect.enc = proto.inline_enc_deflate;
                rect.data = z;
            }
            out.post(proto.FrameInline{
                .view = wire_view,
                .gen = v.gen,
                .w = v.pw,
                .h = v.ph,
                .rects = &.{rect},
            }, null) catch {};
            y = @intCast(@min(y_end, @as(u32, y) + rows));
        }
    }

    pub const flushDownloadProgress = host_dl.flushDownloadProgress;
    pub const dropDownloadsOf = host_dl.dropDownloadsOf;

    /// Judge a navigation before the engine makes a request for it; true
    /// when it must not go ahead. The view's document stands then and its
    /// resource-gate counts stay as they are. The refusal is logged and, as
    /// `recordNavigationRefusal` decides, told to the client together with a
    /// failed load: always for a navigation the client asked for, for the
    /// page's own only on a guarded view.
    fn refuseNavigation(self: *Host, v: *View, nav: host_icpt.Navigation) bool {
        const main = nav.by != .subframe;
        const guarded = host_icpt.navigationGuardReason(v.id, nav.url, main);
        const reason = if (guarded != .none) guarded else host_icpt.navigationBudget(v.id, main, netpolicy.schemeOf(nav.url), nowMs());
        if (reason == .none) {
            if (main and nav.url.len > 0) host_icpt.navigationAllowed(self, v.id, nav.by);
            return false;
        }
        self.post(host_icpt.netPolicyFrame(v.id));
        // Only the engine path reaches here mid-deferral (client frames are
        // queued behind it): the refused requested document is its terminal.
        if (main and v.initial_url != null and !bootstrapLoad(v, nav.url)) self.settleInitialNavigation(v, true);
        if (main) {
            if (host_icpt.navigationRefused(self, v.id, nav, reason))
                self.post(proto.EvLoad{ .view = v.id, .state = @intFromEnum(proto.LoadState.failed), .url = nav.url });
            // No CEF call means no later loading-state callback to restore a
            // client's optimistic requested URL. Publish the retained state.
            self.post(proto.EvNavState{
                .view = v.id,
                .can_back = @intFromBool(v.nav_back),
                .can_fwd = @intFromBool(v.nav_fwd),
                .loading = @intFromBool(v.nav_loading),
                .url = v.url,
            });
        }
        return true;
    }

    pub fn navigate(self: *Host, req: proto.Navigate) void {
        const v = self.find(req.view) orelse return;
        host_login.leave(self, v);
        if (!v.discarded and !self.restoreDiscardedBuffer(v, &system_browser_spawn_ops)) return;
        if (v.devtools) |session| if (v.media_ack) |*m| m.refresh(session);
        const waiting_media = if (v.media_ack) |observer| !observer.acknowledged else false;
        if (v.initial_url != null or waiting_media) {
            const url = self.gpa.dupe(u8, req.url) catch {
                self.failView(v.id, "could not retain initial media emulation navigation");
                return;
            };
            // Replacing a deferred FIRST document keeps it the first one.
            const live = if (v.initial_url != null) v.initial_live else true;
            self.clearInitialUrl(v);
            v.initial_url = url;
            v.initial_submitted = false;
            v.initial_live = live;
            self.postNavState(v);
            return;
        }
        if (self.refuseNavigation(v, .{ .url = req.url, .by = .client })) return;
        // A discarded view is revived straight AT the requested address
        // rather than at the one it was discarded holding: reviving
        // first and navigating after would mint a document nobody asked
        // for, which is the two-document trap `view_create_url` exists
        // to avoid.
        self.beginClientNavigation(v);
        if (v.discarded) {
            host_past.leaveAsleep(self, v);
            return self.reviveAt(v, req.url);
        }
        host_past.elsewhere(v);
        _ = self.loadUrl(v, req.url);
    }

    fn beginClientNavigation(self: *Host, v: *View) void {
        v.load_retry.reset();
        self.semanticNavigationStarted(v);
        v.sem_nav.waiting_load_start = true;
    }

    /// Load `url` in the view's main frame. The semantic side must
    /// already have been told a navigation started; the network-change
    /// retry and `navigate` share this and differ only in what they
    /// do to the retry budget.
    fn loadUrl(_: *Host, v: *View, url_text: []const u8) bool {
        const b = v.browser orelse return false;
        const get_frame = b.get_main_frame orelse return false;
        const frame: *cef.cef_frame_t = get_frame(b) orelse return false;
        defer release(&frame.base);
        const load = frame.load_url orelse return false;
        var url = std.mem.zeroes(cef.cef_string_t);
        setStr(url_text, &url);
        defer cef.cef_string_utf16_clear(&url);
        if (url.length == 0) return false;
        load(frame, &url);
        return true;
    }

    fn clearInitialUrl(self: *Host, v: *View) void {
        if (v.initial_url) |url| self.gpa.free(url);
        v.initial_url = null;
        v.initial_submitted = false;
        v.initial_live = false;
    }

    /// Leave deferred-navigation mode once the engine has the requested navigation; idempotent.
    ///
    /// From here CEF's own load and loading-state callbacks report it like
    /// any navigation, so a 204/205, a download or an abort ends in the
    /// engine's loading=0 instead of the deferral's synthetic loading=1.
    /// `terminal` (refused before it started) also releases semantic reads
    /// queued for a document that is never coming.
    fn settleInitialNavigation(self: *Host, v: *View, terminal: bool) void {
        if (v.initial_url == null) return;
        self.clearInitialUrl(v);
        if (!terminal) return;
        v.nav_loading = false;
        if (v.sem_nav.waiting_load_start) self.semRearm(v);
    }

    fn bootstrapLoad(v: *const View, url: []const u8) bool {
        const initial = v.initial_url orelse return false;
        return !v.initial_submitted or (std.mem.eql(u8, url, "about:blank") and !std.mem.eql(u8, initial, "about:blank"));
    }

    /// Back/forward/reload may revive a discarded view; stop never revives.
    pub fn navAction(self: *Host, req: proto.NavAction) void {
        var v = self.find(req.view) orelse return;
        host_login.leave(self, v);
        if (v.initial_url != null) {
            if (req.action != @intFromEnum(proto.NavAct.stop)) return;
            if (!v.initial_live) return self.failView(v.id, "initial media emulation navigation canceled");
            // Stopping a navigation deferred behind a live media change
            // cancels that navigation, not the view.
            self.clearInitialUrl(v);
            self.postNavState(v);
            return;
        }
        const action: proto.NavAct = @enumFromInt(req.action);
        switch (action) {
            .back, .forward, .reload, .reload_no_cache => {
                // The wire names no back/forward target; don't invent one from
                // the current URL. CEF supplies the actual URL if it proceeds.
                const target = if (action == .back or action == .forward) "" else v.url;
                if (self.refuseNavigation(v, .{ .url = target, .by = .client })) return;
            },
            .stop => if (v.discarded) return,
            else => return,
        }
        v = self.findWake(req.view) orelse return;
        const b = v.browser orelse return;
        switch (action) {
            .back => if (!host_past.going(v) and browserInt(b, "can_go_back") != 0) {
                self.beginClientNavigation(v);
                if (b.go_back) |f| f(b);
            } else self.navToKept(v, true),
            .forward => if (!host_past.going(v) and browserInt(b, "can_go_forward") != 0) {
                self.beginClientNavigation(v);
                if (b.go_forward) |f| f(b);
            } else self.navToKept(v, false),
            .reload => {
                self.beginClientNavigation(v);
                if (b.reload) |f| f(b);
            },
            .stop => {
                v.sem_nav.requestStop();
                host_icpt.stopLoads(v);
                // A user stop can produce only ERR_ABORTED. If CEF did
                // not report it synchronously, clear the semantic load
                // state here rather than waiting forever for load-end.
                if (v.sem_nav.takeStopRequest()) {
                    self.semanticStopped(v);
                }
            },
            .reload_no_cache => {
                self.beginClientNavigation(v);
                if (b.reload_ignore_cache) |f| f(b);
            },
            _ => {},
        }
    }

    fn navToKept(self: *Host, v: *View, back: bool) void {
        const url = host_past.step(self, v, back) orelse return;
        if (self.refuseNavigation(v, .{ .url = url, .by = .client })) return host_past.elsewhere(v);
        self.beginClientNavigation(v);
        _ = self.loadUrl(v, url);
        self.postNavState(v);
    }

    /// Find-in-page (capability "find"): straight onto the engine's own
    /// find API; results come back through `onFindResult`.
    pub const findInPage = host_find.findInPage;
    pub const findStop = host_find.findStop;
    pub const siteIcon = host_icon.request;

    /// `set_zoom` (capability "zoom"): remember the user level and push
    /// the combined zoom (see `applyZoom` for why the DPR rides along).
    pub fn setZoom(self: *Host, req: proto.SetZoom) void {
        const v = self.find(req.view) orelse return;
        if (v.user_zoom_x100 == req.level_x100) return;
        v.user_zoom_x100 = req.level_x100;
        applyZoom(v);
    }

    /// Turn engine-side accessibility on/off for a view (`a11y_enable`,
    /// capability `a11y`). Enabling is what starts the renderer
    /// producing AX trees — it is not free, so nothing happens until a
    /// client asks. Idempotent; survives a discard via the flag.
    pub fn a11yEnable(self: *Host, req: proto.A11yEnable) void {
        const v = self.find(req.view) orelse return;
        const want = req.enabled != 0;
        if (v.a11y == want) return;
        v.a11y = want;
        if (!want) {
            if (v.ax_tree.len != 0) {
                self.gpa.free(v.ax_tree);
                v.ax_tree = &.{};
            }
            // A re-enable must restate the caret: the client dropped
            // its mirror when the stream stopped.
            v.ax_caret_sent = false;
        }
        applyA11yState(v);
    }

    pub const certDecision = host_sec.certDecision;
    pub const permissionDecision = host_sec.permissionDecision;
    pub const pageHungAnswer = host_hung.pageHungAnswer;
    pub const loginWatch = host_login.loginWatch;
    pub const navHistorySet = host_past.navHistorySet;
    // -- input ---------------------------------------------------------

    pub fn pointer(self: *Host, req: proto.InputPointer) void {
        self.pointerFlags(req, 0);
    }

    /// `pointer` with engine event flags OR'd in that the wire's mods
    /// cannot express: the stream passes its held mouse buttons here, so
    /// a drag carries them on every move.
    pub fn pointerFlags(self: *Host, req: proto.InputPointer, extra_flags: u32) void {
        latStamp("input");
        const v = self.findWake(req.view) orelse return;
        // Live input owns the pointer: drift rests until it is quiet.
        self.motionDriftYield(v);
        const kind: proto.PointerKind = @enumFromInt(req.kind);
        // Keep the replay origin in logical coordinates, before viewPoint's
        // DPI conversion. A live takeover must not resume from the old reach.
        v.motion_ptr = switch (kind) {
            .move, .down, .up => .{ @floatFromInt(req.x), @floatFromInt(req.y) },
            .leave => null,
            _ => v.motion_ptr,
        };
        const pt = viewPoint(v, req.x, req.y);
        var ev = cef.cef_mouse_event_t{
            .x = pt.x,
            .y = pt.y,
            .modifiers = keymap.eventFlags(req.mods) | extra_flags,
        };
        const button: cef.cef_mouse_button_type_t = switch (req.button) {
            1 => cef.MBT_MIDDLE,
            2 => cef.MBT_RIGHT,
            else => cef.MBT_LEFT,
        };
        const clicks: c_int = @max(1, @as(c_int, req.clicks));
        switch (kind) {
            .move => withHostArgs(v, sendMove, .{ &ev, @as(c_int, 0) }),
            .leave => withHostArgs(v, sendMove, .{ &ev, @as(c_int, 1) }),
            .down => withHostArgs(v, sendClick, .{ &ev, button, @as(c_int, 0), clicks }),
            .up => withHostArgs(v, sendClick, .{ &ev, button, @as(c_int, 1), clicks }),
            _ => {},
        }
        if (kind == .down or kind == .up) host_hung.input(v);
    }

    pub fn scroll(self: *Host, req: proto.InputScroll) void {
        self.scrollFlags(req, 0);
    }

    /// `scroll` with extra engine event flags (see `pointerFlags`).
    pub fn scrollFlags(self: *Host, req: proto.InputScroll, extra_flags: u32) void {
        const v = self.findWake(req.view) orelse return;
        self.motionDriftYield(v);
        v.motion_ptr = .{ @floatFromInt(req.x), @floatFromInt(req.y) };
        const pt = viewPoint(v, req.x, req.y);
        var ev = cef.cef_mouse_event_t{
            .x = pt.x,
            .y = pt.y,
            .modifiers = keymap.eventFlags(req.mods) | extra_flags,
        };
        // Protocol dy is positive DOWN; CEF's wheel delta is positive UP.
        // The deltas live in view-rect space too, so they scale with it.
        const d = viewPoint(v, req.dx, req.dy);
        withHostArgs(v, sendWheel, .{ &ev, d.x, -d.y });
        host_hung.input(v);
    }

    pub fn key(self: *Host, req: proto.InputKey) void {
        const v = self.findWake(req.view) orelse return;
        self.keyTo(v, req);
    }

    /// One key edge into `v`. A client that knows no hardware keycode
    /// (MCP, a stream peer) gets the US-keyboard key that produces the
    /// keysym, so the page reads the `KeyboardEvent.code` a real keyboard
    /// event carries instead of an empty one.
    pub fn keyTo(self: *Host, v: *View, req: proto.InputKey) void {
        const mapped = keymap.map(req.keyval);
        self.motionDriftYield(v);
        host_hung.input(v);
        host_login.typing(v);
        var ev = std.mem.zeroes(cef.cef_key_event_t);
        ev.size = @sizeOf(cef.cef_key_event_t);
        ev.modifiers = keymap.eventFlags(req.mods);
        if (mapped.keypad) ev.modifiers |= keymap.flag_is_key_pad;
        ev.windows_key_code = mapped.windows_key_code;
        ev.native_key_code = @bitCast(req.keycode);
        const phys = if (req.keycode == 0) self.physKey(req.keyval) else null;
        if (phys) |pk| ev.native_key_code = @intCast(pk.xkb);
        ev.character = mapped.character;
        ev.unmodified_character = mapped.character;
        const up = @as(proto.KeyKind, @enumFromInt(req.kind)) == .up;
        if (builtin.os.tag == .macos) {
            const e = keymap.macEdge(mapped, req.keycode, phys, ev.modifiers, up);
            ev.native_key_code = e.code;
            ev.character = e.character;
            ev.unmodified_character = e.unmodified;
            ev.modifiers = e.flags;
        }

        if (up) {
            ev.type = cef.KEYEVENT_KEYUP;
            withHostArgs(v, sendKey, .{&ev});
            return;
        }
        ev.type = cef.KEYEVENT_RAWKEYDOWN;
        v.key_ask = if (req.ask != 0) .{ .code = ev.windows_key_code, .keyval = req.keyval, .mods = req.mods } else null;
        withHostArgs(v, sendKey, .{&ev});

        // Text delivery: the committed text wins when the client sent
        // it (dead keys, IME-less compose), otherwise the keysym's own
        // character. Ctrl/Alt chords produce no text.
        const chorded = req.mods & (proto.mod_ctrl | proto.mod_alt) != 0;
        if (req.text.len != 0) {
            var it = std.unicode.Utf8Iterator{ .bytes = req.text, .i = 0 };
            while (it.nextCodepoint()) |cp| charEvent(v, ev, cp);
        } else if (mapped.character != 0 and !chorded) {
            charEvent(v, ev, mapped.character);
        }
    }

    /// The US keyboard layout `physKey` reads, parsed once from the
    /// embedded keymap the MCP typing path encodes against too.
    fn physKey(self: *Host, keysym: u32) ?keymap.PhysKey {
        if (self.us_layout == null) {
            self.us_layout = xkblayout.parse(self.gpa, @import("../wlhost/keymaps.zig").us) catch return null;
        }
        return keymap.physKey(&self.us_layout.?, keysym);
    }

    /// Type `text` as a keyboard does: per character the key that
    /// produces it goes down and up (inside a Shift press when its level
    /// needs one), so the page sees keydown, keypress, input and keyup
    /// with a real `key` and `code`. A character no US key produces
    /// still gets its own keydown/keyup pair, with no physical key.
    pub fn typeKeys(self: *Host, v: *View, text: []const u8) void {
        var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
        while (it.nextCodepointSlice()) |slice| {
            const ks = self.keystroke(slice) orelse continue;
            const shift_sym: u32 = 0xffe1;
            if (ks.shift) self.keyTo(v, .{ .view = v.id, .kind = @intFromEnum(proto.KeyKind.down), .keyval = shift_sym, .keycode = 0, .mods = proto.mod_shift, .text = "" });
            const mods: u32 = if (ks.shift) proto.mod_shift else 0;
            self.keyTo(v, .{ .view = v.id, .kind = @intFromEnum(proto.KeyKind.down), .keyval = ks.keysym, .keycode = 0, .mods = mods, .text = ks.text[0..ks.text_len] });
            self.keyTo(v, .{ .view = v.id, .kind = @intFromEnum(proto.KeyKind.up), .keyval = ks.keysym, .keycode = 0, .mods = mods, .text = "" });
            if (ks.shift) self.keyTo(v, .{ .view = v.id, .kind = @intFromEnum(proto.KeyKind.up), .keyval = shift_sym, .keycode = 0, .mods = 0, .text = "" });
        }
    }

    /// The key that types one UTF-8 character `slice`: its keysym, the
    /// text its down edge carries (none for a named key such as Return,
    /// which types its own character) and whether Shift is held for it.
    /// The one derivation `typeKeys` and replayed typing share.
    pub fn keystroke(self: *Host, slice: []const u8) ?Keystroke {
        const cp = std.unicode.utf8Decode(slice) catch return null;
        const keysym: u32 = switch (cp) {
            '\n', '\r' => 0xff0d,
            '\t' => 0xff09,
            else => keymap.keysymFromCodepoint(cp),
        };
        var ks: Keystroke = .{ .keysym = keysym, .shift = if (self.physKey(keysym)) |pk| pk.shift else false };
        if (!(keysym >= 0xff00 and keysym <= 0xffff) and slice.len <= ks.text.len) {
            @memcpy(ks.text[0..slice.len], slice);
            ks.text_len = @intCast(slice.len);
        }
        return ks;
    }

    pub const motionPackChunk = host_motion.motionPackChunk;
    pub const motionPackFor = host_motion.motionPackFor;
    pub const motionDropConn = host_motion.motionDropConn;
    pub const motionDeinit = host_motion.motionDeinit;
    pub const motionStartPointer = host_motion.motionStartPointer;
    pub const motionStartTyping = host_motion.motionStartTyping;
    pub const motionScroll = host_motion.motionScroll;
    pub const motionClick = host_motion.motionClick;
    pub const motionPump = host_motion.motionPump;
    pub const motionWaitMs = host_motion.motionWaitMs;
    pub const motionCancel = host_motion.motionCancel;
    pub const motionStartReach = host_motion.motionStartReach;
    pub const motionDriftSet = host_motion.motionDriftSet;
    pub const motionDriftYield = host_motion.motionDriftYield;
    pub const drag = host_dragdrop.drag;
    pub const motionDriftFree = host_motion.motionDriftFree;

    /// One CHAR event for `cp`; codepoints outside the BMP need a
    /// surrogate pair because CEF's character field is UTF-16.
    fn charEvent(v: *View, base_ev: cef.cef_key_event_t, cp: u21) void {
        var ev = base_ev;
        ev.type = cef.KEYEVENT_CHAR;
        if (cp <= 0xffff) {
            ev.character = @intCast(cp);
            ev.unmodified_character = ev.character;
            withHostArgs(v, sendKey, .{&ev});
            return;
        }
        const off = cp - 0x10000;
        const units = [2]u16{
            @intCast(0xd800 + (off >> 10)),
            @intCast(0xdc00 + (off & 0x3ff)),
        };
        for (units) |u| {
            ev.character = u;
            ev.unmodified_character = u;
            withHostArgs(v, sendKey, .{&ev});
        }
    }

    pub fn ime(self: *Host, req: proto.InputIme) void {
        const v = self.findWake(req.view) orelse return;
        self.motionDriftYield(v);
        host_login.typing(v);
        var text = std.mem.zeroes(cef.cef_string_t);
        setStr(req.text, &text);
        defer cef.cef_string_utf16_clear(&text);
        switch (@as(proto.ImeKind, @enumFromInt(req.kind))) {
            .compose => {
                const pos: u32 = @bitCast(req.cursor);
                const sel = cef.cef_range_t{ .from = pos, .to = pos };
                withHostArgs(v, imeCompose, .{ &text, &sel });
            },
            .commit => commitText(v, req.text, req.cursor),
            .cancel => withHostArgs(v, imeCancel, .{}),
            _ => {},
        }
    }

    /// Commit `text` into `v`'s focused editable, replacing any
    /// selection — the ONE home for that call, shared by the IME commit
    /// and by `paste`, so the two cannot drift.
    ///
    /// `ime_commit_text` is documented windowless-only, which every
    /// frame-producing view here is (`windowlessInfo`); it is a silent
    /// no-op for the windowed DevTools inspector.
    fn commitText(v: *View, text: []const u8, cursor: i32) void {
        var s = std.mem.zeroes(cef.cef_string_t);
        setStr(text, &s);
        defer cef.cef_string_utf16_clear(&s);
        withHostArgs(v, imeCommit, .{ &s, cursor });
    }

    /// Insert the client's clipboard text at the caret.
    ///
    /// The client pushes the TEXT, not a "paste" command, because the
    /// engine's own clipboard is empty here: `cef_frame_t::paste` would
    /// run a real Paste against nothing, replacing the selection with
    /// nothing. Committing the text is what makes select-all + paste do
    /// what the user meant.
    /// Install the client's popup policy AHEAD of any decision.
    /// `view == 0` is the connection default; anything else is that
    /// view's override, which is how a per-site allow reaches here.
    pub fn popupPolicySet(self: *Host, req: proto.PopupPolicySet) void {
        const allow = req.mode == proto.popup_mode_allow;
        if (req.view == 0) {
            self.popup_default = allow;
            return;
        }
        const v = self.find(req.view) orelse return;
        v.popup_allow = allow;
        v.links_out = req.links != 0;
    }

    pub fn fullscreenExit(self: *Host, req: proto.FullscreenExit) void {
        const v = self.find(req.view) orelse return;
        withHostArgs(v, exitFullscreen, .{});
    }

    /// Insert the client's clipboard text at the caret, as CHAR events.
    ///
    /// NOT `ime_commit_text`: MEASURED (smoke-web stage ob4b, which
    /// failed on exactly this) a standalone commit with no active
    /// composition inserts NOTHING in a windowless browser — the
    /// commit path at `Host.ime` works only because a composition is
    /// live there. `typeText` is the same trusted char-event path
    /// `set_value` and `input_key` use, so a page cannot tell a paste
    /// from a human typing, and it is the one already proven end to
    /// end. Newlines ride through as their own char events, which is
    /// what a real paste into a textarea does.
    pub fn paste(self: *Host, req: proto.InputPaste) void {
        const v = self.findWake(req.view) orelse return;
        self.motionDriftYield(v);
        host_login.typing(v);
        typeText(v, req.text.s);
    }

    /// Answer the client's `clipboard_read` from the selection CEF
    /// reports through `on_text_selection_changed`. A `cut` deletes the
    /// selection only AFTER the answer is posted, so the text can never
    /// be lost to a delete that raced its own reply.
    pub fn clipboardRead(self: *Host, req: proto.ClipboardRead) void {
        const v = self.findWake(req.view) orelse return;
        self.post(proto.EvClipboardText{
            .view = v.id,
            .seq = req.seq,
            .text = .{ .s = v.sel_text },
        });
        if (@as(proto.ClipboardMode, @enumFromInt(req.mode)) != .cut) return;
        if (v.sel_text.len == 0) return;
        const b = v.browser orelse return;
        const get_frame = b.get_main_frame orelse return;
        const frame: *cef.cef_frame_t = get_frame(b) orelse return;
        defer release(&frame.base);
        if (frame.del) |del| del(frame);
    }

    pub const focus = host_focus.request;

    pub const webextSet = host_webext.webextSet;
    pub const webextInstallPrepare = host_webext.webextInstallPrepare;
    pub const webextInstallCommit = host_webext.webextInstallCommit;
    pub const quiesceWebext = host_webext.quiesceWebext;
    pub const publishOrigin = host_webext.publishOrigin;
    pub const unpublishOrigin = host_webext.unpublishOrigin;
    pub const revokeExtension = host_webext.revokeExtension;
    pub const webextRemove = host_webext.webextRemove;
    pub const teardownPopups = host_webext.teardownPopups;
    pub const webextList = host_webext.webextList;
    pub const webextTabs = host_webext.webextTabs;
    pub const postActionsForActiveViews = host_webext.postActionsForActiveViews;
    pub const actionSnapshot = host_webext.actionSnapshot;
    pub const webextActionActivate = host_webext.webextActionActivate;
    pub const popupError = host_webext.popupError;
    pub const removePopupView = host_webext.removePopupView;
    pub const spawnPopup = host_webext.spawnPopup;
    pub const postTabEvent = host_webext.postTabEvent;
    pub const postTabRemoved = host_webext.postTabRemoved;
    pub const postWebextState = host_webext.postWebextState;
    pub const ensureBackground = host_webext.ensureBackground;
    pub const backgroundUp = host_webext.backgroundUp;
    pub const sendToBackground = host_webext.sendToBackground;
    pub const backgroundUrl = host_webext.backgroundUrl;
    pub const spawnBackground = host_webext.spawnBackground;
    pub const teardownBackground = host_webext.teardownBackground;
    pub const injectContentScriptsAll = host_webext.injectContentScriptsAll;
    pub const injectMatchingExtensions = host_webext.injectMatchingExtensions;
    pub const injectExtInto = host_webext.injectExtInto;
    pub const writeManifestJson = host_webext.writeManifestJson;
    pub const writeMessagesJson = host_webext.writeMessagesJson;
    pub const contentScriptMatches = host_webext.contentScriptMatches;
    pub const injectBackground = host_webext.injectBackground;
    pub const writeBackgroundPageScripts = host_webext.writeBackgroundPageScripts;
    pub const onExtMessage = host_webext.onExtMessage;
    pub const extApiCall = host_webext.extApiCall;
    pub const sendExtReply = host_webext.sendExtReply;
    pub const sendExtResult = host_webext.sendExtResult;
    pub const extReplyErr = host_webext.extReplyErr;
    pub const extReplyOk = host_webext.extReplyOk;
    pub const extOpenPopup = host_webext.extOpenPopup;
    pub const webextOpenPopupResult = host_webext.webextOpenPopupResult;
    pub const pushReply = host_webext.pushReply;
    pub const takeReply = host_webext.takeReply;
    pub const failReply = host_webext.failReply;
    pub const repliesAbandonView = host_webext.repliesAbandonView;
    pub const repliesAbandonExt = host_webext.repliesAbandonExt;
    pub const extRouteSend = host_webext.extRouteSend;
    pub const extRequestReload = host_webext.extRequestReload;
    pub const webextPump = host_webext.webextPump;
    pub const extTabsNavigate = host_webext.extTabsNavigate;
    pub const extTabView = host_webext.extTabView;
    pub const extHostAllowed = host_webext.extHostAllowed;
    pub const extTabsExec = host_webext.extTabsExec;
    pub const flushExecAtStart = host_webext.flushExecAtStart;
    pub const extExecResult = host_webext.extExecResult;
    pub const frameById = host_webext.frameById;
    pub const extTabsGetZoom = host_webext.extTabsGetZoom;
    pub const extWebNavFrames = host_webext.extWebNavFrames;
    pub const webNavEvent = host_webext.webNavEvent;
    pub const postNsEvent = host_webext.postNsEvent;
    pub const extTabsSendMessage = host_webext.extTabsSendMessage;
    pub const extPortConnect = host_webext.extPortConnect;
    pub const sendPortOpen = host_webext.sendPortOpen;
    pub const findPort = host_webext.findPort;
    pub const extPortMessage = host_webext.extPortMessage;
    pub const extPortClose = host_webext.extPortClose;
    pub const closePortByGid = host_webext.closePortByGid;
    pub const notifyPortClosed = host_webext.notifyPortClosed;
    pub const portsAbandonView = host_webext.portsAbandonView;
    pub const sendPort = host_webext.sendPort;
    pub const portsAbandonExt = host_webext.portsAbandonExt;
    pub const writeSender = host_webext.writeSender;
    pub const extRouteReply = host_webext.extRouteReply;
    pub const webrequestPump = host_wreq.webrequestPump;
    pub const writeWreqCommand = host_wreq.writeWreqCommand;
    pub const wreqStepDone = host_wreq.wreqStepDone;
    pub const wreqAdvance = host_wreq.wreqAdvance;
    pub const wreqFinish = host_wreq.wreqFinish;
    pub const wreqRetire = host_wreq.wreqRetire;
    pub const wreqDecision = host_wreq.wreqDecision;
    pub const webrequestStats = host_wreq.webrequestStats;
    pub const broadcastChanged = host_wreq.broadcastChanged;
    pub const payloadIsExt = host_wreq.payloadIsExt;
    pub const sendScript = host_sem.sendScript;
    pub const sendScriptToFrame = host_sem.sendScriptToFrame;
    pub const sendScriptToFrameGen = host_sem.sendScriptToFrameGen;
    pub const sendScriptAllFrames = host_sem.sendScriptAllFrames;
    pub const sendExprToFrame = host_sem.sendExprToFrame;
    pub const pushPending = host_sem.pushPending;
    pub const takePending = host_sem.takePending;
    pub const pendingFor = host_sem.pendingFor;
    pub const freePending = host_sem.freePending;
    pub const failPending = host_sem.failPending;
    pub const semanticNavigationStarted = host_sem.semanticNavigationStarted;
    pub const semanticPump = host_sem.semanticPump;
    pub const semSnapshot = host_sem.semSnapshot;
    pub const mapDispatchView = host_sem.mapDispatchView;
    pub const innerReq = host_sem.innerReq;
    pub const semRequest = host_sem.semRequest;
    pub const semAct = host_sem.semAct;
    pub const semActGuarded = host_sem.semActGuarded;
    pub const semExpand = host_sem.semExpand;
    pub const semQuery = host_sem.semQuery;
    pub const semEval = host_sem.semEval;
    pub const sendEvalSpliced = host_sem.sendEvalSpliced;
    pub const semRead = host_sem.semRead;
    pub const semReadIds = host_sem.semReadIds;
    pub const semRearm = host_sem.semRearm;
    pub const semanticStopped = host_sem.semanticStopped;
    pub const onScriptMessage = host_sem.onScriptMessage;
    pub const onTree = host_sem.onTree;
    pub const semActAfterGuard = host_sem.semActAfterGuard;
    pub const onRect = host_sem.onRect;
    pub const onOptionRect = host_sem.onOptionRect;
    pub const onSetValue = host_sem.onSetValue;
    pub const semCommitTyped = host_sem.semCommitTyped;
    pub const semPickOption = host_sem.semPickOption;
    pub const semPickChosen = host_sem.semPickChosen;
    // -- outbound ------------------------------------------------------

    /// Resolve where an event about `view_id` goes and which id-window
    /// base to strip so the frame reads in the owner's namespace again.
    /// Null = the owning connection is gone; drop the event, exactly as
    /// a dead socket would have.
    fn routeFor(self: *Host, view_id: u32) ?RouteTo {
        const rt = self.router orelse return .{ .out = self.out, .base = 0 };
        // A synchronous answer to an observer's own request goes back
        // to that observer, under its alias: the owner never asked.
        if (self.dispatch_alias != 0 and view_id != 0) {
            if (self.aliasOf(self.dispatch_conn, self.dispatch_alias)) |sub| {
                if (sub.target == view_id) {
                    const out = rt.route(rt.ctx, sub.conn) orelse return null;
                    return .{ .out = out, .base = 0, .alias_view = aliasWire(sub) };
                }
            }
        }
        if (view_id == 0) {
            // A view-0 (engine-global) event answers the dispatching
            // connection when there is one.
            if (self.dispatch_conn != 0) {
                const out = rt.route(rt.ctx, self.dispatch_conn) orelse return null;
                return .{ .out = out, .base = 0 };
            }
            return null;
        }
        // Engine-minted ids (inspectors) carry no window; the owner is
        // on the view record. Client-minted ids encode it.
        const owner = if (view_id >= proto.ENGINE_VIEW_BASE)
            (self.findAny(view_id) orelse return null).owner
        else
            view_id / proto.CONN_ID_WINDOW;
        const out = rt.route(rt.ctx, owner) orelse return null;
        return .{
            .out = out,
            .base = if (view_id >= proto.ENGINE_VIEW_BASE) 0 else owner * proto.CONN_ID_WINDOW,
        };
    }

    /// Rewrite a frame's ids from the engine's global namespace into
    /// the owning connection's, per `routeFor`'s base. Every field
    /// carrying a client-minted view id is named here — `view`,
    /// `owner_view`, `popup_view` — plus the context id; a new frame
    /// field naming a view under a FOURTH name must be added or its
    /// events reach the client untranslated. Engine-minted ids
    /// (inspectors) pass through on purpose: the client learned them
    /// untranslated.
    fn toClientIds(value: anytype, base: u32) @TypeOf(value) {
        var v2 = value;
        if (base == 0) return v2;
        inline for (.{ "view", "owner_view", "popup_view" }) |f| {
            if (@hasField(@TypeOf(value), f)) {
                const id = @field(v2, f);
                if (id != 0 and id < proto.ENGINE_VIEW_BASE) @field(v2, f) = id - base;
            }
        }
        if (@hasField(@TypeOf(value), "context")) {
            // Only ephemeral context ids are windowed; persisted ones
            // are the shared namespace and cross the wire verbatim
            // (subtracting base would underflow them).
            if (v2.context >= proto.EPHEMERAL_CTX_BASE) v2.context -= base;
        }
        return v2;
    }

    /// The view id a frame is routed by: `view`, else `owner_view`
    /// (the webext popup family), else null (viewless).
    fn routeKeyOf(value: anytype) ?u32 {
        const T = @TypeOf(value);
        if (@hasField(T, "view")) return @field(value, "view");
        if (@hasField(T, "owner_view")) return @field(value, "owner_view");
        return null;
    }

    /// `view` replaced by `id`: how a frame is re-addressed to an
    /// observer's alias.
    fn withView(value: anytype, id: u32) @TypeOf(value) {
        var v2 = value;
        if (@hasField(@TypeOf(value), "view")) v2.view = id;
        return v2;
    }

    /// Which view-keyed events an observer receives beside the owner
    /// (capability "observe"). `all`: the page's own state, what any
    /// watcher sees. `control`: answers to input, meaningful only for
    /// a driving observer. Everything else is the owner's business
    /// (decisions such as cert, permission, download and popup, the
    /// semantic and a11y streams, engine chrome) and never fans out; a
    /// controlling observer's OWN request is still answered through
    /// `routeFor`.
    fn observedEvent(comptime T: type) enum { no, all, control } {
        return switch (T) {
            proto.EvTitle,
            proto.EvNavState,
            proto.EvLoad,
            proto.EvLoadError,
            proto.EvLoadRetry,
            proto.EvCursor,
            proto.EvFavicon,
            proto.EvScroll,
            proto.EvCrashed,
            => .all,
            // A file chooser is answered by whoever is driving the page
            // (`observerAllows` takes the answer from nobody else).
            proto.EvContextMenu, proto.EvFindResult, proto.EvUpload => .control,
            else => .no,
        };
    }

    /// Deliver `value` about the view `key` to its subscribers. The
    /// dispatching observer always gets what its own request produced
    /// (the reply shape), paused or not; everyone else by
    /// `observedEvent` and their lease.
    fn fanout(self: *Host, target: u32, value: anytype) void {
        const T = @TypeOf(value);
        if (self.subs.items.len == 0 or target == 0) return;
        if (!@hasField(T, "view")) return;
        const kind = comptime observedEvent(T);
        for (self.subs.items) |*s| {
            if (s.target != target) continue;
            const mine = self.dispatch_alias != 0 and s.conn == self.dispatch_conn and s.alias == self.dispatch_alias;
            if (!mine) {
                if (s.paused) continue;
                switch (kind) {
                    .no => continue,
                    .all => {},
                    .control => if (!s.control) continue,
                }
            }
            const out = self.observerOut(s.conn) orelse continue;
            out.post(withView(value, aliasWire(s)), null) catch {};
        }
    }

    /// Post an event, dropping it if the outbox is out of memory: a
    /// missed event must never take the helper down.
    pub fn post(self: *Host, value: anytype) void {
        const T = @TypeOf(value);
        if (comptime (@hasField(T, "view") or @hasField(T, "owner_view"))) {
            const route_key = routeKeyOf(value).?;
            // Observers first: the owner's route below may be gone
            // (its socket died) while subscribers still read.
            self.fanout(route_key, value);
            const r = self.routeFor(route_key) orelse return;
            var v2 = toClientIds(value, r.base);
            if (r.alias_view != 0) v2 = withView(v2, r.alias_view);
            if (self.active_sem_request != 0 and semanticResult(T)) {
                var payload: std.ArrayList(u8) = .empty;
                defer payload.deinit(self.gpa);
                proto.encodePayload(self.gpa, &payload, v2) catch return;
                r.out.post(proto.SemResult{
                    .request = self.active_sem_request,
                    .kind = @intFromEnum(T.tag),
                    .payload = .{ .s = payload.items },
                    .refusal = self.sem_refusal,
                }, null) catch {};
                return;
            }
            r.out.post(v2, null) catch {};
            return;
        }
        // Viewless frame: answer the dispatching connection, else
        // broadcast — the viewless family is engine-global state
        // (webext registry, filter lists), which in Phase 1 keeps its
        // last-writer-wins semantics, so every client observing every
        // change is the coherent reading. The per-connection-overlay
        // question is Phase 4's, decided deliberately, not here.
        const rt = self.router orelse {
            self.out.post(value, null) catch {};
            return;
        };
        if (self.dispatch_conn != 0) {
            if (rt.route(rt.ctx, self.dispatch_conn)) |out| out.post(value, null) catch {};
            return;
        }
        var i: usize = 0;
        const n = rt.count(rt.ctx);
        while (i < n) : (i += 1) {
            if (rt.at(rt.ctx, i)) |out| out.post(value, null) catch {};
        }
    }

    /// Post a GPU frame with its plane descriptors, or drop it.
    ///
    /// Dropping matters here in a way it does not for the memfd path: a
    /// queued dma-buf frame pins BOTH a descriptor per plane and the
    /// buffer behind it, so a client that stops reading would otherwise
    /// exhaust this process's fd table and starve the engine's pool at
    /// the same time. A dropped frame costs nothing — the next one is a
    /// full buffer, not a delta.
    fn postDmabuf(self: *Host, value: proto.FrameDmabuf, fds: []const i32) void {
        const r = self.routeFor(value.view) orelse {
            for (fds) |fd| _ = c.close(fd);
            return;
        };
        if (r.out.pending() >= max_frame_backlog) {
            for (fds) |fd| _ = c.close(fd);
            return;
        }
        r.out.postFds(toClientIds(value, r.base), fds) catch {
            for (fds) |fd| _ = c.close(fd);
        };
    }

    fn setUrl(self: *Host, v: *View, url: []const u8) void {
        const dup = self.gpa.dupe(u8, url) catch return;
        if (v.url.len != 0) self.gpa.free(v.url);
        v.url = dup;
    }

    pub fn setTitle(self: *Host, v: *View, title: []const u8) void {
        const dup = self.gpa.dupe(u8, title) catch return;
        if (v.title.len != 0) self.gpa.free(v.title);
        v.title = dup;
    }

    fn postLoadFinished(self: *Host, v: *const View) void {
        self.post(proto.EvLoad{ .view = v.id, .state = @intFromEnum(proto.LoadState.finished), .url = v.url });
    }

    pub fn postNavState(self: *Host, v: *View) void {
        const b = v.browser;
        const can_back: u8 = @intFromBool(host_past.canBack(v, b != null and browserInt(b, "can_go_back") != 0));
        const can_fwd: u8 = @intFromBool(host_past.canForward(v, b != null and browserInt(b, "can_go_forward") != 0));
        const loading: u8 = if (v.initial_url != null or (b != null and browserInt(b, "is_loading") != 0)) 1 else 0;
        v.nav_back = can_back != 0;
        v.nav_fwd = can_fwd != 0;
        v.nav_loading = loading != 0;
        self.post(proto.EvNavState{
            .view = v.id,
            .can_back = can_back,
            .can_fwd = can_fwd,
            .loading = loading,
            .url = v.initial_url orelse v.url,
        });
    }
};

pub var g_host: ?*Host = null;

/// One `sketerm-web: ` diagnostic line on stderr, where the rigs read the helper's log; an overlong line is cut, never dropped.
pub fn logLine(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(buf[0 .. buf.len - 1]);
    w.print("sketerm-web: " ++ fmt, args) catch {};
    buf[w.end] = '\n';
    _ = c.write(2, &buf, w.end + 1);
}

const ViewConstructionTest = struct {
    const Failure = enum { none, browser, memfd, truncate, map, announce };

    failure: Failure = .none,
    seed_semantic: bool = false,
    semantic_seeded: bool = false,
    browser_calls: usize = 0,
    last_fd: c_int = -1,
    last_map: ?FrameMap = null,

    var fake_browser: cef.cef_browser_t = undefined;

    fn ops(self: *ViewConstructionTest) BrowserSpawnOps {
        return .{
            .ctx = self,
            .create_browser = createBrowser,
            .create_memfd = createMemfd,
            .truncate = truncate,
            .map = map,
            .announce = announce,
        };
    }

    fn state(ctx: ?*anyopaque) *ViewConstructionTest {
        return @ptrCast(@alignCast(ctx.?));
    }

    /// fd 2 pointed at `/dev/null` while a test drives an engine path
    /// that deliberately prints a diagnostic.
    ///
    /// The Zig build runner re-prints ANY stderr a test binary produced
    /// under a red `failed command:` header, even for a step that
    /// SUCCEEDED, so an expected diagnostic reads as a failing test to
    /// everyone running `zig build test-web`. Silence is scoped to the
    /// one call that provokes it; a real assertion failure still prints,
    /// because the runner reports those over its own pipe.
    const StderrHush = struct {
        saved: c_int = -1,

        fn begin() StderrHush {
            const saved = c.dup(2);
            if (saved < 0) return .{};
            const devnull = c.open("/dev/null", c.O_WRONLY);
            if (devnull < 0) {
                _ = c.close(saved);
                return .{};
            }
            _ = c.dup2(devnull, 2);
            _ = c.close(devnull);
            return .{ .saved = saved };
        }

        fn end(self: StderrHush) void {
            if (self.saved < 0) return;
            _ = c.dup2(self.saved, 2);
            _ = c.close(self.saved);
        }
    };

    fn browserId(_: [*c]cef.cef_browser_t) callconv(.c) c_int {
        return 0;
    }

    fn createBrowser(ctx: ?*anyopaque, _: *Host, v: *View, _: []const u8) ?*cef.cef_browser_t {
        const self = state(ctx);
        self.browser_calls += 1;
        if (self.seed_semantic) {
            const nodes = [_]semantic.InNode{.{ .id = 1, .role = "document", .name = "owned semantic state" }};
            v.sem.apply(.{ .doc = 1, .nodes = &nodes }) catch return null;
            self.semantic_seeded = true;
        }
        if (self.failure == .browser) return null;
        fake_browser = std.mem.zeroes(cef.cef_browser_t);
        fake_browser.get_identifier = browserId;
        return &fake_browser;
    }

    fn createMemfd(ctx: ?*anyopaque) ?c_int {
        const self = state(ctx);
        if (self.failure == .memfd) return null;
        const fd = Host.createMemfdSystem(null) orelse return null;
        self.last_fd = fd;
        return fd;
    }

    fn truncate(ctx: ?*anyopaque, fd: c_int, size: usize) bool {
        if (state(ctx).failure == .truncate) return false;
        return Host.truncateSystem(null, fd, size);
    }

    fn map(ctx: ?*anyopaque, size: usize, shared: bool, fd: c_int) ?FrameMap {
        const self = state(ctx);
        if (self.failure == .map) return null;
        const mapping = Host.mapSystem(null, size, shared, fd) orelse return null;
        self.last_map = mapping;
        return mapping;
    }

    fn announce(ctx: ?*anyopaque, host: *Host, v: *View, fd: c_int) !void {
        if (state(ctx).failure == .announce) return error.InjectedAnnouncementFailure;
        try Host.announceBufferSystem(null, host, v, fd);
    }

    fn expectReleased(self: *const ViewConstructionTest) !void {
        if (self.last_fd >= 0) try std.testing.expect(c.fcntl(self.last_fd, c.F_GETFD) < 0);
        // Not `mincore`, which answers 0 for unmapped memory on macOS.
        if (self.last_map) |mapping| try std.testing.expect(c.msync(mapping.ptr, mapping.len, c.MS_ASYNC) != 0);
    }

    fn req(id: u32, context: u32) proto.ViewCreate {
        return .{ .view = id, .w = 8, .h = 8, .scale_x1000 = 1000, .context = context };
    }

    fn closeOutboxFds(out: *proto.Outbox) void {
        while (out.front()) |msg| {
            for (msg.fdSlice()) |fd| _ = c.close(fd);
            out.advance(msg.bytes.len);
        }
    }

    fn allocationCase(gpa: std.mem.Allocator) !void {
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        defer closeOutboxFds(&out);
        var host = Host.init(gpa, &out);
        defer host.deinit();

        // Exact capacity makes the second append an allocation point.
        try host.views.ensureTotalCapacityPrecise(gpa, 1);
        const prior = try host.registerView(req(41, 0));
        var injected: ViewConstructionTest = .{};
        var spawn_ops = injected.ops();
        if (host.createViewAtWith(req(42, 0), "", &spawn_ops)) |_| {
            try std.testing.expectEqual(@as(usize, 2), host.viewCount());
            try std.testing.expect(host.find(41) == prior);
            host.destroyView(42);
            closeOutboxFds(&out);
            try injected.expectReleased();
        } else |err| {
            try std.testing.expectEqual(@as(usize, 1), host.viewCount());
            try std.testing.expect(host.find(41) == prior);
            try std.testing.expect(host.find(42) == null);
            return err;
        }
    }
};

const MediaTest = struct {
    var browser: cef.cef_browser_t = undefined;
    var browser_host: cef.cef_browser_host_t = undefined;
    var frame: cef.cef_frame_t = undefined;
    var registration: cef.cef_registration_t = undefined;
    var observer: ?*cef.cef_dev_tools_message_observer_t = null;
    var refused_registration = false;
    var refused_submission = false;
    var queued_id: c_int = 0;
    var fedcm_ids: c_int = 0;
    var navigations: usize = 0;
    var registration_releases: usize = 0;
    var closes: usize = 0;
    var create_url_empty = false;
    var frame_url: []const u8 = "about:blank";
    var loaded_url: [128]u8 = undefined;
    var loaded_len: usize = 0;
    var throttles: usize = 0;

    fn reset() void {
        browser = std.mem.zeroes(cef.cef_browser_t);
        browser_host = std.mem.zeroes(cef.cef_browser_host_t);
        frame = std.mem.zeroes(cef.cef_frame_t);
        registration = std.mem.zeroes(cef.cef_registration_t);
        browser.get_identifier = identifier;
        browser.get_host = getHost;
        browser.get_main_frame = getFrame;
        browser_host.add_dev_tools_message_observer = addObserver;
        browser_host.execute_dev_tools_method = execute;
        browser_host.close_browser = closeBrowser;
        frame.load_url = load;
        frame.get_url = getUrl;
        frame.is_main = isMain;
        registration.base.release = releaseRegistration;
        observer = null;
        refused_registration = false;
        refused_submission = false;
        queued_id = 0;
        navigations = 0;
        registration_releases = 0;
        closes = 0;
        create_url_empty = false;
        frame_url = "about:blank";
        loaded_len = 0;
        throttles = 0;
    }

    fn identifier(_: [*c]cef.cef_browser_t) callconv(.c) c_int {
        return 71;
    }
    fn otherIdentifier(_: [*c]cef.cef_browser_t) callconv(.c) c_int {
        return 72;
    }
    fn getHost(_: [*c]cef.cef_browser_t) callconv(.c) [*c]cef.cef_browser_host_t {
        return &browser_host;
    }
    fn getFrame(_: [*c]cef.cef_browser_t) callconv(.c) [*c]cef.cef_frame_t {
        return &frame;
    }
    fn isMain(_: [*c]cef.cef_frame_t) callconv(.c) c_int {
        return 1;
    }
    fn getUrl(_: [*c]cef.cef_frame_t) callconv(.c) cef.cef_string_userfree_t {
        const url = cef.cef_string_userfree_utf16_alloc();
        if (url != null) setStr(frame_url, url);
        return url;
    }
    fn addObserver(_: [*c]cef.cef_browser_host_t, arg: [*c]cef.cef_dev_tools_message_observer_t) callconv(.c) [*c]cef.cef_registration_t {
        if (refused_registration) {
            releaseArg(arg);
            return null;
        }
        observer = arg;
        return &registration;
    }
    fn releaseRegistration(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
        registration_releases += 1;
        const obs = observer.?;
        observer = null;
        release(&obs.base);
        return 1;
    }
    fn execute(_: [*c]cef.cef_browser_host_t, _: c_int, method: [*c]const cef.cef_string_t, params: [*c]cef.cef_dictionary_value_t) callconv(.c) c_int {
        defer releaseArg(params);
        if (refused_submission) return 0;
        var name = Utf8.init(method);
        defer name.free();
        // The sign-in domain is enabled on every page view by default (`cefhost/fedcm.zig`); it is not one of
        // the methods these tests acknowledge, so it gets ids of its own.
        if (std.mem.startsWith(u8, name.slice(), "FedCm.")) {
            fedcm_ids += 1;
            return 1_000_000 + fedcm_ids;
        }
        if (std.mem.eql(u8, name.slice(), "Emulation.setCPUThrottlingRate")) throttles += 1;
        queued_id += 1;
        return queued_id;
    }
    fn closeBrowser(_: [*c]cef.cef_browser_host_t, _: c_int) callconv(.c) void {
        closes += 1;
    }
    fn load(_: [*c]cef.cef_frame_t, url: [*c]const cef.cef_string_t) callconv(.c) void {
        navigations += 1;
        var text = Utf8.init(url);
        defer text.free();
        loaded_len = @min(loaded_url.len, text.slice().len);
        @memcpy(loaded_url[0..loaded_len], text.slice()[0..loaded_len]);
    }
    fn create(_: ?*anyopaque, _: *Host, _: *View, url: []const u8) ?*cef.cef_browser_t {
        create_url_empty = url.len == 0;
        return &browser;
    }
    fn result(id: c_int, success: bool) void {
        const obs = observer.?;
        obs.on_dev_tools_method_result.?(obs, &browser, id, if (success) 1 else 0, null, 0);
    }
    fn expectFailure(out: *proto.Outbox, expected_id: u32) !void {
        var count: usize = 0;
        while (out.front()) |msg| {
            var reader = proto.Reader.init(msg.bytes);
            while (try reader.next()) |wire| {
                if (wire.tag != .ev_view_create_failed) continue;
                const failure = try proto.decode(proto.EvViewCreateFailed, wire.payload);
                try std.testing.expectEqual(expected_id, failure.view);
                try std.testing.expect(failure.reason.len != 0);
                count += 1;
            }
            out.advance(msg.bytes.len);
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
};

test "live pointer and wheel input reanchor replay in logical coordinates and leave clears it" {
    const t = std.testing;
    try t.expect(apiHash());
    const Sink = struct {
        var last: [2]c_int = .{ 0, 0 };
        fn move(_: [*c]cef.cef_browser_host_t, ev: [*c]const cef.cef_mouse_event_t, _: c_int) callconv(.c) void {
            last = .{ ev.*.x, ev.*.y };
        }
        fn click(_: [*c]cef.cef_browser_host_t, ev: [*c]const cef.cef_mouse_event_t, _: cef.cef_mouse_button_type_t, _: c_int, _: c_int) callconv(.c) void {
            last = .{ ev.*.x, ev.*.y };
        }
        fn wheel(_: [*c]cef.cef_browser_host_t, ev: [*c]const cef.cef_mouse_event_t, _: c_int, _: c_int) callconv(.c) void {
            last = .{ ev.*.x, ev.*.y };
        }
    };
    MediaTest.reset();
    MediaTest.browser_host.send_mouse_move_event = Sink.move;
    MediaTest.browser_host.send_mouse_click_event = Sink.click;
    MediaTest.browser_host.send_mouse_wheel_event = Sink.wheel;
    const saved_lever = scale_lever;
    defer setScaleLever(saved_lever);
    setScaleLever(.zoom);
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.deinit();
    const v = try host.registerView(.{ .view = 98, .w = 800, .h = 600, .scale_x1000 = 2000, .context = 0 });
    v.browser = &MediaTest.browser;
    v.motion_ptr = .{ 10, 20 };
    const drift = try t.allocator.create(host_motion.Drift);
    drift.* = .{ .conn = 0, .rng = .init(77) };
    v.motion_drift = drift;

    for ([_]proto.PointerKind{ .move, .down, .up }, 0..) |kind, index| {
        // A manual edge must discard the old segment as well as its origin.
        drift.moves = try t.allocator.dupe(@import("../motion/replay.zig").Move, &.{.{ .t = 0, .x = 12, .y = 22 }});
        const x: i32 = @intCast(100 + index * 10);
        const y: i32 = @intCast(150 + index * 10);
        host.pointerFlags(.{ .view = v.id, .kind = @intFromEnum(kind), .x = x, .y = y, .button = 0, .clicks = 1, .mods = 0 }, 0);
        try t.expectEqualDeep([2]f64{ @floatFromInt(x), @floatFromInt(y) }, v.motion_ptr.?);
        try t.expectEqualDeep([2]c_int{ x * 2, y * 2 }, Sink.last);
        try t.expectEqual(@as(usize, 0), drift.moves.len);
        try t.expect(drift.clock.rest_until > 0);
    }
    host.scroll(.{ .view = v.id, .x = 400, .y = 200, .dx = 0, .dy = 10, .mods = 0 });
    try t.expectEqualDeep([2]f64{ 400, 200 }, v.motion_ptr.?);
    try t.expectEqualDeep([2]c_int{ 800, 400 }, Sink.last);
    host.pointer(.{ .view = v.id, .kind = @intFromEnum(proto.PointerKind.leave), .x = 400, .y = 200, .button = 0, .clicks = 1, .mods = 0 });
    try t.expect(v.motion_ptr == null);
    host.pointer(.{ .view = v.id, .kind = @intFromEnum(proto.PointerKind.move), .x = 60, .y = 70, .button = 0, .clicks = 1, .mods = 0 });
    try t.expectEqualDeep([2]f64{ 60, 70 }, v.motion_ptr.?);
}

test "a view_screen naming a view not created yet is held, taken at registration and dropped with its id" {
    const t = std.testing;
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.deinit();
    const def = screengeom.headless_screen_default;
    // Without the hold (a helper withholding view-screen-early) it is dropped.
    try host.setScreen(screengeom.headless(81, def, 800, 600), false);
    for (host.pending_screen) |s| try t.expectEqual(@as(u32, 0), s.view);
    try host.setScreen(screengeom.headless(81, def, 800, 600), true);
    // A later report for the same id replaces the held one.
    const later = screengeom.headless(81, def, 1000, 700);
    try host.setScreen(later, true);
    const v = try host.registerView(ViewConstructionTest.req(81, 0));
    try t.expectEqual(later, v.screen.?);
    for (host.pending_screen) |s| try t.expectEqual(@as(u32, 0), s.view);
    // A report for a view that never arrives goes with its id.
    try host.setScreen(screengeom.headless(82, def, 800, 600), true);
    host.destroyView(82);
    for (host.pending_screen) |s| try t.expectEqual(@as(u32, 0), s.view);
    // A full table refuses rather than evicting another view's report.
    for (0..proto.MAX_POLICY_VIEWS) |i| try host.setScreen(screengeom.headless(100 + @as(u32, @intCast(i)), def, 800, 600), true);
    try t.expectError(error.TooManyPendingScreens, host.setScreen(screengeom.headless(99, def, 800, 600), true));
}

test "media initial navigation waits for execution success and hides bootstrap blank completion" {
    try std.testing.expect(apiHash());
    MediaTest.reset();
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    host.inline_mode = true;
    g_host = &host;
    defer g_host = null;
    var ops = system_browser_spawn_ops;
    ops.create_browser = MediaTest.create;
    try host.setEmulation(.{ .view = 52, .color_scheme = 1 });
    try host.setEmulation(.{ .view = 51, .color_scheme = 2, .scale_x1000 = 1500 });
    host.destroyView(52);
    try host.setEmulation(.{ .view = 51, .reduced_motion = 1 });
    try host.createViewAtWith(ViewConstructionTest.req(51, 0), "https://first.test/", &ops);
    const v = host.find(51).?;
    try std.testing.expect(MediaTest.create_url_empty);
    try std.testing.expectEqual(@as(u16, 1500), v.scale_x1000);
    try std.testing.expectEqual(@as(u8, 2), v.media.color_scheme);
    try std.testing.expectEqual(@as(u8, 1), v.media.reduced_motion);
    try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
    try std.testing.expect(!v.media_ack.?.acknowledged);
    onLoadStart(null, &MediaTest.browser, &MediaTest.frame, 0);
    onLoadEnd(null, &MediaTest.browser, &MediaTest.frame, 200);
    onLoadingStateChange(null, &MediaTest.browser, 0, 0, 0);
    host.watchdog(nowMs());
    try std.testing.expect(v.nav_loading);
    try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
    while (out.front()) |msg| {
        var reader = proto.Reader.init(msg.bytes);
        while (try reader.next()) |wire| {
            try std.testing.expect(wire.tag != .ev_load);
            if (wire.tag == .ev_nav_state) {
                const nav = try proto.decode(proto.EvNavState, wire.payload);
                try std.testing.expectEqual(@as(u8, 1), nav.loading);
                try std.testing.expectEqualStrings("https://first.test/", nav.url);
            }
        }
        out.advance(msg.bytes.len);
    }
    const first_id = v.media_ack.?.message_id;
    try host.setEmulation(.{ .view = 51, .color_scheme = 1 });
    try host.setEmulation(.{ .view = 51 });
    try std.testing.expectEqual(@as(u16, 1500), v.media.scale_x1000);
    try std.testing.expectEqual(@as(u8, 1), v.media.reduced_motion);
    try std.testing.expect(v.media_ack.?.message_id != first_id);
    MediaTest.result(first_id, true);
    var other_browser = MediaTest.browser;
    other_browser.get_identifier = MediaTest.otherIdentifier;
    MediaTest.observer.?.on_dev_tools_method_result.?(MediaTest.observer.?, &other_browser, MediaTest.queued_id, 1, null, 0);
    host.watchdog(nowMs());
    try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
    MediaTest.result(MediaTest.queued_id, true);
    try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
    host.watchdog(nowMs());
    try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
    try std.testing.expectEqualStrings("https://first.test/", MediaTest.loaded_url[0..MediaTest.loaded_len]);
    onLoadEnd(null, &MediaTest.browser, &MediaTest.frame, 200);
    onLoadingStateChange(null, &MediaTest.browser, 0, 0, 0);
    try std.testing.expect(v.nav_loading);
    MediaTest.frame_url = "https://first.test/";
    onLoadStart(null, &MediaTest.browser, &MediaTest.frame, 0);
    try std.testing.expect(v.initial_url == null);
    onLoadEnd(null, &MediaTest.browser, &MediaTest.frame, 200);
    onLoadingStateChange(null, &MediaTest.browser, 0, 0, 0);
    try std.testing.expect(!v.nav_loading);
    const media_id = MediaTest.queued_id;
    for ([_]u16{ 500, 4000 }) |scale| {
        try host.setEmulation(.{ .view = 51, .scale_x1000 = scale });
        try host.setEmulation(.{ .view = 51 });
        try std.testing.expectEqual(scale, v.scale_x1000);
        try std.testing.expectEqual(scale, v.media.scale_x1000);
        try std.testing.expectEqual(physicalOf(v.w, scale), v.pw);
        try std.testing.expectEqual(physicalOf(v.h, scale), v.ph);
        try std.testing.expectEqual(media_id, MediaTest.queued_id);
        try std.testing.expectEqual(@as(u8, 1), v.media.color_scheme);
        try std.testing.expectEqual(@as(u8, 1), v.media.reduced_motion);
    }
    host.destroyView(51);
    try std.testing.expectEqual(@as(usize, 1), MediaTest.registration_releases);
}

test "hidden scrollbars hold the first document until their own acknowledgment, and a rejection fails the view" {
    try std.testing.expect(apiHash());
    for ([_]bool{ true, false }) |accepted| {
        MediaTest.reset();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        host.inline_mode = true;
        g_host = &host;
        defer g_host = null;
        var ops = system_browser_spawn_ops;
        ops.create_browser = MediaTest.create;
        // Media and scrollbars together: two messages, both must succeed.
        try host.setEmulation(.{ .view = 61, .color_scheme = 2, .scrollbars = @intFromEnum(proto.Scrollbars.hidden) });
        try host.createViewAtWith(ViewConstructionTest.req(61, 0), "https://first.test/", &ops);
        const v = host.find(61).?;
        try std.testing.expect(MediaTest.create_url_empty);
        const ack = v.media_ack.?;
        try std.testing.expect(ack.message_id > 0 and ack.scrollbar_id > 0 and ack.message_id != ack.scrollbar_id);
        MediaTest.result(ack.message_id, true);
        host.watchdog(nowMs());
        try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
        MediaTest.result(ack.scrollbar_id, accepted);
        host.watchdog(nowMs());
        if (accepted) {
            try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
            try std.testing.expectEqualStrings("https://first.test/", MediaTest.loaded_url[0..MediaTest.loaded_len]);
            host.destroyView(61);
        } else {
            try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
            try std.testing.expect(host.find(61) == null);
            try MediaTest.expectFailure(&out, 61);
        }
    }
    // Scrollbars alone still defer the first document: no media message is sent.
    MediaTest.reset();
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    host.inline_mode = true;
    g_host = &host;
    defer g_host = null;
    var ops = system_browser_spawn_ops;
    ops.create_browser = MediaTest.create;
    try host.setEmulation(.{ .view = 62, .scrollbars = @intFromEnum(proto.Scrollbars.hidden) });
    try host.createViewAtWith(ViewConstructionTest.req(62, 0), "https://only.test/", &ops);
    const v = host.find(62).?;
    try std.testing.expect(MediaTest.create_url_empty);
    try std.testing.expectEqual(@as(c_int, 0), v.media_ack.?.message_id);
    try std.testing.expectEqual(@as(c_int, 1), MediaTest.queued_id);
    MediaTest.result(v.media_ack.?.scrollbar_id, true);
    host.watchdog(nowMs());
    try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
    host.destroyView(62);
}

test "media rejection timeout browser destruction and submission refusal preserve unrelated views" {
    try std.testing.expect(apiHash());
    const Case = enum { rejection, timeout, late_result, generation, browser_destroyed, submission, registration, teardown, stop };
    for (std.enums.values(Case)) |case| {
        MediaTest.reset();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        host.inline_mode = true;
        g_host = &host;
        defer g_host = null;
        const prior = try host.registerView(ViewConstructionTest.req(61, 0));
        var survivor = MediaTest.browser;
        survivor.get_identifier = MediaTest.otherIdentifier;
        survivor.get_host = null;
        prior.browser = &survivor;
        prior.cef_id = 72;
        var ops = system_browser_spawn_ops;
        ops.create_browser = MediaTest.create;
        MediaTest.refused_registration = case == .registration;
        MediaTest.refused_submission = case == .submission;
        try host.setEmulation(.{ .view = 62, .color_scheme = 2 });
        try host.createViewAtWith(ViewConstructionTest.req(62, 0), "https://never.test/", &ops);
        var held: ?*cef.cef_dev_tools_message_observer_t = null;
        if (MediaTest.observer) |obs| {
            obs.base.add_ref.?(&obs.base);
            held = obs;
        }
        defer if (held) |obs| release(&obs.base);
        switch (case) {
            .rejection => MediaTest.result(MediaTest.queued_id, false),
            .timeout => host.watchdog(host.find(62).?.media_ack.?.deadline_ms),
            .late_result => {
                host.find(62).?.media_ack.?.deadline_ms = nowMs() - 1;
                MediaTest.result(MediaTest.queued_id, true);
            },
            .generation => host.find(62).?.media_generation += 1,
            .browser_destroyed => onBeforeClose(null, &MediaTest.browser),
            .teardown => host.destroyView(62),
            .stop => host.navAction(.{ .view = 62, .action = @intFromEnum(proto.NavAct.stop) }),
            .submission, .registration => {},
        }
        host.watchdog(nowMs());
        try std.testing.expect(host.find(62) == null);
        try std.testing.expect(host.find(61) == prior);
        try std.testing.expectEqual(@as(usize, 1), host.viewCount());
        try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
        try MediaTest.expectFailure(&out, 62);
        if (held) |obs| {
            obs.on_dev_tools_method_result.?(obs, &MediaTest.browser, MediaTest.queued_id, 1, null, 0);
            obs.on_dev_tools_agent_detached.?(obs, &MediaTest.browser);
            host.watchdog(nowMs());
            try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
            try std.testing.expect(out.empty());
        }
        try std.testing.expectEqual(@as(usize, if (case == .registration) 0 else 1), MediaTest.registration_releases);
        try std.testing.expectEqual(@as(usize, if (case == .browser_destroyed) 0 else 1), MediaTest.closes);
        try std.testing.expect(prior.browser == &survivor);
        host.navigate(.{ .view = 61, .url = "https://survives.test/" });
        try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
        try std.testing.expectEqualStrings("https://survives.test/", MediaTest.loaded_url[0..MediaTest.loaded_len]);
    }
}

test "live media patches defer navigation and contain submission failures to their view" {
    try std.testing.expect(apiHash());
    MediaTest.reset();
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    host.inline_mode = true;
    g_host = &host;
    defer g_host = null;
    var ops = system_browser_spawn_ops;
    ops.create_browser = MediaTest.create;
    try host.createViewAtWith(ViewConstructionTest.req(71, 0), "https://live.test/", &ops);
    const v = host.find(71).?;
    const other = try host.registerView(ViewConstructionTest.req(72, 0));
    try host.setEmulation(.{ .view = 71, .color_scheme = 2, .reduced_motion = 1, .scale_x1000 = 500 });
    host.navigate(.{ .view = 71, .url = "https://patched.test/" });
    try host.setEmulation(.{ .view = 71 });
    host.watchdog(nowMs());
    try std.testing.expect(v.nav_loading);
    try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
    try std.testing.expectEqual(@as(u16, 500), v.scale_x1000);
    MediaTest.result(v.media_ack.?.message_id, true);
    host.watchdog(nowMs());
    try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
    try std.testing.expectEqualStrings("https://patched.test/", MediaTest.loaded_url[0..MediaTest.loaded_len]);
    MediaTest.frame_url = "https://patched.test/";
    onLoadStart(null, &MediaTest.browser, &MediaTest.frame, 0);
    MediaTest.refused_submission = true;
    try host.setEmulation(.{ .view = 71, .reduced_motion = 2 });
    try std.testing.expect(host.find(71) == null);
    try std.testing.expect(host.find(72) == other);
    try MediaTest.expectFailure(&out, 71);
    try std.testing.expectEqual(@as(usize, 1), MediaTest.registration_releases);
}

test "a DevTools agent detach re-applies media emulation and the throttle instead of failing the view" {
    try std.testing.expect(apiHash());
    MediaTest.reset();
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    host.inline_mode = true;
    g_host = &host;
    defer g_host = null;
    var ops = system_browser_spawn_ops;
    ops.create_browser = MediaTest.create;
    try host.setEmulation(.{ .view = 81, .color_scheme = 2 });
    try host.createViewAtWith(ViewConstructionTest.req(81, 0), "https://first.test/", &ops);
    const v = host.find(81).?;
    // A detach while the first acknowledgment is pending: it is re-sent, the first document still waits for it.
    const first = v.media_ack.?.message_id;
    MediaTest.observer.?.on_dev_tools_agent_detached.?(MediaTest.observer.?, &MediaTest.browser);
    host.watchdog(nowMs());
    try std.testing.expect(host.find(81) == v);
    try std.testing.expect(v.media_ack.?.message_id > first);
    try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
    MediaTest.result(v.media_ack.?.message_id, true);
    host.watchdog(nowMs());
    try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
    // A detach on a settled view re-applies media and a non-default throttle; a navigation meanwhile waits.
    v.perf.throttle_x100 = 400;
    const settled = MediaTest.queued_id;
    MediaTest.observer.?.on_dev_tools_agent_detached.?(MediaTest.observer.?, &MediaTest.browser);
    host.watchdog(nowMs());
    try std.testing.expect(host.find(81) == v);
    try std.testing.expect(v.media_ack.?.message_id > settled);
    try std.testing.expectEqual(@as(usize, 1), MediaTest.throttles);
    host.navigate(.{ .view = 81, .url = "https://second.test/" });
    try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
    MediaTest.result(v.media_ack.?.message_id, true);
    host.watchdog(nowMs());
    try std.testing.expectEqual(@as(usize, 2), MediaTest.navigations);
    try std.testing.expectEqualStrings("https://second.test/", MediaTest.loaded_url[0..MediaTest.loaded_len]);
    // Handled once: another watchdog sends nothing more.
    const quiet = MediaTest.queued_id;
    host.watchdog(nowMs());
    try std.testing.expectEqual(quiet, MediaTest.queued_id);
    // Only an override that cannot be re-submitted fails the view.
    MediaTest.refused_submission = true;
    MediaTest.observer.?.on_dev_tools_agent_detached.?(MediaTest.observer.?, &MediaTest.browser);
    host.watchdog(nowMs());
    try std.testing.expect(host.find(81) == null);
    try MediaTest.expectFailure(&out, 81);
}

const DeferredSettleTest = struct {
    var request_url: []const u8 = "";

    fn getUrl(_: [*c]cef.cef_request_t) callconv(.c) cef.cef_string_userfree_t {
        const url = cef.cef_string_userfree_utf16_alloc();
        if (url != null) setStr(request_url, url);
        return url;
    }
    fn rel(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
        return 0;
    }
    fn browse(url: []const u8) c_int {
        request_url = url;
        var request = std.mem.zeroes(cef.cef_request_t);
        request.base.release = rel;
        request.get_url = getUrl;
        return onBeforeBrowse(null, &MediaTest.browser, &MediaTest.frame, &request, 0, 0);
    }
    fn loadError(code: cef.cef_errorcode_t, url: []const u8) void {
        var failed = std.mem.zeroes(cef.cef_string_t);
        setStr(url, &failed);
        defer cef.cef_string_utf16_clear(&failed);
        onLoadError(null, &MediaTest.browser, &MediaTest.frame, code, null, &failed);
    }
    /// Drain the outbox; the loading byte of the last nav state, null without one. Fails on a create failure.
    fn lastLoading(out: *proto.Outbox) !?u8 {
        var last: ?u8 = null;
        while (out.front()) |msg| {
            var reader = proto.Reader.init(msg.bytes);
            while (try reader.next()) |wire| {
                if (wire.tag == .ev_view_create_failed) return error.UnexpectedCreateFailure;
                if (wire.tag == .ev_nav_state) last = (try proto.decode(proto.EvNavState, wire.payload)).loading;
            }
            out.advance(msg.bytes.len);
        }
        return last;
    }
};

test "every terminal outcome of the deferred first navigation settles loading once" {
    try std.testing.expect(apiHash());
    const Case = enum { started_then_aborted, aborted_unbrowsed, superseded_abort, budget_refusal };
    for (std.enums.values(Case)) |case| {
        MediaTest.reset();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        host.inline_mode = true;
        g_host = &host;
        defer g_host = null;
        if (case == .budget_refusal) host.netPolicySet(.{
            .view = 81,
            .serial = 1,
            .flags = 0,
            .block_types = 0,
            .allow_schemes = netpolicy.default_schemes,
            .max_requests = 0,
            .max_bytes = 0,
            .max_navigations = 0,
            .deadline_ms = 100_000,
            .allow_top = &.{"deferred.test"},
            .allow_sub = &.{},
        });
        var ops = system_browser_spawn_ops;
        ops.create_browser = MediaTest.create;
        try host.setEmulation(.{ .view = 81, .color_scheme = 2 });
        try host.createViewAtWith(ViewConstructionTest.req(81, 0), "https://deferred.test/", &ops);
        const v = host.find(81).?;
        MediaTest.result(MediaTest.queued_id, true);
        host.watchdog(nowMs());
        try std.testing.expectEqual(@as(usize, 1), MediaTest.navigations);
        try std.testing.expectEqual(@as(?u8, 1), try DeferredSettleTest.lastLoading(&out));
        switch (case) {
            // A 204/205, a refused download or any abort after the engine took the navigation.
            .started_then_aborted => {
                try std.testing.expectEqual(@as(c_int, 0), DeferredSettleTest.browse("https://deferred.test/"));
                try std.testing.expect(v.initial_url == null);
                DeferredSettleTest.loadError(cef.ERR_ABORTED, "https://deferred.test/");
            },
            .aborted_unbrowsed => {
                DeferredSettleTest.loadError(cef.ERR_ABORTED, "https://deferred.test/");
                try std.testing.expect(v.initial_url == null);
            },
            .superseded_abort => {
                DeferredSettleTest.loadError(cef.ERR_ABORTED, "https://older.test/");
                try std.testing.expect(v.initial_url != null);
                onLoadingStateChange(null, &MediaTest.browser, 1, 0, 0);
                try std.testing.expectEqual(@as(?u8, 1), try DeferredSettleTest.lastLoading(&out));
                DeferredSettleTest.loadError(cef.ERR_ABORTED, "https://deferred.test/");
            },
            .budget_refusal => {
                const s = host_icpt.interceptSlotFor(host.gpa, v.id).?;
                s.pc.started_ms -= 100_000;
                try std.testing.expectEqual(@as(c_int, 1), DeferredSettleTest.browse("https://deferred.test/"));
                try std.testing.expect(v.initial_url == null);
                try std.testing.expectEqual(@as(?u8, 0), try DeferredSettleTest.lastLoading(&out));
                DeferredSettleTest.loadError(cef.ERR_ABORTED, "https://deferred.test/");
            },
        }
        onLoadingStateChange(null, &MediaTest.browser, 0, 0, 0);
        try std.testing.expect(v.initial_url == null);
        try std.testing.expect(!v.nav_loading);
        try std.testing.expectEqual(@as(?u8, 0), try DeferredSettleTest.lastLoading(&out));
        // Settled means settled: a late bootstrap or abort changes nothing.
        DeferredSettleTest.loadError(cef.ERR_ABORTED, "https://deferred.test/");
        try std.testing.expect(out.empty());
    }
}

test "a discard during a live media acknowledgment keeps the view and reports no creation failure" {
    try std.testing.expect(apiHash());
    for ([_]bool{ false, true }) |deferred_nav| {
        MediaTest.reset();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        host.inline_mode = true;
        g_host = &host;
        defer g_host = null;
        var ops = system_browser_spawn_ops;
        ops.create_browser = MediaTest.create;
        try host.createViewAtWith(ViewConstructionTest.req(91, 0), "https://live.test/", &ops);
        const v = host.find(91).?;
        host.setUrl(v, "https://live.test/");
        try host.setEmulation(.{ .view = 91, .color_scheme = 2 });
        try std.testing.expect(!v.media_ack.?.acknowledged);
        if (deferred_nav) {
            host.navigate(.{ .view = 91, .url = "https://patched.test/" });
            try std.testing.expect(v.initial_live);
        }
        _ = try DeferredSettleTest.lastLoading(&out);
        host.discardView(91);
        try std.testing.expect(host.find(91) == v);
        try std.testing.expect(v.discarded and v.browser == null);
        try std.testing.expect(v.initial_url == null);
        try std.testing.expectEqualStrings(if (deferred_nav) "https://patched.test/" else "https://live.test/", v.url);
        _ = try DeferredSettleTest.lastLoading(&out);
        // The kept media is resubmitted before the revived document loads.
        host.reviveView(v, &ops);
        try std.testing.expect(!v.discarded);
        try std.testing.expectEqualStrings(v.url, v.initial_url.?);
        try std.testing.expect(!v.initial_live);
        try std.testing.expectEqual(@as(u8, 2), v.media.color_scheme);
        while (out.front()) |msg| out.advance(msg.bytes.len);
    }
}

test "view construction allocation failures preserve prior views" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        ViewConstructionTest.allocationCase,
        .{},
    );
}

test "engine-closed page popup retires streams dependents and pending state" {
    const t = std.testing;
    const td = pathz.TempDir.make("popup-retire") orelse return error.SkipZigTest;
    defer td.remove();
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.deinit();
    host.stream_dir = td.path();
    g_host = &host;
    MediaTest.reset();

    _ = try host.registerView(ViewConstructionTest.req(201, 0));
    const popup = try host.registerView(ViewConstructionTest.req(202, 0));
    popup.page_popup = true;
    popup.popup_answered = true;
    popup.opener_view = 201;
    popup.browser = &MediaTest.browser;
    popup.cef_id = browserInt(&MediaTest.browser, "get_identifier");
    const extension = try host.registerView(ViewConstructionTest.req(203, 0));
    extension.webext_popup = true;
    extension.popup_owner = 202;
    const unclaimed = try host.registerView(ViewConstructionTest.req(204, 0));
    unclaimed.page_popup = true;
    unclaimed.opener_view = 202;
    const claimed = try host.registerView(ViewConstructionTest.req(205, 0));
    claimed.page_popup = true;
    claimed.popup_answered = true;
    claimed.opener_view = 202;
    const inspector = try host.registerDevtoolsView(popup);
    const inspector_id = inspector.id;
    host.pending_media[0] = .{ .view = 202 };
    host.pending_popups[0] = .{ .view = unclaimed };
    switch (host.streamOpen(202, false, null, false)) {
        .ok => {},
        .err => return error.StreamOpenFailed,
    }

    onBeforeClose(null, &MediaTest.browser);
    try t.expect(host.find(202) == null);
    try t.expect(host.find(203) == null);
    try t.expect(host.find(204) == null);
    try t.expect(host.find(inspector_id) == null);
    try t.expect(host.find(201) != null and host.find(205) == claimed);
    try t.expectEqual(@as(usize, 0), host.streams.items.len);
    try t.expectEqual(@as(u32, 0), host.pending_media[0].view);
    try t.expect(host.pending_popups[0].view == null);
    try t.expectEqual(@as(usize, 0), MediaTest.closes);
    var stream_ends: usize = 0;
    while (out.front()) |msg| {
        var reader = proto.Reader.init(msg.bytes);
        while (try reader.next()) |frame| {
            if (frame.tag == .ev_stream_closed) {
                const ev = try proto.decode(proto.EvStreamClosed, frame.payload);
                try t.expectEqual(@as(u32, 202), ev.view);
                stream_ends += 1;
            }
        }
        out.advance(msg.bytes.len);
    }
    try t.expectEqual(@as(usize, 1), stream_ends);
}

test "a page popup keeps its opener's file chooser watch" {
    const t = std.testing;
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.deinit();
    const opener = try host.registerView(ViewConstructionTest.req(251, 0));
    for ([_]bool{ true, false }) |watch| {
        opener.upload.watch = watch;
        var info = std.mem.zeroes(cef.cef_window_info_t);
        try t.expect(host.openPopupFor(opener, 1, &info, null, .new_tab, 1, "https://popup.test/", ""));
        const pv = host.pending_popups[0].view.?;
        try t.expectEqual(watch, pv.upload.watch);
        host.pending_popups[0] = .{};
        host.destroyView(pv.id);
    }
}

test "a chooser is reported to the owner and an observer in control, never to a plain watcher" {
    const t = std.testing;
    const Conns = struct {
        outs: [4]proto.Outbox,

        fn route(ctx: *anyopaque, conn: u32) ?*proto.Outbox {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (conn < self.outs.len) &self.outs[conn] else null;
        }
        fn count(_: *anyopaque) usize {
            return 0;
        }
        fn at(_: *anyopaque, _: usize) ?*proto.Outbox {
            return null;
        }
        fn mapView(_: *anyopaque, _: u32, id: u32) u32 {
            return id;
        }
        fn uploads(self: *@This(), conn: u32) !u32 {
            var n: u32 = 0;
            while (self.outs[conn].front()) |msg| {
                var reader = proto.Reader.init(msg.bytes);
                while (try reader.next()) |frame| {
                    if (frame.tag != .ev_upload) continue;
                    const ev = try proto.decode(proto.EvUpload, frame.payload);
                    // Every connection reads it under its own id for the view.
                    if (ev.view != conn or ev.chooser != 9) return error.WrongUpload;
                    n += 1;
                }
                self.outs[conn].advance(msg.bytes.len);
            }
            return n;
        }
    };
    var conns: Conns = undefined;
    for (&conns.outs) |*o| o.* = proto.Outbox.init(t.allocator);
    defer for (&conns.outs) |*o| o.deinit();
    var host = Host.init(t.allocator, &conns.outs[0]);
    defer host.deinit();
    host.router = .{ .ctx = &conns, .route = Conns.route, .count = Conns.count, .at = Conns.at, .mapView = Conns.mapView };
    const W = proto.CONN_ID_WINDOW;
    const v = try host.registerView(ViewConstructionTest.req(W + 1, 0));
    v.owner = 1;
    try host.subs.append(t.allocator, .{ .conn = 2, .alias = 2 * W + 2, .target = v.id, .control = true });
    try host.subs.append(t.allocator, .{ .conn = 3, .alias = 3 * W + 3, .target = v.id, .control = false });
    // From a CEF callback: no connection is being dispatched.
    host.post(proto.EvUpload{ .view = v.id, .req = 0, .outcome = proto.upload_unanswered, .multiple = 0, .count = 0, .chooser = 9 });
    try t.expectEqual(@as(u32, 1), try conns.uploads(1));
    try t.expectEqual(@as(u32, 1), try conns.uploads(2));
    try t.expectEqual(@as(u32, 0), try conns.uploads(3));
}

test "a chooser without an input behind it is reported as one nobody can answer" {
    const t = std.testing;
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.deinit();
    g_host = &host;
    defer g_host = null;
    const v = try host.registerView(ViewConstructionTest.req(252, 0));
    v.upload.watch = true;
    // `showOpenFilePicker()` names no node; an `<input type=file>` does.
    host_upload.onChooser(v, "Page.fileChooserOpened", "{\"frameId\":\"F\",\"mode\":\"selectSingle\"}");
    host_upload.onChooser(v, "Page.fileChooserOpened", "{\"frameId\":\"F\",\"mode\":\"selectSingle\",\"backendNodeId\":7}");
    var choosers: [2]u32 = undefined;
    var n: usize = 0;
    while (out.front()) |msg| {
        var reader = proto.Reader.init(msg.bytes);
        while (try reader.next()) |frame| {
            if (frame.tag != .ev_upload) continue;
            try t.expect(n < choosers.len);
            choosers[n] = (try proto.decode(proto.EvUpload, frame.payload)).chooser;
            n += 1;
        }
        out.advance(msg.bytes.len);
    }
    try t.expectEqual(@as(usize, 2), n);
    try t.expectEqual(@as(u32, 0), choosers[0]);
    try t.expect(choosers[1] != 0);
}

test "engine-closed inspector frees its target slot and extension popup is retired once" {
    const t = std.testing;
    for ([_]bool{ false, true }) |inspector| {
        var out = proto.Outbox.init(t.allocator);
        defer out.deinit();
        var host = Host.init(t.allocator, &out);
        defer host.deinit();
        g_host = &host;
        MediaTest.reset();
        const owner = try host.registerView(ViewConstructionTest.req(211, 0));
        const v = if (inspector)
            try host.registerDevtoolsView(owner)
        else
            try host.registerView(ViewConstructionTest.req(212, 0));
        const id = v.id;
        v.windowed = inspector;
        v.webext_popup = !inspector;
        v.popup_owner = owner.id;
        v.browser = &MediaTest.browser;
        v.cef_id = browserInt(&MediaTest.browser, "get_identifier");
        onBeforeClose(null, &MediaTest.browser);
        try t.expect(host.find(id) == null);
        try t.expectEqual(@as(usize, 1), host.viewCount());
        try t.expectEqual(@as(u32, 0), owner.devtools_view);
        try t.expectEqual(@as(usize, 0), MediaTest.closes);
        if (inspector) {
            const next = try host.registerDevtoolsView(owner);
            try t.expect(next.id != id);
            try t.expectEqual(next.id, owner.devtools_view);
        }
    }
}

test "the end of an error page is not told as the end of the page after it" {
    const t = std.testing;
    try t.expect(apiHash());
    const Step = enum { fail, start, end, idle };
    const S = proto.LoadState;
    for ([_]struct { steps: []const Step, told: []const S }{
        // Its end comes before the next page starts, after it, or never.
        .{ .steps = &.{ .fail, .end, .idle, .start, .end, .idle }, .told = &.{ .failed, .started, .finished } },
        .{ .steps = &.{ .fail, .start, .end, .end, .idle }, .told = &.{ .failed, .started, .finished } },
        .{ .steps = &.{ .fail, .start, .end, .idle }, .told = &.{ .failed, .started, .finished } },
        .{ .steps = &.{ .fail, .start, .end }, .told = &.{ .failed, .started } },
        .{ .steps = &.{ .start, .end, .fail, .end, .idle }, .told = &.{ .started, .finished, .failed } },
    }) |case| {
        var out = proto.Outbox.init(t.allocator);
        defer out.deinit();
        var host = Host.init(t.allocator, &out);
        defer host.deinit();
        g_host = &host;
        defer g_host = null;
        CallbackArgTest.reset();
        const v = try host.registerView(ViewConstructionTest.req(96, 0));
        v.cef_id = CallbackArgTest.cef_id;
        const b = &CallbackArgTest.browser;
        const f = &CallbackArgTest.frame;
        for (case.steps) |step| switch (step) {
            .fail => onLoadError(null, b, f, cef.ERR_CONNECTION_REFUSED, null, null),
            .start => onLoadStart(null, b, f, 0),
            .end => onLoadEnd(null, b, f, 200),
            .idle => onLoadingStateChange(null, b, 0, 0, 0),
        };
        var told: std.ArrayList(S) = .empty;
        defer told.deinit(t.allocator);
        while (out.front()) |msg| {
            var reader = proto.Reader.init(msg.bytes);
            while (try reader.next()) |frame| if (frame.tag == .ev_load)
                try told.append(t.allocator, @enumFromInt((try proto.decode(proto.EvLoad, frame.payload)).state));
            out.advance(msg.bytes.len);
        }
        try t.expectEqualSlices(S, case.told, told.items);
    }
}

test "extension popup load failure preserves its error and retires dependent state" {
    const t = std.testing;
    try t.expect(apiHash());
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.deinit();
    g_host = &host;
    MediaTest.reset();
    _ = try host.registerView(ViewConstructionTest.req(241, 0));
    const popup = try host.registerView(ViewConstructionTest.req(242, 0));
    popup.webext_popup = true;
    popup.popup_owner = 241;
    popup.browser = &MediaTest.browser;
    popup.cef_id = browserInt(&MediaTest.browser, "get_identifier");
    const inspector_id = (try host.registerDevtoolsView(popup)).id;
    const child = try host.registerView(ViewConstructionTest.req(243, 0));
    child.page_popup = true;
    child.opener_view = 242;
    host.pending_media[0] = .{ .view = 242 };
    host.pending_popups[0] = .{ .view = child };
    var message = std.mem.zeroes(cef.cef_string_t);
    setStr("popup asset missing", &message);
    defer cef.cef_string_utf16_clear(&message);
    onLoadError(null, &MediaTest.browser, &MediaTest.frame, cef.ERR_FILE_NOT_FOUND, &message, null);
    try t.expect(host.find(242) == null and host.find(243) == null and host.find(inspector_id) == null);
    try t.expect(host.find(241) != null);
    try t.expectEqual(@as(u32, 0), host.pending_media[0].view);
    try t.expect(host.pending_popups[0].view == null);
    var errors: usize = 0;
    while (out.front()) |msg| {
        var reader = proto.Reader.init(msg.bytes);
        while (try reader.next()) |frame| {
            if (frame.tag != .ev_webext_popup) continue;
            const ev = try proto.decode(proto.EvWebextPopup, frame.payload);
            try t.expectEqual(@as(u32, 242), ev.popup_view);
            try t.expectEqual(proto.webext_popup_error, ev.state);
            try t.expectEqualStrings("popup asset missing", ev.detail);
            errors += 1;
        }
        out.advance(msg.bytes.len);
    }
    try t.expectEqual(@as(usize, 1), errors);
}

test "refused discard preserves downloads and remaps on the next wake" {
    const t = std.testing;
    for (0..3) |reason| {
        var out = proto.Outbox.init(t.allocator);
        defer out.deinit();
        defer ViewConstructionTest.closeOutboxFds(&out);
        var host = Host.init(t.allocator, &out);
        defer host.deinit();
        var injected: ViewConstructionTest = .{};
        const ops = injected.ops();
        try host.createViewAtWith(ViewConstructionTest.req(221, 0), "", &ops);
        const v = host.find(221).?;
        const browser = v.browser;
        const old_buffer = v.buf_id;
        ViewConstructionTest.closeOutboxFds(&out);
        switch (reason) {
            0 => v.page_popup = true,
            1 => try host.dl_pending.append(t.allocator, .{ .view = 221, .req = 1, .at_ms = nowMs() }),
            2 => try host.downloads.append(t.allocator, .{ .view = 221, .id = 1, .offered = true, .decided = true }),
            else => unreachable,
        }
        host.discardView(221);
        try t.expect(!v.discarded and v.discard_remap);
        try t.expect(v.browser == browser);
        try t.expect(out.empty());
        try t.expectEqual(@as(usize, if (reason == 1) 1 else 0), host.dl_pending.items.len);
        try t.expectEqual(@as(usize, if (reason == 2) 1 else 0), host.downloads.items.len);
        try t.expect(host.findWakeWith(221, &ops) == v);
        try t.expect(!v.discard_remap);
        try t.expect(v.buf_id != old_buffer);
        var reader = proto.Reader.init(out.front().?.bytes);
        try t.expectEqual(proto.Tag.frame_buffer, (try reader.next()).?.tag);
        ViewConstructionTest.closeOutboxFds(&out);
        if (reason != 0) {
            host.dl_pending.clearRetainingCapacity();
            if (reason == 2) host.downloads.items[0].done = true;
            host.discardView(221);
            try t.expect(v.discarded);
        }
    }
}

test "every client navigation restores the network-change retry budget" {
    const t = std.testing;
    const Fake = struct {
        fn yes(_: [*c]cef.cef_browser_t) callconv(.c) c_int {
            return 1;
        }
    };
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.deinit();
    const v = try host.registerView(ViewConstructionTest.req(231, 0));
    var browser = std.mem.zeroes(cef.cef_browser_t);
    browser.can_go_back = Fake.yes;
    browser.can_go_forward = Fake.yes;
    v.browser = &browser;
    for ([_]proto.NavAct{ .back, .forward, .reload, .reload_no_cache }) |action| {
        v.load_retry = .settled;
        host.navAction(.{ .view = v.id, .action = @intFromEnum(action) });
        try t.expectEqual(loadretry.State.idle, v.load_retry);
        try t.expect(v.sem_nav.waiting_load_start);
        try t.expect(v.load_retry.arm());
    }
    v.load_retry = .settled;
    host.navigate(.{ .view = v.id, .url = "https://next.test/" });
    try t.expect(v.load_retry.arm());
}

test "view construction system failures release one owned view" {
    const Case = struct { failure: ViewConstructionTest.Failure, inline_mode: bool = false };
    const cases = [_]Case{
        .{ .failure = .memfd },
        .{ .failure = .truncate },
        .{ .failure = .map },
        .{ .failure = .map, .inline_mode = true },
        .{ .failure = .announce },
    };

    for (cases) |case| {
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        defer ViewConstructionTest.closeOutboxFds(&out);
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        host.inline_mode = case.inline_mode;

        const prior = try host.registerView(ViewConstructionTest.req(51, 0));
        var injected = ViewConstructionTest{ .failure = case.failure, .seed_semantic = true };
        var spawn_ops = injected.ops();
        if (host.createViewAtWith(ViewConstructionTest.req(52, 0), "", &spawn_ops)) |_| {
            return error.ExpectedConstructionFailure;
        } else |_| {}

        try std.testing.expect(injected.semantic_seeded);
        try std.testing.expectEqual(@as(usize, 1), host.viewCount());
        try std.testing.expect(host.find(51) == prior);
        try std.testing.expect(host.find(52) == null);
        try injected.expectReleased();
    }
}

test "a refused browser create is a DESCRIBED failure, never an error or a kept view" {
    // A refusal posts `ev_view_create_failed` and destroys the registered
    // view — it does NOT error, which used to cut the whole connection
    // with a bare ECONNRESET for an engine-side condition.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    const prior = try host.registerView(ViewConstructionTest.req(51, 0));
    var injected = ViewConstructionTest{ .failure = .browser, .seed_semantic = true };
    var spawn_ops = injected.ops();
    // The refusal is the point of this test, and the engine prints a
    // diagnostic when it happens — see StderrHush.
    {
        const hush = ViewConstructionTest.StderrHush.begin();
        defer hush.end();
        try host.createViewAtWith(ViewConstructionTest.req(52, 0), "", &spawn_ops);
    }

    try std.testing.expectEqual(@as(usize, 1), host.viewCount());
    try std.testing.expect(host.find(51) == prior);
    try std.testing.expect(host.find(52) == null);
    var saw_refusal = false;
    while (out.front()) |m| {
        var reader = proto.Reader.init(m.bytes);
        while (reader.next() catch null) |frame| {
            if (frame.tag == .ev_view_create_failed) saw_refusal = true;
        }
        out.advance(m.bytes.len);
    }
    try std.testing.expect(saw_refusal);
}

test "a failed revival leaves findWake with no view to hand back" {
    // Everything but `BrowserCreateFailed` makes `reviveAt` destroy the
    // record it was reviving, so `findWake` must re-establish liveness
    // instead of reading `discarded` back off freed memory -- which read
    // false, returned the dangling view, and let the callers write
    // through it into whatever reused the slot.
    const cases = [_]ViewConstructionTest.Failure{ .memfd, .truncate, .map, .announce };
    for (cases) |failure| {
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        defer ViewConstructionTest.closeOutboxFds(&out);
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();

        const prior = try host.registerView(ViewConstructionTest.req(71, 0));
        const doomed = try host.registerView(ViewConstructionTest.req(72, 0));
        host.discardView(doomed.id);
        try std.testing.expect(doomed.discarded);

        var injected = ViewConstructionTest{ .failure = failure };
        var spawn_ops = injected.ops();
        try std.testing.expect(host.findWakeWith(72, &spawn_ops) == null);
        try std.testing.expectEqual(@as(usize, 1), host.viewCount());
        try std.testing.expect(host.find(72) == null);
        try std.testing.expect(host.find(71) == prior);
        try std.testing.expect(!prior.discarded);
        try injected.expectReleased();
    }
}

test "a revival refused by the engine keeps the view discarded" {
    // The other half of `reviveAt`'s split: BrowserCreateFailed retains
    // the record, so the id stays known and a later attempt can succeed.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    const v = try host.registerView(ViewConstructionTest.req(81, 0));
    host.discardView(v.id);
    var injected = ViewConstructionTest{ .failure = .browser };
    var spawn_ops = injected.ops();
    try std.testing.expect(host.findWakeWith(81, &spawn_ops) == null);
    try std.testing.expectEqual(@as(usize, 1), host.viewCount());
    try std.testing.expect(host.find(81) == v);
    try std.testing.expect(v.discarded);
}

test "view construction rejects a missing context before ownership transfer" {
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    const prior = try host.registerView(ViewConstructionTest.req(61, 0));
    var injected: ViewConstructionTest = .{};
    var spawn_ops = injected.ops();
    try host.createViewAtWith(ViewConstructionTest.req(62, 99), "", &spawn_ops);

    try std.testing.expectEqual(@as(usize, 1), host.viewCount());
    try std.testing.expect(host.find(61) == prior);
    try std.testing.expect(host.find(62) == null);
    try std.testing.expectEqual(@as(usize, 0), injected.browser_calls);
    var reader = proto.Reader.init(out.front().?.bytes);
    const frame = (try reader.next()).?;
    try std.testing.expectEqual(proto.Tag.ev_view_create_failed, frame.tag);
    const failure = try proto.decode(proto.EvViewCreateFailed, frame.payload);
    try std.testing.expectEqual(@as(u32, 62), failure.view);
    try std.testing.expectEqual(@as(u32, 99), failure.context);
}

test "the inspector view is owned and unwound by the view list" {
    // It used to be appended by hand and unwound with `views.pop()`, on
    // a list managed everywhere else with `swapRemove`: the pop drops
    // whatever moved into the last slot, not the view it meant. Pin the
    // ownership contract -- registered through `registerView`, released
    // through `destroyView` BY ID, and the source's back-pointer cleared
    // by that release rather than by hand.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    const src = try host.registerView(ViewConstructionTest.req(21, 0));
    const other = try host.registerView(ViewConstructionTest.req(22, 0));
    const dev = try host.registerDevtoolsView(src);
    // A view appended AFTER the inspector is what `pop()` would take.
    const later = try host.registerView(ViewConstructionTest.req(23, 0));

    try std.testing.expect(dev.id > proto.ENGINE_VIEW_BASE);
    try std.testing.expectEqual(src.id, dev.devtools_of);
    try std.testing.expectEqual(dev.id, src.devtools_view);
    try std.testing.expect(host.find(dev.id) == dev);

    host.destroyView(dev.id);
    try std.testing.expect(host.find(dev.id) == null);
    try std.testing.expectEqual(@as(u32, 0), src.devtools_view);
    try std.testing.expect(host.find(21) == src);
    try std.testing.expect(host.find(22) == other);
    try std.testing.expect(host.find(23) == later);
}

fn devtoolsRegistrationCase(gpa: std.mem.Allocator) !void {
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(gpa, &out);
    defer host.deinit();

    try host.views.ensureTotalCapacityPrecise(gpa, 1);
    const src = try host.registerView(ViewConstructionTest.req(31, 0));
    if (host.registerDevtoolsView(src)) |dev| {
        try std.testing.expectEqual(@as(usize, 2), host.viewCount());
        host.destroyView(dev.id);
    } else |err| {
        try std.testing.expectEqual(@as(usize, 1), host.viewCount());
        try std.testing.expect(host.find(31) == src);
        try std.testing.expectEqual(@as(u32, 0), src.devtools_view);
        return err;
    }
}

test "inspector registration allocation failures leave no orphan" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        devtoolsRegistrationCase,
        .{},
    );
}

test "a revival whose container vanished is refused, not put on the global context" {
    // NULL is the global request context: no proxy, the shared jar. A
    // view minted in an egress container whose container was deleted
    // while it was discarded must stay discarded rather than come back
    // with its traffic leaving the machine directly.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    const v = try host.registerView(ViewConstructionTest.req(91, 7));
    host.discardView(v.id);
    var injected: ViewConstructionTest = .{};
    var spawn_ops = injected.ops();
    try std.testing.expect(host.findWakeWith(91, &spawn_ops) == null);
    try std.testing.expectEqual(@as(usize, 0), injected.browser_calls);
    try std.testing.expectEqual(@as(usize, 1), host.viewCount());
    try std.testing.expect(host.find(91) == v);
    try std.testing.expect(v.discarded);
}

test "the spawn's container check mints no reference the engine will not consume" {
    // `contextForSpawn` ADD-REFs for a create_browser call to CONSUME.
    // The spawn used it for its pre-flight refusal too and dropped that
    // reference on the floor, so an ephemeral container never reached
    // zero and its in-memory jar was never wiped.
    const Fake = struct {
        var added: usize = 0;
        var released: usize = 0;
        fn add(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) void {
            added += 1;
        }
        fn rel(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
            released += 1;
            return 1;
        }
    };
    Fake.added = 0;
    Fake.released = 0;
    var rc = std.mem.zeroes(cef.cef_request_context_t);
    rc.base.base.add_ref = Fake.add;
    rc.base.base.release = Fake.rel;

    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    try host.contexts.append(host.gpa, .{ .id = 7, .rc = &rc, .ephemeral = true });

    var injected: ViewConstructionTest = .{};
    var spawn_ops = injected.ops();
    try host.createViewAtWith(ViewConstructionTest.req(91, 7), "", &spawn_ops);
    try std.testing.expectEqual(@as(usize, 1), injected.browser_calls);
    try std.testing.expectEqual(@as(usize, 0), Fake.added);

    host.contextDestroy(7);
    try std.testing.expectEqual(@as(usize, 1), Fake.released);
}

test "a document replacement disconnects the ports bound to that view" {
    // A content script's `runtime.connect` Port dies with its document.
    // The table kept it, so ports accumulated for the life of the helper
    // and a background page could still message a page that was gone.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    const page = try host.registerView(ViewConstructionTest.req(11, 0));
    const bg = try host.registerView(ViewConstructionTest.req(12, 0));
    const other = try host.registerView(ViewConstructionTest.req(13, 0));
    try host.webext_ports.append(host.gpa, .{
        .gid = 1,
        .ext = try host.gpa.dupe(u8, "ext@example"),
        .a_view = page.id,
        .b_view = bg.id,
    });
    // A port between two OTHER views must survive this navigation.
    try host.webext_ports.append(host.gpa, .{
        .gid = 2,
        .ext = try host.gpa.dupe(u8, "ext@example"),
        .a_view = other.id,
        .b_view = bg.id,
    });

    host.semanticNavigationStarted(page);
    try std.testing.expectEqual(@as(usize, 1), host.webext_ports.items.len);
    try std.testing.expectEqual(@as(u32, 2), host.webext_ports.items[0].gid);
}

/// Fake engine objects for driving a callback directly: the only live
/// vtable slots count releases and answer the identity lookups.
const CallbackArgTest = struct {
    const cef_id: c_int = 4242;
    var browser: cef.cef_browser_t = undefined;
    var frame: cef.cef_frame_t = undefined;
    var released: usize = 0;

    fn rel(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
        released += 1;
        return 1;
    }

    fn ident(_: [*c]cef.cef_browser_t) callconv(.c) c_int {
        return cef_id;
    }

    fn mainFrame(_: [*c]cef.cef_frame_t) callconv(.c) c_int {
        return 1;
    }

    fn reset() void {
        released = 0;
        browser = std.mem.zeroes(cef.cef_browser_t);
        browser.base.release = rel;
        browser.get_identifier = ident;
        frame = std.mem.zeroes(cef.cef_frame_t);
        frame.base.release = rel;
        frame.is_main = mainFrame;
    }
};

test "releaseArg returns exactly one reference and tolerates null" {
    CallbackArgTest.reset();
    releaseArg(@as([*c]cef.cef_browser_t, &CallbackArgTest.browser));
    releaseArg(@as([*c]cef.cef_browser_t, null));
    try std.testing.expectEqual(@as(usize, 1), CallbackArgTest.released);
}

test "late bootstrap load-start retains a guarded redirect refusal until an allowed navigation" {
    try std.testing.expect(apiHash());
    CallbackArgTest.reset();
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    g_host = &host;
    defer g_host = null;
    const v = try host.registerView(ViewConstructionTest.req(95, 0));
    v.cef_id = CallbackArgTest.cef_id;
    host.setUrl(v, "about:blank");
    host.netPolicySet(.{
        .view = v.id,
        .serial = 1,
        .flags = 0,
        .block_types = 0,
        .allow_schemes = netpolicy.default_schemes,
        .max_requests = 0,
        .max_bytes = 0,
        .max_navigations = 0,
        .deadline_ms = 0,
        .allow_top = &.{"auth.openai.com"},
        .allow_sub = &.{},
        .navigation_guard = "{\"hosts\":[{\"host\":\"auth.openai.com\"}]}",
    });
    const callback = "http://localhost:1455/auth/callback?state=fixture&code=" ++ &@as([1000:0]u8, @splat('x'));
    interceptRegister(host.gpa, v.id, v.cef_id);
    // The page's own redirect: a guarded view is told of every refusal.
    try std.testing.expect(RefusalTest.navigate(&.{callback}, cef.TT_LINK));
    host.flushInterceptStatus();
    while (out.front()) |msg| out.advance(msg.bytes.len);

    // The IO refusal was already flushed before CEF commits its bootstrap
    // document. The client must see another refusal AFTER the load-start that
    // invalidates its previous error, preserving the full authorization URL.
    onLoadStart(null, &CallbackArgTest.browser, &CallbackArgTest.frame, 0);
    var started = false;
    var refused = false;
    while (out.front()) |msg| {
        var reader = proto.Reader.init(msg.bytes);
        const wire = (try reader.next()).?;
        if (wire.tag == .ev_load) {
            const ev = try proto.decode(proto.EvLoad, wire.payload);
            if (ev.state == @intFromEnum(proto.LoadState.started)) {
                started = true;
                refused = false;
            }
        } else if (wire.tag == .ev_load_error) {
            const ev = try proto.decode(proto.EvLoadError, wire.payload);
            try std.testing.expect(started);
            try std.testing.expectEqual(@as(i32, cef.ERR_BLOCKED_BY_CLIENT), ev.code);
            try std.testing.expectEqualStrings(callback, ev.url);
            refused = true;
        }
        out.advance(msg.bytes.len);
    }
    try std.testing.expect(started and refused);
    try std.testing.expect(!host.refuseNavigation(v, .{ .url = "https://auth.openai.com/login", .by = .client }));
    onLoadStart(null, &CallbackArgTest.browser, &CallbackArgTest.frame, 0);
    host.flushInterceptStatus();
    while (out.front()) |msg| {
        var reader = proto.Reader.init(msg.bytes);
        try std.testing.expect((try reader.next()).?.tag != .ev_load_error);
        out.advance(msg.bytes.len);
    }
}

/// A request walked through the callbacks in the engine's own order (traced
/// on CEF 158, 2026-12-22): for the address and for every redirect hop
/// `on_before_browse` on the UI thread, then the resource gate, all under
/// one request id; a refused document ends in `on_load_error` ERR_ABORTED
/// and leaves the document before it standing.
const RefusalTest = struct {
    const address: cef.cef_transition_type_t = cef.TT_EXPLICIT | cef.TT_DIRECT_LOAD_FLAG;
    var url: []const u8 = "";
    var transition: cef.cef_transition_type_t = 0;
    var rtype: cef.cef_resource_type_t = cef.RT_MAIN_FRAME;
    var id: u64 = 0;
    var frame_url: []const u8 = "";

    fn str(text: []const u8) cef.cef_string_userfree_t {
        const out = cef.cef_string_userfree_utf16_alloc();
        if (out != null) setStr(text, out);
        return out;
    }
    fn getUrl(_: [*c]cef.cef_request_t) callconv(.c) cef.cef_string_userfree_t {
        return str(url);
    }
    fn getMethod(_: [*c]cef.cef_request_t) callconv(.c) cef.cef_string_userfree_t {
        return str("GET");
    }
    fn getTransition(_: [*c]cef.cef_request_t) callconv(.c) cef.cef_transition_type_t {
        return transition;
    }
    fn getType(_: [*c]cef.cef_request_t) callconv(.c) cef.cef_resource_type_t {
        return rtype;
    }
    fn getId(_: [*c]cef.cef_request_t) callconv(.c) u64 {
        return id;
    }
    fn getStatus(_: [*c]cef.cef_response_t) callconv(.c) c_int {
        return 302;
    }
    fn getFrameUrl(_: [*c]cef.cef_frame_t) callconv(.c) cef.cef_string_userfree_t {
        return str(frame_url);
    }

    /// Whether the last of `hops` was refused.
    fn load(hops: []const []const u8, kind: cef.cef_resource_type_t, how: cef.cef_transition_type_t) bool {
        const browser = &CallbackArgTest.browser;
        const frame = &CallbackArgTest.frame;
        var request = std.mem.zeroes(cef.cef_request_t);
        request.base.release = CallbackArgTest.rel;
        request.get_url = getUrl;
        request.get_method = getMethod;
        request.get_transition_type = getTransition;
        request.get_resource_type = getType;
        request.get_identifier = getId;
        var response = std.mem.zeroes(cef.cef_response_t);
        response.base.release = CallbackArgTest.rel;
        response.get_status = getStatus;
        id += 1;
        rtype = kind;
        transition = how;
        const main = kind == cef.RT_MAIN_FRAME;
        for (hops, 0..) |hop, i| {
            url = hop;
            if ((main and onBeforeBrowse(null, browser, frame, &request, 0, @intFromBool(i > 0)) != 0) or
                host_icpt.onBeforeResourceLoad(null, browser, frame, &request, null) == cef.RV_CANCEL)
            {
                if (main) aborted(hop);
                return true;
            }
            if (i + 1 < hops.len) host_icpt.onResourceRedirect(null, browser, frame, &request, &response, null);
        }
        return false;
    }

    /// A document the page has the engine fetch ahead of time, as the
    /// engine runs it (traced on CEF 158, 2026-12-22): no
    /// `on_before_browse`, always request 0, and the callbacks asked for
    /// again on every hop. Whether the last of `hops` was refused.
    fn fetchAhead(browser: ?*cef.cef_browser_t, hops: []const []const u8) bool {
        return fetchAheadBy(browser, hops, null);
    }

    fn setUrl(_: [*c]cef.cef_request_t, to: [*c]const cef.cef_string_t) callconv(.c) void {
        var next = Utf8.init(to);
        defer next.free();
        const n = @min(next.slice().len, url_buf.len);
        @memcpy(url_buf[0..n], next.slice()[0..n]);
        url = url_buf[0..n];
    }
    var url_buf: [256]u8 = undefined;

    /// With an `extension`, it is one that sends the request to the next
    /// hop: the request is held at the gate and gets the new url there.
    fn fetchAheadBy(browser: ?*cef.cef_browser_t, hops: []const []const u8, extension: ?struct { host: *Host, view: u32 }) bool {
        const frame = &CallbackArgTest.frame;
        var request = std.mem.zeroes(cef.cef_request_t);
        request.base.release = CallbackArgTest.rel;
        request.get_url = getUrl;
        request.get_method = getMethod;
        request.get_resource_type = getType;
        request.get_identifier = getId;
        request.set_url = setUrl;
        var response = std.mem.zeroes(cef.cef_response_t);
        response.base.release = CallbackArgTest.rel;
        response.get_status = getStatus;
        const navigations_id = id;
        defer id = navigations_id;
        id = 0;
        rtype = cef.RT_MAIN_FRAME;
        for (hops, 0..) |hop, i| {
            url = hop;
            var disable_default: c_int = 0;
            const h: *cef.cef_resource_request_handler_t = onGetResourceRequestHandler(null, browser, frame, &request, 0, 0, null, &disable_default);
            if (h.on_before_resource_load.?(h, browser, frame, &request, null) == cef.RV_CANCEL) return true;
            if (i + 1 == hops.len) return false;
            if (extension) |by| {
                const hold = &host_wreq.g_wreq.holds[0];
                hold.* = .{ .used = true, .hid = 1, .view_id = by.view, .req = &request };
                _ = hold.verdict.fold(.{ .redirect = hops[i + 1] });
                _ = host_wreq.g_wreq.outstanding.fetchAdd(1, .release);
                by.host.wreqFinish(1);
            }
            var next = std.mem.zeroes(cef.cef_string_t);
            setStr(hops[i + 1], &next);
            defer cef.cef_string_utf16_clear(&next);
            h.on_resource_redirect.?(h, browser, frame, &request, &response, &next);
        }
        unreachable;
    }

    fn navigate(hops: []const []const u8, how: cef.cef_transition_type_t) bool {
        return load(hops, cef.RT_MAIN_FRAME, how);
    }

    fn aborted(failed: []const u8) void {
        var text = std.mem.zeroes(cef.cef_string_t);
        setStr(failed, &text);
        defer cef.cef_string_utf16_clear(&text);
        onLoadError(null, &CallbackArgTest.browser, &CallbackArgTest.frame, cef.ERR_ABORTED, null, &text);
    }

    fn started(document: []const u8) void {
        frame_url = document;
        CallbackArgTest.frame.get_url = getFrameUrl;
        onLoadStart(null, &CallbackArgTest.browser, &CallbackArgTest.frame, 0);
    }

    const Told = struct { errors: usize = 0, url: []const u8 = "", msg: []const u8 = "", failed: usize = 0 };

    /// What one poll iteration tells the client about its document.
    fn told(host: *Host, out: *proto.Outbox, arena: std.mem.Allocator) !Told {
        host.flushNetPolicy();
        host.flushInterceptStatus();
        var t: Told = .{};
        while (out.front()) |msg| {
            var reader = proto.Reader.init(msg.bytes);
            while (try reader.next()) |wire| switch (wire.tag) {
                .ev_load_error => {
                    const ev = try proto.decode(proto.EvLoadError, wire.payload);
                    try std.testing.expectEqual(@as(i32, cef.ERR_BLOCKED_BY_CLIENT), ev.code);
                    t.errors += 1;
                    t.url = try arena.dupe(u8, ev.url);
                    t.msg = try arena.dupe(u8, ev.msg);
                },
                .ev_load => if ((try proto.decode(proto.EvLoad, wire.payload)).state == @intFromEnum(proto.LoadState.failed)) {
                    t.failed += 1;
                },
                else => {},
            };
            out.advance(msg.bytes.len);
        }
        return t;
    }

    /// A view on https://site.example/healthy whose policy allows that host
    /// and blocked.example, and a filter that blocks the second's pages.
    fn begin(host: *Host, engine: *filter.Engine, max_navigations: u32, deadline_ms: u32) !*View {
        try std.testing.expect(apiHash());
        CallbackArgTest.reset();
        g_host = host;
        const v = try host.registerView(ViewConstructionTest.req(95, 0));
        v.cef_id = CallbackArgTest.cef_id;
        interceptRegister(host.gpa, v.id, v.cef_id);
        host.netPolicySet(.{
            .view = v.id,
            .serial = 1,
            .flags = 0,
            .block_types = 0,
            .allow_schemes = netpolicy.default_schemes,
            .max_requests = 0,
            .max_bytes = 0,
            .max_navigations = max_navigations,
            .deadline_ms = deadline_ms,
            .allow_top = &.{ "site.example", "blocked.example" },
            .allow_sub = &.{},
        });
        try engine.addList("||blocked.example^$document\n");
        host_icpt.g_int.engine = engine;
        started("https://site.example/healthy");
        host.setUrl(v, "https://site.example/healthy");
        return v;
    }

    fn end() void {
        host_icpt.g_int.engine = null;
        g_host = null;
    }
};

test "a main document the helper refuses is answered to the client that asked for it, and to nobody else" {
    const site = "https://site.example/r";
    const other = "https://other.example/t";
    const blocked = "https://blocked.example/t";
    const cases = [_]struct {
        what: []const u8,
        hops: []const []const u8,
        how: cef.cef_transition_type_t = RefusalTest.address,
        kind: cef.cef_resource_type_t = cef.RT_MAIN_FRAME,
        reason: proto.NetReason,
        max_navigations: u32 = 0,
        no_redirect: bool = false,
        /// The client waits for a reload or a history move.
        waiting: bool = false,
        told: ?[]const u8 = null,
    }{
        .{ .what = "policy, first request", .hops = &.{other}, .reason = .top_host, .told = "navigation refused by network policy: top_host" },
        .{ .what = "policy, redirect hop", .hops = &.{ site, other }, .reason = .redirect_host, .told = "navigation refused by network policy: redirect_host" },
        .{ .what = "policy, third hop", .hops = &.{ site, site, other }, .reason = .redirect_host, .told = "navigation refused by network policy: redirect_host" },
        .{ .what = "filter, first request", .hops = &.{blocked}, .reason = .filter_list, .told = "navigation refused by the content-blocking filter" },
        .{ .what = "filter, redirect hop", .hops = &.{ site, blocked }, .reason = .filter_list, .told = "navigation refused by the content-blocking filter" },
        .{ .what = "budget, redirect hop", .hops = &.{ site, site }, .reason = .nav_cap, .max_navigations = 1, .told = "navigation refused by network policy: nav_cap" },
        .{ .what = "the client's reload", .hops = &.{ site, other }, .how = cef.TT_RELOAD, .waiting = true, .reason = .redirect_host, .told = "navigation refused by network policy: redirect_host" },
        .{ .what = "the client's step back", .hops = &.{other}, .how = cef.TT_FORWARD_BACK_FLAG, .waiting = true, .reason = .top_host, .told = "navigation refused by network policy: top_host" },
        .{ .what = "the page's step back", .hops = &.{other}, .how = cef.TT_FORWARD_BACK_FLAG, .reason = .top_host },
        .{ .what = "a link", .hops = &.{other}, .how = cef.TT_LINK, .reason = .top_host },
        .{ .what = "a link that redirects", .hops = &.{ site, other }, .how = cef.TT_LINK, .reason = .redirect_host },
        .{ .what = "a script's location", .hops = &.{blocked}, .how = cef.TT_CLIENT_REDIRECT_FLAG, .reason = .filter_list },
        .{ .what = "a link over the budget", .hops = &.{ site, site }, .how = cef.TT_LINK, .max_navigations = 1, .reason = .nav_cap },
        // A download the client asked for left it waiting for a document.
        .{ .what = "a link after a download", .hops = &.{other}, .how = cef.TT_LINK, .waiting = true, .reason = .top_host },
        .{ .what = "an iframe", .hops = &.{other}, .kind = cef.RT_SUB_FRAME, .reason = .sub_host },
        .{ .what = "an image", .hops = &.{other}, .kind = cef.RT_IMAGE, .reason = .sub_host },
        .{ .what = "an unfollowed redirect", .hops = &.{ site, other }, .no_redirect = true, .reason = .redirect_refused },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.what});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        var engine = filter.Engine.init(std.testing.allocator);
        defer engine.deinit();
        const v = try RefusalTest.begin(&host, &engine, case.max_navigations, 0);
        defer RefusalTest.end();
        const slot = host_icpt.interceptSlotFor(host.gpa, v.id).?;
        slot.no_redirect = case.no_redirect;
        _ = try RefusalTest.told(&host, &out, arena_state.allocator());
        _ = try host.pushPending(v, .{ .req = 1, .kind = .read });
        if (case.waiting or (case.told != null and case.how == RefusalTest.address)) host.beginClientNavigation(v);

        try std.testing.expect(RefusalTest.load(case.hops, case.kind, case.how));
        const got = try RefusalTest.told(&host, &out, arena_state.allocator());
        if (case.told) |msg| {
            try std.testing.expectEqual(@as(usize, 1), got.errors);
            try std.testing.expectEqualStrings(case.hops[case.hops.len - 1], got.url);
            try std.testing.expectEqualStrings(msg, got.msg);
            // The document before it stands and answers again.
            try std.testing.expect(!v.sem_nav.loading and !v.sem_nav.waiting_load_start);
            try std.testing.expect(!v.pending.items[0].rearm);
        } else {
            try std.testing.expectEqual(@as(usize, 0), got.errors);
            try std.testing.expectEqual(@as(usize, 0), got.failed);
        }
        try std.testing.expectEqualStrings("https://site.example/healthy", v.url);
        // Told once: a later iteration has nothing to add.
        try std.testing.expectEqual(@as(usize, 0), (try RefusalTest.told(&host, &out, arena_state.allocator())).errors);

        // The request log names the refusal, and the hop it ended.
        const ring = slot.ring.?;
        const last = &ring.rows[ring.next - 1];
        try std.testing.expectEqualStrings(case.hops[case.hops.len - 1], last.url);
        try std.testing.expect(last.blocked and last.done);
        try std.testing.expectEqual(@intFromEnum(case.reason), last.reason);
        try std.testing.expectEqual(@as(u32, if (case.hops.len > 1) last.seq - 1 else 0), last.prev_seq);
        try std.testing.expectEqual(@as(u32, 1), slot.blocked);
        try std.testing.expectEqual(@as(u32, @intCast(case.hops.len)), slot.total);
    }
}

test "a document fetched ahead of time is judged as one, and says nothing about the page" {
    installHandlers();
    const site = "https://site.example/r";
    const other = "https://other.example/t";
    const blocked = "https://blocked.example/t";
    for ([_]struct { what: []const u8, hops: []const []const u8, reason: proto.NetReason, max_navigations: u32 = 0, guard: bool = false, extension: bool = false }{
        .{ .what = "policy", .hops = &.{other}, .reason = .top_host },
        .{ .what = "policy, redirect hop", .hops = &.{ site, other }, .reason = .redirect_host },
        .{ .what = "filter", .hops = &.{blocked}, .reason = .filter_list },
        .{ .what = "filter, redirect hop", .hops = &.{ site, blocked }, .reason = .filter_list },
        .{ .what = "a spent navigation budget", .hops = &.{site}, .reason = .nav_cap, .max_navigations = 1 },
        // Its client is told of every refused navigation, the page's own too.
        .{ .what = "navigation guard", .hops = &.{other}, .reason = .top_host, .guard = true },
        .{ .what = "navigation guard, redirect hop", .hops = &.{ site, other }, .reason = .top_host, .guard = true },
        .{ .what = "allowed", .hops = &.{ site, site ++ "2" }, .reason = .none },
        .{ .what = "allowed, sent on by an extension", .hops = &.{ site, site ++ "2" }, .reason = .none, .extension = true },
        .{ .what = "policy, sent on by an extension", .hops = &.{ site, other }, .reason = .redirect_host, .extension = true },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.what});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        var engine = filter.Engine.init(std.testing.allocator);
        defer engine.deinit();
        const v = try RefusalTest.begin(&host, &engine, case.max_navigations, 0);
        defer RefusalTest.end();
        const slot = host_icpt.interceptSlotFor(host.gpa, v.id).?;
        if (case.guard) slot.pol.?.navigation_guard = .{ .hosts = &.{.{ .host = "site.example" }} };

        // The worst moment: the client already waits for its next page.
        host.beginClientNavigation(v);
        try std.testing.expect(!RefusalTest.navigate(&.{"https://site.example/next"}, RefusalTest.address));
        _ = try RefusalTest.told(&host, &out, arena_state.allocator());
        const before = slot.pc;
        // Another one is still on its way, under the same request id.
        const refused = case.reason != .none;
        if (refused and case.max_navigations == 0) try std.testing.expect(!RefusalTest.fetchAhead(&CallbackArgTest.browser, &.{"https://site.example/slow"}));
        const first_row = slot.next_seq;
        try std.testing.expectEqual(refused, RefusalTest.fetchAheadBy(&CallbackArgTest.browser, case.hops, if (case.extension) .{ .host = &host, .view = v.id } else null));

        const got = try RefusalTest.told(&host, &out, arena_state.allocator());
        try std.testing.expectEqual(@as(usize, 0), got.errors);
        try std.testing.expectEqual(@as(usize, 0), got.failed);
        try std.testing.expect(v.sem_nav.waiting_load_start);
        // No visit, and none of the page's own requests pays for it.
        try std.testing.expectEqual(before.navigations, slot.pc.navigations);
        try std.testing.expectEqual(proto.NetReason.none, slot.pc.exhausted);
        try std.testing.expect(!RefusalTest.load(&.{site}, cef.RT_IMAGE, 0));

        // The log has every hop, linked, with the reason, as a resource.
        var rows: usize = 0;
        for (&slot.ring.?.rows) |*row| {
            if (row.seq < first_row or row.rtype == @intFromEnum(filter.RType.image)) continue;
            rows += 1;
            const hop = row.seq - first_row;
            const last = hop + 1 == case.hops.len;
            try std.testing.expectEqualStrings(case.hops[hop], row.url);
            try std.testing.expectEqual(@intFromEnum(filter.RType.other), row.rtype);
            try std.testing.expectEqual(@as(u32, if (hop > 0) row.seq - 1 else 0), row.prev_seq);
            try std.testing.expectEqual(last and refused, row.blocked);
            // One left open would keep the page from ever being idle.
            try std.testing.expectEqual(!last or refused, row.done);
            try std.testing.expectEqual(if (last) @intFromEnum(case.reason) else 0, row.reason);
        }
        try std.testing.expectEqual(case.hops.len, rows);

        // Opened after all, it is a navigation and passes the gate as one.
        slot.pc = before;
        try std.testing.expectEqual(refused, RefusalTest.navigate(case.hops, cef.TT_LINK));
        if (!refused) try std.testing.expectEqual(before.navigations + 2, slot.pc.navigations);
    }
}

test "an extension hears of the response to the tab's next document, not to one fetched ahead of time" {
    installHandlers();
    CallbackArgTest.reset();
    const gpa = std.testing.allocator;
    var man = try extmanifest.parse(gpa,
        \\{"manifest_version":2,"name":"t","version":"1","permissions":["webRequest","<all_urls>"]}
    );
    defer man.deinit();
    var reg = webrequest.Registry{};
    defer reg.deinit(gpa);
    reg.buildHosts(gpa, &man);
    try reg.add(gpa, &man, 1, .response_started, .{}, webrequest.RType.main_frame.bit(), &.{"<all_urls>"});
    const ext = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expect(webrequest.publish(ext, &reg));
    defer webrequest.unpublish(ext);
    defer host_wreq.wreqAbandonExt(ext);
    webrequest.setBgView(ext, 7);
    var request = std.mem.zeroes(cef.cef_request_t);
    request.base.release = CallbackArgTest.rel;
    request.get_url = RefusalTest.getUrl;
    request.get_resource_type = RefusalTest.getType;
    RefusalTest.url = "https://site.example/";
    RefusalTest.rtype = cef.RT_MAIN_FRAME;
    for ([_]c_int{ 0, 1 }) |is_navigation| {
        var disable_default: c_int = 0;
        const h: *cef.cef_resource_request_handler_t = onGetResourceRequestHandler(null, &CallbackArgTest.browser, null, &request, is_navigation, 0, null, &disable_default);
        _ = h.on_resource_response.?(h, &CallbackArgTest.browser, null, &request, null);
        try std.testing.expectEqual(is_navigation != 0, host_wreq.webrequestBusy());
    }
}

test "a document no view shows is never fetched, a worker's request still is" {
    installHandlers();
    CallbackArgTest.reset();
    try std.testing.expect(RefusalTest.fetchAhead(null, &.{"https://site.example/"}));
    var request = std.mem.zeroes(cef.cef_request_t);
    request.base.release = CallbackArgTest.rel;
    request.get_url = RefusalTest.getUrl;
    request.get_resource_type = RefusalTest.getType;
    for ([_]struct { kind: cef.cef_resource_type_t, url: []const u8, refused: bool }{
        // `<link rel=prerender>`: Chromium navigates a page of its own.
        .{ .kind = cef.RT_MAIN_FRAME, .url = "http://site.example/", .refused = true },
        .{ .kind = cef.RT_XHR, .url = "https://site.example/", .refused = false },
        .{ .kind = cef.RT_SERVICE_WORKER, .url = "https://site.example/sw.js", .refused = false },
        .{ .kind = cef.RT_MAIN_FRAME, .url = "chrome://print/", .refused = false },
    }) |case| {
        RefusalTest.url = case.url;
        RefusalTest.rtype = case.kind;
        var disable_default: c_int = 0;
        const h: *cef.cef_resource_request_handler_t = onGetResourceRequestHandler(null, null, null, &request, 1, 0, null, &disable_default);
        try std.testing.expectEqual(case.refused, h.on_before_resource_load.?(h, null, null, &request, null) == cef.RV_CANCEL);
    }
}

test "a refusal is told again after the view's own blank document, and never about a real one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    var engine = filter.Engine.init(std.testing.allocator);
    defer engine.deinit();
    const v = try RefusalTest.begin(&host, &engine, 0, 0);
    defer RefusalTest.end();

    // A fresh view's about:blank may commit late, on either side of it.
    host.beginClientNavigation(v);
    RefusalTest.started("about:blank");
    try std.testing.expect(RefusalTest.navigate(&.{"https://other.example/"}, RefusalTest.address));
    try std.testing.expectEqual(@as(usize, 1), (try RefusalTest.told(&host, &out, arena)).errors);
    RefusalTest.started("about:blank");
    try std.testing.expectEqual(@as(usize, 1), (try RefusalTest.told(&host, &out, arena)).errors);

    // The back/forward cache restores a page without `on_before_browse`.
    RefusalTest.started("https://site.example/restored");
    try std.testing.expectEqual(@as(usize, 0), (try RefusalTest.told(&host, &out, arena)).errors);
    RefusalTest.started("about:blank");
    try std.testing.expectEqual(@as(usize, 0), (try RefusalTest.told(&host, &out, arena)).errors);
}

test "what the page does next does not swallow a refusal the client has yet to hear" {
    const refused_url = "https://other.example/";
    for ([_]struct { what: []const u8, how: cef.cef_transition_type_t, url: []const u8 = "https://site.example/next", spent: bool = false, told: bool }{
        .{ .what = "a link", .how = cef.TT_LINK, .told = true },
        .{ .what = "a script's location", .how = cef.TT_CLIENT_REDIRECT_FLAG, .told = true },
        .{ .what = "a link that is refused", .how = cef.TT_LINK, .spent = true, .told = true },
        // A newer navigation of the client's own replaces it.
        .{ .what = "the client's next address", .how = RefusalTest.address, .told = false },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.what});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        var engine = filter.Engine.init(std.testing.allocator);
        defer engine.deinit();
        const v = try RefusalTest.begin(&host, &engine, 0, 0);
        defer RefusalTest.end();
        _ = try RefusalTest.told(&host, &out, arena);

        // Refused at the gate, on the engine's IO thread. No poll iteration
        // passes before the next navigation.
        host.beginClientNavigation(v);
        try std.testing.expect(RefusalTest.navigate(&.{refused_url}, RefusalTest.address));
        if (case.spent) host_icpt.interceptSlotFor(host.gpa, v.id).?.pc.exhausted = .nav_cap;
        try std.testing.expectEqual(case.spent, RefusalTest.navigate(&.{case.url}, case.how));
        const got = try RefusalTest.told(&host, &out, arena);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.told)), got.errors);
        if (case.told) try std.testing.expectEqualStrings(refused_url, got.url);
    }
}

test "a deadline that stops the document the client waits for is its answer, and nobody else's" {
    for ([_]struct { how: cef.cef_transition_type_t, arrived: bool, told: bool }{
        .{ .how = RefusalTest.address, .arrived = false, .told = true },
        .{ .how = RefusalTest.address, .arrived = true, .told = false },
        .{ .how = cef.TT_LINK, .arrived = false, .told = false },
    }) |case| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        var out = proto.Outbox.init(std.testing.allocator);
        defer out.deinit();
        var host = Host.init(std.testing.allocator, &out);
        defer host.deinit();
        var engine = filter.Engine.init(std.testing.allocator);
        defer engine.deinit();
        const v = try RefusalTest.begin(&host, &engine, 0, 100_000);
        defer RefusalTest.end();
        try std.testing.expect(!RefusalTest.navigate(&.{"https://site.example/slow"}, case.how));
        if (case.arrived) RefusalTest.started("https://site.example/slow");
        try std.testing.expectEqual(@as(usize, 0), (try RefusalTest.told(&host, &out, arena_state.allocator())).errors);
        host_icpt.interceptSlotFor(host.gpa, v.id).?.pc.started_ms -= 100_000;
        const got = try RefusalTest.told(&host, &out, arena_state.allocator());
        try std.testing.expectEqual(@as(usize, @intFromBool(case.told)), got.errors);
        if (case.told) {
            try std.testing.expectEqualStrings("https://site.example/slow", got.url);
            try std.testing.expectEqualStrings("navigation refused by network policy: deadline", got.msg);
        }
    }
}

test "native navigation budget cancellation preserves the document and rearms explicit reads" {
    try std.testing.expect(apiHash());
    const Fake = struct {
        fn getUrl(_: [*c]cef.cef_request_t) callconv(.c) cef.cef_string_userfree_t {
            const url = cef.cef_string_userfree_utf16_alloc();
            if (url != null) setStr("https://site.example/denied", url);
            return url;
        }
        var transition: cef.cef_transition_type_t = 0;
        fn getTransition(_: [*c]cef.cef_request_t) callconv(.c) cef.cef_transition_type_t {
            return transition;
        }
    };
    for ([_]bool{ false, true }) |untrusted_policy| {
        for ([_]proto.NetReason{ .nav_cap, .request_cap, .byte_cap, .deadline }) |reason| {
            for ([_]bool{ false, true }) |explicit| {
                CallbackArgTest.reset();
                var request = std.mem.zeroes(cef.cef_request_t);
                request.base.release = CallbackArgTest.rel;
                request.get_url = Fake.getUrl;
                request.get_transition_type = Fake.getTransition;
                Fake.transition = if (explicit) cef.TT_EXPLICIT | cef.TT_DIRECT_LOAD_FLAG else cef.TT_LINK;
                var out = proto.Outbox.init(std.testing.allocator);
                defer out.deinit();
                var host = Host.init(std.testing.allocator, &out);
                defer host.deinit();
                g_host = &host;
                defer g_host = null;
                const v = try host.registerView(ViewConstructionTest.req(95, 0));
                v.cef_id = CallbackArgTest.cef_id;
                host.setUrl(v, "https://site.example/healthy");
                host.setTitle(v, "Healthy document");
                v.sem.doc_gen = 9;
                v.sem.doc_token = 123;
                v.sem_context_doc = 123;
                v.sem_want_observer = true;
                const other = try host.registerView(ViewConstructionTest.req(96, 0));
                host.setUrl(other, "https://other.example/healthy");
                host.netPolicySet(.{
                    .view = v.id,
                    .serial = 1,
                    .flags = if (untrusted_policy) proto.NetPolicySet.flag_untrusted else 0,
                    .block_types = 0,
                    .allow_schemes = netpolicy.default_schemes,
                    .max_requests = if (reason == .request_cap) 2 else 0,
                    .max_bytes = if (reason == .byte_cap) 2 else 0,
                    .max_navigations = if (reason == .nav_cap) 2 else 0,
                    .deadline_ms = if (reason == .deadline) 100_000 else 0,
                    .allow_top = &.{"site.example"},
                    .allow_sub = &.{},
                });
                const s = host_icpt.interceptSlotFor(host.gpa, v.id).?;
                s.pc = .{ .started_ms = nowMs(), .requests = 1, .bytes = 1, .navigations = 1 };
                const allowed = s.pc;
                try std.testing.expectEqual(@as(c_int, 0), onBeforeBrowse(null, &CallbackArgTest.browser, &CallbackArgTest.frame, &request, 1, 0));
                try std.testing.expectEqualDeep(allowed, s.pc);
                try std.testing.expectEqual(@as(usize, 3), CallbackArgTest.released);
                switch (reason) {
                    .nav_cap => s.pc.navigations = 2,
                    .request_cap => s.pc.requests = 2,
                    .byte_cap => s.pc.bytes = 2,
                    .deadline => s.pc.started_ms -= 100_000,
                    else => unreachable,
                }
                // Status reads and the accounting flush must not exhaust a
                // navigation budget before the next attempt actually arrives.
                host.netPolicyStatus(.{ .view = v.id, .serial = 0 });
                host.flushNetPolicy();
                try std.testing.expectEqual(if (reason == .deadline) reason else proto.NetReason.none, s.pc.exhausted);
                while (out.front()) |msg| out.advance(msg.bytes.len);
                if (explicit) {
                    _ = try host.pushPending(v, .{ .req = 1, .kind = .read });
                    host.semanticNavigationStarted(v);
                    v.sem_nav.waiting_load_start = true;
                    try std.testing.expect(v.pending.items[0].rearm);
                }
                const before = s.pc;
                const generation = v.sem_nav.generation;
                CallbackArgTest.released = 0;
                try std.testing.expectEqual(@as(c_int, 1), onBeforeBrowse(null, &CallbackArgTest.browser, &CallbackArgTest.frame, &request, 0, 1));
                try std.testing.expectEqual(@as(usize, 3), CallbackArgTest.released);
                try std.testing.expectEqual(before.requests, s.pc.requests);
                try std.testing.expectEqual(before.bytes, s.pc.bytes);
                try std.testing.expectEqual(before.navigations, s.pc.navigations);
                try std.testing.expectEqual(reason, s.pc.exhausted);
                try std.testing.expectEqual(@as(u32, 1), s.pc.denied[@intFromEnum(reason)]);
                try std.testing.expectEqual(@as(u32, 9), v.sem.doc_gen);
                try std.testing.expectEqual(@as(u32, 123), v.sem.doc_token);
                try std.testing.expectEqual(generation, v.sem_nav.generation);
                try std.testing.expect(!v.sem_nav.loading and !v.sem_nav.waiting_load_start);
                if (explicit) try std.testing.expect(!v.pending.items[0].rearm) else try std.testing.expectEqual(@as(u32, 123), v.sem_context_doc);
                try std.testing.expectEqualStrings("https://site.example/healthy", v.url);
                try std.testing.expectEqualStrings("Healthy document", v.title);
                try std.testing.expectEqualStrings("https://other.example/healthy", other.url);
                try std.testing.expect(!other.sem_nav.loading);
                var policy_events: usize = 0;
                var errors: usize = 0;
                while (out.front()) |msg| {
                    var reader = proto.Reader.init(msg.bytes);
                    const wire = (try reader.next()).?;
                    switch (wire.tag) {
                        .ev_net_policy => {
                            const ev = try proto.decode(proto.EvNetPolicy, wire.payload);
                            try std.testing.expectEqual(@intFromEnum(reason), ev.exhausted);
                            try std.testing.expectEqual(before.navigations, ev.navigations);
                            policy_events += 1;
                        },
                        .ev_load_error => {
                            const ev = try proto.decode(proto.EvLoadError, wire.payload);
                            try std.testing.expectEqual(@as(i32, cef.ERR_BLOCKED_BY_CLIENT), ev.code);
                            try std.testing.expectEqualStrings("https://site.example/denied", ev.url);
                            try std.testing.expect(std.mem.endsWith(u8, ev.msg, proto.reasonName(reason)));
                            errors += 1;
                        },
                        .ev_load => try std.testing.expectEqual(@intFromEnum(proto.LoadState.failed), (try proto.decode(proto.EvLoad, wire.payload)).state),
                        .ev_nav_state => {
                            const ev = try proto.decode(proto.EvNavState, wire.payload);
                            try std.testing.expectEqualStrings(v.url, ev.url);
                            try std.testing.expectEqual(@as(u8, 0), ev.loading);
                        },
                        else => return error.UnexpectedEvent,
                    }
                    out.advance(msg.bytes.len);
                }
                try std.testing.expectEqual(@as(usize, 1), policy_events);
                // A link the page followed leaves its document healthy.
                try std.testing.expectEqual(@as(usize, @intFromBool(explicit)), errors);
                var failed_url = std.mem.zeroes(cef.cef_string_t);
                setStr("https://site.example/denied", &failed_url);
                defer cef.cef_string_utf16_clear(&failed_url);
                onLoadError(null, &CallbackArgTest.browser, &CallbackArgTest.frame, cef.ERR_ABORTED, null, &failed_url);
                try std.testing.expect(out.empty());
                onLoadingStateChange(null, &CallbackArgTest.browser, 0, 0, 0);
                try std.testing.expect(!v.nav_loading and !v.sem_nav.loading);
                try std.testing.expectEqualStrings("https://site.example/healthy", v.url);
                var unrelated_browser = CallbackArgTest.browser;
                unrelated_browser.get_identifier = MediaTest.otherIdentifier;
                other.cef_id = 72;
                try std.testing.expectEqual(@as(c_int, 0), onBeforeBrowse(null, &unrelated_browser, &CallbackArgTest.frame, &request, 0, 0));
            }
        }
    }
}

test "waiting loads are let go before the browser is told to stop or close" {
    const t = std.testing;
    try t.expect(apiHash());
    const Order = struct {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        fn say(what: []const u8) void {
            @memcpy(buf[len..][0..what.len], what);
            len += what.len;
        }
        fn cancel(cef_id: c_int) callconv(.c) void {
            if (cef_id == 71) say("cancel ");
        }
        fn stop(_: [*c]cef.cef_browser_t) callconv(.c) void {
            say("stop ");
        }
        fn close(_: [*c]cef.cef_browser_host_t, _: c_int) callconv(.c) void {
            say("close ");
        }
    };
    const restricted = untrusted.enabled;
    const loader = host_icpt.cancel_waiting;
    defer {
        untrusted.enabled = restricted;
        host_icpt.cancel_waiting = loader;
    }
    untrusted.enabled = true;
    host_icpt.cancel_waiting = Order.cancel;
    for ([_]struct { end: enum { stop, refused_policy, deadline, discard, destroy }, order: []const u8 }{
        .{ .end = .stop, .order = "cancel stop " },
        .{ .end = .refused_policy, .order = "cancel stop " },
        .{ .end = .deadline, .order = "cancel stop " },
        .{ .end = .discard, .order = "cancel close " },
        .{ .end = .destroy, .order = "cancel close " },
    }) |case| {
        MediaTest.reset();
        MediaTest.browser.stop_load = Order.stop;
        MediaTest.browser_host.close_browser = Order.close;
        Order.len = 0;
        var out = proto.Outbox.init(t.allocator);
        defer out.deinit();
        var host = Host.init(t.allocator, &out);
        defer host.deinit();
        const v = try host.registerView(ViewConstructionTest.req(97, 0));
        v.browser = &MediaTest.browser;
        v.cef_id = 71;
        const policy: proto.NetPolicySet = .{
            .view = v.id,
            .serial = 1,
            .flags = proto.NetPolicySet.flag_untrusted,
            .block_types = 0,
            .allow_schemes = netpolicy.default_schemes,
            .max_requests = 100,
            .max_bytes = 0,
            .max_navigations = 0,
            .deadline_ms = 100_000,
            .allow_top = &.{"site.example"},
            .allow_sub = &.{},
        };
        host.netPolicySet(policy);
        try t.expect(host_icpt.untrustedPolicyPresent(v.id));
        switch (case.end) {
            .stop => host.navAction(.{ .view = v.id, .action = @intFromEnum(proto.NavAct.stop) }),
            .refused_policy => {
                var wider = policy;
                wider.serial = 2;
                wider.max_requests = 200;
                host.netPolicySet(wider);
            },
            .deadline => {
                host_icpt.interceptSlotFor(host.gpa, v.id).?.pc.started_ms -= 100_000;
                host.flushNetPolicy();
            },
            .discard => host.discardView(v.id),
            .destroy => host.destroyView(v.id),
        }
        try t.expectEqualStrings(case.order, Order.buf[0..Order.len]);
    }
}

test "controller budget preflight precedes semantic invalidation CEF history calls and revival" {
    try std.testing.expect(apiHash());
    const Fake = struct {
        var calls: usize = 0;
        fn action(_: [*c]cef.cef_browser_t) callconv(.c) void {
            calls += 1;
        }
        fn canGo(_: [*c]cef.cef_browser_t) callconv(.c) c_int {
            calls += 1;
            return 1;
        }
    };
    for ([_]proto.NetReason{ .nav_cap, .request_cap, .byte_cap, .deadline }) |reason| {
        for (0..5) |operation| {
            MediaTest.reset();
            MediaTest.browser.can_go_back = Fake.canGo;
            MediaTest.browser.can_go_forward = Fake.canGo;
            MediaTest.browser.go_back = Fake.action;
            MediaTest.browser.go_forward = Fake.action;
            MediaTest.browser.reload = Fake.action;
            MediaTest.browser.reload_ignore_cache = Fake.action;
            MediaTest.browser.stop_load = Fake.action;
            var out = proto.Outbox.init(std.testing.allocator);
            defer out.deinit();
            var host = Host.init(std.testing.allocator, &out);
            defer host.deinit();
            const v = try host.registerView(ViewConstructionTest.req(97, 0));
            v.browser = &MediaTest.browser;
            v.cef_id = 71;
            host.setUrl(v, "https://site.example/healthy");
            host.setTitle(v, "Healthy document");
            const target = "https://site.example/next";
            const action = ([_]proto.NavAct{ .back, .forward, .reload, .reload_no_cache })[@min(operation, 3)];
            // The unpolicied control still reaches the same native entry point.
            Fake.calls = 0;
            if (operation == 4) host.navigate(.{ .view = v.id, .url = target }) else host.navAction(.{ .view = v.id, .action = @intFromEnum(action) });
            try std.testing.expect(Fake.calls != 0 or MediaTest.navigations == 1);
            host.netPolicySet(.{
                .view = v.id,
                .serial = 1,
                .flags = 0,
                .block_types = 0,
                .allow_schemes = netpolicy.default_schemes,
                .max_requests = if (reason == .request_cap) 2 else 0,
                .max_bytes = if (reason == .byte_cap) 2 else 0,
                .max_navigations = if (reason == .nav_cap) 2 else 0,
                .deadline_ms = if (reason == .deadline) 100_000 else 0,
                .allow_top = &.{"site.example"},
                .allow_sub = &.{},
            });
            const s = host_icpt.interceptSlotFor(host.gpa, v.id).?;
            s.pc = .{ .started_ms = nowMs(), .requests = 1, .bytes = 1, .navigations = 1 };
            const allowed = s.pc;
            Fake.calls = 0;
            MediaTest.navigations = 0;
            if (operation == 4) host.navigate(.{ .view = v.id, .url = target }) else host.navAction(.{ .view = v.id, .action = @intFromEnum(action) });
            try std.testing.expect(Fake.calls != 0 or MediaTest.navigations == 1);
            try std.testing.expectEqualDeep(allowed, s.pc);
            switch (reason) {
                .nav_cap => s.pc.navigations = 2,
                .request_cap => s.pc.requests = 2,
                .byte_cap => s.pc.bytes = 2,
                .deadline => s.pc.started_ms -= 100_000,
                else => unreachable,
            }
            while (out.front()) |msg| out.advance(msg.bytes.len);
            v.sem_nav.rearmed();
            v.sem_context_doc = 123;
            v.load_retry = .settled;
            _ = try host.pushPending(v, .{ .req = 1, .kind = .read });
            const before = s.pc;
            const generation = v.sem_nav.generation;
            Fake.calls = 0;
            MediaTest.navigations = 0;
            if (operation == 4) host.navigate(.{ .view = v.id, .url = target }) else host.navAction(.{ .view = v.id, .action = @intFromEnum(action) });
            try std.testing.expectEqual(@as(usize, 0), Fake.calls);
            try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
            try std.testing.expectEqual(generation, v.sem_nav.generation);
            try std.testing.expectEqual(@as(u32, 123), v.sem_context_doc);
            try std.testing.expect(!v.sem_nav.loading and !v.pending.items[0].rearm);
            try std.testing.expectEqual(loadretry.State.settled, v.load_retry);
            try std.testing.expectEqualStrings("https://site.example/healthy", v.url);
            try std.testing.expectEqualStrings("Healthy document", v.title);
            try std.testing.expectEqual(reason, s.pc.exhausted);
            try std.testing.expectEqual(before.requests, s.pc.requests);
            try std.testing.expectEqual(before.navigations, s.pc.navigations);
            try std.testing.expectEqual(before.bytes, s.pc.bytes);
            try std.testing.expectEqual(@as(u32, 1), s.pc.denied[@intFromEnum(reason)]);
            var errors: usize = 0;
            while (out.front()) |msg| {
                var reader = proto.Reader.init(msg.bytes);
                const wire = (try reader.next()).?;
                if (wire.tag == .ev_load_error) {
                    const ev = try proto.decode(proto.EvLoadError, wire.payload);
                    const expected = if (operation == 4) target else if (action == .back or action == .forward) "" else v.url;
                    try std.testing.expectEqualStrings(expected, ev.url);
                    try std.testing.expect(std.mem.endsWith(u8, ev.msg, proto.reasonName(reason)));
                    errors += 1;
                } else if (wire.tag == .ev_nav_state) {
                    const ev = try proto.decode(proto.EvNavState, wire.payload);
                    try std.testing.expectEqualStrings(v.url, ev.url);
                    try std.testing.expectEqual(@as(u8, 0), ev.loading);
                }
                out.advance(msg.bytes.len);
            }
            try std.testing.expectEqual(@as(usize, 1), errors);
            const denied = s.pc.denied;
            host.navAction(.{ .view = v.id, .action = @intFromEnum(proto.NavAct.stop) });
            try std.testing.expectEqual(@as(usize, 1), Fake.calls);
            try std.testing.expectEqualDeep(denied, s.pc.denied);
            v.discarded = true;
            Fake.calls = 0;
            host.navAction(.{ .view = v.id, .action = @intFromEnum(proto.NavAct.stop) });
            try std.testing.expectEqual(@as(usize, 0), Fake.calls);
            if (operation == 4) host.navigate(.{ .view = v.id, .url = target }) else host.navAction(.{ .view = v.id, .action = @intFromEnum(action) });
            try std.testing.expect(v.discarded);
            try std.testing.expectEqual(@as(usize, 0), Fake.calls);
            try std.testing.expectEqual(@as(usize, 0), MediaTest.navigations);
        }
    }
}

test "semantic.js names the bootstrap event the served bootstrap dispatches, and installs no global" {
    // The event name has two homes (the generated bootstrap in webext.zig
    // and the listener here); this keeps them one vocabulary.
    try std.testing.expect(std.mem.indexOf(u8, semantic_js, "\"" ++ host_webext.ext_boot_event ++ "\"") != null);
    // The handler is RETURNED to the renderer, never published.
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, semantic_js, "\n"), "return handle;\n})"));
    for ([_][]const u8{ "__sketerm", "Symbol.for(", "defineProperty(window", "globalThis" }) |trace| {
        if (std.mem.indexOf(u8, semantic_js, trace) != null) {
            std.debug.print("semantic.js mentions {s}\n", .{trace});
            return error.PageVisibleTrace;
        }
    }
}

test "renderer context guard turns renderers nondumpable, leaves the inherited core limit alone, and fails closed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var parent_limit: c.struct_rlimit = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.getrlimit(c.RLIMIT_CORE, &parent_limit));
    const parent_dumpable = c.prctl(c.PR_GET_DUMPABLE, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0));
    for ([_]bool{ false, true }) |deny_prctl| {
        const pid = c.fork();
        try std.testing.expect(pid >= 0);
        if (pid == 0) {
            if (c.prctl(c.PR_SET_DUMPABLE, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) != 0) c._exit(20);
            untrusted.enabled = false;
            onContextCreated(null, null, null, null);
            if (c.prctl(c.PR_GET_DUMPABLE, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) != 1) c._exit(21);
            if (deny_prctl) {
                const Insn = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
                const Program = extern struct { len: u16, filter: [*]const Insn };
                // Linux seccomp: deny prctl to exercise the real setter failure.
                const filter_program = [_]Insn{
                    .{ .code = 0x20, .k = 0 },
                    .{ .code = 0x15, .jf = 1, .k = @intFromEnum(std.os.linux.SYS.prctl) },
                    .{ .code = 0x06, .k = 0x00050000 | c.EPERM },
                    .{ .code = 0x06, .k = 0x7fff0000 },
                };
                const program = Program{ .len = filter_program.len, .filter = &filter_program };
                if (c.prctl(c.PR_SET_NO_NEW_PRIVS, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) != 0 or
                    c.prctl(c.PR_SET_SECCOMP, @as(c_ulong, 2), @as(c_ulong, @intFromPtr(&program)), @as(c_ulong, 0), @as(c_ulong, 0)) != 0) c._exit(22);
            }
            untrusted.enabled = true;
            for (0..2) |_| {
                onContextCreated(null, null, null, null);
                if (deny_prctl) c._exit(23);
                // A sandboxed renderer may not setrlimit, so the guard must not try.
                var limit: c.struct_rlimit = undefined;
                if (c.getrlimit(c.RLIMIT_CORE, &limit) != 0 or limit.rlim_cur != parent_limit.rlim_cur or
                    limit.rlim_max != parent_limit.rlim_max or
                    c.prctl(c.PR_GET_DUMPABLE, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) != 0) c._exit(24);
                if (c.prctl(c.PR_SET_DUMPABLE, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) != 0) c._exit(25);
            }
            c._exit(0);
        }
        var status: c_int = 0;
        try std.testing.expectEqual(pid, c.waitpid(pid, &status, 0));
        try std.testing.expect(c.WIFEXITED(status));
        try std.testing.expectEqual(@as(c_int, if (deny_prctl) 1 else 0), c.WEXITSTATUS(status));
    }
    var after: c.struct_rlimit = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.getrlimit(c.RLIMIT_CORE, &after));
    try std.testing.expectEqualDeep(parent_limit, after);
    try std.testing.expectEqual(parent_dumpable, c.prctl(c.PR_GET_DUMPABLE, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)));
}

test "a background page replacing its document drops its ports and returns every argument" {
    // `on_load_start` used to leave a background page before the Port
    // sweep, so a `location.href` replacement kept its ports alive; and
    // every callback used to keep the reference libcef wraps each
    // argument with, which is the per-request leak the helper carried.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    g_host = &host;
    defer g_host = null;

    const page = try host.registerView(ViewConstructionTest.req(21, 0));
    const bg = try host.registerView(ViewConstructionTest.req(22, 0));
    bg.webext_bg = true;
    bg.webext_bg_up = true;
    bg.cef_id = CallbackArgTest.cef_id;
    try host.webext_ports.append(host.gpa, .{
        .gid = 1,
        .ext = try host.gpa.dupe(u8, "ext@example"),
        .a_view = page.id,
        .b_view = bg.id,
    });

    CallbackArgTest.reset();
    onLoadStart(null, &CallbackArgTest.browser, &CallbackArgTest.frame, 0);
    try std.testing.expectEqual(@as(usize, 0), host.webext_ports.items.len);
    try std.testing.expectEqual(@as(usize, 2), CallbackArgTest.released);
}

test "a message for a background page waits until its document has loaded, at the latest" {
    // The empty document a browser starts with drops one, and its sender
    // then hung for `route_reply_timeout_ms`: any content script that
    // spoke up while the extension was still starting.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    g_host = &host;
    defer g_host = null;

    const bg = try host.registerView(ViewConstructionTest.req(22, 0));
    bg.webext_bg = true;
    bg.cef_id = CallbackArgTest.cef_id;
    host.sendToBackground(bg, 1, "first");
    host.sendToBackground(bg, 2, "second");
    try std.testing.expectEqual(@as(usize, 2), bg.webext_held.items.len);
    try std.testing.expectEqualStrings("first", bg.webext_held.items[0].json);

    CallbackArgTest.reset();
    onLoadEnd(null, &CallbackArgTest.browser, &CallbackArgTest.frame, 200);
    try std.testing.expectEqual(@as(usize, 0), bg.webext_held.items.len);
    host.sendToBackground(bg, 3, "straight through");
    try std.testing.expectEqual(@as(usize, 0), bg.webext_held.items.len);

    // A replaced document starts empty too.
    CallbackArgTest.reset();
    onLoadStart(null, &CallbackArgTest.browser, &CallbackArgTest.frame, 0);
    host.sendToBackground(bg, 4, "held again");
    try std.testing.expectEqual(@as(usize, 1), bg.webext_held.items.len);
}

test "a background page says itself when it takes messages, and gets none whose sender was answered" {
    const gpa = std.testing.allocator;
    var out = proto.Outbox.init(gpa);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(gpa, &out);
    defer host.deinit();

    const page = try host.registerView(ViewConstructionTest.req(21, 0));
    const bg = try host.registerView(ViewConstructionTest.req(22, 0));
    bg.webext_bg = true;
    try host.webext.exts.append(gpa, .{
        .id = try gpa.dupe(u8, "one@sketerm.test"),
        .dir = try gpa.dupe(u8, "/one"),
        .enabled = true,
        .ok = true,
        .capability = @splat('1'),
        .capability_ok = true,
        .bg_view = bg.id,
    });
    const wait = struct {
        fn wait(h: *Host, from: *View, to: *View, gid: u32, deadline_ms: i64) !void {
            const ext = try h.gpa.dupe(u8, "one@sketerm.test");
            try std.testing.expect(h.pushReply(.{ .kind = .message, .gid = gid, .origin_view = from.id, .origin_req = gid, .reply_view = to.id, .ext = ext, .deadline_ms = deadline_ms }));
            h.sendToBackground(to, gid, "a command");
        }
    }.wait;
    try wait(&host, page, bg, 1, 100);
    try wait(&host, page, bg, 2, 200);

    // Its deadline passes: the sender hears that nobody answered, and may ask again.
    host.semanticPump(150);
    try std.testing.expectEqual(@as(usize, 1), host.webext_replies.items.len);
    try std.testing.expectEqual(@as(usize, 1), bg.webext_held.items.len);
    try std.testing.expectEqual(@as(u32, 2), bg.webext_held.items[0].gid);
    // A sender that went away was told nothing, and has said what it said.
    host.repliesAbandonView(page.id);
    try std.testing.expectEqual(@as(usize, 1), bg.webext_held.items.len);

    const ready = "{\"op\":\"ext-ready\",\"ext\":\"one@sketerm.test\",\"cap\":\"" ++ @as([32]u8, @splat('1')) ++ "\"}";
    // Not the page's to say, nor a frame's inside the background page.
    host.onScriptMessage(page, ready);
    bg.cur_frame_id = 3;
    host.onScriptMessage(bg, ready);
    try std.testing.expect(!bg.webext_bg_up);
    bg.cur_frame_id = 0;
    host.onScriptMessage(bg, ready);
    try std.testing.expect(bg.webext_bg_up);
    try std.testing.expectEqual(@as(usize, 0), bg.webext_held.items.len);
}

/// The commands a view's main frame was sent, in order.
const SentTest = struct {
    var text: [256]u8 = undefined;
    var len: usize = 0;

    fn mainFrame(_: [*c]cef.cef_browser_t) callconv(.c) [*c]cef.cef_frame_t {
        return &CallbackArgTest.frame;
    }

    fn send(_: [*c]cef.cef_frame_t, _: cef.cef_process_id_t, msg: [*c]cef.cef_process_message_t) callconv(.c) void {
        defer releaseArg(msg);
        const args: *cef.cef_list_value_t = msg.*.get_argument_list.?(msg) orelse return;
        defer release(&args.base);
        var buf: [64]u8 = undefined;
        const payload = userfreeInto(args.get_string.?(args, SemCmd.arg_payload), &buf);
        @memcpy(text[len..][0..payload.len], payload);
        len += payload.len;
    }

    fn reset() void {
        CallbackArgTest.reset();
        CallbackArgTest.browser.get_main_frame = mainFrame;
        CallbackArgTest.frame.send_process_message = send;
        len = 0;
    }
};

test "a Port opened while a background page starts waits for that page" {
    try std.testing.expect(apiHash());
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    g_host = &host;
    defer g_host = null;

    SentTest.reset();
    const browser = &CallbackArgTest.browser;
    const frame = &CallbackArgTest.frame;
    const page = try host.registerView(ViewConstructionTest.req(23, 0));
    const bg = try host.registerView(ViewConstructionTest.req(24, 0));
    bg.webext_bg = true;
    bg.cef_id = CallbackArgTest.cef_id;
    bg.browser = browser;
    defer bg.browser = null;

    host.sendPort(bg, "[1]");
    // A Port that was opened meanwhile is for the document that starts now.
    try host.webext_ports.append(host.gpa, .{
        .gid = 1,
        .ext = try host.gpa.dupe(u8, "ext@example"),
        .a_view = page.id,
        .b_view = bg.id,
    });
    onLoadStart(null, browser, frame, 0);
    host.sendPort(bg, "[2]");
    try std.testing.expectEqualStrings("", SentTest.text[0..SentTest.len]);
    try std.testing.expectEqual(@as(usize, 1), host.webext_ports.items.len);

    onLoadEnd(null, browser, frame, 200);
    host.sendPort(bg, "[3]");
    try std.testing.expectEqualStrings("[1][2][3]", SentTest.text[0..SentTest.len]);

    // The next document has listeners of its own.
    onLoadStart(null, browser, frame, 0);
    try std.testing.expectEqual(@as(usize, 0), host.webext_ports.items.len);
    host.sendPort(bg, "[4]");
    try std.testing.expectEqualStrings("[1][2][3]", SentTest.text[0..SentTest.len]);
    onLoadEnd(null, browser, frame, 200);
    try std.testing.expectEqualStrings("[1][2][3][4]", SentTest.text[0..SentTest.len]);
}

/// A `cef_request_context_t` whose only live vtable slot counts releases.
const ContextCreateTest = struct {
    var rc: cef.cef_request_context_t = undefined;
    var released: usize = 0;
    var created: usize = 0;

    fn rel(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
        released += 1;
        return 1;
    }

    fn create(_: ?*anyopaque, _: *const cef.cef_request_context_settings_t) ?*cef.cef_request_context_t {
        created += 1;
        rc = std.mem.zeroes(cef.cef_request_context_t);
        rc.base.base.release = rel;
        return &rc;
    }

    fn ops() ContextCreateOps {
        released = 0;
        return .{ .create = create };
    }
};

/// The settings an engine reports, as `routeMismatch` reads them.
const RouteEngine = struct {
    var mode: []const u8 = "";
    var server: []const u8 = "";
    var bypass: []const u8 = "";
    var pac: []const u8 = "";
    var webrtc: []const u8 = "";

    fn get(_: [*c]cef.cef_preference_manager_t, key: [*c]const cef.cef_string_t) callconv(.c) [*c]cef.cef_value_t {
        var name = Utf8.init(key);
        defer name.free();
        const val = cef.cef_value_create();
        if (std.mem.eql(u8, name.slice(), "webrtc.ip_handling_policy")) {
            var text = std.mem.zeroes(cef.cef_string_t);
            defer cef.cef_string_utf16_clear(&text);
            setStr(webrtc, &text);
            _ = val.*.set_string.?(val, &text);
        } else if (std.mem.eql(u8, name.slice(), "proxy")) {
            const dict = cef.cef_dictionary_value_create();
            for ([_][2][]const u8{ .{ "mode", mode }, .{ "server", server }, .{ "bypass_list", bypass }, .{ "pac_url", pac } }) |field| {
                if (field[1].len == 0) continue;
                var k = std.mem.zeroes(cef.cef_string_t);
                defer cef.cef_string_utf16_clear(&k);
                setStr(field[0], &k);
                var v = std.mem.zeroes(cef.cef_string_t);
                defer cef.cef_string_utf16_clear(&v);
                setStr(field[1], &v);
                _ = dict.*.set_string.?(dict, &k, &v);
            }
            _ = val.*.set_dictionary.?(val, dict);
        }
        return val;
    }
};

test "a route is served only on the engine's own word for exactly its proxy and WebRTC policy" {
    try std.testing.expect(apiHash());
    const E = RouteEngine;
    const route = "socks5://127.0.0.1:9050";
    var pm = std.mem.zeroes(cef.cef_preference_manager_t);
    pm.get_preference = E.get;
    const Case = struct {
        mode: []const u8 = "fixed_servers",
        server: []const u8 = route,
        bypass: []const u8 = "<-loopback>",
        pac: []const u8 = "",
        webrtc: []const u8 = "disable_non_proxied_udp",
        refused: ?[]const u8 = "proxy",
    };
    for ([_]Case{
        .{ .mode = "direct", .server = "", .bypass = "" }, // --no-proxy-server, or a policy
        .{ .mode = "system" },
        .{ .server = "socks5://127.0.0.1:9051" },
        .{ .bypass = "" }, // loopback would go direct
        .{ .bypass = "<-loopback>;*.example" },
        .{ .pac = "http://policy.example/pac" },
        .{ .webrtc = "default", .refused = "WebRTC" },
        .{ .webrtc = "", .refused = "WebRTC" },
        .{ .refused = null }, // last: the null cases below start from it
    }) |case| {
        E.mode = case.mode;
        E.server = case.server;
        E.bypass = case.bypass;
        E.pac = case.pac;
        E.webrtc = case.webrtc;
        const why = routeMismatch(&pm, &pm, route);
        try std.testing.expectEqual(case.refused == null, why == null);
        if (case.refused) |word| try std.testing.expect(std.mem.indexOf(u8, why.?, word) != null);
    }
    // An engine that cannot be asked is not on the route: neither the
    // browser's settings nor the profile's may be missing.
    try std.testing.expect(routeMismatch(null, &pm, route) != null);
    try std.testing.expect(routeMismatch(&pm, null, route) != null);
}

test "a refused route opens no context, no view and no browser" {
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    host.refuseRoute("the engine's proxy setting is not the route's");

    var context_ops = ContextCreateTest.ops();
    ContextCreateTest.created = 0;
    host.contextCreateWith(.{ .id = 5, .ephemeral = 0, .name = "refused", .proxy = "" }, &context_ops);
    try std.testing.expectEqual(@as(usize, 0), ContextCreateTest.created);
    try std.testing.expect(host.lookupContext(5) == null);

    // Not even an un-containered view on the global context.
    var injected: ViewConstructionTest = .{};
    var spawn_ops = injected.ops();
    try host.createViewAtWith(ViewConstructionTest.req(9, 0), "", &spawn_ops);
    try std.testing.expectEqual(@as(usize, 0), injected.browser_calls);
    try std.testing.expectEqual(@as(usize, 0), host.viewCount());
    var reader = proto.Reader.init(out.front().?.bytes);
    const frame = (try reader.next()).?;
    try std.testing.expectEqual(proto.Tag.ev_view_create_failed, frame.tag);
    const failure = try proto.decode(proto.EvViewCreateFailed, frame.payload);
    try std.testing.expectEqualStrings(host.route_refusal, failure.reason);
    // The same gate covers every other browser the instance could make
    // (revivals, popups, background pages).
    const v = try host.registerView(ViewConstructionTest.req(10, 0));
    try std.testing.expectError(error.RouteRefused, host.requireContext(v));
}

test "an accepted context is released exactly once, by its destroy" {
    // A registration holds ONE reference, and `contextDestroy` is the
    // only thing that drops it.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    var context_ops = ContextCreateTest.ops();
    host.contextCreateWith(.{ .id = 5, .ephemeral = 1, .name = "kept", .proxy = "" }, &context_ops);
    try std.testing.expectEqual(@as(usize, 0), ContextCreateTest.released);
    try std.testing.expectEqual(@as(usize, 1), host.contexts.items.len);
    try std.testing.expect(host.lookupContext(5) != null);

    host.contextDestroy(5);
    try std.testing.expectEqual(@as(usize, 1), ContextCreateTest.released);
    try std.testing.expectEqual(@as(usize, 0), host.contexts.items.len);
}

test "no browser is asked for in a saved profile until the engine says that it is open" {
    const t = std.testing;
    const Engine = struct {
        /// Balance of the references our code takes and gives back.
        var refs: isize = 0;
        fn add(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) void {
            refs += 1;
        }
        fn rel(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
            refs -= 1;
            return 0;
        }
        fn same(a: [*c]cef.cef_request_context_t, b: [*c]cef.cef_request_context_t) callconv(.c) c_int {
            defer _ = rel(&b.*.base.base);
            return @intFromBool(a == b);
        }
        fn create(ctx: ?*anyopaque, _: *const cef.cef_request_context_settings_t) ?*cef.cef_request_context_t {
            const rc: *cef.cef_request_context_t = @ptrCast(@alignCast(ctx.?));
            rc.* = std.mem.zeroes(cef.cef_request_context_t);
            rc.base.base.add_ref = add;
            rc.base.base.release = rel;
            rc.is_same = same;
            refs += 1;
            return rc;
        }
        /// The engine's callback; it carries one reference.
        fn opened(rc: *cef.cef_request_context_t) void {
            refs += 1;
            onRequestContextInitialized(null, rc);
        }
    };
    Engine.refs = 0;
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    {
        var host = Host.init(t.allocator, &out);
        defer host.deinit();
        g_host = &host;
        defer g_host = null;

        // What never touches the disk is usable at once: a throwaway
        // identity, and a named one on a helper without a profile store.
        var rcs: [4]cef.cef_request_context_t = undefined;
        host.contextCreateWith(.{ .id = 4, .ephemeral = 0, .name = "nostore", .proxy = "" }, &.{ .ctx = &rcs[0], .create = Engine.create });
        host.profile_dir = "/profiles";
        host.contextCreateWith(.{ .id = 7, .ephemeral = 1, .name = "", .proxy = "" }, &.{ .ctx = &rcs[1], .create = Engine.create });
        host.contextCreateWith(.{ .id = 5, .ephemeral = 0, .name = "kept", .proxy = "" }, &.{ .ctx = &rcs[2], .create = Engine.create });
        host.contextCreateWith(.{ .id = 6, .ephemeral = 0, .name = "other", .proxy = "" }, &.{ .ctx = &rcs[3], .create = Engine.create });
        for ([_]struct { u32, bool }{ .{ 0, false }, .{ 4, false }, .{ 7, false }, .{ 5, true }, .{ 6, true }, .{ 99, false } }) |row|
            try t.expectEqual(row[1], host.profileOpening(row[0]));

        // Asked too early it is refused by name, without the engine.
        var injected: ViewConstructionTest = .{};
        var spawn_ops = injected.ops();
        try host.createViewAtWith(ViewConstructionTest.req(9, 5), "", &spawn_ops);
        try t.expectEqual(@as(usize, 0), injected.browser_calls);
        var reader = proto.Reader.init(out.front().?.bytes);
        const failure = try proto.decode(proto.EvViewCreateFailed, (try reader.next()).?.payload);
        try t.expectEqual(@as(u32, 5), failure.context);
        try t.expectEqualStrings("the saved profile was still opening after 10 s", failure.reason);

        // One profile's answer opens that profile only.
        Engine.opened(&rcs[2]);
        try t.expect(!host.profileOpening(5));
        try t.expect(host.profileOpening(6));
        try host.createViewAtWith(ViewConstructionTest.req(9, 5), "", &spawn_ops);
        try t.expectEqual(@as(usize, 1), injected.browser_calls);
        // One that was let go meanwhile answers nobody.
        host.contextDestroy(6);
        Engine.opened(&rcs[3]);
        try t.expect(!host.profileOpening(6));
    }
    try t.expectEqual(@as(isize, 0), Engine.refs);
}

test "a persistent jar directory is named by the id its OWNER minted" {
    // Multi-client windows the engine's context ids per connection, but
    // the jar directory is the CLIENT's durable profile store's own
    // `profile-<name>-<id>`: keyed on the global id instead, a client
    // that reconnects on another window would land in a fresh, empty
    // jar and orphan the one holding its cookies.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();
    var buf: [256]u8 = undefined;

    host.dispatch_conn = 3;
    try std.testing.expectEqual(@as(u32, 4), host.ownerCtxId(3 * proto.CONN_ID_WINDOW + 4));
    try std.testing.expectEqualStrings(
        "profile-work-4",
        sanitizeContextName("profile-work", host.ownerCtxId(3 * proto.CONN_ID_WINDOW + 4), &buf),
    );

    // Another connection, same profile: the same directory.
    host.dispatch_conn = 7;
    try std.testing.expectEqualStrings(
        "profile-work-4",
        sanitizeContextName("profile-work", host.ownerCtxId(7 * proto.CONN_ID_WINDOW + 4), &buf),
    );

    // A frame dispatched outside any connection carries an untranslated
    // id, and an id below its window is left alone rather than wrapped.
    host.dispatch_conn = 0;
    try std.testing.expectEqual(@as(u32, 4), host.ownerCtxId(4));
    host.dispatch_conn = 9;
    try std.testing.expectEqual(@as(u32, 4), host.ownerCtxId(4));
}

test "a popup whose owner's container vanished is refused before the engine call" {
    // The owner page keeps working after its container is destroyed, so
    // the popup it opens is the one path that could still hand a
    // container's page to the global context.
    var out = proto.Outbox.init(std.testing.allocator);
    defer out.deinit();
    defer ViewConstructionTest.closeOutboxFds(&out);
    var host = Host.init(std.testing.allocator, &out);
    defer host.deinit();

    const v = try host.registerView(ViewConstructionTest.req(proto.WEBEXT_POPUP_VIEW_BASE + 1, 7));
    v.webext_popup = true;
    try std.testing.expectError(error.ContextGone, host.spawnPopup(v, "about:blank"));
    try std.testing.expect(v.browser == null);
}

// ---------------------------------------------------------------------
// Cookies + site data (capability "sitedata")
// ---------------------------------------------------------------------
const clear_storage_js = host_cookies.clear_storage_js;
pub const CookieJob = host_cookies.CookieJob;
const CookieShadow = host_cookies.CookieShadow;
const onCanSendCookie = host_cookies.onCanSendCookie;
const onCanSaveCookie = host_cookies.onCanSaveCookie;
const onGetCookieAccessFilter = host_cookies.onGetCookieAccessFilter;

const FilterFetch = host_icpt.FilterFetch;
pub const gmXhrStart = host_icpt.gmXhrStart;
const filterSubPump = host_icpt.filterSubPump;
const filterSubTick = host_icpt.filterSubTick;
pub const filterSubShutdown = host_icpt.filterSubShutdown;
pub const filterSubBusy = host_icpt.filterSubBusy;
const filterSubAbandon = host_icpt.filterSubAbandon;
pub const JobRef = host_icpt.JobRef;
pub const jobVisit = host_icpt.jobVisit;
const interceptRegister = host_icpt.interceptRegister;
const interceptSlotFor = host_icpt.interceptSlotFor;
const interceptUnregister = host_icpt.interceptUnregister;
pub const interceptInit = host_icpt.interceptInit;
pub const interceptDeinit = host_icpt.interceptDeinit;
pub const cosmeticEnabledFor = host_icpt.cosmeticEnabledFor;
pub const cosmeticCss = host_icpt.cosmeticCss;
pub const jsonU32 = host_icpt.jsonU32;
pub const jsonBool = host_icpt.jsonBool;
pub const jsonStrField = host_icpt.jsonStrField;
pub const userfreeInto = host_icpt.userfreeInto;
const onBeforeResourceLoad = host_icpt.onBeforeResourceLoad;
const onResourceResponse = host_icpt.onResourceResponse;
const onResourceRedirect = host_icpt.onResourceRedirect;
const netErrorName = host_icpt.netErrorName;
const onResourceLoadComplete = host_icpt.onResourceLoadComplete;

pub const HOLD_HDR_MAX = host_wreq.HOLD_HDR_MAX;
pub const webrequestWakeFd = host_wreq.webrequestWakeFd;
pub const webrequestBusy = host_wreq.webrequestBusy;
pub const webrequestDrainWake = host_wreq.webrequestDrainWake;
pub const wreqInitPipe = host_wreq.wreqInitPipe;
pub const wreqReadTimeoutEnv = host_wreq.wreqReadTimeoutEnv;
pub const wreqTypeOf = host_wreq.wreqTypeOf;
pub const headerMapJson = host_wreq.headerMapJson;
pub const utf16Into = host_wreq.utf16Into;
pub const wreqConsider = host_wreq.wreqConsider;
pub const wreqNotifyAll = host_wreq.wreqNotifyAll;
pub const wreqAbandonExt = host_wreq.wreqAbandonExt;
pub const wreqAbandonView = host_wreq.wreqAbandonView;
pub const webrequestDeinit = host_wreq.webrequestDeinit;
const onGetResourceRequestHandler = host_wreq.onGetResourceRequestHandler;

/// UI thread, always from the message loop: see `Host.profileOpening`.
fn onRequestContextInitialized(
    _: [*c]cef.cef_request_context_handler_t,
    context: [*c]cef.cef_request_context_t,
) callconv(.c) void {
    const rc: *cef.cef_request_context_t = context orelse return;
    defer release(&rc.base.base);
    if (g_host) |host| host.profileOpened(rc);
}

/// Whether both name one browser context. Pointers cannot say: libcef may
/// wrap the same object anew each time it crosses. `is_same` consumes the
/// reference it is passed.
fn sameRequestContext(a: *cef.cef_request_context_t, b: *cef.cef_request_context_t) bool {
    const f = a.is_same orelse return false;
    addRef(&b.base.base);
    return f(a, b) != 0;
}

fn onContextResourceRequestHandler(
    _: [*c]cef.cef_request_context_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    request: [*c]cef.cef_request_t,
    is_navigation: c_int,
    is_download: c_int,
    initiator: [*c]const cef.cef_string_t,
    disable_default: [*c]c_int,
) callconv(.c) [*c]cef.cef_resource_request_handler_t {
    return onGetResourceRequestHandler(null, browser, frame, request, is_navigation, is_download, initiator, disable_default);
}

// ---------------------------------------------------------------------
// Small CEF call helpers
// ---------------------------------------------------------------------

/// The windowless `cef_window_info_t` every browser this helper makes
/// is created with — the ordinary views AND the inspector, which is
/// exactly what makes DevTools just another view.
pub fn windowlessInfo() cef.cef_window_info_t {
    var winfo = std.mem.zeroes(cef.cef_window_info_t);
    winfo.size = @sizeOf(cef.cef_window_info_t);
    winfo.windowless_rendering_enabled = 1;
    // `external_begin_frame_enabled` stays 0: the engine paces itself
    // (see `externalPacingLatency`).
    // Fixed at browser creation. Losing GPU compositing falls back to
    // OnPaint, but a failed shared frame allocation need not: ozone.choose
    // rules out shared textures up front on software mux displays.
    winfo.shared_texture_enabled = if (accelerated) 1 else 0;
    winfo.runtime_style = cef.CEF_RUNTIME_STYLE_ALLOY;
    return winfo;
}

pub fn windowlessSettings(v: *View) cef.cef_browser_settings_t {
    var bsettings = std.mem.zeroes(cef.cef_browser_settings_t);
    bsettings.size = @sizeOf(cef.cef_browser_settings_t);
    bsettings.windowless_frame_rate = effectiveWindowlessFps(v.max_fps);
    // OPAQUE WHITE, PER BROWSER. A windowless browser defaults to
    // TRANSPARENT, and a page that specifies no background of its own
    // then paints (0,0,0,0) everywhere: a perfectly healthy page
    // photographs as a uniformly black frame (measured — the centre
    // pixel is exactly {0,0,0,0}, smoke-web stage 22c).
    // `CefSettings.background_color` is documented as the fallback for
    // a zero value here and is ALREADY opaque white in `initialize`,
    // but measurably does not reach an alloy windowless browser: only
    // this per-browser value does. Do not delete it in favour of the
    // global one.
    bsettings.background_color = 0xffffffff;
    return bsettings;
}

/// Re-show (i.e. focus) an inspector the engine already has open for
/// `src`. CEF documents `show_dev_tools` on an open inspector as a
/// focus request that ignores every other argument.
fn focusDevTools(src: *View, at: [*c]const cef.cef_point_t) void {
    const host = browserHost(src) orelse return;
    defer release(&host.base);
    if (host.show_dev_tools) |show| show(host, null, null, null, at);
}

/// Whether the view's browser really renders off-screen. An engine can
/// refuse a windowless request (CEF's DevTools window does — see
/// `Host.adoptBrowser`), and a windowed browser delivers no frame this
/// protocol can carry.
fn isWindowless(v: *View) bool {
    const host = browserHost(v) orelse return false;
    defer release(&host.base);
    const f = host.is_window_rendering_disabled orelse return false;
    return f(host) != 0;
}

/// Invoke a nullary int-returning `cef_browser_t` accessor by name,
/// tolerating both a null browser and a null vtable slot.
pub fn browserInt(b: ?*cef.cef_browser_t, comptime name: []const u8) c_int {
    const br = b orelse return 0;
    const f = @field(br, name) orelse return 0;
    return f(br);
}

/// `browserInt` for the fields that live on the browser HOST, which is
/// where CEF puts the opener identifier.
///
/// The explicit type on `host` is load-bearing: the upstream and distro
/// CEF header sets translate `get_host`'s return differently ([*c] vs
/// ?*), and only the coerced form supports field access in both.
fn browserHostInt(b: ?*cef.cef_browser_t, comptime name: []const u8) c_int {
    const br = b orelse return 0;
    const get_host = br.get_host orelse return 0;
    const host: *cef.cef_browser_host_t = get_host(br) orelse return 0;
    defer release(&host.base);
    const f = @field(host, name) orelse return 0;
    return f(host);
}

/// Room for a staging path: an untrusted helper's private `$TMPDIR` is at most 60 bytes (`UNTRUSTED_TMPDIR_MAX`).
pub const STAGING_PATH_MAX = 128;

/// Where staged output goes: `/tmp`, or for an untrusted helper the private `$TMPDIR` its cleanup supervisor
/// pins inside the root it deletes, so that helper writes nothing outside that root.
pub fn stagingDir() ?[]const u8 {
    if (!untrusted.enabled) return "/tmp";
    const dir = std.mem.span(c.getenv("TMPDIR") orelse return null);
    return if (dir.len > 1 and dir[0] == '/') dir else null;
}

/// Create a private, empty file `<stagingDir>/sketerm-<kind>-XXXXXX` in `buf`
/// for output a client fetches or moves afterwards (a staged download or
/// print). Null when nothing could be created.
pub fn stagingFile(buf: [:0]u8, comptime kind: []const u8) ?[:0]u8 {
    const dir = stagingDir() orelse return null;
    const path = std.fmt.bufPrintSentinel(buf, "{s}/sketerm-" ++ kind ++ "-XXXXXX", .{dir}, 0) catch return null;
    const fd = c.mkstemp(path.ptr);
    if (fd < 0) return null;
    _ = c.close(fd);
    return path;
}

/// Create a private, empty directory `<stagingDir>/sketerm-<kind>-XXXXXX` in `buf` for files a client delivers.
pub fn stagingTree(buf: [:0]u8, comptime kind: []const u8) ?[:0]u8 {
    const dir = stagingDir() orelse return null;
    const path = std.fmt.bufPrintSentinel(buf, "{s}/sketerm-" ++ kind ++ "-XXXXXX", .{dir}, 0) catch return null;
    if (c.mkdtemp(path.ptr) == null) return null;
    return path;
}

test "staging files are private, empty and never shared between two requests" {
    var a: [STAGING_PATH_MAX:0]u8 = undefined;
    var b: [STAGING_PATH_MAX:0]u8 = undefined;
    const pa = stagingFile(&a, "webpdf") orelse return error.NoStaging;
    defer _ = c.unlink(pa.ptr);
    const pb = stagingFile(&b, "webpdf") orelse return error.NoStaging;
    defer _ = c.unlink(pb.ptr);
    try std.testing.expect(std.mem.startsWith(u8, pa, "/tmp/sketerm-webpdf-"));
    try std.testing.expect(!std.mem.eql(u8, pa, pb));
    var st: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.stat(pa.ptr, &st));
    try std.testing.expectEqual(@as(c_uint, 0o600), @as(c_uint, @intCast(st.st_mode)) & 0o777);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, st.st_size));
}

test "an untrusted helper stages only inside its private TMPDIR, and refuses without one" {
    const saved_mode = untrusted.enabled;
    defer untrusted.enabled = saved_mode;
    var saved: @import("../util/env.zig").Saved = .{};
    try saved.take("TMPDIR");
    defer saved.restore();
    var dir_buf = "/tmp/sketerm-stage-XXXXXX".*;
    if (c.mkdtemp(&dir_buf) == null) return error.SkipZigTest;
    const dir: [*:0]const u8 = &dir_buf;
    defer _ = c.rmdir(dir);
    untrusted.enabled = true;
    _ = c.setenv("TMPDIR", dir, 1);
    var buf: [STAGING_PATH_MAX:0]u8 = undefined;
    const p = stagingFile(&buf, "webpdf") orelse return error.NoStaging;
    defer _ = c.unlink(p.ptr);
    try std.testing.expect(std.mem.startsWith(u8, p, std.mem.span(dir)));
    try std.testing.expect(std.mem.startsWith(u8, p[std.mem.span(dir).len..], "/sketerm-webpdf-"));
    _ = @import("../util/env.zig").unset("TMPDIR");
    try std.testing.expect(stagingFile(&buf, "webpdf") == null);
    _ = c.setenv("TMPDIR", "relative", 1);
    try std.testing.expect(stagingFile(&buf, "webpdf") == null);
}

pub fn release(base: *cef.cef_base_ref_counted_t) void {
    if (base.release) |r| _ = r(base);
}

/// Release the reference libcef hands over with every ref-counted
/// argument of a callback (see "Reference ownership" in docs/internals/web.md).
/// Null-tolerant, so an optional `[*c]` parameter goes in as is.
pub fn releaseArg(arg: anytype) void {
    if (arg == null) return;
    release(&arg.*.base);
}

pub fn setStr(utf8: []const u8, out: *cef.cef_string_t) void {
    _ = cef.cef_string_utf8_to_utf16(utf8.ptr, utf8.len, out);
}

/// Sanitize a container name into ONE safe path component so a
/// persistent context's cache dir follows the name. Anything outside
/// `[A-Za-z0-9._-]` becomes `_`; an empty result falls back to the id,
/// so the dir is always non-empty and never escapes its parent.
fn sanitizeContextName(name: []const u8, id: u32, buf: *[256]u8) []const u8 {
    var n: usize = 0;
    for (name) |ch| {
        if (n >= buf.len - 24) break;
        const ok = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-';
        buf[n] = if (ok) ch else '_';
        n += 1;
    }
    if (n == 0) return std.fmt.bufPrint(buf, "ctx-{d}", .{id}) catch "ctx";
    // Disambiguate names colliding after sanitization by appending the id.
    const tail = std.fmt.bufPrint(buf[n..], "-{d}", .{id}) catch return buf[0..n];
    return buf[0 .. n + tail.len];
}

/// Why the engine is not on the route `proxy_url`, or null when it is.
///
/// The route is on the engine's command line, and that is no proof: a
/// managed policy outranks the command line, and Chromium drops a switch
/// it cannot use without a word. So what counts is what the engine answers
/// for the settings in force, on both of their holders: `browser`, which
/// the engine's own requests follow, and `profile`, the default profile's.
/// Every other profile is made from the same command line and policies.
fn routeMismatch(browser: ?*cef.cef_preference_manager_t, profile: ?*cef.cef_preference_manager_t, proxy_url: []const u8) ?[]const u8 {
    if (!proxyPrefIs(browser, proxy_url) or !proxyPrefIs(profile, proxy_url))
        return "the engine's proxy setting is not the route's";
    const policy = readPref(profile, "webrtc.ip_handling_policy") orelse return webrtc_mismatch;
    defer release(&policy.base);
    const get = policy.get_string orelse return webrtc_mismatch;
    var buf: [64]u8 = undefined;
    const got = userfreeInto(get(policy), &buf);
    if (std.mem.eql(u8, got, cefargs.route_webrtc_policy)) return null;
    std.debug.print("sketerm-web: the engine's WebRTC policy is \"{s}\", not \"{s}\"\n", .{ got, cefargs.route_webrtc_policy });
    return webrtc_mismatch;
}

const webrtc_mismatch = "the engine's WebRTC policy does not keep UDP inside the route";

/// Whether the proxy setting in force is exactly the fixed proxy
/// `proxy_url` for every host, loopback included. What it is instead goes
/// to the helper's log.
fn proxyPrefIs(pm: ?*cef.cef_preference_manager_t, proxy_url: []const u8) bool {
    const val = readPref(pm, "proxy") orelse return false;
    defer release(&val.base);
    const get_dict = val.get_dictionary orelse return false;
    const dict: *cef.cef_dictionary_value_t = @as(?*cef.cef_dictionary_value_t, get_dict(val)) orelse return false;
    defer release(&dict.base);
    const get = dict.get_string orelse return false;
    const size = dict.get_size orelse return false;
    const want = [_][2][]const u8{
        .{ "mode", "fixed_servers" },
        .{ "server", proxy_url },
        .{ "bypass_list", cefargs.route_bypass_list },
    };
    var same = size(dict) == want.len;
    for (want) |field| {
        var key = std.mem.zeroes(cef.cef_string_t);
        defer cef.cef_string_utf16_clear(&key);
        setStr(field[0], &key);
        var buf: [webroute.MAX_PROXY_URL + 1]u8 = undefined;
        const got = userfreeInto(get(dict, &key), &buf);
        if (std.mem.eql(u8, got, field[1])) continue;
        std.debug.print("sketerm-web: the engine's proxy {s} is \"{s}\", not \"{s}\"\n", .{ field[0], got, field[1] });
        same = false;
    }
    return same;
}

/// The value in force for a setting, whichever source set it. The caller
/// releases it.
fn readPref(pm: ?*cef.cef_preference_manager_t, name: []const u8) ?*cef.cef_value_t {
    const base = pm orelse return null;
    const get = base.get_preference orelse return null;
    var key = std.mem.zeroes(cef.cef_string_t);
    defer cef.cef_string_utf16_clear(&key);
    setStr(name, &key);
    return get(base, &key);
}

/// Borrowed UTF-8 view of a CEF string; `free` releases it.
pub const Utf8 = struct {
    s: cef.cef_string_utf8_t,

    pub fn init(str: [*c]const cef.cef_string_t) Utf8 {
        var out = std.mem.zeroes(cef.cef_string_utf8_t);
        if (str != null and str.*.str != null) {
            _ = cef.cef_string_utf16_to_utf8(str.*.str, str.*.length, &out);
        }
        return .{ .s = out };
    }

    pub fn slice(self: *const Utf8) []const u8 {
        if (self.s.str == null) return "";
        return self.s.str[0..self.s.length];
    }

    pub fn free(self: *Utf8) void {
        cef.cef_string_utf8_clear(&self.s);
    }
};

/// The view's browser host, WITH a reference held: every caller must
/// release it (CEF's capi returns referenced pointers).
pub fn browserHost(v: *View) ?*cef.cef_browser_host_t {
    const b = v.browser orelse return null;
    const gh = b.get_host orelse return null;
    const host: ?*cef.cef_browser_host_t = gh(b);
    return host;
}

/// Run `f` against the view's browser host, releasing the reference.
pub fn withHost(v: *View, f: *const fn (*cef.cef_browser_host_t) void) void {
    const host = browserHost(v) orelse return;
    defer release(&host.base);
    f(host);
}

/// `withHost` for the arg-taking senders below (Zig has no closures).
pub fn withHostArgs(v: *View, comptime f: anytype, args: anytype) void {
    const host = browserHost(v) orelse return;
    defer release(&host.base);
    @call(.auto, f, .{host} ++ args);
}

fn exitFullscreen(host: *cef.cef_browser_host_t) void {
    // "Will not be resized": told otherwise, the page stays on full screen
    // until a resize comes, and none does when the window has the screen.
    if (host.exit_fullscreen) |f| f(host, 0);
}

pub fn sendMove(host: *cef.cef_browser_host_t, ev: *const cef.cef_mouse_event_t, leave: c_int) void {
    if (host.send_mouse_move_event) |f| f(host, ev, leave);
}

pub fn sendClick(
    host: *cef.cef_browser_host_t,
    ev: *const cef.cef_mouse_event_t,
    button: cef.cef_mouse_button_type_t,
    up: c_int,
    clicks: c_int,
) void {
    if (host.send_mouse_click_event) |f| f(host, ev, button, up, clicks);
}

fn sendWheel(host: *cef.cef_browser_host_t, ev: *const cef.cef_mouse_event_t, dx: c_int, dy: c_int) void {
    if (host.send_mouse_wheel_event) |f| f(host, ev, dx, dy);
}

fn sendKey(host: *cef.cef_browser_host_t, ev: *const cef.cef_key_event_t) void {
    if (host.send_key_event) |f| f(host, ev);
}

/// For `cefhost/focus.zig` alone: it knows who may focus a view.
pub fn setFocus(host: *cef.cef_browser_host_t, on: c_int) void {
    if (host.set_focus) |f| f(host, on);
}

fn imeCompose(
    host: *cef.cef_browser_host_t,
    text: *const cef.cef_string_t,
    sel: *const cef.cef_range_t,
) void {
    if (host.ime_set_composition) |f| f(host, text, 0, null, null, sel);
}

fn imeCommit(host: *cef.cef_browser_host_t, text: *const cef.cef_string_t, cursor: c_int) void {
    if (host.ime_commit_text) |f| f(host, text, null, cursor);
}

fn imeCancel(host: *cef.cef_browser_host_t) void {
    if (host.ime_cancel_composition) |f| f(host);
}

/// Insert `text` at the caret as CHAR events: the paste path. A page
/// sees `beforeinput`/`input` per character with no key going down or
/// up, so this is NOT typing (that is `Host.typeKeys`); it stays because
/// CEF's C API can neither write the engine's clipboard for a real paste
/// nor commit text outside a live IME composition (`Host.paste`).
pub fn typeText(v: *View, text: []const u8) void {
    var ev = std.mem.zeroes(cef.cef_key_event_t);
    ev.size = @sizeOf(cef.cef_key_event_t);
    var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (it.nextCodepoint()) |cp| Host.charEvent(v, ev, cp);
}

/// Append `s` as a JSON string literal, quotes included.
/// Extract the value after the first `:` in a `{"result":X}` /
/// `{"error":X}` object, dropping the trailing `}`. Used to forward a
/// host dispatch result's inner value to the frame; the input is always
/// helper-produced JSON, never page-authored.
pub fn innerJson(obj: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, obj, ':') orelse return "null";
    var inner = obj[colon + 1 ..];
    if (inner.len > 0 and inner[inner.len - 1] == '}') inner = inner[0 .. inner.len - 1];
    if (inner.len == 0) return "null";
    return inner;
}

pub fn jsonStr(w: *std.Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

/// The command generation of a `sketerm.blocked` process message, or null
/// when it is another one.
fn blockedGeneration(message: [*c]cef.cef_process_message_t) ?u32 {
    const msg: *cef.cef_process_message_t = message orelse return null;
    if (!messageNamed(msg, sem_blocked_msg)) return null;
    const gal = msg.get_argument_list orelse return null;
    const args: *cef.cef_list_value_t = gal(msg) orelse return null;
    defer release(&args.base);
    const gi = args.get_int orelse return null;
    return @bitCast(gi(args, 0));
}

/// The single JSON string argument of a `sketerm.sem` process message,
/// or null when the message is not ours. Everything a page's script says
/// comes in here, so here its halves of surrogate pairs are mended. Caller
/// frees with `free`.
fn semPayload(message: [*c]cef.cef_process_message_t) ?Utf8 {
    const msg: *cef.cef_process_message_t = message orelse return null;
    if (!messageNamed(msg, sem_msg)) return null;

    const gal = msg.get_argument_list orelse return null;
    const args: *cef.cef_list_value_t = gal(msg) orelse return null;
    defer release(&args.base);
    const gs = args.get_string orelse return null;
    const sraw = gs(args, 0);
    if (sraw == null) return null;
    const out = Utf8.init(sraw);
    if (out.s.str != null) jsonhalves.mend(out.s.str[0..out.s.length]);
    cef.cef_string_userfree_utf16_free(sraw);
    return out;
}

pub const ext_scheme = host_webext.ext_scheme;
const ExtResource = host_webext.ExtResource;
const extSchemeCreate = host_webext.extSchemeCreate;
const extResourceOwned = host_webext.extResourceOwned;

// ---------------------------------------------------------------------
// Net-error fault injection (rig only)
// ---------------------------------------------------------------------

/// `SKETERM_WEB_FAULT_NET_CHANGED=<n>`: fail the next `n` main-frame
/// http(s) requests with `ERR_NETWORK_CHANGED` before they touch the
/// network. smoke-web proves the one-shot retry with it, because a real
/// interface change needs root and a change the test does not control
/// could land anywhere. Read on CEF's IO thread; parsed once at install.
var g_fault_net_changed: std.atomic.Value(u32) = .init(0);

fn readFaultEnv() void {
    const v = c.getenv("SKETERM_WEB_FAULT_NET_CHANGED") orelse return;
    const n = std.fmt.parseInt(u32, std.mem.span(v), 10) catch return;
    g_fault_net_changed.store(n, .release);
}

/// IO THREAD. Hand the engine our own handler for a request only while
/// a fault is armed; NULL is the default network loader.
fn onGetResourceHandler(
    self: [*c]cef.cef_resource_request_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    request: [*c]cef.cef_request_t,
) callconv(.c) [*c]cef.cef_resource_handler_t {
    defer releaseArg(browser);
    defer releaseArg(frame);
    defer releaseArg(request);
    if (untrusted.enabled) {
        const req: *cef.cef_request_t = request orelse return null;
        const b: *cef.cef_browser_t = browser orelse return null;
        const id = (b.get_identifier orelse return null)(b);
        const load = host_icpt.untrustedLoad(id) orelse return null;
        return cef.sk_web_untrusted_resource(req, self, @intFromBool(load.allow_private), load.queue_cap, load.wait_ms, host_icpt.untrustedDenied, id);
    }
    if (g_fault_net_changed.load(.acquire) == 0) return null;
    const req: *cef.cef_request_t = request orelse return null;
    const grt = req.get_resource_type orelse return null;
    if (grt(req) != cef.RT_MAIN_FRAME) return null;
    const gu = req.get_url orelse return null;
    var url_buf: [2048]u8 = undefined;
    const url = userfreeInto(gu(req), &url_buf);
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return null;
    // Claim one fault; a concurrent request past the count loads normally.
    while (true) {
        const left = g_fault_net_changed.load(.acquire);
        if (left == 0) return null;
        if (g_fault_net_changed.cmpxchgWeak(left, left - 1, .acq_rel, .acquire) == null) break;
    }
    const h = extResourceOwned(&.{}, "text/html", 0) orelse return null;
    if (ExtResource.fromSelf(h)) |r| r.err = cef.ERR_NETWORK_CHANGED;
    return h;
}

/// Register the scheme. Called from the APP, in every process — the
/// browser, the renderer and the network service must all agree that
/// `chrome-extension` is a standard, secure, CORS- and fetch-enabled
/// scheme, or a module import from an extension page is refused before
/// any factory is consulted.
fn onRegisterCustomSchemes(
    _: [*c]cef.cef_app_t,
    registrar: [*c]cef.cef_scheme_registrar_t,
) callconv(.c) void {
    const reg: *cef.cef_scheme_registrar_t = registrar orelse return;
    const add = reg.add_custom_scheme orelse return;
    var name = std.mem.zeroes(cef.cef_string_t);
    setStr(ext_scheme, &name);
    defer cef.cef_string_utf16_clear(&name);
    const ok = add(reg, &name, cef.CEF_SCHEME_OPTION_STANDARD |
        cef.CEF_SCHEME_OPTION_SECURE |
        cef.CEF_SCHEME_OPTION_CORS_ENABLED |
        cef.CEF_SCHEME_OPTION_FETCH_ENABLED);
    if (c.getenv("SKETERM_WEB_SCHEME_DEBUG") != null) {
        std.debug.print("sketerm-web: add_custom_scheme({s}) = {d}\n", .{ ext_scheme, ok });
    }
}

/// Browser process, after `cef_initialize`.
fn registerExtSchemeFactory() void {
    host_webext.scheme_factory = std.mem.zeroes(cef.cef_scheme_handler_factory_t);
    host_webext.scheme_factory.base = staticBase(cef.cef_scheme_handler_factory_t);
    host_webext.scheme_factory.create = extSchemeCreate;
    var name = std.mem.zeroes(cef.cef_string_t);
    setStr(ext_scheme, &name);
    defer cef.cef_string_utf16_clear(&name);
    // A null domain matches every host of a STANDARD scheme, which is
    // what we want: one factory, many extensions, dispatched on the host
    // through the origin table.
    host_webext.ext_scheme_ok = cef.cef_register_scheme_handler_factory(&name, null, &host_webext.scheme_factory) != 0;
    // The doc calls this half the TRAP (it answers 1 even for a scheme
    // Chromium refuses to register), so the debug switch has to print it
    // — it was only printing add_custom_scheme's return, which is the
    // half that is never ambiguous.
    if (c.getenv("SKETERM_WEB_SCHEME_DEBUG") != null) {
        std.debug.print("sketerm-web: register_scheme_handler_factory(" ++ ext_scheme ++ ") = {d}\n", .{@intFromBool(host_webext.ext_scheme_ok)});
    }
    if (!host_webext.ext_scheme_ok) {
        std.debug.print("sketerm-web: " ++ ext_scheme ++ ":// scheme refused; " ++
            "background pages fall back to inline scripts (no ES modules)\n", .{});
    }
}

/// The same factory on ONE request context.
///
/// `cef_register_scheme_handler_factory` registers on the GLOBAL context
/// only, so a container view — which runs on its own
/// `cef_request_context_t` — has no handler for `ext_scheme` and every
/// extension url inside a container fails to load, silently: the factory
/// is never entered, so even the scheme debug env var prints nothing.
/// uBO's redirect rules rewrite trackers to extension urls, so this is
/// reached on ordinary browsing in a container, not just on an
/// extension page.
fn registerExtSchemeOn(rc: *cef.cef_request_context_t) void {
    if (!host_webext.ext_scheme_ok) return;
    const reg = rc.register_scheme_handler_factory orelse return;
    var name = std.mem.zeroes(cef.cef_string_t);
    setStr(ext_scheme, &name);
    defer cef.cef_string_utf16_clear(&name);
    if (reg(rc, &name, null, &host_webext.scheme_factory) == 0) {
        std.debug.print("sketerm-web: " ++ ext_scheme ++ ":// factory refused on a " ++
            "container context; extension urls will not load in it\n", .{});
    }
}

// ---------------------------------------------------------------------
// Static handler set
// ---------------------------------------------------------------------
//
// One shared instance of each handler serves every browser; callbacks
// resolve their view through the browser's CEF id. These structs are
// statics that live as long as the process, which is the ONLY reason
// their no-op add_ref/release is correct: CEF can never own or free
// them, so a refcount would have nothing to protect.

fn baseAddRef(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) void {}
fn baseRelease(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
    return 0;
}
fn baseHasOne(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
    return 1;
}

/// The refcount vtable for a HEAP-owned CEF client struct — the ones
/// CEF really can outlive us with (`CookieJob`, `FilterFetch`,
/// `ExtResource`), as opposed to the process-lifetime statics below.
///
/// `Owner` must carry `refs: std.atomic.Value(u32)` and a
/// `destroyOwned` that releases everything and frees itself; `field` is
/// the CEF struct embedded in it, which must be its FIRST field because
/// CEF is handed `&owner.<field>` and hands the same pointer back as
/// the base. `base.size` is the CEF struct's size, not the owner's:
/// the engine validates the size of the interface it was given.
pub fn HeapRef(comptime Owner: type, comptime field: []const u8) type {
    return struct {
        const Self = @This();
        const Struct = @FieldType(Owner, field);

        comptime {
            std.debug.assert(@offsetOf(Owner, field) == 0);
        }

        pub fn owner(b: [*c]cef.cef_base_ref_counted_t) *Owner {
            const p: *Struct = @ptrCast(@alignCast(b));
            return @fieldParentPtr(field, p);
        }

        pub fn addRef(b: [*c]cef.cef_base_ref_counted_t) callconv(.c) void {
            _ = owner(b).refs.fetchAdd(1, .monotonic);
        }

        pub fn release(b: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
            const o = owner(b);
            if (o.refs.fetchSub(1, .acq_rel) != 1) return 0;
            o.destroyOwned();
            return 1;
        }

        pub fn hasOneRef(b: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
            return if (owner(b).refs.load(.acquire) == 1) 1 else 0;
        }

        pub fn hasAtLeastOneRef(b: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
            return if (owner(b).refs.load(.acquire) >= 1) 1 else 0;
        }

        pub fn base() cef.cef_base_ref_counted_t {
            return .{
                .size = @sizeOf(Struct),
                .add_ref = Self.addRef,
                // Qualified: this file also has a free `release` helper
                // for the references CEF hands US.
                .release = Self.release,
                .has_one_ref = Self.hasOneRef,
                .has_at_least_one_ref = Self.hasAtLeastOneRef,
            };
        }
    };
}

pub fn staticBase(comptime T: type) cef.cef_base_ref_counted_t {
    return .{
        .size = @sizeOf(T),
        .add_ref = baseAddRef,
        .release = baseRelease,
        .has_one_ref = baseHasOne,
        .has_at_least_one_ref = baseHasOne,
    };
}

var app: cef.cef_app_t = undefined;
pub var client: cef.cef_client_t = undefined;
pub var accessibility_handler: cef.cef_accessibility_handler_t = undefined;
var render_handler: cef.cef_render_handler_t = undefined;
var display_handler: cef.cef_display_handler_t = undefined;
var life_span_handler: cef.cef_life_span_handler_t = undefined;
var load_handler: cef.cef_load_handler_t = undefined;
var request_handler: cef.cef_request_handler_t = undefined;
var context_resource_handler: cef.cef_request_context_handler_t = undefined;
pub var resource_request_handler: cef.cef_resource_request_handler_t = undefined;
/// The same for a document fetched ahead of time (`intercept.callbacksFor`).
pub var ahead_request_handler: cef.cef_resource_request_handler_t = undefined;
var find_handler: cef.cef_find_handler_t = undefined;
var keyboard_handler: cef.cef_keyboard_handler_t = undefined;
var context_menu_handler: cef.cef_context_menu_handler_t = undefined;
var permission_handler: cef.cef_permission_handler_t = undefined;
var download_handler: cef.cef_download_handler_t = undefined;
var bp_handler: cef.cef_browser_process_handler_t = undefined;
var rp_handler: cef.cef_render_process_handler_t = undefined;
var v8_handler: cef.cef_v8_handler_t = undefined;
/// The `print_to_pdf` completion callback. A process-lifetime static
/// like every other handler here, and for the same reason its no-op
/// refcount is sound: CEF may hold references to it forever and can
/// never free it. It carries no per-request state — the path in the
/// callback correlates the answer (see `Host.onPrintDone`).
var pdf_callback: cef.cef_pdf_print_callback_t = undefined;

/// The jar-flush completion callback: same static-lifetime reasoning as
/// `pdf_callback`; per-request state lives in `Host.pending_flushes`.
pub var flush_callback: cef.cef_completion_callback_t = undefined;

fn onFlushComplete(_: [*c]cef.cef_completion_callback_t) callconv(.c) void {
    const host = g_host orelse return;
    host.flushCompleted();
}

/// The desktop is dark: `--dark` at the start, `desktop_scheme` after it.
pub var desktop_dark = false;
/// What the engine itself was started with (`--force-dark-mode`), which its
/// pages have, frames of other sites included.
///
/// MEASURED on CEF 158: a windowless page is light whatever the settings
/// portal says, `cef_request_context_t.set_chrome_color_scheme` changes
/// nothing for it, and `--blink-settings=preferredColorScheme` on a
/// renderer's command line holds under ozone wayland and is lost under
/// headless.
pub var started_dark = false;

fn getBrowserProcessHandler(_: [*c]cef.cef_app_t) callconv(.c) [*c]cef.cef_browser_process_handler_t {
    return &bp_handler;
}

fn getRenderHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_render_handler_t {
    return &render_handler;
}
fn getDisplayHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_display_handler_t {
    return &display_handler;
}
fn getLifeSpanHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_life_span_handler_t {
    return &life_span_handler;
}
fn getLoadHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_load_handler_t {
    return &load_handler;
}
/// MEASURED, and the reason a permission prompt does not reach the GUI
/// today: the installed CEF running an ALLOY windowless browser never
/// asks the client for this handler at all -- a geolocation request is
/// denied inside the engine and `on_show_permission_prompt` is never
/// called (smoke-web stage 22g pins that, and FAILS the day it
/// changes). The handler below is complete and correct for the
/// configurations that do consult it; nothing here can make the engine
/// ask.
fn getPermissionHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_permission_handler_t {
    return &permission_handler;
}

fn getDownloadHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_download_handler_t {
    return &download_handler;
}

fn getRequestHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_request_handler_t {
    return &request_handler;
}
fn getFindHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_find_handler_t {
    return &find_handler;
}
fn getContextMenuHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_context_menu_handler_t {
    return &context_menu_handler;
}

fn installHandlers() void {
    render_handler = std.mem.zeroes(cef.cef_render_handler_t);
    render_handler.base = staticBase(cef.cef_render_handler_t);
    render_handler.get_view_rect = onGetViewRect;
    render_handler.get_screen_info = onGetScreenInfo;
    render_handler.get_root_screen_rect = onGetRootScreenRect;
    render_handler.get_screen_point = onGetScreenPoint;
    render_handler.on_paint = onPaint;
    // BOTH are installed, always. Which one Chromium calls is its own
    // decision per frame: with shared textures off it is `on_paint`, and
    // with them on it is `on_accelerated_paint` right up until GPU
    // compositing goes away under it (a GPU process crash, a driver
    // reset), at which point it silently goes back to `on_paint`. The
    // client handles both frame families for the same reason.
    render_handler.on_accelerated_paint = onAcceleratedPaint;
    render_handler.on_scroll_offset_changed = onScrollOffsetChanged;
    render_handler.on_text_selection_changed = onTextSelectionChanged;
    render_handler.get_accessibility_handler = getAccessibilityHandler;
    // Only the stream draws the `<select>` widget; recording it costs a
    // copy of its pixels while one is open.
    render_handler.on_popup_show = host_stream.onPopupShow;
    render_handler.on_popup_size = host_stream.onPopupSize;
    host_stream.installAudio();

    accessibility_handler = std.mem.zeroes(cef.cef_accessibility_handler_t);
    accessibility_handler.base = staticBase(cef.cef_accessibility_handler_t);
    accessibility_handler.on_accessibility_tree_change = onAxTreeChange;
    accessibility_handler.on_accessibility_location_change = onAxLocationChange;

    display_handler = std.mem.zeroes(cef.cef_display_handler_t);
    display_handler.base = staticBase(cef.cef_display_handler_t);
    display_handler.on_address_change = onAddressChange;
    display_handler.on_title_change = onTitleChange;
    display_handler.on_favicon_urlchange = onFaviconChange;
    display_handler.on_console_message = onConsoleMessage;
    display_handler.on_cursor_change = onCursorChange;
    display_handler.on_fullscreen_mode_change = onFullscreenChange;
    display_handler.on_status_message = onStatusMessage;
    display_handler.on_tooltip = onTooltip;

    life_span_handler = std.mem.zeroes(cef.cef_life_span_handler_t);
    life_span_handler.base = staticBase(cef.cef_life_span_handler_t);
    life_span_handler.on_before_popup = onBeforePopup;
    life_span_handler.on_before_popup_aborted = onBeforePopupAborted;
    life_span_handler.on_after_created = onAfterCreated;
    life_span_handler.on_before_close = onBeforeClose;

    load_handler = std.mem.zeroes(cef.cef_load_handler_t);
    load_handler.base = staticBase(cef.cef_load_handler_t);
    load_handler.on_loading_state_change = onLoadingStateChange;
    load_handler.on_load_start = onLoadStart;
    load_handler.on_load_end = onLoadEnd;
    load_handler.on_load_error = onLoadError;

    request_handler = std.mem.zeroes(cef.cef_request_handler_t);
    request_handler.base = staticBase(cef.cef_request_handler_t);
    request_handler.on_before_browse = onBeforeBrowse;
    request_handler.on_render_process_terminated = onRenderProcessTerminated;
    // The FedCM controller's popup request; see `cefhost/fedcm.zig`.
    request_handler.on_open_urlfrom_tab = onOpenUrlFromTab;
    // Interception: the request handler hands out ONE shared resource
    // request handler, whose IO-thread callbacks run the filter engine
    // inline (see the Intercept registry above).
    request_handler.get_resource_request_handler = onGetResourceRequestHandler;
    // Named contexts also expose browserless/service-worker requests. The
    // shared IO-thread handler leaves ordinary helpers unchanged and closes
    // that lane while an application-owned navigation guard is installed.
    context_resource_handler = std.mem.zeroes(cef.cef_request_context_handler_t);
    context_resource_handler.base = staticBase(cef.cef_request_context_handler_t);
    context_resource_handler.get_resource_request_handler = onContextResourceRequestHandler;
    context_resource_handler.on_request_context_initialized = onRequestContextInitialized;

    resource_request_handler = std.mem.zeroes(cef.cef_resource_request_handler_t);
    resource_request_handler.base = staticBase(cef.cef_resource_request_handler_t);
    // Cookie sync: the filter is handed out only while a client
    // subscribed (see onGetCookieAccessFilter).
    resource_request_handler.get_cookie_access_filter = onGetCookieAccessFilter;
    resource_request_handler.on_before_resource_load = onBeforeResourceLoad;
    // Rig-only net-error injection; answers NULL unless a fault is armed.
    resource_request_handler.get_resource_handler = onGetResourceHandler;
    readFaultEnv();
    resource_request_handler.on_resource_response = onResourceResponse;
    // Redirect hops end in the request log with the redirect's status.
    resource_request_handler.on_resource_redirect = onResourceRedirect;
    // Response-body capture: a filter only for exchanges a view's
    // capture matched, NULL (no filter at all) for everything else.
    resource_request_handler.get_resource_response_filter = host_cap.onGetResourceResponseFilter;
    resource_request_handler.on_resource_load_complete = onResourceLoadComplete;
    ahead_request_handler = host_icpt.aheadCallbacks(resource_request_handler);
    request_handler.on_certificate_error = onCertificateError;

    permission_handler = std.mem.zeroes(cef.cef_permission_handler_t);
    permission_handler.base = staticBase(cef.cef_permission_handler_t);
    permission_handler.on_show_permission_prompt = onShowPermissionPrompt;
    permission_handler.on_request_media_access_permission = onRequestMediaAccess;
    permission_handler.on_dismiss_permission_prompt = onDismissPermissionPrompt;

    download_handler = std.mem.zeroes(cef.cef_download_handler_t);
    download_handler.base = staticBase(cef.cef_download_handler_t);
    download_handler.can_download = onCanDownload;
    download_handler.on_before_download = onBeforeDownload;
    download_handler.on_download_updated = onDownloadUpdated;

    pdf_callback = std.mem.zeroes(cef.cef_pdf_print_callback_t);
    pdf_callback.base = staticBase(cef.cef_pdf_print_callback_t);
    pdf_callback.on_pdf_print_finished = onPdfPrintFinished;

    host_cookies.cookie_access_filter = std.mem.zeroes(cef.cef_cookie_access_filter_t);
    host_cookies.cookie_access_filter.base = staticBase(cef.cef_cookie_access_filter_t);
    host_cookies.cookie_access_filter.can_send_cookie = onCanSendCookie;
    host_cookies.cookie_access_filter.can_save_cookie = onCanSaveCookie;

    flush_callback = std.mem.zeroes(cef.cef_completion_callback_t);
    flush_callback.base = staticBase(cef.cef_completion_callback_t);
    flush_callback.on_complete = onFlushComplete;

    find_handler = std.mem.zeroes(cef.cef_find_handler_t);
    find_handler.base = staticBase(cef.cef_find_handler_t);
    find_handler.on_find_result = onFindResult;

    context_menu_handler = std.mem.zeroes(cef.cef_context_menu_handler_t);
    context_menu_handler.base = staticBase(cef.cef_context_menu_handler_t);
    context_menu_handler.run_context_menu = onRunContextMenu;

    keyboard_handler = std.mem.zeroes(cef.cef_keyboard_handler_t);
    keyboard_handler.base = staticBase(cef.cef_keyboard_handler_t);
    keyboard_handler.on_key_event = onKeyEvent;

    client = std.mem.zeroes(cef.cef_client_t);
    client.base = staticBase(cef.cef_client_t);
    client.get_render_handler = getRenderHandler;
    client.get_display_handler = getDisplayHandler;
    client.get_life_span_handler = getLifeSpanHandler;
    client.get_load_handler = getLoadHandler;
    client.get_request_handler = getRequestHandler;
    client.get_find_handler = getFindHandler;
    client.get_context_menu_handler = getContextMenuHandler;
    client.get_keyboard_handler = getKeyboardHandler;
    client.get_permission_handler = getPermissionHandler;
    client.get_download_handler = getDownloadHandler;
    // Asked per audio stream; it captures only for a view whose stream
    // asked for audio and leaves every other page playing normally.
    client.get_audio_handler = host_stream.getAudioHandler;
    client.on_process_message_received = onProcessMessage;
    host_focus.install(&client);
}

/// Browser-process end of the semantic bridge.
fn onProcessMessage(
    _: [*c]cef.cef_client_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    _: cef.cef_process_id_t,
    message: [*c]cef.cef_process_message_t,
) callconv(.c) c_int {
    defer releaseArg(browser);
    defer releaseArg(frame);
    defer releaseArg(message);
    const host = g_host orelse return 0;
    const v = viewOf(browser) orelse return 0;
    const main = isMainFrame(frame);
    if (blockedGeneration(message)) |generation| {
        // A frame inside the page is not what a semantic request is about.
        if (main) host_sem.onScriptsBlocked(host, v, generation);
        return 1;
    }
    var payload = semPayload(message) orelse return 0;
    defer payload.free();
    // A SUBFRAME may speak the `ext-*` sub-protocol — that is how a
    // content script in an ad iframe calls `browser.*` at all — but not
    // the semantic one: only the main frame's walk maps onto a view's
    // shadow tree, and an unsolicited subframe walk would corrupt it.
    if (!main and !host.payloadIsExt(payload.slice())) return 0;
    v.cur_frame_id = if (main) 0 else blk: {
        const f = frame orelse break :blk 0;
        const gi = f.*.get_identifier orelse break :blk 0;
        var ibuf: [128]u8 = undefined;
        const ident = userfreeInto(gi(f), &ibuf);
        if (ident.len == 0) break :blk 0;
        break :blk v.frameIdFor(host.gpa, ident);
    };
    defer v.cur_frame_id = 0;
    host.onScriptMessage(v, payload.slice());
    return 1;
}

/// Resolve the view a callback's browser belongs to. During
/// create_browser_sync the browser is not registered yet, so the
/// in-flight view answers instead — and likewise for the inspector
/// browser CEF builds asynchronously, whose `get_view_rect` is asked
/// before `on_after_created` ever runs.
/// Presenter seat input -> the same engine input the wire carries. The
/// presenter calls these between poll iterations, outside any client
/// dispatch, so `find` applies no ownership check and the view resolves
/// whichever connection created it.
pub fn presenterPointer(ctx: ?*anyopaque, view: u32, kind: presenter.PointerKind, x: i32, y: i32, button: u8, clicks: u8, mods: u32) void {
    const host: *Host = @ptrCast(@alignCast(ctx orelse return));
    // A press from the viewer's seat is also focus: the assistant's
    // client never sends `input_focus` for a page it did not click.
    if (kind == .down) host.focus(.{ .view = view, .focused = 1 });
    host.pointer(.{
        .view = view,
        .kind = @intFromEnum(@as(proto.PointerKind, switch (kind) {
            .move => .move,
            .down => .down,
            .up => .up,
            .leave => .leave,
        })),
        .x = x,
        .y = y,
        .button = button,
        .clicks = clicks,
        .mods = mods,
    });
}

pub fn presenterScroll(ctx: ?*anyopaque, view: u32, x: i32, y: i32, dx: i32, dy: i32, mods: u32) void {
    const host: *Host = @ptrCast(@alignCast(ctx orelse return));
    host.scroll(.{ .view = view, .x = x, .y = y, .dx = dx, .dy = dy, .mods = mods });
}

pub fn presenterKey(ctx: ?*anyopaque, view: u32, keysym: u32, keycode: u32, mods: u32, pressed: bool) void {
    const host: *Host = @ptrCast(@alignCast(ctx orelse return));
    host.key(.{
        .view = view,
        .kind = @intFromEnum(@as(proto.KeyKind, if (pressed) .down else .up)),
        .keyval = keysym,
        .keycode = keycode,
        .mods = mods,
        .text = "",
    });
}

pub fn viewOf(browser: [*c]cef.cef_browser_t) ?*View {
    const host = g_host orelse return null;
    if (browser != null) {
        if (browser.*.get_identifier) |gi| {
            if (host.findCef(gi(browser))) |v| return v;
        }
    }
    return host.pending orelse host.adopting;
}

/// The view rect the engine renders, in the space `scale_lever` picks.
fn onGetViewRect(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    rect: [*c]cef.cef_rect_t,
) callconv(.c) void {
    defer releaseArg(browser);
    const v = viewOf(browser) orelse {
        rect.* = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
        return;
    };
    rect.* = cefRect(engineGeometry(v).view);
}

fn engineGeometry(v: *const View) screengeom.Engine {
    return screengeom.engine(scale_lever, v.w, v.h, v.scale_x1000, v.screen);
}

fn cefRect(r: screengeom.Rect) cef.cef_rect_t {
    return .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
}

/// The toplevel's rect (`outerWidth`/`outerHeight`, `screenX`/`screenY`);
/// 0 without a client report, so the engine falls back to the view rect.
fn onGetRootScreenRect(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    rect: [*c]cef.cef_rect_t,
) callconv(.c) c_int {
    defer releaseArg(browser);
    const v = viewOf(browser) orelse return 0;
    const root = engineGeometry(v).root orelse return 0;
    rect.* = cefRect(root);
    return 1;
}

/// A view point on the screen (`screengeom.screenPoint`): what a mouse
/// event's `screenX`/`screenY` are. 0 without a client report, so CEF
/// keeps the view point as before.
fn onGetScreenPoint(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    view_x: c_int,
    view_y: c_int,
    screen_x: [*c]c_int,
    screen_y: [*c]c_int,
) callconv(.c) c_int {
    defer releaseArg(browser);
    const v = viewOf(browser) orelse return 0;
    const p = screengeom.screenPoint(scale_lever, v.scale_x1000, engineGeometry(v), view_x, view_y) orelse return 0;
    screen_x.* = p.x;
    screen_y.* = p.y;
    return 1;
}

/// The DPR the PAGE lays out at (and picks 2x images / hints text for).
/// `rect`/`available_rect` are in the same space as the view rect.
///
/// Under the zoom lever the factor is deliberately 1: reporting the real
/// scale as well as zooming would double-apply it on any build that ever
/// started honouring it there.
fn onGetScreenInfo(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    info: [*c]cef.cef_screen_info_t,
) callconv(.c) c_int {
    defer releaseArg(browser);
    const v = viewOf(browser) orelse return 0;
    info.* = std.mem.zeroes(cef.cef_screen_info_t);
    info.*.size = @sizeOf(cef.cef_screen_info_t);
    info.*.device_scale_factor = switch (scale_lever) {
        .screen_info => @as(f32, @floatFromInt(v.scale_x1000)) / 1000.0,
        .zoom => 1.0,
    };
    // 24, as Chromium reports for every Linux display (`screen.colorDepth`
    // of a real Chrome here measured 24); 32 was a value no real Linux
    // browser shows a page.
    info.*.depth = 24;
    info.*.depth_per_component = 8;
    const g = engineGeometry(v);
    info.*.rect = cefRect(g.screen);
    info.*.available_rect = cefRect(g.avail);
    return 1;
}

/// Put the view's zoom into the browser: the device scale (under the
/// zoom lever, see `ScaleLever`) plus the client's user zoom (`set_zoom`, log-scale level x100). The two ADD,
/// because Chromium zoom levels are logarithmic (factor = 1.2^level).
///
/// Chromium resets zoom per navigation, so this runs on every load start
/// as well as at creation, on a scale change and on `set_zoom`.
fn applyZoom(v: *View) void {
    const base: f64 = switch (scale_lever) {
        .screen_info => 0.0,
        .zoom => zoomLevelFor(v.scale_x1000),
    };
    const user: f64 = @as(f64, @floatFromInt(v.user_zoom_x100)) / 100.0;
    const host = browserHost(v) orelse return;
    defer release(&host.base);
    if (host.set_zoom_level) |sz| sz(host, base + user);
}

/// Convert LOGICAL wire coordinates into the engine's view-rect space.
pub fn viewPoint(v: *const View, x: i32, y: i32) struct { x: c_int, y: c_int } {
    if (scale_lever == .screen_info) return .{ .x = x, .y = y };
    const s: i64 = @intCast(v.scale_x1000);
    return .{
        .x = @intCast(@divTrunc(@as(i64, x) * s, 1000)),
        .y = @intCast(@divTrunc(@as(i64, y) * s, 1000)),
    };
}

/// View-rect coordinates in the frame buffer's PHYSICAL pixels.
pub fn physicalPoint(v: *const View, x: c_int, y: c_int) struct { x: c_int, y: c_int } {
    if (scale_lever == .zoom) return .{ .x = x, .y = y };
    const s: i64 = @intCast(v.scale_x1000);
    return .{
        .x = @intCast(@divTrunc(@as(i64, x) * s, 1000)),
        .y = @intCast(@divTrunc(@as(i64, y) * s, 1000)),
    };
}

/// The inverse of `viewPoint`: view-rect coordinates (what the engine's
/// hit tests report) back into LOGICAL wire coordinates.
fn logicalPoint(v: *const View, x: c_int, y: c_int) struct { x: i32, y: i32 } {
    if (scale_lever == .screen_info) return .{ .x = x, .y = y };
    const s: i64 = @intCast(@max(@as(i64, v.scale_x1000), 1));
    return .{
        .x = @intCast(@divTrunc(@as(i64, x) * 1000, s)),
        .y = @intCast(@divTrunc(@as(i64, y) * 1000, s)),
    };
}

const getAccessibilityHandler = host_a11y.getAccessibilityHandler;
pub const applyA11yState = host_a11y.applyA11yState;
const onAxTreeChange = host_a11y.onAxTreeChange;
const onAxLocationChange = host_a11y.onAxLocationChange;

fn onFindResult(
    _: [*c]cef.cef_find_handler_t,
    browser: [*c]cef.cef_browser_t,
    _: c_int,
    count: c_int,
    rect: [*c]const cef.cef_rect_t,
    active_match_ordinal: c_int,
    final_update: c_int,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    const at: cef.cef_rect_t = if (rect) |r| r.* else std.mem.zeroes(cef.cef_rect_t);
    host_find.onResult(host, v, count, active_match_ordinal, at, final_update != 0);
}

/// The context menu is the CLIENT's: report the hit test (position,
/// link, editability) as `ev_context_menu`, cancel the engine's own
/// display outright, and return "handled". The default model must
/// reach here UNCLEARED: an empty model after on_before_context_menu
/// means "show no menu" and Chromium then never calls
/// run_context_menu at all, so ev_context_menu was never sent.
fn onRunContextMenu(
    _: [*c]cef.cef_context_menu_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    params: [*c]cef.cef_context_menu_params_t,
    model: [*c]cef.cef_menu_model_t,
    callback: [*c]cef.cef_run_context_menu_callback_t,
) callconv(.c) c_int {
    defer releaseArg(browser);
    defer releaseArg(frame);
    defer releaseArg(params);
    defer releaseArg(model);
    defer releaseArg(callback);
    if (callback) |cb| {
        if (cb.*.cancel) |cancel| cancel(cb);
    }
    const host = g_host orelse return 1;
    const v = viewOf(browser) orelse return 1;
    const p: *cef.cef_context_menu_params_t = params orelse return 1;

    var x: c_int = 0;
    var y: c_int = 0;
    if (p.get_xcoord) |gx| x = gx(p);
    if (p.get_ycoord) |gy| y = gy(p);
    const pt = logicalPoint(v, x, y);

    var flags: u8 = 0;
    var link = Utf8{ .s = std.mem.zeroes(cef.cef_string_utf8_t) };
    defer link.free();
    if (p.get_link_url) |gl| {
        const raw = gl(p);
        if (raw != null) {
            link = Utf8.init(raw);
            cef.cef_string_userfree_utf16_free(raw);
            if (link.slice().len != 0) flags |= proto.ctx_flag_link;
        }
    }
    if (p.is_editable) |ie| {
        if (ie(p) != 0) flags |= proto.ctx_flag_editable;
    }
    var src = Utf8{ .s = std.mem.zeroes(cef.cef_string_utf8_t) };
    defer src.free();
    if (p.has_image_contents) |hi| {
        if (hi(p) != 0) {
            if (p.get_source_url) |gs| {
                const raw = gs(p);
                if (raw != null) {
                    src = Utf8.init(raw);
                    cef.cef_string_userfree_utf16_free(raw);
                    if (src.slice().len != 0) flags |= proto.ctx_flag_image;
                }
            }
        }
    }
    var sel = Utf8{ .s = std.mem.zeroes(cef.cef_string_utf8_t) };
    defer sel.free();
    if (p.get_selection_text) |gt| {
        const raw = gt(p);
        if (raw != null) {
            sel = Utf8.init(raw);
            cef.cef_string_userfree_utf16_free(raw);
            if (sel.slice().len != 0) flags |= proto.ctx_flag_selection;
        }
    }
    // A selection is a menu-row payload, not a document transfer: cap
    // it (on a UTF-8 boundary) so a select-all on a huge page cannot
    // bloat the event frame.
    var sel_text = sel.slice();
    if (sel_text.len > 256) {
        var end: usize = 256;
        while (end > 0 and (sel_text[end] & 0xC0) == 0x80) end -= 1;
        sel_text = sel_text[0..end];
    }
    host.post(proto.EvContextMenu{
        .view = v.id,
        .x = pt.x,
        .y = pt.y,
        .flags = flags,
        .link_url = link.slice(),
        .src_url = src.slice(),
        .selection_text = sel_text,
    });
    return 1;
}

/// Chromium's own scroll offset, forwarded so a session restore can put
/// the page back where it was.
///
/// THROTTLED: this fires per scroll step, which on a smooth wheel is
/// every frame, and a client only ever needs the latest. The value is
/// stashed on the view and posted at most every `SCROLL_POST_MS`; the
/// final resting position is not lost, because a scroll that stops
/// leaves the stashed value differing from the posted one and the next
/// tick sends it.
const SCROLL_POST_MS: i64 = 150;

/// The engine's selection push. This is the ONLY way to learn the
/// page's selected text through CEF's C API — there is no getter, and
/// no clipboard call to read it back out of — so the copy verbs are
/// answered from what this last stored. Injecting JS to read the
/// selection would be the alternative and it fails on cross-origin
/// frames and on password-ish inputs; this does not.
fn onTextSelectionChanged(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    selected_text: [*c]const cef.cef_string_t,
    _: [*c]const cef.cef_range_t,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    var s = Utf8.init(selected_text);
    defer s.free();
    const text = s.slice();
    // Keep the old selection on an allocation failure rather than
    // silently reporting an empty one to the next copy.
    const dup = host.gpa.dupe(u8, text) catch return;
    if (v.sel_text.len != 0) host.gpa.free(v.sel_text);
    v.sel_text = dup;
}

fn onScrollOffsetChanged(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    x: f64,
    y: f64,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    v.scroll_x = @intFromFloat(@max(-2_000_000.0, @min(2_000_000.0, x)));
    v.scroll_y = @intFromFloat(@max(-2_000_000.0, @min(2_000_000.0, y)));
    const now = nowMs();
    if (now - v.scroll_posted_ms < SCROLL_POST_MS) return;
    v.scroll_posted_ms = now;
    v.scroll_sent_x = v.scroll_x;
    v.scroll_sent_y = v.scroll_y;
    host.post(proto.EvScroll{ .view = v.id, .x = v.scroll_x, .y = v.scroll_y });
}

fn onPaint(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    ptype: cef.cef_paint_element_type_t,
    count: usize,
    rects: [*c]const cef.cef_rect_t,
    buffer: ?*const anyopaque,
    width: c_int,
    height: c_int,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    if (ptype == cef.PET_POPUP) {
        const pv = viewOf(browser) orelse return;
        host_stream.popupPaint(host, pv, buffer, width, height);
        return;
    }
    if (ptype != cef.PET_VIEW) return;
    const v = viewOf(browser) orelse return;
    if (v.map.len == 0) return;
    v.paints +%= 1;
    // A paint for the pre-resize geometry: the resize triggers its own
    // full repaint, so dropping this one loses nothing. The comparison
    // is against the PHYSICAL size — OnPaint's width/height and its
    // dirty rects are device pixels under either `ScaleLever`. A
    // logical-sized paint here is what kept a software view at
    // scale != 1 black.
    if (width != @as(c_int, v.pw) or height != @as(c_int, v.ph)) return;
    const src: [*]const u8 = @ptrCast(buffer orelse return);
    const stride: usize = v.stride();

    var list: [max_rects]proto.Rect = undefined;
    var n: usize = 0;
    // A buffer nobody has painted into yet is all zeroes: copy the
    // whole frame regardless of what the engine says changed.
    const collapse = v.buf_unpainted or count == 0 or count > max_rects;
    const src_rects = if (rects == null) &[_]cef.cef_rect_t{} else rects[0..count];
    if (collapse) {
        copyRect(v, src, stride, 0, 0, v.pw, v.ph);
        list[0] = .{ .x = 0, .y = 0, .w = v.pw, .h = v.ph };
        n = 1;
    } else {
        for (src_rects) |r| {
            const x: u16 = @intCast(std.math.clamp(r.x, 0, @as(c_int, v.pw)));
            const y: u16 = @intCast(std.math.clamp(r.y, 0, @as(c_int, v.ph)));
            const w: u16 = @intCast(std.math.clamp(r.width, 0, @as(c_int, v.pw) - @as(c_int, x)));
            const h: u16 = @intCast(std.math.clamp(r.height, 0, @as(c_int, v.ph) - @as(c_int, y)));
            if (w == 0 or h == 0) continue;
            copyRect(v, src, stride, x, y, w, h);
            list[n] = .{ .x = x, .y = y, .w = w, .h = h };
            n += 1;
        }
    }
    if (n == 0) return;
    v.buf_unpainted = false;
    latStamp("paint");
    v.gen +%= 1;
    host.presentPaint(v, list[0..n]);
    host.observeDamage(v, list[0..n]);
    host_stream.streamDamage(host, v, list[0..n]);
    if (host.viewInline(v)) {
        // Merge rather than queue: a slow bridge coalesces bursts into
        // a bounded rect list instead of growing the outbox without bound.
        if (v.enc) |st| st.paint(v.pw, v.ph, list[0..n]) else v.inline_dirty.addAll(list[0..n]);
        host.flushInlineView(v);
        return;
    }
    host.post(proto.FrameDamage{
        .view = v.id,
        .buf_id = v.buf_id,
        .gen = v.gen,
        .rects = list[0..n],
    });
}

/// A GPU frame: hand the engine's dma-buf planes straight to the client.
///
/// The descriptors in `info` are valid ONLY inside this call and the
/// buffer goes back to the engine's pool the moment it returns, so every
/// plane is `dup`'d here — a dup keeps the underlying dma-buf object
/// alive while the pool keeps its own reference, which is exactly the
/// sharing dma-bufs exist for. The CONTENTS are not preserved: the pool
/// cycles and the engine renders into this buffer again a few frames
/// later, the same benign tearing the memfd path already documents.
///
/// Nothing is copied and nothing is mapped in this process: the whole
/// point is that the pixels never enter an address space at all.
fn onAcceleratedPaint(
    _: [*c]cef.cef_render_handler_t,
    browser: [*c]cef.cef_browser_t,
    ptype: cef.cef_paint_element_type_t,
    _: usize,
    _: [*c]const cef.cef_rect_t,
    info: [*c]const cef.cef_accelerated_paint_info_t,
) callconv(.c) void {
    defer releaseArg(browser);
    // macOS hands this callback an IOSurface, not dma-buf planes:
    // `cef_accelerated_paint_info_t` there is
    // {shared_texture_io_surface, format, extra} with no `planes` array
    // and no `plane_count`. There is no wire frame for an IOSurface and
    // no GTK importer for one either (`GdkDmabufTextureBuilder` is
    // Linux-only), so the accelerated path is Linux-only by
    // construction — `setAccelerated` is never given true on macOS, so
    // this callback cannot fire there. The early return keeps the
    // dma-buf field accesses below out of the macOS compile.
    if (builtin.target.os.tag != .linux) return;
    if (ptype != cef.PET_VIEW) return;
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    // A hidden background page is never announced to the client.
    if (v.webext_bg or v.webext_popup) return;
    v.paints +%= 1;
    // `[*c]` field access leaks back into C-pointer land (`&x.*.planes`
    // is a pointer to the whole array), so bind a real Zig pointer once.
    const inf: *const cef.cef_accelerated_paint_info_t = @ptrCast(info orelse return);
    const n = inf.plane_count;
    if (n <= 0 or n > proto.MAX_PLANES) return;

    // A frame for the pre-resize geometry, dropped exactly like its
    // software counterpart: the resize brings its own full repaint. The
    // engine's rounding of an odd view varies (evened down on CEF 156,
    // exact on others), so a frame within a pixel of the view counts as
    // current (screengeom.acceleratedFrameFits); dropping on an exact
    // prediction blanked every page whose view had an odd side.
    const coded = inf.extra.coded_size;
    if (!screengeom.acceleratedFrameFits(v.pw, v.ph, coded.width, coded.height)) return;

    var fds: [proto.MAX_PLANES]i32 = @splat(-1);
    var planes: [proto.MAX_PLANES]proto.Plane = @splat(.{ .stride = 0, .offset = 0 });
    var got: u8 = 0;
    var i: usize = 0;
    while (i < @as(usize, @intCast(n))) : (i += 1) {
        const p = inf.planes[i];
        const dup = c.fcntl(p.fd, c.F_DUPFD_CLOEXEC, @as(c_int, 3));
        if (dup < 0) break;
        fds[got] = dup;
        planes[got] = .{ .stride = p.stride, .offset = @truncate(p.offset) };
        got += 1;
    }
    if (got != @as(u8, @intCast(n))) {
        for (fds[0..got]) |fd| _ = c.close(fd);
        return;
    }

    v.gen +%= 1;
    host.postDmabuf(proto.FrameDmabuf{
        .view = v.id,
        .buf_id = v.poolId(inodeOf(fds[0]), @intCast(v.gen)),
        .gen = v.gen,
        .w = @intCast(coded.width),
        .h = @intCast(coded.height),
        .fourcc = fourccOf(inf.format),
        .modifier = inf.modifier,
        .nplanes = got,
        .planes = planes,
    }, fds[0..got]);
}

/// The dma-buf object's inode: its identity across the engine's pool,
/// and the only thing that distinguishes "the buffer from three frames
/// ago, back again" from "a new buffer". 0 when it cannot be read, which
/// simply costs the client a re-import.
fn inodeOf(fd: i32) u64 {
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0) return 0;
    return @intCast(st.st_ino);
}

/// CEF's colour type as a DRM FourCC — the wire is engine-agnostic, and
/// a FourCC is what every importer on this platform actually wants.
fn fourccOf(format: cef.cef_color_type_t) u32 {
    return switch (format) {
        cef.CEF_COLOR_TYPE_RGBA_8888 => fourcc('A', 'B', '2', '4'), // DRM_FORMAT_ABGR8888
        else => fourcc('A', 'R', '2', '4'), // DRM_FORMAT_ARGB8888 (BGRA bytes)
    };
}

fn fourcc(a: u8, b: u8, c0: u8, d: u8) u32 {
    return @as(u32, a) | (@as(u32, b) << 8) | (@as(u32, c0) << 16) | (@as(u32, d) << 24);
}

/// Copy one BGRA rect (device pixels) out of CEF's full-view buffer
/// into the memfd; both are pw x ph with the same stride.
fn copyRect(v: *View, src: [*]const u8, stride: usize, x: u16, y: u16, w: u16, h: u16) void {
    var row: usize = y;
    while (row < @as(usize, y) + h) : (row += 1) {
        const off = row * stride + @as(usize, x) * 4;
        const len = @as(usize, w) * 4;
        @memcpy(v.map[off..][0..len], src[off..][0..len]);
    }
}

fn onAddressChange(
    _: [*c]cef.cef_display_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    url: [*c]const cef.cef_string_t,
) callconv(.c) void {
    defer releaseArg(browser);
    defer releaseArg(frame);
    if (!isMainFrame(frame)) return;
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    var s = Utf8.init(url);
    defer s.free();
    if (v.webext_bg or v.webext_popup) return;
    if (Host.bootstrapLoad(v, s.slice())) return;
    host.setUrl(v, s.slice());
    host_past.look(host, v, .other);
    host.postNavState(v);
}

fn onTitleChange(
    _: [*c]cef.cef_display_handler_t,
    browser: [*c]cef.cef_browser_t,
    title: [*c]const cef.cef_string_t,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    var s = Utf8.init(title);
    defer s.free();
    if (v.webext_bg or v.webext_popup or v.initial_url != null) return;
    host.setTitle(v, s.slice());
    host.presentTitle(v, s.slice());
    host.post(proto.EvTitle{ .view = v.id, .title = s.slice() });
    host_past.look(host, v, .other);
}

fn onFaviconChange(
    _: [*c]cef.cef_display_handler_t,
    browser: [*c]cef.cef_browser_t,
    icon_urls: cef.cef_string_list_t,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    if (v.webext_bg) return;
    host_icon.named(host, v, icon_urls);
}

fn onConsoleMessage(
    _: [*c]cef.cef_display_handler_t,
    browser: [*c]cef.cef_browser_t,
    level: cef.cef_log_severity_t,
    message: [*c]const cef.cef_string_t,
    _: [*c]const cef.cef_string_t,
    _: c_int,
) callconv(.c) c_int {
    defer releaseArg(browser);
    const host = g_host orelse return 0;
    const v = viewOf(browser) orelse return 0;
    var s = Utf8.init(message);
    defer s.free();
    host.post(proto.EvConsole{
        .view = v.id,
        .level = @intCast(@min(level, 5)),
        .msg = s.slice(),
    });
    return 0;
}

fn onCursorChange(
    _: [*c]cef.cef_display_handler_t,
    browser: [*c]cef.cef_browser_t,
    _: cef.cef_cursor_handle_t,
    ctype: cef.cef_cursor_type_t,
    info: [*c]const cef.cef_cursor_info_t,
) callconv(.c) c_int {
    defer releaseArg(browser);
    const host = g_host orelse return 0;
    const v = viewOf(browser) orelse return 0;
    host_stream.streamCursor(host, v, ctype, info);
    host.post(proto.EvCursor{ .view = v.id, .cursor = @intFromEnum(guiCursor(host_stream.cursorName(ctype))) });
    return 0;
}

fn onFullscreenChange(_: [*c]cef.cef_display_handler_t, browser: [*c]cef.cef_browser_t, on: c_int) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    host.post(proto.EvFullscreen{ .view = v.id, .on = @intFromBool(on != 0) });
}

fn onStatusMessage(_: [*c]cef.cef_display_handler_t, browser: [*c]cef.cef_browser_t, value: [*c]const cef.cef_string_t) callconv(.c) void {
    hoverText(browser, proto.hover_link, value);
}

fn onTooltip(_: [*c]cef.cef_display_handler_t, browser: [*c]cef.cef_browser_t, text: [*c]cef.cef_string_t) callconv(.c) c_int {
    hoverText(browser, proto.hover_tip, text);
    return 1;
}

fn hoverText(browser: [*c]cef.cef_browser_t, kind: u8, value: [*c]const cef.cef_string_t) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    var text = Utf8.init(value);
    defer text.free();
    host.post(proto.EvHoverText{ .view = v.id, .kind = kind, .text = strz.clipUtf8(text.slice(), MAX_HOVER_TEXT) });
}

/// A `data:` link is as long as what it holds; nobody reads that far.
const MAX_HOVER_TEXT: usize = 2048;

fn getKeyboardHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_keyboard_handler_t {
    return &keyboard_handler;
}

/// The page had this key first and left it alone.
fn onKeyEvent(
    _: [*c]cef.cef_keyboard_handler_t,
    browser: [*c]cef.cef_browser_t,
    event: [*c]const cef.cef_key_event_t,
    _: cef.cef_event_handle_t,
) callconv(.c) c_int {
    defer releaseArg(browser);
    if (event.*.type != cef.KEYEVENT_RAWKEYDOWN) return 0;
    const host = g_host orelse return 0;
    const v = viewOf(browser) orelse return 0;
    const ask = v.key_ask orelse return 0;
    if (ask.code != event.*.windows_key_code) return 0;
    v.key_ask = null;
    host.post(proto.EvKeyUnused{ .view = v.id, .keyval = ask.keyval, .mods = ask.mods });
    return 1;
}

/// The `proto.Cursor` subset of a CSS cursor name; column and row resizes fold into their axis.
fn guiCursor(name: []const u8) proto.Cursor {
    if (std.mem.eql(u8, name, "col-resize")) return .ew_resize;
    if (std.mem.eql(u8, name, "row-resize")) return .ns_resize;
    inline for (reflect.fields(proto.Cursor)) |f| {
        const css = comptime blk: {
            var b = f.name[0..f.name.len].*;
            std.mem.replaceScalar(u8, &b, '_', '-');
            break :blk b;
        };
        if (std.mem.eql(u8, name, &css)) return @enumFromInt(f.value);
    }
    return .default;
}

test "the GUI cursor comes from the stream's CSS cursor table" {
    try std.testing.expectEqual(proto.Cursor.pointer, guiCursor(host_stream.cursorName(cef.CT_HAND)));
    try std.testing.expectEqual(proto.Cursor.not_allowed, guiCursor(host_stream.cursorName(cef.CT_NOTALLOWED)));
    try std.testing.expectEqual(proto.Cursor.ew_resize, guiCursor(host_stream.cursorName(cef.CT_COLUMNRESIZE)));
    try std.testing.expectEqual(proto.Cursor.ns_resize, guiCursor(host_stream.cursorName(cef.CT_NORTHSOUTHRESIZE)));
    try std.testing.expectEqual(proto.Cursor.default, guiCursor(host_stream.cursorName(cef.CT_ZOOMIN)));
}

/// Popups are NEVER opened by the helper: it cancels them and reports
/// the request, leaving the tab/window decision to the client.
fn onBeforePopup(
    _: [*c]cef.cef_life_span_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    popup_id: c_int,
    target_url: [*c]const cef.cef_string_t,
    target_frame_name: [*c]const cef.cef_string_t,
    disposition: cef.cef_window_open_disposition_t,
    user_gesture: c_int,
    popup_features: [*c]const cef.cef_popup_features_t,
    window_info: [*c]cef.cef_window_info_t,
    _: [*c][*c]cef.cef_client_t,
    // Left untouched on purpose: the header defaults `settings` to the
    // SOURCE browser's, which already carries the opaque background
    // colour and the frame-rate cap `windowlessSettings` set. Writing
    // the whole struct would clobber both and leak its cef_string_t.
    _: [*c]cef.cef_browser_settings_t,
    _: [*c][*c]cef.cef_dictionary_value_t,
    // `no_javascript_access` stays as the engine set it: forcing it
    // would sever the very opener relationship this exists to keep.
    _: [*c]c_int,
) callconv(.c) c_int {
    defer releaseArg(browser);
    defer releaseArg(frame);
    if (untrusted.enabled) return 1;
    const host = g_host orelse return 1;
    const v = viewOf(browser) orelse return 1;
    // A background fetch reads one document and is closed; a popup
    // would outlive it as a view nobody owns.
    if (v.background) return 1;
    // Guarded application views are single-view surfaces. Do not create an
    // unpoliced popup, or hand a blocked request to a client to reopen unpoliced.
    if (host_icpt.guardedView(v.id)) return 1;
    var s = Utf8.init(target_url);
    defer s.free();
    var fname = Utf8.init(target_frame_name);
    defer fname.free();
    // "Special case error condition from the renderer" — there is no
    // popup to open and nothing to tell the client about.
    if (disposition == cef.CEF_WOD_IGNORE_ACTION) return 1;
    const d: proto.Disposition = switch (disposition) {
        cef.CEF_WOD_NEW_WINDOW => .new_window,
        cef.CEF_WOD_NEW_POPUP, cef.CEF_WOD_NEW_PICTURE_IN_PICTURE => .popup,
        else => .new_tab,
    };
    const allow = v.popup_allow orelse host.popup_default;
    if (allow) {
        if (host.openPopupFor(v, popup_id, window_info, popup_features, d, user_gesture, s.slice(), fname.slice()))
            return 0;
        // Falling through means the popup could not be prepared; the
        // block path below still gives the client a usable answer.
    }
    host.post(proto.EvPopupRequest{
        .view = v.id,
        .url = s.slice(),
        .disposition = @intFromEnum(d),
        // The client's popup policy turns on this: a window.open the
        // page ran on its own is not the same event as one the user
        // asked for by clicking.
        .user_gesture = if (user_gesture != 0) 1 else 0,
    });
    return 1;
}

/// A navigation the engine wants to happen in another tab: a link the user middle-clicked or clicked with Ctrl or Shift,
/// or the sign-in window of FedCM. Left alone, CEF loads it in the page it came from.
fn onOpenUrlFromTab(
    _: [*c]cef.cef_request_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    target_url: [*c]const cef.cef_string_t,
    disposition: cef.cef_window_open_disposition_t,
    user_gesture: c_int,
) callconv(.c) c_int {
    defer releaseArg(browser);
    defer releaseArg(frame);
    if (disposition == cef.CEF_WOD_NEW_POPUP) return host_fedcm.onLoginPopup(browser, target_url);
    const d: proto.Disposition = switch (disposition) {
        cef.CEF_WOD_NEW_BACKGROUND_TAB => .link_background,
        cef.CEF_WOD_NEW_FOREGROUND_TAB => .link_tab,
        cef.CEF_WOD_NEW_WINDOW => .link_window,
        else => return 0,
    };
    const host = g_host orelse return 0;
    const v = viewOf(browser) orelse return 0;
    if (!v.links_out or host_icpt.guardedView(v.id)) return 0;
    var url = Utf8.init(target_url);
    defer url.free();
    if (url.slice().len == 0) return 0;
    host.post(proto.EvPopupRequest{
        .view = v.id,
        .url = url.slice(),
        .disposition = @intFromEnum(d),
        .user_gesture = @intFromBool(user_gesture != 0),
    });
    return 1;
}

/// A popup CEF allowed and never created. The header names this as one
/// of the three places pending-popup state must be cleared; without it
/// a failed creation leaks a View and its frame buffer forever.
fn onBeforePopupAborted(
    _: [*c]cef.cef_life_span_handler_t,
    browser: [*c]cef.cef_browser_t,
    popup_id: c_int,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const opener = viewOf(browser);
    const opener_cef = if (opener) |o| o.cef_id else 0;
    if (host.takePendingPopup(popup_id, opener_cef)) |pv| host.destroyView(pv.id);
}

/// Browsers CEF has created and not yet destroyed, counted by
/// `on_after_created` / `on_before_close`. `cef_shutdown` with a live
/// browser hangs the process, so the post-disconnect drain in
/// `server.zig` pumps until this reaches zero: `close_browser` is
/// asynchronous, and a browser with post-close work queued (a cancelled
/// download's cleanup, an a11y-enabled renderer's teardown IPC) takes
/// longer than any fixed pump count (stage 23 caught it).
var open_browsers: usize = 0;

/// Live-browser count for the shutdown drain.
pub fn openBrowsers() usize {
    return open_browsers;
}

fn onBeforeClose(
    _: [*c]cef.cef_life_span_handler_t,
    browser: [*c]cef.cef_browser_t,
) callconv(.c) void {
    defer releaseArg(browser);
    if (open_browsers > 0) open_browsers -= 1;
    const host = g_host orelse return;
    // `findCef`, NOT `viewOf`: `destroyView` swapRemoves the record
    // before `dropBrowser` closes the browser, and close is
    // asynchronous, so on the client-initiated path `viewOf`'s
    // `pending orelse adopting` fallback would hand back a LIVE
    // unrelated view and we would close the wrong tab.
    const v = host.findCef(browserInt(browser, "get_identifier")) orelse return;
    if (v.devtools) |session| session.closed();
    if (v.browser != null and (v.webext_popup or v.page_popup or v.devtools_of != 0))
        host.retireView(v.id, .{ .close_browser = false, .reason = "the browser closed itself" });
}

fn onAfterCreated(
    _: [*c]cef.cef_life_span_handler_t,
    browser: [*c]cef.cef_browser_t,
) callconv(.c) void {
    // Adoption keeps the reference this callback received as
    // `v.browser`; every other exit returns it.
    var adopted = false;
    defer if (!adopted) releaseArg(browser);
    open_browsers += 1;
    const host = g_host orelse return;
    const b: *cef.cef_browser_t = browser orelse return;
    // BEFORE the `pending` branch: `pending` stays live for the whole
    // of `create_browser_sync`, which pumps CEF inside its retry loop,
    // so a popup arriving then would be claimed by the pending view,
    // stamp the wrong cef id and orphan a browser — and an orphan
    // browser hangs `cef_shutdown`.
    // Only a browser we ARMED is ours: CEF reports the DevTools window
    // as a popup as well, and swallowing that one left `devtools_show`
    // waiting for an inspector that was already open.
    if (browserInt(b, "is_popup") != 0 and host.claimPopupBrowser(b)) {
        adopted = true;
        return;
    }
    if (host.pending) |v| {
        if (v.cef_id == 0) {
            if (b.get_identifier) |gi| {
                v.cef_id = gi(b);
                // Register as EARLY as possible so the first document's
                // own subresources are attributed: this fires inside
                // create_browser_sync, before createViewAt sets cef_id.
                interceptRegister(host.gpa, v.id, v.cef_id);
            }
        }
        return;
    }
    // Nothing is being created synchronously, so this is a browser CEF
    // made on its own schedule: a page popup we allowed, or the
    // inspector `devtools_show` asked for.
    const v = host.adopting orelse return;
    if (v.browser != null) return;
    host.adoptBrowser(v, b);
    adopted = true;
}

fn onPdfPrintFinished(
    _: [*c]cef.cef_pdf_print_callback_t,
    path: [*c]const cef.cef_string_t,
    ok: c_int,
) callconv(.c) void {
    const host = g_host orelse return;
    var s = Utf8.init(path);
    defer s.free();
    host.onPrintDone(s.slice(), ok != 0);
}

/// Who started a main-frame navigation the engine announces. An address
/// load (`load_url`, a view created at its url) is the client's, and its
/// transition says so on every redirect hop. Back, forward and reload look
/// alike whether the client or a script asked, so there it counts whether
/// the client still waits for one.
fn navigationAsker(v: *const View, req: *cef.cef_request_t) host_icpt.Navigation.Asker {
    const get = req.get_transition_type orelse return .page;
    const transition = get(req);
    if (transition & cef.TT_DIRECT_LOAD_FLAG != 0) return .client;
    const again = transition & cef.TT_FORWARD_BACK_FLAG != 0 or transition & cef.TT_SOURCE_MASK == cef.TT_RELOAD;
    return if (again and v.sem_nav.waiting_load_start) .client else .page;
}

/// Cancel budget-refused request navigations and settle a deferred first navigation the engine has taken over.
///
/// A back/forward-cache restore never reaches this throttle; only the untrusted helper disables that cache (`untrusted.chromium_features`).
fn onBeforeBrowse(
    _: [*c]cef.cef_request_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    request: [*c]cef.cef_request_t,
    user_gesture: c_int,
    is_redirect: c_int,
) callconv(.c) c_int {
    defer releaseArg(browser);
    defer releaseArg(frame);
    defer releaseArg(request);
    const host = g_host orelse return 0;
    const v = viewOf(browser) orelse return 0;
    const req: *cef.cef_request_t = request orelse return 0;
    const get_url = req.get_url orelse return 0;
    const raw = get_url(req);
    defer if (raw != null) cef.cef_string_userfree_utf16_free(raw);
    var url = Utf8.init(raw);
    defer url.free();
    const main = isMainFrame(frame);
    // The engine has the deferred first navigation (or its redirect hop)
    // now; every outcome from here, including a refusal below, is CEF's.
    // A refusal settles it terminally inside `refuseNavigation`.
    const settles = main and v.initial_url != null and !Host.bootstrapLoad(v, url.slice());
    var method_buf: [8]u8 = undefined;
    if (!host.refuseNavigation(v, .{
        .url = url.slice(),
        .by = if (main) navigationAsker(v, req) else .subframe,
        .method = if (req.get_method) |get| host_icpt.userfreeInto(get(req), &method_buf) else "",
        .is_redirect = is_redirect != 0,
    })) {
        if (untrusted.enabled and browser != null) {
            if (browser.*.get_identifier) |get_id| cef.sk_web_untrusted_navigation(req, frame, get_id(browser), user_gesture);
        }
        if (settles) host.settleInitialNavigation(v, false);
        // A script of the page that just ended replaces it. The engine's
        // loading state never moved, so say again that it loads: the client
        // took the end for the end of loading.
        if (main and v.ended_loading) host.postNavState(v);
        return 0;
    }
    if (main) {
        // Explicit navigation already queued reads for a new context, but
        // cancellation keeps the old one. ERR_ABORTED itself must not rearm
        // unrelated loads or overwrite the policy reason reported above.
        if (v.sem_nav.waiting_load_start) host.semRearm(v);
    }
    return 1;
}

fn onLoadingStateChange(
    _: [*c]cef.cef_load_handler_t,
    browser: [*c]cef.cef_browser_t,
    is_loading: c_int,
    can_back: c_int,
    can_fwd: c_int,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    if (v.webext_bg) return;
    if (v.webext_popup) {
        applyZoom(v);
        return;
    }
    if (v.initial_url != null) {
        host.postNavState(v);
        return;
    }
    v.nav_back = host_past.canBack(v, can_back != 0);
    v.nav_fwd = host_past.canForward(v, can_fwd != 0);
    v.nav_loading = is_loading != 0;
    v.ended_loading = false;
    if (is_loading == 0) host_past.look(host, v, .other);
    if (is_loading == 0 and v.error_page.allEnded()) host.postLoadFinished(v);
    host.post(proto.EvNavState{
        .view = v.id,
        .can_back = @intFromBool(v.nav_back),
        .can_fwd = @intFromBool(v.nav_fwd),
        .loading = if (is_loading != 0) 1 else 0,
        .url = v.url,
    });
    // This fires AFTER every load-end/error. A semantic side still in
    // "navigating" here saw a main-frame load-start with no matching
    // end, and would refuse every action while the client's view list
    // says loading:false (seen on a router's post-login page). The
    // browser's word wins: re-arm now.
    if (is_loading == 0 and v.sem_nav.stuckLoading()) host.semRearm(v);
}

fn onLoadStart(
    _: [*c]cef.cef_load_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    transition: cef.cef_transition_type_t,
) callconv(.c) void {
    defer releaseArg(browser);
    defer releaseArg(frame);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    const main = isMainFrame(frame);
    // The document that started. `v.url` still names the one before it.
    const raw_url = if (frame) |f| if (f.*.get_url) |get| get(f) else null else null;
    defer if (raw_url != null) cef.cef_string_userfree_utf16_free(raw_url);
    var url = Utf8.init(raw_url);
    defer url.free();
    if (v.initial_url != null) {
        if (!main or url.slice().len == 0) return;
        if (Host.bootstrapLoad(v, url.slice())) return;
        host.clearInitialUrl(v);
        host.setUrl(v, url.slice());
    }
    // A hidden background page never faces the client: no zoom, no load
    // events. Its scripts arrive at load end (or, on the origin path,
    // from the document itself). Its Ports still die with its document,
    // exactly as a page's do below.
    if (v.webext_bg or v.webext_popup) {
        if (main) {
            // Ports opened while it starts wait for this very document.
            if (v.webext_bg_up or v.webext_popup) host.portsAbandonView(v.id);
            v.webext_bg_up = false;
        }
        return;
    }
    const f = frame orelse return;
    // A SUBFRAME reaches this hook too, and only for the extension
    // injection: `all_frames` content scripts belong in it. Everything
    // else below is per-DOCUMENT and stays main-frame-only.
    if (main) {
        v.exec_nav_pending = false;
        v.finding.asked = false;
        v.icon.deinit(host.gpa);
        host.flushExecAtStart(v, f);
        host_perf.onMainLoadStart(host, v);
        host_fedcm.onMainLoadStart(host, v);
        host_hung.reset(host, v);
        host_login.onMainLoadStart(v);
        host_past.look(host, v, if (transition & cef.TT_FORWARD_BACK_FLAG != 0) .history else .new_document);
    }
    host.injectMatchingExtensions(v, f, .document_start);
    // CEF reports a document only once it COMMITS, so the two events
    // arrive together here (onBeforeNavigate cannot fire earlier: the
    // request path runs on the IO thread with no script to run).
    host.webNavEvent(v, f, "onBeforeNavigate", "", "");
    host.webNavEvent(v, f, "onCommitted", "", "\"transitionType\":\"link\",\"transitionQualifiers\":[]");
    if (!main) return;
    v.ended_loading = false;
    v.load_retry.loadStarted();
    if (v.error_page != .none) v.error_page = .behind;
    if (!v.sem_nav.takeExpectedLoadStart()) {
        host.semanticNavigationStarted(v);
    }
    // Chromium's zoom is per host and resets across a navigation; under
    // the zoom lever it IS the device scale factor, so a page that lost
    // it would render at logical resolution.
    applyZoom(v);
    // Cosmetic hiding, userstyles and userscripts go in per document,
    // as early as this path can put them (see `injectUserContent`).
    host.injectUserContent(v, f);
    host.post(proto.EvLoad{
        .view = v.id,
        .state = @intFromEnum(proto.LoadState.started),
        .url = v.url,
    });
    host_icpt.navigationLoadStarted(host, v.id, url.slice().len == 0 or std.mem.eql(u8, url.slice(), "about:blank"));
}

/// The engine's own page about a load that failed has no start, but an end. By
/// then the client was told `failed` and may have asked for the next page: it
/// took this end for that page's, and read it before it was there.
const ErrorPage = enum {
    none,
    /// The load failed; the next end is the error page's.
    coming,
    /// Another document started first; the next end is either one's.
    behind,
    /// That end came, and is told once it is certain that all have.
    held,

    /// A main-frame load end. True: it is a page's own.
    fn pageEnded(self: *ErrorPage) bool {
        const was = self.*;
        self.* = if (was == .behind) .held else .none;
        return was == .none or was == .held;
    }

    /// Nothing loads any more. True: an end was held back.
    fn allEnded(self: *ErrorPage) bool {
        defer self.* = .none;
        return self.* == .held;
    }
};

fn onLoadEnd(
    _: [*c]cef.cef_load_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    _: c_int,
) callconv(.c) void {
    defer releaseArg(browser);
    defer releaseArg(frame);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    if (v.initial_url != null) return;
    if (v.webext_bg) {
        if (!isMainFrame(frame)) return;
        // The background page's document is up. On the origin path the
        // engine already loaded its scripts and `injectBackground` is a
        // no-op; on the fallback path it evaluates them here.
        // Messages do not wait for this, see `ext-ready`: it comes after the
        // last image. It is what lets them go on the fallback path.
        if (host.webext.findByBgView(v.id)) |e| host.injectBackground(v, e);
        host.backgroundUp(v);
        return;
    }
    const f = frame orelse return;
    const main = isMainFrame(frame);
    // document_end / document_idle content scripts run now (the
    // document is parsed; document_start ones went in at load start).
    // Subframes get this too, gated on `all_frames`.
    host.injectMatchingExtensions(v, f, .document_end);
    host.injectMatchingExtensions(v, f, .document_idle);
    if (!v.webext_popup) {
        // Load end is the one moment the engine names; DOMContentLoaded
        // has already happened by then, so both are reported, in order.
        host.webNavEvent(v, f, "onDOMContentLoaded", "", "");
        host.webNavEvent(v, f, "onCompleted", "", "");
    }
    if (!main) return;
    if (v.webext_popup) return;
    if (v.error_page.pageEnded()) host.postLoadFinished(v);
    v.ended_loading = v.nav_loading;
    // The semantic content script is already in: it goes in at context
    // creation, before any page script, so by load end it is only
    // re-armed.
    host.semRearm(v);
}

fn onLoadError(
    _: [*c]cef.cef_load_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    code: cef.cef_errorcode_t,
    text: [*c]const cef.cef_string_t,
    failed_url: [*c]const cef.cef_string_t,
) callconv(.c) void {
    defer releaseArg(browser);
    defer releaseArg(frame);
    if (!isMainFrame(frame)) return;
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    var url = Utf8.init(failed_url);
    defer url.free();
    // A refused document is reported by CEF as ERR_ABORTED, a denied HTTP
    // redirect in places against the SOURCE URL. The refusal recorded the
    // actual destination and the main-thread flush publishes it; never
    // overwrite it with that source.
    const refused = host_icpt.hasNavigationRefusal(v.id);
    if (!refused and Host.bootstrapLoad(v, url.slice())) return;
    // `onBeforeBrowse` normally settled it already. An abort of a URL other
    // than the requested one is a superseded load, not this one's end.
    if (refused) {
        host.settleInitialNavigation(v, true);
    } else if (v.initial_url) |initial| {
        if (code != cef.ERR_ABORTED) {
            host.clearInitialUrl(v);
        } else if (v.initial_submitted and std.mem.eql(u8, initial, url.slice())) {
            host.settleInitialNavigation(v, true);
        }
    }
    var msg = Utf8.init(text);
    defer msg.free();
    if (v.webext_bg or v.webext_popup) {
        // A background page faces no client, so its load failures used
        // to go nowhere at all — and "the extension is enabled but does
        // nothing" is exactly the silent failure this whole area is
        // full of. Surfaced as a console frame, which the client logs.
        if (v.webext_popup) {
            host.post(proto.EvWebextPopup{
                .owner_view = v.popup_owner,
                .popup_view = v.id,
                .state = proto.webext_popup_error,
                .detail = msg.slice(),
            });
            host.removePopupView(v);
            return;
        }
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "[webext] background load failed ({d}) {s}: {s}", .{
            @as(i32, @intCast(code)), url.slice(), msg.slice(),
        }) catch return;
        host.post(proto.EvConsole{ .view = v.id, .level = 3, .msg = line });
        return;
    }
    {
        var ebuf: [96]u8 = undefined;
        var name_buf: [64]u8 = undefined;
        var ew = std.Io.Writer.fixed(&ebuf);
        ew.writeAll("\"error\":") catch {};
        jsonStr(&ew, netErrorName(&name_buf, @intCast(code))) catch {};
        host.webNavEvent(v, frame, "onErrorOccurred", url.slice(), ebuf[0..ew.end]);
    }
    if (code != cef.ERR_ABORTED or refused) {
        // The document the queued document_start scripts were for is
        // not coming; their Promises expire through the reply deadline.
        v.exec_nav_pending = false;
        for (v.exec_at_start.items) |js| host.gpa.free(js);
        v.exec_at_start.clearRetainingCapacity();
    }
    // The document before it, if any, stands: reads queued for the refused
    // one are answered from that.
    if (refused) return host.semRearm(v);
    // Chromium reports the document displaced by a redirect or a
    // second navigation as ERR_ABORTED. A newer load is still active;
    // rearming here would send current-generation requests into a
    // context that has not finished loading yet.
    if (code == cef.ERR_ABORTED) {
        if (v.sem_nav.takeStopRequest()) {
            host.semanticStopped(v);
        }
        return;
    }
    v.error_page = .coming;
    // The local network stack blinked (an interface came or went) and
    // Chromium abandoned the navigation: nothing about the request or
    // the site was wrong, so load it again, once. The client hears the
    // retry, never a failure it would have to retry itself. Calling
    // `load_url` from inside this callback is the documented CEF shape
    // (its own error-page sample does exactly that).
    if (loadretry.retryable(@intCast(code)) and v.load_retry.arm()) {
        host.post(proto.EvLoadRetry{
            .view = v.id,
            .code = @intCast(code),
            .url = url.slice(),
            .msg = msg.slice(),
        });
        host.semanticNavigationStarted(v);
        v.sem_nav.waiting_load_start = true;
        _ = host.loadUrl(v, url.slice());
        return;
    }
    // Behind our own proxy the engine only knows that the proxy said no.
    var said: i32 = @intCast(code);
    var why_buf: [96]u8 = undefined;
    var why: []const u8 = msg.slice();
    if (host_icpt.egressFailure(url.slice(), said, 0)) |verdict| if (verdict == .not_public) {
        said = cef.ERR_BLOCKED_BY_CLIENT;
        why = std.fmt.bufPrint(&why_buf, "navigation refused by network policy: {s}", .{proto.reasonName(.resolved_private_address)}) catch why;
    } else {
        said = verdict.netError();
        why = netErrorName(&why_buf, said);
    };
    host.post(proto.EvLoadError{
        .view = v.id,
        .code = said,
        .url = url.slice(),
        .msg = why,
    });
    host.post(proto.EvLoad{
        .view = v.id,
        .state = @intFromEnum(proto.LoadState.failed),
        .url = url.slice(),
    });
    // Failed navigations still replace the main-frame context (often
    // with Chromium's error document). Reissue/fail pending semantic
    // work now rather than leaving it queued until its deadline.
    host.semRearm(v);
}

fn onRenderProcessTerminated(
    _: [*c]cef.cef_request_handler_t,
    browser: [*c]cef.cef_browser_t,
    _: cef.cef_termination_status_t,
    _: c_int,
    _: [*c]const cef.cef_string_t,
) callconv(.c) void {
    defer releaseArg(browser);
    const host = g_host orelse return;
    const v = viewOf(browser) orelse return;
    host_hung.gone(v);
    while (v.pending.items.len > 0) {
        const p = v.pending.orderedRemove(0);
        host.failPending(v, p, "semantic request canceled because the renderer crashed");
    }
    // The renderer's DOM and V8 element ids are gone. Keep the stable-id
    // counters monotonic so a reader id can never alias a post-crash id.
    v.sem.invalidateDocument();
    v.sem_nav.rearmed();
    v.sem_observing = false;
    v.sem_context_doc = 0;
    host.post(proto.EvCrashed{ .view = v.id });
}

const resolveCert = host_sec.resolveCert;
const resolvePerm = host_sec.resolvePerm;
const onCertificateError = host_sec.onCertificateError;
const onShowPermissionPrompt = host_sec.onShowPermissionPrompt;
const onRequestMediaAccess = host_sec.onRequestMediaAccess;
const onDismissPermissionPrompt = host_sec.onDismissPermissionPrompt;

const onCanDownload = host_dl.onCanDownload;
const onBeforeDownload = host_dl.onBeforeDownload;
const onDownloadUpdated = host_dl.onDownloadUpdated;

pub fn isMainFrame(frame: [*c]cef.cef_frame_t) bool {
    if (frame == null) return false;
    const f = frame.*.is_main orelse return false;
    return f(frame) != 0;
}

/// The WebExtension `frameId` of a frame: 0 for the main frame (the
/// spec's fixed value), otherwise a stable positive number derived from
/// the engine's opaque frame identifier string.
pub fn frameIdOf(frame: *cef.cef_frame_t) i64 {
    if (isMainFrame(frame)) return 0;
    const gi = frame.get_identifier orelse return 1;
    var buf: [128]u8 = undefined;
    const ident = userfreeInto(gi(frame), &buf);
    const h: u32 = std.hash.Fnv1a_32.hash(ident) & 0x7fff_ffff;
    return if (h == 0) 1 else h;
}

/// -1 for the main frame, else the parent's `frameIdOf`.
pub fn parentFrameIdOf(frame: *cef.cef_frame_t) i64 {
    if (isMainFrame(frame)) return -1;
    const gp = frame.get_parent orelse return 0;
    const parent: *cef.cef_frame_t = gp(frame) orelse return 0;
    defer release(&parent.base);
    return frameIdOf(parent);
}

// ---------------------------------------------------------------------
// Render process: the semantic content script and its transport
// ---------------------------------------------------------------------
//
// Everything below runs in a DIFFERENT PROCESS from the Host above —
// CEF re-executes this same binary as its renderer, and
// `cef_execute_process` never returns there. The two halves share only
// the JSON strings that cross as process messages.

fn getRenderProcessHandler(_: [*c]cef.cef_app_t) callconv(.c) [*c]cef.cef_render_process_handler_t {
    return &rp_handler;
}

/// Renderer-process diagnostics, read once from the inherited
/// environment in `onWebKitInitialized`.
const RenderKnobs = struct {
    /// `SKETERM_WEB_SEMANTIC=off`: inject nothing, so a page sees the
    /// engine exactly as it ships (the smoke rig's baseline).
    var semantic_off = false;
    /// `SKETERM_WEB_TEST_HOOKS`: arm semantic.js's latency hooks.
    var test_hooks = false;
};

fn onWebKitInitialized(_: [*c]cef.cef_render_process_handler_t) callconv(.c) void {
    if (c.getenv("SKETERM_WEB_SEMANTIC")) |v| RenderKnobs.semantic_off = std.mem.eql(u8, std.mem.span(v), "off");
    RenderKnobs.test_hooks = c.getenv("SKETERM_WEB_TEST_HOOKS") != null;
}

fn addRef(base: *cef.cef_base_ref_counted_t) void {
    if (base.add_ref) |a| a(base);
}

/// Whether two context handles name the same V8 context. `that` is a
/// non-self argument, so `is_same` consumes a reference to it.
fn sameContext(a: *cef.cef_v8_context_t, b: *cef.cef_v8_context_t) bool {
    const f = a.is_same orelse return false;
    addRef(&b.base);
    return f(a, b) != 0;
}

/// The command handler semantic.js returned for each live V8 context of
/// this renderer. It is the ONLY reference to the handler anywhere:
/// page script cannot reach it, so commands come from the browser
/// process and nowhere else. Each entry holds one reference to both
/// values, dropped when the context is released. No handler: the document
/// of that context may run no scripts, and its commands are refused.
const SemHandlers = struct {
    const Entry = struct { ctx: *cef.cef_v8_context_t, handler: ?*cef.cef_v8_value_t };
    var list: std.ArrayList(Entry) = .empty;

    /// Takes over the caller's reference to `handler`.
    fn add(ctx: *cef.cef_v8_context_t, handler: ?*cef.cef_v8_value_t) void {
        addRef(&ctx.base);
        list.append(std.heap.c_allocator, .{ .ctx = ctx, .handler = handler }) catch {
            release(&ctx.base);
            if (handler) |h| release(&h.base);
        };
    }

    fn indexOf(ctx: *cef.cef_v8_context_t) ?usize {
        for (list.items, 0..) |e, i| {
            if (sameContext(e.ctx, ctx)) return i;
        }
        return null;
    }

    /// Borrowed; valid until `drop` for the same context.
    fn find(ctx: *cef.cef_v8_context_t) ?Entry {
        const i = indexOf(ctx) orelse return null;
        return list.items[i];
    }

    fn drop(ctx: *cef.cef_v8_context_t) void {
        const i = indexOf(ctx) orelse return;
        const e = list.swapRemove(i);
        if (e.handler) |h| release(&h.base);
        release(&e.ctx.base);
    }
};

/// Run the content script in a fresh V8 context and keep the command
/// handler it returns.
///
/// This runs BEFORE any page script of the document, which is the whole
/// security argument: semantic.js captures the intrinsics it relies on
/// while they are still pristine, and it is handed `post` as an
/// ARGUMENT, so neither the transport nor the handler it returns is
/// ever a property of anything page script can reach. Injecting at
/// `on_load_end` instead, as the first revision did, loses that race
/// by construction.
///
/// The factory is called with `execute_function_with_context`. A plain
/// `execute_function` from this callback killed the renderer silently
/// (black view, `ev_crashed`, nothing in cef.log), and so did
/// `set_value_bykey` on the context global and any V8-extension code
/// that touched `window`; the context-explicit call does not.
///
/// SUBFRAMES ARE INJECTED TOO, since `all_frames` content scripts must
/// run in them and a content script needs the bridge to reach
/// `browser.*`. `onProcessMessage` accepts only `ext-*` ops from a
/// subframe and drops every semantic one, so a subframe still cannot
/// put anything into the view's shadow tree.
fn onContextCreated(
    _: [*c]cef.cef_render_process_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    context: [*c]cef.cef_v8_context_t,
) callconv(.c) void {
    defer releaseArg(browser);
    defer releaseArg(frame);
    defer releaseArg(context);
    // Renderers stay dumpable until here: the namespace sandbox needs that to
    // map its user namespace, and the core limit is already inherited (a
    // sandboxed renderer may not call setrlimit at all).
    if (untrusted.enabled and cef.sk_web_untrusted_nondumpable() == 0) c._exit(1);
    if (RenderKnobs.semantic_off) return;
    const ctx: *cef.cef_v8_context_t = context orelse return;
    const post = postFunction() orelse return;
    if (!mayRunScripts(ctx, post)) {
        release(&post.base);
        return SemHandlers.add(ctx, null);
    }
    const handler = injectSemantic(ctx, post) orelse return;
    SemHandlers.add(ctx, handler);
}

/// Whether the engine lets a script run in the document of `ctx`. A sandbox
/// without `allow-scripts` forbids it (a header, an iframe's attribute, or
/// what a popup inherits); a CSP `script-src` does not, for ours is none of
/// the page's. The engine is asked by a call of the native `post` with
/// nothing to post: it makes no call at all where scripts are blocked. Each
/// context made for such a document writes "Blocked script execution" lines
/// to the page's console, and there is no quiet way to ask.
fn mayRunScripts(ctx: *cef.cef_v8_context_t, post: *cef.cef_v8_value_t) bool {
    const rv = callIn(ctx, post, &.{}) orelse return false;
    release(&rv.base);
    return true;
}

/// The native reply function, with a reference held.
fn postFunction() ?*cef.cef_v8_value_t {
    var name = std.mem.zeroes(cef.cef_string_t);
    setStr("post", &name);
    defer cef.cef_string_utf16_clear(&name);
    return cef.cef_v8_value_create_function(&name, &v8_handler);
}

fn onContextReleased(
    _: [*c]cef.cef_render_process_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    context: [*c]cef.cef_v8_context_t,
) callconv(.c) void {
    defer releaseArg(browser);
    defer releaseArg(frame);
    defer releaseArg(context);
    SemHandlers.drop(context orelse return);
}

/// Evaluate semantic.js and call it with `post`, whose reference it takes;
/// the command handler it returns, with a reference held, or null.
fn injectSemantic(ctx: *cef.cef_v8_context_t, post: *cef.cef_v8_value_t) ?*cef.cef_v8_value_t {
    const factory = semanticFactory(ctx) orelse {
        release(&post.base);
        return null;
    };
    defer release(&factory.base);
    const hooks: *cef.cef_v8_value_t = cef.cef_v8_value_create_bool(@intFromBool(RenderKnobs.test_hooks)) orelse {
        release(&post.base);
        return null;
    };
    const handler = callIn(ctx, factory, &.{ post, hooks }) orelse return null;
    if (isFunction(handler)) return handler;
    release(&handler.base);
    return null;
}

/// The function expression semantic.js is, with a reference held.
fn semanticFactory(ctx: *cef.cef_v8_context_t) ?*cef.cef_v8_value_t {
    var src = std.mem.zeroes(cef.cef_string_t);
    setStr(semantic_js, &src);
    defer cef.cef_string_utf16_clear(&src);
    const factory = evalIn(ctx, &src) orelse return null;
    if (isFunction(factory)) return factory;
    release(&factory.base);
    return null;
}

fn isFunction(v: *cef.cef_v8_value_t) bool {
    const f = v.is_function orelse return false;
    return f(v) != 0;
}

/// Evaluate a script in `ctx`; its completion value with a reference
/// held, or null when it threw or did not compile.
fn evalIn(ctx: *cef.cef_v8_context_t, code: *const cef.cef_string_t) ?*cef.cef_v8_value_t {
    const ev = ctx.eval orelse return null;
    var url = std.mem.zeroes(cef.cef_string_t);
    setStr("sketerm://semantic.js", &url);
    defer cef.cef_string_utf16_clear(&url);
    var retval: [*c]cef.cef_v8_value_t = null;
    var exc: [*c]cef.cef_v8_exception_t = null;
    const ok = ev(ctx, code, &url, 0, &retval, &exc);
    if (exc) |e| release(&e.*.base);
    if (ok == 0) {
        if (retval) |r| release(&r.*.base);
        return null;
    }
    return retval;
}

/// Call `func` in `ctx` with `argv`, every element of which is CONSUMED
/// (a non-self argument is a reference transfer, see "Reference
/// ownership" in docs/internals/web.md). The
/// result carries a reference for the caller; null when it threw.
fn callIn(ctx: *cef.cef_v8_context_t, func: *cef.cef_v8_value_t, argv: []const *cef.cef_v8_value_t) ?*cef.cef_v8_value_t {
    const exec = func.execute_function_with_context orelse {
        for (argv) |a| release(&a.base);
        return null;
    };
    var raw: [2][*c]cef.cef_v8_value_t = undefined;
    for (argv, 0..) |a, i| raw[i] = a;
    addRef(&ctx.base);
    // The call may run page-visible work that ends this context; the
    // function must outlive it either way.
    addRef(&func.base);
    defer release(&func.base);
    return exec(func, ctx, null, argv.len, &raw);
}

/// Browser -> renderer: one `sketerm.cmd` for the frame's handler.
///
/// A frame whose context has not been created yet gets it here
/// (`get_v8_context` creates it, which runs `onContextCreated`), the
/// same moment `execute_java_script` used to make. A frame with no
/// handler (instrumentation off, or the script failed) drops the
/// command, as the old `window[slot]&&` guard did. A document that may run
/// no scripts refuses it with `sem_blocked_msg`.
fn onRenderMessage(
    _: [*c]cef.cef_render_process_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    _: cef.cef_process_id_t,
    message: [*c]cef.cef_process_message_t,
) callconv(.c) c_int {
    defer releaseArg(browser);
    defer releaseArg(frame);
    defer releaseArg(message);
    const msg: *cef.cef_process_message_t = message orelse return 0;
    if (!messageNamed(msg, sem_cmd_msg)) return 0;
    const f: *cef.cef_frame_t = frame orelse return 1;
    const gal = msg.get_argument_list orelse return 1;
    const args: *cef.cef_list_value_t = gal(msg) orelse return 1;
    defer release(&args.base);
    const gs = args.get_string orelse return 1;
    const gi = args.get_int orelse return 1;
    const payload = gs(args, SemCmd.arg_payload);
    if (payload == null) return 1;
    defer cef.cef_string_userfree_utf16_free(payload);
    const gen: u32 = @bitCast(gi(args, SemCmd.arg_gen));
    const kind = std.enums.fromInt(SemCmd.Kind, gi(args, SemCmd.arg_kind)) orelse return 1;

    const gctx = f.get_v8_context orelse return 1;
    const ctx: *cef.cef_v8_context_t = gctx(f) orelse return 1;
    defer release(&ctx.base);
    const found = SemHandlers.find(ctx) orelse return 1;
    const handler = found.handler orelse {
        // Generation 0 is a command nobody waits for (an extension's).
        if (gen != 0) if (newMessage(sem_blocked_msg, 1)) |refusal| {
            if (refusal.args.set_int) |si| _ = si(refusal.args, 0, @bitCast(gen));
            refusal.send(f, cef.PID_BROWSER);
        };
        return 1;
    };
    const enter = ctx.enter orelse return 1;
    const exit = ctx.exit orelse return 1;
    if (enter(ctx) == 0) return 1;
    defer _ = exit(ctx);
    const cmd: *cef.cef_v8_value_t = switch (kind) {
        .json => cef.cef_v8_value_create_string(payload),
        .expr => evalIn(ctx, payload),
    } orelse return 1;
    const g: *cef.cef_v8_value_t = cef.cef_v8_value_create_uint(gen) orelse {
        release(&cmd.base);
        return 1;
    };
    if (callIn(ctx, handler, &.{ cmd, g })) |rv| release(&rv.base);
    return 1;
}

/// Whether a process message carries `name`.
fn messageNamed(msg: *cef.cef_process_message_t, name: []const u8) bool {
    const gn = msg.get_name orelse return false;
    const raw = gn(msg);
    if (raw == null) return false;
    var got = Utf8.init(raw);
    defer got.free();
    cef.cef_string_userfree_utf16_free(raw);
    return std.mem.eql(u8, got.slice(), name);
}

/// Run a script in a frame's main world.
pub fn runJs(frame: *cef.cef_frame_t, code: []const u8) void {
    const exec = frame.execute_java_script orelse return;
    var js = std.mem.zeroes(cef.cef_string_t);
    setStr(code, &js);
    defer cef.cef_string_utf16_clear(&js);
    var url = std.mem.zeroes(cef.cef_string_t);
    setStr("sketerm://semantic.js", &url);
    defer cef.cef_string_utf16_clear(&url);
    exec(frame, &js, &url, 0);
}

/// The script's `post(json)`: forward the string to the browser process
/// untouched. Reachable only through the function value semantic.js was
/// handed as an argument.
fn onSemPost(
    _: [*c]cef.cef_v8_handler_t,
    _: [*c]const cef.cef_string_t,
    object: [*c]cef.cef_v8_value_t,
    argc: usize,
    argv: [*c]const [*c]cef.cef_v8_value_t,
    _: [*c][*c]cef.cef_v8_value_t,
    _: [*c]cef.cef_string_t,
) callconv(.c) c_int {
    defer releaseArg(object);
    // Every element of `arguments` is wrapped with its own reference
    // (refptr_vec_diff_byref_const); only the array itself is freed by
    // the caller.
    defer if (argv != null) {
        var i: usize = 0;
        while (i < argc) : (i += 1) releaseArg(argv[i]);
    };
    if (argc < 1 or argv == null) return 0;
    const arg: *cef.cef_v8_value_t = argv[0] orelse return 0;
    const gs = arg.get_string_value orelse return 0;
    const raw = gs(arg);
    if (raw == null) return 0;
    defer cef.cef_string_userfree_utf16_free(raw);

    const ctx: *cef.cef_v8_context_t = cef.cef_v8_context_get_current_context() orelse return 0;
    defer release(&ctx.base);
    const gf = ctx.get_frame orelse return 0;
    const frame: *cef.cef_frame_t = gf(ctx) orelse return 0;
    defer release(&frame.base);

    const msg = newMessage(sem_msg, 1) orelse return 0;
    if (msg.args.set_string) |ss| _ = ss(msg.args, 0, raw);
    msg.send(frame, cef.PID_BROWSER);
    return 1;
}

/// A process message under construction: `send` hands it over, and
/// an unsent one is dropped by `send` returning early or by `discard`.
const OutMessage = struct {
    msg: *cef.cef_process_message_t,
    args: *cef.cef_list_value_t,

    /// Transfers the message to the engine (a non-self argument).
    fn send(self: OutMessage, frame: *cef.cef_frame_t, pid: cef.cef_process_id_t) void {
        release(&self.args.base);
        const f = frame.send_process_message orelse {
            release(&self.msg.base);
            return;
        };
        f(frame, pid, self.msg);
    }

    fn discard(self: OutMessage) void {
        release(&self.args.base);
        release(&self.msg.base);
    }
};

fn newMessage(name: []const u8, argc: usize) ?OutMessage {
    var n = std.mem.zeroes(cef.cef_string_t);
    setStr(name, &n);
    defer cef.cef_string_utf16_clear(&n);
    const msg: *cef.cef_process_message_t = cef.cef_process_message_create(&n) orelse return null;
    const gal = msg.get_argument_list orelse {
        release(&msg.base);
        return null;
    };
    const args: *cef.cef_list_value_t = gal(msg) orelse {
        release(&msg.base);
        return null;
    };
    if (args.set_size) |ss| _ = ss(args, argc);
    return .{ .msg = msg, .args = args };
}

/// Browser -> renderer: hand one command to `frame`'s semantic.js
/// handler (`onRenderMessage`). An `.expr` payload is a bare object
/// literal; it is parenthesised here so it evaluates as an expression.
pub fn sendCommand(gpa: std.mem.Allocator, frame: *cef.cef_frame_t, kind: SemCmd.Kind, payload: []const u8, nav_gen: u32) void {
    var wrapped: ?[]u8 = null;
    defer if (wrapped) |w| gpa.free(w);
    const body: []const u8 = switch (kind) {
        .json => payload,
        .expr => blk: {
            wrapped = std.mem.concat(gpa, u8, &.{ "(", payload, "\n)" }) catch return;
            break :blk wrapped.?;
        },
    };
    const msg = newMessage(sem_cmd_msg, SemCmd.arg_count) orelse return;
    const a = msg.args;
    const ss = a.set_string orelse return msg.discard();
    const si = a.set_int orelse return msg.discard();
    var str = std.mem.zeroes(cef.cef_string_t);
    setStr(body, &str);
    defer cef.cef_string_utf16_clear(&str);
    _ = ss(a, SemCmd.arg_payload, &str);
    _ = si(a, SemCmd.arg_gen, @bitCast(nav_gen));
    _ = si(a, SemCmd.arg_kind, @intFromEnum(kind));
    msg.send(frame, cef.PID_RENDERER);
}

// ---------------------------------------------------------------------
// Process bootstrap (the only CEF entry points main.zig needs)
// ---------------------------------------------------------------------

/// The macOS subprocess helper's executable, derived from OUR own
/// location so a bundle stays relocatable (no build-time absolute
/// path). Returns null when there is no helper beside us, which is the
/// honest answer for an unbundled dev binary — CEF then fails loudly
/// rather than us inventing a path that does not exist.
///
///   <app>.app/Contents/MacOS/sketerm-webengine          <- us
///   <app>.app/Contents/Frameworks/
///       sketerm-webengine Helper.app/Contents/MacOS/
///           sketerm-webengine Helper                     <- returned
fn macHelperPath(buf: *[4096:0]u8) ?[:0]const u8 {
    var exe_buf: [4096:0]u8 = undefined;
    const exe = platform.exePathZ(&exe_buf) orelse return null;
    const macos_dir = std.fs.path.dirname(exe) orelse return null;
    const contents = std.fs.path.dirname(macos_dir) orelse return null;
    const name = "sketerm-webengine Helper";
    const p = std.fmt.bufPrintSentinel(
        buf,
        "{s}/Frameworks/{s}.app/Contents/MacOS/{s}",
        .{ contents, name, name },
        0,
    ) catch return null;
    if (c.access(p.ptr, c.X_OK) != 0) return null;
    return p;
}

/// Configure the libcef API version. MUST be the first libcef call of
/// any process — without it `cef_execute_process` spins forever.
pub fn apiHash() bool {
    return cef.cef_api_hash(cef.CEF_API_VERSION_LAST, 0) != null;
}

/// CEF subprocess passthrough: returns the exit code for a helper
/// process, or null in the browser process.
pub fn executeProcess(argc: c_int, argv: [*c][*c]u8) ?u8 {
    bp_handler = std.mem.zeroes(cef.cef_browser_process_handler_t);
    bp_handler.base = staticBase(cef.cef_browser_process_handler_t);
    if (page_language.first.len != 0) bp_handler.on_before_child_process_launch = PageLanguage.onChildLaunch;
    v8_handler = std.mem.zeroes(cef.cef_v8_handler_t);
    v8_handler.base = staticBase(cef.cef_v8_handler_t);
    v8_handler.execute = onSemPost;
    rp_handler = std.mem.zeroes(cef.cef_render_process_handler_t);
    rp_handler.base = staticBase(cef.cef_render_process_handler_t);
    rp_handler.on_web_kit_initialized = onWebKitInitialized;
    rp_handler.on_context_created = onContextCreated;
    rp_handler.on_context_released = onContextReleased;
    rp_handler.on_process_message_received = onRenderMessage;

    app = std.mem.zeroes(cef.cef_app_t);
    app.base = staticBase(cef.cef_app_t);
    app.get_browser_process_handler = getBrowserProcessHandler;
    // Reached only in CEF's renderer subprocess, which is THIS binary
    // re-executed; the browser process never calls it.
    app.get_render_process_handler = getRenderProcessHandler;
    // EVERY process, and it must agree in every one of them: the
    // renderer decides whether a module import from a chrome-extension
    // page is even allowed, and the network service decides whether the
    // scheme is fetchable at all. Registering it only in the browser
    // process leaves both answering "no" with no diagnostic.
    app.on_register_custom_schemes = onRegisterCustomSchemes;
    const args = cef.cef_main_args_t{ .argc = argc, .argv = argv };
    const code = cef.cef_execute_process(&args, &app, null);
    if (code < 0) return null;
    return @intCast(@as(u32, @bitCast(code)) & 0xff);
}

/// macOS: create the NSApplication CEF's Cocoa message pump needs.
/// Implemented in `mac_app.m`; see that file for why a helper without
/// one initializes fine and then never completes a navigation.
extern fn sketerm_web_init_nsapp() void;
extern fn sketerm_web_pump_runloop() void;

/// Bring CEF up in windowless mode with a private cache directory.
pub fn initialize(argc: c_int, argv: [*c][*c]u8, cache_dir: []const u8, log_file: []const u8) bool {
    // Before ANY CEF call that could touch NSApp: the first
    // `sharedApplication` decides the class of the singleton, and CEF
    // must find ours (it implements CefAppProtocol).
    if (builtin.target.os.tag == .macos) sketerm_web_init_nsapp();
    const args = cef.cef_main_args_t{ .argc = argc, .argv = argv };
    var settings = std.mem.zeroes(cef.cef_settings_t);
    settings.size = @sizeOf(cef.cef_settings_t);
    // Untrusted mode runs hostile script, so its renderers get Chromium's
    // namespace + seccomp-bpf sandbox. NO_NEW_PRIVS (set before CEF) rules
    // out the setuid helper; without user namespaces Chromium aborts with
    // "No usable sandbox" rather than running unconfined.
    settings.no_sandbox = if (untrusted.enabled) 0 else 1;
    settings.windowless_rendering_enabled = 1;
    // Opaque background: a windowless browser defaults to transparent,
    // and Chromium disables LCD (subpixel) text AA on any surface that
    // MIGHT be transparent. Opaque is also what the face paints (it
    // composites over white).
    settings.background_color = 0xffffffff;
    // WARNING writes nothing when nothing warns, which made the first
    // macOS load stall undiagnosable: the hardcoded value also beats
    // any --log-severity on the command line. SKETERM_WEB_LOG=verbose
    // is the debug tap (pair it with --v=1 in the argv for VLOGs).
    settings.log_severity = blk: {
        const e = c.getenv("SKETERM_WEB_LOG") orelse break :blk cef.LOGSEVERITY_WARNING;
        const v = std.mem.span(e);
        if (std.mem.eql(u8, v, "verbose")) break :blk cef.LOGSEVERITY_VERBOSE;
        if (std.mem.eql(u8, v, "info")) break :blk cef.LOGSEVERITY_INFO;
        break :blk cef.LOGSEVERITY_WARNING;
    };
    setStr(cache_dir, &settings.root_cache_path);
    setStr(log_file, &settings.log_file);
    setStr(page_language.list, &settings.accept_language_list);
    setStr(page_language.words_dir, &settings.locales_dir_path);
    defer cef.cef_string_utf16_clear(&settings.accept_language_list);
    defer cef.cef_string_utf16_clear(&settings.locales_dir_path);
    defer cef.cef_string_utf16_clear(&settings.root_cache_path);
    defer cef.cef_string_utf16_clear(&settings.log_file);

    // macOS launches every child (renderer, GPU, network service) from
    // a SEPARATE helper .app bundle — re-executing the browser
    // executable, which is what Linux does, fails with
    // "GPU process launch failed: error_code=1003" and then a fatal
    // "GPU process isn't usable. Goodbye." A helper needs its own
    // bundle and Info.plist so that, among other things, it takes no
    // dock icon; CEF's README documents the layout and
    // `dist/macos-bundle.sh` builds it.
    var helper_buf: [4096:0]u8 = undefined;
    if (builtin.target.os.tag == .macos) {
        if (macHelperPath(&helper_buf)) |p| setStr(p, &settings.browser_subprocess_path);
    }
    defer if (builtin.target.os.tag == .macos) cef.cef_string_utf16_clear(&settings.browser_subprocess_path);
    if (cef.cef_initialize(&args, &settings, &app, null) != 1) return false;
    // Only valid after initialize, and only in the browser process.
    registerExtSchemeFactory();
    return true;
}

/// One iteration of CEF's message loop. Every handler above runs
/// inside this call, on this thread.
pub fn pump() void {
    cef.cef_do_message_loop_work();
}

pub fn shutdown() void {
    cef.cef_shutdown();
}

/// Engine identity for the handshake.
pub fn engineName() []const u8 {
    return "cef";
}

pub fn engineVersion() []const u8 {
    return std.mem.span(@as([*:0]const u8, cef.CEF_VERSION));
}

test "untrusted permission prompts are denied even when no host or view resolves" {
    const Fake = struct {
        var result: ?cef.cef_permission_request_result_t = null;
        var releases: usize = 0;
        fn cont(_: [*c]cef.cef_permission_prompt_callback_t, r: cef.cef_permission_request_result_t) callconv(.c) void {
            result = r;
        }
        fn rel(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
            releases += 1;
            return 0;
        }
    };
    const previous_enabled = untrusted.enabled;
    const previous_host = g_host;
    defer untrusted.enabled = previous_enabled;
    defer g_host = previous_host;
    untrusted.enabled = true;
    g_host = null;
    var cb = std.mem.zeroes(cef.cef_permission_prompt_callback_t);
    cb.cont = Fake.cont;
    cb.base.release = Fake.rel;
    try std.testing.expectEqual(@as(c_int, 1), host_sec.onShowPermissionPrompt(null, null, 7, null, cef.CEF_PERMISSION_TYPE_GEOLOCATION, &cb));
    try std.testing.expectEqual(@as(?cef.cef_permission_request_result_t, cef.CEF_PERMISSION_RESULT_DENY), Fake.result);
    try std.testing.expectEqual(@as(usize, 1), Fake.releases);
}
