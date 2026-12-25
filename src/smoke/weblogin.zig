//! smoke-e2e stage: Alt+Shift+U fills in the login form of a page with what a
//! KeePassXC has for it, and the menu of a field cuts and pastes.
//!
//! The KeePassXC is a thread of the rig, listening in the GUI's own runtime
//! folder. It names the browser once, has one login the first time and two
//! the second, which come up as a menu.

const std = @import("std");
const appdrive = @import("../ipc/appdrive.zig");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const patience = @import("patience.zig");
const keepassxc = @import("../web/keepassxc.zig");
const platform = @import("../util/platform.zig");
const sockpath = @import("../mux/sockpath.zig");
const webkeys = @import("webkeys.zig");

/// Its title is what is in the search field, the name and the password. The
/// name field is slow to take a key, as a script on a real site can be. The
/// search field is the lower part of the page.
pub const PAGE = "<html><head><title>-</title></head><body><form><input id=q name=q style='position:fixed;left:0;bottom:0;width:100%;height:40%'></form>" ++
    "<form><input id=u name=user autocomplete=username><a href=x>Forgot it?</a><input id=p type=password></form><script>" ++
    "function say(){document.title=[q.value,u.value,p.value].join('|')+location.pathname}" ++
    "u.oninput=()=>{const until=performance.now()+30;while(performance.now()<until);};document.oninput=say;say();q.focus()</script></body></html>";

const ONE = "{\"success\":\"true\",\"entries\":[{\"login\":\"jo@example.org\",\"password\":\"geheim-\\u00e4 1\"}]}";
const TWO = "{\"success\":\"true\",\"entries\":[{\"login\":\"kim\",\"password\":\"k1\"},{\"login\":\"lee\",\"password\":\"l2\"}]}";

const FakeKeepassxc = struct {
    fd: c_int = -1,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Times it was asked for a name, and for logins.
    named: std.atomic.Value(u32) = .init(0),
    asked: std.atomic.Value(u32) = .init(0),

    fn start(self: *FakeKeepassxc, rt: []const u8) !void {
        var buf: [256:0]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ rt, keepassxc.SOCKETS[1] }, 0);
        var addr: c.struct_sockaddr_un = undefined;
        try sockpath.fillSockaddrUn(&addr, path);
        _ = c.unlink(path.ptr);
        self.fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
        if (self.fd < 0) return error.Socket;
        if (c.bind(self.fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0 or c.listen(self.fd, 4) != 0) return error.Bind;
        self.thread = try .spawn(.{}, serve, .{self});
    }

    fn stop(self: *FakeKeepassxc) void {
        self.stopping.store(true, .release);
        if (self.thread) |thread| thread.join();
        if (self.fd >= 0) _ = c.close(self.fd);
    }

    fn ready(self: *FakeKeepassxc, fd: c_int) bool {
        while (!self.stopping.load(.acquire)) {
            var pfd: c.struct_pollfd = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(&pfd, 1, 100) > 0) return true;
        }
        return false;
    }

    fn serve(self: *FakeKeepassxc) void {
        while (self.ready(self.fd)) {
            const fd = c.accept(self.fd, null, null);
            if (fd < 0) continue;
            defer _ = c.close(fd);
            self.talk(fd) catch |err| std.debug.print("smoke-e2e web login: the KeePassXC of the rig: {s}\n", .{@errorName(err)});
        }
    }

    fn talk(self: *FakeKeepassxc, fd: c_int) !void {
        var host: keepassxc.FakeHost = .{ .arena = .init(std.heap.page_allocator) };
        defer host.arena.deinit();
        var buf: [8192]u8 = undefined;
        while (self.ready(fd)) {
            const n = c.recv(fd, &buf, buf.len, 0);
            if (n <= 0) return;
            _ = try host.hear(buf[0..@intCast(n)]);
            const is = struct {
                fn is(h: *const keepassxc.FakeHost, action: []const u8) bool {
                    return std.mem.eql(u8, h.action, action);
                }
            }.is;
            const bytes = if (is(&host, "change-public-keys"))
                try host.sayKeys()
            else if (is(&host, "get-logins"))
                try host.say(if (self.asked.fetchAdd(1, .acq_rel) == 0) ONE else TWO)
            else blk: {
                if (is(&host, "associate")) _ = self.named.fetchAdd(1, .acq_rel);
                break :blk try host.say("{\"success\":\"true\",\"id\":\"rig\"}");
            };
            if (c.send(fd, bytes.ptr, bytes.len, c.MSG_NOSIGNAL) != bytes.len) return error.Send;
        }
    }
};

pub fn run(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, sock: [:0]const u8, rt: []const u8) ?[]const u8 {
    var fake: FakeKeepassxc = .{};
    defer fake.stop();
    fake.start(rt) catch return "the KeePassXC of the rig did not start";
    var rig: webkeys.Rig = .{ .arena = .init(allocator), .app = app, .sock = sock, .win = win };
    defer rig.arena.deinit();
    if (rig.wait(1, "/one", 1) == null) return "the page with the login form never had the keyboard";

    rig.press("alt+shift+u");
    if (!title(&rig, &.{"|jo@example.org|geheim-\u{e4} 1/one"})) return "the login did not go into the form as it is";
    rig.press("alt+shift+u");
    const shown_by = clock.nowMs() + patience.wait(10_000);
    while (!hasPopup(app)) : (rig.pump(100)) {
        if (clock.nowMs() >= shown_by) return "two logins did not come up as a menu";
    }
    rig.pump(300);
    rig.press("Down");
    rig.press("Enter");
    if (!title(&rig, &.{ "|kim|k1/one", "|lee|l2/one" })) return "the login picked from the menu did not replace the first";
    if (fake.named.load(.acquire) != 1) return "KeePassXC was asked for a name more than once";

    // The first row of a field's menu that can act is Cut with a selection
    // and Paste without one.
    rig.clickAt(50, 80, 1);
    app.typeText(win, "otter") catch return "typing into the search field failed";
    if (!title(&rig, &.{ "otter|kim|k1/one", "otter|lee|l2/one" })) return "typing did not reach the search field";
    rig.press("ctrl+a");
    if (firstOfMenu(&rig)) |why| return why;
    if (!title(&rig, &.{ "|kim|k1/one", "|lee|l2/one" })) return "Cut in the menu of a field did not empty it";
    if (firstOfMenu(&rig)) |why| return why;
    if (!title(&rig, &.{ "otter|kim|k1/one", "otter|lee|l2/one" })) return "Paste in the menu of a field did not bring the text back";
    return null;
}

/// Right-click the search field and take the first row of its menu.
fn firstOfMenu(rig: *webkeys.Rig) ?[]const u8 {
    rig.clickAt(50, 80, 3);
    const shown_by = clock.nowMs() + patience.wait(10_000);
    while (!hasPopup(rig.app)) : (rig.pump(100)) {
        if (clock.nowMs() >= shown_by) return "a right click on a field opened no menu";
    }
    rig.pump(300);
    rig.press("Enter");
    return null;
}

fn hasPopup(app: *appdrive.App) bool {
    for (app.windows.items) |w| if (w.popup and w.frames > 0) return true;
    return false;
}

fn title(rig: *webkeys.Rig, wanted: []const []const u8) bool {
    const deadline = clock.nowMs() + patience.wait(10_000);
    while (clock.nowMs() < deadline) : (rig.pump(150)) {
        for (rig.rows()) |row| for (wanted) |want| if (std.mem.eql(u8, row.title, want)) return true;
    }
    for (rig.rows()) |row| std.debug.print("smoke-e2e web login: the page has '{s}'\n", .{row.title});
    return false;
}
