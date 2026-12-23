//! The names on a row of document tabs (GTK-free): a note without a file is named after its first line, files of
//! the same name say their folder, and a name that is too long for the row is cut where the names around it are
//! alike, so that two names that differ never look the same.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const UNTITLED = "Untitled";
const NOTE_OPEN = UNTITLED ++ " (";
/// Bytes of a note's first line that its name takes.
const NOTE_BYTES = 120;
const DOTS = "\u{2026}";

/// "Untitled (first line of the text)", in `buf`, or the constant `UNTITLED` while there is none. `head` is the
/// start of the text; a letter it ends in the middle of is left out.
pub fn noteName(buf: []u8, head: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, head, '\n');
    const line = while (lines.next()) |raw| {
        // A heading's or a list's marks are not part of what it says.
        const said = std.mem.trim(u8, std.mem.trimStart(u8, raw, " \t#>*-"), " \t\r");
        if (said.len > 0) break said;
    } else return UNTITLED;
    const cut = std.mem.trimEnd(u8, clip(whole(line), NOTE_BYTES), " ");
    return std.fmt.bufPrint(buf, NOTE_OPEN ++ "{s}{s})", .{ cut, if (cut.len < line.len) DOTS else "" }) catch UNTITLED;
}

/// `text` without the start of a letter whose rest is missing at its end.
fn whole(text: []const u8) []const u8 {
    var start = text.len;
    while (start > 0 and text.len - start < 4) {
        start -= 1;
        if ((text[start] & 0xC0) == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(text[start]) catch return text;
        return if (start + need > text.len) text[0..start] else text;
    }
    return text;
}

/// `text` cut to at most `max` bytes, never inside a letter.
pub fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// One document, as the row knows it.
pub const Name = struct {
    text: []const u8,
    /// Its folder, for a file; "" for a note.
    folder: []const u8 = "",
};

/// What the row shows for each of `names`, none longer than `room` letters unless it would then look like another.
/// Everything lives in `arena`.
pub fn fit(arena: Allocator, names: []const Name, room: usize) ![]const []const u8 {
    const full = try arena.alloc(Word, names.len);
    for (names, full, 0..) |n, *f, i| f.* = try Word.init(arena, try withFolder(arena, names, i, n));
    const out = try arena.alloc([]const u8, names.len);
    for (full, out, 0..) |f, *o, i| o.* = if (f.len() <= room) f.text else try cutName(arena, full, i, room);
    return out;
}

/// The longest name of `fit` without a limit, in letters.
pub fn longest(arena: Allocator, names: []const Name) !usize {
    var max: usize = 0;
    for (try fit(arena, names, std.math.maxInt(usize))) |t| max = @max(max, std.unicode.utf8CountCodepoints(t) catch t.len);
    return max;
}

fn withFolder(arena: Allocator, names: []const Name, at: usize, name: Name) ![]const u8 {
    if (name.folder.len == 0) return name.text;
    var levels: usize = 0;
    for (names, 0..) |other, i| {
        if (i == at or other.folder.len == 0 or !std.mem.eql(u8, other.text, name.text)) continue;
        if (std.mem.eql(u8, other.folder, name.folder)) continue;
        var n: usize = 1;
        while (std.mem.eql(u8, tail(other.folder, n), tail(name.folder, n))) n += 1;
        levels = @max(levels, n);
    }
    if (levels == 0) return name.text;
    return std.fmt.allocPrint(arena, "{s} ({s})", .{ name.text, tail(name.folder, levels) });
}

/// The last `levels` parts of a folder's path.
fn tail(folder: []const u8, levels: usize) []const u8 {
    var at = folder.len;
    for (0..levels) |_| at = std.mem.lastIndexOfScalar(u8, folder[0..at], '/') orelse return folder;
    return folder[at + 1 ..];
}

/// A name and where each of its letters starts.
const Word = struct {
    text: []const u8,
    /// One more than there are letters; the last is the end.
    at: []const usize,

    fn init(arena: Allocator, text: []const u8) !Word {
        var at: std.ArrayList(usize) = .empty;
        for (text, 0..) |b, i| if ((b & 0xC0) != 0x80) try at.append(arena, i);
        try at.append(arena, text.len);
        return .{ .text = text, .at = at.items };
    }

    fn len(self: Word) usize {
        return self.at.len - 1;
    }

    fn slice(self: Word, from: usize, to: usize) []const u8 {
        return self.text[self.at[@min(from, self.len())]..self.at[@min(to, self.len())]];
    }

    fn isNote(self: Word) bool {
        return std.mem.startsWith(u8, self.text, NOTE_OPEN);
    }

    /// Letters both start with.
    fn alike(self: Word, other: Word) usize {
        const n = std.mem.indexOfDiff(u8, self.text, other.text) orelse self.text.len;
        var letters: usize = 0;
        while (letters < self.len() and self.at[letters + 1] <= n) letters += 1;
        return letters;
    }
};

const Cut = union(enum) {
    /// "Untitled (the first words...)"
    note,
    /// "...the last words.md"
    end,
    /// "the first words..."
    start,
    /// "the first...last.md"
    ends,
    /// "...words in the middle..." from this letter on
    middle: usize,

    fn apply(self: Cut, arena: Allocator, w: Word, room: usize) ![]const u8 {
        const n = w.len();
        if (n <= room) return w.text;
        const keep = room -| 1;
        return switch (self) {
            .note => std.fmt.allocPrint(arena, "{s}" ++ DOTS ++ ")", .{std.mem.trimEnd(u8, w.slice(0, keep -| 1), " ")}),
            .end => blk: {
                var from = n - keep;
                // Start at a word when one starts soon.
                for (from..@min(n, from + keep / 3)) |i| {
                    if (i > 0 and std.mem.indexOfScalar(u8, " -_.", w.text[w.at[i - 1]]) != null) {
                        from = i;
                        break;
                    }
                }
                break :blk std.fmt.allocPrint(arena, DOTS ++ "{s}", .{w.slice(from, n)});
            },
            .start => std.fmt.allocPrint(arena, "{s}" ++ DOTS, .{std.mem.trimEnd(u8, w.slice(0, keep), " ")}),
            .ends => std.fmt.allocPrint(arena, "{s}" ++ DOTS ++ "{s}", .{ w.slice(0, keep - keep / 2), w.slice(n - keep / 2, n) }),
            .middle => |from| std.fmt.allocPrint(arena, DOTS ++ "{s}" ++ DOTS, .{w.slice(from, from + keep -| 1)}),
        };
    }
};

/// The first way to cut `all[at]` that no other name shares.
fn cutName(arena: Allocator, all: []const Word, at: usize, room: usize) ![]const u8 {
    const w = all[at];
    var alike: usize = 0;
    for (all, 0..) |other, i| {
        if (i != at and !std.mem.eql(u8, other.text, w.text)) alike = @max(alike, w.alike(other));
    }
    // Names that start alike (a date, a project) say what they are at the end; other names at the start.
    const here: Cut = .{ .middle = alike -| (room / 3) };
    const ways: []const Cut = if (w.isNote())
        &.{ .note, here }
    else if (alike >= 3)
        &.{ .end, .ends, .start, here }
    else
        &.{ .start, .end, .ends, here };
    for (ways) |way| {
        const text = try way.apply(arena, w, room);
        for (all, 0..) |other, i| {
            if (i == at or std.mem.eql(u8, other.text, w.text)) continue;
            if (std.mem.eql(u8, try way.apply(arena, other, room), text)) break;
        } else return text;
    }
    return w.text;
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

fn expectFit(want: []const []const u8, names: []const Name, room: usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try fit(arena.allocator(), names, room);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "tab names: a note is named after its first line that says something" {
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings("Untitled", noteName(&buf, ""));
    try testing.expectEqualStrings("Untitled", noteName(&buf, "\n  \n---\n"));
    try testing.expectEqualStrings("Untitled (Please continue)", noteName(&buf, "\n# Please continue\r\nmore"));
    var many: [400]u8 = undefined;
    for (0..200) |i| @memcpy(many[i * 2 ..][0..2], "\u{e9}");
    const name = noteName(&buf, &many);
    try testing.expect(std.unicode.utf8ValidateSlice(name));
    try testing.expect(std.mem.endsWith(u8, name, "\u{2026})"));
    try testing.expectEqualStrings("Untitled (h\u{e9}\u{2026})", noteName(&buf, "h\u{e9}\xe2\x80"));
}

test "tab names: a name that fits is whole" {
    try expectFit(&.{ "a.md", "b.md" }, &.{ .{ .text = "a.md" }, .{ .text = "b.md" } }, 4);
}

test "tab names: names that start alike show their end, from a word on" {
    try expectFit(&.{
        "\u{2026}garden-plan-04.md",
        "\u{2026}garden-plan-05.md",
        "Shopping list for\u{2026}",
    }, &.{
        .{ .text = "2026-12-04-1310-garden-plan-04.md" },
        .{ .text = "2026-12-04-1455-garden-plan-05.md" },
        .{ .text = "Shopping list for next week.txt" },
    }, 18);
}

test "tab names: names that differ in the middle only still differ" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const names = [_]Name{
        .{ .text = "a-very-long-beginning-of-a-name-ONE-and-a-very-long-ending-of-it.md" },
        .{ .text = "a-very-long-beginning-of-a-name-TWO-and-a-very-long-ending-of-it.md" },
        .{ .text = "Untitled (the same words at the start and then something)" },
        .{ .text = "Untitled (the same words at the start and then nothing)" },
    };
    const got = try fit(arena.allocator(), &names, 20);
    try testing.expect(!std.mem.eql(u8, got[0], got[1]));
    try testing.expect(std.mem.indexOf(u8, got[0], "ONE") != null);
    try testing.expect(!std.mem.eql(u8, got[2], got[3]));
}

test "tab names: files of one name say their folder, as far as it takes" {
    try expectFit(&.{ "README.md (a/docs)", "README.md (b/docs)", "x.md" }, &.{
        .{ .text = "README.md", .folder = "/work/a/docs" },
        .{ .text = "README.md", .folder = "/work/b/docs" },
        .{ .text = "x.md", .folder = "/work/b/docs" },
    }, 30);
    // One document in two halves is one document.
    try expectFit(&.{ "x.md", "x.md" }, &.{ .{ .text = "x.md", .folder = "/a" }, .{ .text = "x.md", .folder = "/a" } }, 30);
}

test "tab names: a cut note keeps the shape of a note" {
    try expectFit(&.{"Untitled (Please con\u{2026})"}, &.{.{ .text = "Untitled (Please continue fixing it)" }}, 22);
}
