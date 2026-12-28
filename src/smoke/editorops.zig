//! smoke-e2e stage: editor operations a user reaches only through the
//! keyboard, driven through the real seat and verified by reading the
//! document back (`get-text`).
//!
//! Covered: a command REBOUND in config.conf (`editor_keybind.join_lines
//! = <Control><Alt>j`, written by this stage) runs on its new chord and no
//! longer on its default; the find bar's Replace All (Ctrl+H, Tab to the
//! replace entry, Ctrl+Alt+Enter) is one undo step; Go to Line (Ctrl+G)
//! puts the caret on the line typed; a fold (Ctrl+Shift+[) is stepped
//! over by Down; carets added below (Ctrl+Alt+Down) stand at the same column
//! past a short line and on the next row of a wrapped one; and a project
//! Replace (Ctrl+Shift+H, preview, Ctrl+Enter)
//! edits BUFFERS, open and unopened files alike, writing nothing to disk
//! until Save All. Ctrl+P opens the file whose name was typed in part, at
//! the line typed after it, and Ctrl+P, Enter goes back. In Markdown Enter
//! and Tab write a list, Ctrl+B marks what is typed, and Ctrl with a click
//! follows a link.

const std = @import("std");
const c = @import("../c.zig").c;
const appdrive = @import("../ipc/appdrive.zig");
const clock = @import("../util/clock.zig");
const el = @import("editorlang.zig");
const patience = @import("patience.zig");
const rigwin = @import("rigwin.zig");

/// What this stage adds to config.conf for its rebound command.
const CONFIG_LINE = "editor_keybind.join_lines = <Control><Alt>j\n";

/// The stage's own `join_lines` binding, added to whatever config.conf
/// holds now and taken back out afterwards: earlier full-run stages
/// (config reload, workspace, editor atlas) reset that file, so a line
/// written at rig start does not survive to here.
const Rebind = struct {
    path: [:0]const u8,
    /// The file as it was, null when there was none.
    prior: ?[]u8,

    fn install(ctx: *el.Ctx, rt: []const u8) ?Rebind {
        const a = ctx.a();
        const path = std.fmt.allocPrintSentinel(a, "{s}/sketerm/config.conf", .{rt}, 0) catch return null;
        const prior = readFile(a, path);
        // readFile caps at 4 KiB; a cut copy must never be written back.
        if (prior) |p| if (p.len >= 4096) return null;
        const body = std.mem.concat(a, u8, &.{ prior orelse "", CONFIG_LINE }) catch return null;
        if (!el.writeFile(path, body)) return null;
        if (!reload(ctx)) return null;
        return .{ .path = path, .prior = prior };
    }

    fn restore(self: Rebind, ctx: *el.Ctx) void {
        if (self.prior) |body| {
            _ = el.writeFile(self.path, body);
        } else _ = c.unlink(self.path.ptr);
        _ = reload(ctx);
    }

    /// `reload_config` applies synchronously, so the binding is live once
    /// it answers (the file watcher's own reload changes nothing after).
    fn reload(ctx: *el.Ctx) bool {
        const r = ctx.roundtrip("{\"cmd\":\"action\",\"data\":\"reload_config\"}\n") orelse return false;
        return std.mem.indexOf(u8, r, "\"ok\":true") != null;
    }
};

/// Poll until the document is exactly `want`.
fn waitText(ctx: *el.Ctx, pane: u32, want: []const u8, what: []const u8) ?[]const u8 {
    var waited: u32 = 0;
    var last: []const u8 = "";
    while (waited < patience.wait(10_000)) : (waited += 25) {
        if (ctx.text(pane)) |t| {
            if (std.mem.eql(u8, t, want)) return null;
            last = t;
        }
        _ = ctx.app.pumpOnce(25);
    }
    std.debug.print("smoke-e2e editor-ops: {s}: document is '{s}', want '{s}'\n", .{ what, last, want });
    return what;
}

fn key(ctx: *el.Ctx, spec: []const u8) ?[]const u8 {
    ctx.app.pressKey(null, spec) catch return "injecting a key failed";
    ctx.acted();
    return null;
}

fn typed(ctx: *el.Ctx, text: []const u8) ?[]const u8 {
    ctx.app.typeText(null, text) catch return "typing failed";
    ctx.acted();
    return null;
}

fn readFile(a: std.mem.Allocator, path: []const u8) ?[]u8 {
    var zbuf: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
    const fp = c.fopen(z.ptr, "rb") orelse return null;
    defer _ = c.fclose(fp);
    var buf: [4096]u8 = undefined;
    const n = c.fread(&buf, 1, buf.len, fp);
    return a.dupe(u8, buf[0..n]) catch null;
}

/// Poll until the file on disk reads exactly `want`.
fn waitDisk(ctx: *el.Ctx, path: []const u8, want: []const u8, what: []const u8) ?[]const u8 {
    var waited: u32 = 0;
    var last: []const u8 = "";
    while (waited < patience.wait(10_000)) : (waited += 25) {
        if (readFile(ctx.a(), path)) |t| {
            if (std.mem.eql(u8, t, want)) return null;
            last = t;
        }
        _ = ctx.app.pumpOnce(25);
    }
    std.debug.print("smoke-e2e editor-ops: {s}: disk has '{s}', want '{s}'\n", .{ what, last, want });
    return what;
}

pub fn stage(allocator: std.mem.Allocator, app: *appdrive.App, sock: [:0]const u8, rt: []const u8) ?[]const u8 {
    var ctx = el.Ctx{ .allocator = allocator, .app = app, .sock = sock, .arena = std.heap.ArenaAllocator.init(allocator) };
    defer ctx.arena.deinit();
    defer ctx.panes.deinit(allocator);
    defer ctx.closeAll();
    const a = ctx.a();

    const dir = std.fmt.allocPrint(a, "{s}/edops", .{rt}) catch return "fmt";
    el.mkdir(dir);
    const join = std.fmt.allocPrint(a, "{s}/join.txt", .{dir}) catch return "fmt";
    const find = std.fmt.allocPrint(a, "{s}/find.txt", .{dir}) catch return "fmt";
    const goto = std.fmt.allocPrint(a, "{s}/goto.txt", .{dir}) catch return "fmt";
    const fold = std.fmt.allocPrint(a, "{s}/fold.py", .{dir}) catch return "fmt";
    if (!el.writeFile(join, "a\nb\n") or !el.writeFile(find, "foo x foo y foo\n") or
        !el.writeFile(goto, "l1\nl2\nl3\nl4\n") or !el.writeFile(fold, "def f():\n    a = 1\n    b = 2\nc = 3\n"))
        return "could not write the editor-ops fixtures";

    // ---- a command rebound in config.conf
    const rebind = Rebind.install(&ctx, rt) orelse return "could not rebind join_lines in config.conf";
    defer rebind.restore(&ctx);
    {
        const pane = ctx.open(join) orelse return "new-editor-tab for join.txt failed";
        _ = ctx.waitInfo(pane, 0) orelse return "join.txt never finished loading";
        if (!ctx.focus(pane)) return "could not focus join.txt";
        if (key(&ctx, "ctrl+alt+j")) |e| return e;
        if (waitText(&ctx, pane, "a b\n", "the rebound chord Ctrl+Alt+J did not join the lines")) |e| return e;
        // The override replaced the default: Ctrl+J must not join the
        // remaining newline away.
        if (key(&ctx, "ctrl+j")) |e| return e;
        if (waitText(&ctx, pane, "a b\n", "the default Ctrl+J still ran join_lines after the override")) |e| return e;
    }

    // ---- find bar: Replace All, one undo step
    {
        const pane = ctx.open(find) orelse return "new-editor-tab for find.txt failed";
        _ = ctx.waitInfo(pane, 0) orelse return "find.txt never finished loading";
        if (!ctx.focus(pane)) return "could not focus find.txt";
        if (key(&ctx, "ctrl+h")) |e| return e;
        if (typed(&ctx, "foo")) |e| return e;
        if (key(&ctx, "tab")) |e| return e;
        if (typed(&ctx, "bar")) |e| return e;
        if (key(&ctx, "ctrl+alt+return")) |e| return e;
        if (waitText(&ctx, pane, "bar x bar y bar\n", "Ctrl+Alt+Enter in the find bar did not replace every match")) |e| return e;
        if (key(&ctx, "escape")) |e| return e;
        if (key(&ctx, "ctrl+z")) |e| return e;
        if (waitText(&ctx, pane, "foo x foo y foo\n", "one Ctrl+Z did not undo the whole Replace All")) |e| return e;
    }

    // ---- Go to Line
    {
        const pane = ctx.open(goto) orelse return "new-editor-tab for goto.txt failed";
        _ = ctx.waitInfo(pane, 0) orelse return "goto.txt never finished loading";
        if (!ctx.focus(pane)) return "could not focus goto.txt";
        // All of it before the dialog can be on screen, as fast fingers do on
        // a busy machine: the dialog library drops such keys (`keyhold`).
        app.pressKey(null, "ctrl+g") catch return "injecting ctrl+g failed";
        app.typeText(null, "3") catch return "typing the line failed";
        app.pressKey(null, "return") catch return "injecting Enter failed";
        app.typeText(null, "X") catch return "typing after the jump failed";
        if (waitText(&ctx, pane, "l1\nl2\nXl3\nl4\n", "Ctrl+G 3 did not put the caret on line 3")) |e| return e;
    }

    // ---- a fold is stepped over
    {
        const pane = ctx.open(fold) orelse return "new-editor-tab for fold.py failed";
        _ = ctx.waitInfo(pane, 0) orelse return "fold.py never finished loading";
        if (!ctx.focus(pane)) return "could not focus fold.py";
        if (key(&ctx, "ctrl+shift+[")) |e| return e;
        if (key(&ctx, "down")) |e| return e;
        if (typed(&ctx, "X")) |e| return e;
        if (waitText(&ctx, pane, "def f():\n    a = 1\n    b = 2\nXc = 3\n", "Down after Ctrl+Shift+[ did not step over the folded body")) |e| return e;
    }

    // ---- carets added below: past a short line, then on a wrapped line's next row
    {
        const path = std.fmt.allocPrint(a, "{s}/carets.md", .{dir}) catch return "fmt";
        if (!el.writeFile(path, "abcd\nx\nabcd" ++ &@as([600]u8, @splat('a')) ++ "\n")) return "could not write carets.md";
        const pane = ctx.open(path) orelse return "new-editor-tab for carets.md failed";
        _ = ctx.waitInfo(pane, 0) orelse return "carets.md never finished loading";
        if (!ctx.focus(pane)) return "could not focus carets.md";
        for ([_][]const u8{ "right", "right", "right", "ctrl+alt+down", "ctrl+alt+down", "ctrl+alt+down" }) |k| app.pressKey(null, k) catch return "injecting a key failed";
        app.typeText(null, "X") catch return "typing failed";
        const by = clock.nowMs() + patience.wait(10_000);
        while (true) {
            const now = ctx.text(pane) orelse "";
            // The fourth is on the last line too: a row down, not a line.
            if (std.mem.startsWith(u8, now, "abcXd\nxX\nabcXd") and std.mem.count(u8, now, "X") == 4) break;
            if (clock.nowMs() > by) {
                std.debug.print("smoke-e2e editor-ops: the document is '{s}'\n", .{now});
                return "Ctrl+Alt+Down three times did not add a caret on each of the next three rows, at the same column";
            }
            _ = app.pumpOnce(50);
        }
    }

    // ---- project Replace: buffers only, until Save All
    {
        const proj = std.fmt.allocPrint(a, "{s}/edproj", .{rt}) catch return "fmt";
        el.mkdir(proj);
        const marker = std.fmt.allocPrint(a, "{s}/.sketerm-project", .{proj}) catch return "fmt";
        const pa = std.fmt.allocPrint(a, "{s}/a.txt", .{proj}) catch return "fmt";
        const pb = std.fmt.allocPrint(a, "{s}/b.txt", .{proj}) catch return "fmt";
        if (!el.writeFile(marker, "") or !el.writeFile(pa, "NEEDLE one\n") or !el.writeFile(pb, "NEEDLE two\n"))
            return "could not write the project-replace fixtures";
        const pane = ctx.open(pa) orelse return "new-editor-tab for a.txt failed";
        _ = ctx.waitInfo(pane, 0) orelse return "a.txt never finished loading";
        if (!ctx.focus(pane)) return "could not focus a.txt";
        if (key(&ctx, "ctrl+shift+h")) |e| return e;
        if (typed(&ctx, "NEEDLE")) |e| return e;
        // Again, with a needle typed: focus moves to the replacement.
        if (key(&ctx, "ctrl+shift+h")) |e| return e;
        if (typed(&ctx, "PIN")) |e| return e;
        if (key(&ctx, "return")) |e| return e; // preview
        // The preview is a daemon search job, and until it is there
        // Ctrl+Enter has nothing to apply. Then b.txt opens in front.
        const by = clock.nowMs() + patience.wait(10_000);
        while (true) {
            const front = ctx.text(pane) orelse "";
            if (std.mem.startsWith(u8, front, "PIN ")) break;
            if (clock.nowMs() > by) return "Ctrl+Enter in the project search replaced nothing";
            if (!std.mem.eql(u8, front, "NEEDLE one\n")) {
                _ = app.pumpOnce(50);
            } else if (key(&ctx, "ctrl+return")) |e| return e; // apply
        }
        // Nothing reached the disk: the change is in buffers.
        if (waitDisk(&ctx, pa, "NEEDLE one\n", "project replace wrote the open file behind the user's back")) |e| return e;
        if (waitDisk(&ctx, pb, "NEEDLE two\n", "project replace wrote the unopened file behind the user's back")) |e| return e;
        if (key(&ctx, "escape")) |e| return e;
        if (key(&ctx, "ctrl+alt+s")) |e| return e; // Save All
        if (waitDisk(&ctx, pa, "PIN one\n", "Save All after a project replace did not write the open file")) |e| return e;
        if (waitDisk(&ctx, pb, "PIN two\n", "Save All after a project replace did not write the file it opened")) |e| return e;
    }

    // ---- the quick file picker: the file typed for, then back
    {
        const root = std.fmt.allocPrint(a, "{s}/pick", .{dir}) catch return "fmt";
        const sub = std.fmt.allocPrint(a, "{s}/deep", .{root}) catch return "fmt";
        const skipped = std.fmt.allocPrint(a, "{s}/node_modules", .{root}) catch return "fmt";
        for ([_][]const u8{ root, sub, skipped }) |d| el.mkdir(d);
        const first = std.fmt.allocPrint(a, "{s}/first.txt", .{root}) catch return "fmt";
        const files = [_]struct { []const u8, []const u8 }{
            .{ "{s}/.sketerm-project", "" },
            .{ "{s}/deep/second_file.txt", "one\ntwo\n" },
            .{ "{s}/node_modules/second.txt", "not this one\n" },
        };
        if (!el.writeFile(first, "first\n")) return "could not write the picker fixtures";
        inline for (files) |f| {
            const p = std.mem.concat(a, u8, &.{ root, f[0][3..] }) catch return "fmt";
            if (!el.writeFile(p, f[1])) return "could not write the picker fixtures";
        }
        const pane = ctx.open(first) orelse return "the picker's first file did not open";
        if (waitText(&ctx, pane, "first\n", "the picker's first file did not load")) |e| return e;
        if (!ctx.focus(pane)) return "could not focus the picker's first file";
        // No pause: the letters and Enter come before the dialog shows
        // and before the names are in, and count all the same.
        app.pressKey(null, "ctrl+p") catch return "injecting a key failed";
        app.typeText(null, "secfile:2") catch return "typing failed";
        app.pressKey(null, "enter") catch return "injecting a key failed";
        if (waitText(&ctx, pane, "one\ntwo\n", "Ctrl+P, part of a name and Enter did not open that file")) |e| return e;
        if (typed(&ctx, "X")) |e| return e;
        if (waitText(&ctx, pane, "one\nXtwo\n", "a line typed after the name was not gone to")) |e| return e;
        if (key(&ctx, "ctrl+z")) |e| return e;
        app.pressKey(null, "ctrl+p") catch return "injecting a key failed";
        app.pressKey(null, "enter") catch return "injecting a key failed";
        if (waitText(&ctx, pane, "first\n", "Ctrl+P and Enter did not go back to the document before")) |e| return e;
    }

    // ---- writing Markdown, and following a link
    {
        const list = std.fmt.allocPrint(a, "{s}/list.md", .{dir}) catch return "fmt";
        const linked = std.fmt.allocPrint(a, "{s}/linked.md", .{dir}) catch return "fmt";
        const target = std.fmt.allocPrint(a, "{s}/target.md", .{dir}) catch return "fmt";
        // Wherever the middle of the window falls, the link is there.
        const link = "[" ++ @as([4000]u8, @splat('w')) ++ "](target.md#L2)\n";
        if (!el.writeFile(list, "1. a\n2. b\n") or !el.writeFile(linked, link) or !el.writeFile(target, "one\ntwo\n"))
            return "could not write the Markdown fixtures";
        const pane = ctx.open(list) orelse return "new-editor-tab for list.md failed";
        if (waitText(&ctx, pane, "1. a\n2. b\n", "list.md did not load")) |e| return e;
        if (!ctx.focus(pane)) return "could not focus list.md";
        if (key(&ctx, "end")) |e| return e;
        if (key(&ctx, "return")) |e| return e;
        if (typed(&ctx, "x")) |e| return e;
        if (key(&ctx, "return")) |e| return e;
        if (key(&ctx, "tab")) |e| return e;
        if (key(&ctx, "ctrl+b")) |e| return e;
        if (typed(&ctx, "in")) |e| return e;
        if (key(&ctx, "ctrl+b")) |e| return e;
        if (typed(&ctx, " it")) |e| return e;
        if (waitText(&ctx, pane, "1. a\n2. x\n   1. **in** it\n3. b\n", "Enter, Tab and Ctrl+B did not write the list")) |e| return e;

        const from = ctx.open(linked) orelse return "new-editor-tab for linked.md failed";
        if (waitText(&ctx, from, link, "linked.md did not load")) |e| return e;
        if (!ctx.focus(from)) return "could not focus linked.md";
        const win = rigwin.mainWindow(app) orelse return "the window is gone";
        // Not where `focus` just clicked: this one is no double click.
        app.clickHolding(win.id, @floatFromInt(@divTrunc(win.w, 2)), @floatFromInt(@divTrunc(win.h * 2, 5)), 1, "ctrl+a") catch return "clicking failed";
        if (waitText(&ctx, from, "one\ntwo\n", "Ctrl and a click did not follow the link")) |e| return e;
        if (typed(&ctx, "X")) |e| return e;
        if (waitText(&ctx, from, "one\nXtwo\n", "the line in the link was not gone to")) |e| return e;
    }
    return null;
}
