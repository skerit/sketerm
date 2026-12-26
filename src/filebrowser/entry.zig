//! GTK-free half of the `sketerm files` entry point: which window the
//! browser opens in, and how a command-line location argument becomes
//! a browser spec. main.zig owns the GApplication side, window.zig the
//! widgets.
//!
//! It is also the one way in for a file name from outside: an argument, a
//! command on the control socket and the folder a shell reports hold the bytes
//! of the file, and `normalizeArgAlloc`, `resolveArgAlloc` and `startSpec` give
//! the text that windows use (`util/rawname.zig`). What a window already holds
//! must not come through here again: `ui/siblingapp.zig` is the way out.

const std = @import("std");
const rawname = @import("../util/rawname.zig");
const c = @import("../c.zig").c;
const paths = @import("paths.zig");
const percent = @import("../util/percent.zig");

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

pub const Request = struct {
    mode: Mode = .window,
    /// Explicit start location (path, spec or file:// URI); null =
    /// derive it from the invoking pane.
    spec: ?[]const u8 = null,
    /// Host-qualified file to select after the parent directory streams in.
    reveal: ?[]const u8 = null,
    /// `--new-window`: a window of its own, also while one is open that
    /// the folder would otherwise become a tab of.
    new_window: bool = false,
    /// `--help` / `-h` after the subcommand: print the usage text and
    /// do nothing else, whatever the mode says.
    help: bool = false,
};

/// A request with texts of its own, kept until there is a window for it.
pub const Owned = struct {
    allocator: std.mem.Allocator,
    spec: ?[]u8 = null,
    reveal: ?[]u8 = null,
    new_window: bool = false,

    /// `req`'s locations came from outside: they become text here.
    pub fn of(allocator: std.mem.Allocator, req: Request) Owned {
        return .{
            .allocator = allocator,
            .spec = if (req.spec) |s| normalizeArgAlloc(allocator, s) catch null else null,
            .reveal = if (req.reveal) |s| normalizeArgAlloc(allocator, s) catch null else null,
            .new_window = req.new_window,
        };
    }

    pub fn deinit(self: *Owned) void {
        if (self.spec) |s| self.allocator.free(s);
        if (self.reveal) |s| self.allocator.free(s);
        self.* = undefined;
    }

    /// Whether it goes to the window that is open. Without a folder it is
    /// the launcher that was clicked, which asks for another window.
    pub fn joins(self: *const Owned) bool {
        return self.spec != null and !self.new_window;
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

/// Parse a `sketerm files ...` invocation out of a full argv (argv[0]
/// included). Returns null when this is not a files invocation. Tokens
/// we do not recognise are left for the caller's own flag loop, so
/// `sketerm files --no-save` still reaches --no-save.
pub fn parse(args: []const []const u8) ?Request {
    var req: Request = .{};
    var found = false;
    for (args, 0..) |a, i| {
        if (!found) {
            // argv[0] is the program name; a later bare `files` opens
            // the subcommand, so a directory named "files" can still be
            // passed as the spec after it. A binary NAMED sketerm-files
            // is the subcommand itself: the distinct executable exists
            // so taskbars that match windows by process cannot merge
            // the file manager with the terminal.
            if (i == 0 and invokedAsFiles(a)) {
                found = true;
            } else if (i > 0 and std.mem.eql(u8, a, "files")) {
                found = true;
            }
            continue;
        }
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
        } else if (std.mem.startsWith(u8, a, "--select=")) {
            const value = a["--select=".len..];
            if (value.len > 0) req.reveal = value;
        } else if (req.spec == null and a.len > 0 and a[0] != '-') {
            req.spec = a;
        }
    }
    if (!found) return null;
    return req;
}

/// True when argv[0] names the dedicated file-manager binary.
fn invokedAsFiles(argv0: []const u8) bool {
    const base = if (std.mem.lastIndexOfScalar(u8, argv0, '/')) |s|
        argv0[s + 1 ..]
    else
        argv0;
    return std.mem.eql(u8, base, "sketerm-files");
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

test "files entry: no files token" {
    try std.testing.expect(parse(&.{ "sketerm", "--restore" }) == null);
    // argv[0] is never the subcommand.
    try std.testing.expect(parse(&.{"files"}) == null);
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
    const req = parse(&.{ "sketerm", "files" }).?;
    try std.testing.expectEqual(Mode.window, req.mode);
    try std.testing.expect(req.spec == null);
    try std.testing.expect(!req.help);
}

test "files entry: mode flags and spec" {
    const here = parse(&.{ "sketerm", "files", "--here" }).?;
    try std.testing.expectEqual(Mode.here, here.mode);

    const tab = parse(&.{ "sketerm", "files", "--tab", "/srv" }).?;
    try std.testing.expectEqual(Mode.tab, tab.mode);
    try std.testing.expectEqualStrings("/srv", tab.spec.?);

    // Spec before the flag parses the same way.
    const both = parse(&.{ "sketerm", "files", "udp:box:/var", "--here" }).?;
    try std.testing.expectEqual(Mode.here, both.mode);
    try std.testing.expectEqualStrings("udp:box:/var", both.spec.?);

    // --window is the explicit spelling of the default.
    try std.testing.expectEqual(Mode.window, parse(&.{ "sketerm", "files", "--window" }).?.mode);
}

test "files entry: a folder joins the open window unless a window of its own is asked for" {
    const a = std.testing.allocator;
    const cases = [_]struct { args: []const []const u8, joins: bool }{
        .{ .args = &.{"sketerm-files"}, .joins = false },
        .{ .args = &.{ "sketerm-files", "--new-window" }, .joins = false },
        .{ .args = &.{ "sketerm-files", "/srv" }, .joins = true },
        .{ .args = &.{ "sketerm-files", "--new-window", "/srv" }, .joins = false },
        .{ .args = &.{ "sketerm", "files", "file:///srv/a%20b", "--select=file:///srv/a%20b/c" }, .joins = true },
    };
    for (cases) |case| {
        var owned: Owned = .of(a, parse(case.args).?);
        defer owned.deinit();
        try std.testing.expectEqual(case.joins, owned.joins());
    }
    var owned: Owned = .of(a, parse(cases[4].args).?);
    defer owned.deinit();
    try std.testing.expectEqualStrings("local:/srv/a b", owned.spec.?);
    try std.testing.expectEqualStrings("local:/srv/a b/c", owned.reveal.?);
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
    const req = parse(&.{ "sketerm-files", "user@box:/photos", "--select=user@box:/photos/cat.jpg" }).?;
    try std.testing.expectEqualStrings("user@box:/photos", req.spec.?);
    try std.testing.expectEqualStrings("user@box:/photos/cat.jpg", req.reveal.?);
}

test "files entry: a directory named files is a spec, not a second subcommand" {
    const req = parse(&.{ "sketerm", "files", "files" }).?;
    try std.testing.expectEqualStrings("files", req.spec.?);
}

test "files entry: the sketerm-files binary name IS the subcommand" {
    const bare = parse(&.{"/usr/bin/sketerm-files"}).?;
    try std.testing.expectEqual(Mode.window, bare.mode);
    try std.testing.expect(bare.spec == null);

    const spec = parse(&.{ "sketerm-files", "/srv" }).?;
    try std.testing.expectEqualStrings("/srv", spec.spec.?);

    // A dir named "files" after the binary name is a spec, never a
    // second subcommand token.
    const dir = parse(&.{ "sketerm-files", "files" }).?;
    try std.testing.expectEqualStrings("files", dir.spec.?);

    // Only the exact basename counts.
    try std.testing.expect(parse(&.{"/usr/bin/sketerm-files-extra"}) == null);
    try std.testing.expect(parse(&.{"sketerm"}) == null);
}

test "files entry: help wins over the mode" {
    const req = parse(&.{ "sketerm", "files", "--here", "--help" }).?;
    try std.testing.expect(req.help);
}

test "files entry: unknown flags are left for the caller" {
    const req = parse(&.{ "sketerm", "files", "--no-save" }).?;
    try std.testing.expect(req.spec == null);
    try std.testing.expectEqual(Mode.window, req.mode);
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
