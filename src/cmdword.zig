//! A first word on the `sketerm` command line that names nothing.
//!
//! Every unknown argument used to be ignored, so a mistyped subcommand
//! opened a terminal window and said nothing. The case that hurt was a
//! config that passes a whole command as ONE argument ("mcp --log DIR"):
//! an assistant's app then opened a window each time it looked for the
//! MCP server, and reported only that the connection closed.

const std = @import("std");

/// Words `main` acts on that are not answered before GApplication starts.
const WINDOW_WORDS = [_][]const u8{ "files", "edit", "editor", "view", "viewer", "web", "play" };

/// Words answered by a subcommand of their own.
const COMMANDS = [_][]const u8{ "cli", "mcp", "peer", "app", "mux", "mount", "run", "portal", "doctor", "motion", "ssh" };

pub const Stray = union(enum) {
    /// No subcommand is called that.
    unknown: []const u8,
    /// A known subcommand and its arguments in one string.
    joined: []const u8,
};

/// What is wrong with the first argument of a run that would open a
/// terminal window; null when nothing is. Options, paths and addresses are
/// not words, and stay ignored as they were.
pub fn check(first: []const u8) ?Stray {
    const end = std.mem.indexOfAny(u8, first, " \t") orelse first.len;
    const word = first[0..end];
    if (word.len == 0 or word[0] == '-') return null;
    for (word) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return null;
    const known = isIn(&WINDOW_WORDS, word) or isIn(&COMMANDS, word);
    if (end < first.len) return if (known) .{ .joined = first } else null;
    return if (known) null else .{ .unknown = word };
}

fn isIn(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// The line for stderr.
pub fn message(buf: []u8, stray: Stray) [:0]const u8 {
    return switch (stray) {
        .unknown => |word| std.fmt.bufPrintSentinel(buf, "sketerm: no command is called '{s}'; `sketerm --help` lists them\n", .{word}, 0),
        .joined => |all| std.fmt.bufPrintSentinel(buf, "sketerm: '{s}' arrived as one argument; pass each word separately\n", .{all}, 0),
    } catch "sketerm: unknown command; `sketerm --help` lists them\n";
}

test "a first word that names nothing is refused, options and paths are not" {
    const t = std.testing;
    try t.expectEqualStrings("mpc", check("mpc").?.unknown);
    try t.expectEqualStrings("mcp --log /tmp/x", check("mcp --log /tmp/x").?.joined);
    for ([_][]const u8{
        "",          "--toggle",  "-e",    "-e htop", "/home/u", "./x.txt", "~/x", ".", "file:///x", "https://example.org",
        "notes.txt", "My Folder", "files", "play",    "ssh",     "mcp",
    }) |fine| try t.expect(check(fine) == null);

    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("sketerm: 'mcp --log x' arrived as one argument; pass each word separately\n", message(&buf, check("mcp --log x").?));
    try t.expect(std.mem.indexOf(u8, message(&buf, .{ .unknown = "mpc" }), "'mpc'") != null);
    var small: [8]u8 = undefined;
    try t.expect(message(&small, .{ .unknown = "mpc" }).len > 0);
}
