//! What a window says about the background program (the session daemon) when it is not the one of this sketerm.
//!
//! After an upgrade the old one makes room by itself (`mux/upgrade.zig`), unless it holds something that would be
//! lost: a copy, an open search, a language server. New windows then worked with old code for days and said
//! nothing. Each process says it once and asks again in the background until the old one has gone.

const std = @import("std");
const c = @import("../c.zig").c;
const upgrade = @import("../mux/upgrade.zig");
const build_options = @import("build_options");
const Conn = @import("../mux/client.zig").Conn;
const Backoff = @import("../util/backoff.zig").Backoff;
const clock = @import("../util/clock.zig");

const alloc = std.heap.c_allocator;

/// What this process found, and what became of asking.
const State = struct {
    standing: upgrade.Standing = .same,
    answer: upgrade.Answer = .{},
    version_buf: [32]u8 = undefined,
    version_len: usize = 0,
    build_buf: [72]u8 = undefined,
    build_len: usize = 0,

    fn read(self: *State, conn: *const Conn) void {
        self.standing = conn.standing();
        self.version_len = conn.serverVersion().len;
        @memcpy(self.version_buf[0..self.version_len], conn.serverVersion());
        self.build_len = conn.serverBuild().len;
        @memcpy(self.build_buf[0..self.build_len], conn.serverBuild());
    }

    fn write(self: *const State, w: *std.Io.Writer) !void {
        const version = self.version_buf[0..self.version_len];
        const build = self.build_buf[0..self.build_len];
        switch (self.standing) {
            .same => {},
            .older => {
                try w.writeAll("Sketerm\u{2019}s background program is still the old one");
                // Two builds of one version: the number would say nothing.
                if (!std.mem.eql(u8, version, build_options.version)) try w.print(" ({s})", .{version});
                try w.writeByte('.');
                switch (self.answer.kind) {
                    .held => try w.print(" It has {s}, and is replaced as soon as that has ended.", .{self.answer.why()}),
                    .refused => try w.print(" It stays: {s}.", .{self.answer.why()}),
                    .gone => try w.writeAll(" It made room, and an older window started it again."),
                    .none => try w.writeAll(" It did not answer the request to make room."),
                }
            },
            .newer => try w.print("Sketerm\u{2019}s background program is newer ({s}, {s}) than this window ({s}, {s}). " ++
                "That works; \u{201C}" ++ upgrade.HANDOVER_COMMAND ++ "\u{201D} puts the one of this version in its place.", .{ version, build, build_options.version, build_options.commit }),
            .other => try w.print("Sketerm\u{2019}s background program is another build of this version ({s}; this window is {s}) and stays. " ++
                "\u{201C}" ++ upgrade.HANDOVER_COMMAND ++ "\u{201D} replaces it.", .{ build, build_options.commit }),
        }
    }
};

var state: State = .{};
var said = false;
/// The ask is due (a timer) or under way (a thread).
var asking = false;
var backoff = Backoff{ .min_ms = 15_000, .max_ms = 60_000 };

/// Before the window starts its first session: the daemon of an older build is asked to make room, and the wait
/// is for its successor.
pub fn atStart(allocator: std.mem.Allocator) void {
    var conn = Conn.connectLocalAutostart(allocator) catch return;
    defer conn.deinit();
    state.read(&conn);
    if (!conn.askToMakeRoom(allocator, null, &state.answer)) return;
    conn.deinit();
    conn = Conn.connectSuccessor(allocator, null) catch {
        conn = .{ .allocator = allocator, .fd = -1 };
        return;
    };
    state.read(&conn);
}

/// A window is there to say it in (`activate`, after the program's own handler).
pub fn onActivate(app: ?*c.GtkApplication, _: ?*anyopaque) callconv(.c) void {
    if (state.standing == .same) return;
    if (state.standing == .older) askLater();
    if (said) return;
    var buf: [900]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    state.write(&w) catch {};
    said = say(app, w.buffered());
}

/// @return false when this application has no window that can show it.
fn say(app: ?*c.GtkApplication, text: []const u8) bool {
    const overlay = if (@import("window.zig").Window.primary) |win|
        win.toast_overlay
    else if (@import("editorwin.zig").EditorWindow.find(app)) |win|
        win.toasts
    else
        return false;
    // A toast's own title is one line and cut; this is a sentence or two.
    const z = alloc.dupeSentinel(u8, text, 0) catch return false;
    defer alloc.free(z);
    const label = c.gtk_label_new(z.ptr).?;
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_label_set_max_width_chars(@ptrCast(label), 60);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    const toast = c.adw_toast_new("");
    c.adw_toast_set_custom_title(toast, label);
    c.adw_toast_set_timeout(toast, SHOW_SECS);
    c.adw_toast_overlay_add_toast(overlay, toast);
    return true;
}

/// Long enough to read it twice; the toast has a button to close it.
const SHOW_SECS = 20;

fn askLater() void {
    if (asking) return;
    asking = true;
    const wait: c.guint = @intCast(backoff.fail(clock.nowMs()));
    _ = c.g_timeout_add(wait, @ptrCast(&onDue), null);
}

fn onDue(_: ?*anyopaque) callconv(.c) c.gboolean {
    const found = alloc.create(State) catch return 1;
    found.* = .{};
    const thread = std.Thread.spawn(.{}, askThread, .{found}) catch {
        alloc.destroy(found);
        return 1;
    };
    thread.detach();
    return 0;
}

/// A daemon that is not there or does not answer counts as still old: it is asked again.
fn askThread(found: *State) void {
    found.standing = .older;
    if (Conn.connectLocalExisting(alloc)) |live| {
        var conn = live;
        found.read(&conn);
        const goes = conn.askToMakeRoom(alloc, null, &found.answer);
        conn.deinit();
        if (goes) if (Conn.connectSuccessor(alloc, null)) |next| {
            var new = next;
            found.read(&new);
            new.deinit();
        } else |_| {};
    } else |_| {}
    _ = c.g_idle_add(@ptrCast(&onAsked), @ptrCast(found));
}

fn onAsked(user: ?*anyopaque) callconv(.c) c.gboolean {
    const found: *State = @ptrCast(@alignCast(user.?));
    defer alloc.destroy(found);
    asking = false;
    if (found.standing == .older) {
        askLater();
        return 0;
    }
    state = found.*;
    const app: ?*c.GtkApplication = @ptrCast(@alignCast(c.g_application_get_default()));
    if (said) _ = say(app, "Sketerm\u{2019}s background program is the new one now.");
    return 0;
}

test "the message names what holds the old daemon, or the command that replaces a newer one" {
    const t = std.testing;
    var s: State = .{ .standing = .older };
    s.version_len = 5;
    s.version_buf[0..5].* = "0.0.1".*;
    s.build_len = 2;
    s.build_buf[0..2].* = "v9".*;
    var buf: [900]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    s.answer.refuse("busy: 1 running job(s), 0 transfer(s), 0 debugger job(s), 0 open channel(s)", &.{"copy"});
    try s.write(&w);
    try t.expectEqualStrings("Sketerm\u{2019}s background program is still the old one (0.0.1). It has a copy, and is replaced as soon as that has ended.", w.buffered());
    for ([_]upgrade.Standing{ .newer, .other }) |standing| {
        w = .fixed(&buf);
        s.standing = standing;
        try s.write(&w);
        try t.expect(std.mem.indexOf(u8, w.buffered(), upgrade.HANDOVER_COMMAND) != null);
        try t.expect(std.mem.indexOf(u8, w.buffered(), "v9") != null);
    }
    w = .fixed(&buf);
    s.standing = .same;
    try s.write(&w);
    try t.expectEqual(@as(usize, 0), w.buffered().len);
}
