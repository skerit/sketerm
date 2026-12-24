//! The bookmarks and the history of a Firefox on this computer, for an
//! import. GTK-free, and it writes nothing in the profile.
//!
//! A running Firefox keeps its database locked, so it is copied first, with
//! the log beside it that has the newest changes. SQLite comes from the
//! system at run time: no binary links it.

const std = @import("std");
const c = @import("../c.zig").c;
const readfile = @import("../util/readfile.zig");
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");

/// Below the home folder: Firefox itself, its new place, Flatpak and Snap.
const ROOTS = [_][]const u8{
    ".mozilla/firefox",
    ".config/mozilla/firefox",
    ".var/app/org.mozilla.firefox/.mozilla/firefox",
    "snap/firefox/common/.mozilla/firefox",
};

/// The pages gone to most: enough for years, and a fraction of our own limit.
const PAGES_MAX = 20_000;

pub const Profile = struct {
    name: []const u8,
    dir: []const u8,
    /// When it was used last, in seconds.
    used: i64 = 0,
};

pub const Page = struct { url: []const u8, title: []const u8 = "", visits: u32 = 1, last_ms: i64 = 0 };
pub const Bookmark = struct { url: []const u8, title: []const u8 = "", folder: []const u8 = "" };
pub const Found = struct { pages: []const Page = &.{}, bookmarks: []const Bookmark = &.{} };

/// The profiles with a history, the one used last first.
pub fn profiles(arena: std.mem.Allocator, home: []const u8) []const Profile {
    var out: std.ArrayList(Profile) = .empty;
    for (ROOTS) |root| {
        const base = std.fs.path.join(arena, &.{ home, root }) catch return out.items;
        const path = std.fs.path.join(arena, &.{ base, "profiles.ini" }) catch return out.items;
        const text = readfile.capped(arena, path, 256 * 1024) orelse continue;
        parseIni(arena, base, text, &out) catch return out.items;
    }
    var n: usize = 0;
    for (out.items) |p| {
        var st: c.struct_stat = undefined;
        const db = std.fmt.allocPrintSentinel(arena, "{s}/places.sqlite", .{p.dir}, 0) catch break;
        if (c.stat(db.ptr, &st) != 0) continue;
        out.items[n] = p;
        out.items[n].used = platform.mtimeSecs(&st);
        n += 1;
    }
    std.mem.sort(Profile, out.items[0..n], {}, struct {
        fn newer(_: void, a: Profile, b: Profile) bool {
            return a.used > b.used;
        }
    }.newer);
    return out.items[0..n];
}

fn parseIni(arena: std.mem.Allocator, base: []const u8, text: []const u8, out: *std.ArrayList(Profile)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var name: []const u8 = "";
    var path: []const u8 = "";
    var relative = true;
    var in_profile = false;
    while (true) {
        const line = std.mem.trim(u8, lines.next() orelse "[", " \t\r");
        if (line.len != 0 and line[0] == '[') {
            if (in_profile and path.len != 0) try out.append(arena, .{
                .name = if (name.len != 0) name else path,
                .dir = if (relative) try std.fs.path.join(arena, &.{ base, path }) else path,
            });
            if (line.len == 1) return;
            in_profile = std.mem.startsWith(u8, line, "[Profile");
            name = "";
            path = "";
            relative = true;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const value = line[eq + 1 ..];
        if (std.mem.eql(u8, line[0..eq], "Name")) name = value;
        if (std.mem.eql(u8, line[0..eq], "Path")) path = value;
        if (std.mem.eql(u8, line[0..eq], "IsRelative")) relative = !std.mem.eql(u8, value, "0");
    }
}

const PAGES_SQL =
    \\SELECT url, ifnull(title, ''), visit_count, ifnull(last_visit_date, 0) / 1000 FROM moz_places
    \\WHERE visit_count > 0 AND hidden = 0 AND (url LIKE 'http://%' OR url LIKE 'https://%')
    \\ORDER BY frecency DESC, last_visit_date DESC LIMIT ?1
;

/// A tag is a folder too, with a root of its own that is left out.
const BOOKMARKS_SQL =
    \\WITH RECURSIVE folder(id, path) AS (
    \\  SELECT id, '' FROM moz_bookmarks WHERE guid IN ('toolbar_____', 'menu________', 'unfiled_____', 'mobile______')
    \\  UNION ALL
    \\  SELECT b.id, CASE path WHEN '' THEN '' ELSE path || ' / ' END || ifnull(b.title, '')
    \\  FROM moz_bookmarks b JOIN folder ON b.parent = folder.id WHERE b.type = 2)
    \\SELECT p.url, ifnull(b.title, ifnull(p.title, '')), folder.path
    \\FROM moz_bookmarks b JOIN folder ON b.parent = folder.id JOIN moz_places p ON p.id = b.fk
    \\WHERE b.type = 1 AND (p.url LIKE 'http://%' OR p.url LIKE 'https://%' OR p.url LIKE 'file:%')
    \\ORDER BY folder.path, b.position
;

/// Read a profile. Slow for a large one: not for the GUI's own thread.
pub fn read(arena: std.mem.Allocator, dir: []const u8) !Found {
    const tmp = pathz.TempDir.make("firefox") orelse return error.NoTempDir;
    defer tmp.remove();
    const names = [_][]const u8{ "places.sqlite", "places.sqlite-wal" };
    for (names, 0..) |name, i| {
        const from = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0);
        const to = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ tmp.path(), name }, 0);
        // A Firefox that is not running may have left no log.
        copyFile(from, to) catch |err| if (i == 0) return err;
    }
    const sql = try Sqlite.load();
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ tmp.path(), names[0] }, 0);
    const db = try sql.open(path);
    defer _ = sql.close(db);

    var pages: std.ArrayList(Page) = .empty;
    {
        const rows = try sql.prepare(db, PAGES_SQL);
        defer _ = sql.finalize(rows);
        _ = sql.bind_int64(rows, 1, PAGES_MAX);
        while (try sql.next(rows)) try pages.append(arena, .{
            .url = try sql.text(arena, rows, 0),
            .title = try sql.text(arena, rows, 1),
            .visits = std.math.lossyCast(u32, sql.column_int64(rows, 2)),
            .last_ms = sql.column_int64(rows, 3),
        });
    }
    var bookmarks: std.ArrayList(Bookmark) = .empty;
    const rows = try sql.prepare(db, BOOKMARKS_SQL);
    defer _ = sql.finalize(rows);
    while (try sql.next(rows)) try bookmarks.append(arena, .{
        .url = try sql.text(arena, rows, 0),
        .title = try sql.text(arena, rows, 1),
        .folder = try sql.text(arena, rows, 2),
    });
    return .{ .pages = pages.items, .bookmarks = bookmarks.items };
}

fn copyFile(from: [:0]const u8, to: [:0]const u8) !void {
    const in = c.open(from.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (in < 0) return error.NoHistory;
    defer _ = c.close(in);
    const out = c.open(to.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (out < 0) return error.CopyFailed;
    defer _ = c.close(out);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(in, &buf, buf.len);
        if (n == 0) return;
        if (n < 0) return error.CopyFailed;
        var done: usize = 0;
        while (done < n) {
            const w = c.write(out, buf[done..].ptr, @as(usize, @intCast(n)) - done);
            if (w <= 0) return error.CopyFailed;
            done += @intCast(w);
        }
    }
}

extern fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;

/// The few calls of SQLite this needs.
const Sqlite = struct {
    open_v2: *const fn ([*:0]const u8, *?*Db, c_int, ?[*:0]const u8) callconv(.c) c_int,
    close: *const fn (*Db) callconv(.c) c_int,
    prepare_v2: *const fn (*Db, [*]const u8, c_int, *?*Rows, ?*?[*]const u8) callconv(.c) c_int,
    step: *const fn (*Rows) callconv(.c) c_int,
    finalize: *const fn (*Rows) callconv(.c) c_int,
    bind_int64: *const fn (*Rows, c_int, i64) callconv(.c) c_int,
    column_text: *const fn (*Rows, c_int) callconv(.c) ?[*:0]const u8,
    column_int64: *const fn (*Rows, c_int) callconv(.c) i64,
    exec: *const fn (*Db, [*:0]const u8, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,

    const Db = opaque {};
    const Rows = opaque {};
    const OPEN_READWRITE = 2;
    const OPEN_CREATE = 4;
    const ROW = 100;
    const DONE = 101;

    fn load() !Sqlite {
        const lib = platform.dlopenAny(&.{ "libsqlite3.so.0", "libsqlite3.so", "libsqlite3.dylib" }) orelse return error.NoSqlite;
        var self: Sqlite = undefined;
        inline for (.{ "open_v2", "close", "prepare_v2", "step", "finalize", "bind_int64", "column_text", "column_int64", "exec" }) |name| {
            @field(self, name) = @ptrCast(@alignCast(dlsym(lib, "sqlite3_" ++ name) orelse return error.NoSqlite));
        }
        return self;
    }

    /// Writable, because the log is worked into the copy as it opens.
    fn open(self: Sqlite, path: [:0]const u8) !*Db {
        var db: ?*Db = null;
        const code = self.open_v2(path.ptr, &db, OPEN_READWRITE | OPEN_CREATE, null);
        const opened = db orelse return error.BadDatabase;
        if (code == 0) return opened;
        _ = self.close(opened);
        return error.BadDatabase;
    }

    fn prepare(self: Sqlite, db: *Db, text_: [:0]const u8) !*Rows {
        var rows: ?*Rows = null;
        if (self.prepare_v2(db, text_.ptr, @intCast(text_.len), &rows, null) != 0) return error.BadDatabase;
        return rows orelse error.BadDatabase;
    }

    fn next(self: Sqlite, rows: *Rows) !bool {
        return switch (self.step(rows)) {
            ROW => true,
            DONE => false,
            else => error.BadDatabase,
        };
    }

    fn text(self: Sqlite, arena: std.mem.Allocator, rows: *Rows, column: c_int) ![]const u8 {
        const raw = self.column_text(rows, column) orelse return "";
        const bytes = std.mem.span(raw);
        return if (std.unicode.utf8ValidateSlice(bytes)) arena.dupe(u8, bytes) else "";
    }
};

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

const TEST_SQL =
    \\PRAGMA journal_mode = WAL;
    \\CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, hidden INTEGER, frecency INTEGER, last_visit_date INTEGER);
    \\CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER, parent INTEGER, position INTEGER, title TEXT, guid TEXT);
    \\INSERT INTO moz_places VALUES (1, 'https://otter.example/', 'Otters', 12, 0, 900, 1700000000123456), (2, 'https://seldom.example/a', NULL, 1, 0, 5, NULL),
    \\  (3, 'https://frame.example/', 'in a frame', 3, 1, 9, 5), (4, 'place:sort=8', NULL, 1, 0, 1, 1), (5, 'https://kept.example/', 'Kept', 0, 0, 0, NULL);
    \\INSERT INTO moz_bookmarks VALUES (1, 2, NULL, 0, 0, '', 'root________'), (2, 2, NULL, 1, 0, 'toolbar', 'toolbar_____'), (3, 2, NULL, 1, 1, 'tags', 'tags________'),
    \\  (4, 2, NULL, 2, 0, 'Work', 'aaaaaaaaaaaa'), (5, 2, NULL, 4, 0, 'Clients', 'bbbbbbbbbbbb'), (6, 1, 5, 5, 0, 'My name for it', 'cccccccccccc'),
    \\  (7, 1, 1, 2, 1, NULL, 'dddddddddddd'), (8, 2, NULL, 3, 0, 'a tag', 'eeeeeeeeeeee'), (9, 1, 1, 8, 0, NULL, 'ffffffffffff'), (10, 1, 4, 2, 2, 'Most Visited', 'gggggggggggg');
;

test "firefox: a profile's bookmarks and pages, while its database is open elsewhere" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = pathz.TempDir.make("ffhome") orelse return error.NoTempDir;
    defer home.remove();
    const dir = try std.fmt.allocPrint(arena, "{s}/.mozilla/firefox/ab.dev", .{home.path()});
    try pathz.makeDirs(dir, 0o700);
    const list = "[Install1]\nDefault=ab.dev\n\n[Profile1]\nName=gone\nIsRelative=1\nPath=cd.gone\n\n[Profile0]\r\nName=dev-edition-default\r\nIsRelative=1\r\nPath=ab.dev\r\n";
    try @import("../util/atomicwrite.zig").writeFileExact(try std.fmt.allocPrint(arena, "{s}/.mozilla/firefox/profiles.ini", .{home.path()}), list, 0o600);
    try t.expectEqual(@as(usize, 0), profiles(arena, home.path()).len);

    const sql = Sqlite.load() catch return error.SkipZigTest;
    const db = try sql.open(try std.fmt.allocPrintSentinel(arena, "{s}/places.sqlite", .{dir}, 0));
    defer _ = sql.close(db);
    try t.expectEqual(@as(c_int, 0), sql.exec(db, TEST_SQL, null, null, null));

    const all = profiles(arena, home.path());
    try t.expectEqual(@as(usize, 1), all.len);
    try t.expectEqualStrings("dev-edition-default", all[0].name);
    const found = try read(arena, all[0].dir);
    try t.expectEqual(@as(usize, 2), found.pages.len);
    try t.expectEqualDeep(Page{ .url = "https://otter.example/", .title = "Otters", .visits = 12, .last_ms = 1700000000123 }, found.pages[0]);
    try t.expectEqualStrings("https://seldom.example/a", found.pages[1].url);
    try t.expectEqual(@as(usize, 2), found.bookmarks.len);
    try t.expectEqualDeep(Bookmark{ .url = "https://otter.example/", .title = "Otters" }, found.bookmarks[0]);
    try t.expectEqualDeep(Bookmark{ .url = "https://kept.example/", .title = "My name for it", .folder = "Work / Clients" }, found.bookmarks[1]);
}
