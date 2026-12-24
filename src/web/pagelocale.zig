//! The languages and the time zone the pages of ONE browser process see (`web_open languages`, `timezone`).
//!
//! Chromium has one language and one zone per process tree, fixed before its first child starts, and only that way do
//! the header, the page, frames of other sites and every worker agree: a DevTools override reaches one target at a
//! time and races its first script. So the helper is started with them (`--languages`, `--timezone`).

const std = @import("std");
const c = @import("../c.zig").c;

/// Most languages one page may ask for.
pub const MAX_LANGUAGES = 8;
const MAX_TAG = "xxx-Xxxx-000".len;
/// The longest `Locale.languages()`.
pub const MAX_LIST = MAX_LANGUAGES * (MAX_TAG + 1);

/// Every zone name and alias of the IANA database (2026f) but `Factory`, one per line, out of `tzdata.zi`:
/// `awk '$1=="Z"{print $2} $1=="L"{print $3}' | LC_ALL=C sort -u`. A list of our own, because a server may have no
/// zone files and Chromium takes a name it does not know for UTC without a word.
const zones = @embedFile("timezones.txt");

pub const TagError = error{
    /// Not `language[-Script][-REGION]`.
    MalformedTag,
    /// An old code the engine calls by its new name (`newName`), so header and scripts would differ.
    RenamedTag,
    RepeatedTag,
    TooManyTags,
};

/// Codes people still write although they were replaced. Others (`nld`, `en-826`) fail when the helper compares what
/// the engine made of them (`cefhost.refuseOtherLanguage`).
const renamed = [_][2][]const u8{
    .{ "in", "id" }, .{ "iw", "he" }, .{ "ji", "yi" }, .{ "jw", "jv" }, .{ "mo", "ro" }, .{ "tl", "fil" }, .{ "UK", "GB" },
};

/// The new name of the renamed code in `tag`, null when it has none.
pub fn newName(tag: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, tag, '-');
    const language = parts.next().?;
    for (renamed) |r| {
        if (std.ascii.isLower(r[0][0])) {
            if (std.ascii.eqlIgnoreCase(language, r[0])) return r[1];
            continue;
        }
        var rest = parts;
        while (rest.next()) |p| if (std.ascii.eqlIgnoreCase(p, r[0])) return r[1];
    }
    return null;
}

/// A value: `languages_buf` is its own, `timezone` lies in the program.
pub const Locale = struct {
    languages_buf: [MAX_LIST]u8 = @splat(0),
    languages_len: u8 = 0,
    /// Empty: the machine's own.
    timezone: []const u8 = "",

    pub fn present(self: *const Locale) bool {
        return self.languages_len != 0 or self.timezone.len != 0;
    }

    pub fn eql(self: *const Locale, other: *const Locale) bool {
        return std.mem.eql(u8, self.languages(), other.languages()) and std.mem.eql(u8, self.timezone, other.timezone);
    }

    /// `nl-BE,nl,en`, the form Chromium's preference has; empty: Chromium's own.
    pub fn languages(self: *const Locale) []const u8 {
        return self.languages_buf[0..self.languages_len];
    }

    /// The most wanted language, which is the one `Intl` answers in.
    pub fn first(self: *const Locale) []const u8 {
        return std.mem.sliceTo(self.languages(), ',');
    }

    /// Pages that are to see a LIST need a profile with files (`cefhost.PageLanguage.needsFiles`).
    pub fn several(self: *const Locale) bool {
        return std.mem.indexOfScalar(u8, self.languages(), ',') != null;
    }

    pub fn addLanguage(self: *Locale, tag: []const u8) TagError!void {
        var buf: [MAX_TAG]u8 = undefined;
        const name = canonical(tag, &buf) orelse return error.MalformedTag;
        if (newName(name) != null) return error.RenamedTag;
        var count: usize = 0;
        var it = std.mem.tokenizeScalar(u8, self.languages(), ',');
        while (it.next()) |have| : (count += 1) if (std.mem.eql(u8, have, name)) return error.RepeatedTag;
        if (count == MAX_LANGUAGES) return error.TooManyTags;
        if (self.languages_len != 0) {
            self.languages_buf[self.languages_len] = ',';
            self.languages_len += 1;
        }
        @memcpy(self.languages_buf[self.languages_len..][0..name.len], name);
        self.languages_len += @intCast(name.len);
    }

    /// Adds every tag of a `languages()` text.
    pub fn addList(self: *Locale, text: []const u8) TagError!void {
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |tag| try self.addLanguage(tag);
    }

    /// The languages as separate strings, in `arena`.
    pub fn languageList(self: *const Locale, arena: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, self.languages(), ',');
        while (it.next()) |tag| try out.append(arena, try arena.dupe(u8, tag));
        return out.items;
    }
};

/// `tag` as BCP 47 writes it (`nl-be` is `nl-BE`). Variants, extensions and private tags are refused: Chromium has no
/// such language, and `Intl` would answer another one.
fn canonical(tag: []const u8, buf: *[MAX_TAG]u8) ?[]const u8 {
    if (tag.len == 0 or tag.len > buf.len) return null;
    const Part = enum { language, script, region, end };
    var next: Part = .language;
    var at: usize = 0;
    var it = std.mem.splitScalar(u8, tag, '-');
    while (it.next()) |part| {
        const letters = for (part) |ch| {
            if (!std.ascii.isAlphabetic(ch)) break false;
        } else true;
        const digits = for (part) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else true;
        const kind: Part = if (next == .language)
            (if (letters and (part.len == 2 or part.len == 3)) .language else return null)
        else if (next == .script and letters and part.len == 4)
            .script
        else if (next != .end and ((letters and part.len == 2) or (digits and part.len == 3)))
            .region
        else
            return null;
        if (at != 0) {
            buf[at] = '-';
            at += 1;
        }
        for (part, 0..) |ch, i| {
            buf[at] = if (kind == .region or (kind == .script and i == 0)) std.ascii.toUpper(ch) else std.ascii.toLower(ch);
            at += 1;
        }
        next = switch (kind) {
            .language => .script,
            .script => .region,
            .region, .end => .end,
        };
    }
    return buf[0..at];
}

/// The IANA time zone called `name` in any letter case, spelled as the database has it.
pub fn zone(name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    var it = std.mem.tokenizeScalar(u8, zones, '\n');
    while (it.next()) |known| if (std.ascii.eqlIgnoreCase(known, name)) return known;
    return null;
}

/// Files of the engine's own words (the text of a file button, of a form's complaint) that fit `tag`, best first; it
/// has some fifty languages, English at worst.
fn wordFiles(tag: []const u8) [4][]const u8 {
    var parts = std.mem.splitScalar(u8, tag, '-');
    const language = parts.next().?;
    const eql = std.mem.eql;
    const has = struct {
        fn any(text: []const u8, names: []const []const u8) bool {
            var it = std.mem.splitScalar(u8, text, '-');
            while (it.next()) |p| for (names) |n| if (eql(u8, p, n)) return true;
            return false;
        }
    }.any;
    const near: []const u8 = if (eql(u8, language, "en"))
        (if (has(tag, &.{ "AU", "IE", "IN", "NZ", "ZA" })) "en-GB" else "en-US")
    else if (eql(u8, language, "es"))
        (if (eql(u8, tag, "es") or has(tag, &.{"ES"})) "es" else "es-419")
    else if (eql(u8, language, "pt"))
        (if (eql(u8, tag, "pt")) "pt-BR" else "pt-PT")
    else if (eql(u8, language, "zh"))
        (if (has(tag, &.{ "Hant", "TW", "HK", "MO" })) "zh-TW" else "zh-CN")
    else if (has(language, &.{ "no", "nn" }))
        "nb"
    else
        language;
    return .{ tag, near, language, "en-US" };
}

/// The endings of one language's word files; Chromium 158 has a file per grammatical gender, 151 has the first only.
const word_endings = [_][]const u8{ ".pak", "_FEMININE.pak", "_MASCULINE.pak", "_NEUTER.pak" };

/// Fill the new folder `dir` with links to the engine's word files in `from`, under the name of `tag`.
///
/// Chromium speaks the language of the environment only as far as it has a word file for it, and passes that one to
/// `Intl` in every process: with its own folder `nl-BE` becomes `nl`, and a date reads 1-1-1970 instead of 1/1/1970.
/// English is there too, because an engine that looks for another name and finds none dies instead of starting in
/// English, where the helper would have seen it.
pub fn linkWords(from: []const u8, dir: []const u8, tag: []const u8) LinkError!void {
    try linkLanguage(from, dir, tag);
    if (!std.mem.eql(u8, tag, "en-US")) try linkLanguage(from, dir, "en-US");
}

pub const LinkError = error{ PathTooLong, NoWords, LinkFailed };

fn linkLanguage(from: []const u8, dir: []const u8, tag: []const u8) LinkError!void {
    var source: [4096]u8 = undefined;
    var target: [4096]u8 = undefined;
    const base = for (wordFiles(tag)) |name| {
        const path = std.fmt.bufPrintSentinel(&source, "{s}/{s}.pak", .{ from, name }, 0) catch return error.PathTooLong;
        if (c.access(path.ptr, c.R_OK) == 0) break name;
    } else return error.NoWords;
    for (word_endings) |ending| {
        const path = std.fmt.bufPrintSentinel(&source, "{s}/{s}{s}", .{ from, base, ending }, 0) catch return error.PathTooLong;
        if (c.access(path.ptr, c.R_OK) != 0) continue;
        const link = std.fmt.bufPrintSentinel(&target, "{s}/{s}{s}", .{ dir, tag, ending }, 0) catch return error.PathTooLong;
        if (c.symlink(path.ptr, link.ptr) != 0) return error.LinkFailed;
    }
}

test "language tags are spelled one way, and other than language, script and region they are refused" {
    const t = std.testing;
    var l = Locale{};
    try t.expect(!l.present());
    try l.addList("nl-be,NL,en");
    try t.expectEqualStrings("nl-BE,nl,en", l.languages());
    try t.expectEqualStrings("nl-BE", l.first());
    try t.expect(l.several());
    try t.expect(l.present());
    try l.addLanguage("ZH-hant-tw");
    try l.addLanguage("es-419");
    try l.addLanguage("fil");
    try t.expectEqualStrings("nl-BE,nl,en,zh-Hant-TW,es-419,fil", l.languages());
    try t.expectError(error.RepeatedTag, l.addLanguage("Nl"));
    for ([_][]const u8{ "", "n", "nl_BE", "nl-", "-BE", "nl-BE-x-a", "nl-BE-BE", "de-DE-1996", "en-US.UTF-8", "nl BE", "nl-B", "nl-BE-Latn", "dutch", "C", "*", "nl;q=1", "nl,en", "en-U1", "zh-Hant-Hant", "nl\n" }) |bad|
        try t.expectError(error.MalformedTag, l.addLanguage(bad));
    for ([_][2][]const u8{ .{ "iw", "he" }, .{ "tl-PH", "fil" }, .{ "en-uk", "GB" }, .{ "in", "id" } }) |r| {
        try t.expectError(error.RenamedTag, l.addLanguage(r[0]));
        try t.expectEqualStrings(r[1], newName(r[0]).?);
    }
    try t.expect(newName("uk-UA") == null);
    try l.addLanguage("uk-UA");
    try l.addLanguage("fr-BE");
    try t.expectError(error.TooManyTags, l.addLanguage("de"));

    // The longest list there can be fits.
    var full = Locale{};
    for ("abcdefgh") |ch| try full.addLanguage(&.{ 'q', 'a', ch, '-', 'L', 'a', 't', 'n', '-', '4', '1', '9' });
    try t.expectEqual(MAX_LIST - 1, full.languages().len);

    var one = Locale{};
    try one.addLanguage("nl-BE");
    try t.expect(!one.several());

    var again = Locale{};
    try again.addList(l.languages());
    try t.expect(again.eql(&l));
    again.timezone = zone("Europe/Brussels").?;
    try t.expect(!again.eql(&l));

    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const list = try l.languageList(arena_state.allocator());
    try t.expectEqual(@as(usize, 8), list.len);
    try t.expectEqualStrings("nl-BE", list[0]);
}

test "a time zone is one the IANA database names" {
    const t = std.testing;
    try t.expectEqualStrings("Europe/Brussels", zone("Europe/Brussels").?);
    try t.expectEqualStrings("Europe/Brussels", zone("europe/brussels").?);
    try t.expectEqualStrings("UTC", zone("UTC").?);
    try t.expectEqualStrings("Etc/GMT+10", zone("Etc/GMT+10").?);
    try t.expectEqualStrings("Asia/Kolkata", zone("Asia/Kolkata").?);
    for ([_][]const u8{ "", "Europe", "Europe/Brussel", "Europe/Brussels ", "CEST-2", "+02:00", "../etc/passwd", "Factory", "Europe/Brussels\nUTC", ":UTC" }) |bad|
        try t.expect(zone(bad) == null);
    // Nothing in the list is anything Chromium would not read from TZ as a name.
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, zones, '\n');
    while (it.next()) |name| : (n += 1) {
        try t.expect(name.len <= 32);
        for (name) |ch| try t.expect(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "/_+-", ch) != null);
    }
    try t.expect(n > 590);
}

test "a language without words of its own borrows the nearest under its own name" {
    const t = std.testing;
    const pathz = @import("../util/pathz.zig");
    for ([_][2][]const u8{
        .{ "nl-BE", "nl" },     .{ "nl", "nl" },    .{ "en", "en-US" },    .{ "en-AU", "en-GB" }, .{ "en-CA", "en-US" },
        .{ "es-MX", "es-419" }, .{ "es-ES", "es" }, .{ "pt-AO", "pt-PT" }, .{ "pt", "pt-BR" },    .{ "zh-Hant-HK", "zh-TW" },
        .{ "zh", "zh-CN" },     .{ "nn-NO", "nb" }, .{ "nb-NO", "nb" },    .{ "is-IS", "en-US" }, .{ "sr-Latn-RS", "sr" },
    }) |want| {
        const have = [_][]const u8{ "nl", "en-US", "en-GB", "es", "es-419", "pt-BR", "pt-PT", "zh-TW", "zh-CN", "nb", "sr" };
        const got = for (wordFiles(want[0])) |name| {
            const found = for (have) |h| {
                if (std.mem.eql(u8, h, name)) break true;
            } else false;
            if (found) break name;
        } else "";
        try t.expectEqualStrings(want[1], got);
    }

    var td = pathz.TempDir.make("words") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [128]u8 = undefined;
    const from = try std.fmt.bufPrint(&buf, "{s}/from", .{td.path()});
    var into_buf: [128]u8 = undefined;
    const into = try std.fmt.bufPrint(&into_buf, "{s}/into", .{td.path()});
    try pathz.makeDirs(from, 0o700);
    try pathz.makeDirs(into, 0o700);
    try t.expectError(error.NoWords, linkWords(from, into, "nl-BE"));
    var path_buf: [160]u8 = undefined;
    for ([_][]const u8{ "nl.pak", "nl_NEUTER.pak", "en-US.pak" }) |name| {
        const file = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ from, name }, 0);
        const fd = c.open(file.ptr, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
        try t.expect(fd >= 0);
        _ = c.close(fd);
    }
    try linkWords(from, into, "nl-BE");
    for ([_]struct { []const u8, bool }{ .{ "nl-BE.pak", true }, .{ "nl-BE_NEUTER.pak", true }, .{ "nl-BE_FEMININE.pak", false }, .{ "nl.pak", false }, .{ "en-US.pak", true } }) |want| {
        const file = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ into, want[0] }, 0);
        try t.expectEqual(want[1], c.access(file.ptr, c.F_OK) == 0);
    }
    // A folder that was not new says so rather than speak its old language.
    try t.expectError(error.LinkFailed, linkWords(from, into, "nl-BE"));
}
