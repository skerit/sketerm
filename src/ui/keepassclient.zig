//! The GUI's half of `web/keepassxc.zig`: the socket of a running KeePassXC,
//! watched on the main loop, and the file that keeps the name its user gave
//! this browser.
//!
//! One question at a time: a new one drops the one before. The answer names
//! the view it was asked for, which may be gone by then. KeePassXC has a name
//! for a browser per database, and we remember the last.

const std = @import("std");
const c = @import("../c.zig").c;
const atomicwrite = @import("../util/atomicwrite.zig");
const keepassxc = @import("../web/keepassxc.zig");
const platform = @import("../util/platform.zig");
const profile = @import("../util/profile.zig");
const readfile = @import("../util/readfile.zig");

/// Long enough to unlock a database and to think of a name.
const TIMEOUT_MS = 3 * 60 * 1000;

pub const Answer = union(enum) {
    /// It asks its user to name this browser; the logins come after it.
    naming,
    /// Its database is locked; the logins come once it is open.
    locked,
    none,
    refused,
    failed,
    /// Borrowed for the call.
    logins: []const keepassxc.Login,
    /// The one-time code, borrowed too.
    code: []const u8,
    saved,
    already,
    not_saved,
};

pub const Reply = *const fn (view: u32, url: []const u8, answer: Answer) void;

const Question = struct {
    gpa: std.mem.Allocator,
    fd: c_int,
    watch: c.guint = 0,
    timer: c.guint = 0,
    session: keepassxc.Session,
    view: u32,
    reply: Reply,

    fn destroy(self: *Question) void {
        if (self.watch != 0) _ = c.g_source_remove(self.watch);
        if (self.timer != 0) _ = c.g_source_remove(self.timer);
        _ = c.close(self.fd);
        self.session.deinit();
        self.gpa.destroy(self);
    }

    fn receive(self: *Question) !void {
        var buf: [16 * 1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        while (true) {
            const n = c.recv(self.fd, &buf, buf.len, c.MSG_DONTWAIT);
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err == .INTR) continue;
                return if (err == .AGAIN) {} else error.Closed;
            }
            if (n == 0) return error.Closed;
            try self.session.receive(buf[0..@intCast(n)]);
        }
    }

    /// A question is a few hundred bytes, which a socket takes whole.
    fn send(self: *Question) !void {
        const out = &self.session.out;
        if (out.items.len == 0) return;
        const n = c.send(self.fd, out.items.ptr, out.items.len, c.MSG_DONTWAIT | c.MSG_NOSIGNAL);
        if (n != out.items.len) return error.Closed;
        out.clearRetainingCapacity();
    }

    /// @return the last word on the question, null while there is more to come.
    fn step(self: *Question) !?Answer {
        while (try self.session.next()) |event| switch (event) {
            .naming => self.reply(self.view, self.session.url, .naming),
            .locked => self.reply(self.view, self.session.url, .locked),
            .named => |known| save(self.gpa, known) catch |err|
                std.debug.print("sketerm: the name KeePassXC knows this browser by is not kept: {s}\n", .{@errorName(err)}),
            .logins => |logins| return .{ .logins = logins },
            .code => |code| return .{ .code = code },
            .saved => return .saved,
            .already => return .already,
            .not_saved => return .not_saved,
            .none => return .none,
            .refused => return .refused,
            .broken => return .failed,
        };
        try self.send();
        return null;
    }
};

var asked: ?*Question = null;

/// Ask KeePassXC something about a page. The logins asked for again are the
/// question already open: KeePassXC shows one window at a time, and a second
/// question behind it is never answered.
/// @return false when none is running, or its browser integration is off.
pub fn ask(gpa: std.mem.Allocator, view: u32, url: []const u8, want: keepassxc.Want, reply: Reply) bool {
    if (asked) |q| if (want == .logins and q.session.want == .logins and q.view == view and std.mem.eql(u8, q.session.url, url)) return true;
    const fd = connect() orelse return false;
    const known = load(gpa) catch null;
    defer if (known) |k| k.deinit();
    start(gpa, fd, view, url, want, if (known) |k| k.value else null, reply) catch return false;
    return true;
}

/// Whether one is there to ask.
pub fn running() bool {
    _ = c.close(connect() orelse return false);
    return true;
}

fn connect() ?c_int {
    return for (keepassxc.SOCKETS) |name| {
        if (dial(name)) |fd| break fd;
    } else null;
}

/// Takes `fd`, also when it fails.
fn start(gpa: std.mem.Allocator, fd: c_int, view: u32, url: []const u8, want: keepassxc.Want, known: ?keepassxc.Association, reply: Reply) !void {
    errdefer _ = c.close(fd);
    var seed: keepassxc.Seed = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&seed));
    if (c.getentropy(&seed, @sizeOf(keepassxc.Seed)) != 0) return error.NoEntropy;
    const self = try gpa.create(Question);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .fd = fd, .session = try .init(gpa, url, want, known, seed), .view = view, .reply = reply };
    errdefer self.session.deinit();
    try self.send();
    cancel();
    asked = self;
    self.watch = c.g_unix_fd_add(fd, c.G_IO_IN | c.G_IO_HUP | c.G_IO_ERR, @ptrCast(&onReadable), null);
    self.timer = c.g_timeout_add(TIMEOUT_MS, @ptrCast(&onTimeout), null);
}

fn cancel() void {
    const self = asked orelse return;
    asked = null;
    self.destroy();
}

fn onReadable(_: c_int, _: c.GIOCondition, _: ?*anyopaque) callconv(.c) c.gboolean {
    const self = asked orelse return 0;
    const answer = heard(self) catch .failed;
    const last = answer orelse return 1;
    // This source ends by the return value.
    self.watch = 0;
    asked = null;
    defer self.destroy();
    self.reply(self.view, self.session.url, last);
    return 0;
}

fn heard(self: *Question) !?Answer {
    // What came before the end counts: KeePassXC may answer and close.
    const received = self.receive();
    if (try self.step()) |answer| return answer;
    try received;
    return null;
}

fn onTimeout(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (asked) |self| self.timer = 0;
    cancel();
    return 0;
}

fn dial(name: []const u8) ?c_int {
    var buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ platform.runtimeDir(), name }) catch return null;
    var addr: c.struct_sockaddr_un = undefined;
    @import("../mux/sockpath.zig").fillSockaddrUn(&addr, path) catch return null;
    const fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return null;
    // One that hangs with a full queue must not hang us.
    _ = c.fcntl(fd, c.F_SETFL, c.fcntl(fd, c.F_GETFL, @as(c_int, 0)) | c.O_NONBLOCK);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) == 0) return fd;
    _ = c.close(fd);
    return null;
}

/// Whoever reads this file can ask KeePassXC like we do.
fn save(gpa: std.mem.Allocator, known: keepassxc.Association) !void {
    const path = try filePath(gpa);
    defer gpa.free(path);
    const bytes = try std.json.Stringify.valueAlloc(gpa, known, .{});
    defer gpa.free(bytes);
    try @import("../util/pathz.zig").makeParentDirs(path);
    try atomicwrite.writeFileExact(path, bytes, 0o600);
}

fn load(gpa: std.mem.Allocator) !std.json.Parsed(keepassxc.Association) {
    const path = try filePath(gpa);
    defer gpa.free(path);
    const bytes = (try readfile.sized(gpa, path, 4096)) orelse return error.BadFile;
    defer gpa.free(bytes);
    return std.json.parseFromSlice(keepassxc.Association, gpa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

fn filePath(gpa: std.mem.Allocator) ![]u8 {
    if (profile.getenv("XDG_STATE_HOME")) |dir| return std.fmt.allocPrint(gpa, "{s}/sketerm/keepassxc.json", .{dir});
    const home = profile.getenv("HOME") orelse return error.NoHome;
    return std.fmt.allocPrint(gpa, "{s}/.local/state/sketerm/keepassxc.json", .{home});
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

var test_said: [8]u8 = undefined;
var test_n: usize = 0;

fn testReply(view: u32, url: []const u8, answer: Answer) void {
    std.debug.assert(view == 7 and std.mem.eql(u8, url, "https://example.org/"));
    test_said[test_n] = switch (answer) {
        .logins => |l| l[0].login[0],
        else => @tagName(answer)[0],
    };
    test_n += 1;
}

/// KeePassXC's turn: read one question and answer it.
fn testTurn(host: *keepassxc.FakeHost, fd: c_int, answer: ?[]const u8) !void {
    var buf: [4096]u8 = undefined;
    const n = c.recv(fd, &buf, buf.len, 0);
    try t.expect(n > 0);
    _ = try host.hear(buf[0..@intCast(n)]);
    const bytes = if (answer) |text| try host.say(text) else try host.sayKeys();
    try t.expectEqual(@as(isize, @intCast(bytes.len)), c.send(fd, bytes.ptr, bytes.len, 0));
    const said = test_n;
    while (c.g_main_context_iteration(null, 0) != 0 and test_n == said) {}
}

test "keepassclient: a login comes over the socket, and an end without one is told" {
    test_n = 0;
    for ([_]bool{ true, false }) |answers| {
        var pair: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&pair));
        var host: keepassxc.FakeHost = .{ .arena = .init(t.allocator) };
        defer host.arena.deinit();
        try start(t.allocator, pair[0], 7, "https://example.org/", .logins, .{ .id = "laptop", .key = "abc" }, &testReply);
        try testTurn(&host, pair[1], null);
        try testTurn(&host, pair[1], "{\"success\":\"true\",\"id\":\"laptop\"}");
        if (answers) try testTurn(&host, pair[1], "{\"success\":\"true\",\"entries\":[{\"login\":\"jo\",\"password\":\"p\"}]}");
        _ = c.close(pair[1]);
        while (c.g_main_context_iteration(null, 0) != 0) {}
        try t.expect(asked == null);
    }
    try t.expectEqualStrings("jf", test_said[0..test_n]);
}
