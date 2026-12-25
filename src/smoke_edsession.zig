//! smoke-edsession: the editor's own window (`sketerm editor`) comes back as it was left, on the REAL GUI and
//! sketerm's own compositor (CLAUDE.md "Headless GUI testing"; never X).
//!
//! Thirty files, a note that was never saved and a change to a file that was not saved either, in one row of tabs
//! and then in two halves. The window closes without a question, and the next start has all of it: after a close,
//! after SIGTERM and after SIGKILL. One note is in both halves at once for a while. A file
//! that went away keeps its tab, one that changed on disk keeps both texts, and a second program beside the first
//! neither takes the session nor loses what is typed into it.
//!
//! What is open is read from the session file the editor itself writes, unsaved text from its journal. A new
//! process writes the session once it has restored it, so the file after a start describes the NEW window.
//! Screenshots land in zig-out/smoke-edsession-*.png. Everything created here is destroyed by exact pid.

const std = @import("std");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const unsetEnv = @import("util/env.zig").unset;
const platform = @import("util/platform.zig");
const pathz = @import("util/pathz.zig");
const appdrive = @import("ipc/appdrive.zig");
const clock = @import("util/clock.zig");
const smokecli = @import("smoke/displaycli.zig");
const rigwin = @import("smoke/rigwin.zig");
const journal = @import("editor/journal.zig");
const session = @import("editor/session.zig");
const model = @import("editor/model.zig");

const TTL = "300";
const SESSION = "edsession";
const FILES = 30;
/// How long a step may take to reach the session file or the screen.
const STEP_MS = 20_000;

var g_alloc: std.mem.Allocator = undefined;
var g_mux_sock: []const u8 = "";
var g_wl: [4096:0]u8 = undefined;
var g_notes: [:0]const u8 = "";
var drive: ?*appdrive.App = null;
var children: [2]c.pid_t = .{ 0, 0 };
var daemon_pid: c.pid_t = 0;
var display_ready = false;

const Fail = error{Failed};

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-edsession: " ++ fmt ++ "\n", args, 0) catch return;
    _ = c.fprintf(platform.stdout(), "%s", s.ptr);
    _ = c.fflush(platform.stdout());
}

/// Say what is wrong, once, where it was found.
fn wrong(comptime fmt: []const u8, args: anytype) Fail {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "smoke-edsession: FAIL - " ++ fmt ++ "\n", args, 0) catch "FAIL\n";
    _ = c.fprintf(platform.stderr(), "%s", s.ptr);
    return error.Failed;
}

fn teardown() void {
    if (drive) |app| {
        for (app.windows.items) |w| if (!w.popup and w.w > 0) rigwin.savePng(app, w.id, "zig-out/smoke-edsession-last.png");
        app.detach();
        drive = null;
    }
    for (&children) |*pid| {
        if (pid.* <= 0) continue;
        _ = c.kill(pid.*, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(pid.*, &status, 0);
        pid.* = 0;
    }
    if (display_ready) {
        const r = smokecli.runDisplayCli(g_alloc, &.{ "destroy", SESSION, "--socket", g_mux_sock });
        g_alloc.free(r.out);
        display_ready = false;
    }
    if (daemon_pid > 0) {
        _ = c.kill(daemon_pid, c.SIGTERM);
        var status: c_int = 0;
        _ = c.waitpid(daemon_pid, &status, 0);
        daemon_pid = 0;
    }
}

fn pumpFor(ms: i64) void {
    const app = drive orelse return;
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < ms) _ = app.pumpOnce(20);
}

fn shot(comptime name: []const u8) void {
    const app = drive orelse return;
    const w = rigwin.mainWindow(app) orelse return;
    rigwin.savePng(app, w.id, "zig-out/smoke-edsession-" ++ name ++ ".png");
}

// ── files ─────────────────────────────────────────────────────────

fn notePath(buf: []u8, n: usize) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/note-{d:0>2}.md", .{ g_notes, n }, 0) catch unreachable;
}

fn put(path: [:0]const u8, bytes: []const u8) !void {
    const f = c.fopen(path.ptr, "wb") orelse return wrong("writing {s}", .{path});
    defer _ = c.fclose(f);
    if (c.fwrite(bytes.ptr, 1, bytes.len, f) != bytes.len) return wrong("writing {s}", .{path});
}

fn holds(path: [:0]const u8, needle: []const u8) bool {
    const f = c.fopen(path.ptr, "rb") orelse return false;
    defer _ = c.fclose(f);
    var buf: [32 * 1024]u8 = undefined;
    return std.mem.indexOf(u8, buf[0..c.fread(&buf, 1, buf.len, f)], needle) != null;
}

/// The record `key` holds `needle`.
fn kept(key: []const u8, needle: []const u8) bool {
    var rec = journal.read(g_alloc, key) catch return false;
    defer rec.deinit(g_alloc);
    return std.mem.indexOf(u8, rec.content, needle) != null;
}

// ── the program ───────────────────────────────────────────────────

/// In a forked child: a client of the test display, as the program the process `program` is.
fn asClient(program: c.pid_t) void {
    var id_buf: [64]u8 = undefined;
    const app_id = std.fmt.bufPrintSentinel(&id_buf, "dev.sker.sketerm.edsession.p{d}", .{program}, 0) catch c._exit(127);
    _ = c.setenv("SKETERM_APP_ID", app_id.ptr, 1);
    _ = c.setenv("WAYLAND_DISPLAY", &g_wl, 1);
    _ = c.setenv("GDK_BACKEND", "wayland", 1);
    _ = unsetEnv("DISPLAY");
    _ = c.setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
    _ = c.setenv("GTK_A11Y", "none", 1);
    _ = c.setenv("SKETERM_VERIFY_EDITOR_TEARDOWN", "1", 1);
}

/// Start `sketerm editor` with `files` as slot `slot` (two slots are two programs: each has its own app id) and
/// wait for its window.
fn start(slot: usize, files: []const [:0]const u8) !u32 {
    const app = drive.?;
    var newest: u32 = 0;
    for (app.windows.items) |w| newest = @max(newest, w.id);
    var argv: [FILES + 4]?[*:0]const u8 = @splat(null);
    argv[0] = bindir.path(.sketerm);
    argv[1] = "editor";
    for (files, 2..) |f, i| argv[i] = f.ptr;
    const pid = c.fork();
    if (pid < 0) return wrong("fork", .{});
    if (pid == 0) {
        platform.dieWithParent();
        asClient(c.getpid());
        _ = c.execv(bindir.path(.sketerm), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    children[slot] = pid;
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < 60_000) {
        pumpFor(100);
        for (app.windows.items) |w| if (!w.popup and w.id > newest and w.w > 0 and w.title != null) {
            pumpFor(500);
            app.focusWindow(w.id) catch {};
            return w.id;
        };
        var status: c_int = 0;
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) {
            children[slot] = 0;
            return wrong("the editor ended while starting (status {x})", .{@as(c_uint, @bitCast(status))});
        }
    }
    return wrong("the editor never showed a window", .{});
}

const Ending = enum { close, term, kill };

/// End the program in `slot`. A close and a SIGTERM must end it by itself, with status 0 and no question.
fn end(slot: usize, win: u32, how: Ending) !void {
    const app = drive.?;
    switch (how) {
        .close => app.pressKey(win, "ctrl+q") catch return wrong("ctrl+q", .{}),
        .term => _ = c.kill(children[slot], c.SIGTERM),
        .kill => _ = c.kill(children[slot], c.SIGKILL),
    }
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(50);
        var status: c_int = 0;
        if (c.waitpid(children[slot], &status, c.WNOHANG) != children[slot]) continue;
        children[slot] = 0;
        if (how != .kill and status != 0) return wrong("the editor ended badly ({s}, status {x})", .{ @tagName(how), @as(c_uint, @bitCast(status)) });
        return;
    }
    return wrong("the editor did not end ({s})", .{@tagName(how)});
}

fn press(win: u32, chord: []const u8) !void {
    drive.?.pressKey(win, chord) catch return wrong("key {s}", .{chord});
    pumpFor(60);
}

fn typed(win: u32, text: []const u8) !void {
    drive.?.typeText(win, text) catch return wrong("typing", .{});
    pumpFor(60);
}

fn titleHas(win: u32, want: []const u8) !void {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        if (drive.?.winById(win)) |w| if (w.title) |t| if (std.mem.indexOf(u8, t, want) != null) return;
        pumpFor(50);
    }
    const w = drive.?.winById(win);
    return wrong("the title is \"{s}\", not \"{s}\"", .{ if (w) |x| x.title orelse "" else "(no window)", want });
}

/// The document in front has nothing unsaved.
fn cleanTitle(win: u32) bool {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < 5000) {
        if (drive.?.winById(win)) |w| if (w.title) |t| if (!std.mem.startsWith(u8, t, "*")) return true;
        pumpFor(50);
    }
    return false;
}

// ── the session file ──────────────────────────────────────────────

const Saved = std.json.Parsed(session.State);

fn inode() u64 {
    const path = session.filePath(g_alloc) catch return 0;
    defer g_alloc.free(path);
    var z: [4096]u8 = undefined;
    var st: c.struct_stat = undefined;
    if (c.stat(pathz.pathZ(&z, path) catch return 0, &st) != 0) return 0;
    return @intCast(st.st_ino);
}

/// The session once `ok` likes it.
fn saved(comptime what: []const u8, ctx: anytype, ok: *const fn (@TypeOf(ctx), session.State) bool) !Saved {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        if (session.load(g_alloc) catch null) |s| {
            if (ok(ctx, s.value)) return s;
            s.deinit();
        }
        pumpFor(100);
    }
    return wrong("the session never showed {s}", .{what});
}

/// The session a program that has just started writes about itself.
fn savedAgain(before: u64) !Saved {
    const t0 = clock.nowMs();
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(100);
        if (inode() == before) continue;
        if (session.load(g_alloc) catch null) |s| return s;
    }
    return wrong("the editor did not write its session after starting", .{});
}

fn same(want: session.State, got: session.State, after: []const u8) !void {
    if (want.halves.len != got.halves.len) return wrong("{s}: {d} halves, not {d}", .{ after, got.halves.len, want.halves.len });
    if (want.width != got.width or want.height != got.height)
        return wrong("{s}: window {d}x{d}, not {d}x{d}", .{ after, got.width, got.height, want.width, want.height });
    if (want.focused != got.focused or want.stacked != got.stacked) return wrong("{s}: the halves differ", .{after});
    if (@abs(want.share - got.share) > 0.02) return wrong("{s}: the halves share {d:.3}, not {d:.3}", .{ after, got.share, want.share });
    for (want.halves, got.halves, 0..) |w, g, h| {
        if (w.files.len != g.files.len) return wrong("{s}: half {d} has {d} tabs, not {d}", .{ after, h, g.files.len, w.files.len });
        if (w.active != g.active) return wrong("{s}: half {d} shows tab {d}, not {d}", .{ after, h, g.active, w.active });
        for (w.files, g.files, 0..) |x, y, i| {
            if (!std.mem.eql(u8, x.spec, y.spec)) return wrong("{s}: tab {d} is {s}, not {s}", .{ after, i, y.spec, x.spec });
            if (!std.mem.eql(u8, x.text, y.text)) return wrong("{s}: tab {d} has text {s}, not {s}", .{ after, i, y.text, x.text });
            if (x.cursor != y.cursor) return wrong("{s}: caret of tab {d} at {d}, not {d}", .{ after, i, y.cursor, x.cursor });
            if (x.top_line != y.top_line) return wrong("{s}: tab {d} scrolled to {d}, not {d}", .{ after, i, y.top_line, x.top_line });
        }
    }
}

fn find(s: session.State, name: []const u8) ?model.FileState {
    for (s.halves) |h| for (h.files) |f| {
        if (std.mem.endsWith(u8, f.spec, name) and (name.len > 0 or f.spec.len == 0)) return f;
    };
    return null;
}

// ── stages ────────────────────────────────────────────────────────

const NOTE = "Please keep this note";
const CHANGE = "a change nobody saved";

/// Thirty files, a change and a note, and it is all in the session.
fn fill() !struct { win: u32, state: Saved } {
    var bufs: [FILES][256]u8 = undefined;
    var paths: [FILES][:0]const u8 = undefined;
    for (&bufs, &paths, 1..) |*b, *p, n| {
        p.* = notePath(b, n);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(g_alloc);
        try text.print(g_alloc, "# Note {d}\n", .{n});
        for (0..n * 10) |l| try text.print(g_alloc, "Line {d} of note {d}\n", .{ l, n });
        try put(p.*, text.items);
    }
    const win = try start(0, &paths);
    try titleHas(win, "note-30.md");
    drive.?.resizeWindow(win, 1100, 800) catch return wrong("resize", .{});
    pumpFor(500);
    // The caret stays on line 3; the text is scrolled far below it.
    try press(win, "ctrl+Home");
    try press(win, "Down");
    try press(win, "Down");
    try typed(win, CHANGE);
    drive.?.scroll(win, 500, 400, 0, 20) catch return wrong("scroll", .{});
    pumpFor(300);
    try press(win, "ctrl+n");
    try typed(win, NOTE);
    const state = try saved("the change and the note", {}, struct {
        fn ok(_: void, s: session.State) bool {
            const note = find(s, "") orelse return false;
            const changed = find(s, "note-30.md") orelse return false;
            return note.cursor == NOTE.len and kept(note.text, NOTE) and kept(changed.text, CHANGE) and changed.top_line > 0;
        }
    }.ok);
    if (state.value.halves.len != 1 or state.value.halves[0].files.len != FILES + 1)
        return wrong("{d} tabs in the session, not {d}", .{ state.value.halves[0].files.len, FILES + 1 });
    if (state.value.halves[0].active != FILES) return wrong("the note is not the active tab", .{});
    shot("filled");
    say("30 files, a change and a note are open", .{});
    return .{ .win = win, .state = state };
}

/// Three documents go to the other half, one above the other, and back; two stay there. The note ends in front of
/// the first half and the change of note 30 in the second. Their unsaved text and undo steps go along.
fn split(win: u32) !Saved {
    try press(win, "ctrl+Page_Up");
    try titleHas(win, "note-30.md");
    try press(win, "ctrl+alt+Right");
    try titleHas(win, "note-30.md");
    try press(win, "F6");
    try titleHas(win, "*Untitled");
    try press(win, "ctrl+Page_Up");
    try titleHas(win, "note-29.md");
    try typed(win, "x");
    try titleHas(win, "*note-29.md");
    try press(win, "ctrl+alt+Right");
    pumpFor(500);
    shot("halves");
    const two = try saved("two halves", {}, struct {
        fn ok(_: void, s: session.State) bool {
            return s.halves.len == 2 and s.halves[1].files.len == 2 and s.focused == 1 and s.halves[1].active == 1;
        }
    }.ok);
    two.deinit();
    // What was typed before the move is undone after it.
    try press(win, "ctrl+z");
    try titleHas(win, "note-29.md - ");
    if (!cleanTitle(win)) return wrong("the text typed before the move is not undone after it", .{});
    try press(win, "ctrl+Page_Up");
    try titleHas(win, "*note-30.md");
    try press(win, "F6");
    try titleHas(win, "*Untitled");
    const state = try saved("both halves as they are left", {}, struct {
        fn ok(_: void, s: session.State) bool {
            if (s.halves.len != 2 or s.focused != 0) return false;
            const changed = s.halves[1].files;
            return changed.len == 2 and s.halves[1].active == 0 and kept(changed[0].text, CHANGE) and s.halves[0].files.len == FILES - 1;
        }
    }.ok);
    say("two halves, with their tabs and their undo steps", .{});
    return state;
}

/// Closing the half brings its tabs back behind the others.
fn fold(win: u32) !void {
    try press(win, "F6");
    try titleHas(win, "note-30.md");
    try press(win, "ctrl+shift+r");
    try titleHas(win, "*Untitled");
    const s = try saved("one half", {}, struct {
        fn ok(_: void, s: session.State) bool {
            return s.halves.len == 1 and s.halves[0].files.len == FILES + 1 and std.mem.endsWith(u8, s.halves[0].files[FILES].spec, "note-29.md");
        }
    }.ok);
    s.deinit();
    say("closing a half keeps its documents", .{});
}

/// End the editor each way and start it without files: nothing differs, and nothing was asked.
fn comesBack(first: u32, want: session.State, front: []const u8) !u32 {
    var win = first;
    for ([_]Ending{ .close, .term, .kill }) |how| {
        try end(0, win, how);
        const before = inode();
        win = try start(0, &.{});
        const now = try savedAgain(before);
        defer now.deinit();
        try same(want, now.value, @tagName(how));
        try titleHas(win, front);
        say("back after {s}", .{@tagName(how)});
    }
    shot("back");
    var buf: [256]u8 = undefined;
    if (holds(notePath(&buf, 30), CHANGE)) return wrong("the change was written to the file", .{});
    return win;
}

/// The list of open documents has no key of its own; as config and as `press` spells it.
const LIST_KEY = [2][]const u8{ "<Control><Alt>j", "ctrl+alt+j" };

fn configure(rt: [:0]const u8) !void {
    var buf: [192]u8 = undefined;
    _ = c.mkdir((try std.fmt.bufPrintSentinel(&buf, "{s}/sketerm", .{rt}, 0)).ptr, 0o700);
    const f = c.fopen((try std.fmt.bufPrintSentinel(&buf, "{s}/sketerm/config.conf", .{rt}, 0)).ptr, "w") orelse return wrong("no config file", .{});
    defer _ = c.fclose(f);
    _ = c.fprintf(f, "editor_keybind.list_tabs = %s\n", LIST_KEY[0].ptr);
}

/// The row of tabs by keyboard. It starts and ends at the note, and the order of use survived the restarts.
fn alongTheRow(win: u32) !void {
    for ([_][2][]const u8{
        .{ "ctrl+Tab", "note-30.md" },
        .{ "ctrl+Tab", "*Untitled (" ++ NOTE ++ ")" },
        .{ "ctrl+Page_Up", "note-30.md" },
        .{ "ctrl+Page_Up", "note-29.md" },
        .{ "ctrl+Page_Down", "note-30.md" },
        // Round the end of the row.
        .{ "ctrl+Page_Down", "*Untitled" },
        .{ "ctrl+Page_Down", "note-01.md" },
        .{ "ctrl+Page_Up", "*Untitled" },
    }) |step| {
        try press(win, step[0]);
        try titleHas(win, step[1]);
    }
    // The list: type, Enter, and back.
    const app = drive.?;
    try press(win, LIST_KEY[1]);
    const t0 = clock.nowMs();
    const popup = while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(100);
        const id = for (app.windows.items) |w| {
            if (w.popup and w.w > 0) break w.id;
        } else continue;
        break id;
    } else return wrong("no list of documents", .{});
    pumpFor(500);
    try typed(popup, "note-12");
    pumpFor(300);
    shot("list");
    try press(popup, "Return");
    try titleHas(win, "note-12.md");
    try press(win, "ctrl+Tab");
    try titleHas(win, "*Untitled");
    say("the row and the list go where they say", .{});
}

/// A file that is gone keeps its tab. One that changed under an unsaved change keeps both texts.
fn filesMoved(first: u32, want: session.State) !u32 {
    try end(0, first, .close);
    var gone_buf: [256]u8 = undefined;
    const gone = notePath(&gone_buf, 7);
    _ = c.unlink(gone.ptr);
    var buf: [256]u8 = undefined;
    const changed = notePath(&buf, 30);
    try put(changed, "another program wrote this\n");
    const before = inode();
    const win = try start(0, &.{});
    const now = try savedAgain(before);
    defer now.deinit();
    try same(want, now.value, "files that moved on");
    if (!kept(find(now.value, "note-30.md").?.text, CHANGE)) return wrong("the unsaved change is lost", .{});
    if (!holds(changed, "another program")) return wrong("the file on disk was overwritten", .{});
    say("a missing file keeps its tab, a changed one both texts", .{});
    return win;
}

/// The one word typed at the start of a note both halves show.
const HEAD = "typed_in_the_other_half";

/// One note in both halves: what is typed in one is there in the other, each has its own caret, one undo takes it
/// back from either, and closing one of the two asks nothing and loses nothing.
fn inBoth(first: u32) !u32 {
    var win = first;
    try press(win, "ctrl+Page_Up");
    if (!cleanTitle(win)) return wrong("the note beside the unsaved one is unsaved too", .{});
    try press(win, "ctrl+Home");
    try press(win, "Down");
    try press(win, "Down");
    const One = struct {
        fn front(half: model.PaneState) model.FileState {
            return half.files[@intCast(half.active)];
        }

        fn alone(_: void, s: session.State) bool {
            return s.halves.len == 1 and front(s.halves[0]).cursor > 0 and front(s.halves[0]).text.len == 0 and front(s.halves[0]).spec.len > 0;
        }

        /// The caret of the half that was there first, that of the new one, and whether the word is in the text.
        const Want = struct { spec: []const u8, first: u64, second: u64, word: bool };

        fn twice(w: Want, s: session.State) bool {
            if (s.halves.len != 2 or s.halves[1].files.len != 1) return false;
            const a = front(s.halves[0]);
            const b = front(s.halves[1]);
            if (!std.mem.eql(u8, a.spec, w.spec) or !std.mem.eql(u8, b.spec, w.spec) or !std.mem.eql(u8, a.text, b.text)) return false;
            return a.cursor == w.first and b.cursor == w.second and (a.text.len > 0) == w.word and (!w.word or kept(a.text, HEAD));
        }
    };
    const was = try saved("a clean note in front", {}, One.alone);
    defer was.deinit();
    const note = One.front(was.value.halves[0]);
    const name = std.fs.path.basename(note.spec);
    const at = note.cursor;

    try press(win, "shift+F6");
    try titleHas(win, name);
    (try saved("the note in both halves, at the same place", One.Want{ .spec = note.spec, .first = at, .second = at, .word = false }, One.twice)).deinit();
    try press(win, "ctrl+Home");
    try typed(win, HEAD);
    try titleHas(win, "*");
    (try saved("the caret of the first half behind the word", One.Want{ .spec = note.spec, .first = at + HEAD.len, .second = HEAD.len, .word = true }, One.twice)).deinit();
    shot("both");

    // Read in the half nobody typed in.
    try press(win, "F6");
    try titleHas(win, "*");
    try press(win, "ctrl+a");
    try press(win, "ctrl+c");
    const asked = clock.nowMs();
    while (drive.?.clip_offer == null and clock.nowMs() - asked < STEP_MS) pumpFor(50);
    const text = drive.?.getClipboard(5000) catch |err| return wrong("nothing was copied in the other half ({s})", .{@errorName(err)});
    defer g_alloc.free(text);
    if (!std.mem.startsWith(u8, text, HEAD ++ "# Note")) return wrong("the other half has \"{s}\"", .{text[0..@min(text.len, 60)]});

    // Taken back there too, and done again.
    try press(win, "ctrl+z");
    if (!cleanTitle(win)) return wrong("one undo does not take back what the other half typed", .{});
    try press(win, "ctrl+y");
    try titleHas(win, "*");
    try press(win, "ctrl+Home");
    try press(win, "Down");
    const line2 = std.mem.indexOfScalar(u8, text, '\n').? + 1;
    const state = try saved("two carets in one unsaved text", One.Want{ .spec = note.spec, .first = line2, .second = 0, .word = true }, One.twice);
    defer state.deinit();
    win = try comesBack(win, state.value, name);

    // The first view goes: no question, and the text is still open and unsaved in the other.
    try press(win, "ctrl+w");
    (try saved("the note in the second half alone", note.spec, struct {
        fn ok(spec: []const u8, s: session.State) bool {
            if (s.halves.len != 2 or s.halves[0].files.len != FILES or s.halves[1].files.len != 1) return false;
            const b = s.halves[1].files[0];
            return std.mem.eql(u8, b.spec, spec) and kept(b.text, HEAD);
        }
    }.ok)).deinit();
    try press(win, "F6");
    try titleHas(win, "*");
    try press(win, "ctrl+shift+r");
    (try saved("one half again", {}, struct {
        fn ok(_: void, s: session.State) bool {
            return s.halves.len == 1 and s.halves[0].files.len == FILES + 1 and kept(s.halves[0].files[FILES].text, HEAD);
        }
    }.ok)).deinit();
    say("one note in both halves: one text, two carets", .{});
    return win;
}

/// A second window of the SAME program (one bus name, so the launch lands in the first): its tabs are not the
/// session's, and what is typed there goes to the first window when it closes.
fn windowBeside(first: u32) !void {
    if (c.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return say("no session bus: a second window of one program is not checked", .{});
    const app = drive.?;
    const pid = c.fork();
    if (pid < 0) return wrong("fork", .{});
    if (pid == 0) {
        platform.dieWithParent();
        asClient(children[0]);
        const argv = [_:null]?[*:0]const u8{ bindir.path(.sketerm), "editor", "--new-window", null };
        _ = c.execv(bindir.path(.sketerm), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    var status: c_int = -1;
    const t0 = clock.nowMs();
    while (c.waitpid(pid, &status, c.WNOHANG) != pid) {
        pumpFor(50);
        if (clock.nowMs() - t0 < STEP_MS) continue;
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, &status, 0);
        return wrong("the launch did not land in the running program", .{});
    }
    const beside = while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(100);
        const id = for (app.windows.items) |w| {
            if (!w.popup and w.id != first and w.w > 0 and w.title != null) break w.id;
        } else continue;
        break id;
    } else return wrong("no second window", .{});
    app.focusWindow(beside) catch {};
    try titleHas(beside, "Untitled");
    try typed(beside, "typed in the window beside");
    try press(beside, "ctrl+q");
    try titleHas(first, "*Untitled (typed in the window beside)");
    const s = try saved("the text of the window beside", {}, struct {
        fn ok(_: void, s: session.State) bool {
            const files = s.halves[0].files;
            return files.len == FILES + 2 and kept(files[files.len - 1].text, "typed in the window beside");
        }
    }.ok);
    s.deinit();
    say("text of a second window goes to the first", .{});
}

/// A second program: it starts empty, keeps what is typed, and the first gets it at its next start.
fn twoPrograms(first: u32) !void {
    const had = blk: {
        const s = session.load(g_alloc) catch null orelse return wrong("no session", .{});
        defer s.deinit();
        break :blk s.value.halves[0].files.len;
    };
    const before = inode();
    const other = try start(1, &.{});
    try titleHas(other, "Untitled");
    try typed(other, "typed beside it");
    pumpFor(2500);
    if (inode() != before) return wrong("a second program wrote the session", .{});
    try end(1, other, .close);
    try end(0, first, .close);
    const again = inode();
    const win = try start(0, &.{});
    const now = try savedAgain(again);
    defer now.deinit();
    const files = now.value.halves[0].files;
    if (files.len != had + 1) return wrong("{d} tabs after two programs, not {d}", .{ files.len, had + 1 });
    if (!kept(files[files.len - 1].text, "typed beside it")) return wrong("the text of the second program is lost", .{});
    say("text of a second program comes along", .{});
    try end(0, win, .close);

    var buf: [256]u8 = undefined;
    const extra = std.fmt.bufPrintSentinel(&buf, "{s}/extra.md", .{g_notes}, 0) catch return wrong("path", .{});
    try put(extra, "opened by name\n");
    const last = try start(0, &.{extra});
    try titleHas(last, "extra.md");
    const all = try saved("the session and the file that was named", had, struct {
        fn ok(n: usize, s: session.State) bool {
            const f = s.halves[0].files;
            return f.len == n + 2 and s.halves[0].active == n + 1 and std.mem.endsWith(u8, f[n + 1].spec, "/extra.md");
        }
    }.ok);
    all.deinit();
    say("a start with a file has the session too", .{});
    try end(0, last, .close);
}

/// A start that arrives while the program is closing opens its file all the same, in the folder it was given; and
/// when closing never ends, it does not wait for that.
fn whileClosing(slow_ms: [:0]const u8, first_ends: bool) !void {
    if (c.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return say("no session bus: a start while closing is not checked", .{});
    _ = c.setenv("SKETERM_TEST_SLOW_CLOSE_MS", slow_ms.ptr, 1);
    _ = try start(0, &.{});
    _ = unsetEnv("SKETERM_TEST_SLOW_CLOSE_MS");
    const first = children[0];
    _ = c.kill(first, c.SIGTERM);
    pumpFor(400);
    var newest: u32 = 0;
    for (drive.?.windows.items) |w| newest = @max(newest, w.id);
    const t0 = clock.nowMs();
    const pid = c.fork();
    if (pid < 0) return wrong("fork", .{});
    if (pid == 0) {
        platform.dieWithParent();
        asClient(first);
        if (c.chdir(g_notes.ptr) != 0) c._exit(126);
        const argv = [_:null]?[*:0]const u8{ bindir.path(.sketerm), "editor", "note-07.md", null };
        _ = c.execv(bindir.path(.sketerm), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    children[1] = pid;
    var status: c_int = 0;
    while (clock.nowMs() - t0 < STEP_MS) {
        pumpFor(100);
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) {
            children[1] = 0;
            return wrong("a start while closing ended (status {x}), and its file is lost", .{@as(c_uint, @bitCast(status))});
        }
        const win = for (drive.?.windows.items) |w| {
            if (!w.popup and w.id > newest and w.w > 0) if (w.title) |title| if (std.mem.indexOf(u8, title, "note-07.md") != null) break w.id;
        } else continue;
        const gone = c.waitpid(first, &status, c.WNOHANG) == first;
        if (gone) children[0] = 0;
        if (gone != first_ends) return wrong("the first program {s}", .{if (gone) "ended" else "is still there"});
        say("a start while closing for {s} ms opened its file after {d} ms", .{ slow_ms, clock.nowMs() - t0 });
        return end(1, win, .close);
    }
    return wrong("a start while closing opened nothing", .{});
}

fn run() !void {
    const f = try fill();
    defer f.state.deinit();
    var win = try comesBack(f.win, f.state.value, "*Untitled");
    try alongTheRow(win);
    const halves = try split(win);
    defer halves.deinit();
    win = try comesBack(win, halves.value, "*Untitled");
    win = try filesMoved(win, halves.value);
    try fold(win);
    win = try inBoth(win);
    try windowBeside(win);
    try twoPrograms(win);
    try whileClosing("1500", true);
    try whileClosing("60000", false);
}

// ── the rig ───────────────────────────────────────────────────────

fn setUp(rt: [:0]const u8) !void {
    const mux_pid = c.fork();
    if (mux_pid < 0) return wrong("mux fork", .{});
    if (mux_pid == 0) {
        platform.dieWithParent();
        const argv = [_:null]?[*:0]const u8{ bindir.path(.@"sketerm-mux"), "--broker", null };
        _ = c.execv(bindir.path(.@"sketerm-mux"), @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    daemon_pid = mux_pid;
    const Sock = struct {
        var buf: [256]u8 = undefined;
    };
    const mux_sock = std.fmt.bufPrintSentinel(&Sock.buf, "{s}/sketerm/mux.sock", .{rt}, 0) catch return wrong("sock path", .{});
    var waited: u32 = 0;
    while (c.access(mux_sock.ptr, c.F_OK) != 0) : (waited += 1) {
        if (waited > 100) return wrong("private mux socket never appeared", .{});
        _ = c.usleep(50_000);
    }
    g_mux_sock = mux_sock;

    const r = smokecli.runDisplayCli(g_alloc, &.{ "create", "--name", SESSION, "--ttl", TTL, "--size", "1600x1000", "--json", "--socket", mux_sock });
    defer g_alloc.free(r.out);
    if (r.code != 0) return wrong("display create failed", .{});
    display_ready = true;
    var parsed = std.json.parseFromSlice(smokecli.CreateReply, g_alloc, r.out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return wrong("display create JSON", .{});
    defer parsed.deinit();
    const wl = parsed.value.environment.WAYLAND_DISPLAY;
    if (wl.len == 0 or wl[0] != '/') return wrong("no absolute WAYLAND_DISPLAY", .{});
    _ = std.fmt.bufPrintSentinel(&g_wl, "{s}", .{wl}, 0) catch return wrong("WAYLAND_DISPLAY too long", .{});
    // The viewer comes BEFORE the GUI: an unattended hub never configures the window it is handed.
    drive = appdrive.App.attachExisting(g_alloc, SESSION, null, mux_sock, null) catch return wrong("could not attach a viewer", .{});
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa_state.deinit();
    g_alloc = gpa_state.allocator();
    if (!bindir.init(init.args.vector)) return 1;
    if (platform.is_macos) {
        say("skipped (no Wayland display sessions on macOS)", .{});
        return 0;
    }
    if (!@import("util/lifetime.zig").arm()) return 1;

    // Short isolated runtime dir: a long socket path cannot bind and the
    // GUI would autostart the INSTALLED daemon (CLAUDE.md).
    var rt_buf: [128]u8 = undefined;
    const rt = std.fmt.bufPrintSentinel(&rt_buf, "/tmp/skes-{d}", .{c.getpid()}, 0) catch return 1;
    _ = c.mkdir(rt.ptr, 0o700);
    for ([_][*:0]const u8{ "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "XDG_STATE_HOME" }) |name| _ = c.setenv(name, rt.ptr, 1);
    for ([_][*:0]const u8{ "SKETERM_SOCKET", "SKETERM_MUX_SOCKET", "SKETERM_SESSION", "SKETERM_PANE_ID", "SKETERM_SESSION_ORIGIN_ID" }) |name| _ = unsetEnv(name);
    defer pathz.removeTree(rt);
    configure(rt) catch return 1;
    // Isolated XDG_CONFIG_HOME races pango/fontconfig unless warmed.
    _ = c.system("fc-cache >/dev/null 2>&1");
    var notes_buf: [160]u8 = undefined;
    g_notes = std.fmt.bufPrintSentinel(&notes_buf, "{s}/notes", .{rt}, 0) catch return 1;
    _ = c.mkdir(g_notes.ptr, 0o755);

    defer teardown();
    setUp(rt) catch return 1;
    run() catch |err| {
        if (err != error.Failed) _ = wrong("{s}", .{@errorName(err)}) catch {};
        return 1;
    };
    say("PASS: the editor comes back as it was left", .{});
    return 0;
}
