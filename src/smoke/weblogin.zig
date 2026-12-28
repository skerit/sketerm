//! smoke-e2e stage: Alt+Shift+U fills in the login form of a page with what a
//! KeePassXC has for it, and the one-time code the next page asks for; a login
//! typed by hand is offered to it; and the menu of a field cuts and pastes.
//!
//! The KeePassXC is a thread of the rig, listening in the GUI's own runtime
//! folder. It names the browser once, has one login the first time, two the
//! second, which come up as a menu, and from then on one with a code.

const std = @import("std");
const appdrive = @import("../ipc/appdrive.zig");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");
const patience = @import("patience.zig");
const keepassxc = @import("../web/keepassxc.zig");
const platform = @import("../util/platform.zig");
const sockpath = @import("../mux/sockpath.zig");
const ctlsock = @import("ctlsock.zig");
const rigwin = @import("rigwin.zig");
const webkeys = @import("webkeys.zig");

/// Its title is what is in the search field, the name and the password. The
/// name field is slow to take a key, as a script on a real site can be. The
/// search field is the lower part of the page. The form leads to /code, where
/// only a code is asked.
pub const PAGE = "<html><head><title>-</title></head><body><form><input id=q name=q style='position:fixed;left:0;bottom:0;width:100%;height:40%'></form>" ++
    "<form action=/code><input id=u name=user autocomplete=username><a href=x>Forgot it?</a><input id=p type=password><button>In</button></form><script>" ++
    "function say(){document.title=[q.value,u.value,p.value].join('|')+location.pathname}" ++
    "u.oninput=()=>{const until=performance.now()+30;while(performance.now()<until);};document.oninput=say;say();q.focus();" ++
    "if(location.pathname=='/code'){document.body.innerHTML='<input id=k name=otp autocomplete=one-time-code>';(document.oninput=()=>document.title=k.value+'/code')()}</script></body></html>";

const ONE = "{\"success\":\"true\",\"entries\":[{\"login\":\"jo@example.org\",\"password\":\"geheim-\\u00e4 1\"}]}";
const CODE = "{\"success\":\"true\",\"entries\":[{\"login\":\"max\",\"password\":\"m\",\"uuid\":\"aa11\",\"totp\":\"111111\"}]}";
const TWO = "{\"success\":\"true\",\"entries\":[{\"login\":\"kim\",\"password\":\"k1\"},{\"login\":\"lee\",\"password\":\"l2\"}]}";

const FakeKeepassxc = struct {
    fd: c_int = -1,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Times it was asked for a name, and for logins.
    named: std.atomic.Value(u32) = .init(0),
    asked: std.atomic.Value(u32) = .init(0),
    /// The login it was told to keep, "LOGIN PASSWORD UUID"; read once `kept` is set.
    login: [128]u8 = undefined,
    login_len: usize = 0,
    kept: std.atomic.Value(bool) = .init(false),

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
            const question = try host.hear(buf[0..@intCast(n)]);
            const is = struct {
                fn is(h: *const keepassxc.FakeHost, action: []const u8) bool {
                    return std.mem.eql(u8, h.action, action);
                }
            }.is;
            const bytes = if (is(&host, "change-public-keys"))
                try host.sayKeys()
            else if (is(&host, "get-logins"))
                try host.say(switch (self.asked.fetchAdd(1, .acq_rel)) {
                    0 => ONE,
                    1 => TWO,
                    else => CODE,
                })
            else if (is(&host, "get-totp"))
                try host.say(if (std.mem.indexOf(u8, question, "\"aa11\"") != null) "{\"success\":\"true\",\"totp\":\"246810\"}" else "{\"success\":\"true\",\"totp\":\"\"}")
            else if (is(&host, "set-login")) blk: {
                const Kept = struct { login: []const u8, password: []const u8, uuid: []const u8 };
                const kept = try std.json.parseFromSliceLeaky(Kept, host.arena.allocator(), question, .{ .ignore_unknown_fields = true });
                self.login_len = (try std.fmt.bufPrint(&self.login, "{s} {s} {s}", .{ kept.login, kept.password, kept.uuid })).len;
                self.kept.store(true, .release);
                break :blk try host.say("{\"success\":\"true\",\"count\":0,\"entries\":0,\"error\":\"success\"}");
            } else blk: {
                if (is(&host, "associate")) _ = self.named.fetchAdd(1, .acq_rel);
                break :blk try host.say("{\"success\":\"true\",\"id\":\"rig\"}");
            };
            if (c.send(fd, bytes.ptr, bytes.len, c.MSG_NOSIGNAL) != bytes.len) return error.Send;
        }
    }
};

/// @param wordAt  finds a word on a window, or null after so many ms.
pub fn run(allocator: std.mem.Allocator, app: *appdrive.App, win: u32, sock: [:0]const u8, rt: []const u8, port: u16, wordAt: anytype) ?[]const u8 {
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
    while (!hasPopup(app)) : (rig.pump(25)) {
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

    // A login that came from KeePassXC is not offered to it. Tab goes past
    // the name and the link to the password.
    for (0..3) |_| rig.press("Tab");
    rig.press("Enter");
    if (!title(&rig, &.{"/code"})) return "Enter in the password did not send the form";
    rig.press("alt+shift+u");
    if (!title(&rig, &.{"246810/code"})) return "the one-time code did not go into the page that asks for it";
    rigwin.savePng(app, win, "zig-out/smoke-e2e-web-login-code.png");
    if (wordAt(allocator, app, win, "Save", 1_500) != null) return "a login that KeePassXC filled in was offered to it";

    // One typed by hand is.
    const pane = for (rig.rows()) |row| {
        if (std.mem.endsWith(u8, row.title, "/code")) break row.pane;
    } else return "the page with the code is in no pane";
    var req_buf: [160]u8 = undefined;
    const req = std.fmt.bufPrint(&req_buf, "{{\"cmd\":\"web-navigate\",\"pane\":{d},\"data\":\"http://127.0.0.1:{d}/two\"}}\n", .{ pane, port }) catch return "navigate request";
    _ = ctlsock.roundtrip(rig.arena.allocator(), app, sock, req) orelse return "the page could not be sent back to its form";
    if (rig.wait(1, "/two", 1) == null) return "the form did not come back";
    rig.press("Tab");
    app.typeText(win, "ann@example.org") catch return "typing the name failed";
    if (!title(&rig, &.{"|ann@example.org|/two"})) return "the name did not arrive";
    for (0..2) |_| rig.press("Tab");
    app.typeText(win, "n3w-pass") catch return "typing the password failed";
    if (!title(&rig, &.{"|ann@example.org|n3w-pass/two"})) return "the password did not arrive";
    rig.press("Enter");
    if (!title(&rig, &.{"/code"})) return "Enter did not send the login typed by hand";
    const save = wordAt(allocator, app, win, "Save", 30_000);
    rigwin.savePng(app, win, "zig-out/smoke-e2e-web-login-save.png");
    // "Save this login" and the button: the first word is not the button.
    _ = save orelse return "a login typed by hand was not offered to KeePassXC (zig-out/smoke-e2e-web-login-save.png)";
    const now = wordAt(allocator, app, win, "Now", 10_000) orelse return "the strip has no Not Now";
    app.clickEx(win, now.x + 60, now.y, 1, 100, 1) catch return "clicking Save failed";
    const kept_by = clock.nowMs() + patience.wait(10_000);
    while (!fake.kept.load(.acquire)) : (rig.pump(25)) {
        if (clock.nowMs() >= kept_by) return "KeePassXC was not told to keep the login";
    }
    if (!std.mem.eql(u8, fake.login[0..fake.login_len], "ann@example.org n3w-pass ")) return "KeePassXC was told to keep another login than the one typed";
    const told_by = clock.nowMs() + patience.wait(5_000);
    while (!hasBubble(allocator, app, win)) : (rig.pump(25)) {
        if (clock.nowMs() < told_by) continue;
        rigwin.savePng(app, win, "zig-out/smoke-e2e-web-login-saved.png");
        return "nobody said that the login was saved (zig-out/smoke-e2e-web-login-saved.png)";
    }
    return null;
}

/// Right-click the search field and take the first row of its menu.
fn firstOfMenu(rig: *webkeys.Rig) ?[]const u8 {
    rig.clickAt(50, 80, 3);
    const shown_by = clock.nowMs() + patience.wait(10_000);
    while (!hasPopup(rig.app)) : (rig.pump(25)) {
        if (clock.nowMs() >= shown_by) return "a right click on a field opened no menu";
    }
    rig.pump(300);
    rig.press("Enter");
    return null;
}

/// Whether a message lies over the lower middle of the page, which is white.
fn hasBubble(allocator: std.mem.Allocator, app: *appdrive.App, win: u32) bool {
    _ = app.drainLive(1_000);
    const shot = app.snapshotRgba(win, null) catch return false;
    defer allocator.free(shot.px);
    const row = shot.h -| 64;
    var dark: u32 = 0;
    for (shot.w / 2 - 40..shot.w / 2 + 40) |x| dark += @intFromBool(shot.px[(row * shot.w + x) * 4] < 100);
    return dark > 40;
}

fn hasPopup(app: *appdrive.App) bool {
    for (app.windows.items) |w| if (w.popup and w.frames > 0) return true;
    return false;
}

fn title(rig: *webkeys.Rig, wanted: []const []const u8) bool {
    const deadline = clock.nowMs() + patience.wait(10_000);
    while (clock.nowMs() < deadline) : (rig.pump(25)) {
        for (rig.rows()) |row| for (wanted) |want| if (!row.loading and std.mem.eql(u8, row.title, want)) return true;
    }
    for (rig.rows()) |row| std.debug.print("smoke-e2e web login: the page has '{s}'\n", .{row.title});
    return false;
}
