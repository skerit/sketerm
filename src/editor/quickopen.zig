//! The quick file picker's list (Ctrl+P): the open documents, last used
//! first, then the files of the project or folder, and which of them
//! match what was typed.
//!
//! Ranked here and not through `suggest.merge`, which is made for tens
//! of rows; the matching itself is `util/suggest.zig`'s. Rows keep their
//! place for the life of a list, so files can be added while it shows.
//!
//! GTK-free; `ui/editorquick.zig` is the dialog.

const std = @import("std");
const suggest = @import("../util/suggest.zig");
const paths = @import("../filebrowser/paths.zig");

/// Files one list holds; a tree with more says so and shows these.
pub const MAX_FILES: usize = 100_000;

/// Folders a listing of a tree without git leaves out: what tools put
/// there, never what somebody wrote. Folders whose name starts with a
/// dot are left out as well.
pub const SKIP_DIRS = [_][]const u8{
    "node_modules", "bower_components", "__pycache__", "zig-cache", "zig-out", "venv", "CMakeFiles",
};

pub fn skipsDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    for (SKIP_DIRS) |d| {
        if (std.mem.eql(u8, d, name)) return true;
    }
    return false;
}

/// An open document, as the picker's caller knows it.
pub const Open = struct {
    /// `ETab.id`.
    id: u64,
    /// Host-qualified; empty for a document without a file.
    spec: []const u8 = "",
    /// What a document without a file is listed as.
    name: []const u8 = "",
    /// Later is higher.
    last_used: u64 = 0,
    current: bool = false,
    modified: bool = false,
};

const Str = struct {
    at: u32 = 0,
    len: u32 = 0,
};

pub const Row = struct {
    /// The path as it is matched and shown: below the root when the file
    /// is there, else the whole one (with its computer when that is not
    /// this one), the name alone without a file.
    path: Str,
    /// Where the name starts in `path`.
    name_at: u32 = 0,
    /// Letters the path has (`maskOf`), to pass over most rows unread.
    mask: u64 = 0,
    /// 0 for a file that is not open.
    open_id: u64 = 0,
    below_root: bool = true,
    has_file: bool = true,
    current: bool = false,
    modified: bool = false,
};

pub const Hit = struct {
    row: u32,
    score: i32,
};

/// What was typed: the words to match, and the place after a colon.
pub const Query = struct {
    text: []const u8,
    /// 1-based; null when none was typed.
    line: ?usize = null,
    col: usize = 1,

    /// `name:120` and `name:120:7`. A colon followed by anything else is
    /// part of the name.
    pub fn parse(raw: []const u8) Query {
        const text = std.mem.trim(u8, raw, " \t");
        const last = splitNumber(text) orelse {
            // "name:" is on its way to a number.
            if (text.len > 0 and text[text.len - 1] == ':') return .{ .text = text[0 .. text.len - 1] };
            return .{ .text = text };
        };
        if (splitNumber(last.head)) |first| return .{ .text = first.head, .line = first.n, .col = @max(1, last.n) };
        return .{ .text = last.head, .line = last.n };
    }

    fn splitNumber(text: []const u8) ?struct { head: []const u8, n: usize } {
        const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
        const n = std.fmt.parseInt(usize, text[colon + 1 ..], 10) catch return null;
        return .{ .head = text[0..colon], .n = n };
    }
};

pub const List = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(Row) = .empty,
    /// How many rows at the start are open documents.
    opens: usize = 0,
    /// Host-qualified folder the files are in; empty when there is none.
    root: []const u8 = "",
    /// Files the listing had and this list did not take.
    truncated: bool = false,

    /// Rows that match, best first.
    hits: std.ArrayList(Hit) = .empty,

    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *List) void {
        self.text.deinit(self.gpa);
        self.rows.deinit(self.gpa);
        self.hits.deinit(self.gpa);
        self.gpa.free(self.root);
        self.* = undefined;
    }

    /// Start over with the documents that are open now. The one in front
    /// comes first and the one before it second, as in Kate.
    pub fn reset(self: *List, root: []const u8, opens: []const Open) error{OutOfMemory}!void {
        const root_copy = try self.gpa.dupe(u8, trimRoot(root));
        self.gpa.free(self.root);
        self.root = root_copy;
        self.text.clearRetainingCapacity();
        self.rows.clearRetainingCapacity();
        self.hits.clearRetainingCapacity();
        self.truncated = false;
        self.opens = 0;

        const order = try self.gpa.dupe(Open, opens);
        defer self.gpa.free(order);
        std.sort.insertion(Open, order, {}, laterUsed);
        for (order) |doc| {
            const below = if (doc.spec.len > 0) belowRoot(self.root, doc.spec) else null;
            const loc = paths.parseSpec(doc.spec);
            const shown = below orelse if (doc.spec.len == 0) doc.name else if (loc.host == null) loc.path else doc.spec;
            // A document without a file is all name, slashes included.
            try self.append(shown, if (doc.spec.len > 0) nameStart(shown) else 0, .{
                .open_id = doc.id,
                .below_root = below != null,
                .has_file = doc.spec.len > 0,
                .current = doc.current,
                .modified = doc.modified,
            });
        }
        self.opens = self.rows.items.len;
    }

    const Facts = struct {
        open_id: u64 = 0,
        below_root: bool = true,
        has_file: bool = true,
        current: bool = false,
        modified: bool = false,
    };

    fn append(self: *List, path: []const u8, name_at: usize, facts: Facts) error{OutOfMemory}!void {
        const at = self.text.items.len;
        try self.text.appendSlice(self.gpa, path);
        errdefer self.text.shrinkRetainingCapacity(at);
        try self.rows.append(self.gpa, .{
            .path = .{ .at = @intCast(at), .len = @intCast(path.len) },
            .name_at = @intCast(name_at),
            .mask = maskOf(path),
            .open_id = facts.open_id,
            .below_root = facts.below_root,
            .has_file = facts.has_file,
            .current = facts.current,
            .modified = facts.modified,
        });
    }

    /// Add files by their path below the root, one per line. One that is
    /// open is in the list already.
    pub fn addFiles(self: *List, lines: []const u8) error{OutOfMemory}!void {
        var it = std.mem.tokenizeScalar(u8, lines, '\n');
        next: while (it.next()) |path| {
            if (self.rows.items.len - self.opens >= MAX_FILES) {
                self.truncated = true;
                return;
            }
            const mask = maskOf(path);
            for (self.rows.items[0..self.opens]) |*r| {
                if (r.mask == mask and r.below_root and r.has_file and std.mem.eql(u8, self.pathOf(r), path)) continue :next;
            }
            try self.append(path, nameStart(path), .{});
        }
    }

    pub fn fileCount(self: *const List) usize {
        return self.rows.items.len - self.opens;
    }

    pub fn pathOf(self: *const List, r: *const Row) []const u8 {
        return self.text.items[r.path.at..][0..r.path.len];
    }

    pub fn nameOf(self: *const List, r: *const Row) []const u8 {
        return self.pathOf(r)[r.name_at..];
    }

    /// The folder as it is shown, without the slash at its end: the whole
    /// path, so that equal names can be told apart.
    pub fn folderOf(self: *const List, r: *const Row, buf: []u8) []const u8 {
        if (!r.has_file) return "";
        const head = self.pathOf(r)[0..r.name_at];
        const dir = if (head.len > 1) head[0 .. head.len - 1] else head;
        if (!r.below_root) return dir;
        const root = paths.parseSpec(self.root).path;
        if (dir.len == 0) return root;
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ if (root.len == 1) "" else root, dir }) catch dir;
    }

    /// Host-qualified spec of a file that is not open.
    pub fn specOf(self: *const List, r: *const Row, buf: []u8) ?[]const u8 {
        const sep = if (std.mem.endsWith(u8, self.root, "/")) "" else "/";
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ self.root, sep, self.pathOf(r) }) catch null;
    }

    /// Fill `hits` for `q`. With nothing typed every row is one, in the
    /// list's own order.
    pub fn rank(self: *List, q: []const u8) error{OutOfMemory}!void {
        self.hits.clearRetainingCapacity();
        try self.hits.ensureTotalCapacity(self.gpa, self.rows.items.len);
        const mask = maskOf(q);
        for (self.rows.items, 0..) |*r, i| {
            if (r.mask & mask != mask) continue;
            const score = self.scoreRow(r, q);
            if (score <= 0) continue;
            self.hits.appendAssumeCapacity(.{ .row = @intCast(i), .score = score });
        }
        if (q.len > 0) std.sort.pdq(Hit, self.hits.items, {}, better);
    }

    fn better(_: void, a: Hit, b: Hit) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.row < b.row;
    }

    /// Every word typed has to match, in the name or else in the path.
    /// An open document wins from a file that matches equally well, never
    /// from one that matches better.
    fn scoreRow(self: *const List, r: *const Row, q: []const u8) i32 {
        const path = self.pathOf(r);
        var sum: i32 = 0;
        var words: i32 = 0;
        var it = std.mem.tokenizeAny(u8, q, " \t");
        while (it.next()) |word| {
            const s = @max(nameScore(word, path[r.name_at..]), pathScore(word, path));
            if (s == 0) return 0;
            sum += s;
            words += 1;
        }
        if (words == 0) return 1;
        return @divTrunc(sum, words) + @as(i32, if (r.open_id != 0) OPEN_BONUS else 0);
    }

    /// Which hit Enter acts on before an arrow key was used: the best
    /// one, or with nothing typed the document before this one.
    pub fn firstChoice(self: *const List, typed: bool) usize {
        if (typed or self.hits.items.len < 2) return 0;
        const top = &self.rows.items[self.hits.items[0].row];
        return if (top.current) 1 else 0;
    }
};

/// The steps between kinds of match are wider than anything added
/// within one, so a better kind always wins.
const STEP: i32 = 1000;
const OPEN_BONUS: i32 = STEP / 2;

fn nameScore(word: []const u8, name: []const u8) i32 {
    if (std.ascii.eqlIgnoreCase(word, name)) return 9 * STEP;
    const at = suggest.matchScore(word, name);
    if (at > 0) {
        const kind: i32 = if (at >= 1.0) 8 else if (at >= 0.8) 7 else 6;
        return kind * STEP - rest(word, name);
    }
    const f = suggest.subsequenceScore(word, name);
    return if (f > 0) 4 * STEP + @as(i32, @intFromFloat(f * 400)) else 0;
}

/// What is left of a name counts a little: "map" is map.zig before
/// mapper.zig.
fn rest(word: []const u8, text: []const u8) i32 {
    return @intCast(@min(text.len - word.len, 200));
}

fn pathScore(word: []const u8, path: []const u8) i32 {
    const at = suggest.matchScore(word, path);
    if (at > 0) return 3 * STEP + @as(i32, @intFromFloat(at * 400)) - rest(word, path);
    const f = suggest.subsequenceScore(word, path);
    return if (f > 0) STEP + @as(i32, @intFromFloat(f * 400)) else 0;
}

fn laterUsed(_: void, a: Open, b: Open) bool {
    if (a.current != b.current) return a.current;
    return a.last_used > b.last_used;
}

fn nameStart(path: []const u8) usize {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return 0;
    return if (slash + 1 < path.len) slash + 1 else 0;
}

fn trimRoot(root: []const u8) []const u8 {
    if (paths.parseSpec(root).path.len <= 1) return root;
    return std.mem.trimEnd(u8, root, "/");
}

/// `spec` as a path below `root`, or null when it is not there.
pub fn belowRoot(root: []const u8, spec: []const u8) ?[]const u8 {
    if (root.len == 0) return null;
    const r = paths.parseSpec(root);
    const s = paths.parseSpec(spec);
    if (!std.mem.eql(u8, r.host orelse "", s.host orelse "")) return null;
    if (!std.mem.startsWith(u8, s.path, r.path)) return null;
    const tail = s.path[r.path.len..];
    if (r.path.len == 1) return tail;
    if (tail.len < 2 or tail[0] != '/') return null;
    return tail[1..];
}

/// One bit per letter and digit, one for everything else that is not a
/// space: a row lacking a bit of the query cannot match.
fn maskOf(text: []const u8) u64 {
    var m: u64 = 0;
    for (text) |ch| {
        const lower = std.ascii.toLower(ch);
        m |= switch (lower) {
            'a'...'z' => @as(u64, 1) << @intCast(lower - 'a'),
            '0'...'9' => @as(u64, 1) << @intCast(26 + lower - '0'),
            '-' => 1 << 36,
            '_' => 1 << 37,
            '.' => 1 << 38,
            '/' => 1 << 39,
            ' ', '\t' => 0,
            else => 1 << 40,
        };
    }
    return m;
}

/// What a document without a file is called in a list: its first line
/// with text on it, without a heading's marks. Borrows from `text`.
pub fn firstWords(text: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        const words = std.mem.trim(u8, line, " \t#*>-=");
        if (words.len == 0) continue;
        if (words.len <= 60) return words;
        var end: usize = 60;
        while (end > 0 and words[end] & 0xc0 == 0x80) end -= 1;
        return std.mem.trimEnd(u8, words[0..end], " ");
    }
    return "";
}

// ---- tests -----------------------------------------------------------

const t = std.testing;

fn expectOrder(list: *List, q: []const u8, names: []const []const u8) !void {
    try list.rank(q);
    errdefer {
        for (list.hits.items) |h| std.debug.print("  {d} {s}\n", .{ h.score, list.pathOf(&list.rows.items[h.row]) });
    }
    try t.expect(list.hits.items.len >= names.len);
    for (names, list.hits.items[0..names.len]) |want, hit|
        try t.expectEqualStrings(want, list.nameOf(&list.rows.items[hit.row]));
}

fn sample(gpa: std.mem.Allocator) !List {
    var list = List.init(gpa);
    errdefer list.deinit();
    try list.reset("/w/proj/", &.{
        .{ .id = 1, .spec = "/w/proj/src/main.zig", .last_used = 5 },
        .{ .id = 2, .spec = "/w/proj/docs/plan.md", .last_used = 9, .current = true },
        .{ .id = 3, .name = "Shopping / errands", .last_used = 7, .modified = true },
        .{ .id = 4, .spec = "/etc/hosts", .last_used = 1 },
        .{ .id = 5, .spec = "box:/w/proj/src/main.zig", .last_used = 2 },
    });
    try list.addFiles("docs/plan.md\nsrc/main.zig\nsrc/mapper.zig\nsrc/map.zig\n");
    try list.addFiles("src/ui/minimap.zig\nREADME.md");
    return list;
}

test "quickopen: nothing typed lists open documents by last use, then files" {
    var list = try sample(t.allocator);
    defer list.deinit();
    try expectOrder(&list, "", &.{ "plan.md", "Shopping / errands", "main.zig", "main.zig", "hosts", "mapper.zig", "map.zig", "minimap.zig", "README.md" });
    try t.expectEqual(@as(usize, 9), list.hits.items.len);
    // Enter goes to the document before this one, and once something is
    // typed to the best match.
    try t.expectEqual(@as(usize, 1), list.firstChoice(false));
    try t.expectEqual(@as(usize, 0), list.firstChoice(true));
}

test "quickopen: a better kind of match beats an open document" {
    var list = try sample(t.allocator);
    defer list.deinit();
    try expectOrder(&list, "map", &.{ "map.zig", "mapper.zig", "minimap.zig" });
    // Equal kind: the open one first.
    try expectOrder(&list, "ma", &.{ "main.zig", "main.zig", "map.zig" });
    // Letters in order, and the word "ui" only in the folder.
    try expectOrder(&list, "mnmp", &.{"minimap.zig"});
    try expectOrder(&list, "ui map", &.{"minimap.zig"});
    try expectOrder(&list, "src/map", &.{ "map.zig", "mapper.zig" });
    try expectOrder(&list, "errands", &.{"Shopping / errands"});
    try list.rank("qqq");
    try t.expectEqual(@as(usize, 0), list.hits.items.len);
}

test "quickopen: folders, specs and what is below the root" {
    var list = try sample(t.allocator);
    defer list.deinit();
    var buf: [256]u8 = undefined;
    try list.rank("minimap");
    const mini = &list.rows.items[list.hits.items[0].row];
    try t.expectEqualStrings("/w/proj/src/ui", list.folderOf(mini, &buf));
    try t.expectEqualStrings("/w/proj/src/ui/minimap.zig", list.specOf(mini, &buf).?);
    try list.rank("hosts");
    try t.expectEqualStrings("/etc", list.folderOf(&list.rows.items[list.hits.items[0].row], &buf));
    try list.rank("box");
    try t.expectEqualStrings("box:/w/proj/src", list.folderOf(&list.rows.items[list.hits.items[0].row], &buf));
    try list.rank("readme");
    try t.expectEqualStrings("/w/proj", list.folderOf(&list.rows.items[list.hits.items[0].row], &buf));
    try t.expectEqual(@as(?[]const u8, null), belowRoot("/w/proj", "/w/project/x"));
    try t.expectEqual(@as(?[]const u8, null), belowRoot("box:/w", "/w/x"));
    try t.expectEqualStrings("x", belowRoot("/", "/x").?);
}

test "quickopen: a number after the name is a line" {
    const a = Query.parse(" main.zig:120 ");
    try t.expectEqualStrings("main.zig", a.text);
    try t.expectEqual(@as(?usize, 120), a.line);
    const b = Query.parse("main:12:7");
    try t.expectEqualStrings("main", b.text);
    try t.expectEqual(@as(?usize, 12), b.line);
    try t.expectEqual(@as(usize, 7), b.col);
    const only = Query.parse(":40");
    try t.expectEqualStrings("", only.text);
    try t.expectEqual(@as(?usize, 40), only.line);
    try t.expectEqualStrings("main", Query.parse("main:").text);
    try t.expectEqual(@as(?usize, null), Query.parse("a:b").line);
    try t.expectEqualStrings("a:b", Query.parse("a:b").text);
}

test "quickopen: an unsaved note is named after its first words" {
    try t.expectEqualStrings("Call the garage", firstWords("\n\n  # Call the garage\nmore"));
    try t.expectEqualStrings("", firstWords(" \n---\n"));
    const long = firstWords("abcdefghijklmnopqrstuvwxyz abcdefghijklmnopqrstuvwxyz abcde\u{e9}\u{e9}\u{e9}\u{e9}");
    try t.expect(long.len <= 60 and std.unicode.utf8ValidateSlice(long));
}

test "quickopen: folders tools fill are left out" {
    try t.expect(skipsDir(".git") and skipsDir("node_modules") and skipsDir("zig-out"));
    try t.expect(!skipsDir("src") and !skipsDir("targets"));
}

test "quickopen: a list survives a failed allocation" {
    const testalloc = @import("../util/testalloc.zig");
    try std.testing.checkAllAllocationFailures(testalloc.no_resize, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var list = try sample(gpa);
            defer list.deinit();
            try list.rank("ma");
        }
    }.run, .{});
}
