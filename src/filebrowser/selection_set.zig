//! The one selection a browser tab owns.
//!
//! Every verb (trash, copy, drag, rename, status counts) reads THIS;
//! the GTK selection models of the list views and the icon FlowBox
//! are derived from it at render time and written back into it on a
//! user gesture -- they are views of the set, never a second copy
//! kept in step by hand. Membership is a hash lookup, so a render
//! that derives the widgets' selection costs one pass over the rows
//! rather than rows times selected paths.
//!
//! One visibility rule lives with the set: `retain` drops the paths a
//! caller can prove HIDDEN, and only those. A path no listing carries
//! yet (a restored selection, a mutation that has not landed, a
//! collapsed branch) stays selected until a listing proves it hidden
//! or a delete proves it gone -- absence from a partial listing is not
//! evidence of either.

const std = @import("std");
const dirWithin = @import("paths.zig").dirWithin;

pub const SelectionSet = struct {
    allocator: std.mem.Allocator,
    /// Insertion order, owned paths: what consumers iterate.
    order: std.ArrayList([]u8) = .empty,
    /// path -> index into `order`.
    index: std.StringHashMapUnmanaged(usize) = .empty,
    /// Bumped on every change, so a render can tell whether the
    /// derived widget state is already current.
    generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) SelectionSet {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SelectionSet) void {
        for (self.order.items) |p| self.allocator.free(p);
        self.order.deinit(self.allocator);
        self.index.deinit(self.allocator);
        self.* = .{ .allocator = self.allocator };
    }

    /// The selected paths, in selection order. Borrowed: any mutation
    /// invalidates the slice.
    pub fn items(self: *const SelectionSet) []const []u8 {
        return self.order.items;
    }

    pub fn count(self: *const SelectionSet) usize {
        return self.order.items.len;
    }

    pub fn isEmpty(self: *const SelectionSet) bool {
        return self.order.items.len == 0;
    }

    pub fn contains(self: *const SelectionSet, path: []const u8) bool {
        return self.index.contains(path);
    }

    /// The most recently selected path, if any.
    pub fn last(self: *const SelectionSet) ?[]const u8 {
        if (self.order.items.len == 0) return null;
        return self.order.items[self.order.items.len - 1];
    }

    /// Select `path` (copied). @return true when it was not selected.
    pub fn add(self: *SelectionSet, path: []const u8) bool {
        if (self.index.contains(path)) return false;
        const owned = self.allocator.dupe(u8, path) catch return false;
        self.order.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return false;
        };
        self.index.put(self.allocator, owned, self.order.items.len - 1) catch {
            self.allocator.free(self.order.pop().?);
            return false;
        };
        self.generation +%= 1;
        return true;
    }

    /// @return true when `path` was selected.
    pub fn remove(self: *SelectionSet, path: []const u8) bool {
        const kv = self.index.fetchRemove(path) orelse return false;
        const at = kv.value;
        const owned = self.order.orderedRemove(at);
        self.allocator.free(owned);
        // Everything after the hole shifted down by one.
        for (self.order.items[at..], at..) |p, i| self.index.putAssumeCapacity(p, i);
        self.generation +%= 1;
        return true;
    }

    /// @return the new membership.
    pub fn toggle(self: *SelectionSet, path: []const u8) bool {
        if (self.remove(path)) return false;
        return self.add(path);
    }

    pub fn clear(self: *SelectionSet) void {
        if (self.order.items.len == 0) return;
        for (self.order.items) |p| self.allocator.free(p);
        self.order.clearRetainingCapacity();
        self.index.clearRetainingCapacity();
        self.generation +%= 1;
    }

    /// Replace the selection with exactly `paths`, in that order
    /// (duplicates collapse).
    pub fn replace(self: *SelectionSet, paths: []const []const u8) void {
        self.clear();
        for (paths) |p| _ = self.add(p);
    }

    /// Keep only the paths `keep` accepts. One compaction pass; the
    /// index is rebuilt once at the end.
    pub fn retain(self: *SelectionSet, ctx: anytype, comptime keep: fn (@TypeOf(ctx), []const u8) bool) void {
        var w: usize = 0;
        var dropped = false;
        for (self.order.items) |p| {
            if (keep(ctx, p)) {
                self.order.items[w] = p;
                w += 1;
            } else {
                self.allocator.free(p);
                dropped = true;
            }
        }
        if (!dropped) return;
        self.order.shrinkRetainingCapacity(w);
        self.index.clearRetainingCapacity();
        for (self.order.items, 0..) |p, i| self.index.put(self.allocator, p, i) catch {};
        self.generation +%= 1;
    }

    /// Drop `path` and everything beneath it: an authoritative delete.
    pub fn removeWithin(self: *SelectionSet, path: []const u8) void {
        self.retain(path, struct {
            fn keep(gone: []const u8, p: []const u8) bool {
                return !dirWithin(p, gone);
            }
        }.keep);
    }
};

test "a set holds each path once, in order, with O(1) membership" {
    const t = std.testing;
    var s = SelectionSet.init(t.allocator);
    defer s.deinit();
    try t.expect(s.add("/a"));
    try t.expect(s.add("/b"));
    try t.expect(!s.add("/a"));
    try t.expectEqual(@as(usize, 2), s.count());
    try t.expect(s.contains("/a"));
    try t.expect(!s.contains("/c"));
    try t.expectEqualStrings("/b", s.last().?);
    try t.expect(s.remove("/a"));
    try t.expect(!s.remove("/a"));
    try t.expectEqualStrings("/b", s.items()[0]);
    try t.expect(s.contains("/b"));
    try t.expect(s.toggle("/c"));
    try t.expect(!s.toggle("/c"));
    s.replace(&.{ "/x", "/y", "/x" });
    try t.expectEqual(@as(usize, 2), s.count());
    try t.expectEqualStrings("/y", s.items()[1]);
}

test "retain and removeWithin keep the index consistent" {
    const t = std.testing;
    var s = SelectionSet.init(t.allocator);
    defer s.deinit();
    _ = s.add("/d/a");
    _ = s.add("/d/b");
    _ = s.add("/e");
    _ = s.add("/d");
    _ = s.add("/dd/x");
    s.removeWithin("/d");
    try t.expectEqual(@as(usize, 2), s.count());
    try t.expectEqualStrings("/e", s.items()[0]);
    try t.expectEqualStrings("/dd/x", s.items()[1]);
    try t.expect(s.contains("/dd/x"));
    try t.expect(!s.contains("/d/a"));
    // A later remove after the compaction finds the right slot.
    try t.expect(s.remove("/e"));
    try t.expectEqualStrings("/dd/x", s.items()[0]);
    try t.expect(s.contains("/dd/x"));
    const gen = s.generation;
    s.retain({}, struct {
        fn keep(_: void, _: []const u8) bool {
            return true;
        }
    }.keep);
    try t.expectEqual(gen, s.generation);
}

test "a large folder derives in linear time" {
    // 60k rows, 30k selected: the derive pass (one membership lookup
    // per row) and a pruning pass must both stay far under the old
    // rows-times-selected cost. The bound is generous for a loaded
    // test host; the point is the shape, not the constant.
    const t = std.testing;
    var s = SelectionSet.init(t.allocator);
    defer s.deinit();
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < 60_000) : (i += 2) {
        _ = s.add(try std.fmt.bufPrint(&buf, "/big/entry-{d}", .{i}));
    }
    try t.expectEqual(@as(usize, 30_000), s.count());
    var timer = try std.time.Timer.start();
    var hits: usize = 0;
    i = 0;
    while (i < 60_000) : (i += 1) {
        if (s.contains(try std.fmt.bufPrint(&buf, "/big/entry-{d}", .{i}))) hits += 1;
    }
    try t.expectEqual(@as(usize, 30_000), hits);
    s.retain({}, struct {
        fn keep(_: void, p: []const u8) bool {
            return p.len % 2 == 0;
        }
    }.keep);
    const elapsed_ms = timer.read() / std.time.ns_per_ms;
    try t.expect(elapsed_ms < 2000);
    try t.expect(s.count() < 30_000);
}
