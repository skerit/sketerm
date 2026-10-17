//! Lane candidates: the repositories and directories a peer message (or
//! note) names, as `peermail.Scope`s, found deterministically on the
//! sender's disk. Path-shaped tokens (`src/mux`, `zenit/tools/zenit-dev`,
//! `src/mux/peermail.zig`) and bare names (`zenit-cms`) are resolved
//! against the sender's working directory, then against the top level of
//! every repository enclosing it, innermost first (absolute and `~/` paths
//! as given). Only a directory that EXISTS becomes a candidate (a file
//! names its directory) and only inside a repository; the gate then asks
//! whether the message declares or releases work there. Nothing here
//! guesses: a name that is not on disk is no candidate.
//!
//! A scope's repository is named by its `origin` URL's last component
//! without `.git`, else by its top directory's basename (a worktree's:
//! its main checkout's), so the same repository reads alike on every
//! host whatever its checkout path. `.git/config` is read directly
//! (following a `.git` FILE for worktrees and submodules); git is never
//! spawned.

const std = @import("std");
const c = @import("../c.zig").c;
const peermail = @import("../mux/peerclient.zig").peermail;
const readfile = @import("../util/readfile.zig");
const clock = @import("../util/clock.zig");

pub const Scope = peermail.Scope;

/// Candidates one message yields at most.
pub const CANDIDATES_MAX: usize = 12;
/// Distinct tokens one message probes on disk at most.
const TOKENS_MAX: usize = 400;
/// Enclosing repositories a relative token is resolved against at most.
const BASES_MAX: usize = 4;
/// Largest `.git/config` (or `.git` file, `commondir`) read.
const GIT_FILE_MAX: usize = 256 * 1024;

const PATH_MAX = 4096;

/// A repository as a scope names it.
pub const Repo = struct {
    /// Its top-level directory (absolute, resolved).
    top: []const u8,
    name: []const u8,
};

fn statMode(path: []const u8) ?c_uint {
    var buf: [PATH_MAX]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return null;
    var st: c.struct_stat = undefined;
    if (c.stat(z.ptr, &st) != 0) return null;
    return @intCast(st.st_mode & c.S_IFMT);
}

fn isDir(path: []const u8) bool {
    return statMode(path) == c.S_IFDIR;
}

/// `path` resolved (symlinks, `.`, `..`), or null when it does not exist.
fn real(a: std.mem.Allocator, path: []const u8) !?[]const u8 {
    var in: [PATH_MAX]u8 = undefined;
    const z = std.fmt.bufPrintZ(&in, "{s}", .{path}) catch return null;
    var out: [PATH_MAX]u8 = undefined;
    const r = c.realpath(z.ptr, &out) orelse return null;
    return try a.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(r))));
}

fn parentOf(path: []const u8) ?[]const u8 {
    if (path.len <= 1) return null;
    const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    return if (i == 0) "/" else path[0..i];
}

fn baseName(path: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[i + 1 ..];
}

fn join(a: std.mem.Allocator, base: []const u8, rel: []const u8) ![]const u8 {
    if (rel.len > 0 and rel[0] == '/') return a.dupe(u8, rel);
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ base, if (std.mem.endsWith(u8, base, "/")) "" else "/", rel });
}

/// The repository name an `origin` URL gives (`git@host:org/zenit-cms.git`,
/// `https://host/org/zenit-cms`), or null for none.
pub fn nameOfUrl(url_in: []const u8) ?[]const u8 {
    var url = std.mem.trimEnd(u8, std.mem.trim(u8, url_in, " \t\"'"), "/");
    if (std.mem.endsWith(u8, url, ".git")) url = url[0 .. url.len - 4];
    url = std.mem.trimEnd(u8, url, "/");
    const i = std.mem.lastIndexOfAny(u8, url, "/:\\");
    const name = if (i) |k| url[k + 1 ..] else url;
    if (name.len == 0 or name.len > peermail.LANE_REPO_MAX or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    return name;
}

/// The `url` of `[remote "origin"]` in a git config's text.
pub fn originUrl(config: []const u8) ?[]const u8 {
    var in_origin = false;
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            in_origin = std.mem.eql(u8, line, "[remote \"origin\"]");
            continue;
        }
        if (!in_origin) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..eq], " \t"), "url")) continue;
        return std.mem.trim(u8, line[eq + 1 ..], " \t");
    }
    return null;
}

/// The repository whose top level is `top` (it holds `.git`).
fn repoAt(a: std.mem.Allocator, top: []const u8) !Repo {
    const dotgit = try join(a, top, ".git");
    var git_dir: []const u8 = dotgit;
    var fallback: []const u8 = baseName(top);
    if (!isDir(dotgit)) {
        // A worktree or a submodule: `gitdir: <path>`.
        const text = readfile.capped(a, dotgit, GIT_FILE_MAX) orelse return .{ .top = top, .name = fallback };
        const line = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.startsWith(u8, line, "gitdir:")) {
            git_dir = try join(a, top, std.mem.trim(u8, line["gitdir:".len..], " \t"));
        }
    }
    // A worktree shares its main repository's config (`commondir`).
    const common_file = try join(a, git_dir, "commondir");
    if (readfile.capped(a, common_file, GIT_FILE_MAX)) |text| {
        const common = (try real(a, try join(a, git_dir, std.mem.trim(u8, text, " \t\r\n")))) orelse git_dir;
        if (std.mem.eql(u8, baseName(common), ".git")) if (parentOf(common)) |main| {
            fallback = baseName(main);
        };
        git_dir = common;
    }
    const config = readfile.capped(a, try join(a, git_dir, "config"), GIT_FILE_MAX) orelse return .{ .top = top, .name = fallback };
    const name = if (originUrl(config)) |u| nameOfUrl(u) orelse fallback else fallback;
    return .{ .top = top, .name = name };
}

/// The innermost repository containing the resolved directory `dir`.
pub fn repoOf(a: std.mem.Allocator, dir: []const u8) !?Repo {
    var cur: ?[]const u8 = dir;
    while (cur) |d| : (cur = parentOf(d)) {
        if (statMode(try join(a, d, ".git")) != null) return try repoAt(a, d);
    }
    return null;
}

/// The scope of the resolved directory `dir`, or null outside a repository.
pub fn scopeOf(a: std.mem.Allocator, dir: []const u8) !?Scope {
    const r = (try repoOf(a, dir)) orelse return null;
    const rel = if (dir.len > r.top.len) dir[r.top.len + @intFromBool(!std.mem.endsWith(u8, r.top, "/")) ..] else "";
    const s: Scope = .{ .repo = r.name, .path = rel };
    s.check() catch return null;
    return s;
}

/// The repositories enclosing `cwd`, innermost first (at most `BASES_MAX`).
fn enclosing(a: std.mem.Allocator, cwd: []const u8) ![]const Repo {
    var out: std.ArrayList(Repo) = .empty;
    var cur: ?[]const u8 = cwd;
    while (cur) |d| {
        if (out.items.len == BASES_MAX) break;
        const r = (try repoOf(a, d)) orelse break;
        try out.append(a, r);
        cur = parentOf(r.top);
    }
    return out.items;
}

fn tokenByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or switch (b) {
        '.', '_', '-', '/', '~', '+', '@' => true,
        else => b >= 0x80,
    };
}

const Token = struct { text: []const u8, path: bool };

/// The message's tokens, path-shaped ones first, each once, cut of the
/// punctuation that ends a sentence.
fn tokens(a: std.mem.Allocator, text: []const u8) ![]const Token {
    var paths: std.ArrayList(Token) = .empty;
    var words: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < text.len and paths.items.len + words.items.len < TOKENS_MAX) {
        while (i < text.len and !tokenByte(text[i])) i += 1;
        const start = i;
        while (i < text.len and tokenByte(text[i])) i += 1;
        var tok = text[start..i];
        tok = std.mem.trimEnd(u8, tok, ".-");
        if (tok.len > 1) tok = std.mem.trimEnd(u8, tok, "/");
        tok = std.mem.trimStart(u8, tok, "-");
        if (tok.len < 2 or tok.len >= PATH_MAX / 2) continue;
        if (std.mem.indexOf(u8, tok, "//") != null) continue;
        var letter = false;
        for (tok) |b| letter = letter or std.ascii.isAlphabetic(b) or b >= 0x80;
        if (!letter) continue;
        const is_path = std.mem.indexOfScalar(u8, tok, '/') != null or tok[0] == '~';
        const list = if (is_path) &paths else &words;
        for (list.items) |x| {
            if (std.mem.eql(u8, x.text, tok)) break;
        } else try list.append(a, .{ .text = tok, .path = is_path });
    }
    try paths.appendSlice(a, words.items);
    return paths.items;
}

/// The directory `tok` names on disk (a file names its directory), resolved.
fn resolve(a: std.mem.Allocator, tok: []const u8, bases: []const []const u8, home: ?[]const u8) !?[]const u8 {
    const tries: []const []const u8 = if (tok[0] == '/')
        &.{tok}
    else if (std.mem.startsWith(u8, tok, "~/")) blk: {
        const h = home orelse return null;
        break :blk &.{try join(a, h, tok[2..])};
    } else blk: {
        const out = try a.alloc([]const u8, bases.len);
        for (bases, out) |b, *o| o.* = try join(a, b, tok);
        break :blk out;
    };
    for (tries) |p| {
        const mode = statMode(p) orelse continue;
        const dir = if (mode == c.S_IFDIR) p else if (mode == c.S_IFREG) (parentOf(p) orelse continue) else continue;
        return try real(a, dir);
    }
    return null;
}

/// The lane candidates of `text` for a sender in `cwd` (absolute): at
/// most `CANDIDATES_MAX` distinct scopes, path-shaped tokens before bare
/// names, in the order the text names them. `home` resolves `~/`.
pub fn candidates(a: std.mem.Allocator, text: []const u8, cwd: []const u8, home: ?[]const u8) ![]const Scope {
    var out: std.ArrayList(Scope) = .empty;
    if (cwd.len == 0 or cwd[0] != '/') return out.items;
    const here = (try real(a, cwd)) orelse return out.items;
    const repos = try enclosing(a, here);
    var bases: std.ArrayList([]const u8) = .empty;
    try bases.append(a, here);
    for (repos) |r| {
        for (bases.items) |b| {
            if (std.mem.eql(u8, b, r.top)) break;
        } else try bases.append(a, r.top);
    }
    for (try tokens(a, text)) |tok| {
        if (out.items.len == CANDIDATES_MAX) break;
        const scope: ?Scope = blk: {
            if (try resolve(a, tok.text, bases.items, home)) |dir| break :blk try scopeOf(a, dir);
            // A bare name of a repository enclosing the sender: all of it.
            if (!tok.path) for (repos) |r| if (std.mem.eql(u8, r.name, tok.text)) break :blk Scope{ .repo = r.name };
            break :blk null;
        };
        const s = scope orelse continue;
        for (out.items) |x| {
            if (x.eql(s)) break;
        } else try out.append(a, s);
    }
    return out.items;
}

/// A scope this message declared that another live peer's fresh lane overlaps.
pub const Overlap = struct {
    mine: Scope,
    /// The peer's alias, else its address.
    peer: []const u8,
    address: []const u8,
    lane: peermail.Lane,
};

/// Every overlap of `mine` with the lanes of the live peers in `peers`
/// other than `self_address` (their lanes are the fresh ones a list carries).
pub fn overlaps(a: std.mem.Allocator, mine: []const Scope, peers: []const peermail.PeerInfo, self_address: []const u8) ![]const Overlap {
    var out: std.ArrayList(Overlap) = .empty;
    for (mine) |m| for (peers) |pi| {
        if (!pi.live or std.mem.eql(u8, pi.address, self_address)) continue;
        for (pi.lanes) |l| if (m.overlaps(l.scope())) {
            try out.append(a, .{ .mine = m, .peer = if (pi.alias.len > 0) pi.alias else pi.address, .address = pi.address, .lane = l });
        };
    };
    return out.items;
}

/// `lane zenit-cms overlaps arcana's lane zenit-cms (declared 2h ago)`.
pub fn overlapLine(a: std.mem.Allocator, o: Overlap, now_ms: i64) ![]const u8 {
    var buf: [48]u8 = undefined;
    return std.fmt.allocPrint(a, "lane {f} overlaps {s}'s lane {f} (declared {s})", .{ o.mine, o.peer, o.lane.scope(), clock.ago(&buf, now_ms, o.lane.since_ms, .short) });
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;
const pathz = @import("../util/pathz.zig");
const atomicwrite = @import("../util/atomicwrite.zig");

/// A tree under a temp dir: directories, and files with content.
const Tree = struct {
    td: pathz.TempDir,
    a: std.mem.Allocator,

    fn dir(self: *Tree, rel: []const u8) !void {
        try pathz.makeDirs(try join(self.a, self.root(), rel), 0o700);
    }

    fn file(self: *Tree, rel: []const u8, content: []const u8) !void {
        const p = try join(self.a, self.root(), rel);
        try pathz.makeParentDirs(p);
        try atomicwrite.writeFile(p, content, 0o600);
    }

    /// A repository at `rel` with `origin` (null = none).
    fn repo(self: *Tree, rel: []const u8, origin: ?[]const u8) !void {
        const cfg = if (origin) |o| try std.fmt.allocPrint(self.a, "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = {s}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n", .{o}) else "[core]\n\tbare = false\n";
        try self.file(try join(self.a, rel, ".git/config"), cfg);
    }

    fn root(self: *Tree) []const u8 {
        return self.td.path();
    }

    fn at(self: *Tree, rel: []const u8) ![]const u8 {
        return (try real(self.a, try join(self.a, self.root(), rel))).?;
    }
};

fn expectScopes(got: []const Scope, want: []const []const u8) !void {
    var buf: [256]u8 = undefined;
    if (got.len != want.len) {
        for (got) |s| std.debug.print("got {f}\n", .{s});
        return error.TestExpectedEqual;
    }
    for (got, want) |s, w| try t.expectEqualStrings(w, try std.fmt.bufPrint(&buf, "{f}", .{s}));
}

test "repository names: origin's last component in every URL form, else the top directory, a worktree's main one" {
    try t.expectEqualStrings("zenit-cms", nameOfUrl("git@github.com:11ways/zenit-cms.git").?);
    try t.expectEqualStrings("zenit-cms", nameOfUrl("https://github.com/11ways/zenit-cms").?);
    try t.expectEqualStrings("zenit-cms", nameOfUrl("https://github.com/11ways/zenit-cms.git/").?);
    try t.expectEqualStrings("sketerm", nameOfUrl("ssh://git@host:2222/srv/sketerm.git").?);
    try t.expectEqualStrings("local", nameOfUrl("/srv/git/local.git").?);
    try t.expect(nameOfUrl("") == null);
    try t.expectEqualStrings("x", originUrl("[remote \"upstream\"]\n url = y\n[remote \"origin\"]\n  url = x\n").?);
    try t.expect(originUrl("[remote \"upstream\"]\n url = y\n") == null);

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree: Tree = .{ .td = pathz.TempDir.make("lanes-names") orelse return error.SkipZigTest, .a = a };
    defer tree.td.remove();
    try tree.repo("checkout-a", "git@github.com:11ways/zenit-cms.git");
    try tree.dir("checkout-a/src/views");
    try tree.repo("plain", null);
    try tree.dir("plain/lib");
    // A worktree: a `.git` file naming the main repository's worktrees/<n>.
    try tree.file("plain/.git/worktrees/wt1/commondir", "../..\n");
    try tree.file("elsewhere/wt1/.git", "gitdir: ../../plain/.git/worktrees/wt1\n");
    try tree.dir("elsewhere/wt1/lib");
    // A submodule: a `.git` file naming the superproject's modules/<n>.
    try tree.file("plain/.git/modules/sub/config", "[remote \"origin\"]\n\turl = https://h/o/subthing.git\n");
    try tree.file("plain/sub/.git", "gitdir: ../.git/modules/sub\n");
    try tree.dir("plain/sub/x");

    var s = (try scopeOf(a, try tree.at("checkout-a/src/views"))).?;
    try t.expectEqualStrings("zenit-cms", s.repo);
    try t.expectEqualStrings("src/views", s.path);
    s = (try scopeOf(a, try tree.at("checkout-a"))).?;
    try t.expectEqualStrings("", s.path);
    try t.expectEqualStrings("plain", (try scopeOf(a, try tree.at("plain/lib"))).?.repo);
    s = (try scopeOf(a, try tree.at("elsewhere/wt1/lib"))).?;
    try t.expectEqualStrings("plain", s.repo);
    try t.expectEqualStrings("lib", s.path);
    s = (try scopeOf(a, try tree.at("plain/sub/x"))).?;
    try t.expectEqualStrings("subthing", s.repo);
    try t.expectEqualStrings("x", s.path);
    try t.expect((try scopeOf(a, try tree.at("elsewhere"))) == null);
}

test "candidates: the real cases, files as their directories, nothing that is not on disk, path-shaped first, at most 12" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree: Tree = .{ .td = pathz.TempDir.make("lanes-cands") orelse return error.SkipZigTest, .a = a };
    defer tree.td.remove();
    // zenit-workspace is a repository whose subdirectories are repositories.
    try tree.repo("zenit-workspace", "git@github.com:11ways/zenit-workspace.git");
    try tree.dir("zenit-workspace/docs");
    try tree.repo("zenit-workspace/zenit", "git@github.com:11ways/zenit.git");
    try tree.dir("zenit-workspace/zenit/tools/zenit-dev");
    try tree.repo("zenit-workspace/zenit-cms", "git@github.com:11ways/zenit-cms.git");
    try tree.repo("zenit-workspace/zenit-folio", "https://github.com/11ways/zenit-folio");
    try tree.repo("sketerm", "git@github.com:skerit/sketerm.git");
    try tree.dir("sketerm/src/mux");
    try tree.dir("sketerm/src/ipc");
    try tree.file("sketerm/src/mux/peermail.zig", "// x\n");
    try tree.dir("sketerm/docs");
    const ws = try tree.at("zenit-workspace");
    const sk = try tree.at("sketerm");

    try expectScopes(try candidates(a, "lane announcement MIG-GUARD: I'm adding a push-time guard to zenit/tools/zenit-dev (zenit repo, tools only)", ws, null), &.{ "zenit/tools/zenit-dev", "zenit" });
    try expectScopes(try candidates(a, "LAYOUT-VOCAB, zenit core + zenit-cms, branch wip/layout-vocab", ws, null), &.{ "zenit", "zenit-cms" });
    try expectScopes(try candidates(a, "Taking the peer transport changes in src/mux and the MCP glue in src/ipc", sk, null), &.{ "sketerm/src/mux", "sketerm/src/ipc" });
    // From inside a sub-repository the enclosing tops resolve too, and
    // the sender's own repository by name is all of it.
    try expectScopes(try candidates(a, "zenit/tools/zenit-dev and zenit-cms, all of zenit", try tree.at("zenit-workspace/zenit/tools"), null), &.{ "zenit/tools/zenit-dev", "zenit-cms", "zenit" });
    // From a subdirectory: the repository top resolves; a file is its
    // directory; an English word that is a directory is a candidate (the
    // gate judges it); a sibling that does not exist is none.
    try expectScopes(try candidates(a, "Fixed src/mux/peermail.zig. Also see docs, and src/mu.", try tree.at("sketerm/src"), null), &.{ "sketerm/src/mux", "sketerm/docs" });
    try expectScopes(try candidates(a, "nothing here exists: src/nope, /nonexistent/x", sk, null), &.{});
    // Absolute and home paths as given.
    const abs = try std.fmt.allocPrint(a, "work in {s}/src/ipc.", .{sk});
    try expectScopes(try candidates(a, abs, ws, null), &.{"sketerm/src/ipc"});
    try expectScopes(try candidates(a, "work in ~/sketerm/src/mux", ws, tree.root()), &.{"sketerm/src/mux"});
    // At most 12.
    var many: std.ArrayList(u8) = .empty;
    for (0..15) |i| {
        const rel = try std.fmt.allocPrint(a, "sketerm/d{d}", .{i});
        try tree.dir(rel);
        try many.print(a, "d{d}/ ", .{i});
    }
    try t.expectEqual(CANDIDATES_MAX, (try candidates(a, many.items, sk, null)).len);
}

test "overlaps: with other live peers' lanes only, one line each" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 10 * 3_600_000;
    const peers = [_]peermail.PeerInfo{
        .{ .address = "p-1", .alias = "arcana", .live = true, .lanes = &.{ .{ .repo = "zenit-cms", .since_ms = now - 2 * 3_600_000 }, .{ .repo = "sketerm", .path = "src/mu", .since_ms = now } } },
        .{ .address = "p-2", .alias = "gone", .live = false, .lanes = &.{.{ .repo = "zenit-cms", .since_ms = now }} },
        .{ .address = "p-me", .alias = "me", .live = true, .lanes = &.{.{ .repo = "zenit-cms", .since_ms = now }} },
    };
    const got = try overlaps(a, &.{ .{ .repo = "zenit-cms" }, .{ .repo = "sketerm", .path = "src/mux" } }, &peers, "p-me");
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expectEqualStrings("arcana", got[0].peer);
    try t.expectEqualStrings("lane zenit-cms overlaps arcana's lane zenit-cms (declared 2h ago)", try overlapLine(a, got[0], now));
}
