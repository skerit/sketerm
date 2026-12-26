//! The file browser verbs that TYPE into the pane's shell (Open in
//! Terminal, Export Selection to Shell, Batch Rename in $EDITOR): when
//! typing is safe, and the exact text typed. Pure (both test roots);
//! `ui/browser/ops.zig` `typeIntoShell` is the one caller that writes.
//!
//! Typing is only right when the shell is on the SAME host as the tab
//! (a remote tab's paths mean nothing to a local shell, and the
//! reverse), when the session is live, and when the shell is not
//! hidden under a full-screen program (alternate screen: vim, less,
//! top), which would receive the keys as commands of its own.

const std = @import("std");
const c = @import("../c.zig").c;
const shellquote = @import("../util/shellquote.zig");
const rawname = @import("../util/rawname.zig");

pub const Verdict = enum {
    ok,
    /// The pane's shell runs on another host than the tab's files.
    other_host,
    /// A full-screen program owns the terminal.
    busy,
    /// No live session to type into.
    no_shell,

    pub fn phrase(self: Verdict) []const u8 {
        return switch (self) {
            .ok => "",
            .other_host => "this pane's shell runs on another host than these files",
            .busy => "a full-screen program is running in this pane's shell",
            .no_shell => "this pane has no live shell",
        };
    }
};

const hostEq = @import("../util/strz.zig").eqOpt;

/// `shell_host` is the browser host identity of the pane's session
/// (`paths.browserHost`), `tab_host` the tab's (null = this machine).
pub fn verdict(live: bool, shell_host: ?[]const u8, tab_host: ?[]const u8, alt_screen: bool) Verdict {
    if (!live) return .no_shell;
    if (!hostEq(shell_host, tab_host)) return .other_host;
    if (alt_screen) return .busy;
    return .ok;
}

/// A typed line starts with Ctrl+U: whatever half-typed input sat at
/// the prompt is cleared instead of being prefixed to our command.
pub const KILL_LINE = "\x15";

/// `names` with a space between them as ONE quoted word: the bytes the files have, whatever text form a window holds.
/// Bytes that are no text cannot be typed (a terminal line is UTF-8 to the shell's editor), and `$'\xe9'` is not known
/// to fish, so `printf` writes them: `"$(printf 'caf\351')"` is the same in every shell.
pub fn appendNames(out: *std.ArrayList(u8), allocator: std.mem.Allocator, names: []const []const u8) !void {
    const joined = try std.mem.join(allocator, " ", names);
    defer allocator.free(joined);
    if (!rawname.isMarked(joined)) return shellquote.appendAlwaysQuoted(out, allocator, joined);
    const bytes = try rawname.toBytes(allocator, joined);
    defer allocator.free(bytes);
    // The substitution drops line ends at its end: another name.
    if (bytes[bytes.len - 1] == '\n') return error.NoShellForm;
    try out.appendSlice(allocator, "\"$(printf '");
    var rest: []const u8 = bytes;
    while (rest.len > 0) {
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
        const text = n > 0 and n <= rest.len and std.unicode.utf8ValidateSlice(rest[0..n]);
        if (text and rest[0] == '%') {
            try out.appendSlice(allocator, "%%");
        } else if (text and rest[0] >= ' ' and rest[0] != '\'' and rest[0] != '\\' and rest[0] != 0x7f) {
            try out.appendSlice(allocator, rest[0..n]);
        } else {
            try out.print(allocator, "\\{o:0>3}", .{rest[0]});
        }
        rest = rest[if (text) n else 1..];
    }
    try out.appendSlice(allocator, "')\"");
}

/// `cd '<dir>'`.
pub fn cdLine(allocator: std.mem.Allocator, dir: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, KILL_LINE ++ "cd ");
    try appendNames(&out, allocator, &.{dir});
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

/// `SK_SEL='<first>'; SK_SEL_ALL='<a> <b> ...'` in the words of `shell` -- the first path,
/// and all of them space-joined inside ONE quoted word.
pub fn exportLine(allocator: std.mem.Allocator, shell: shellquote.Shell, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, KILL_LINE);
    for ([_][]const u8{ "SK_SEL", "SK_SEL_ALL" }, [_][]const []const u8{ paths[0..@min(1, paths.len)], paths }) |name, some| {
        const joined = try std.mem.join(allocator, " ", some);
        defer allocator.free(joined);
        const bytes = try rawname.toBytes(allocator, joined);
        defer allocator.free(bytes);
        if (out.items.len > KILL_LINE.len) try out.appendSlice(allocator, "; ");
        try shell.appendSet(&out, allocator, name, bytes);
    }
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

/// `"${EDITOR:-vi}" '<list>' && touch '<done>'`.
pub fn editorLine(allocator: std.mem.Allocator, list: []const u8, done: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, KILL_LINE ++ "\"${EDITOR:-vi}\" ");
    try shellquote.appendAlwaysQuoted(&out, allocator, list);
    try out.appendSlice(allocator, " && touch ");
    try shellquote.appendAlwaysQuoted(&out, allocator, done);
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

const tst = std.testing;

test "typing needs a live shell on the tab's host with no full-screen program" {
    try tst.expectEqual(Verdict.ok, verdict(true, null, null, false));
    try tst.expectEqual(Verdict.ok, verdict(true, "box", "box", false));
    try tst.expectEqual(Verdict.other_host, verdict(true, null, "box", false));
    try tst.expectEqual(Verdict.other_host, verdict(true, "box", null, false));
    try tst.expectEqual(Verdict.other_host, verdict(true, "a", "b", false));
    try tst.expectEqual(Verdict.busy, verdict(true, null, null, true));
    try tst.expectEqual(Verdict.no_shell, verdict(false, null, null, false));
}

test "typed lines clear the prompt and quote every path" {
    const a = tst.allocator;
    const cd = try cdLine(a, "/d/it's");
    defer a.free(cd);
    try tst.expectEqualStrings("\x15cd '/d/it'\\''s'\n", cd);
    for ([_]shellquote.Shell{ .posix, .fish }, [_][]const u8{
        "\x15SK_SEL='/a b'; SK_SEL_ALL='/a b /c'\\''d'\n",
        "\x15set -gx SK_SEL '/a b'; set -gx SK_SEL_ALL '/a b /c\\'d'\n",
    }) |shell, want| {
        const ex = try exportLine(a, shell, &.{ "/a b", "/c'd" });
        defer a.free(ex);
        try tst.expectEqualStrings(want, ex);
    }
    const ed = try editorLine(a, "/t/l.txt", "/t/l.done");
    defer a.free(ed);
    try tst.expectEqualStrings("\x15\"${EDITOR:-vi}\" '/t/l.txt' && touch '/t/l.done'\n", ed);
}

test "a name that is no text reaches the program as the bytes it has" {
    const a = tst.allocator;
    const name = "/d/it's 5%\\ caf\xe9 \u{e9}\n.txt";
    const text = try rawname.toText(a, name);
    defer a.free(text);
    const cd = try cdLine(a, text);
    defer a.free(cd);
    try tst.expectEqualStrings("\x15cd \"$(printf '/d/it\\047s 5%%\\134 caf\\351 \u{e9}\\012.txt')\"\n", cd);
    // What a shell makes of it.
    const ex = try exportLine(a, .posix, &.{ text, "/b" });
    defer a.free(ex);
    const script = try std.fmt.allocPrintSentinel(a, "{s}printf %s \"$SK_SEL_ALL\"", .{ex[1..]}, 0);
    defer a.free(script);
    const f = c.popen(script.ptr, "r") orelse return error.SkipZigTest;
    var got: [128]u8 = undefined;
    const n = c.fread(&got, 1, got.len, f);
    _ = c.pclose(f);
    try tst.expectEqualStrings(name ++ " /b", got[0..n]);

    const bad = try rawname.toText(a, "\xe9\n");
    defer a.free(bad);
    try tst.expectError(error.NoShellForm, cdLine(a, bad));
}
