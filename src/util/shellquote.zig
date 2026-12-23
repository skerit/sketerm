//! Shared POSIX-shell quoting (drag&drop paste, hint editor spawn).

const std = @import("std");

pub fn shellSafeChar(b: u8) bool {
    return switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '/', '-', '+', ':', '@', '%', '=', ',' => true,
        else => false,
    };
}

/// Single-quote `s` for the shell unless every byte is safe bare.
/// Embedded single quotes become the standard '\'' dance.
pub fn appendQuoted(list: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    var safe = s.len > 0;
    for (s) |b| {
        if (!shellSafeChar(b)) {
            safe = false;
            break;
        }
    }
    if (safe) {
        try list.appendSlice(allocator, s);
        return;
    }
    try appendAlwaysQuoted(list, allocator, s);
}

/// `s` as one shell word (`appendQuoted`), allocated.
pub fn quoted(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    try appendQuoted(&list, allocator, s);
    return list.toOwnedSlice(allocator);
}

/// Single-quote `s` as one shell word even when every byte is safe bare.
pub fn appendAlwaysQuoted(list: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try list.append(allocator, '\'');
    try appendQuotedBody(list, allocator, s);
    try list.append(allocator, '\'');
}

/// The inside of a single-quoted word: `s` with each `'` written as `'\''`, no surrounding quotes.
pub fn appendQuotedBody(list: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |b| {
        if (b == '\'') {
            try list.appendSlice(allocator, "'\\''");
        } else {
            try list.append(allocator, b);
        }
    }
}

/// The text that `word`, as `printf %q` of bash or zsh writes it, stands for; null when it is no
/// such word (a bare space or `;` is never written) or `out` is too small.
pub fn unquote(out: []u8, word: []const u8) ?[]const u8 {
    var w = std.Io.Writer.fixed(out);
    unquoteTo(&w, word) catch return null;
    return w.buffered();
}

const UnquoteError = std.Io.Writer.Error || error{Malformed};

fn unquoteTo(w: *std.Io.Writer, word: []const u8) UnquoteError!void {
    var i: usize = 0;
    while (i < word.len) {
        const b = word[i];
        i += 1;
        switch (b) {
            '\\' => {
                if (i == word.len) return error.Malformed;
                try w.writeByte(word[i]);
                i += 1;
            },
            '\'' => {
                const end = std.mem.indexOfScalarPos(u8, word, i, '\'') orelse return error.Malformed;
                try w.writeAll(word[i..end]);
                i = end + 1;
            },
            '$' => i = try ansiCTo(w, word, i),
            0...' ', '"', '`', ';', '|', '&', '<', '>', '(', ')' => return error.Malformed,
            else => try w.writeByte(b),
        }
    }
}

/// The `'...'` of a `$'...'` that starts at `start`.
/// @return the index behind it.
fn ansiCTo(w: *std.Io.Writer, word: []const u8, start: usize) UnquoteError!usize {
    if (start == word.len or word[start] != '\'') return error.Malformed;
    var i = start + 1;
    while (i < word.len) {
        const b = word[i];
        i += 1;
        if (b == '\'') return i;
        if (b != '\\') {
            try w.writeByte(b);
            continue;
        }
        if (i == word.len) break;
        const letter = word[i];
        i += 1;
        try w.writeByte(switch (letter) {
            'a' => 0x07,
            'b' => 0x08,
            't' => '\t',
            'n' => '\n',
            'v' => 0x0b,
            'f' => 0x0c,
            'r' => '\r',
            'e', 'E' => 0x1b,
            '\\', '\'', '"', '?' => letter,
            '0'...'7' => blk: {
                var end = i;
                while (end < word.len and end < i + 2 and word[end] >= '0' and word[end] <= '7') end += 1;
                const digits = word[i - 1 .. end];
                i = end;
                break :blk std.fmt.parseInt(u8, digits, 8) catch return error.Malformed;
            },
            else => return error.Malformed,
        });
    }
    return error.Malformed;
}

test "appendQuoted: bare when safe, quoted + escaped otherwise" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    try appendQuoted(&out, a, "/safe/path.txt");
    try std.testing.expectEqualStrings("/safe/path.txt", out.items);

    out.clearRetainingCapacity();
    try appendQuoted(&out, a, "has space");
    try std.testing.expectEqualStrings("'has space'", out.items);

    out.clearRetainingCapacity();
    try appendQuoted(&out, a, "o'brien");
    try std.testing.expectEqualStrings("'o'\\''brien'", out.items);

    out.clearRetainingCapacity();
    try appendQuoted(&out, a, "");
    try std.testing.expectEqualStrings("''", out.items);
}

test "appendAlwaysQuoted makes any path one shell word" {
    const t = std.testing;
    const a = t.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendAlwaysQuoted(&out, a, "/tmp/a b;rm -rf /");
    try t.expectEqualStrings("'/tmp/a b;rm -rf /'", out.items);
    out.clearRetainingCapacity();
    // A single quote closes, escapes and reopens; the word never splits.
    try appendAlwaysQuoted(&out, a, "it's");
    try t.expectEqualStrings("'it'\\''s'", out.items);
    out.clearRetainingCapacity();
    // Unlike appendQuoted, a safe-bare word is still quoted.
    try appendAlwaysQuoted(&out, a, "/safe/path.txt");
    try t.expectEqualStrings("'/safe/path.txt'", out.items);
}

test "unquote reads what printf %q of bash and zsh writes" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    for ([_][2][]const u8{
        .{ "echo\\ \\'a\\ b\\'\\ \\|\\ cat", "echo 'a b' | cat" },
        .{ "a\\;b\\ \\\"c\\\"\\ \\\\d\\ \\$x\\ \\`y\\`\\ !z\\ ~q\\ \\{a,b\\}\\ \\[x\\]\\*\\ \\#h", "a;b \"c\" \\d $x `y` !z ~q {a,b} [x]* #h" },
        .{ "$'for i in 1 2\\ndo echo $i\\ndone'", "for i in 1 2\ndo echo $i\ndone" },
        .{ "for\\ i\\ in\\ 1\\ 2$'\\n'do\\ echo\\ \\$i$'\\n'done", "for i in 1 2\ndo echo $i\ndone" },
        .{ "caf\u{e9}\\ \u{2713}", "caf\u{e9} \u{2713}" },
        .{ "$'caf\\303\\251 \\342\\234\\223'", "caf\u{e9} \u{2713}" },
        .{ "a$'\\001'b$'\\t'c$'\\033'd$'\\177'", "a\x01b\tc\x1bd\x7f" },
        .{ "$'a\\Eb\\\\\\'\\0011'", "a\x1bb\\'\x011" },
        .{ "it\\'s", "it's" },
        .{ "''", "" },
        .{ "", "" },
    }) |case| try t.expectEqualStrings(case[1], unquote(&buf, case[0]) orelse return error.Refused);
    // Not written by it: a text nobody quoted, or half a word.
    for ([_][]const u8{ "ls -l", "a;b", "echo \"x\"", "$HOME", "a\\", "'a", "$'a", "$'a\\", "$'\\q'", "$'\\777'" }) |word| {
        try t.expectEqual(null, unquote(&buf, word));
    }
    // Never a part of the text.
    try t.expectEqual(null, unquote(buf[0..3], "make"));
    try t.expectEqual(null, unquote(buf[0..3], "'make'"));
}
