//! What a person did to a document whose text is still being read, to be done once it is there.
//!
//! The stand-in for the text refuses every edit, so whoever typed right after a file was opened, or into the note in
//! front after a restart, lost the first words without a sign. GTK-free, in both test roots.

const std = @import("std");
const Command = @import("commands.zig").Command;

pub const Act = union(enum) {
    key: Key,
    /// What the keyboard or an input method wrote.
    typed: []const u8,
    /// Goes in as it is, without a closing bracket of its own.
    pasted: []const u8,
    command: Command,

    pub const Key = struct { val: c_uint, ctrl: bool, shift: bool };
};

/// In the order they came. The texts are owned.
pub const Queue = struct {
    acts: std.ArrayList(Act) = .empty,
    bytes: usize = 0,
    /// One was refused: so are all that follow, or the text would have a hole.
    full: bool = false,

    pub const MAX_ACTS = 4096;
    pub const MAX_BYTES = 16 << 20;

    pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        for (self.acts.items) |act| switch (act) {
            .typed, .pasted => |text| allocator.free(text),
            .key, .command => {},
        };
        self.acts.deinit(allocator);
        self.* = .{};
    }

    /// Copies the text of `act`.
    pub fn push(self: *Queue, allocator: std.mem.Allocator, act: Act) void {
        const len = switch (act) {
            .typed, .pasted => |text| text.len,
            .key, .command => 0,
        };
        if (self.full or self.acts.items.len == MAX_ACTS or len > MAX_BYTES - self.bytes) {
            self.full = true;
            return;
        }
        self.append(allocator, act) catch {
            self.full = true;
            return;
        };
        self.bytes += len;
    }

    fn append(self: *Queue, allocator: std.mem.Allocator, act: Act) !void {
        try self.acts.ensureUnusedCapacity(allocator, 1);
        self.acts.appendAssumeCapacity(switch (act) {
            .typed => |text| .{ .typed = try allocator.dupe(u8, text) },
            .pasted => |text| .{ .pasted = try allocator.dupe(u8, text) },
            .key, .command => act,
        });
    }

    /// Whether it has words that are nowhere else.
    pub fn holdsText(self: *const Queue) bool {
        return self.bytes > 0;
    }

    /// What was held, for the caller to do and to free; the queue is empty again.
    pub fn take(self: *Queue) Queue {
        defer self.* = .{};
        return self.*;
    }
};

test "what came while the text was read is kept in order, with texts of its own" {
    const t = std.testing;
    var q: Queue = .{};
    defer q.deinit(t.allocator);
    q.push(t.allocator, .{ .command = .copy });
    try t.expect(!q.holdsText());
    q.deinit(t.allocator);
    var word = "one".*;
    q.push(t.allocator, .{ .typed = &word });
    word = "two".*;
    q.push(t.allocator, .{ .key = .{ .val = 0xff0d, .ctrl = false, .shift = true } });
    q.push(t.allocator, .{ .pasted = &word });
    q.push(t.allocator, .{ .command = .save });
    try t.expect(q.holdsText());

    var held = q.take();
    defer held.deinit(t.allocator);
    try t.expect(q.acts.items.len == 0 and !q.holdsText());
    try t.expectEqual(@as(usize, 4), held.acts.items.len);
    try t.expectEqualStrings("one", held.acts.items[0].typed);
    try t.expect(held.acts.items[1].key.shift);
    try t.expectEqualStrings("two", held.acts.items[2].pasted);
    try t.expectEqual(Command.save, held.acts.items[3].command);
}

test "nothing follows what did not fit" {
    const t = std.testing;
    var q: Queue = .{ .bytes = Queue.MAX_BYTES - 2 };
    defer q.deinit(t.allocator);
    q.push(t.allocator, .{ .typed = "ab" });
    q.push(t.allocator, .{ .typed = "c" });
    q.push(t.allocator, .{ .command = .save });
    try t.expect(q.full);
    try t.expectEqual(@as(usize, 1), q.acts.items.len);
}
