//! Preferences > Browser > Import from Firefox: a row for each profile.
//!
//! A worker reads the profile (`web/firefox.zig`), the main loop hands what
//! it found to the daemon's store. One import at a time; its row says how it
//! went, if the window is still there.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const firefox = @import("../web/firefox.zig");
const webstore = @import("webstore.zig");

/// Pages in one message to the daemon, which writes them to disk at once.
const BATCH = 2000;

const Row = struct {
    allocator: std.mem.Allocator,
    widget: *c.GtkWidget,
    button: *c.GtkWidget,
    dir: []u8,

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Row, user);
        if (job) |j| if (j.row == self) {
            j.row = null;
        };
        self.allocator.free(self.dir);
        self.allocator.destroy(self);
    }
};

const Job = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    row: ?*Row,
    dir: []const u8,
    found: firefox.Found = .{},
    failure: ?anyerror = null,
    /// Pages handed over, and what of it all was new.
    sent: usize = 0,
    new_pages: u64 = 0,
    new_bookmarks: u64 = 0,

    fn say(self: *Job, comptime fmt: []const u8, args: anytype) void {
        const row = self.row orelse return;
        var buf: [192]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
        c.adw_action_row_set_subtitle(@ptrCast(@alignCast(row.widget)), text.ptr);
    }

    /// The last word, and the end of the job.
    fn end(self: *Job, comptime fmt: []const u8, args: anytype) void {
        self.say(fmt, args);
        if (self.row) |row| c.gtk_widget_set_sensitive(row.button, 1);
        job = null;
        self.arena.deinit();
        self.gpa.destroy(self);
    }
};

var job: ?*Job = null;

pub fn addRows(group: *c.AdwPreferencesGroup, allocator: std.mem.Allocator) void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const home = c.getenv("HOME") orelse return;
    const all = firefox.profiles(arena.allocator(), std.mem.span(home));
    for (all) |p| addRow(group, allocator, p) catch return;
    if (all.len != 0) return;
    const row = c.adw_action_row_new();
    c.adw_preferences_row_set_title(@ptrCast(@alignCast(row)), "No Firefox on this computer");
    c.gtk_widget_set_sensitive(@ptrCast(@alignCast(row)), 0);
    c.adw_preferences_group_add(group, @ptrCast(@alignCast(row)));
}

fn addRow(group: *c.AdwPreferencesGroup, allocator: std.mem.Allocator, p: firefox.Profile) !void {
    var buf: [128]u8 = undefined;
    const title = std.fmt.bufPrintSentinel(&buf, "{s}", .{p.name}, 0) catch return;
    const row = try allocator.create(Row);
    errdefer allocator.destroy(row);
    const widget: *c.GtkWidget = @ptrCast(@alignCast(c.adw_action_row_new()));
    const button: *c.GtkWidget = @ptrCast(@alignCast(c.gtk_button_new_with_label("Import")));
    row.* = .{ .allocator = allocator, .widget = widget, .button = button, .dir = try allocator.dupe(u8, p.dir) };
    c.adw_preferences_row_set_use_markup(@ptrCast(@alignCast(widget)), 0);
    c.adw_preferences_row_set_title(@ptrCast(@alignCast(widget)), title.ptr);
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    c.adw_action_row_add_suffix(@ptrCast(@alignCast(widget)), button);
    _ = c.g_signal_connect_data(button, "clicked", @ptrCast(&onImport), row, @ptrCast(&Row.free), c.G_CONNECT_DEFAULT);
    c.adw_preferences_group_add(group, widget);
}

fn onImport(_: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const row = cast.userData(Row, user);
    if (job != null) return;
    start(row) catch c.adw_action_row_set_subtitle(@ptrCast(@alignCast(row.widget)), "The import could not start.");
}

fn start(row: *Row) !void {
    const gpa = row.allocator;
    const self = try gpa.create(Job);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .arena = .init(gpa), .row = row, .dir = undefined };
    errdefer self.arena.deinit();
    self.dir = try self.arena.allocator().dupe(u8, row.dir);
    const thread = try std.Thread.spawn(.{}, work, .{self});
    thread.detach();
    job = self;
    c.gtk_widget_set_sensitive(row.button, 0);
    self.say("Reading\u{2026}", .{});
}

fn work(self: *Job) void {
    if (firefox.read(self.arena.allocator(), self.dir)) |found| {
        self.found = found;
    } else |err| self.failure = err;
    _ = c.g_idle_add(@ptrCast(&onRead), self);
}

fn onRead(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Job, user);
    if (self.failure) |err| {
        switch (err) {
            error.NoSqlite => self.end("This needs the SQLite library, which this computer does not have.", .{}),
            else => self.end("Its bookmarks and history could not be read ({s}).", .{@errorName(err)}),
        }
        return 0;
    }
    if (!webstore.bookmarkImport(self.gpa, self.found.bookmarks, self, &onStored)) notStored(self);
    return 0;
}

fn notStored(self: *Job) void {
    self.end("Not stored: the running session service is older than this window. Try again after your next login.", .{});
}

/// The daemon's answer to one message; the next goes out after it.
fn onStored(user: ?*anyopaque, ok: bool, payload: []const u8) void {
    const self = cast.userData(Job, user);
    const Reply = struct { ok: bool = false, new: u64 = 0 };
    const reply = std.json.parseFromSlice(Reply, self.gpa, payload, .{ .ignore_unknown_fields = true }) catch return notStored(self);
    defer reply.deinit();
    if (!ok or !reply.value.ok) return notStored(self);
    if (self.sent == 0) self.new_bookmarks = reply.value.new else self.new_pages += reply.value.new;
    const left = self.found.pages[self.sent..];
    if (left.len == 0) return self.end("{d} new bookmarks and {d} new pages.", .{ self.new_bookmarks, self.new_pages });
    const n = @min(left.len, BATCH);
    self.sent += n;
    if (!webstore.historyImport(self.gpa, left[0..n], self, &onStored)) notStored(self);
}
