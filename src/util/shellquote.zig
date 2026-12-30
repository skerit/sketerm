//! Shared shell quoting (drag&drop paste, hint editor spawn, lines typed at a prompt).

const std = @import("std");
const c = @import("../c.zig").c;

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

/// The language of a prompt that a line is typed at.
pub const Shell = enum {
    /// sh, bash, zsh, ksh, and any that is not known.
    posix,
    fish,
    csh,

    /// By the name of its program, "" = not known.
    pub fn of(program: []const u8) Shell {
        const name = std.fs.path.basename(std.mem.trimStart(u8, program, "-"));
        if (std.mem.eql(u8, name, "fish")) return .fish;
        return if (std.mem.eql(u8, name, "csh") or std.mem.eql(u8, name, "tcsh")) .csh else .posix;
    }

    /// The command that gives the variable `name` the bytes `value`; nothing of it is left in `out` on an error.
    pub fn appendSet(self: Shell, out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        const before = out.items.len;
        errdefer out.shrinkRetainingCapacity(before);
        try out.appendSlice(allocator, switch (self) {
            .posix => "",
            .fish => "set -gx ",
            .csh => "setenv ",
        });
        try out.appendSlice(allocator, name);
        try out.append(allocator, if (self == .posix) '=' else ' ');
        try self.appendWord(out, allocator, value);
    }

    /// `value` bare when no shell reads anything into it (`appendQuoted`), else as `appendWord` does.
    pub fn appendArg(self: Shell, out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) !void {
        if (value.len > 0 and for (value) |b| {
            if (!shellSafeChar(b)) break false;
        } else true) return out.appendSlice(allocator, value);
        return self.appendWord(out, allocator, value);
    }

    /// `value` as one quoted word. A key press (a tab, a line end) and bytes that are no text cannot be typed, so
    /// `printf` writes those.
    /// @return error.NoShellForm for a value that has no such word: csh has none for what cannot be typed, and the
    ///         others drop a line end at the end.
    pub fn appendWord(self: Shell, out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) !void {
        const typed = std.unicode.utf8ValidateSlice(value) and for (value) |b| {
            if (std.ascii.isControl(b)) break false;
        } else true;
        if (!typed) {
            if (self == .csh or value[value.len - 1] == '\n') return error.NoShellForm;
            return appendPrintf(out, allocator, value);
        }
        try out.append(allocator, '\'');
        for (value) |b| {
            const escaped: []const u8 = switch (b) {
                '\'' => if (self == .fish) "\\'" else "'\\''",
                '\\' => if (self == .fish) "\\\\" else "\\",
                // csh looks for its history between quotes as well.
                '!' => if (self == .csh) "\\!" else "!",
                else => &.{b},
            };
            try out.appendSlice(allocator, escaped);
        }
        try out.append(allocator, '\'');
    }
};

/// `"$(printf '...')"`, the same in fish and the POSIX shells, with what the shell or the terminal would take for
/// something else as `\ooo`; `!` because bash looks for its history between double quotes.
fn appendPrintf(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) !void {
    try out.appendSlice(allocator, "\"$(printf '");
    var rest = value;
    while (rest.len > 0) {
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
        const text = n > 0 and n <= rest.len and std.unicode.utf8ValidateSlice(rest[0..n]);
        const plain = text and switch (rest[0]) {
            '\'', '\\', '!' => false,
            else => |b| !std.ascii.isControl(b),
        };
        if (plain and rest[0] == '%') {
            try out.appendSlice(allocator, "%%");
        } else if (plain) {
            try out.appendSlice(allocator, rest[0..n]);
        } else {
            try out.print(allocator, "\\{o:0>3}", .{rest[0]});
        }
        rest = rest[if (text) n else 1..];
    }
    try out.appendSlice(allocator, "')\"");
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

test "a dropped name is bare where it can be, and in the words of the shell where not" {
    const t = std.testing;
    for ([_]struct { Shell, []const u8, []const u8 }{
        .{ .posix, "/home/user/file.txt", "/home/user/file.txt" },
        .{ .fish, "/home/user/file.txt", "/home/user/file.txt" },
        .{ .csh, "/home/user/file.txt", "/home/user/file.txt" },
        .{ .posix, "/tmp/my file (1).png", "'/tmp/my file (1).png'" },
        .{ .fish, "/tmp/my file (1).png", "'/tmp/my file (1).png'" },
        .{ .posix, "/tmp/it's a\\", "'/tmp/it'\\''s a\\'" },
        .{ .fish, "/tmp/it's a\\", "'/tmp/it\\'s a\\\\'" },
        .{ .csh, "/tmp/wow!", "'/tmp/wow\\!'" },
        .{ .fish, "/tmp/caf\xe9", "\"$(printf '/tmp/caf\\351')\"" },
        .{ .posix, "", "''" },
    }) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(t.allocator);
        try case[0].appendArg(&out, t.allocator, case[1]);
        try t.expectEqualStrings(case[2], out.items);
    }
}

test "a variable is set in the words of each shell" {
    const t = std.testing;
    const a = t.allocator;
    for ([_]struct { []const u8, Shell }{
        .{ "fish", .fish }, .{ "-fish", .fish }, .{ "/usr/bin/fish", .fish }, .{ "tcsh", .csh }, .{ "bash", .posix }, .{ "", .posix }, .{ "fisherman", .posix },
    }) |case| try t.expectEqual(case[1], Shell.of(case[0]));

    for ([_]struct { value: []const u8, posix: []const u8, fish: []const u8, csh: ?[]const u8 }{
        .{ .value = "", .posix = "V=''", .fish = "set -gx V ''", .csh = "setenv V ''" },
        .{ .value = "/a b", .posix = "V='/a b'", .fish = "set -gx V '/a b'", .csh = "setenv V '/a b'" },
        .{ .value = "it's", .posix = "V='it'\\''s'", .fish = "set -gx V 'it\\'s'", .csh = "setenv V 'it'\\''s'" },
        .{ .value = "a\\\\b\\", .posix = "V='a\\\\b\\'", .fish = "set -gx V 'a\\\\\\\\b\\\\'", .csh = "setenv V 'a\\\\b\\'" },
        .{ .value = "wow!", .posix = "V='wow!'", .fish = "set -gx V 'wow!'", .csh = "setenv V 'wow\\!'" },
        .{ .value = "a\tb!\xe9%", .posix = "V=\"$(printf 'a\\011b\\041\\351%%')\"", .fish = "set -gx V \"$(printf 'a\\011b\\041\\351%%')\"", .csh = null },
    }) |case| for ([_]Shell{ .posix, .fish, .csh }, [_]?[]const u8{ case.posix, case.fish, case.csh }) |shell, want| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        if (want) |line| {
            try shell.appendSet(&out, a, "V", case.value);
            try t.expectEqualStrings(line, out.items);
        } else {
            try t.expectError(error.NoShellForm, shell.appendSet(&out, a, "V", case.value));
            try t.expectEqualStrings("", out.items);
        }
    };
}

test "every shell here reads back the bytes a variable was given" {
    const t = std.testing;
    const a = t.allocator;
    const pathz = @import("pathz.zig");
    var td = pathz.TempDir.make("shell") orelse return error.SkipZigTest;
    defer td.remove();
    const odd = [_][]const u8{ "", "/a b", "it's", "\\", "a\\\\b\\'c\\", "$HOME `id` $(id) {a,b} * ~ # ; & | < > \"", "wow!! !x", "two\nlines", "a\tb\x1b[31m\x7f", "caf\xe9 \u{e9} 5%s 5%%", "-n", "\\n\\101" };
    for ([_][:0]const u8{ "sh", "bash", "zsh", "fish", "tcsh" }) |program| {
        const shell = Shell.of(program);
        // One script sets them all, each printed with a NUL behind it.
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        var sent: [odd.len][]const u8 = undefined;
        var n_sent: usize = 0;
        for (odd) |value| {
            shell.appendSet(&out, a, "V", value) catch |err| {
                try t.expectEqual(error.NoShellForm, err);
                try t.expectEqual(Shell.csh, shell);
                continue;
            };
            try out.appendSlice(a, "\nenv printf '%s\\0' \"$V\"\n");
            sent[n_sent] = value;
            n_sent += 1;
        }
        const script = try std.fmt.allocPrintSentinel(a, "{s}/script", .{td.path()}, 0);
        defer a.free(script);
        const f = c.fopen(script.ptr, "wb") orelse return error.CreateFailed;
        _ = c.fwrite(out.items.ptr, 1, out.items.len, f);
        _ = c.fclose(f);
        const command = try std.fmt.allocPrintSentinel(a, "command -v {s} >/dev/null || exit 9; HOME='{s}' XDG_CONFIG_HOME='{s}' exec {s} '{s}'", .{ program, td.path(), td.path(), program, script }, 0);
        defer a.free(command);
        const p = c.popen(command.ptr, "r") orelse return error.SkipZigTest;
        var got: [2048]u8 = undefined;
        const n = c.fread(&got, 1, got.len, p);
        if ((c.pclose(p) >> 8) & 0xff == 9) continue; // that shell is not here
        errdefer std.debug.print("{s} on: {s}\n", .{ program, out.items });
        var answers = std.mem.splitScalar(u8, got[0..n], 0);
        for (sent[0..n_sent]) |value| try t.expectEqualStrings(value, answers.next() orelse return error.ShellStoppedEarly);
        try t.expectEqualStrings("", answers.rest());
    }
}
