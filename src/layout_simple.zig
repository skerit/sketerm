//! `.layout` text format — a plain alternative to the JSON layout
//! save file. Indent-based, one node per line:
//!
//!   Dev
//!     hsplit
//!       pane bash @ /tmp
//!       pane fish @ /home
//!
//!   Build
//!     pane cargo build --release @ /home/skerit/foo
//!
//!   Logs
//!     pane less /var/log/syslog
//!
//! Rules:
//!   - lines starting with `#` are comments
//!   - blank lines are ignored
//!   - 2 spaces per indent level
//!   - column 0 (no indent): tab title
//!   - the next indent level: a tree node, one of:
//!       pane <command...> [@ <cwd>]
//!       hsplit / vsplit       (followed by 2 indented children)

const std = @import("std");
const layout = @import("layout.zig");

/// Ceiling for a `.layout` file on load. The format is hand-written, so
/// a file this size is already far past anything a person types.
pub const MAX_FILE_BYTES: usize = 1024 * 1024;

/// A parsed simple-format layout. Owns its memory via the arena.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    value: layout.Layout,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};

pub const ParseError = error{
    BadIndent,
    UnknownNode,
    SplitNeedsTwoChildren,
    EmptyTab,
    UnclosedQuote,
    OutOfMemory,
};

const Line = struct {
    indent: usize,
    text: []const u8, // trimmed of leading indent only
    line_no: usize,
};

pub fn parse(allocator: std.mem.Allocator, src: []const u8) !Parsed {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    // Tokenize into trimmed lines with indent counts.
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(allocator);

    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        line_no += 1;
        var indent: usize = 0;
        var i: usize = 0;
        while (i < raw.len and raw[i] == ' ') : (i += 1) indent += 1;
        const tail = raw[i..];
        const trimmed = std.mem.trimEnd(u8, tail, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (indent % 2 != 0) return ParseError.BadIndent;
        try lines.append(allocator, .{
            .indent = indent / 2,
            .text = trimmed,
            .line_no = line_no,
        });
    }

    var tabs: std.ArrayList(layout.TabSpec) = .empty;

    var idx: usize = 0;
    while (idx < lines.items.len) {
        const head = lines.items[idx];
        if (head.indent != 0) return ParseError.BadIndent;
        idx += 1;

        // Collect indented body lines for this tab.
        const body_start = idx;
        while (idx < lines.items.len and lines.items[idx].indent > 0) : (idx += 1) {}
        const body = lines.items[body_start..idx];
        if (body.len == 0) return ParseError.EmptyTab;

        const tree = try parseTree(a, body, 1);
        try tabs.append(a, .{
            .title = try a.dupe(u8, head.text),
            .tree = tree,
        });
    }

    return .{
        .arena = arena,
        .value = .{ .version = 2, .tabs = try tabs.toOwnedSlice(a) },
    };
}

fn parseTree(a: std.mem.Allocator, lines: []const Line, expected_indent: usize) ParseError!layout.Tree {
    if (lines.len == 0) return ParseError.EmptyTab;
    const head = lines[0];
    if (head.indent != expected_indent) return ParseError.BadIndent;

    // hsplit / vsplit, optionally with `@ <ratio>` (0.0..1.0).
    if (nodeWord(head.text, "hsplit") or nodeWord(head.text, "vsplit")) {
        const word = head.text[0..6];
        const orient: layout.Orient = if (word[0] == 'h') .horizontal else .vertical;
        const rest = std.mem.trimStart(u8, head.text[6..], " \t");
        var ratio: f32 = 0.5;
        if (rest.len > 0) {
            if (rest[0] != '@') return ParseError.UnknownNode;
            const after = std.mem.trimStart(u8, rest[1..], " \t");
            ratio = std.fmt.parseFloat(f32, after) catch 0.5;
            if (!std.math.isFinite(ratio) or ratio <= 0.0 or ratio >= 1.0) ratio = 0.5;
        }
        const inner = lines[1..];
        const children = try collectTwo(a, inner, expected_indent + 1);
        const slots = try a.alloc(layout.Tree, 2);
        slots[0] = children.first;
        slots[1] = children.second;
        return .{ .split = .{ .orientation = orient, .ratio = ratio, .children = slots } };
    }

    if (nodeWord(head.text, "pane")) {
        if (lines.len != 1) return ParseError.BadIndent;
        return .{ .pane = try parsePane(a, head.text) };
    }

    return ParseError.UnknownNode;
}

fn nodeWord(text: []const u8, word: []const u8) bool {
    return std.mem.startsWith(u8, text, word) and
        (text.len == word.len or text[word.len] == ' ' or text[word.len] == '\t');
}

fn collectTwo(a: std.mem.Allocator, body: []const Line, child_indent: usize) ParseError!struct {
    first: layout.Tree,
    second: layout.Tree,
} {
    // Find the two top-level children at `child_indent`.
    var first_start: ?usize = null;
    var second_start: ?usize = null;
    for (body, 0..) |ln, i| {
        if (ln.indent < child_indent or (i == 0 and ln.indent != child_indent)) return ParseError.BadIndent;
        if (ln.indent == child_indent) {
            if (first_start == null) {
                first_start = i;
            } else if (second_start == null) {
                second_start = i;
            } else {
                return ParseError.SplitNeedsTwoChildren;
            }
        }
    }
    if (first_start == null or second_start == null) return ParseError.SplitNeedsTwoChildren;
    const first_lines = body[first_start.?..second_start.?];
    const second_lines = body[second_start.?..];
    return .{
        .first = try parseTree(a, first_lines, child_indent),
        .second = try parseTree(a, second_lines, child_indent),
    };
}

fn parsePane(a: std.mem.Allocator, text: []const u8) ParseError!layout.PaneSpec {
    // text begins with "pane "; parse: pane <command...> [@ <cwd>]
    const after = std.mem.trimStart(u8, text["pane".len..], " \t");
    var cmd: []const u8 = after;
    var cwd: []const u8 = "";
    if (try cwdSeparator(after)) |at| {
        cmd = std.mem.trimEnd(u8, after[0..at], " \t");
        cwd = std.mem.trimStart(u8, after[at + 3 ..], " \t");
    }
    if (cmd.len == 0) cmd = @import("util/profile.zig").getenv("SHELL") orelse "/bin/bash";

    // Tokenise with rudimentary quoting: `"..."` and `'...'` are taken
    // verbatim (no escape sequences inside), runs of spaces split.
    var parts: std.ArrayList([]const u8) = .empty;
    var token: std.ArrayList(u8) = .empty;
    defer token.deinit(a);
    var i: usize = 0;
    while (i < cmd.len) {
        if (cmd[i] == ' ' or cmd[i] == '\t') {
            i += 1;
            continue;
        }
        token.clearRetainingCapacity();
        while (i < cmd.len and cmd[i] != ' ' and cmd[i] != '\t') {
            if (cmd[i] == '"' or cmd[i] == '\'') {
                const quote = cmd[i];
                i += 1;
                const start = i;
                while (i < cmd.len and cmd[i] != quote) i += 1;
                if (i == cmd.len) return ParseError.UnclosedQuote;
                try token.appendSlice(a, cmd[start..i]);
                i += 1;
            } else {
                try token.append(a, cmd[i]);
                i += 1;
            }
        }
        try parts.append(a, try a.dupe(u8, token.items));
    }
    return .{
        .cwd = try a.dupe(u8, if (cwd.len > 0) cwd else "/"),
        .command = try parts.toOwnedSlice(a),
    };
}

/// A quoted ` @ ` belongs to the command, not the working-directory suffix.
fn cwdSeparator(text: []const u8) ParseError!?usize {
    var quote: ?u8 = null;
    for (text, 0..) |ch, i| {
        if (quote) |q| {
            if (ch == q) quote = null;
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
        } else if (std.mem.startsWith(u8, text[i..], " @ ")) {
            return i;
        }
    }
    if (quote != null) return ParseError.UnclosedQuote;
    return null;
}

fn show(w: *std.Io.Writer, tree: layout.Tree) std.Io.Writer.Error!void {
    switch (tree) {
        .pane => |p| {
            try w.writeAll(p.cwd);
            for (p.command) |arg| try w.print(" [{s}]", .{arg});
        },
        .split => |s| {
            try w.print("{t} {d} (", .{ s.orientation, s.ratio });
            for (s.children, 0..) |child, i| {
                if (i > 0) try w.writeAll(" | ");
                try show(w, child);
            }
            try w.writeByte(')');
        },
    }
}

test "a layout file becomes its tabs, their splits and commands" {
    const cases = [_][2][]const u8{
        .{ "Dev\n  pane bash @ /tmp\n\nLogs\n  pane less /var/log", "Dev: /tmp [bash]\nLogs: / [less] [/var/log]\n" },
        // Comments and blank lines, whatever their indent.
        .{ "# one\n # odd\n \nDev\n  # nested\n  pane bash @ /", "Dev: / [bash]\n" },
        .{
            "Big\n  hsplit\n    pane bash @ /tmp\n    vsplit\n      pane fish @ /home\n      pane htop @ /",
            "Big: horizontal 0.5 (/tmp [bash] | vertical 0.5 (/home [fish] | / [htop]))\n",
        },
        .{ "R\n  hsplit @ 0.7\n    pane a\n    pane b", "R: horizontal 0.7 (/ [a] | / [b])\n" },
        .{ "R\n  hsplit @ nan\n    pane a\n    pane b", "R: horizontal 0.5 (/ [a] | / [b])\n" },
        // Quotes: spaces, a ` @ ` that is no directory, fragments of one argument, an empty one.
        .{ "Q\n  pane bash -c \"echo hello world\" @ /", "Q: / [bash] [-c] [echo hello world]\n" },
        .{ "Q\n  pane sh -c 'echo a @ b; sleep 1' @ /tmp", "Q: /tmp [sh] [-c] [echo a @ b; sleep 1]\n" },
        .{ "Q\n  pane cmd --name=\"a @ b\"'!' \"\" @ /tmp", "Q: /tmp [cmd] [--name=a @ b!] []\n" },
    };
    for (cases) |case| {
        var parsed = try parse(std.testing.allocator, case[0]);
        defer parsed.deinit();
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (parsed.value.tabs) |tab| {
            try w.print("{s}: ", .{tab.title});
            try show(&w, tab.tree);
            try w.writeByte('\n');
        }
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "a layout file with extra roots, split children, nested leaves or an open quote is refused" {
    const cases = [_]struct { src: []const u8, err: ParseError }{
        .{ .src = "Tab\n  pane a\n  pane b", .err = error.BadIndent },
        .{ .src = "Tab\n  pane a\n    pane b", .err = error.BadIndent },
        .{ .src = "Tab\n  hsplit\n    pane a\n    pane b\n    pane c", .err = error.SplitNeedsTwoChildren },
        .{ .src = "Tab\n  hsplit\n      pane lost\n    pane a\n    pane b", .err = error.BadIndent },
        .{ .src = "Tab\n  panel sh", .err = error.UnknownNode },
        .{ .src = "Tab\n  hsplitter\n    pane a\n    pane b", .err = error.UnknownNode },
        .{ .src = "Tab\n  pane sh -c 'echo a @ b", .err = error.UnclosedQuote },
    };
    for (cases) |case| try std.testing.expectError(case.err, parse(std.testing.allocator, case.src));
}
