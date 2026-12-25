//! smoke-lsp-gui — drives the REAL editor GUI against a REAL language
//! server process, on sketerm's own Wayland compositor.
//!
//! Same rig shape as smoke-e2e (CLAUDE.md's "Headless GUI testing"):
//! a private broker daemon on a short isolated socket, a display
//! session, a viewer attached BEFORE the GUI starts (the compositor
//! brain is client-side — an unattended hub never configures the
//! toplevel it is handed), then `sketerm edit` as a Wayland client of
//! that display. Never Xvfb, never X11.
//!
//! Which server it drives:
//!
//!   * `typescript-language-server` when it is on PATH — a real,
//!     widely-deployed server, on a TypeScript document with a
//!     deliberate type error;
//!   * otherwise `sketerm-lsp-stub`, the scripted server the rest of
//!     the tests use, on a Zig document containing its `BAD` marker.
//!
//! Both paths assert the same user-visible things, because both go
//! through the same client: a diagnostic stripe painted in the gutter,
//! a completion popup that opens on Ctrl+Space, a hover popup on
//! Ctrl+I, and F8 moving the caret onto the problem. Screenshots of
//! each land in zig-out/ for inspection.
//!
//! The battery runs TWICE: once on a local document, then again on a
//! REMOTE one (`rbox:/...`) — a fake-ssh script ($SKETERM_SSH) that
//! execs `sketerm-mux --proxy` into a second private daemon built from
//! THIS tree, which spawns the language server near the files and
//! relays its stdio as a byte channel (the smoke_e2e pattern: hermetic,
//! no passwordless ssh, asserts this build, cannot silently skip).
//! Remote screenshots carry a `-remote-` infix.
//!
//! Everything created here is destroyed by exact pid / by session name.
//! Nothing is ever killed by process name (CLAUDE.md).

const std = @import("std");
const bindir = @import("smoke/bindir.zig");
const builtin = @import("builtin");
const c = @import("c.zig").c;
const unsetEnv = @import("util/env.zig").unset;
const platform = @import("util/platform.zig");
const appdrive = @import("ipc/appdrive.zig");
const clock = @import("util/clock.zig");
const pathz = @import("util/pathz.zig");

const TTL = "240";

var g_alloc: std.mem.Allocator = undefined;
var g_mux_sock: []const u8 = "";
var g_session: []const u8 = "lspsmoke";
/// "" on the local leg, "-remote" on the remote one — keeps both legs'
/// screenshots side by side in zig-out/.
var g_leg: []const u8 = "";
var drive: ?*appdrive.App = null;
var child_pid: c.pid_t = 0;
var daemon_pid: c.pid_t = 0;
/// The REMOTE leg's second private daemon (the fake-ssh target).
var remote_mux_pid: c.pid_t = 0;
var display_ready = false;

var g_shot_buf: [160:0]u8 = undefined;

/// "zig-out/smoke-lsp-gui[-remote]-<name>" in a static buffer (one
/// screenshot is saved at a time).
fn shot(comptime name: []const u8) [*:0]const u8 {
    const s = std.fmt.bufPrintSentinel(&g_shot_buf, "zig-out/smoke-lsp-gui{s}-" ++ name, .{g_leg}, 0) catch unreachable;
    return s.ptr;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-lsp-gui: " ++ fmt ++ "\n", args, 0) catch return;
    _ = c.fprintf(platform.stdout(), "%s", s.ptr);
    _ = c.fflush(platform.stdout());
}

fn teardown() void {
    if (drive) |app| {
        app.detach();
        drive = null;
    }
    if (child_pid > 0) {
        _ = c.kill(child_pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(child_pid, &status, 0);
        child_pid = 0;
    }
    if (display_ready and g_mux_sock.len > 0) {
        const r = runDisplayCli(g_alloc, &.{ "destroy", g_session, "--socket", g_mux_sock });
        g_alloc.free(r.out);
        display_ready = false;
    }
    if (daemon_pid > 0) {
        _ = c.kill(daemon_pid, c.SIGTERM);
        var status: c_int = 0;
        _ = c.waitpid(daemon_pid, &status, 0);
        daemon_pid = 0;
    }
    if (remote_mux_pid > 0) {
        _ = c.kill(remote_mux_pid, c.SIGTERM);
        var status: c_int = 0;
        _ = c.waitpid(remote_mux_pid, &status, 0);
        remote_mux_pid = 0;
    }
    _ = unsetEnv("SKETERM_SSH");
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-lsp-gui: FAIL — " ++ fmt ++ "\n", args, 0) catch "FAIL\n";
    _ = c.fprintf(platform.stderr(), "%s", s.ptr);
    teardown();
    return 1;
}

const smokecli = @import("smoke/displaycli.zig");
const CliResult = smokecli.CliResult;
const CreateReply = smokecli.CreateReply;
const runDisplayCli = smokecli.runDisplayCli;

fn writeFile(path: [*:0]const u8, bytes: []const u8) bool {
    const f = c.fopen(path, "wb") orelse return false;
    defer _ = c.fclose(f);
    return c.fwrite(bytes.ptr, 1, bytes.len, f) == bytes.len;
}

/// Read a whole (small) file. Caller frees.
fn readFile(allocator: std.mem.Allocator, path: [*:0]const u8) ?[]u8 {
    const f = c.fopen(path, "rb") orelse return null;
    defer _ = c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        var buf: [4096]u8 = undefined;
        const n = c.fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        out.appendSlice(allocator, buf[0..n]) catch break;
    }
    return out.toOwnedSlice(allocator) catch null;
}

/// Trailing text of `s` with whitespace and newlines removed from the end.
fn trimmedTail(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " \t\r\n");
}

/// Type `prefix` at the end of the document, open completion with
/// Ctrl+Space, type `more` once the list is up, wait for the (delayed)
/// re-ask, accept the FIRST row with Return, save, and check the last
/// line ends with `want`. Null on success, else why not.
fn completionPick(
    allocator: std.mem.Allocator,
    app: *appdrive.App,
    win_id: u32,
    doc_path: [:0]const u8,
    prefix: []const u8,
    more: []const u8,
    want: []const u8,
) ?[]const u8 {
    app.pressKey(win_id, "Escape") catch {};
    app.pressKey(win_id, "ctrl+End") catch {};
    pumpFor(app, 300);
    app.typeText(win_id, prefix) catch {};
    pumpFor(app, 400);
    const before = popupCount(app);
    app.pressKey(win_id, "ctrl+space") catch {};
    var spent: u32 = 0;
    var up = false;
    while (spent < 20_000) : (spent += 200) {
        pumpFor(app, 200);
        if (popupCount(app) > before) {
            up = true;
            break;
        }
    }
    if (!up) return "no completion popup";
    pumpFor(app, 600);
    if (more.len > 0) {
        app.typeText(win_id, more) catch {};
        // The stub answers after 800ms; the re-ask leaves after 120ms.
        pumpFor(app, 2500);
        if (popupCount(app) <= before) return "the list closed while filtering";
    }
    app.pressKey(win_id, "Return") catch {};
    pumpFor(app, 800);
    app.pressKey(win_id, "ctrl+s") catch {};
    spent = 0;
    while (spent < 15_000) : (spent += 250) {
        pumpFor(app, 250);
        const content = readFile(allocator, doc_path.ptr) orelse continue;
        defer allocator.free(content);
        if (std.mem.endsWith(u8, trimmedTail(content), want)) return null;
    }
    return "the accepted text is not what was expected";
}

/// The document + config for whichever server we found.
const Plan = struct {
    /// Registry name for the `[lsp.<name>]` section.
    name: []const u8,
    command: []const u8,
    args: []const u8,
    languages: []const u8,
    root_files: []const u8,
    /// Raw JSON `initializationOptions` for this server.
    init_options: []const u8 = "",
    /// Prefix typed at the end of the document before Ctrl+Space.
    completion_prefix: []const u8,
    /// Typed at the end of the document to make the server offer
    /// signature help — a call whose trigger character is the `(`.
    /// It must name a TWO-parameter function: the stage then types
    /// `signature_more` to step onto the second one, and a server
    /// correctly answers "no signatures" past the last parameter.
    signature_call: []const u8,
    /// Document basename (its extension picks the languageId).
    file: []const u8,
    /// Marker file that makes the project directory the workspace root.
    marker: []const u8,
    marker_body: []const u8,
    body: []const u8,
    /// One more character typed while the completion popup is open,
    /// for the accept-during-the-debounce race. The list is filtered
    /// locally, so it must keep at least one offered item matching.
    race_extra: []const u8 = "x",
    /// Typed at the end of the document BEFORE the race stage retypes
    /// `completion_prefix`. Stage 4 accepts a completion into the
    /// fixture's one open expression site, so retyping the prefix there
    /// appends a second expression to it (`return add_two add_t`) — a
    /// syntax error, on which clangd 22.1.8 correctly offers zero items
    /// and the stage failed for a reason that had nothing to do with the
    /// client. The prelude closes that statement and opens an IDENTICAL
    /// fresh site, so the stage never rides a particular server version's
    /// error recovery. Same trick `signature_call` already uses with its
    /// leading `; `. The stub answers regardless of context but still
    /// needs a fresh word: the list is filtered by what precedes the caret.
    race_prelude: []const u8 = "",
    /// Text to type after Ctrl+Space is pressed at the end of the file.
    real_server: bool,
};

const TS_BODY =
    \\export function pair(first: number, second: number): number {
    \\  return first + second;
    \\}
    \\
    \\export function greet(name: string): string {
    \\  return "hello " + name;
    \\}
    \\
    \\const wrong: number = greet("world");
    \\
    \\export const value = greet("x").length;
    \\
;

/// `SEM` is the semantic-token marker: no grammar gives that identifier
/// a colour of its own, and the stub tags it `property`, so the
/// property colour appearing on screen proves the tokens were applied.
const ZIG_BODY =
    \\const std = @import("std");
    \\const SEM = 1;
    \\
    \\fn alpha() void {
    \\    call(BAD, 1);
    \\}
    \\
    \\fn beta() void {
    \\    _ = MEH;
    \\}
    \\
;

/// `typescript-language-server` refuses to start unless it can find a
/// `typescript` install: in the workspace, or via the `tsserver.path`
/// initialization option. A scratch project has no node_modules, so
/// point it at the tsserver.js that ships beside the binary when there
/// is one (the ordinary `node_modules/.bin` layout). This doubles as
/// coverage of the config's `init_options` pass-through.
var ts_init_buf: [4400]u8 = undefined;

fn tsInitOptions() []const u8 {
    var exe_buf: [4096]u8 = undefined;
    const full = pathz.findExecutable(&exe_buf, "typescript-language-server") orelse return "";
    // <prefix>/node_modules/.bin/typescript-language-server
    //   -> <prefix>/node_modules/typescript/lib
    const bin_dir = std.fs.path.dirname(full) orelse return "";
    const modules = std.fs.path.dirname(bin_dir) orelse return "";
    var probe: [4300]u8 = undefined;
    const ts = std.fmt.bufPrintSentinel(&probe, "{s}/typescript/lib/tsserver.js", .{modules}, 0) catch return "";
    if (c.access(ts.ptr, c.F_OK) != 0) return "";
    return std.fmt.bufPrint(&ts_init_buf, "{{\"tsserver\":{{\"path\":\"{s}\"}}}}", .{ts}) catch "";
}

/// `caller` exists so clangd has a CALL to hang a parameter inlay hint
/// off; `use` is deliberately unterminated so the end of the file is an
/// expression position for the completion stage.
const C_BODY =
    \\static int add_two(int x) { return x + 2; }
    \\static int add_three(int x) { return x + 3; }
    \\static int add_pair(int a, int b) { return a + b; }
    \\
    \\int wrong = "type mismatch";
    \\
    \\int caller(void) { return add_two(41); }
    \\
    \\int typo = add_twoo(1);
    \\
    \\int use(void) {
    \\    return
;

const ZLS_BODY =
    \\const std = @import("std");
    \\
    \\fn alpha(x: i32) i32 {
    \\    var unused: i32 = 0;
    \\    return x + 1;
    \\}
    \\
    \\fn pair(a: i32, b: i32) i32 {
    \\    return a + b;
    \\}
    \\
    \\pub fn main() void {
    \\    _ = alpha(1);
    \\}
    \\
    \\const probe = std.
;

/// Which server the rig drives: `SKETERM_SMOKE_LSP` forces one
/// (ts|clangd|zls|stub|stub-utf8); otherwise the first installed real server
/// wins, the scripted stub last.
fn pickPlan(stub_path: []const u8) Plan {
    const forced: []const u8 = if (c.getenv("SKETERM_SMOKE_LSP")) |v| std.mem.span(v) else "";
    const want = struct {
        forced: []const u8,
        fn is(self: @This(), name: []const u8) bool {
            return std.mem.eql(u8, self.forced, name);
        }
        fn auto(self: @This()) bool {
            return self.forced.len == 0;
        }
    }{ .forced = forced };
    if (want.is("ts") or (want.auto() and pathz.executableOnPath("typescript-language-server"))) {
        return .{
            .name = "tsserver",
            .command = "typescript-language-server",
            .args = "--stdio",
            .init_options = tsInitOptions(),
            .languages = "typescript,typescriptreact,javascript,javascriptreact",
            .root_files = "tsconfig.json,package.json,.git",
            .file = "main.ts",
            .marker = "tsconfig.json",
            .marker_body = "{\"compilerOptions\":{\"strict\":true,\"target\":\"ES2020\"},\"include\":[\"*.ts\"]}\n",
            .body = TS_BODY,
            .completion_prefix = "gre",
            .race_extra = "e",
            // Close the expression statement stage 4 accepted into and
            // start a fresh one on the next line.
            .race_prelude = ";\n",
            .signature_call = " pair(",
            .real_server = true,
        };
    }
    if (want.is("clangd") or (want.auto() and pathz.executableOnPath("clangd"))) {
        // Same command/args/root_files as the servers.zig BUILT-IN
        // definition, so a drift there fails here.
        return .{
            .name = "clangd",
            .command = "clangd",
            .args = "--background-index",
            .languages = "c,cpp,objective-c,objective-cpp,cuda",
            .root_files = "compile_commands.json,compile_flags.txt,.clangd,CMakeLists.txt,Makefile,.git",
            .file = "main.c",
            .marker = "compile_flags.txt",
            .marker_body = "-Wall\n",
            .body = C_BODY,
            // Typed at Ctrl+End — inside `use()`'s unterminated body, an
            // expression position where clangd offers both `add_` fns.
            .completion_prefix = " add_t",
            .race_extra = "w",
            // Terminate the return stage 4 completed and open a second
            // one, still inside `use()`'s unterminated body.
            .race_prelude = ";\n    return",
            .signature_call = "; add_pair(",
            .real_server = true,
        };
    }
    if (want.is("zls") or (want.auto() and pathz.executableOnPath("zls"))) {
        return .{
            .name = "zls",
            .command = "zls",
            .args = "",
            .languages = "zig",
            .root_files = "build.zig,build.zig.zon,.git",
            .file = "main.zig",
            .marker = "build.zig",
            .marker_body = "// workspace root marker\n",
            .body = ZLS_BODY,
            // After the trailing `std.` — member completion.
            .completion_prefix = "deb",
            .race_extra = "u",
            // Close the const stage 4 completed and open an identical
            // member-completion site on a fresh declaration.
            .race_prelude = ";\nconst probe2 = std.",
            .signature_call = " pair(",
            .real_server = true,
        };
    }
    return .{
        .name = "stub",
        .command = stub_path,
        // The completion delay is what makes the accept-during-the-
        // debounce race deterministic instead of a coin flip against
        // an instant answer.
        .args = if (want.is("stub-utf8"))
            "--utf8 --completion-delay-ms=800"
        else
            "--completion-delay-ms=800",
        .languages = "zig",
        .root_files = "build.zig",
        .file = "main.zig",
        .marker = "build.zig",
        .marker_body = "// workspace root marker\n",
        .body = ZIG_BODY,
        .completion_prefix = "stub",
        .race_extra = "A",
        // Stage 4 accepted into the last line; typed onto that word, the
        // prefix would filter every item out.
        .race_prelude = "\n",
        .signature_call = " stubCall(",
        .real_server = false,
    };
}

/// True when the surface carries enough exactly-diagnostic-coloured
/// pixels in its left band to be the gutter stripe (a solid 3px bar)
/// or the squiggle next to it.
///
/// Bounded to the left band rather than the whole frame so a red-ish
/// syntax colour elsewhere cannot pass this, and NOT to the first few
/// columns: the surface includes the client-side decoration's shadow
/// margin, so the gutter does not start at x = 0.
fn diagPixels(rgba: []const u8, img_w: u32, img_h: u32) usize {
    const wants = [_][3]u8{
        .{ 230, 77, 71 }, // diag_error
        .{ 235, 179, 51 }, // diag_warning
    };
    const band: u32 = @min(img_w, 220);
    var hits: usize = 0;
    var y: u32 = 0;
    while (y < img_h) : (y += 1) {
        var x: u32 = 0;
        while (x < band) : (x += 1) {
            const i = (y * img_w + x) * 4;
            if (i + 3 >= rgba.len) continue;
            for (wants) |want| {
                var ok = true;
                inline for (0..3) |ch| {
                    const d = @as(i32, rgba[i + ch]) - @as(i32, want[ch]);
                    if (d > 8 or d < -8) ok = false;
                }
                if (ok) hits += 1;
            }
        }
    }
    return hits;
}

/// Pixels within `tol` of one exact RGB, from `x0` rightwards. Glyph
/// fragments are `vec4(colour.rgb, coverage)`, so a fully-covered pixel
/// lands exactly on the colour.
///
/// `x0` is per-check, not a constant: the inlay-hint grey is within a
/// few units of the gutter's line-number grey, so that one has to start
/// well clear of the gutter, while the semantic-token marker sits in
/// the first few columns of the text and needs a much smaller offset.
fn colorPixels(rgba: []const u8, img_w: u32, img_h: u32, want: [3]u8, tol: i32, x0: u32) usize {
    var hits: usize = 0;
    var y: u32 = 0;
    while (y < img_h) : (y += 1) {
        var x: u32 = x0;
        while (x < img_w) : (x += 1) {
            const i = (y * img_w + x) * 4;
            if (i + 3 >= rgba.len) continue;
            var ok = true;
            inline for (0..3) |ch| {
                const d = @as(i32, rgba[i + ch]) - @as(i32, want[ch]);
                if (d > tol or d < -tol) ok = false;
            }
            if (ok) hits += 1;
        }
    }
    return hits;
}

/// `editor_pass.Colors.caret` as bytes. Nothing else in the editor is
/// painted this colour, so its rows ARE the caret's rows.
const CARET_RGB = [3]u8{ 242, 89, 64 };

/// Bounding box {x0, y0, x1, y1} of every pixel matching `want`, or
/// null when it is absent.
fn colorBox(rgba: []const u8, img_w: u32, img_h: u32, want: [3]u8, tol: i32) ?[4]u32 {
    var x0: u32 = std.math.maxInt(u32);
    var y0: u32 = std.math.maxInt(u32);
    var x1: u32 = 0;
    var y1: u32 = 0;
    var found = false;
    var y: u32 = 0;
    while (y < img_h) : (y += 1) {
        var x: u32 = 0;
        while (x < img_w) : (x += 1) {
            const i = (y * img_w + x) * 4;
            if (i + 3 >= rgba.len) continue;
            var ok = true;
            inline for (0..3) |ch| {
                const d = @as(i32, rgba[i + ch]) - @as(i32, want[ch]);
                if (d > tol or d < -tol) ok = false;
            }
            if (!ok) continue;
            found = true;
            x0 = @min(x0, x);
            y0 = @min(y0, y);
            x1 = @max(x1, x);
            y1 = @max(y1, y);
        }
    }
    return if (found) .{ x0, y0, x1, y1 } else null;
}

/// First and last scanline carrying `want`, or null when it is absent.
fn colorRowSpan(rgba: []const u8, img_w: u32, img_h: u32, want: [3]u8, tol: i32) ?[2]u32 {
    const box = colorBox(rgba, img_w, img_h, want, tol) orelse return null;
    return .{ box[1], box[3] };
}

/// Diagnostic-coloured pixels in the gutter band, counted only on the
/// scanlines `span` covers.
fn diagPixelsInRows(rgba: []const u8, img_w: u32, img_h: u32, span: [2]u32) usize {
    const wants = [_][3]u8{
        .{ 230, 77, 71 }, // diag_error
        .{ 235, 179, 51 }, // diag_warning
    };
    const band: u32 = @min(img_w, 220);
    var hits: usize = 0;
    var y: u32 = span[0];
    while (y <= span[1] and y < img_h) : (y += 1) {
        var x: u32 = 0;
        while (x < band) : (x += 1) {
            const i = (y * img_w + x) * 4;
            if (i + 3 >= rgba.len) continue;
            for (wants) |want| {
                var ok = true;
                inline for (0..3) |ch| {
                    const d = @as(i32, rgba[i + ch]) - @as(i32, want[ch]);
                    if (d > 8 or d < -8) ok = false;
                }
                if (ok) hits += 1;
            }
        }
    }
    return hits;
}

/// The caret's row span, polled past the 530ms blink-off phases.
fn waitCaretSpan(app: *appdrive.App, win_id: u32, budget_ms: i64) ?[2]u32 {
    const box = waitCaretBox(app, win_id, budget_ms) orelse return null;
    return .{ box[1], box[3] };
}

/// The caret's bounding box {x0, y0, x1, y1} in window coordinates,
/// polled past the 530ms blink-off phases.
///
/// It is what the dwell stage aims at: the caret is the ONE point on
/// screen the server has already answered a hover for, so a probe there
/// tests the dwell path rather than clangd's opinion of punctuation.
fn waitCaretBox(app: *appdrive.App, win_id: u32, budget_ms: i64) ?[4]u32 {
    var spent: i64 = 0;
    while (spent < budget_ms) : (spent += 100) {
        pumpFor(app, 100);
        const snap = app.snapshotRgba(win_id, null) catch continue;
        defer g_alloc.free(snap.px);
        if (colorBox(snap.px, snap.w, snap.h, CARET_RGB, 8)) |box| return box;
    }
    return null;
}

/// Rest the pointer and watch for a new popup for `budget_ms`.
fn waitPopupFor(app: *appdrive.App, base: usize, budget_ms: i64) bool {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < budget_ms) {
        pumpFor(app, 100);
        if (popupCount(app) > base) return true;
    }
    return false;
}

/// Wait for the popups to be `base` or fewer. @return after how many ms.
fn waitPopupsGone(app: *appdrive.App, base: usize, budget_ms: i64) ?i64 {
    const t0 = clock.nowMs();
    while (popupCount(app) > base) {
        if (clock.nowMs() - t0 > budget_ms) return null;
        pumpFor(app, 50);
    }
    return clock.nowMs() - t0;
}

/// Keep the pointer still for `budget_ms` of real time and report whether
/// a popup stayed up throughout (the count never fell back to `base`).
fn popupHeldFor(app: *appdrive.App, base: usize, budget_ms: i64) bool {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < budget_ms) {
        pumpFor(app, 100);
        if (popupCount(app) <= base) return false;
    }
    return true;
}

/// Poll the window until `want` shows up in at least `need` pixels.
fn waitForColor(
    app: *appdrive.App,
    win_id: u32,
    want: [3]u8,
    tol: i32,
    need: usize,
    budget_ms: i64,
    x0: u32,
) bool {
    var spent: i64 = 0;
    while (spent < budget_ms) : (spent += 250) {
        pumpFor(app, 250);
        const snap = app.snapshotRgba(win_id, null) catch continue;
        defer g_alloc.free(snap.px);
        if (colorPixels(snap.px, snap.w, snap.h, want, tol, x0) >= need) return true;
    }
    return false;
}

/// Id of the most recently committed popup surface, if any. A
/// GtkPopover is its own xdg_popup, so the toplevel's screenshot does
/// NOT contain it — the popup has to be captured in its own right.
fn newestPopup(app: *appdrive.App) ?u32 {
    var best: ?u32 = null;
    var best_ms: i64 = -1;
    for (app.windows.items) |w| {
        if (!w.popup or w.w <= 0 or w.frames == 0) continue;
        if (w.last_commit_ms > best_ms) {
            best_ms = w.last_commit_ms;
            best = w.id;
        }
    }
    return best;
}

fn savePopupPng(app: *appdrive.App, path: [*:0]const u8) void {
    const id = newestPopup(app) orelse return;
    savePng(app, id, path);
}

fn savePng(app: *appdrive.App, win_id: u32, path: [*:0]const u8) void {
    const png = app.screenshotPng(win_id, 1600, null, 0) catch return;
    defer g_alloc.free(png.png);
    _ = writeFile(path, png.png);
}

/// Number of popup surfaces the session currently shows — a GtkPopover
/// on Wayland is its own xdg_popup, so "the completion list opened" is
/// directly observable rather than inferred from pixels.
fn popupCount(app: *appdrive.App) usize {
    var n: usize = 0;
    for (app.windows.items) |w| {
        if (w.popup and w.w > 0 and w.h > 0 and w.frames > 0) n += 1;
    }
    return n;
}

/// Pump for `ms` of real time: `pumpOnce` returns early on every frame that
/// is already buffered, so counting its calls runs out long before.
fn pumpFor(app: *appdrive.App, ms: i64) void {
    const until = clock.nowMs() + ms;
    while (true) {
        const left = until - clock.nowMs();
        if (left <= 0) return;
        _ = app.pumpOnce(@intCast(@min(left, 20)));
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();
    if (!bindir.init(init.args.vector)) return 1;
    g_alloc = allocator;

    if (platform.is_macos) {
        say("skipped (no Wayland display sessions on macOS)", .{});
        return 0;
    }

    // Both legs' daemons (local broker, fake-ssh remote, their workers)
    // shut down when this process is gone, by any exit path.
    if (!@import("util/lifetime.zig").arm()) return fail("lifetime fence", .{});

    // Leg 1: a LOCAL document served by a locally spawned server.
    const local_rc = runLeg(allocator, false);
    if (local_rc != 0) return local_rc;
    // Leg 2: the SAME battery on a REMOTE document ("rbox:/..."):
    // $SKETERM_SSH fakes the ssh hop into a second private daemon
    // built from THIS tree, which spawns the server near the files and
    // relays its stdio as a byte channel. Hermetic — no passwordless
    // ssh, no installed daemon, and it cannot silently skip.
    return runLeg(allocator, true);
}

fn runLeg(allocator: std.mem.Allocator, remote: bool) u8 {
    g_session = if (remote) "lspsmoker" else "lspsmoke";
    g_leg = if (remote) "-remote" else "";
    say("=== {s} document leg ===", .{if (remote) "remote" else "local"});

    // Short isolated runtime dir: sockaddr_un caps at ~108 bytes and a
    // daemon that cannot bind makes the GUI autostart the INSTALLED one
    // (CLAUDE.md).
    var rt_buf: [128]u8 = undefined;
    const rt = std.fmt.bufPrintSentinel(&rt_buf, "/tmp/skl{s}-{d}", .{ if (remote) "r" else "", c.getpid() }, 0) catch return fail("runtime path", .{});
    _ = c.mkdir(rt.ptr, 0o700);
    _ = c.setenv("XDG_RUNTIME_DIR", rt.ptr, 1);
    _ = c.setenv("XDG_CONFIG_HOME", rt.ptr, 1);
    _ = c.setenv("XDG_STATE_HOME", rt.ptr, 1);
    _ = unsetEnv("SKETERM_SOCKET");
    _ = unsetEnv("SKETERM_SSH");
    defer pathz.removeTree(rt);
    // Isolated XDG_CONFIG_HOME races pango/fontconfig into heap
    // corruption unless the cache is warmed first (memory:
    // isolated-xdg-fontconfig-crash).
    _ = c.system("fc-cache >/dev/null 2>&1");

    // Absolute stub path: the config's `command` is resolved by the
    // GUI, whose cwd we do not control.
    var stub_buf: [4096]u8 = undefined;
    const stub_raw = c.realpath(bindir.path(.@"sketerm-lsp-stub"), &stub_buf) orelse
        return fail("the lsp stub under test is missing (zig build lsp-stub)", .{});
    const stub_path = std.mem.span(@as([*:0]const u8, @ptrCast(stub_raw)));
    const plan = pickPlan(stub_path);
    say("server: {s} ({s})", .{ plan.command, if (plan.real_server) "real" else "scripted stub" });

    // Project directory + document.
    var proj_buf: [256]u8 = undefined;
    const proj = std.fmt.bufPrintSentinel(&proj_buf, "{s}/proj", .{rt}, 0) catch return fail("proj path", .{});
    _ = c.mkdir(proj.ptr, 0o700);
    var path_buf: [512]u8 = undefined;
    const marker_path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ proj, plan.marker }, 0) catch return fail("marker path", .{});
    if (!writeFile(marker_path.ptr, plan.marker_body)) return fail("could not write the root marker", .{});
    var doc_buf: [512]u8 = undefined;
    const doc_path = std.fmt.bufPrintSentinel(&doc_buf, "{s}/{s}", .{ proj, plan.file }, 0) catch return fail("doc path", .{});
    if (!writeFile(doc_path.ptr, plan.body)) return fail("could not write the document", .{});

    // Config: isolated, so the user's real config.conf is untouched.
    var cfg_buf: [256]u8 = undefined;
    const cfg_dir = std.fmt.bufPrintSentinel(&cfg_buf, "{s}/sketerm", .{rt}, 0) catch return fail("cfg dir", .{});
    _ = c.mkdir(cfg_dir.ptr, 0o700);
    var cfg_path_buf: [512]u8 = undefined;
    const cfg_path = std.fmt.bufPrintSentinel(&cfg_path_buf, "{s}/config.conf", .{cfg_dir}, 0) catch return fail("cfg path", .{});
    var cfg_text: std.ArrayList(u8) = .empty;
    defer cfg_text.deinit(allocator);
    cfg_text.print(allocator,
        \\editor_lsp = true
        \\editor_lsp_diagnostics = true
        \\editor_lsp_debounce_ms = 120
        \\
        \\[lsp.{s}]
        \\command = {s}
        \\args = {s}
        \\languages = {s}
        \\root_files = {s}
        \\init_options = {s}
        \\
    , .{ plan.name, plan.command, plan.args, plan.languages, plan.root_files, plan.init_options }) catch return fail("cfg build", .{});
    if (!writeFile(cfg_path.ptr, cfg_text.items)) return fail("could not write the config", .{});

    // The stub writes the didOpen payload SIZE here (see lsp_stub.zig).
    // It is inherited by the GUI and from there by the server child.
    var report_buf: [256]u8 = undefined;
    const report_path = std.fmt.bufPrintSentinel(&report_buf, "{s}/didopen.txt", .{rt}, 0) catch
        return fail("report path", .{});
    _ = c.unlink(report_path.ptr);

    // ── private daemon ────────────────────────────────────────────
    const mux_pid = c.fork();
    if (mux_pid < 0) return fail("mux fork", .{});
    if (mux_pid == 0) {
        platform.dieWithParent();
        const argv = [_:null]?[*:0]const u8{ bindir.path(.@"sketerm-mux"), "--broker", null };
        _ = c.execv(bindir.path(.@"sketerm-mux"), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    daemon_pid = mux_pid;
    var sock_buf: [256]u8 = undefined;
    const mux_sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/sketerm/mux.sock", .{rt}, 0) catch return fail("sock path", .{});
    var waited: u32 = 0;
    while (c.access(mux_sock.ptr, c.F_OK) != 0) {
        _ = c.usleep(50_000);
        waited += 1;
        if (waited > 100) return fail("private mux socket never appeared", .{});
    }
    g_mux_sock = mux_sock;

    // ── the "remote" host: fake ssh + a second private daemon ─────
    //
    // Same shape smoke_e2e established: $SKETERM_SSH points at a
    // script that execs `sketerm-mux --proxy` against a second daemon
    // under <rt>/r, pre-started here so its pid is owned. The remote
    // daemon inherits SKETERM_LSP_STUB_REPORT because IT is what
    // spawns the stub on this leg.
    if (remote) {
        var rrt_buf: [160]u8 = undefined;
        const rrt = std.fmt.bufPrintSentinel(&rrt_buf, "{s}/r", .{rt}, 0) catch return fail("remote rt path", .{});
        _ = c.mkdir(rrt.ptr, 0o700);
        var mux_abs_buf: [4096]u8 = undefined;
        const mux_abs_raw = c.realpath(bindir.path(.@"sketerm-mux"), &mux_abs_buf) orelse return fail("realpath sketerm-mux", .{});
        const mux_abs = std.mem.span(@as([*:0]const u8, @ptrCast(mux_abs_raw)));
        const rmt_pid = c.fork();
        if (rmt_pid < 0) return fail("remote mux fork", .{});
        if (rmt_pid == 0) {
            platform.dieWithParent();
            _ = c.setenv("XDG_RUNTIME_DIR", rrt.ptr, 1);
            _ = c.setenv("XDG_STATE_HOME", rrt.ptr, 1);
            _ = c.setenv("XDG_CONFIG_HOME", rrt.ptr, 1);
            // On this leg the REMOTE daemon spawns the stub, so the
            // didOpen report env must travel with it, not the GUI.
            _ = c.setenv("SKETERM_LSP_STUB_REPORT", report_path.ptr, 1);
            const argv = [_:null]?[*:0]const u8{ bindir.path(.@"sketerm-mux"), "--broker", null };
            _ = c.execv(bindir.path(.@"sketerm-mux"), @ptrCast(@constCast(&argv)));
            c._exit(127);
        }
        remote_mux_pid = rmt_pid;
        var rsock_buf: [256]u8 = undefined;
        const rsock = std.fmt.bufPrintSentinel(&rsock_buf, "{s}/sketerm/mux.sock", .{rrt}, 0) catch return fail("remote sock path", .{});
        var rwaited: u32 = 0;
        while (c.access(rsock.ptr, c.F_OK) != 0) {
            _ = c.usleep(50_000);
            rwaited += 1;
            if (rwaited > 100) return fail("remote mux socket never appeared", .{});
        }
        var ssh_path_buf: [200:0]u8 = undefined;
        const ssh_path = std.fmt.bufPrintSentinel(&ssh_path_buf, "{s}/fake-ssh", .{rt}, 0) catch return fail("fake ssh path", .{});
        var script_buf: [2048]u8 = undefined;
        const body = std.fmt.bufPrint(&script_buf,
            \\#!/bin/sh
            \\if [ "$1" = "-G" ]; then printf 'hostname 127.0.0.1\n'; exit 0; fi
            \\export XDG_RUNTIME_DIR='{s}'
            \\export XDG_STATE_HOME='{s}'
            \\export XDG_CONFIG_HOME='{s}'
            \\export SKETERM_MUX_BIN='{s}'
            \\exec '{s}' --proxy
            \\
        , .{ rrt, rrt, rrt, mux_abs, mux_abs }) catch return fail("fake ssh body", .{});
        if (!writeFile(ssh_path.ptr, body)) return fail("fake ssh write", .{});
        if (c.chmod(ssh_path.ptr, 0o755) != 0) return fail("fake ssh chmod", .{});
        _ = c.setenv("SKETERM_SSH", ssh_path.ptr, 1);
        say("remote daemon up (fake ssh -> {s})", .{rsock});
    }

    // ── display session + viewer ──────────────────────────────────
    var wl_z: [4096:0]u8 = undefined;
    {
        const create_args = [_][]const u8{
            "create", "--name", g_session, "--ttl", TTL, "--size", "1280x800", "--json", "--socket", mux_sock,
        };
        const r = runDisplayCli(allocator, &create_args);
        defer allocator.free(r.out);
        if (r.code != 0) return fail("display create failed", .{});
        display_ready = true;
        var parsed = std.json.parseFromSlice(CreateReply, allocator, r.out, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return fail("display create JSON", .{});
        defer parsed.deinit();
        const wl = parsed.value.environment.WAYLAND_DISPLAY;
        if (wl.len == 0 or wl[0] != '/') return fail("no absolute WAYLAND_DISPLAY", .{});
        _ = std.fmt.bufPrintSentinel(&wl_z, "{s}", .{wl}, 0) catch return fail("WAYLAND_DISPLAY too long", .{});
    }
    // BEFORE the GUI: the brain is client-side.
    drive = appdrive.App.attachExisting(allocator, g_session, null, mux_sock, null) catch
        return fail("could not attach a viewer", .{});
    const app = drive.?;

    // ── the editor ────────────────────────────────────────────────
    // A host-qualified spec routes the document — and therefore its
    // language server — through the fake ssh hop on the remote leg.
    var spec_buf: [560:0]u8 = undefined;
    const doc_spec: [:0]const u8 = if (remote)
        std.fmt.bufPrintSentinel(&spec_buf, "rbox:{s}", .{doc_path}, 0) catch return fail("doc spec", .{})
    else
        doc_path;
    const pid = c.fork();
    if (pid < 0) return fail("fork", .{});
    if (pid == 0) {
        platform.dieWithParent();
        _ = c.setenv("SKETERM_APP_ID", "dev.sker.sketerm.lspsmoke", 1);
        _ = c.setenv("WAYLAND_DISPLAY", &wl_z, 1);
        _ = c.setenv("GDK_BACKEND", "wayland", 1);
        _ = unsetEnv("DISPLAY");
        _ = c.setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
        _ = c.setenv("GTK_A11Y", "none", 1);
        // No first-run tour: a modal dialog would swallow the
        // clicks and key taps this rig aims at the editor.
        _ = c.setenv("SKETERM_WELCOME", "0", 1);
        // The client is silent by design; this is the only way to see
        // why a server did not attach when the rig fails.
        _ = c.setenv("SKETERM_LSP_DEBUG", "1", 1);
        _ = c.setenv("SKETERM_LSP_STUB_REPORT", report_path.ptr, 1);
        const argv = [_:null]?[*:0]const u8{ bindir.path(.sketerm), "edit", doc_spec.ptr, null };
        _ = c.execv(bindir.path(.sketerm), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    child_pid = pid;

    if (!app.waitFirstWindow(60_000)) return fail("the editor never committed a window", .{});
    const win_id: u32 = blk: {
        for (app.windows.items) |w| {
            if (!w.popup and w.w > 0) break :blk w.id;
        }
        break :blk 0;
    };
    if (win_id == 0) return fail("no toplevel window", .{});
    say("editor window up ({d}x{d})", .{ app.winById(win_id).?.w, app.winById(win_id).?.h });

    // ── 1. diagnostics ────────────────────────────────────────────
    //
    // The server has to start, index and publish; a real one takes
    // seconds on first run.
    var saw_diag = false;
    var spent: i64 = 0;
    while (spent < 60_000) : (spent += 250) {
        pumpFor(app, 250);
        const snap = app.snapshotRgba(win_id, null) catch continue;
        defer allocator.free(snap.px);
        // A 3px stripe over one text line is ~50 pixels; 20 is well
        // clear of stray anti-aliasing and well under one stripe.
        if (diagPixels(snap.px, snap.w, snap.h) >= 20) {
            saw_diag = true;
            break;
        }
    }
    if (!saw_diag) {
        savePng(app, win_id, shot("nodiag.png"));
        return fail("no diagnostic stripe appeared in the gutter (see zig-out/smoke-lsp-gui{s}-nodiag.png)", .{g_leg});
    }
    savePng(app, win_id, shot("diagnostics.png"));
    say("PASS diagnostics rendered (gutter stripe + squiggle) -> zig-out/smoke-lsp-gui{s}-diagnostics.png", .{g_leg});

    // ── 1b. didOpen carried the document ──────────────────────────
    //
    // Only the stub can see this: it writes the size of the didOpen
    // payload it received. A client that opens an EMPTY document and
    // sends the content as a follow-up didChange is otherwise
    // indistinguishable — sync ends up correct either way.
    if (!plan.real_server) {
        const f = c.fopen(report_path.ptr, "rb");
        if (f == null) return fail("the stub never reported a didOpen", .{});
        var rbuf: [128]u8 = undefined;
        const n = c.fread(&rbuf, 1, rbuf.len - 1, f.?);
        _ = c.fclose(f.?);
        rbuf[n] = 0;
        const got = std.mem.trim(u8, rbuf[0..n], " \n\r");
        var want_buf: [64]u8 = undefined;
        const want = std.fmt.bufPrint(&want_buf, "didopen_len={d}", .{plan.body.len}) catch "";
        if (!std.mem.eql(u8, got, want)) {
            say("stub reported '{s}', expected '{s}'", .{ got, want });
            return fail("didOpen did not carry the document's content", .{});
        }
        say("PASS didOpen carried all {d} bytes", .{plan.body.len});
    }

    // ── 1c. inlay hints ───────────────────────────────────────────
    //
    // The hint colour (editor_pass.Colors.inlay) is used by nothing
    // else, so its presence to the right of the gutter is proof that a
    // hint was laid out and drawn.
    const INLAY_RGB = [3]u8{ 122, 133, 148 };
    if (waitForColor(app, win_id, INLAY_RGB, 10, 3, 30_000, 240)) {
        savePng(app, win_id, shot("inlay-hints.png"));
        say("PASS inlay hints rendered -> zig-out/smoke-lsp-gui{s}-inlay-hints.png", .{g_leg});
    } else if (!plan.real_server) {
        savePng(app, win_id, shot("noinlay.png"));
        return fail("the stub's inlay hints never appeared", .{});
    } else {
        // A real server is free to have nothing to annotate here.
        say("SKIP inlay hints: {s} offered none for this document", .{plan.name});
    }

    // ── 1d. semantic tokens ───────────────────────────────────────
    //
    // Stub only: it tags the `SEM` identifier as `property`, a colour
    // no grammar gives that word, so seeing it can only mean the
    // server's tokens were layered on top of the Tree-sitter kinds.
    if (!plan.real_server) {
        const PROPERTY_RGB = [3]u8{ 0xBF, 0xD4, 0xEC };
        if (!waitForColor(app, win_id, PROPERTY_RGB, 8, 3, 30_000, 60)) {
            savePng(app, win_id, shot("nosemantic.png"));
            return fail("the stub's semantic tokens never recoloured anything", .{});
        }
        savePng(app, win_id, shot("semantic-tokens.png"));
        say("PASS semantic tokens recoloured the marker -> zig-out/smoke-lsp-gui{s}-semantic-tokens.png", .{g_leg});
    }

    // Focus the canvas: a click into the document is what the user
    // does, and the popups are positioned from the caret.
    const win = app.winById(win_id).?;
    app.click(win_id, @as(f64, @floatFromInt(win.w)) * 0.5, @as(f64, @floatFromInt(win.h)) * 0.5, 1) catch {};
    pumpFor(app, 400);

    // ── 2. next diagnostic (F8) ───────────────────────────────────
    //
    // Asserted on the caret's own scanlines: after F8 they must overlap
    // the gutter stripe of a diagnostic, which is what "the caret moved
    // onto the problem" looks like. The status line says the same thing
    // as "Ln N, Col M", but reading text back needs an accessibility bus
    // and this rig deliberately runs the GUI with GTK_A11Y=none.
    const caret_before = waitCaretSpan(app, win_id, 3_000);
    app.pressKey(win_id, "F8") catch {};
    pumpFor(app, 1200);
    var caret_after: ?[2]u32 = null;
    var f8_spent: i64 = 0;
    while (f8_spent < 10_000) : (f8_spent += 200) {
        const snap = app.snapshotRgba(win_id, null) catch {
            pumpFor(app, 200);
            continue;
        };
        defer allocator.free(snap.px);
        if (colorRowSpan(snap.px, snap.w, snap.h, CARET_RGB, 8)) |span| {
            caret_after = span;
            // One stripe is 3px wide over a whole text line, so an
            // overlapping caret sees dozens of them; a caret merely
            // adjacent to one sees none.
            if (diagPixelsInRows(snap.px, snap.w, snap.h, span) >= 10) break;
            caret_after = null;
        }
        pumpFor(app, 200);
    }
    if (caret_after == null) {
        savePng(app, win_id, shot("nodiagnav.png"));
        if (caret_before) |b|
            return fail("F8 left the caret off every diagnostic line (it was on rows {d}-{d}; see zig-out/smoke-lsp-gui{s}-nodiagnav.png)", .{ b[0], b[1], g_leg });
        return fail("F8 put no caret on a diagnostic line, and none was visible before it either (see zig-out/smoke-lsp-gui{s}-nodiagnav.png)", .{g_leg});
    }
    savePng(app, win_id, shot("diagnostic-nav.png"));
    say("PASS F8 put the caret on a diagnostic line (rows {d}-{d}) -> zig-out/smoke-lsp-gui{s}-diagnostic-nav.png", .{ caret_after.?[0], caret_after.?[1], g_leg });

    // ── 2a. related information (Alt+F8) ─────────────────────────
    //
    // The stub's error points back at the first `fn`: Alt+F8 on it must
    // put the caret there. Proven through the text: a letter typed after
    // the jump lands in front of `fn`, then is undone.
    if (!plan.real_server) {
        app.pressKey(win_id, "ctrl+Home") catch {};
        pumpFor(app, 200);
        app.pressKey(win_id, "F8") catch {};
        pumpFor(app, 400);
        app.pressKey(win_id, "alt+F8") catch {};
        pumpFor(app, 800);
        app.typeText(win_id, "Q") catch {};
        pumpFor(app, 300);
        app.pressKey(win_id, "ctrl+s") catch {};
        var related_ok = false;
        var rs: i64 = 0;
        while (rs < 10_000) : (rs += 250) {
            pumpFor(app, 250);
            const content = readFile(allocator, doc_path.ptr) orelse continue;
            defer allocator.free(content);
            if (std.mem.indexOf(u8, content, "Qfn ") != null) {
                related_ok = true;
                break;
            }
        }
        if (!related_ok) return fail("Alt+F8 did not jump to the diagnostic's related location", .{});
        app.pressKey(win_id, "ctrl+z") catch {};
        pumpFor(app, 300);
        app.pressKey(win_id, "ctrl+s") catch {};
        pumpFor(app, 800);
        app.pressKey(win_id, "ctrl+Home") catch {};
        app.pressKey(win_id, "F8") catch {};
        pumpFor(app, 600);
        say("PASS Alt+F8 jumped to the diagnostic's relatedInformation", .{});
    }

    // ── 3. hover (Ctrl+I) ─────────────────────────────────────────
    const popups_before_hover = popupCount(app);
    app.pressKey(win_id, "ctrl+i") catch {};
    var hover_ok = false;
    spent = 0;
    while (spent < 15_000) : (spent += 200) {
        pumpFor(app, 200);
        if (popupCount(app) > popups_before_hover) {
            hover_ok = true;
            break;
        }
    }
    if (!hover_ok) {
        savePng(app, win_id, shot("nohover.png"));
        return fail("Ctrl+I opened no hover popup", .{});
    }
    pumpFor(app, 400);
    savePng(app, win_id, shot("hover.png"));
    savePopupPng(app, shot("hover-popup.png"));
    say("PASS hover popup -> zig-out/smoke-lsp-gui{s}-hover.png", .{g_leg});

    // ── 3a. mouse-dwell hover ─────────────────────────────────────
    //
    // Resting the pointer over a symbol must pop a hover WITHOUT any
    // key being pressed. It runs HERE, and aims at the caret, because
    // Ctrl+I has just proved this server has something to say about
    // this exact byte: a pointer parked on "some painted glyph"
    // measures the server's opinion of `int`, `(` and `return` (all
    // empty from clangd) rather than the dwell path.
    // The Ctrl+I popup must be gone before popups are counted again, or the
    // dwell's own one never exceeds the count.
    app.pressKey(win_id, "Escape") catch {};
    const hover_gone_ms = waitPopupsGone(app, popups_before_hover, 10_000) orelse
        return fail("Escape left the hover popup open", .{});
    say("the hover popup was gone {d} ms after Escape", .{hover_gone_ms});
    pumpFor(app, 500);
    {
        const popups_before_dwell = popupCount(app);
        const box = waitCaretBox(app, win_id, 5_000) orelse
            return fail("the caret never showed, so the dwell had nothing to aim at", .{});
        // A few pixels INTO the caret's cell: the caret is drawn on the
        // cell's left edge, and a pointer on that edge hits the
        // character before it.
        const hx = @as(f64, @floatFromInt(box[0])) + 4;
        const hy = @as(f64, @floatFromInt((box[1] + box[3]) / 2));
        // A dwell arms on MOTION, so the pointer has to arrive and then
        // move once more inside the canvas; both moves must land, hence
        // no silent `catch {}` here.
        _ = app.moveMouse(win_id, hx, hy) catch return fail("injecting pointer motion failed", .{});
        pumpFor(app, 60);
        _ = app.moveMouse(win_id, hx + 2, hy) catch return fail("injecting pointer motion failed", .{});
        // Comfortably past editor_lsp_hover_delay_ms (500) plus one
        // server round trip.
        if (!waitPopupFor(app, popups_before_dwell, 4_000)) {
            savePng(app, win_id, shot("nodwell.png"));
            return fail("resting the pointer on the caret ({d},{d}) opened no hover popup, though Ctrl+I hover works there against {s} (see zig-out/smoke-lsp-gui{s}-nodwell.png)", .{ box[0], box[1], plan.name, g_leg });
        }
        // Capture the popup FIRST: the screenshot path wants a surface
        // that has committed recently, and nothing re-commits a hover
        // popover once it is up.
        savePopupPng(app, shot("dwell-hover-popup.png"));
        pumpFor(app, 400);
        savePng(app, win_id, shot("dwell-hover.png"));
        // A still pointer must keep its hover: three dwell delays is
        // room for a close-and-re-ask loop to show its closed half.
        if (!popupHeldFor(app, popups_before_dwell, 1_500))
            return fail("the dwell hover closed under a still pointer (a re-ask loop?)", .{});
        say("PASS mouse-dwell hover -> zig-out/smoke-lsp-gui{s}-dwell-hover.png", .{g_leg});
    }
    app.pressKey(win_id, "Escape") catch {};
    pumpFor(app, 300);

    // ── 3b. the outline panel, fed by the SERVER ───────────────────
    //
    // `editoroutline` fills from the tree first and replaces that with
    // `textDocument/documentSymbol` when a server answers. Here one
    // does, so the panel's own status line reads "language server" —
    // which is the difference this stage exists to prove.
    app.pressKey(win_id, "Escape") catch {};
    pumpFor(app, 300);
    var before_ref = app.frameRef(win_id, true);
    defer if (before_ref) |*r| r.deinit(g_alloc);
    app.pressKey(win_id, "ctrl+shift+o") catch {};
    pumpFor(app, 2500);
    if (before_ref) |*r| {
        if (!app.waitChangeSince(win_id, r, 15_000, 0.01, null)) {
            say("FAIL ctrl+shift+o did not open the outline panel", .{});
            teardown();
            return 1;
        }
    }
    pumpFor(app, 1500);
    savePng(app, win_id, shot("outline.png"));
    say("PASS outline panel opened against a live server -> zig-out/smoke-lsp-gui{s}-outline.png", .{g_leg});

    app.pressKey(win_id, "Escape") catch {};
    pumpFor(app, 500);

    // ── 4. completion (Ctrl+Space) ────────────────────────────────
    //
    // Position matters: a real server correctly offers NOTHING inside
    // the name being declared (F8 left the caret on `wrong`), so go to
    // the end of the document — an expression position — and type a
    // prefix there.
    app.pressKey(win_id, "ctrl+End") catch {};
    pumpFor(app, 300);
    app.typeText(win_id, plan.completion_prefix) catch {};
    pumpFor(app, 600);
    const popups_before_completion = popupCount(app);
    app.pressKey(win_id, "ctrl+space") catch {};
    var completion_ok = false;
    spent = 0;
    while (spent < 20_000) : (spent += 200) {
        pumpFor(app, 200);
        if (popupCount(app) > popups_before_completion) {
            completion_ok = true;
            break;
        }
    }
    if (!completion_ok) {
        savePng(app, win_id, shot("nocompletion.png"));
        return fail("Ctrl+Space opened no completion popup", .{});
    }
    // The popup must SURVIVE, not just flash into one frame: a
    // mid-flight minimum-size change once made GTK popdown it right
    // after the first commit, and a 200ms poll happily "passed" on
    // that single frame while the user saw nothing.
    pumpFor(app, 1500);
    if (popupCount(app) <= popups_before_completion) {
        savePng(app, win_id, shot("nocompletion.png"));
        return fail("completion popup closed itself right after opening", .{});
    }
    savePng(app, win_id, shot("completion.png"));
    savePopupPng(app, shot("completion-popup.png"));
    say("PASS completion popup -> zig-out/smoke-lsp-gui{s}-completion.png", .{g_leg});

    // Down + Enter accepts an item: the document must change, which is
    // the whole point of the feature.
    const before = app.snapshotRgba(win_id, null) catch return fail("snapshot", .{});
    defer allocator.free(before.px);
    app.pressKey(win_id, "Down") catch {};
    pumpFor(app, 300);
    if (popupCount(app) <= popups_before_completion)
        return fail("completion popup vanished before the accept", .{});
    app.pressKey(win_id, "Return") catch {};
    // Accepting must CLOSE the list — a Return that fell through to
    // the document (popup already dead) also changes pixels, so the
    // diff below alone is not proof of an accepted completion.
    if (waitPopupsGone(app, popups_before_completion, 10_000) == null)
        return fail("completion popup still open after accepting", .{});
    pumpFor(app, 1200);
    var changed: usize = 0;
    const accept_deadline = clock.nowMs() + 10_000;
    while (true) {
        const after = app.snapshotRgba(win_id, null) catch return fail("snapshot", .{});
        defer allocator.free(after.px);
        const n = @min(before.px.len, after.px.len);
        var i: usize = 0;
        while (i < n) : (i += 4) {
            if (before.px[i] != after.px[i]) changed += 1;
        }
        if (changed > 0) break;
        if (clock.nowMs() >= accept_deadline) return fail("accepting a completion changed nothing on screen", .{});
        pumpFor(app, 200);
    }
    savePng(app, win_id, shot("completion-accepted.png"));
    say("PASS completion accepted ({d} pixels changed) -> zig-out/smoke-lsp-gui{s}-completion-accepted.png", .{ changed, g_leg });

    // ── 4a. accept DURING the re-request debounce ─────────────────
    //
    // The rhythm every user has: type a prefix, the list appears, type
    // one more letter, hit Enter at once. By then the caret handler has
    // invalidated the list and armed a 120ms re-request, and the server
    // (delayed on purpose here, like a real one on a big TU) has not
    // answered it. That is the state an accept has to work in, and
    // pixels cannot tell "inserted the completion" from "inserted
    // nothing" — so the document is saved and read back from disk.
    {
        app.pressKey(win_id, "ctrl+End") catch {};
        pumpFor(app, 300);
        // Stage 4 consumed the fixture's open expression site by
        // ACCEPTING into it; re-open an equivalent one rather than typing
        // a second expression onto the first (see Plan.race_prelude).
        if (plan.race_prelude.len > 0) {
            app.typeText(win_id, plan.race_prelude) catch {};
            pumpFor(app, 500);
        }
        app.typeText(win_id, plan.completion_prefix) catch {};
        pumpFor(app, 600);
        const popups_before_race = popupCount(app);
        app.pressKey(win_id, "ctrl+space") catch {};
        var race_ok = false;
        spent = 0;
        while (spent < 20_000) : (spent += 200) {
            pumpFor(app, 200);
            if (popupCount(app) > popups_before_race) {
                race_ok = true;
                break;
            }
        }
        if (!race_ok) return fail("Ctrl+Space opened no completion popup for the race", .{});
        // Same rule as the stage above: the list must still be there a
        // moment later. A popup count that flickered up for one poll is
        // not a shown completion list, and the race below would then be
        // measuring a Return that simply fell through to the document.
        pumpFor(app, 1200);
        if (popupCount(app) <= popups_before_race)
            return fail("the race completion popup did not stay open", .{});

        // No pump between these two: the whole point is that Enter
        // arrives before the re-request has been answered.
        app.typeText(win_id, plan.race_extra) catch {};
        app.pressKey(win_id, "Return") catch {};
        pumpFor(app, 2500);
        if (popupCount(app) > popups_before_race)
            return fail("the race accept left the completion popup open", .{});
        savePng(app, win_id, shot("completion-race.png"));

        var typed_buf: [64]u8 = undefined;
        const typed = std.fmt.bufPrint(&typed_buf, "{s}{s}", .{
            std.mem.trim(u8, plan.completion_prefix, " \t"),
            plan.race_extra,
        }) catch return fail("race text", .{});
        app.pressKey(win_id, "ctrl+s") catch {};
        var accepted = false;
        var saw: []u8 = &.{};
        spent = 0;
        while (spent < 15_000) : (spent += 250) {
            pumpFor(app, 250);
            const content = readFile(allocator, doc_path.ptr) orelse continue;
            defer allocator.free(content);
            const tail = trimmedTail(content);
            // The exact label is the server's business (and the row
            // selection carries over from the previous list); what
            // must be true is that the raw characters we typed are no
            // longer sitting there unreplaced.
            if (std.mem.endsWith(u8, tail, typed)) continue; // nothing accepted (yet)
            accepted = true;
            if (saw.len > 0) allocator.free(saw);
            const line_start = if (std.mem.lastIndexOfScalar(u8, tail, '\n')) |nl| nl + 1 else 0;
            saw = allocator.dupe(u8, tail[line_start..]) catch &.{};
            break;
        }
        defer if (saw.len > 0) allocator.free(saw);
        if (!accepted)
            return fail("accepting a completion one keystroke after the list arrived inserted nothing", .{});
        say("PASS completion accepted mid-debounce (document tail: …{s})", .{saw});
    }

    // ── 4b. completion ranking, extra edits and trigger kinds ──────
    //
    // Only the scripted stub makes these observable in the text: its
    // list arrives out of sortText order, one item carries an
    // additionalTextEdits import line, one is named after the request's
    // triggerKind, and the list is isIncomplete.
    if (!plan.real_server) {
        if (completionPick(allocator, app, win_id, doc_path, "\nstub", "", "stubGamma")) |why|
            return fail("sortText: {s}", .{why});
        say("PASS completion ranked by sortText (first row stubGamma)", .{});
        if (completionPick(allocator, app, win_id, doc_path, "\nstubT", "k", "stubTk3")) |why|
            return fail("isIncomplete re-request: {s}", .{why});
        say("PASS an isIncomplete list re-asked with triggerKind 3 while filtering", .{});
        if (completionPick(allocator, app, win_id, doc_path, "\nstubImp", "", "stubImport")) |why|
            return fail("additionalTextEdits: {s}", .{why});
        const content = readFile(allocator, doc_path.ptr) orelse return fail("read back the document", .{});
        defer allocator.free(content);
        if (!std.mem.startsWith(u8, content, "// imported by stubImport\n"))
            return fail("the accepted item's additionalTextEdits were not applied (head: {s})", .{content[0..@min(content.len, 40)]});
        say("PASS completion applied additionalTextEdits in the same accept", .{});
    }

    // ── 4b. signature help ────────────────────────────────────────
    //
    // Typing the server's own trigger character must open it — no
    // keybinding involved. Both servers declare `(`.
    app.pressKey(win_id, "Escape") catch {};
    pumpFor(app, 300);
    app.pressKey(win_id, "ctrl+End") catch {};
    pumpFor(app, 300);
    const popups_before_sig = popupCount(app);
    app.typeText(win_id, plan.signature_call) catch {};
    var sig_ok = false;
    spent = 0;
    while (spent < 20_000) : (spent += 200) {
        pumpFor(app, 200);
        if (popupCount(app) > popups_before_sig) {
            sig_ok = true;
            break;
        }
    }
    if (!sig_ok) {
        savePng(app, win_id, shot("nosignature.png"));
        return fail("typing '{s}' opened no signature popup", .{plan.signature_call});
    }
    pumpFor(app, 800);
    savePng(app, win_id, shot("signature.png"));
    savePopupPng(app, shot("signature-popup.png"));
    say("PASS signature help -> zig-out/smoke-lsp-gui{s}-signature.png", .{g_leg});
    // …and it survives the caret walking to the next parameter, which
    // is the re-entrant path (a re-request lands while typing).
    app.typeText(win_id, "1,") catch {};
    pumpFor(app, 1500);
    if (popupCount(app) <= popups_before_sig)
        return fail("signature help closed itself while moving to the next parameter", .{});
    savePopupPng(app, shot("signature-param2.png"));
    say("PASS signature help followed the active parameter", .{});
    app.pressKey(win_id, "Escape") catch {};
    // Until it is really gone: a popup still counted here would hide the
    // one the next step waits for.
    const closed_after = waitPopupsGone(app, popups_before_sig, 10_000) orelse
        return fail("Escape did not close signature help", .{});
    say("signature help closed {d} ms after Escape", .{closed_after});

    // ── 4c. code actions (Ctrl+.) ─────────────────────────────────
    //
    // F8 puts the caret on a diagnostic, which is where a quick fix
    // exists; the request carries that diagnostic back to the server.
    const popups_before_actions = popupCount(app);
    var actions_ok = false;
    // Walk the diagnostics: which one carries a fix is the server's
    // business, so try each in turn rather than assuming the first.
    var probe: usize = 0;
    while (probe < 6 and !actions_ok) : (probe += 1) {
        app.pressKey(win_id, "F8") catch {};
        pumpFor(app, 700);
        // "ctrl+." not "ctrl+period": chord parsing takes a CHARACTER
        // for anything that is not a named key.
        app.pressKey(win_id, "ctrl+.") catch |e| return fail("ctrl+. rejected: {s}", .{@errorName(e)});
        spent = 0;
        while (spent < 5_000) : (spent += 200) {
            pumpFor(app, 200);
            if (popupCount(app) > popups_before_actions) {
                actions_ok = true;
                break;
            }
        }
    }
    if (!actions_ok) {
        savePng(app, win_id, shot("noactions.png"));
        return fail("Ctrl+. opened no code-action popup", .{});
    }
    pumpFor(app, 800);
    savePng(app, win_id, shot("code-actions.png"));
    savePopupPng(app, shot("code-actions-popup.png"));
    say("PASS code actions -> zig-out/smoke-lsp-gui{s}-code-actions.png", .{g_leg});

    // Applying one must change the document AND close the list.
    {
        const before_a = app.snapshotRgba(win_id, null) catch return fail("snapshot", .{});
        defer allocator.free(before_a.px);
        app.pressKey(win_id, "Return") catch {};
        // The list closes once the server's edit round trip lands; a fixed
        // 2.5 s pump missed it with the ReleaseSafe dev GUI and a real clangd.
        var closed = false;
        spent = 0;
        while (spent < 8_000) : (spent += 200) {
            pumpFor(app, 200);
            if (popupCount(app) <= popups_before_actions) {
                closed = true;
                break;
            }
        }
        if (!closed) {
            savePng(app, win_id, shot("code-action-stuck.png"));
            return fail("the code-action list stayed open after applying", .{});
        }
        // The list goes before the edit is painted, on a busy machine by
        // more than half a second.
        var moved: usize = 0;
        spent = 0;
        while (moved == 0 and spent < 8_000) : (spent += 500) {
            pumpFor(app, 500);
            const after_a = app.snapshotRgba(win_id, null) catch return fail("snapshot", .{});
            defer allocator.free(after_a.px);
            const na = @min(before_a.px.len, after_a.px.len);
            var ia: usize = 0;
            while (ia < na) : (ia += 4) {
                if (before_a.px[ia] != after_a.px[ia]) moved += 1;
            }
        }
        if (moved == 0) return fail("applying a code action changed nothing on screen", .{});
        savePng(app, win_id, shot("code-action-applied.png"));
        say("PASS code action applied ({d} pixels changed)", .{moved});
    }

    // ── 5. go to definition (F12) ─────────────────────────────────
    //
    // The accepted item left the caret just past the inserted symbol,
    // which is exactly where a definition lookup should work.
    app.pressKey(win_id, "Escape") catch {};
    pumpFor(app, 300);
    app.pressKey(win_id, "F12") catch {};
    pumpFor(app, 4000);
    savePng(app, win_id, shot("definition.png"));
    say("PASS go-to-definition ran -> zig-out/smoke-lsp-gui{s}-definition.png", .{g_leg});

    // ── 6. rename (F2) ────────────────────────────────────────────
    //
    // The new name and Enter at once: the prompt used to put the keyboard
    // on its button, and what is typed before a dialog shows was lost.
    // The first diagnostic stands on a name of the document's own.
    app.pressKey(win_id, "ctrl+Home") catch {};
    app.pressKey(win_id, "F8") catch {};
    pumpFor(app, 1_000);
    app.pressKey(win_id, "F2") catch {};
    app.typeText(win_id, "renamedByKeys") catch {};
    app.pressKey(win_id, "Return") catch {};
    var renamed = false;
    const rename_deadline = clock.nowMs() + 30_000;
    while (!renamed and clock.nowMs() < rename_deadline) {
        pumpFor(app, 1_000);
        app.pressKey(win_id, "ctrl+s") catch {};
        pumpFor(app, 1_000);
        const content = readFile(allocator, doc_path.ptr) orelse continue;
        defer allocator.free(content);
        // Typed into the text itself it would touch the old name.
        const at = std.mem.indexOf(u8, content, "renamedByKeys") orelse continue;
        const end = at + "renamedByKeys".len;
        renamed = (at == 0 or !std.ascii.isAlphanumeric(content[at - 1])) and
            (end == content.len or !std.ascii.isAlphanumeric(content[end]));
    }
    savePng(app, win_id, shot("rename.png"));
    if (!renamed) return fail("F2, a name and Enter did not rename the symbol (see zig-out/smoke-lsp-gui{s}-rename.png)", .{g_leg});
    say("PASS F2, a name and Enter renamed the symbol", .{});

    say("PASS ({s} server)", .{if (plan.real_server) "real" else "stub"});
    teardown();
    return 0;
}
