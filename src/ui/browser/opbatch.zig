//! One command on many entries (a delete, a move, the trash) is answered
//! entry by entry. This collects the answers and says once which entries
//! were left behind and why, so a failure in a selection of many has a name.

const std = @import("std");
const c = @import("../../c.zig").c;
const types = @import("types.zig");
const view_mod = @import("view.zig");
const nav = @import("nav.zig");
const format = @import("../../filebrowser/format.zig");
const BrowserView = view_mod.BrowserView;
const HostConn = types.HostConn;

pub const Verb = enum {
    deleted,
    extracted,
    moved,
    renamed,
    trashed,

    fn words(self: Verb) []const u8 {
        return if (self == .trashed) "moved to trash" else @tagName(self);
    }
};

const Tally = struct {
    verb: Verb,
    /// The command is still handing out its requests.
    open: bool,
    total: usize = 0,
    waiting: usize = 0,
    failed: usize = 0,
    named: usize = 0,
    text: [text_max]u8 = undefined,
    len: usize = 0,

    const text_max = 512;
    const named_max = 3;

    fn fail(self: *Tally, name: []const u8, reason: []const u8) void {
        self.failed += 1;
        if (self.named == named_max) return;
        // "delete: ACCES" repeats the verb; "delete inner.txt: ACCES" does not.
        const cut = std.mem.lastIndexOf(u8, reason, ": ");
        const tag = if (cut) |i| reason[i + 2 ..] else reason;
        const known = format.errorPhrase(tag);
        const lead = if (cut) |i| reason[0 .. i + 2] else "";
        const plain = for ([_][]const u8{ "", "delete: ", "unlink: ", "stat: ", "move to trash: " }) |verb| {
            if (std.mem.eql(u8, lead, verb)) break true;
        } else false;
        var w = std.Io.Writer.fixed(self.text[self.len..]);
        w.print("{s}{s} ({s}{s})", .{ if (self.named == 0) "" else ", ", name, if (plain) "" else lead, known }) catch return;
        self.len += w.buffered().len;
        self.named += 1;
    }

    /// What to tell, or null when nothing was left behind.
    fn summary(self: *const Tally, buf: []u8) ?[]const u8 {
        if (self.failed == 0) return null;
        var w = std.Io.Writer.fixed(buf);
        if (self.total > 1) w.print("{d} of {d} ", .{ self.failed, self.total }) catch {};
        w.print("not {s}: {s}", .{ self.verb.words(), self.text[0..self.len] }) catch {};
        if (self.failed > self.named) w.print(" and {d} more", .{self.failed - self.named}) catch {};
        return w.buffered();
    }
};

pub const Entry = struct {
    hc: *HostConn,
    /// The request, until its reply names a job.
    req: u32,
    job: u64 = 0,
    tally: *Tally,
    path: []u8,
    /// Where it goes, for a rename or a move.
    to: ?[]u8 = null,

    fn free(self: Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.to) |to| allocator.free(to);
    }
};

pub const State = struct {
    entries: std.ArrayList(Entry) = .empty,
    current: ?*Tally = null,
    /// The last thing told.
    told: [Tally.text_max + 64]u8 = undefined,
    told_len: usize = 0,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        while (self.entries.pop()) |entry| {
            entry.free(allocator);
            entry.tally.waiting -= 1;
            if (entry.tally.waiting == 0) allocator.destroy(entry.tally);
        }
        self.entries.deinit(allocator);
    }
};

/// Until `end`, everything tracked belongs to one command.
pub fn begin(self: *BrowserView, verb: Verb) void {
    self.op_batches.current = newTally(self, verb, true);
}

pub fn end(self: *BrowserView) void {
    const tally = self.op_batches.current orelse return;
    self.op_batches.current = null;
    tally.open = false;
    if (tally.waiting == 0) finish(self, tally);
}

fn newTally(self: *BrowserView, verb: Verb, open: bool) ?*Tally {
    const tally = self.allocator.create(Tally) catch return null;
    tally.* = .{ .verb = verb, .open = open };
    return tally;
}

/// Expect an answer about `path` to request `req`. `to` is its new path, if it gets one.
pub fn track(self: *BrowserView, hc: *HostConn, req: u32, verb: Verb, path: []const u8, to: ?[]const u8) void {
    const tally = self.op_batches.current orelse newTally(self, verb, false) orelse return;
    var entry = Entry{ .hc = hc, .req = req, .tally = tally, .path = self.allocator.dupe(u8, path) catch return drop(self, tally) };
    if (to) |new| entry.to = self.allocator.dupe(u8, new) catch {
        entry.free(self.allocator);
        return drop(self, tally);
    };
    self.op_batches.entries.append(self.allocator, entry) catch {
        entry.free(self.allocator);
        return drop(self, tally);
    };
    tally.total += 1;
    tally.waiting += 1;
}

/// `path` could not even be asked about.
pub fn refused(self: *BrowserView, verb: Verb, path: []const u8, reason: []const u8) void {
    const tally = self.op_batches.current orelse newTally(self, verb, false) orelse return;
    tally.total += 1;
    tally.fail(std.fs.path.basename(path), reason);
    if (!tally.open) finish(self, tally);
}

fn drop(self: *BrowserView, tally: *Tally) void {
    if (!tally.open and tally.waiting == 0) self.allocator.destroy(tally);
}

/// Take a reply that answers a tracked request.
/// @return whether it was one, and so needs no other message
pub fn reply(self: *BrowserView, hc: *HostConn, rep: types.WireReply) bool {
    for (self.op_batches.entries.items, 0..) |*entry, i| {
        if (entry.hc != hc or entry.req != rep.req or entry.req == 0) continue;
        if (rep.ok and rep.job != 0) {
            entry.req = 0;
            entry.job = rep.job;
        } else {
            // A move to another disk goes on as a copy with its own row.
            const moving_on = entry.tally.verb == .moved and std.mem.eql(u8, rep.@"error", "XDEV");
            settle(self, i, if (moving_on) .open else if (rep.ok) .done else .{ .failed = rep.@"error" });
        }
        return true;
    }
    return false;
}

/// What became of one entry.
pub const Outcome = union(enum) {
    done,
    /// Not known here, and no failure: canceled, or it goes on as something else.
    open,
    failed: []const u8,
};

pub fn jobEnded(self: *BrowserView, hc: *HostConn, job: u64, outcome: Outcome) void {
    for (self.op_batches.entries.items, 0..) |entry, i| {
        if (entry.hc == hc and entry.job == job and job != 0) return settle(self, i, outcome);
    }
}

pub fn hostDied(self: *BrowserView, hc: *HostConn) void {
    var i = self.op_batches.entries.items.len;
    while (i > 0) {
        i -= 1;
        // Settling one can end a tally, never remove another entry.
        if (self.op_batches.entries.items[i].hc == hc) settle(self, i, .{ .failed = "connection lost, so this is not known" });
    }
}

fn settle(self: *BrowserView, i: usize, outcome: Outcome) void {
    const entry = self.op_batches.entries.orderedRemove(i);
    defer entry.free(self.allocator);
    const tally = entry.tally;
    switch (outcome) {
        // An archive that was extracted is still there.
        .done => if (tally.verb != .extracted) nav.follow(entry.hc.host, entry.path, entry.to),
        .open => {},
        .failed => |reason| tally.fail(std.fs.path.basename(entry.path), reason),
    }
    tally.waiting -= 1;
    if (tally.waiting == 0 and !tally.open) finish(self, tally);
}

fn finish(self: *BrowserView, tally: *Tally) void {
    defer self.allocator.destroy(tally);
    const text = tally.summary(&self.op_batches.told) orelse return;
    self.op_batches.told_len = text.len;
    @import("conn.zig").tell(self, text);
}

test "a command on many entries says once which ones were left behind, and why" {
    const t = std.testing;
    var view = BrowserView{ .allocator = t.allocator, .widgets_dead = true };
    defer view.op_batches.deinit(t.allocator);
    var hc = HostConn{ .view = &view, .host = null, .state = .ready };
    var other = HostConn{ .view = &view, .host = null, .state = .ready };
    const told = struct {
        fn f(v: *BrowserView) []const u8 {
            defer v.op_batches.told_len = 0;
            return v.op_batches.told[0..v.op_batches.told_len];
        }
    }.f;

    begin(&view, .deleted);
    for (1..6) |i| {
        var buf: [16]u8 = undefined;
        track(&view, &hc, @intCast(i), .deleted, try std.fmt.bufPrint(&buf, "/d/f{d}", .{i}), null);
    }
    // An answer can overtake the last request of its own command.
    try t.expect(reply(&view, &hc, .{ .req = 1, .ok = true }));
    end(&view);
    try t.expect(reply(&view, &hc, .{ .req = 2, .@"error" = "ACCES" }));
    try t.expect(!reply(&view, &other, .{ .req = 3, .@"error" = "ACCES" }));
    try t.expect(reply(&view, &hc, .{ .req = 3, .ok = true, .job = 7 }));
    try t.expect(reply(&view, &hc, .{ .req = 4, .ok = true, .job = 8 }));
    jobEnded(&view, &hc, 7, .{ .failed = "delete inner: ACCES" });
    jobEnded(&view, &hc, 8, .done);
    try t.expectEqualStrings("", told(&view));
    hostDied(&view, &hc);
    try t.expectEqualStrings("3 of 5 not deleted: f2 (permission denied), f3 (delete inner: permission denied), f5 (connection lost, so this is not known)", told(&view));

    // One entry needs no count, and a move to another disk is no failure.
    track(&view, &hc, 9, .trashed, "/d/one", null);
    try t.expect(reply(&view, &hc, .{ .req = 9, .@"error" = "move to trash: ROFS" }));
    try t.expectEqualStrings("not moved to trash: one (read-only filesystem)", told(&view));
    track(&view, &hc, 10, .moved, "/d/one", "/e/one");
    try t.expect(reply(&view, &hc, .{ .req = 10, .@"error" = "XDEV" }));
    try t.expectEqualStrings("", told(&view));

    // More than fit are counted, and names that fill the line lose the rest only.
    begin(&view, .moved);
    const long = "/d/" ++ @as([250]u8, @splat('x'));
    for (0..5) |_| refused(&view, .moved, long, "not sent");
    end(&view);
    try t.expect(std.mem.endsWith(u8, told(&view), " and 4 more"));
    try t.expectEqual(@as(usize, 0), view.op_batches.entries.items.len);
}
