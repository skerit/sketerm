//! The words of a line that a dictionary can judge. What is no language
//! is passed over: paths, addresses, names with digits, underscores or
//! capitals inside, abbreviations in capitals, and code in Markdown.

const std = @import("std");
const unicode = @import("unicode.zig");
const Kind = @import("kind.zig").Kind;

pub const Word = struct { from: usize, to: usize };

pub const Words = struct {
    text: []const u8,
    /// Highlight kind of each byte; null for a text without any.
    kinds: ?[]const u8 = null,
    at: usize = 0,
    /// End of the run of non-blanks `at` is in, when that was looked at.
    chunk_end: usize = 0,

    pub fn next(self: *Words) ?Word {
        const t = self.text;
        while (self.at < t.len) {
            if (self.at >= self.chunk_end) {
                while (self.at < t.len and isBlank(t[self.at])) self.at += 1;
                const start = self.at;
                var end = start;
                while (end < t.len and !isBlank(t[end])) end += 1;
                self.chunk_end = end;
                if (isTechnical(t[start..end])) self.at = end;
                continue;
            }
            const w = self.word() orelse continue;
            if (self.isProse(w.from) and !isName(t[w.from..w.to])) return w;
        }
        return null;
    }

    /// The letters from `at` on; steps over one character that is none.
    fn word(self: *Words) ?Word {
        const t = self.text;
        const from = self.at;
        var letters: usize = 0;
        var i = from;
        while (i < self.chunk_end) {
            const d = unicode.decodeAt(t, i);
            const apostrophe = d.cp == '\'' or d.cp == 0x2019;
            if (apostrophe) {
                if (i == from or i + d.len >= self.chunk_end or !isLetter(unicode.decodeAt(t, i + d.len).cp)) break;
            } else if (!isLetter(d.cp)) break else letters += 1;
            i += d.len;
        }
        if (i == from) {
            self.at += unicode.decodeAt(t, from).len;
            return null;
        }
        self.at = i;
        return if (letters < 2) null else .{ .from = from, .to = i };
    }

    fn isProse(self: *const Words, at: usize) bool {
        const kinds = self.kinds orelse return true;
        return switch (@as(Kind, @enumFromInt(kinds[at]))) {
            .none, .heading, .emphasis, .strong, .strong_emphasis, .quote, .struck, .link => true,
            else => false,
        };
    }
};

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

fn isLetter(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphabetic(@intCast(cp));
    return unicode.wordClassOf(cp) == .word;
}

/// A path, an address, code: something in it that no sentence has.
fn isTechnical(chunk: []const u8) bool {
    if (std.mem.indexOf(u8, chunk, "()") != null) return true;
    const t = std.mem.trim(u8, chunk, "()[]{}<>\"'*_~.,;:!?");
    for (t, 0..) |b, i| switch (b) {
        '/', '\\', '@', '_', '=', '#', '$', '%', '&', '|', '+', '<', '>', '{', '}', '0'...'9' => return true,
        // `file.txt` and `a::b`, but not `end).` or `word:`.
        '.', ':' => if (i > 0 and i + 1 < t.len and std.ascii.isAlphanumeric(t[i - 1]) and !std.mem.startsWith(u8, t[i..], "..")) return true,
        else => {},
    };
    return false;
}

/// `sketermMux`, `NASA`, `iPhone`: a capital after the first letter.
fn isName(word: []const u8) bool {
    for (word[1..]) |b| if (std.ascii.isUpper(b)) return true;
    return false;
}

const testing = std.testing;

fn expectWords(text: []const u8, kinds: ?[]const u8, want: []const []const u8) !void {
    var it = Words{ .text = text, .kinds = kinds };
    for (want) |w| {
        const got = it.next() orelse {
            std.debug.print("no more words, wanted {s}\n", .{w});
            return error.Missing;
        };
        try testing.expectEqualStrings(w, text[got.from..got.to]);
    }
    try testing.expect(it.next() == null);
}

test "prosewords: what is a word and what is not" {
    try expectWords("Don't stop, caf\u{e9}'s (quoted) \"well-known\" words.", null, &.{ "Don't", "stop", "caf\u{e9}'s", "quoted", "well", "known", "words" });
    try expectWords("see /usr/lib/x, a@b.c, https://a.b/c and file.txt v2 done", null, &.{ "see", "and", "done" });
    try expectWords("call init() of sketermMux at NASA, a b", null, &.{ "call", "of", "at" });
    try expectWords("**bold** _slanted_ word: next... yes", null, &.{ "bold", "slanted", "word", "next", "yes" });
    try expectWords("foto\u{2019}s 'quoted' '", null, &.{ "foto\u{2019}s", "quoted" });
    try expectWords("", null, &.{});
}

test "prosewords: code in Markdown is no prose" {
    const text = "a word `code` last";
    var kinds: [text.len]u8 = @splat(@intFromEnum(Kind.none));
    @memset(kinds[8..12], @intFromEnum(Kind.string));
    try expectWords(text, &kinds, &.{ "word", "last" });
}

test "prosewords: any bytes are walked to their end" {
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    for (0..2000) |_| {
        var buf: [40]u8 = undefined;
        for (&buf) |*b| b.* = if (rnd.boolean()) "aB' .\xc3\xa9\xe2/"[rnd.uintLessThan(usize, 10)] else rnd.int(u8);
        var it = Words{ .text = &buf };
        var last: usize = 0;
        while (it.next()) |w| {
            try testing.expect(w.from >= last and w.to > w.from and w.to <= buf.len);
            last = w.to;
        }
    }
}
