//! Which login somebody typed into a page and sent (capability
//! "login-watch"), for a client that offers to save it.
//!
//! A script (`loginwatch.js`) hears it in an isolated world of the main frame,
//! which the page cannot see, and tells it through a binding of that world. It
//! is put there at the first key pressed in a document, so a page nobody types
//! into has none. What it says is told to the client only when the page goes
//! on: another document loads, or the field leaves the page. A login the page
//! refuses in place is never told.

const std = @import("std");
const clock = @import("../../util/clock.zig");
const proto = @import("../protocol.zig");
const host_mod = @import("../cefhost.zig");
const host_obs = @import("observe.zig");
const Host = host_mod.Host;
const View = host_mod.View;

/// The name of the binding and of the world, both invisible to the page.
const NAME = "sketermLogin";
const METHOD_MS: i64 = 10_000;
/// How long after it was sent a login still belongs to the next page.
const SENT_MS: i64 = 30_000;

const Sent = struct {
    origin: []u8,
    login: []u8,
    password: []u8,
    at_ms: i64,
    /// The page went on.
    left: bool = false,

    fn free(self: Sent, gpa: std.mem.Allocator) void {
        gpa.free(self.origin);
        gpa.free(self.login);
        std.crypto.secureZero(u8, self.password);
        gpa.free(self.password);
    }
};

pub const State = struct {
    on: bool = false,
    /// Where the script of this document is: not asked for, waiting for the
    /// main frame's name, for a world in it, or there (or refused).
    step: enum { none, wanted, frame, world, done } = .none,
    request: c_int = 0,
    /// The address of the document the script was put into, owned: by the
    /// time it speaks the view can be somewhere else.
    site: []u8 = &.{},
    sent: ?Sent = null,

    pub fn clear(self: *State, gpa: std.mem.Allocator) void {
        self.dropSent(gpa);
        gpa.free(self.site);
        self.* = .{ .on = self.on };
    }

    fn dropSent(self: *State, gpa: std.mem.Allocator) void {
        if (self.sent) |sent| sent.free(gpa);
        self.sent = null;
    }
};

pub fn loginWatch(self: *Host, req: proto.LoginWatch) void {
    const v = self.find(req.view) orelse return;
    v.login.on = req.on != 0 and !host_mod.untrusted.enabled and host_obs.presentable(v);
    if (!v.login.on) v.login.dropSent(self.gpa);
}

/// Text goes into the page.
pub fn typing(v: *View) void {
    if (v.login.on and v.login.step == .none) v.login.step = .wanted;
}

/// The user goes elsewhere himself, so the page he comes to says nothing about
/// the login he sent before.
pub fn leave(self: *Host, v: *View) void {
    v.login.dropSent(self.gpa);
}

/// Another document is there: the login that was sent is what brought it.
pub fn onMainLoadStart(v: *View) void {
    forget(v);
    v.login.step = .none;
    if (v.login.sent) |*sent| sent.left = true;
}

fn forget(v: *View) void {
    if (v.login.request != 0) if (v.devtools) |session| session.forget(v.login.request);
    v.login.request = 0;
}

pub fn pump(self: *Host, now: i64) void {
    for (self.views.items) |v| {
        if (!v.login.on) continue;
        if (v.login.sent) |sent| {
            if (sent.left) self.post(proto.EvLoginUsed{ .view = v.id, .origin = sent.origin, .login = sent.login, .password = sent.password });
            if (sent.left or now - sent.at_ms > SENT_MS) v.login.dropSent(self.gpa);
        }
        switch (v.login.step) {
            .none, .done => {},
            else => install(self, v) catch {
                forget(v);
                v.login.step = .done;
            },
        }
    }
}

/// The next step on the way of the script into the page.
fn install(self: *Host, v: *View) !void {
    const st = &v.login;
    const browser = v.browser orelse return error.NoBrowser;
    const session = try self.devtoolsFor(v);
    if (st.step == .wanted) {
        session.login = .{ .ctx = v, .on_event = onEvent };
        st.request = try session.send(browser, "Page.getFrameTree", null, METHOD_MS, .memory, "");
        st.step = .frame;
        return;
    }
    const answer = switch (session.outcome(st.request)) {
        .pending => return,
        .failed => return error.Refused,
        .ok => |text| text,
    };
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    if (st.step == .frame) {
        const Tree = struct { frameTree: struct { frame: struct { id: []const u8 } } };
        const tree = try std.json.parseFromSliceLeaky(Tree, a, answer, lax);
        const params = try std.json.Stringify.valueAlloc(a, .{ .frameId = tree.frameTree.frame.id, .worldName = NAME }, .{});
        forget(v);
        st.request = try session.send(browser, "Page.createIsolatedWorld", params, METHOD_MS, .memory, "");
        st.step = .world;
        return;
    }
    const World = struct { executionContextId: i64 };
    const world = try std.json.parseFromSliceLeaky(World, a, answer, lax);
    const params = try std.json.Stringify.valueAlloc(a, .{ .contextId = world.executionContextId, .expression = @embedFile("../loginwatch.js") }, .{});
    forget(v);
    // Without `Runtime.enable` a binding is made only in the worlds that exist,
    // and only for a name that has none yet.
    for ([_][2][]const u8{
        .{ "Runtime.removeBinding", "{\"name\":\"" ++ NAME ++ "\"}" },
        .{ "Runtime.addBinding", "{\"name\":\"" ++ NAME ++ "\",\"executionContextName\":\"" ++ NAME ++ "\"}" },
        .{ "Runtime.evaluate", params },
    }) |call| session.forget(try session.send(browser, call[0], call[1], METHOD_MS, .memory, ""));
    const site = try self.gpa.dupe(u8, v.url);
    self.gpa.free(st.site);
    st.site = site;
    st.step = .done;
}

fn onEvent(ctx: *anyopaque, _: []const u8, params: []const u8) void {
    const v: *View = @ptrCast(@alignCast(ctx));
    const host = host_mod.g_host orelse return;
    heard(host.gpa, &v.login, params, clock.nowMs()) catch {};
}

/// What the script said. The page's process sends it, so where it is comes
/// from the browser process (`State.site`) and has to agree.
fn heard(gpa: std.mem.Allocator, st: *State, params: []const u8, now: i64) !void {
    const url = st.site;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    const Called = struct { name: []const u8, payload: []const u8 };
    const called = try std.json.parseFromSliceLeaky(Called, a, params, lax);
    defer std.crypto.secureZero(u8, @constCast(called.payload));
    if (!st.on or !std.mem.eql(u8, called.name, NAME)) return;
    const Said = struct { at: []const u8, u: []const u8 = "", p: []const u8 = "", gone: u8 = 0 };
    const said = try std.json.parseFromSliceLeaky(Said, a, called.payload, lax);
    defer std.crypto.secureZero(u8, @constCast(said.p));
    if (!std.mem.startsWith(u8, said.at, "http") or !std.mem.startsWith(u8, url, said.at)) return;
    if (url.len != said.at.len and url[said.at.len] != '/') return;
    if (said.gone != 0) {
        if (st.sent) |*sent| sent.left = true;
        return;
    }
    if (said.p.len == 0) return;
    st.dropSent(gpa);
    const origin = try gpa.dupe(u8, said.at);
    errdefer gpa.free(origin);
    const login = try gpa.dupe(u8, said.u);
    errdefer gpa.free(login);
    st.sent = .{ .origin = origin, .login = login, .password = try gpa.dupe(u8, said.p), .at_ms = now };
    // A fast server's next page can be there before this message is.
    st.sent.?.left = st.step != .done;
}

test "loginwatch: a login is kept for the site the browser is at, and told when the page goes on" {
    const t = std.testing;
    var st: State = .{ .on = true, .step = .done, .site = try t.allocator.dupe(u8, "https://a.example/in?next=1") };
    defer st.clear(t.allocator);
    const say = struct {
        fn say(s: *State, at: []const u8, what: []const u8) !void {
            var buf: [512]u8 = undefined;
            const payload = try std.fmt.bufPrint(buf[0..256], "{{\"at\":\"{s}\",{s}}}", .{ at, what });
            const params = try std.json.Stringify.valueAlloc(t.allocator, .{ .name = NAME, .payload = payload, .executionContextId = 3 }, .{});
            defer t.allocator.free(params);
            try heard(t.allocator, s, params, 5);
        }
    }.say;
    try say(&st, "https://a.example", "\"u\":\"jo\",\"p\":\"one\"");
    try t.expect(!st.sent.?.left);
    // A second try takes the place of the first.
    try say(&st, "https://a.example", "\"u\":\"jo\",\"p\":\"two\"");
    try t.expectEqualStrings("two", st.sent.?.password);
    for ([_][]const u8{ "https://a.exam", "https://b.example", "null" }) |at| try say(&st, at, "\"u\":\"x\",\"p\":\"x\"");
    try t.expectEqualStrings("jo", st.sent.?.login);
    try say(&st, "https://a.example", "\"gone\":1");
    try t.expect(st.sent.?.left);
    // The next document began before the message of this one came.
    st.step = .none;
    try say(&st, "https://a.example", "\"u\":\"jo\",\"p\":\"three\"");
    try t.expect(st.sent.?.left);
    st.on = false;
    st.dropSent(t.allocator);
    try say(&st, "https://a.example", "\"u\":\"jo\",\"p\":\"one\"");
    try t.expect(st.sent == null);
}
