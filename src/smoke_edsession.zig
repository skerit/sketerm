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
//! Pictures land in zig-out/smoke-edsession-*.png.

const std = @import("std");
const bindir = @import("smoke/bindir.zig");
const c = @import("c.zig").c;
const clock = @import("util/clock.zig");
const pathz = @import("util/pathz.zig");
const journal = @import("editor/journal.zig");
const session = @import("editor/session.zig");
const model = @import("editor/model.zig");
const rig = @import("smoke/guirig.zig");

const FILES = 30;
/// How long a step may take to reach the session file or the screen.
const STEP_MS = 20_000;

const PARTS = rig.Parts("edsession", &.{ .{ "HALVES", twoHalves }, .{ "BOTH", bothHalves }, .{ "ONE", oneRow }, .{ "BESIDE", besideIt }, .{ "CLOSING", closing } });
pub const SUITE = PARTS.suite;

pub fn main(init: std.process.Init.Minimal) !u8 {
    return rig.mainOf(init, PARTS);
}

fn oneRow() !void {
    const one = try begin();
    try comesBack(one, "*Untitled");
    try alongTheRow();
}

fn twoHalves() !void {
    _ = try begin();
    const halves = try split();
    try comesBack(halves, "*Untitled");
    try filesMoved(halves);
    try fold();
}

fn bothHalves() !void {
    _ = try begin();
    try inBoth();
}

fn besideIt() !void {
    _ = try begin();
    try windowBeside();
    try twoPrograms();
}

fn closing() !void {
    _ = try begin();
    try end(.close);
    try calledFiles();
    try whileClosing("1500", true);
    try whileClosing("60000", false);
}

/// The display, and the editor with everything open.
fn begin() !session.State {
    // What the editor waits after a change before it writes.
    for ([_][*:0]const u8{ "SKETERM_EDITOR_SESSION_MS", "SKETERM_EDITOR_JOURNAL_MS" }) |name| _ = c.setenv(name, "300", 1);
    _ = try rig.file("sketerm/config.conf", "editor_keybind.list_tabs = " ++ LIST_KEY[0] ++ "\nkeybind.restart = " ++ RESTART_KEY[0] ++ "\n");
    try rig.open("1600x1000");
    return fill();
}

// ── files ─────────────────────────────────────────────────────────

fn note(n: usize) []const u8 {
    return std.fmt.allocPrint(rig.arena, "notes/note-{d:0>2}.md", .{n}) catch @panic("out of memory");
}

fn holds(rel: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, rig.read(rig.path("{s}", .{rel})) orelse return false, needle) != null;
}

/// The record `key` holds `needle`.
fn kept(key: []const u8, needle: []const u8) bool {
    var rec = journal.read(rig.allocator, key) catch return false;
    defer rec.deinit(rig.allocator);
    return std.mem.indexOf(u8, rec.content, needle) != null;
}

// ── the program ───────────────────────────────────────────────────

/// Start `sketerm editor` with `files`, in the last window's place. A second program beside the first has an
/// application id of its own.
fn start(files: []const [*:0]const u8, env: []const rig.Env) !void {
    try rig.start(.{
        .args = try std.mem.concat(rig.arena, [*:0]const u8, &.{ &.{"editor"}, files }),
        .env = try std.mem.concat(rig.arena, rig.Env, &.{ &.{.{ "SKETERM_VERIFY_EDITOR_TEARDOWN", "1" }}, env }),
        .socket = null,
    });
    try rig.app.focusWindow(rig.win);
}

const Ending = enum { close, term, kill };

/// End the program. A close and a SIGTERM must end it by itself, with status 0 and no question.
fn end(how: Ending) !void {
    switch (how) {
        .close => try press("ctrl+q"),
        .term => _ = c.kill(rig.pid, c.SIGTERM),
        .kill => _ = c.kill(rig.pid, c.SIGKILL),
    }
    const status = try rig.ended();
    if (how != .kill and status != 0) return rig.fail("the editor ended badly ({s}, status {x})", .{ @tagName(how), @as(c_uint, @bitCast(status)) });
}

fn press(chord: []const u8) !void {
    try rig.app.pressKey(rig.win, chord);
}

fn typed(text: []const u8) !void {
    try rig.app.typeText(rig.win, text);
}

fn title() []const u8 {
    return (rig.app.winById(rig.win) orelse return "").title orelse "";
}

fn titleHas(want: []const u8) !void {
    var wait = rig.within(STEP_MS);
    while (wait.more()) if (std.mem.indexOf(u8, title(), want) != null) return;
    return rig.fail("the title is \"{s}\", not \"{s}\"", .{ title(), want });
}

/// Wait until the document in front has nothing unsaved.
fn clean(what: []const u8) !void {
    var wait = rig.within(5_000);
    while (wait.more()) if (title().len > 0 and title()[0] != '*') return;
    return rig.fail("{s}: the title is \"{s}\"", .{ what, title() });
}

// ── the session file ──────────────────────────────────────────────

fn inode() u64 {
    const path = session.filePath(rig.arena) catch return 0;
    var z: [4096]u8 = undefined;
    var st: c.struct_stat = undefined;
    if (c.stat(pathz.pathZ(&z, path) catch return 0, &st) != 0) return 0;
    return @intCast(st.st_ino);
}

fn load() ?session.State {
    return ((session.load(rig.arena) catch return null) orelse return null).value;
}

/// The session once `ok` likes it.
fn saved(comptime what: []const u8, ctx: anytype, ok: *const fn (@TypeOf(ctx), session.State) bool) !session.State {
    var wait = rig.within(STEP_MS);
    while (wait.more()) if (load()) |s| if (ok(ctx, s)) return s;
    return rig.fail("the session never showed {s}", .{what});
}

/// The session a program that has just started writes about itself.
fn savedAgain(before: u64) !session.State {
    var wait = rig.within(STEP_MS);
    while (wait.more()) if (inode() != before) if (load()) |s| return s;
    return rig.fail("the editor did not write its session after starting", .{});
}

fn same(want: session.State, got: session.State, after: []const u8) !void {
    if (want.halves.len != got.halves.len) return rig.fail("{s}: {d} halves, not {d}", .{ after, got.halves.len, want.halves.len });
    if (want.width != got.width or want.height != got.height)
        return rig.fail("{s}: window {d}x{d}, not {d}x{d}", .{ after, got.width, got.height, want.width, want.height });
    if (want.focused != got.focused or want.stacked != got.stacked) return rig.fail("{s}: the halves differ", .{after});
    if (@abs(want.share - got.share) > 0.02) return rig.fail("{s}: the halves share {d:.3}, not {d:.3}", .{ after, got.share, want.share });
    for (want.halves, got.halves, 0..) |w, g, h| {
        if (w.files.len != g.files.len) return rig.fail("{s}: half {d} has {d} tabs, not {d}", .{ after, h, g.files.len, w.files.len });
        if (w.active != g.active) return rig.fail("{s}: half {d} shows tab {d}, not {d}", .{ after, h, g.active, w.active });
        for (w.files, g.files, 0..) |x, y, i| {
            if (!std.mem.eql(u8, x.spec, y.spec)) return rig.fail("{s}: tab {d} is {s}, not {s}", .{ after, i, y.spec, x.spec });
            if (!std.mem.eql(u8, x.text, y.text)) return rig.fail("{s}: tab {d} has text {s}, not {s}", .{ after, i, y.text, x.text });
            if (x.cursor != y.cursor) return rig.fail("{s}: caret of tab {d} at {d}, not {d}", .{ after, i, y.cursor, x.cursor });
            if (x.top_line != y.top_line) return rig.fail("{s}: tab {d} scrolled to {d}, not {d}", .{ after, i, y.top_line, x.top_line });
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
fn fill() !session.State {
    var paths: [FILES][*:0]const u8 = undefined;
    for (&paths, 1..) |*p, n| {
        var text: std.ArrayList(u8) = .empty;
        try text.print(rig.arena, "# Note {d}\n", .{n});
        for (0..n * 10) |l| try text.print(rig.arena, "Line {d} of note {d}\n", .{ l, n });
        p.* = try rig.file(note(n), text.items);
    }
    try start(&paths, &.{});
    try titleHas("note-30.md");
    try rig.resize(1100, 800);
    // The caret stays on line 3; the text is scrolled far below it.
    try press("ctrl+Home");
    try press("Down");
    try press("Down");
    try typed(CHANGE);
    rig.settle();
    try rig.app.scroll(rig.win, 500, 400, 0, 20);
    rig.settle();
    try press("ctrl+n");
    try typed(NOTE);
    const state = try saved("the change and the note", {}, struct {
        fn ok(_: void, s: session.State) bool {
            const new = find(s, "") orelse return false;
            const changed = find(s, "note-30.md") orelse return false;
            return new.cursor == NOTE.len and kept(new.text, NOTE) and kept(changed.text, CHANGE) and changed.top_line > 0;
        }
    }.ok);
    if (state.halves.len != 1 or state.halves[0].files.len != FILES + 1)
        return rig.fail("{d} tabs in the session, not {d}", .{ state.halves[0].files.len, FILES + 1 });
    if (state.halves[0].active != FILES) return rig.fail("the note is not the active tab", .{});
    rig.shot("filled", .{});
    rig.say("30 files, a change and a note are open", .{});
    return state;
}

/// Three documents go to the other half, one above the other, and back; two stay there. The note ends in front of
/// the first half and the change of note 30 in the second. Their unsaved text and undo steps go along.
fn split() !session.State {
    try press("ctrl+Page_Up");
    try titleHas("note-30.md");
    try press("ctrl+alt+Right");
    try titleHas("note-30.md");
    try press("F6");
    try titleHas("*Untitled");
    try press("ctrl+Page_Up");
    try titleHas("note-29.md");
    try typed("x");
    try titleHas("*note-29.md");
    try press("ctrl+alt+Right");
    _ = try saved("two halves", {}, struct {
        fn ok(_: void, s: session.State) bool {
            return s.halves.len == 2 and s.halves[1].files.len == 2 and s.focused == 1 and s.halves[1].active == 1;
        }
    }.ok);
    rig.shot("halves", .{});
    // What was typed before the move is undone after it.
    try press("ctrl+z");
    try clean("the text typed before the move is not undone after it");
    try titleHas("note-29.md - ");
    try press("ctrl+Page_Up");
    try titleHas("*note-30.md");
    try press("F6");
    try titleHas("*Untitled");
    const state = try saved("both halves as they are left", {}, struct {
        fn ok(_: void, s: session.State) bool {
            if (s.halves.len != 2 or s.focused != 0) return false;
            const changed = s.halves[1].files;
            return changed.len == 2 and s.halves[1].active == 0 and kept(changed[0].text, CHANGE) and s.halves[0].files.len == FILES - 1;
        }
    }.ok);
    rig.say("two halves, with their tabs and their undo steps", .{});
    return state;
}

/// Closing the half brings its tabs back behind the others.
fn fold() !void {
    try press("F6");
    try titleHas("note-30.md");
    try press("ctrl+shift+r");
    try titleHas("*Untitled");
    _ = try saved("one half", {}, struct {
        fn ok(_: void, s: session.State) bool {
            return s.halves.len == 1 and s.halves[0].files.len == FILES + 1 and std.mem.endsWith(u8, s.halves[0].files[FILES].spec, "note-29.md");
        }
    }.ok);
    rig.say("closing a half keeps its documents", .{});
}

/// End the editor each way and start it without files: nothing differs, and nothing was asked.
fn comesBack(want: session.State, front: []const u8) !void {
    for ([_]Ending{ .close, .term, .kill }) |how| {
        try end(how);
        const before = inode();
        try start(&.{}, &.{});
        try same(want, try savedAgain(before), @tagName(how));
        try titleHas(front);
        rig.say("back after {s}", .{@tagName(how)});
    }
    rig.shot("back", .{});
    if (holds(note(30), CHANGE)) return rig.fail("the change was written to the file", .{});
}

/// The list of open documents has no key of its own; as config and as `press` spells it.
const LIST_KEY = [2][]const u8{ "<Control><Alt>j", "ctrl+alt+j" };
/// Neither has Restart.
const RESTART_KEY = [2][]const u8{ "<Control><Alt>k", "ctrl+alt+k" };

/// The row of tabs by keyboard. It starts and ends at the note, and the order of use survived the restarts.
fn alongTheRow() !void {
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
        try press(step[0]);
        try titleHas(step[1]);
    }
    // The list: type, Enter, and back.
    try press(LIST_KEY[1]);
    const list = try rig.popup("the list of documents");
    try rig.app.typeText(list, "note-12");
    rig.settle();
    rig.shot("list", .{});
    try rig.app.pressKey(list, "Return");
    try titleHas("note-12.md");
    try press("ctrl+Tab");
    try titleHas("*Untitled");
    rig.say("the row and the list go where they say", .{});
}

/// A file that is gone keeps its tab. One that changed under an unsaved change keeps both texts.
fn filesMoved(want: session.State) !void {
    try end(.close);
    _ = c.unlink(rig.path("{s}", .{note(7)}));
    _ = try rig.file(note(30), "another program wrote this\n");
    const before = inode();
    try start(&.{}, &.{});
    const now = try savedAgain(before);
    try same(want, now, "files that moved on");
    if (!kept(find(now, "note-30.md").?.text, CHANGE)) return rig.fail("the unsaved change is lost", .{});
    if (!holds(note(30), "another program")) return rig.fail("the file on disk was overwritten", .{});
    try titleHas("*Untitled");
    // The file is read when its tab is shown, and the tab outlives that.
    try press(LIST_KEY[1]);
    const list = try rig.popup("the list of documents");
    // Enter comes at once, as from a quick hand: it means what was typed.
    try rig.app.typeText(list, "note-07");
    try rig.app.pressKey(list, "Return");
    try titleHas("note-07.md");
    _ = try saved("the tab of a missing file in front", {}, struct {
        fn ok(_: void, s: session.State) bool {
            for (s.halves) |h| if (std.mem.endsWith(u8, h.files[@intCast(h.active)].spec, "note-07.md")) return true;
            return false;
        }
    }.ok);
    try press("ctrl+Tab");
    try titleHas("*Untitled");
    rig.say("a missing file keeps its tab, a changed one both texts", .{});
}

/// The one word typed at the start of a note both halves show.
const HEAD = "typed_in_the_other_half";

/// One note in both halves: what is typed in one is there in the other, each has its own caret, one undo takes it
/// back from either, and closing one of the two asks nothing and loses nothing.
fn inBoth() !void {
    try press("ctrl+Page_Up");
    try titleHas("*note-30.md");
    try press("ctrl+Page_Up");
    try clean("the note beside the unsaved one is unsaved too");
    // The file is read now that its tab is shown, and until then a key moves nothing.
    rig.settle();
    try press("ctrl+Home");
    try press("Down");
    try press("Down");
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
    const both = One.front((try saved("a clean note in front", {}, One.alone)).halves[0]);
    const name = std.fs.path.basename(both.spec);
    const at = both.cursor;

    try press("shift+F6");
    try titleHas(name);
    _ = try saved("the note in both halves, at the same place", One.Want{ .spec = both.spec, .first = at, .second = at, .word = false }, One.twice);
    try press("ctrl+Home");
    try typed(HEAD);
    try titleHas("*");
    _ = try saved("the caret of the first half behind the word", One.Want{ .spec = both.spec, .first = at + HEAD.len, .second = HEAD.len, .word = true }, One.twice);
    rig.shot("both", .{});

    // Read in the half nobody typed in.
    try press("F6");
    try titleHas("*");
    try press("ctrl+a");
    try press("ctrl+c");
    var wait = rig.within(STEP_MS);
    while (rig.app.clip_offer == null and wait.more()) {}
    const text = rig.app.getClipboard(5000) catch |err| return rig.fail("nothing was copied in the other half ({s})", .{@errorName(err)});
    defer rig.allocator.free(text);
    if (!std.mem.startsWith(u8, text, HEAD ++ "# Note")) return rig.fail("the other half has \"{s}\"", .{text[0..@min(text.len, 60)]});

    // Taken back there too, and done again.
    try press("ctrl+z");
    try clean("one undo does not take back what the other half typed");
    try press("ctrl+y");
    try titleHas("*");
    try press("ctrl+Home");
    try press("Down");
    const line2 = std.mem.indexOfScalar(u8, text, '\n').? + 1;
    try comesBack(try saved("two carets in one unsaved text", One.Want{ .spec = both.spec, .first = line2, .second = 0, .word = true }, One.twice), name);

    // The first view goes: no question, and the text is still open and unsaved in the other.
    try press("ctrl+w");
    _ = try saved("the note in the second half alone", both.spec, struct {
        fn ok(spec: []const u8, s: session.State) bool {
            if (s.halves.len != 2 or s.halves[0].files.len != FILES or s.halves[1].files.len != 1) return false;
            const b = s.halves[1].files[0];
            return std.mem.eql(u8, b.spec, spec) and kept(b.text, HEAD);
        }
    }.ok);
    try press("F6");
    try titleHas("*");
    try press("ctrl+shift+r");
    _ = try saved("one half again", {}, struct {
        fn ok(_: void, s: session.State) bool {
            return s.halves.len == 1 and s.halves[0].files.len == FILES + 1 and kept(s.halves[0].files[FILES].text, HEAD);
        }
    }.ok);
    rig.say("one note in both halves: one text, two carets", .{});
}

/// Start the program once more under the name of the one that runs, in the folder with the notes.
fn startAgain(comptime args: []const u8) !c.pid_t {
    return rig.spawn(&.{ "sh", "-c", "cd \"$1\" && exec \"$0\" editor " ++ args, bindir.path(.sketerm), rig.path("notes", .{}) }, &.{
        .{ "SKETERM_APP_ID", rig.app_id }, .{ "SKETERM_VERIFY_EDITOR_TEARDOWN", "1" },
    });
}

fn noBus(what: []const u8) bool {
    if (c.getenv("DBUS_SESSION_BUS_ADDRESS") != null) return false;
    rig.say("no session bus: {s} is not checked", .{what});
    return true;
}

/// A second window of the SAME program (one bus name, so the launch lands in the first): its tabs are not the
/// session's, and what is typed there goes to the first window when it closes.
fn windowBeside() !void {
    if (noBus("a second window of one program")) return;
    var first = rig.win;
    const before = rig.newestWindow();
    const launch = try startAgain("--new-window");
    var status: c_int = -1;
    var wait = rig.within(STEP_MS);
    while (wait.more()) {
        if (rig.isOver(launch, &status)) break;
    } else return rig.fail("the launch did not land in the running program", .{});
    rig.win = while (wait.more()) {
        if (rig.newWindow(before)) |id| break id;
    } else return rig.fail("no second window", .{});
    try rig.app.focusWindow(rig.win);
    try titleHas("Untitled");
    try typed("typed in the window beside");
    first = try restarted("*Untitled (typed in the window beside)");
    try press("ctrl+q");
    rig.win = first;
    try titleHas("*Untitled (typed in the window beside)");
    _ = try saved("the text of the window beside", {}, struct {
        fn ok(_: void, s: session.State) bool {
            const files = s.halves[0].files;
            return files.len == FILES + 2 and kept(files[files.len - 1].text, "typed in the window beside");
        }
    }.ok);
    rig.say("text of a second window goes to the first", .{});
}

/// Restart the program from the window beside, whose title is `beside`: it is there again as `rig.win`, and the
/// answer is the window that has the session.
fn restarted(beside: []const u8) !u32 {
    const had = load() orelse return rig.fail("no session", .{});
    const before = rig.newestWindow();
    const wrote = inode();
    try press(RESTART_KEY[1]);
    var both: [2]u32 = .{ 0, 0 };
    var wait = rig.within(STEP_MS);
    while (wait.more()) {
        both = .{ 0, 0 };
        for (rig.app.windows.items) |w| if (!w.popup and w.id > before and w.frames > 0) {
            const its = w.title orelse continue;
            both[@intFromBool(std.mem.eql(u8, its[0..@min(its.len, beside.len)], beside))] = w.id;
        };
        if (both[0] != 0 and both[1] != 0) break;
    } else return rig.fail("a restart brought back {s}", .{if (both[0] != 0) "one window" else "nothing"});
    var status: c_int = 0;
    if (rig.isOver(rig.pid, &status)) return rig.fail("the program ended (status {x})", .{@as(c_uint, @bitCast(status))});
    try same(had, try savedAgain(wrote), "a restart");
    rig.win = both[1];
    try rig.app.focusWindow(rig.win);
    rig.say("both windows are back after a restart", .{});
    return both[0];
}

/// A second program: it starts empty, keeps what is typed, and the first gets it at its next start.
fn twoPrograms() !void {
    const had = (load() orelse return rig.fail("no session", .{})).halves[0].files.len;
    const before = inode();
    const first = .{ rig.win, rig.pid };
    try start(&.{}, &.{});
    try titleHas("Untitled");
    try typed("typed beside it");
    // Longer than an editor waits before it writes.
    rig.pump(1000);
    if (inode() != before) return rig.fail("a second program wrote the session", .{});
    try end(.close);
    rig.win, rig.pid = first;
    try end(.close);
    const again = inode();
    try start(&.{}, &.{});
    const files = (try savedAgain(again)).halves[0].files;
    if (files.len != had + 1) return rig.fail("{d} tabs after two programs, not {d}", .{ files.len, had + 1 });
    if (!kept(files[files.len - 1].text, "typed beside it")) return rig.fail("the text of the second program is lost", .{});
    rig.say("text of a second program comes along", .{});
    try end(.close);

    try start(&.{try rig.file("notes/extra.md", "opened by name\n")}, &.{});
    try titleHas("extra.md");
    _ = try saved("the session and the file that was named", had, struct {
        fn ok(n: usize, s: session.State) bool {
            const f = s.halves[0].files;
            return f.len == n + 2 and s.halves[0].active == n + 1 and std.mem.endsWith(u8, f[n + 1].spec, "/extra.md");
        }
    }.ok);
    rig.say("a start with a file has the session too", .{});
    try end(.close);
}

/// A document called like a word of the command line, a line in it, and an option that has a value.
fn calledFiles() !void {
    var text: std.ArrayList(u8) = .empty;
    for (0..9) |_| try text.appendSlice(rig.arena, "a line\n");
    const file = try rig.file("called/files", text.items);
    const config = rig.path("sketerm/config.conf", .{});
    var back: [4096:0]u8 = undefined;
    if (c.getcwd(&back, back.len) == null or c.chdir(rig.path("called", .{})) != 0) return rig.fail("cannot go to the folder", .{});
    defer _ = c.chdir(&back);
    try start(&.{ "--config", config, "files", "--line", "5" }, &.{});
    try titleHas("files");
    const state = try saved("line 5 of the document", file, struct {
        fn ok(path: [:0]const u8, s: session.State) bool {
            const doc = find(s, path) orelse return false;
            return doc.cursor == 4 * "a line\n".len;
        }
    }.ok);
    if (find(state, config) != null) return rig.fail("the value of --config was opened too", .{});
    rig.say("a document called \"files\" opened at its line, without the value of --config", .{});
    try end(.close);
}

/// A start that arrives while the program is closing opens its file all the same, in the folder it was given; and
/// when closing never ends, it does not wait for that.
fn whileClosing(slow_ms: [:0]const u8, first_ends: bool) !void {
    if (noBus("a start while closing")) return;
    try start(&.{}, &.{.{ "SKETERM_TEST_SLOW_CLOSE_MS", slow_ms }});
    const first = rig.pid;
    const before = rig.newestWindow();
    _ = c.kill(first, c.SIGTERM);
    // Nothing outside the program tells that it is closing now.
    rig.pump(400);
    const t0 = clock.nowMs();
    rig.pid = try startAgain("note-07.md");
    var status: c_int = 0;
    var wait = rig.within(STEP_MS);
    while (wait.more()) {
        if (rig.isOver(rig.pid, &status)) return rig.fail("a start while closing ended (status {x}), and its file is lost", .{@as(c_uint, @bitCast(status))});
        rig.win = rig.newWindow(before) orelse continue;
        if (std.mem.indexOf(u8, title(), "note-07.md") == null) continue;
        const gone = rig.isOver(first, &status);
        if (gone != first_ends) return rig.fail("the first program {s}", .{if (gone) "ended" else "is still there"});
        rig.say("a start while closing for {s} ms opened its file after {d} ms", .{ slow_ms, clock.nowMs() - t0 });
        return end(.close);
    }
    return rig.fail("a start while closing opened nothing", .{});
}
