//! Links in a text: which address is written at a place in a line, and
//! what an address means (a web page, a file, a heading).

const std = @import("std");
const quickopen = @import("quickopen.zig");
const paths = @import("../filebrowser/paths.zig");

/// Bytes [from, to) of a line and the address in them.
pub const Found = struct { from: usize, to: usize };

pub const Target = union(enum) {
    /// For the desktop to open.
    uri: []const u8,
    /// A heading of the same document, without its `#`.
    heading: []const u8,
    file: File,
    /// An address nothing here opens.
    other,
};

pub const File = struct {
    /// As written: absolute, below `~/`, or from the document's folder.
    path: []const u8,
    line: ?usize = null,
    col: usize = 1,
    heading: []const u8 = "",
};

const URI_SCHEMES = [_][]const u8{ "https://", "http://", "mailto:", "ftp://" };

/// What `address` means. `buf` holds a decoded path. `written` says that
/// it stood in the text as it is, not in a Markdown link, where spaces
/// and the like are written as `%20`.
pub fn read(address: []const u8, written: bool, buf: []u8) Target {
    const t = std.mem.trim(u8, address, " \t\r\n");
    if (t.len == 0) return .other;
    if (t[0] == '#') return if (t.len > 1) .{ .heading = t[1..] } else .other;
    for (URI_SCHEMES) |s| if (std.ascii.startsWithIgnoreCase(t, s)) return .{ .uri = t };
    var rest = t;
    var coded = !written;
    if (std.ascii.startsWithIgnoreCase(t, "file://")) {
        rest = t["file://".len..];
        if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
        if (rest.len == 0 or rest[0] != '/') return .other;
        coded = true;
    } else if (hasScheme(t)) return .other;

    var file = File{ .path = rest };
    if (std.mem.indexOfScalar(u8, rest, '#')) |h| {
        const after = rest[h + 1 ..];
        // `file.md#L12`, as GitHub writes a line; `#` can also be in a name.
        if (after.len > 1 and after[0] == 'L') {
            var n: usize = 1;
            while (n < after.len and std.ascii.isDigit(after[n])) n += 1;
            if (n > 1) {
                file.line = std.fmt.parseInt(usize, after[1..n], 10) catch null;
                file.path = rest[0..h];
            }
        } else if (!written) {
            file.path = rest[0..h];
            file.heading = after;
        }
    }
    if (file.line == null and file.heading.len == 0) {
        const q = quickopen.Query.parse(file.path);
        file.path = q.text;
        file.line = q.line;
        file.col = q.col;
    }
    if (coded) if (paths.urlUnescape(file.path, buf)) |p| {
        file.path = p;
    };
    if (file.path.len == 0) return .other;
    return .{ .file = file };
}

/// `word:` in front, two letters or more; `name.zig:12` is a place in a file.
fn hasScheme(t: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, t, ':') orelse return false;
    if (colon < 2 or !std.ascii.isAlphabetic(t[0])) return false;
    for (t[0..colon]) |b| if (!std.ascii.isAlphanumeric(b) and b != '+' and b != '-') return false;
    return colon + 1 < t.len and !std.ascii.isDigit(t[colon + 1]);
}

/// The web address or the absolute path written around byte `at` of `line`.
pub fn inLine(line: []const u8, at: usize) ?Found {
    if (at >= line.len) return null;
    // Between quotes or backticks a path may have spaces.
    for ("`\"'") |q| {
        const open = std.mem.lastIndexOfScalar(u8, line[0..at], q) orelse continue;
        const close = std.mem.indexOfScalarPos(u8, line, at, q) orelse continue;
        const inner = line[open + 1 .. close];
        // An even number of them before it: `open` closes an earlier pair.
        if (std.mem.count(u8, line[0..open], &.{q}) % 2 == 1) continue;
        if (startsPath(inner) and std.mem.indexOf(u8, inner, " /") == null and std.mem.indexOf(u8, inner, " -") == null)
            return .{ .from = open + 1, .to = close };
    }
    const STOP = " \t\r`\"'<>|,;";
    var from = at;
    while (from > 0 and std.mem.indexOfScalar(u8, STOP, line[from - 1]) == null) from -= 1;
    var to = at;
    while (to < line.len and std.mem.indexOfScalar(u8, STOP, line[to]) == null) to += 1;
    if (from == to) return null;
    // Something may be glued to the front: `(https://`, `see:/etc/x`.
    const word = line[from..to];
    const start = for (URI_SCHEMES ++ [_][]const u8{"file://"}) |s| {
        if (std.mem.indexOf(u8, word, s)) |i| break i;
    } else std.mem.indexOfAny(u8, word, "/~") orelse return null;
    from += start;
    if (start > 0 and line[from] == '/' and std.mem.indexOfScalar(u8, "([{=:", line[from - 1]) == null) return null;
    while (to > from) : (to -= 1) switch (line[to - 1]) {
        '.', ':', '!', '?', '*', '_' => {},
        inline ')', ']', '}' => |c| {
            const open: u8 = switch (c) {
                ')' => '(',
                ']' => '[',
                else => '{',
            };
            if (std.mem.count(u8, line[from..to], &.{c}) <= std.mem.count(u8, line[from..to], &.{open})) break;
        },
        else => break,
    };
    if (at < from or at >= to) return null;
    const found = line[from..to];
    if (startsPath(found)) return .{ .from = from, .to = to };
    for (URI_SCHEMES ++ [_][]const u8{"file://"}) |s| if (std.mem.startsWith(u8, found, s) and found.len > s.len) return .{ .from = from, .to = to };
    return null;
}

/// `/a/b` or `~/a`; one name after a slash (`/help`) is a command as often as a file.
fn startsPath(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "~/")) return t.len > 2;
    if (t.len < 4 or t[0] != '/' or t[1] == '/' or t[1] == ' ') return false;
    return std.mem.indexOfScalarPos(u8, t, 2, '/') != null;
}

/// `path` from folder `dir`, without `.` and `..`; caller owns it.
pub fn resolve(alloc: std.mem.Allocator, dir: []const u8, home: ?[]const u8, path: []const u8) error{ OutOfMemory, NoHome }![]u8 {
    if (std.mem.startsWith(u8, path, "~/")) return std.fs.path.resolvePosix(alloc, &.{ home orelse return error.NoHome, path[2..] });
    return std.fs.path.resolvePosix(alloc, &.{ if (dir.len == 0) "/" else dir, path });
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

fn expectIn(line: []const u8, near: []const u8, want: ?[]const u8) !void {
    const at = std.mem.indexOf(u8, line, near).?;
    const got = inLine(line, at);
    if (want) |w| {
        const f = got orelse return error.NothingFound;
        try testing.expectEqualStrings(w, line[f.from..f.to]);
    } else try testing.expect(got == null);
}

test "links: what is written around a place in a line" {
    try expectIn("see https://a.b/c?d=e. Then", "b/c", "https://a.b/c?d=e");
    try expectIn("(https://a.b/c_(d))", "a.b", "https://a.b/c_(d)");
    try expectIn("the log is /var/log/x.log, and", "log/x", "/var/log/x.log");
    try expectIn("in `/home/me/My Notes/a.md` now", "Notes", "/home/me/My Notes/a.md");
    try expectIn("`one` two `/a/b c` d", "two", null);
    try expectIn("run `ls -l /tmp/a /tmp/b`", "/tmp/b", "/tmp/b");
    try expectIn("at /src/main.zig:120:7: error", "main", "/src/main.zig:120:7");
    try expectIn("~/notes/x.md", "x.md", "~/notes/x.md");
    try expectIn("dir=/usr/lib/cef", "lib", "/usr/lib/cef");
    try expectIn("and/or, 1/2, src/ui/x.zig", "or", null);
    try expectIn("and/or, 1/2, src/ui/x.zig", "ui", null);
    try expectIn("type /help or /effort", "help", null);
    try expectIn("plain words", "words", null);
    try testing.expect(inLine("abc", 3) == null);
}

test "links: what an address means" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("https://a.b", read(" https://a.b ", false, &buf).uri);
    try testing.expectEqualStrings("a-part", read("#a-part", false, &buf).heading);
    try testing.expectEqual(Target.other, read("javascript:alert(1)", false, &buf));
    try testing.expectEqual(Target.other, read("", false, &buf));

    const place = read("/src/main.zig:120:7", true, &buf).file;
    try testing.expectEqualStrings("/src/main.zig", place.path);
    try testing.expectEqual(@as(?usize, 120), place.line);
    try testing.expectEqual(@as(usize, 7), place.col);
    const lined = read("docs/a%20b.md#L12", false, &buf).file;
    try testing.expectEqualStrings("docs/a b.md", lined.path);
    try testing.expectEqual(@as(?usize, 12), lined.line);
    const part = read("../x.md#some-part", false, &buf).file;
    try testing.expectEqualStrings("../x.md", part.path);
    try testing.expectEqualStrings("some-part", part.heading);
    try testing.expectEqualStrings("/a/b c", read("file:///a/b%20c", true, &buf).file.path);
    try testing.expectEqualStrings("main.zig", read("main.zig:3", false, &buf).file.path);
    // As written, a percent sign and a `#` belong to the name.
    try testing.expectEqualStrings("/a/100%25#x", read("/a/100%25#x", true, &buf).file.path);
}

test "links: a path from the document's folder" {
    const a = testing.allocator;
    for ([_][3][]const u8{
        .{ "/home/me/notes", "docs/x.md", "/home/me/notes/docs/x.md" },
        .{ "/home/me/notes", "../y.md", "/home/me/y.md" },
        .{ "/home/me", "/etc/./z", "/etc/z" },
        .{ "", "~/q", "/home/me/q" },
    }) |c| {
        const got = try resolve(a, c[0], "/home/me", c[1]);
        defer a.free(got);
        try testing.expectEqualStrings(c[2], got);
    }
    try testing.expectError(error.NoHome, resolve(a, "/", null, "~/q"));
}
