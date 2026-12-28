//! smoke-lsp-gui — drives the REAL editor GUI against a REAL language
//! server process, on sketerm's own Wayland compositor.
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
//! The battery is there three times: on a local document (LOCAL), on a
//! local one with the scripted server whatever is installed (STUB), and on
//! a REMOTE one (`rbox:/...`, REMOTE) — a fake-ssh script ($SKETERM_SSH) that
//! execs `sketerm-mux --proxy` into a second private daemon built from
//! THIS tree, which spawns the language server near the files and
//! relays its stdio as a byte channel (the smoke_e2e pattern: hermetic,
//! no passwordless ssh, asserts this build, cannot silently skip).
//! Remote screenshots carry a `-remote-` infix.

const std = @import("std");
const rig = @import("smoke/guirig.zig");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const appdrive = @import("ipc/appdrive.zig");
const clock = @import("util/clock.zig");
const env = @import("util/env.zig");
const pathz = @import("util/pathz.zig");
const pixels = @import("smoke/pixels.zig");

const PARTS = rig.Parts("lsp-gui", &.{ .{ "REMOTE", far }, .{ "LOCAL", run }, .{ "STUB", scripted } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.mainOf(init, PARTS);
}

/// The same battery on a REMOTE document.
fn far() !void {
    remote = true;
    try run();
}

/// What only the scripted server can show, also where a real one is installed.
fn scripted() !void {
    server = "stub";
    try run();
}

var remote = false;
/// The server to drive; "" for the first real one that is installed.
var server: []const u8 = "";
var plan: Plan = undefined;
/// The document, on the disk.
var document: [:0]const u8 = "";

fn shotOf(window: u32, comptime stem: []const u8) void {
    rig.shotOf(window, "{s}" ++ stem, .{if (remote) "remote-" else if (server.len > 0) "stub-" else ""});
}

fn shot(comptime stem: []const u8) void {
    shotOf(rig.win, stem);
}

/// A stage is through, and its picture is there.
fn pass(comptime stem: []const u8, comptime fmt: []const u8, args: anytype) void {
    shot(stem);
    rig.say("PASS " ++ fmt ++ " -> zig-out/smoke-lsp-gui{s}-" ++ stem ++ ".png", args ++ .{if (remote) "-remote" else if (server.len > 0) "-stub" else ""});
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
    /// Typed at the end for go-to-definition: ends in a name that is
    /// defined further up.
    use: []const u8,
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
    const forced = env.get("SKETERM_SMOKE_LSP") orelse server;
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
            .use = ";\npair",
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
            .use = ";\n    return add_pair",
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
            .use = ";\nconst again = pair",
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
        .use = "\nalpha",
        .real_server = false,
    };
}

// ── what is on the screen ─────────────────────────────────────────

/// `editor_pass.Colors.caret` as bytes. Nothing else in the editor is
/// painted this colour, so its rows ARE the caret's rows.
const CARET_RGB = [3]u8{ 242, 89, 64 };
/// The hint colour (editor_pass.Colors.inlay) is used by nothing else.
const INLAY_RGB = [3]u8{ 122, 133, 148 };
/// The stub tags the `SEM` identifier as `property`, a colour no grammar
/// gives that word.
const PROPERTY_RGB = [3]u8{ 0xBF, 0xD4, 0xEC };

/// Diagnostic-coloured pixels (error and warning stripes) in the gutter,
/// between the rows `y0` and `y1`.
fn stripes(picture: appdrive.App.RgbaShot, y0: u32, y1: u32) usize {
    const gutter: pixels.Area = .{ .x1 = 220, .y0 = y0, .y1 = y1 };
    return pixels.hits(picture, .{ 230, 77, 71 }, 8, gutter).n + pixels.hits(picture, .{ 235, 179, 51 }, 8, gutter).n;
}

/// Wait until at least three pixels of `want` are right of `x0`. Glyph
/// fragments are `vec4(colour.rgb, coverage)`, so a fully-covered pixel lands
/// exactly on the colour. The inlay-hint grey is within a few units of the
/// gutter's line-number grey and has to start well clear of the gutter, the
/// semantic-token marker sits in the first few columns of the text.
fn shows(want: [3]u8, tol: u8, x0: u32) bool {
    var wait = rig.within(30_000);
    while (wait.more()) {
        const picture = rig.app.snapshotRgba(rig.win, null) catch continue;
        defer rig.allocator.free(picture.px);
        if (pixels.hits(picture, want, tol, .{ .x0 = x0 }).n >= 3) return true;
    }
    return false;
}

/// The caret's box, looked for past the 530ms blink-off phases; on a line
/// with a diagnostic when `diagnosed`: an overlapping caret sees dozens of
/// the stripe's pixels, one merely adjacent to it none.
fn caret(diagnosed: bool) !pixels.Hits {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const picture = rig.app.snapshotRgba(rig.win, null) catch continue;
        defer rig.allocator.free(picture.px);
        const box = pixels.hits(picture, CARET_RGB, 8, .{});
        if (box.n > 0 and (!diagnosed or stripes(picture, box.y0, box.y1 + 1) >= 10)) return box;
    }
    return rig.fail("{s}", .{if (diagnosed) "no caret on a diagnostic line" else "no caret on screen"});
}

/// Wait until the window differs from `before` by more than its caret, which
/// blinks. @return in how many pixels.
fn changedSince(before: appdrive.App.RgbaShot, what: []const u8) !usize {
    var wait = rig.within(10_000);
    while (wait.more()) {
        const after = try rig.app.snapshotRgba(rig.win, null);
        defer rig.allocator.free(after.px);
        var changed: usize = 0;
        const n = @min(before.px.len, after.px.len);
        var at: usize = 0;
        while (at < n) : (at += 4) changed += @intFromBool(before.px[at] != after.px[at]);
        if (changed > 200) return changed;
    }
    return rig.fail("{s} changed nothing on screen", .{what});
}

/// A popup is its own xdg_popup, so "the list opened" is seen and not
/// inferred from pixels.
fn popupUp() bool {
    for (rig.app.windows.items) |w| if (w.popup and w.w > 0 and w.h > 0 and w.frames > 0) return true;
    return false;
}

/// The popup stays up for `ms`: one that flashed into a single frame is none.
fn holds(ms: i64, what: []const u8) !void {
    const until = clock.nowMs() + ms;
    while (clock.nowMs() < until) {
        rig.pump(50);
        if (!popupUp()) return rig.fail("{s} did not stay open", .{what});
    }
}

/// Wait until the popups are gone, and say how long that took.
fn closes(what: []const u8) !void {
    const t0 = clock.nowMs();
    var wait = rig.within(10_000);
    while (wait.more()) if (!popupUp()) return rig.say("{s} was gone {d} ms later", .{ what, clock.nowMs() - t0 });
    return rig.fail("{s} stayed open", .{what});
}

fn press(chord: []const u8) !void {
    try rig.app.pressKey(rig.win, chord);
    rig.settle();
}

fn typed(text: []const u8) !void {
    try rig.app.typeText(rig.win, text);
    rig.settle();
}

/// Save the changed document, and wait until what that wrote has `ok`. @return it.
fn saved(what: []const u8, ctx: anytype, ok: *const fn (@TypeOf(ctx), []const u8) bool) ![]const u8 {
    const before = rig.read(document) orelse return rig.fail("no document to save", .{});
    try rig.app.pressKey(rig.win, "ctrl+s");
    var wait = rig.within(15_000);
    var text = before;
    while (wait.more()) {
        text = rig.read(document) orelse continue;
        if (!std.mem.eql(u8, text, before) and ok(ctx, text)) return text;
    }
    return rig.fail("{s}; the document ends in \"{s}\"", .{ what, lastLine(text) });
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, " \t\r\n");
}

fn lastLine(text: []const u8) []const u8 {
    const tail = trimmed(text);
    return tail[if (std.mem.lastIndexOfScalar(u8, tail, '\n')) |at| at + 1 else 0..];
}

fn endsIn(want: []const u8, text: []const u8) bool {
    return std.mem.endsWith(u8, trimmed(text), want);
}

fn contains(want: []const u8, text: []const u8) bool {
    return std.mem.indexOf(u8, text, want) != null;
}

// ── stages ────────────────────────────────────────────────────────

fn diagnostics() !void {
    // The server has to start, index and publish; a real one takes
    // seconds on first run. A 3px stripe over one text line is ~50 pixels;
    // 20 is well clear of stray anti-aliasing and well under one stripe.
    var wait = rig.within(60_000);
    while (wait.more()) {
        const picture = rig.app.snapshotRgba(rig.win, null) catch continue;
        defer rig.allocator.free(picture.px);
        if (stripes(picture, 0, picture.h) >= 20) break;
    } else return rig.fail("no diagnostic stripe appeared in the gutter", .{});
    pass("diagnostics", "diagnostics rendered (gutter stripe + squiggle)", .{});

    // Only the stub can see this: it writes the size of the didOpen
    // payload it received. A client that opens an EMPTY document and
    // sends the content as a follow-up didChange is otherwise
    // indistinguishable: sync ends up correct either way.
    if (!plan.real_server) {
        const got = std.mem.trim(u8, rig.read(rig.path(REPORT, .{})) orelse return rig.fail("the stub never reported a didOpen", .{}), " \n\r");
        const want = try std.fmt.allocPrint(rig.arena, "didopen_len={d}", .{plan.body.len});
        if (!std.mem.eql(u8, got, want)) return rig.fail("didOpen did not carry the document's content: the stub reported '{s}', expected '{s}'", .{ got, want });
        rig.say("PASS didOpen carried all {d} bytes", .{plan.body.len});
    }

    if (shows(INLAY_RGB, 10, 240)) {
        pass("inlay-hints", "inlay hints rendered", .{});
    } else if (!plan.real_server) {
        return rig.fail("the stub's inlay hints never appeared", .{});
    } else {
        // A real server is free to have nothing to annotate here.
        rig.say("SKIP inlay hints: {s} offered none for this document", .{plan.name});
    }

    if (!plan.real_server) {
        if (!shows(PROPERTY_RGB, 8, 60)) return rig.fail("the stub's semantic tokens never recoloured anything", .{});
        pass("semantic-tokens", "semantic tokens recoloured the marker", .{});
    }
}

/// F8 is asserted on the caret's own scanlines: the status line says the
/// same as "Ln N, Col M", but this rig runs without an accessibility bus.
fn nextDiagnostic() !void {
    // Focus the canvas: a click into the document is what the user
    // does, and the popups are positioned from the caret.
    const window = rig.app.winById(rig.win).?;
    try rig.app.click(rig.win, @as(f64, @floatFromInt(window.w)) * 0.5, @as(f64, @floatFromInt(window.h)) * 0.5, 1);
    rig.settle();
    try press("F8");
    const at = try caret(true);
    pass("diagnostic-nav", "F8 put the caret on a diagnostic line (rows {d}-{d})", .{ at.y0, at.y1 });
    if (plan.real_server) return;

    // The stub's error points back at the first `fn`: Alt+F8 on it must
    // put the caret there. Proven through the text: a letter typed after
    // the jump lands in front of `fn`, then is undone.
    try press("ctrl+Home");
    try press("F8");
    try press("alt+F8");
    try typed("Q");
    _ = try saved("Alt+F8 did not jump to the diagnostic's related location", @as([]const u8, "Qfn "), contains);
    try press("ctrl+z");
    try press("ctrl+s");
    try press("ctrl+Home");
    try press("F8");
    rig.say("PASS Alt+F8 jumped to the diagnostic's relatedInformation", .{});
}

fn hover() !void {
    try rig.app.pressKey(rig.win, "ctrl+i");
    shotOf(try rig.popup("the hover of Ctrl+I"), "hover-popup");
    pass("hover", "hover popup", .{});
    // It must be gone before the next one is waited for.
    try rig.app.pressKey(rig.win, "Escape");
    try closes("the hover popup");
    rig.settle();

    // Resting the pointer over a symbol must pop a hover WITHOUT any
    // key being pressed. It aims at the caret, because Ctrl+I has just
    // proved this server has something to say about this exact byte: a
    // pointer parked on "some painted glyph" measures the server's opinion
    // of `int`, `(` and `return` (all empty from clangd) rather than the
    // dwell path. A few pixels INTO the caret's cell: the caret is drawn on
    // the cell's left edge, and a pointer there hits the character before it.
    const at = try caret(false);
    const x = @as(f64, @floatFromInt(at.x0)) + 4;
    const y = @as(f64, @floatFromInt((at.y0 + at.y1) / 2));
    // A dwell arms on MOTION, so the pointer has to arrive and then
    // move once more inside the canvas.
    _ = try rig.app.moveMouse(rig.win, x, y);
    rig.pump(60);
    _ = try rig.app.moveMouse(rig.win, x + 2, y);
    shotOf(try rig.popup("the hover of a pointer resting on the caret, where Ctrl+I had one,"), "dwell-hover-popup");
    // A still pointer must keep its hover: three dwell delays is
    // room for a close-and-re-ask loop to show its closed half.
    try holds(1_500, "the dwell hover under a still pointer");
    pass("dwell-hover", "mouse-dwell hover", .{});
    try rig.app.pressKey(rig.win, "Escape");
    try closes("the dwell hover");
}

/// `editoroutline` fills from the tree first and replaces that with
/// `textDocument/documentSymbol` when a server answers.
fn outline() !void {
    rig.settle();
    const before = try rig.app.snapshotRgba(rig.win, null);
    defer rig.allocator.free(before.px);
    try rig.app.pressKey(rig.win, "ctrl+shift+o");
    _ = try changedSince(before, "ctrl+shift+o");
    rig.settle();
    pass("outline", "outline panel opened against a live server", .{});
    try press("Escape");
}

/// Type `prefix` at the end of the document and open the completion list.
fn complete(prefix: []const u8) !u32 {
    try press("ctrl+End");
    try typed(prefix);
    try rig.app.pressKey(rig.win, "ctrl+space");
    return rig.popup("the completion list");
}

/// Position matters: a real server correctly offers NOTHING inside the name
/// being declared (F8 left the caret on `wrong`), so this types a prefix at
/// the end of the document, an expression position.
fn completion() !void {
    const list = try complete(plan.completion_prefix);
    // The popup must SURVIVE, not just flash into one frame: a
    // mid-flight minimum-size change once made GTK popdown it right
    // after the first commit.
    try holds(1_500, "the completion list");
    shotOf(list, "completion-popup");
    pass("completion", "completion popup", .{});

    // Down + Enter accepts an item: the document must change, which is
    // the whole point of the feature.
    const before = try rig.app.snapshotRgba(rig.win, null);
    defer rig.allocator.free(before.px);
    try press("Down");
    if (!popupUp()) return rig.fail("the completion list vanished before the accept", .{});
    try rig.app.pressKey(rig.win, "Return");
    // Accepting must CLOSE the list: a Return that fell through to
    // the document (popup already dead) also changes pixels.
    try closes("the accepted completion list");
    rig.settle();
    pass("completion-accepted", "completion accepted ({d} pixels changed)", .{try changedSince(before, "accepting a completion")});
}

/// Accept DURING the re-request debounce, the rhythm every user has: type a
/// prefix, the list appears, type one more letter, hit Enter at once. By
/// then the caret handler has invalidated the list and armed a 120ms
/// re-request, and the server (delayed on purpose here, like a real one on a
/// big TU) has not answered it. Pixels cannot tell "inserted the completion"
/// from "inserted nothing", so the document is saved and read back.
fn completionRace() !void {
    // `completion` consumed the fixture's open expression site by ACCEPTING
    // into it; re-open an equivalent one (see Plan.race_prelude).
    try press("ctrl+End");
    if (plan.race_prelude.len > 0) try typed(plan.race_prelude);
    _ = try complete(plan.completion_prefix);
    try holds(300, "the completion list for the race");
    // No wait between these two: the whole point is that Enter
    // arrives before the re-request has been answered.
    try rig.app.typeText(rig.win, plan.race_extra);
    try rig.app.pressKey(rig.win, "Return");
    // The late answer (after 0.1 + 0.8 s with the stub) must not open the list again.
    rig.pump(1500);
    if (popupUp()) return rig.fail("the race accept left the completion popup open", .{});
    shot("completion-race");
    // The exact label is the server's business (and the row selection
    // carries over from the previous list); what must be true is that the
    // raw characters we typed are no longer sitting there unreplaced.
    const raw = try std.mem.concat(rig.arena, u8, &.{ std.mem.trim(u8, plan.completion_prefix, " \t"), plan.race_extra });
    const text = try saved("accepting a completion one keystroke after the list arrived inserted nothing", @as([]const u8, raw), struct {
        fn ok(typed_text: []const u8, text: []const u8) bool {
            return !endsIn(typed_text, text);
        }
    }.ok);
    rig.say("PASS completion accepted mid-debounce (document tail: …{s})", .{lastLine(text)});
}

/// Type `prefix`, open the list, type `more` once it is up, wait for the
/// (delayed) re-ask, and accept the FIRST row: the last line ends in `want`.
fn pick(prefix: []const u8, more: []const u8, want: []const u8) !void {
    try press("Escape");
    _ = try complete(prefix);
    if (more.len > 0) {
        try rig.app.typeText(rig.win, more);
        // The stub answers after 800ms; the re-ask leaves after 120ms.
        try holds(2_500, "the list while filtering");
    }
    try press("Return");
    _ = try saved(try std.fmt.allocPrint(rig.arena, "the accepted text is not {s}", .{want}), want, endsIn);
}

/// Only the scripted stub makes these observable in the text: its
/// list arrives out of sortText order, one item carries an
/// additionalTextEdits import line, one is named after the request's
/// triggerKind, and the list is isIncomplete.
fn completionOrder() !void {
    try pick("\nstub", "", "stubGamma");
    rig.say("PASS completion ranked by sortText (first row stubGamma)", .{});
    try pick("\nstubT", "k", "stubTk3");
    rig.say("PASS an isIncomplete list re-asked with triggerKind 3 while filtering", .{});
    try pick("\nstubImp", "", "stubImport");
    const text = rig.read(document) orelse return rig.fail("reading back the document", .{});
    if (!std.mem.startsWith(u8, text, "// imported by stubImport\n"))
        return rig.fail("the accepted item's additionalTextEdits were not applied (head: {s})", .{text[0..@min(text.len, 40)]});
    rig.say("PASS completion applied additionalTextEdits in the same accept", .{});
}

/// Typing the server's own trigger character must open it, no
/// keybinding involved. Both servers declare `(`.
fn signatureHelp() !void {
    try press("Escape");
    try press("ctrl+End");
    try rig.app.typeText(rig.win, plan.signature_call);
    shotOf(try rig.popup("signature help"), "signature-popup");
    pass("signature", "signature help", .{});
    // …and it survives the caret walking to the next parameter, which
    // is the re-entrant path (a re-request lands while typing).
    try rig.app.typeText(rig.win, "1,");
    try holds(1_500, "signature help while moving to the next parameter");
    shotOf(try rig.popup("signature help"), "signature-param2");
    rig.say("PASS signature help followed the active parameter", .{});
    try rig.app.pressKey(rig.win, "Escape");
    try closes("signature help");
}

/// F8 puts the caret on a diagnostic, which is where a quick fix
/// exists; the request carries that diagnostic back to the server.
fn codeActions() !void {
    // Walk the diagnostics: which one carries a fix is the server's
    // business, so try each in turn rather than assuming the first.
    const list = search: for (0..6) |_| {
        try press("F8");
        // "ctrl+." not "ctrl+period": chord parsing takes a CHARACTER
        // for anything that is not a named key.
        try rig.app.pressKey(rig.win, "ctrl+.");
        const until = clock.nowMs() + 5_000;
        while (clock.nowMs() < until) {
            rig.pump(100);
            if (popupUp()) break :search try rig.popup("the list of code actions");
        }
    } else return rig.fail("Ctrl+. opened no code-action popup", .{});
    shotOf(list, "code-actions-popup");
    pass("code-actions", "code actions", .{});

    // Applying one must change the document AND close the list. The list
    // goes before the edit is painted, on a busy machine by more than half a
    // second.
    const before = try rig.app.snapshotRgba(rig.win, null);
    defer rig.allocator.free(before.px);
    try rig.app.pressKey(rig.win, "Return");
    try closes("the applied code-action list");
    const changed = try changedSince(before, "applying a code action");
    shot("code-action-applied");
    rig.say("PASS code action applied ({d} pixels changed)", .{changed});
}

/// From a name typed at the end the caret jumps up to where it is defined.
fn definition() !void {
    try press("ctrl+End");
    try typed(plan.use);
    const before = try caret(false);
    try rig.app.pressKey(rig.win, "F12");
    var wait = rig.within(10_000);
    while (wait.more()) {
        if ((try caret(false)).y1 < before.y0) break;
    } else return rig.fail("F12 did not take the caret to the definition", .{});
    pass("definition", "go-to-definition ran", .{});
}

/// The new name and Enter at once: the prompt used to put the keyboard
/// on its button, and what is typed before a dialog shows was lost.
/// The first diagnostic stands on a name of the document's own.
fn rename() !void {
    try press("ctrl+Home");
    try press("F8");
    try rig.app.pressKey(rig.win, "F2");
    try rig.app.typeText(rig.win, NEW_NAME);
    try rig.app.pressKey(rig.win, "Return");
    var wait = rig.within(10_000);
    while (wait.more()) {
        try press("ctrl+s");
        const text = rig.read(document) orelse continue;
        // Typed into the text itself it would touch the old name.
        const at = std.mem.indexOf(u8, text, NEW_NAME) orelse continue;
        const end = at + NEW_NAME.len;
        if ((at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) and (end == text.len or !std.ascii.isAlphanumeric(text[end]))) break;
    } else return rig.fail("F2, a name and Enter did not rename the symbol", .{});
    shot("rename");
    rig.say("PASS F2, a name and Enter renamed the symbol", .{});
}

const NEW_NAME = "renamedByKeys";
/// Where the stub writes the size of the didOpen payload (see lsp_stub.zig).
const REPORT = "didopen.txt";

fn run() !void {
    rig.say("=== {s} document leg ===", .{if (remote) "remote" else "local"});
    // Absolute: the config's `command` is resolved by the program, whose
    // folder is not ours to say.
    plan = pickPlan(std.mem.span(bindir.path(.@"sketerm-lsp-stub")));
    rig.say("server: {s} ({s})", .{ plan.command, if (plan.real_server) "real" else "scripted stub" });
    _ = try rig.file(try std.mem.concat(rig.arena, u8, &.{ "proj/", plan.marker }), plan.marker_body);
    document = try rig.file(try std.mem.concat(rig.arena, u8, &.{ "proj/", plan.file }), plan.body);
    _ = try rig.file("sketerm/config.conf", try std.fmt.allocPrint(rig.arena,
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
    , .{ plan.name, plan.command, plan.args, plan.languages, plan.root_files, plan.init_options }));

    // Where the document is, the server is started, and reports.
    const reporting = [_]rig.Env{.{ "SKETERM_LSP_STUB_REPORT", rig.path(REPORT, .{}) }};
    if (remote) {
        _ = try rig.fakeHost(&reporting);
        rig.say("remote daemon up", .{});
    }
    try rig.open("1280x800");
    // The client is silent by design; this is the only way to see why a
    // server did not attach when the rig fails.
    const debug = [_]rig.Env{.{ "SKETERM_LSP_DEBUG", "1" }};
    const spec = try std.fmt.allocPrintSentinel(rig.arena, "{s}{s}", .{ if (remote) "rbox:" else "", document }, 0);
    try rig.start(.{ .args = &.{ "edit", spec }, .env = &(debug ++ reporting), .socket = null });
    rig.say("editor window up ({d}x{d})", .{ rig.app.winById(rig.win).?.w, rig.app.winById(rig.win).?.h });

    rig.stage = "diagnostics";
    try diagnostics();
    rig.stage = "the next diagnostic";
    try nextDiagnostic();
    rig.stage = "hover";
    try hover();
    rig.stage = "outline";
    try outline();
    rig.stage = "completion";
    try completion();
    rig.stage = "completion before the list is new";
    try completionRace();
    rig.stage = "completion order";
    if (!plan.real_server) try completionOrder();
    rig.stage = "signature help";
    try signatureHelp();
    rig.stage = "code actions";
    try codeActions();

    rig.stage = "definition";
    try definition();
    rig.stage = "rename";
    try rename();
    rig.say("PASS ({s} server)", .{if (plan.real_server) "real" else "stub"});
}
