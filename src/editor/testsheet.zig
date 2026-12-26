//! A document and its carets written as one text, for the editor's tests:
//! `|` is a caret, and `^some text|` a selection from `^` to the caret. The
//! last one is the primary.

const std = @import("std");
const vm = @import("view_model.zig");
const Document = @import("document.zig").Document;
const selection = @import("selection.zig");

const alloc = std.testing.allocator;

pub const Sheet = struct {
    doc: Document,
    sels: selection.SelectionSet,

    pub fn init(text_with_marks: []const u8) !Sheet {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        var sels = selection.SelectionSet.init();
        errdefer sels.deinit(alloc);
        var anchor: ?usize = null;
        for (text_with_marks) |b| switch (b) {
            '^' => anchor = text.items.len,
            '|' => {
                try sels.add(alloc, .{ .anchor = anchor orelse text.items.len, .head = text.items.len });
                anchor = null;
            },
            else => try text.append(alloc, b),
        };
        return .{ .doc = try .initFromBytes(alloc, text.items), .sels = sels };
    }

    pub fn deinit(self: *Sheet) void {
        self.sels.deinit(alloc);
        self.doc.deinit();
    }

    /// The text with its marks; the caller frees it.
    pub fn marked(self: *const Sheet) ![]u8 {
        const text = try self.doc.textAlloc(alloc);
        defer alloc.free(text);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        for (0..text.len + 1) |i| {
            // What ends here comes before what starts here.
            for (self.sels.sels.items) |s| {
                if (s.end() == i) try out.append(alloc, if (s.head == i) '|' else '^');
            }
            for (self.sels.sels.items) |s| {
                if (s.start() == i and !s.isCaret()) try out.append(alloc, if (s.anchor == i) '^' else '|');
            }
            if (i < text.len) try out.append(alloc, text[i]);
        }
        for (self.sels.sels.items) |s| if (s.end() > text.len) try out.appendSlice(alloc, " (and past the end)");
        return out.toOwnedSlice(alloc);
    }

    pub fn expect(self: *const Sheet, want: []const u8) !void {
        const got = try self.marked();
        defer alloc.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
};

/// `command(alloc, doc, sels, args...)` on `before` answers `result` and
/// leaves `after`. What it changed is one step back, carets included, and one
/// forward again.
pub fn check(before: []const u8, comptime command: anytype, args: anytype, result: anytype, after: []const u8) !void {
    errdefer std.debug.print("on: {s}\n", .{before});
    var s = try Sheet.init(before);
    defer s.deinit();
    const got = switch (@typeInfo(@typeInfo(@TypeOf(command)).@"fn".return_type.?)) {
        .error_union => try @call(.auto, command, .{ alloc, &s.doc, &s.sels } ++ args),
        else => @call(.auto, command, .{ alloc, &s.doc, &s.sels } ++ args),
    };
    try std.testing.expectEqual(@as(@TypeOf(got), result), got);
    try s.expect(after);
    if (!s.doc.canUndo()) return;
    // A command that did nothing leaves nothing to undo.
    try std.testing.expect(!std.mem.eql(u8, before, after));
    const text = try s.doc.textAlloc(alloc);
    defer alloc.free(text);
    try vm.undo(alloc, &s.doc, &s.sels);
    try s.expect(before);
    try vm.redo(alloc, &s.doc, &s.sels);
    const again = try s.doc.textAlloc(alloc);
    defer alloc.free(again);
    try std.testing.expectEqualStrings(text, again);
}
