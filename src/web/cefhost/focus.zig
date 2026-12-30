//! Keyboard focus belongs to a VIEW, as its client last said with `input_focus`; the engine keeps it on the widget
//! of one page. Here it goes on to every page that takes the view over (capability "focus-kept"). An assistant that
//! clicks or types in a view somebody else left focuses the page it acts on (`grant`), and no page after it.
//!
//! AIDEV-NOTE: read in the sources (docs/internals/web.md, "Focus outlives the page"): before CEF 156 a windowless
//! view told Chromium it never had focus, so a new page got none; since then Chromium hands it on, and also gives
//! it to a page the client blurred, because `load_url` focuses by itself. Giving a page the focus it already has is
//! silent: the page sees no event.

const std = @import("std");
const cef = @import("cef");
const host_mod = @import("../cefhost.zig");
const proto = @import("../protocol.zig");
const semantic = @import("../semantic.zig");

const Host = host_mod.Host;
const View = host_mod.View;

/// Chromium 151 brings a page that was left focused back from the back/forward cache with the focus on but no frame
/// that has it: giving it again changes nothing, taking it first does and reaches no page script. Later ones keep the
/// frame.
const restores_without_frame = cef.CHROME_VERSION_MAJOR < 152;

/// A window that shows a view somebody else owns: a stream's peer, or an observer that took control, by its alias.
pub const Guest = union(enum) { stream, watcher: u32 };

/// Who said what about one view's focus.
pub const State = struct {
    /// The owner's own window has the keyboard, or lost it: the GUI's pane, the presenter's seat. Null while it said
    /// nothing.
    own: ?bool = null,
    /// What a guest said after that. It goes with the guest (`ended`), and the owner's word is the last one again.
    guest: ?struct { who: Guest, on: bool } = null,
    /// An assistant clicked or typed here. It decides only while no window has a word.
    acted: bool = false,
    /// Main frames that took the view over, hashed, the newest first: one that comes twice is a page out of the
    /// back/forward cache. Chromium keeps fewer pages than this.
    seen: [16]u64 = @splat(0),
    /// The page came out of that cache and is not attached yet.
    restored: bool = false,

    /// The last word of a window that is still there.
    fn said(self: *const State) ?bool {
        return if (self.guest) |g| g.on else self.own;
    }

    /// What the next page gets; null leaves the engine its own choice.
    fn wanted(self: *const State) ?bool {
        return self.said() orelse if (self.acted) true else null;
    }

    fn tookOver(self: *State, frame: u64) void {
        const at = std.mem.indexOfScalar(u64, &self.seen, frame);
        self.restored = at != null;
        const newer = at orelse self.seen.len - 1;
        std.mem.copyBackwards(u64, self.seen[1 .. newer + 1], self.seen[0..newer]);
        self.seen[0] = frame;
    }
};

/// `set_focus` runs `onSetFocus` before it returns; set while the asking is ours.
var granting = false;

var frame_handler: cef.cef_frame_handler_t = undefined;
var focus_handler: cef.cef_focus_handler_t = undefined;

pub fn install(client: *cef.cef_client_t) void {
    frame_handler = std.mem.zeroes(cef.cef_frame_handler_t);
    frame_handler.base = host_mod.staticBase(cef.cef_frame_handler_t);
    frame_handler.on_main_frame_changed = onMainFrameChanged;
    frame_handler.on_frame_attached = onFrameAttached;
    client.get_frame_handler = getFrameHandler;

    focus_handler = std.mem.zeroes(cef.cef_focus_handler_t);
    focus_handler.base = host_mod.staticBase(cef.cef_focus_handler_t);
    focus_handler.on_set_focus = onSetFocus;
    client.get_focus_handler = getFocusHandler;
}

/// `input_focus`: the client's window gained or lost focus on this view, or its assistant is about to type.
pub fn request(host: *Host, req: proto.InputFocus) void {
    say(host, req, if (host.dispatch_alias != 0) .{ .watcher = host.dispatch_alias } else null);
}

/// `request` of a guest, or of the view's owner with null.
pub fn say(host: *Host, req: proto.InputFocus, who: ?Guest) void {
    const v = host.findWake(req.view) orelse return;
    if (req.focused == proto.InputFocus.FOR_INPUT) return grant(v);
    const on = req.focused != 0;
    if (who) |w| {
        v.focus.guest = .{ .who = w, .on = on };
    } else {
        v.focus.own = on;
        v.focus.guest = null;
    }
    set(v, on);
}

/// A guest's window is gone, or gave up control. What anybody said after it stays.
pub fn ended(v: *View, who: Guest) void {
    const last = v.focus.guest orelse return;
    if (std.meta.eql(last.who, who)) v.focus.guest = null;
}

/// Focus the page for an assistant's own click or typing, as those focus a real browser window: without it no
/// element hears `focus`. What a window said stays, and decides about the next page.
pub fn grant(v: *View) void {
    v.focus.acted = true;
    set(v, true);
}

fn set(v: *View, on: bool) void {
    granting = on;
    defer granting = false;
    host_mod.withHostArgs(v, host_mod.setFocus, .{@as(c_int, @intFromBool(on))});
}

fn frameHash(frame: [*c]cef.cef_frame_t) ?u64 {
    const get = frame.*.get_identifier orelse return null;
    var buf: [128]u8 = undefined;
    const ident = host_mod.userfreeInto(get(frame), &buf);
    return if (ident.len == 0) null else std.hash.Wyhash.hash(0, ident);
}

fn getFrameHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_frame_handler_t {
    return &frame_handler;
}

fn getFocusHandler(_: [*c]cef.cef_client_t) callconv(.c) [*c]cef.cef_focus_handler_t {
    return &focus_handler;
}

/// Another document's frame took over: a navigation, an error page, or the first page after a renderer died.
fn onMainFrameChanged(
    _: [*c]cef.cef_frame_handler_t,
    browser: [*c]cef.cef_browser_t,
    old: [*c]cef.cef_frame_t,
    new: [*c]cef.cef_frame_t,
) callconv(.c) void {
    defer host_mod.releaseArg(browser);
    defer host_mod.releaseArg(old);
    defer host_mod.releaseArg(new);
    if (new == null) return;
    const v = host_mod.viewOf(browser) orelse return;
    if (frameHash(new)) |frame| v.focus.tookOver(frame);
    // A page that came back gets it when it is attached: now, it would hear the blur that `onFrameAttached` begins with.
    if (!v.focus.restored and v.focus.wanted() == true) set(v, true);
}

/// A page out of the back/forward cache is there again, with the focus it had when it was left. `again` alone does
/// not say so: the engine sets it for a connection it had to retry as well, on a page that lives.
fn onFrameAttached(
    _: [*c]cef.cef_frame_handler_t,
    browser: [*c]cef.cef_browser_t,
    frame: [*c]cef.cef_frame_t,
    again: c_int,
) callconv(.c) void {
    defer host_mod.releaseArg(browser);
    defer host_mod.releaseArg(frame);
    if (again == 0 or !host_mod.isMainFrame(frame)) return;
    const v = host_mod.viewOf(browser) orelse return;
    if (!v.focus.restored) return;
    v.focus.restored = false;
    const on = v.focus.wanted() orelse return;
    if (restores_without_frame or !on) set(v, false);
    if (on) set(v, true);
}

/// 1 refuses. The engine asks on its own as well: loading an address focuses the page, and since CEF 156 so does a page
/// that takes over from one that had it. A window that lost the keyboard keeps it lost.
fn onSetFocus(
    _: [*c]cef.cef_focus_handler_t,
    browser: [*c]cef.cef_browser_t,
    _: cef.cef_focus_source_t,
) callconv(.c) c_int {
    defer host_mod.releaseArg(browser);
    const v = host_mod.viewOf(browser) orelse return 0;
    return @intFromBool(!granting and v.focus.said() == false);
}

/// A browser that answers `set_focus` as CEF's does: `onSetFocus` runs inside it, and may refuse.
const Fake = struct {
    const cef_id: c_int = 4243;
    var browser: cef.cef_browser_t = undefined;
    var host: cef.cef_browser_host_t = undefined;
    var frame: cef.cef_frame_t = undefined;
    var token: []const u8 = "";
    /// 1 given, 0 taken, x refused.
    var log: [32]u8 = undefined;
    var logged: usize = 0;

    fn note(what: u8) void {
        log[logged] = what;
        logged += 1;
    }
    fn rel(_: [*c]cef.cef_base_ref_counted_t) callconv(.c) c_int {
        return 1;
    }
    fn getId(_: [*c]cef.cef_browser_t) callconv(.c) c_int {
        return cef_id;
    }
    fn getHost(_: [*c]cef.cef_browser_t) callconv(.c) [*c]cef.cef_browser_host_t {
        return &host;
    }
    fn setFocus(_: [*c]cef.cef_browser_host_t, on: c_int) callconv(.c) void {
        note(if (on == 0) '0' else if (onSetFocus(null, &browser, cef.FOCUS_SOURCE_SYSTEM) != 0) 'x' else '1');
    }
    fn isMain(_: [*c]cef.cef_frame_t) callconv(.c) c_int {
        return 1;
    }
    fn getToken(_: [*c]cef.cef_frame_t) callconv(.c) cef.cef_string_userfree_t {
        const out = cef.cef_string_userfree_utf16_alloc();
        if (out != null) host_mod.setStr(token, out);
        return out;
    }

    fn open(v: *View) void {
        logged = 0;
        browser = std.mem.zeroes(cef.cef_browser_t);
        browser.base.release = rel;
        browser.get_identifier = getId;
        browser.get_host = getHost;
        host = std.mem.zeroes(cef.cef_browser_host_t);
        host.base.release = rel;
        host.set_focus = setFocus;
        frame = std.mem.zeroes(cef.cef_frame_t);
        frame.base.release = rel;
        frame.is_main = isMain;
        frame.get_identifier = getToken;
        v.browser = &browser;
        v.cef_id = cef_id;
    }
    /// The page of `name` takes over and is attached, `again` as the engine has it.
    fn page(name: []const u8, again: bool) void {
        token = name;
        onMainFrameChanged(null, &browser, null, &frame);
        onFrameAttached(null, &browser, &frame, @intFromBool(again));
    }
    fn expect(want: []const u8) !void {
        defer logged = 0;
        try std.testing.expectEqualStrings(want, log[0..logged]);
    }
    /// The engine asks on its own: a loaded address, or a page that had the focus.
    fn engineAsks() bool {
        return onSetFocus(null, &browser, cef.FOCUS_SOURCE_NAVIGATION) == 0;
    }
};

test "a window's word decides about the next page, an assistant's input about its own" {
    const t = std.testing;
    try t.expect(host_mod.apiHash());
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.webext.deinit();
    host_mod.g_host = &host;
    defer host_mod.g_host = null;
    var view: View = .{ .id = 95, .w = 1, .h = 1, .scale_x1000 = 1000, .pw = 1, .ph = 1, .sem = semantic.View.init(t.allocator) };
    const v = &view;
    defer v.sem.deinit();
    try host.views.append(t.allocator, v);
    defer host.views.deinit(t.allocator);
    Fake.open(v);

    // Nobody said a word: the engine's own choice, on a page that came back as well.
    Fake.page("a", false);
    Fake.page("b", false);
    Fake.page("a", true);
    try Fake.expect("");
    try t.expect(Fake.engineAsks());

    // A window that has the keyboard. A connection that was retried is no page that came back.
    request(&host, .{ .view = v.id, .focused = 1 });
    Fake.page("c", true);
    try Fake.expect("11");
    Fake.page("a", true);
    try Fake.expect(if (restores_without_frame) "01" else "1");

    // It lost the keyboard, and an assistant acts on this page and types on the next.
    request(&host, .{ .view = v.id, .focused = 0 });
    try t.expect(!Fake.engineAsks());
    grant(v);
    try t.expect(!Fake.engineAsks());
    Fake.page("d", false);
    request(&host, .{ .view = v.id, .focused = proto.InputFocus.FOR_INPUT });
    Fake.page("e", false);
    try Fake.expect("011");
    // A page that was left with that focus comes back without.
    Fake.page("d", true);
    try Fake.expect("0");

    // Seventeen pages opened from one list, each left for the list again: it is still known as a page that came back.
    request(&host, .{ .view = v.id, .focused = 1 });
    Fake.page("list", false);
    try Fake.expect("11");
    for (0..v.focus.seen.len + 1) |i| {
        var name: [8]u8 = undefined;
        Fake.page(std.fmt.bufPrint(&name, "item{d}", .{i}) catch unreachable, false);
        Fake.page("list", true);
        try Fake.expect(if (restores_without_frame) "101" else "11");
    }
}

test "a guest's word goes with the guest, and with nobody else" {
    const t = std.testing;
    try t.expect(host_mod.apiHash());
    var out = proto.Outbox.init(t.allocator);
    defer out.deinit();
    var host = Host.init(t.allocator, &out);
    defer host.webext.deinit();
    defer host.subs.deinit(t.allocator);
    host_mod.g_host = &host;
    defer host_mod.g_host = null;
    var view: View = .{ .id = 96, .owner = 1, .w = 1, .h = 1, .scale_x1000 = 1000, .pw = 1, .ph = 1, .sem = semantic.View.init(t.allocator) };
    const v = &view;
    defer v.sem.deinit();
    try host.views.append(t.allocator, v);
    defer host.views.deinit(t.allocator);
    Fake.open(v);

    const conn: u32 = 2;
    const alias: u32 = 2 * proto.CONN_ID_WINDOW + 1;
    const watch = struct {
        fn says(h: *Host, on: u8) !void {
            h.dispatch_conn = conn;
            h.dispatch_alias = alias;
            defer h.dispatch_conn = 0;
            defer h.dispatch_alias = 0;
            h.focus(.{ .view = 96, .focused = on });
            try std.testing.expectEqual(on != 0, h.findAny(96).?.focus.said().?);
        }
    }.says;

    // A watch pane that was left, and then closed, gave up control, or lost its connection.
    for (0..3) |how| {
        try host.subs.append(t.allocator, .{ .conn = conn, .alias = alias, .target = v.id, .control = true });
        try watch(&host, 0);
        try t.expect(!Fake.engineAsks());
        switch (how) {
            0 => host.observeUnsubscribe(conn, alias),
            1 => host.observeControl(conn, alias, false),
            else => host.observeDropConn(conn),
        }
        try t.expectEqual(null, v.focus.said());
        try t.expect(Fake.engineAsks());
        host.subs.clearRetainingCapacity();
    }

    // A stream that ends after a watch pane spoke, and a watch pane that ends after a stream did.
    try host.subs.append(t.allocator, .{ .conn = conn, .alias = alias, .target = v.id, .control = true });
    say(&host, .{ .view = v.id, .focused = 1 }, .stream);
    try watch(&host, 0);
    ended(v, .stream);
    try t.expectEqual(false, v.focus.said().?);
    say(&host, .{ .view = v.id, .focused = 1 }, .stream);
    host.observeUnsubscribe(conn, alias);
    try t.expectEqual(true, v.focus.said().?);
    ended(v, .stream);
    try t.expectEqual(null, v.focus.said());

    // The owner's window has the keyboard all the while; what it says is newer than any guest's word.
    request(&host, .{ .view = v.id, .focused = 1 });
    say(&host, .{ .view = v.id, .focused = 0 }, .stream);
    try t.expectEqual(false, v.focus.said().?);
    ended(v, .stream);
    try t.expectEqual(true, v.focus.said().?);
    say(&host, .{ .view = v.id, .focused = 1 }, .stream);
    request(&host, .{ .view = v.id, .focused = 0 });
    ended(v, .stream);
    try t.expectEqual(false, v.focus.said().?);
}
