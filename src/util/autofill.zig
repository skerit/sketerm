//! What an address bar adds to the address being typed: "git" becomes
//! "github.com/", when that is where its user goes. GTK-free; the bar is
//! `ui/omnibox.zig`.

const std = @import("std");

/// A page the user has been to, or keeps as a bookmark.
pub const Page = struct {
    url: []const u8,
    visits: u32,
    /// How much he goes there, and how lately (the history's own scale).
    score: u64,
};

/// Visits of a site before it is offered. Once may have been a mistake, and
/// then the word typed is one to search for.
pub const ENOUGH = 2;

pub const Fill = struct {
    /// What comes after the typed text.
    rest: []const u8,
    /// Where it leads: the page's own scheme and "www." are not in the bar.
    url: []const u8,
};

/// The host while a host is being typed, and after it the next part of the
/// path. An address the user has been to is whole as it is.
/// @return null when there is nothing to add. It borrows from `pages`.
pub fn complete(typed: []const u8, pages: []const Page) ?Fill {
    if (typed.len == 0 or std.mem.indexOfAny(u8, typed, " \t") != null) return null;
    var best: ?Fill = null;
    var best_score: u64 = 0;
    for (pages, 0..) |page, i| {
        const fill = match(typed, page.url) orelse continue;
        if (fill.rest.len == 0) return null;
        const seen = for (pages[0..i]) |before| {
            const other = match(typed, before.url) orelse continue;
            if (std.mem.eql(u8, other.url, fill.url)) break true;
        } else false;
        if (seen) continue;
        var visits: u32 = 0;
        var score: u64 = 0;
        for (pages[i..]) |other| {
            const same = match(typed, other.url) orelse continue;
            if (!std.mem.eql(u8, same.url, fill.url)) continue;
            visits +|= other.visits;
            score +|= other.score;
        }
        if (visits < ENOUGH or (best != null and score <= best_score)) continue;
        best = fill;
        best_score = score;
    }
    return best;
}

fn match(typed: []const u8, url: []const u8) ?Fill {
    const scheme = for ([_][]const u8{ "https://", "http://" }) |s| {
        if (std.mem.startsWith(u8, url, s)) break s.len;
    } else return null;
    const www = if (std.mem.startsWith(u8, url[scheme..], "www.")) scheme + 4 else scheme;
    const from = for ([_]usize{ www, scheme, 0 }) |from| {
        if (startsWith(url[from..], typed, scheme - @min(from, scheme))) break from;
    } else return null;
    const at = from + typed.len;
    // Not into the scheme, nor from there.
    if (at <= scheme) return null;
    const end = if (std.mem.indexOfAnyPos(u8, url, at, "/?#")) |sep| sep + @intFromBool(url[sep] == '/') else url.len;
    return .{ .rest = url[at..end], .url = url[0..end] };
}

/// A host is the same in capitals, a path is not. `host_at` is where the host
/// starts in `text`.
fn startsWith(text: []const u8, typed: []const u8, host_at: usize) bool {
    if (typed.len > text.len) return false;
    const host_end = std.mem.indexOfScalarPos(u8, text, host_at, '/') orelse text.len;
    const n = @min(typed.len, host_end);
    return std.ascii.eqlIgnoreCase(typed[0..n], text[0..n]) and std.mem.eql(u8, typed[n..], text[n..typed.len]);
}

test "autofill: the host gone to most, with the scheme and www. it has" {
    const t = std.testing;
    const pages = [_]Page{
        .{ .url = "https://git-scm.com/docs", .visits = 1, .score = 900 },
        .{ .url = "https://github.com/", .visits = 1, .score = 100 },
        .{ .url = "https://gitlab.com/x", .visits = 5, .score = 150 },
        .{ .url = "https://github.com/ziglang/zig", .visits = 1, .score = 100 },
        .{ .url = "http://www.shop.example/", .visits = 9, .score = 5 },
        .{ .url = "http://dev.local:3000/a?b=c", .visits = 2, .score = 5 },
    };
    const git = complete("Git", &pages).?;
    try t.expectEqualStrings("hub.com/", git.rest);
    try t.expectEqualStrings("https://github.com/", git.url);
    try t.expectEqualStrings("http://www.shop.example/", complete("sho", &pages).?.url);
    try t.expectEqualStrings("p.example/", complete("www.sho", &pages).?.rest);
    try t.expectEqualStrings("000/", complete("dev.local:3", &pages).?.rest);
    try t.expectEqualStrings("lab.com/", complete("https://git", pages[2..3]).?.rest);
    // Seen once, a search, nothing to add.
    for ([_][]const u8{ "git-", "git clone", "scm", "", "http", "https://", "nowhere" }) |typed|
        try t.expect(complete(typed, &pages) == null);
}

test "autofill: a path goes on part by part" {
    const t = std.testing;
    const pages = [_]Page{
        .{ .url = "https://github.com/ziglang/zig/issues", .visits = 3, .score = 9 },
        .{ .url = "https://github.com/ziglang/zig", .visits = 3, .score = 8 },
        .{ .url = "https://a.example/find?q=1", .visits = 3, .score = 8 },
    };
    try t.expectEqualStrings("glang/", complete("github.com/zi", &pages).?.rest);
    // Gone to as it is: it does not become the folder around another.
    try t.expect(complete("github.com/ziglang/zig", &pages) == null);
    try t.expect(complete("github.com/Zi", &pages) == null);
    try t.expectEqualStrings("https://a.example/find", complete("a.example/f", &pages).?.url);
}
