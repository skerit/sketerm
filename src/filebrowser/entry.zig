//! GTK-free half of the `sketerm files` entry point: which window the
//! browser opens in, and how a command-line location argument becomes
//! a browser spec. main.zig owns the GApplication side, window.zig the
//! widgets.
//!
//! It is also the one way in for a file name from outside: an argument, a
//! command on the control socket and the folder a shell reports hold the bytes
//! of the file, and `collect`, `normalizeArgAlloc`, `resolveArgAlloc` and
//! `startSpec` give the text that windows use (`util/rawname.zig`). What a window already holds
//! must not come through here again: `ui/siblingapp.zig` is the way out.

const std = @import("std");
const rawname = @import("../util/rawname.zig");
const c = @import("../c.zig").c;
const env = @import("../util/env.zig");
const invocation = @import("../util/invocation.zig");
const paths = @import("paths.zig");
const percent = @import("../util/percent.zig");
const pathz = @import("../util/pathz.zig");

/// Where `sketerm files` puts the browser face.
pub const Mode = enum {
    /// Default: the DEDICATED file-manager application -- its own
    /// GApplication id, its own taskbar icon and window list. Never
    /// touches a running terminal instance.
    window,
    /// `--here`: the invoking terminal pane itself becomes the browser.
    /// Pure IPC into the running terminal instance; no window of our
    /// own, no second app identity.
    here,
    /// `--tab`: a browser tab in the window that OWNS the invoking
    /// terminal pane. Same IPC-only story as `--here`.
    tab,
};

/// What `sketerm files ...` was asked for. Its locations are specs that mean
/// the same in every program, whatever folder that one is in.
pub const Request = struct {
    allocator: std.mem.Allocator,
    mode: Mode = .window,
    /// Where to start, in the order given; none = derive it from the
    /// invoking pane.
    specs: [][]u8 = &.{},
    /// File to select after its parent directory streams in.
    reveal: ?[]u8 = null,
    /// `--new-window`: a window of its own, also while one is open that
    /// the folders would otherwise become tabs of.
    new_window: bool = false,
    /// `--help` / `-h` after the subcommand: print the usage text and
    /// do nothing else, whatever the mode says.
    help: bool = false,

    pub fn deinit(self: *Request) void {
        for (self.specs) |s| self.allocator.free(s);
        self.allocator.free(self.specs);
        if (self.reveal) |s| self.allocator.free(s);
        self.* = undefined;
    }

    /// Whether it goes to the window that is open. Without a folder it is
    /// the launcher that was clicked, which asks for another window.
    pub fn joins(self: *const Request) bool {
        return self.specs.len > 0 and !self.new_window;
    }
};

/// The folder a location from outside names: on the computer it says, else on
/// this one, whatever the tab on screen shows. Null when it has no full path.
pub fn placeOf(spec: []const u8) ?struct { host: ?[]const u8, path: []const u8 } {
    if (spec.len == 0) return null;
    const loc = paths.parseSpec(spec);
    if (loc.path.len == 0 or loc.path[0] != '/') return null;
    const trimmed = std.mem.trimEnd(u8, loc.path, "/");
    return .{ .host = loc.host, .path = if (trimmed.len == 0) "/" else trimmed };
}

/// Read a `sketerm files ...` invocation out of a full argv (argv[0]
/// included), typed in the folder `cwd`. Null when this is not a files
/// invocation; `error.NoFolder` for a relative path without a `cwd`. Flags we
/// do not recognise are left for the caller's own loop, so
/// `sketerm files --no-save` still reaches --no-save.
pub fn collect(allocator: std.mem.Allocator, args: []const []const u8, cwd: ?[]const u8) !?Request {
    const start = invocationStart(args) orelse return null;
    var req: Request = .{ .allocator = allocator };
    errdefer req.deinit();
    var specs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (specs.items) |s| allocator.free(s);
        specs.deinit(allocator);
    }
    for (args[start..], start..) |a, i| {
        if (std.mem.eql(u8, a, "--here")) {
            req.mode = .here;
        } else if (std.mem.eql(u8, a, "--tab")) {
            req.mode = .tab;
        } else if (std.mem.eql(u8, a, "--window")) {
            req.mode = .window;
        } else if (std.mem.eql(u8, a, "--new-window")) {
            req.new_window = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            req.help = true;
        } else if (locationIn(args, i)) |at| {
            const spec = try locationAlloc(allocator, at.arg, cwd);
            if (at.flag.len > 0) {
                if (req.reveal) |old| allocator.free(old);
                req.reveal = spec;
            } else {
                errdefer allocator.free(spec);
                try specs.append(allocator, spec);
            }
        }
    }
    req.specs = try specs.toOwnedSlice(allocator);
    return req;
}

/// `args` as they go to the program that is running, each location as
/// `collect` reads it here: that one is in another folder, and may be of an
/// older version, which knows no relative path.
pub fn forwarded(arena: std.mem.Allocator, args: []const []const u8, cwd: ?[]const u8) ![:null]?[*:0]u8 {
    const start = invocationStart(args) orelse args.len;
    const out = try arena.allocSentinel(?[*:0]u8, args.len, null);
    for (args, out, 0..) |a, *to, i| {
        const at = if (i < start) null else locationIn(args, i);
        const text = if (at) |it| blk: {
            const spec = try locationAlloc(arena, it.arg, cwd);
            if (it.flag.len == 0) break :blk try sentAs(arena, spec);
            // What is selected can be a file, and its window shows this computer.
            const bytes = try rawname.toBytes(arena, spec);
            const plain = if (std.mem.startsWith(u8, bytes, "local:")) bytes["local:".len..] else bytes;
            break :blk try std.mem.concat(arena, u8, &.{ it.flag, plain });
        } else a;
        to.* = (try arena.dupeSentinel(u8, text, 0)).ptr;
    }
    return out;
}

/// The folder of `spec` as bytes for a program that may be of 0.2.6. That one
/// takes a name with a colon at its end for a computer's, so there a slash
/// follows. It would look for a path without `local:` on the computer that its
/// tab shows, and knows a computer named by its socket only without a path.
pub fn sentAs(arena: std.mem.Allocator, spec: []const u8) ![]const u8 {
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const bytes = try rawname.toBytes(arena, parentIfFile(&buf, spec));
    if (std.mem.startsWith(u8, bytes, "sock:") and std.mem.endsWith(u8, bytes, ":/")) return bytes[0 .. bytes.len - 1];
    return if (std.mem.endsWith(u8, bytes, ":")) try std.mem.concat(arena, u8, &.{ bytes, "/" }) else bytes;
}

/// Index of the first argument after the word that makes this a files
/// invocation: `files` as the first word, so that it stays a name behind
/// another one (`sketerm edit files`). A binary NAMED sketerm-files is the
/// subcommand itself: the distinct executable exists so taskbars that match
/// windows by process cannot merge the file manager with the terminal.
fn invocationStart(args: []const []const u8) ?usize {
    if (args.len == 0) return null;
    const word = invocation.firstWord(args);
    const start = invocation.start(&.{ args[0], if (word) |i| args[i] else "" }, "sketerm-files", &.{"files"}) orelse return null;
    return if (start == 1) 1 else word.? + 1;
}

const SELECT = "--select=";

/// The location that argument `i` of a files invocation holds, and the flag
/// in front of it.
fn locationIn(args: []const []const u8, i: usize) ?struct { flag: []const u8, arg: []const u8 } {
    const a = args[i];
    if (std.mem.startsWith(u8, a, SELECT))
        return if (a.len > SELECT.len) .{ .flag = SELECT, .arg = a[SELECT.len..] } else null;
    if (a.len == 0 or a[0] == '-') return null;
    if (invocation.takesValue(args[i - 1])) return null;
    return .{ .flag = "", .arg = a };
}

/// Host-qualified start location for a browser opened from a pane
/// whose shell last reported `cwd` on `host` (null host = local). A
/// remote pane's cwd is a path on ITS host, so handing the bare path
/// to the browser would open a local directory that usually does not
/// exist. A remote pane with no reported cwd opens its own root rather
/// than silently falling back to the local browser.
pub fn startSpec(buf: []u8, host: ?[]const u8, cwd: ?[]const u8) ?[]const u8 {
    const p = cwd orelse if (host != null) "/" else return null;
    if (p.len == 0) return if (host != null) paths.formatSpec(buf, host, "/") else null;
    if (rawname.isText(p)) return paths.formatSpec(buf, host, p);
    var text_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&text_buf);
    const text = rawname.toText(fixed.allocator(), p) catch return null;
    // `formatSpec` would hand out `text` itself when it does not fit.
    const prefix = if (host) |h| h.len else "local".len;
    if (prefix + 1 + text.len > buf.len) return null;
    return paths.formatSpec(buf, host, text);
}

/// Owned spec of a location that came from outside. A `file://` URI is
/// percent-decoded (the desktop entry hands us URIs via %U); a non-empty,
/// non-localhost authority becomes our own host prefix, since that is the
/// only meaning this program has for "this path on that machine".
/// Everything else passes through.
pub fn normalizeArgAlloc(allocator: std.mem.Allocator, arg: []const u8) ![]u8 {
    const spec = try rawSpecOf(allocator, arg);
    if (rawname.isText(spec)) return spec;
    defer allocator.free(spec);
    return rawname.toText(allocator, spec);
}

fn rawSpecOf(allocator: std.mem.Allocator, arg: []const u8) ![]u8 {
    const scheme = "file://";
    if (!std.ascii.startsWithIgnoreCase(arg, scheme)) return allocator.dupe(u8, arg);
    const rest = arg[scheme.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return allocator.dupe(u8, arg);
    const authority = rest[0..slash];
    const raw_path = rest[slash..];
    const decoded = try allocator.alloc(u8, raw_path.len);
    defer allocator.free(decoded);
    const host: ?[]const u8 = if (authority.len == 0 or std.ascii.eqlIgnoreCase(authority, "localhost")) null else authority;
    return paths.formatSpecAlloc(allocator, host, percent.decodeInto(decoded, raw_path));
}

/// A command-line resource as an owned spec; a relative current-host path resolves against `cwd` (null reads as ".").
pub fn resolveArgAlloc(allocator: std.mem.Allocator, arg: []const u8, cwd: ?[]const u8) ![]u8 {
    const normalized = try normalizeArgAlloc(allocator, arg);
    defer allocator.free(normalized);
    const loc = paths.parseSpec(normalized);
    if (!loc.current_host or (loc.path.len > 0 and loc.path[0] == '/'))
        return paths.formatSpecAlloc(allocator, loc.host, loc.path);
    const base = cwd orelse ".";
    const joined = if (std.mem.eql(u8, base, "/"))
        try std.fmt.allocPrint(allocator, "/{s}", .{loc.path})
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, loc.path });
    defer allocator.free(joined);
    return paths.formatSpecAlloc(allocator, null, joined);
}

/// The spec of a location for somebody in the folder `cwd`. What
/// `paths.parseSpec` reads as a computer stays on it, `~` is home, and a path
/// without a slash in front is one from `cwd`: `./box:/x` for a folder whose
/// name reads like a computer's.
fn locationAlloc(allocator: std.mem.Allocator, arg: []const u8, cwd: ?[]const u8) ![]u8 {
    const text = try normalizeArgAlloc(allocator, arg);
    defer allocator.free(text);
    const loc = paths.parseSpec(text);
    const home = loc.path[0] == '~' and (loc.path.len == 1 or loc.path[1] == '/');
    const from = try rawname.toText(allocator, if (loc.path[0] == '/') "" else if (home) env.nonEmpty("HOME") orelse "/" else cwd orelse return error.NoFolder);
    defer allocator.free(from);
    const path = try tidyPath(allocator, &.{ from, loc.path[@intFromBool(home)..] }, loc.host == null);
    defer allocator.free(path);
    return paths.formatSpecAlloc(allocator, loc.host, path);
}

/// `parts` as one path without what leads nowhere, so that a folder which is
/// open is recognised: `//`, `.`, and `x/..` where `x` is a folder. After a
/// link the `..` stays, as it goes to another place, and on another computer
/// (not `here`) nobody can tell.
fn tidyPath(allocator: std.mem.Allocator, parts: []const []const u8, here: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts) |part| {
        var words = std.mem.tokenizeScalar(u8, part, '/');
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, ".")) continue;
            if (std.mem.eql(u8, word, "..") and (out.items.len == 0 or (here and isFolder(out.items)))) {
                out.items.len = std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0;
                continue;
            }
            try out.append(allocator, '/');
            try out.appendSlice(allocator, word);
        }
    }
    if (out.items.len == 0) try out.append(allocator, '/');
    return out.toOwnedSlice(allocator);
}

/// Whether the last word of `path` is a folder on this computer: no link, and no `..`.
fn isFolder(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, "/..")) return false;
    var z: [4096]u8 = undefined;
    const path_z = rawname.bytesZ(&z, path) orelse return false;
    var st: c.struct_stat = undefined;
    return c.lstat(path_z.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

/// A file manager registered for `inode/directory` can still be handed
/// a FILE (drag onto the launcher, "Open With"). Browsing then starts
/// in the file's PARENT directory -- the start location cannot express
/// "and select this entry", so the file itself is dropped rather than
/// listed as a directory that isn't one. Only LOCAL specs are probed:
/// a remote host's file is that host's business, and stat'ing it here
/// would answer about the wrong machine.
pub fn parentIfFile(buf: []u8, spec: []const u8) []const u8 {
    const loc = paths.parseSpec(spec);
    if (loc.host != null) return spec;
    if (loc.path.len == 0 or loc.path[0] != '/') return spec;
    var z: [4096]u8 = undefined;
    const path_z = rawname.bytesZ(&z, loc.path) orelse return spec;
    var st: c.struct_stat = undefined;
    if (c.stat(path_z.ptr, &st) != 0) return spec;
    if ((st.st_mode & c.S_IFMT) == c.S_IFDIR) return spec;
    const slash = std.mem.lastIndexOfScalar(u8, loc.path, '/') orelse return spec;
    const parent = if (slash == 0) "/" else loc.path[0..slash];
    return paths.formatSpec(buf, null, parent);
}

/// `collect` as in /home/u; null when it is no files invocation.
fn testRequest(args: []const []const u8) !?Request {
    return collect(std.testing.allocator, args, "/home/u");
}

/// What `args` asks for has to be these locations, in this mode.
fn expectRequest(mode: Mode, specs: []const []const u8, args: []const []const u8) !void {
    const t = std.testing;
    var req = (try testRequest(args)).?;
    defer req.deinit();
    try t.expectEqual(mode, req.mode);
    try t.expectEqual(specs.len, req.specs.len);
    for (specs, req.specs) |want, got| try t.expectEqualStrings(want, got);
}

test "files entry: no files token" {
    try std.testing.expect(try testRequest(&.{ "sketerm", "--restore" }) == null);
    // argv[0] is never the subcommand.
    try std.testing.expect(try testRequest(&.{"files"}) == null);
}

test "normalizeArgAlloc does not truncate long file URIs" {
    const a = std.testing.allocator;
    const suffix = try a.alloc(u8, paths.SPEC_BUF_LEN + 64);
    defer a.free(suffix);
    @memset(suffix, 'x');
    const uri = try std.fmt.allocPrint(a, "file:///tmp/{s}%20end.png", .{suffix});
    defer a.free(uri);
    const normalized = try normalizeArgAlloc(a, uri);
    defer a.free(normalized);
    try std.testing.expect(std.mem.startsWith(u8, normalized, "local:/tmp/"));
    try std.testing.expect(std.mem.endsWith(u8, normalized, "x end.png"));
    try std.testing.expect(normalized.len > paths.SPEC_BUF_LEN);
}

test "resolveArgAlloc joins relative local paths onto cwd and keeps absolute, remote and URI specs" {
    const a = std.testing.allocator;
    const cases = [_]struct { arg: []const u8, cwd: ?[]const u8, want: []const u8 }{
        .{ .arg = "notes.txt", .cwd = "/home/u", .want = "local:/home/u/notes.txt" },
        .{ .arg = "notes.txt", .cwd = "/", .want = "local:/notes.txt" },
        .{ .arg = "notes.txt", .cwd = null, .want = "local:./notes.txt" },
        .{ .arg = "/etc/hosts", .cwd = "/home/u", .want = "local:/etc/hosts" },
        .{ .arg = "box:/srv/a", .cwd = "/home/u", .want = "box:/srv/a" },
        .{ .arg = "local:/tmp/b", .cwd = "/home/u", .want = "local:/tmp/b" },
        .{ .arg = "file:///tmp/a%20b", .cwd = "/home/u", .want = "local:/tmp/a b" },
        .{ .arg = "file://box/srv/c", .cwd = "/home/u", .want = "box:/srv/c" },
    };
    for (cases) |case| {
        const got = try resolveArgAlloc(a, case.arg, case.cwd);
        defer a.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "files entry: bare invocation defaults to the dedicated window" {
    try expectRequest(.window, &.{}, &.{ "sketerm", "files" });
}

test "files entry: mode flags and locations" {
    try expectRequest(.here, &.{}, &.{ "sketerm", "files", "--here" });
    try expectRequest(.tab, &.{"local:/srv"}, &.{ "sketerm", "files", "--tab", "/srv" });
    // A location before the flag reads the same way.
    try expectRequest(.here, &.{"udp:box:/var"}, &.{ "sketerm", "files", "udp:box:/var", "--here" });
    // --window is the explicit spelling of the default.
    try expectRequest(.window, &.{}, &.{ "sketerm", "files", "--window" });
}

test "files entry: every location is taken, in the order given" {
    try expectRequest(.window, &.{ "local:/srv", "box:/var", "local:/a b", "local:/home/u/c" }, &.{ "sketerm-files", "/srv", "box:/var", "file:///a%20b", "c" });
    // What belongs to another flag is no location.
    try expectRequest(.window, &.{ "local:/srv", "local:/var" }, &.{ "sketerm", "files", "/srv", "--config", "/etc/x.conf", "--no-save", "/var", "--layout", "y.json" });
}

test "files entry: a relative path is one of the folder it was typed in" {
    const t = std.testing;
    const saved = env.nonEmpty("HOME");
    const kept: ?[:0]u8 = if (saved) |home| try t.allocator.dupeSentinel(u8, home, 0) else null;
    defer {
        if (kept) |home| {
            _ = c.setenv("HOME", home.ptr, 1);
            t.allocator.free(home);
        } else _ = env.unset("HOME");
    }
    _ = c.setenv("HOME", "/home/me", 1);
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ ".", "/srv/a", "local:/srv/a" },
        .{ "./", "/srv/a", "local:/srv/a" },
        .{ "..", "/usr/lib", "local:/usr" },
        .{ "../..", "/usr/lib", "local:/" },
        .{ "../../../b", "/usr/lib", "local:/b" },
        .{ ".././/b/c/", "/usr/lib", "local:/usr/b/c" },
        .{ "sub/dir", "/srv/a", "local:/srv/a/sub/dir" },
        .{ ".hidden", "/", "local:/.hidden" },
        .{ ".", "/", "local:/" },
        // Bytes that are no text, in the folder and in the name.
        .{ "\xe9", "/caf\xe9", "local:/caf\u{FFFD}\u{E0169}/\u{FFFD}\u{E0169}" },

        // Home, and a folder that is called so.
        .{ "~", "/srv/a", "local:/home/me" },
        .{ "~/docs", "/srv/a", "local:/home/me/docs" },
        .{ "./~", "/srv/a", "local:/srv/a/~" },
        .{ "~docs", "/srv/a", "local:/srv/a/~docs" },

        // Another computer, and folders whose names read like one.
        .{ "box:", "/srv/a", "box:/" },
        .{ "box:/", "/srv/a", "box:/" },
        .{ "me@box:/var", "/srv/a", "me@box:/var" },
        .{ "tor:box:/var", "/srv/a", "tor:box:/var" },
        .{ "file://box/var", "/srv/a", "box:/var" },
        .{ "./box:", "/srv/a", "local:/srv/a/box:" },
        .{ "./box:/", "/srv/a", "local:/srv/a/box:" },
        .{ "a/box:/b", "/srv/a", "local:/srv/a/a/box:/b" },
        .{ "10:30", "/srv/a", "local:/srv/a/10:30" },
        .{ ".", "/srv/Notes:", "local:/srv/Notes:" },
    }) |case| {
        const got = try locationAlloc(t.allocator, case[0], case[1]);
        defer t.allocator.free(got);
        try t.expectEqualStrings(case[2], got);
        // And nobody reads it as something else after that.
        const colon = std.mem.indexOf(u8, got, ":/").?;
        const place = placeOf(got).?;
        try t.expectEqualStrings(got[0..colon], place.host orelse "local");
        const path = std.mem.trimEnd(u8, got[colon + 1 ..], "/");
        try t.expectEqualStrings(if (path.len == 0) "/" else path, place.path);
    }
    // The current folder was deleted: only a relative path needs it.
    try t.expectError(error.NoFolder, collect(t.allocator, &.{ "sketerm-files", "/srv", "a" }, null));
    var req = (try collect(t.allocator, &.{ "sketerm-files", "/srv", "~" }, null)).?;
    req.deinit();
}

test "files entry: the running program gets every location as this one reads it" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const typed = [_][]const u8{ "sketerm", "files", ".", "./caf\xe9", "box:/var", "box:/Notes:", "sock:/run/mux.sock:", "file:///a%20b", "--select=x", "--select=./x:", "--config", "x.conf", "--new-window" };
    const sent = [_][]const u8{ "sketerm", "files", "local:/srv/Notes:/", "local:/srv/Notes:/caf\xe9", "box:/var", "box:/Notes:/", "sock:/run/mux.sock:", "local:/a b", "--select=/srv/Notes:/x", "--select=/srv/Notes:/x:", "--config", "x.conf", "--new-window" };
    const argv = try forwarded(arena, &typed, "/srv/Notes:");
    try t.expectEqual(sent.len, argv.len);
    for (sent, argv) |want, got| try t.expectEqualStrings(want, std.mem.span(got.?));
    // The other end is somewhere else, and reads the same.
    var here = (try collect(t.allocator, &typed, "/srv/Notes:")).?;
    defer here.deinit();
    var there = (try collect(t.allocator, &sent, "/")).?;
    defer there.deinit();
    for (here.specs, there.specs) |want, got| try t.expectEqualStrings(want, got);
    try t.expectEqualStrings(here.reveal.?, there.reveal.?);
}

test "files entry: a folder joins the open window unless a window of its own is asked for" {
    const cases = [_]struct { args: []const []const u8, joins: bool }{
        .{ .args = &.{"sketerm-files"}, .joins = false },
        .{ .args = &.{ "sketerm-files", "--new-window" }, .joins = false },
        .{ .args = &.{ "sketerm-files", "/srv" }, .joins = true },
        .{ .args = &.{ "sketerm-files", "--new-window", "/srv" }, .joins = false },
        .{ .args = &.{ "sketerm", "files", "file:///srv/a%20b", "--select=file:///srv/a%20b/c" }, .joins = true },
    };
    for (cases) |case| {
        var req = (try testRequest(case.args)).?;
        defer req.deinit();
        try std.testing.expectEqual(case.joins, req.joins());
    }
}

test "files entry: a location without a computer is on this one" {
    try std.testing.expectEqual(@as(?[]const u8, null), placeOf("/srv/").?.host);
    try std.testing.expectEqualStrings("/srv", placeOf("/srv/").?.path);
    try std.testing.expectEqualStrings("/", placeOf("local:/").?.path);
    try std.testing.expectEqualStrings("box", placeOf("box:/var").?.host.?);
    try std.testing.expect(placeOf("photos") == null);
    try std.testing.expect(placeOf("") == null);
}

test "files entry: reveal target is independent of start directory" {
    var req = (try testRequest(&.{ "sketerm-files", "user@box:/photos", "--select=user@box:/photos/cat.jpg" })).?;
    defer req.deinit();
    try std.testing.expectEqualStrings("user@box:/photos", req.specs[0]);
    try std.testing.expectEqualStrings("user@box:/photos/cat.jpg", req.reveal.?);
}

test "files entry: a directory named files is a location, not a second subcommand" {
    try expectRequest(.window, &.{"local:/home/u/files"}, &.{ "sketerm", "files", "files" });
}

test "files entry: the first word says which program it is, and `files` after it is a name" {
    for ([_][]const []const u8{
        &.{ "sketerm", "edit", "files", "--line", "5" }, &.{ "sketerm", "view", "files" },     &.{ "sketerm", "web", "files" },
        &.{ "sketerm", "play", "files" },                &.{ "sketerm-editor", "files" },      &.{ "/usr/bin/sketerm-viewer", "files" },
        &.{ "sketerm-web", "files" },                    &.{ "sketerm", "--layout", "files" },
    }) |args| try std.testing.expect(try testRequest(args) == null);
    // An option in front of it is no word.
    try expectRequest(.window, &.{"local:/srv"}, &.{ "sketerm", "--no-save", "--config", "files", "files", "/srv" });
}

test "files entry: a folder has one spelling" {
    const t = std.testing;
    const td = pathz.TempDir.make("spelling") orelse return error.SkipZigTest;
    defer td.remove();
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "one", "one/deep", "two" }) |name|
        try t.expectEqual(@as(c_int, 0), c.mkdir(try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ td.path(), name }, 0), 0o700));
    try t.expectEqual(@as(c_int, 0), c.symlink("one/deep", try std.fmt.allocPrintSentinel(arena, "{s}/link", .{td.path()}, 0)));
    for ([_][2][]const u8{
        .{ "one/../two", "two" },
        .{ "one/deep/../../two/", "two" },
        .{ "./one//deep/.", "one/deep" },
        .{ "two/../../two", "../two" },
        // The folder above a link is not the one that the link is in.
        .{ "link/../two", "link/../two" },
        .{ "link/../../two", "link/../../two" },
        // Nobody can say what is above a folder that is not there.
        .{ "nosuch/../two", "nosuch/../two" },
    }) |case| {
        const want = if (std.mem.startsWith(u8, case[1], "../"))
            try std.fmt.allocPrint(arena, "local:{s}/{s}", .{ std.fs.path.dirname(td.path()).?, case[1]["../".len..] })
        else
            try std.fmt.allocPrint(arena, "local:{s}/{s}", .{ td.path(), case[1] });
        try t.expectEqualStrings(want, try locationAlloc(arena, case[0], td.path()));
        // The same with the folder in front, or as an address.
        for ([_][]const u8{ "", "local:", "file://" }) |front|
            try t.expectEqualStrings(want, try locationAlloc(arena, try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ front, td.path(), case[0] }), "/"));
    }
    // Only that computer knows its links.
    try t.expectEqualStrings("box:/srv/a/../b", try locationAlloc(arena, "box://srv/./a/../b/", "/"));
}

test "files entry: a computer named by its socket" {
    try expectRequest(.window, &.{"sock:/run/mux.sock:/"}, &.{ "sketerm", "files", "sock:/run/mux.sock:" });
    try expectRequest(.window, &.{"sock:/run/mux.sock:/srv"}, &.{ "sketerm", "files", "sock:/run/mux.sock:/srv" });
    try std.testing.expectEqualStrings("sock:/run/mux.sock", placeOf("sock:/run/mux.sock:/").?.host.?);
    try std.testing.expectEqualStrings("/", placeOf("sock:/run/mux.sock:/").?.path);
}

test "files entry: the sketerm-files binary name IS the subcommand" {
    try expectRequest(.window, &.{}, &.{"/usr/bin/sketerm-files"});
    try expectRequest(.window, &.{"local:/srv"}, &.{ "sketerm-files", "/srv" });
    // A dir named "files" after the binary name is a location, never a
    // second subcommand token.
    try expectRequest(.window, &.{"local:/home/u/files"}, &.{ "sketerm-files", "files" });

    // Only the exact basename counts.
    try std.testing.expect(try testRequest(&.{"/usr/bin/sketerm-files-extra"}) == null);
    try std.testing.expect(try testRequest(&.{"sketerm"}) == null);
}

test "files entry: help wins over the mode" {
    var req = (try testRequest(&.{ "sketerm", "files", "--here", "--help" })).?;
    defer req.deinit();
    try std.testing.expect(req.help);
}

test "files entry: unknown flags are left for the caller" {
    try expectRequest(.window, &.{}, &.{ "sketerm", "files", "--no-save" });
}

test "files entry: startSpec host-qualifies a pane cwd" {
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    try std.testing.expect(startSpec(&buf, null, null) == null);
    try std.testing.expect(startSpec(&buf, null, "") == null);
    try std.testing.expectEqualStrings("dalaran:/", startSpec(&buf, "dalaran", null).?);
    try std.testing.expectEqualStrings("dalaran:/", startSpec(&buf, "dalaran", "").?);

    // Local: "local:" prefix so a round trip never picks up the
    // browser tab's current host.
    const local = startSpec(&buf, null, "/home/me").?;
    try std.testing.expectEqualStrings("local:/home/me", local);
    const local_loc = paths.parseSpec(local);
    try std.testing.expect(local_loc.host == null);
    try std.testing.expect(!local_loc.current_host);
    try std.testing.expectEqualStrings("/home/me", local_loc.path);

    // SSH host.
    const ssh = startSpec(&buf, "me@box", "/srv/app").?;
    try std.testing.expectEqualStrings("me@box:/srv/app", ssh);
    const ssh_loc = paths.parseSpec(ssh);
    try std.testing.expectEqualStrings("me@box", ssh_loc.host.?);
    try std.testing.expectEqualStrings("/srv/app", ssh_loc.path);

    // UDP transport prefix survives the round trip (the ':' inside the
    // host must not split the spec).
    const udp = startSpec(&buf, "udp:box", "/var/log").?;
    try std.testing.expectEqualStrings("udp:box:/var/log", udp);
    const udp_loc = paths.parseSpec(udp);
    try std.testing.expectEqualStrings("udp:box", udp_loc.host.?);
    try std.testing.expectEqualStrings("/var/log", udp_loc.path);
}

test "files entry: file:// URIs decode to local specs" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "file:///tmp", "local:/tmp" },
        // Percent escapes, including a literal '%'.
        .{ "file:///tmp/my%20dir", "local:/tmp/my dir" },
        .{ "file:///tmp/100%25", "local:/tmp/100%" },
        // A malformed escape is kept verbatim rather than dropped.
        .{ "file:///tmp/50%zz", "local:/tmp/50%zz" },
        // localhost authority is still this machine; scheme case is free.
        .{ "file://localhost/etc", "local:/etc" },
        .{ "FILE:///etc", "local:/etc" },
        // Any other authority is a host in our own spec convention.
        .{ "file://box/srv", "box:/srv" },
        // Non-URI arguments pass through untouched.
        .{ "/tmp", "/tmp" },
        .{ "me@box:/srv", "me@box:/srv" },
        // No path at all: nothing to decode, leave it to parseSpec.
        .{ "file://", "file://" },
        // Bytes that are no text, plain and escaped.
        .{ "/tmp/caf\xe9", "/tmp/caf\u{FFFD}\u{E0169}" },
        .{ "file:///tmp/caf%E9", "local:/tmp/caf\u{FFFD}\u{E0169}" },
    }) |case| {
        const got = try normalizeArgAlloc(t.allocator, case[0]);
        defer t.allocator.free(got);
        try t.expectEqualStrings(case[1], got);
    }
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    try t.expectEqualStrings("local:/tmp/caf\u{FFFD}\u{E0169}", startSpec(&buf, null, "/tmp/caf\xe9").?);
}

test "files entry: a file argument starts in its parent directory" {
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;

    // Directories and missing paths are left alone.
    try std.testing.expectEqualStrings("local:/tmp", parentIfFile(&buf, "local:/tmp"));
    try std.testing.expectEqualStrings("/tmp/nope-does-not-exist", parentIfFile(&buf, "/tmp/nope-does-not-exist"));
    // A remote spec is never stat'ed locally.
    try std.testing.expectEqualStrings("box:/etc/hosts", parentIfFile(&buf, "box:/etc/hosts"));

    // A real regular file resolves to its directory.
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&name_buf, "/tmp/sketerm-entry-test-{d}", .{c.getpid()}, 0);
    const f = c.fopen(name.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(f);
    defer _ = c.unlink(name.ptr);
    try std.testing.expectEqualStrings("local:/tmp", parentIfFile(&buf, name));

    // A name that is no text, in the form that windows use.
    var raw_buf: [128]u8 = undefined;
    const raw_name = try std.fmt.bufPrintSentinel(&raw_buf, "/tmp/sketerm entry \xe9 {d}", .{c.getpid()}, 0);
    const f2 = c.fopen(raw_name.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(f2);
    defer _ = c.unlink(raw_name.ptr);
    const text = try normalizeArgAlloc(std.testing.allocator, raw_name);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("local:/tmp", parentIfFile(&buf, text));
}
