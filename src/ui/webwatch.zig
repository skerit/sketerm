//! Watching an assistant's browser AS A BROWSER: the assistant's pages
//! open as ordinary web pages (`WebFace`, full chrome) in a web tab of
//! this window, because the GUI becomes a second CLIENT of the
//! assistant's own `sketerm-webengine` and OBSERVES its views
//! (capability "observe", `src/web/protocol.zig` CAP_OBSERVE).
//!
//! One `Watch` per viewer, including viewers moved into a window
//! already watching the same assistant. It owns an observer
//! `webface.Client` connected to the helper socket beside the
//! assistant's mux socket (`<instance dir>/web.sock`, or the routed
//! `web-<slug>.sock` whose presence file names the session), or, for a
//! remote assistant, a bridged connection the remote daemon opened
//! with `web_helper_connect`. The helper announces every page the
//! assistant has; each becomes a page of the watch's browser tab,
//! subscribed under an alias id this GUI minted, and every later page
//! the assistant opens is added the same way. Watch is a read-only
//! subscription; Take control flips the lease with `observe_control`,
//! after which this GUI's input drives the page exactly as the
//! assistant's own trusted input does. Neither ever RESIZES,
//! discards or destroys the assistant's view: closing the tab drops
//! the subscription and nothing else, and a page the assistant closes
//! ends here too. Its last page becomes a waiting placeholder, keeping
//! this viewer's placement and control preference for the next page.
//!
//! Lifetimes: pages are faces of the pane's `webgroup.Group`, which
//! frees them with the pane; each face tells its watch on deinit
//! (`onFaceGone`), and the watch that loses its last page closes the
//! observer connection and frees itself. Every callback from the
//! client resolves the watch through `Client.watch`, which the watch
//! nulls before freeing itself (the nullable back-pointer fence).

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const proto = @import("../web/protocol.zig");
const webpresence = @import("../web/webpresence.zig");
const sockpath = @import("../mux/sockpath.zig");
const webface = @import("webface.zig");
const webgroup = @import("webgroup.zig");
const muxtabs = @import("muxtabs.zig");
const remotectl = @import("remotectl.zig");
const winmod = @import("window.zig");
const Window = winmod.Window;
const Pane = @import("pane.zig").Pane;

/// Longest assistant label and key the watch keeps; anything longer
/// is truncated for display and refused as a key.
const MAX_LABEL = 160;
const MAX_KEY = 384;

pub const Watch = struct {
    allocator: std.mem.Allocator,
    win: *Window,
    next: ?*Watch = null,
    lost_idle: c.guint = 0,
    cl: *webface.Client,
    /// Assistant display name, owned.
    label: []u8,
    /// Identity of the helper this watch observes (`sock:<path>` or
    /// `host:<host>|<session>`), owned; what makes a second Watch on
    /// the same assistant focus the first instead.
    key: []u8,
    lease: muxtabs.Lease,
    pane: ?*Pane = null,
    pane_id: u32 = 0,
    /// Resolve by id when the first asynchronous page arrives.
    split_source_id: u32 = 0,
    pages: std.ArrayList(Page) = .empty,
    /// Set once teardown started, so a page closing during it does not
    /// re-enter.
    closing: bool = false,

    const Page = struct {
        target: u32,
        view: u32,
        face: *webface.WebFace,
    };

    /// Keep an existing destination viewer first for ordinary Watch actions.
    fn register(self: *Watch, win: *Window) void {
        self.win = win;
        var link = &win.web_watches;
        while (link.*) |w| link = &w.next;
        link.* = self;
    }

    fn unregister(self: *Watch) void {
        var link = &self.win.web_watches;
        while (link.*) |w| {
            if (w == self) {
                link.* = self.next;
                self.next = null;
                return;
            }
            link = &w.next;
        }
        std.debug.print("sketerm: web watch was not registered on its window\n", .{});
    }

    fn pageByView(self: *Watch, view: u32) ?*Page {
        for (self.pages.items) |*p| if (p.view == view) return p;
        return null;
    }

    fn pageByTarget(self: *Watch, target: u32) ?*Page {
        for (self.pages.items) |*p| if (p.target == target) return p;
        return null;
    }

    /// Change the lease of every page: `observe_control` per alias;
    /// the helper answers each with its state and the chip follows.
    pub fn setLease(self: *Watch, lease: muxtabs.Lease) void {
        self.lease = lease;
        for (self.pages.items) |p| p.face.postObserveControl(lease == .control);
        if (self.pane) |pane| pane.refreshLeaseChip();
    }

    /// Bring the watch's tab forward.
    pub fn focus(self: *Watch) void {
        const pane = self.pane orelse return;
        muxtabs.focusPaneTab(self.win, pane);
    }

    /// A page announced by the helper: mint an alias, subscribe, and
    /// give it a face in this watch's browser tab (creating the tab for
    /// the first page).
    fn addPage(self: *Watch, ev: proto.EvObserveView) void {
        if (self.closing or self.win.destroying) return;
        if (self.pageByTarget(ev.target) != null) return;
        self.pages.ensureUnusedCapacity(self.allocator, 1) catch return;
        const waiting = if (self.pages.items.len == 1 and self.pages.items[0].target == 0) self.pages.items[0].face else null;
        const view = webface.mintViewId();
        if (!self.cl.postChecked(proto.ObserveSubscribe{
            .view = view,
            .target = ev.target,
            .control = if (self.lease == .control) 1 else 0,
        })) return;
        const face: *webface.WebFace = blk: {
            if (self.pane) |pane| {
                const g = webgroup.Group.fromPane(pane) orelse break :blk null;
                break :blk webface.WebFace.attachObservedPage(self.allocator, g, view, self.cl, self) catch null;
            }
            const pane = self.win.newWebTabObserving(self, view) catch break :blk null;
            self.pane = pane;
            self.pane_id = pane.id;
            break :blk webface.WebFace.fromPane(pane);
        } orelse {
            // No face to present it in: let the helper forget the alias
            // rather than stream frames at nobody.
            self.cl.post(proto.ViewDestroy{ .view = view });
            return;
        };
        face.seedObserved(ev.w, ev.h, ev.scale_x1000, ev.url, ev.title);
        self.pages.appendAssumeCapacity(.{ .target = ev.target, .view = view, .face = face });
        // Attach the replacement first, so dropping the placeholder cannot
        // tear down the group, its placement, or the follow subscription.
        if (waiting) |old| old.closeSelf();
        if (self.pane) |pane| pane.refreshLeaseChip();
    }

    fn onState(self: *Watch, ev: proto.EvObserveState) void {
        const page = self.pageByView(ev.view) orelse return;
        if (page.target == 0) return;
        switch (ev.state) {
            proto.observe_subscribed => page.face.onObserved(ev.w, ev.h, ev.scale_x1000, ev.control != 0),
            proto.observe_refused => page.face.observeRefused(ev.reason),
            proto.observe_ended => self.endPage(page),
            else => {},
        }
        if (self.pane) |pane| pane.refreshLeaseChip();
    }

    /// Only an OWNER close follows automatically. A user closing the viewer
    /// still goes through onFaceGone and ends the subscription deliberately.
    fn endPage(self: *Watch, page: *Page) void {
        if (page.target == 0) return;
        if (self.pages.items.len > 1) {
            page.face.closeSelf();
            return;
        }
        page.target = 0;
        const face = page.face;
        face.view_live = false;
        face.obs_control = false;
        face.dropMap();
        if (!face.widgets_dead) {
            c.gtk_picture_set_paintable(@ptrCast(face.picture), null);
            face.setUrl("");
            c.gtk_editable_set_text(@ptrCast(face.entry), "");
            // There is no page to navigate or search while we wait.
            c.gtk_widget_set_visible(face.bar, 0);
            c.gtk_widget_set_visible(face.find_bar, 0);
            face.cancelHints();
            face.onTitle("Waiting for the next page");
            face.setStatus("Following the assistant's browser.\nThe next tab will appear here automatically.\nClose this viewer to stop following.", false);
        }
        if (self.pane) |pane| pane.refreshLeaseChip();
    }

    /// A face of this watch is being freed (the page ended, or the
    /// user closed it or the tab). The last one takes the watch down.
    pub fn onFaceGone(self: *Watch, face: *webface.WebFace) void {
        for (self.pages.items, 0..) |p, i| {
            if (p.face == face) {
                _ = self.pages.orderedRemove(i);
                break;
            }
        }
        if (self.pages.items.len != 0 or self.closing) return;
        self.closing = true;
        // The pane may be mid-teardown (the user closed the tab) or
        // alive with its shell showing again (the assistant closed its
        // last page): resolve it by id on an idle turn and close it if
        // it is still there, never from inside a face's deinit.
        const ctx = if (self.win.destroying) null else self.allocator.create(CloseCtx) catch null;
        if (ctx) |cx| {
            cx.* = .{ .allocator = self.allocator, .win = self.win, .pane_id = self.pane_id };
            _ = c.g_idle_add(@ptrCast(&closeIdle), @ptrCast(cx));
        }
        self.teardown();
    }

    const CloseCtx = struct { allocator: std.mem.Allocator, win: *Window, pane_id: u32 };

    fn closeIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
        const cx = cast.userData(CloseCtx, user);
        defer cx.allocator.destroy(cx);
        // Resolved through the live GTK windows, never through the
        // stored pointer: the window may have closed meanwhile.
        const app: ?*c.GtkApplication = @ptrCast(@alignCast(c.g_application_get_default()));
        const ref = remotectl.windowForPane(app, cx.pane_id) orelse return 0;
        if (ref.win != cx.win) return 0;
        // Only a pane that no longer shows a browser is ours to close:
        // a new watch may already have re-used it.
        if (webgroup.Group.fromPane(ref.pane) != null) return 0;
        ref.win.closePane(ref.pane);
        return 0;
    }

    // Client.post can synchronously lose the connection even inside
    // WebFace.deinit. Never close that face again on the same stack.
    fn lostIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
        const cl = cast.userData(webface.Client, user);
        const self = watchOf(cl) orelse return 0;
        self.lost_idle = 0;
        if (self.win.destroying) return 0;
        var msg: [MAX_LABEL + 320]u8 = undefined;
        const why = if (self.cl.reason.len != 0) self.cl.reason else "browser closed";
        winmod.showToast(self.win, std.fmt.bufPrint(&msg, "{s}: {s}", .{ self.label, why }) catch "Assistant browser closed");
        // A close can drop an entire subtree, including the watch.
        while (watchOf(cl) == self) {
            const before = self.pages.items.len;
            if (before == 0) {
                self.teardown();
                break;
            }
            self.pages.items[before - 1].face.closeSelf();
            if (watchOf(cl) != self or self.pages.items.len == before) break;
        }
        return 0;
    }

    fn teardown(self: *Watch) void {
        self.closing = true;
        self.unregister();
        if (self.lost_idle != 0) _ = c.g_source_remove(self.lost_idle);
        self.cl.watch = null;
        // The group may outlive the watch (the assistant closed its
        // last page and the pane shows its shell until the idle above
        // closes it): its chip must not resolve a freed watch.
        if (self.pane) |pane| {
            if (webgroup.Group.fromPane(pane)) |g| {
                if (g.watch == @as(?*anyopaque, @ptrCast(self))) g.watch = null;
            }
        }
        self.cl.stopObserving();
        self.pages.deinit(self.allocator);
        self.allocator.free(self.label);
        self.allocator.free(self.key);
        self.allocator.destroy(self);
    }
};

/// Called after severFaces, while panes still exist; an empty helper never created a face.
pub fn deinitWindow(win: *Window) void {
    while (win.web_watches) |w| {
        if (w.pages.items.len != 0) std.debug.print("sketerm: web watch torn down with {d} live pages\n", .{w.pages.items.len});
        w.teardown();
    }
}

/// Move the viewer by pane identity, never by helper key.
pub fn adoptPane(src: *Window, dest: *Window, pane: *Pane) void {
    var it = src.web_watches;
    while (it) |w| : (it = w.next) {
        if (w.pane != pane) continue;
        w.unregister();
        w.register(dest);
        return;
    }
}

/// What a window already shows for an assistant's browser, for the
/// chip and Overview buttons: nothing, or a watch under `lease`.
pub const Placement = union(enum) { none, watching: muxtabs.Lease };

/// The watch this window holds on `key`, if any.
fn find(win: *Window, key: []const u8) ?*Watch {
    var it = win.web_watches;
    while (it) |w| : (it = w.next) {
        if (std.mem.eql(u8, w.key, key)) return w;
    }
    return null;
}

/// Which assistant browser a watch observes: a LOCAL assistant's
/// private daemon socket and web session (its helper socket is resolved
/// through the presence files beside it), or a REMOTE one whose host
/// daemon connects to the helper serving `session` beside its own
/// socket, or beside the named MCP `instance`'s daemon, and bridges it.
/// Everything past `spec` is the same for both.
pub const Target = union(enum) {
    local: struct { mux_socket: []const u8, session: []const u8 },
    remote: webface.ObserverSpec.Remote,

    /// The host vocabulary of `assistants.zig`: `sock:<mux socket>` for a
    /// local assistant's private daemon, a mux host spec for one on
    /// another machine, null for the local default. The one place that
    /// vocabulary is split.
    pub fn of(host: ?[]const u8, session: []const u8) Target {
        const h = host orelse return .{ .local = .{ .mux_socket = "", .session = session } };
        if (std.mem.startsWith(u8, h, "sock:")) return .{ .local = .{ .mux_socket = h["sock:".len..], .session = session } };
        return .{ .remote = .{ .host = h, .session = session } };
    }

    /// The observer spec, a local helper socket resolved into `buf`; null when there is no helper to observe.
    fn spec(self: Target, buf: *[webpresence.MAX_PATH]u8) ?webface.ObserverSpec {
        return switch (self) {
            .local => |l| .{ .local = webpresence.helperSocketFor(buf, l.mux_socket, l.session) orelse return null },
            .remote => |r| .{ .remote = r },
        };
    }
};

test "the overview's host vocabulary splits into a local socket or a remote host" {
    try std.testing.expectEqualStrings("/run/x/mux.sock", Target.of("sock:/run/x/mux.sock", "web-a").local.mux_socket);
    try std.testing.expectEqualStrings("", Target.of(null, "web-a").local.mux_socket);
    const r = Target.of("box", "web-a").remote;
    try std.testing.expectEqualStrings("box", r.host);
    var path: [webpresence.MAX_PATH]u8 = undefined;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("host:box||web-a", Target.of("box", "web-a").spec(&path).?.key(&buf).?);
    const named: Target = .{ .remote = .{ .host = "box", .instance = "hub", .session = "" } };
    try std.testing.expectEqualStrings("host:box|hub|", named.spec(&path).?.key(&buf).?);
}

/// What this window already shows for `target`.
pub fn placement(win: *Window, target: Target) Placement {
    var path_buf: [webpresence.MAX_PATH]u8 = undefined;
    var key_buf: [MAX_KEY]u8 = undefined;
    const key = (target.spec(&path_buf) orelse return .none).key(&key_buf) orelse return .none;
    const w = find(win, key) orelse return .none;
    return .{ .watching = w.lease };
}

/// Watch (or take control of) the browser of `target`; `label` names
/// the assistant. An existing watch is focused and, for `.control`,
/// escalated. Returns false when nothing could be started.
pub fn open(win: *Window, label: []const u8, target: Target, lease: muxtabs.Lease) bool {
    var path_buf: [webpresence.MAX_PATH]u8 = undefined;
    var key_buf: [MAX_KEY]u8 = undefined;
    const spec = target.spec(&path_buf) orelse return false;
    const key = spec.key(&key_buf) orelse return false;
    if (find(win, key)) |w| return reuse(w, lease);
    const cl = webface.observerClient(win.allocator, spec) orelse return false;
    return start(win, cl, label, key, lease, 0);
}

/// Open or relocate the viewer of `target` beside the active pane. Only
/// the observation is replaced: the assistant's pages and login state
/// stay in its helper, and a moved watch keeps its lease.
pub fn openBeside(win: *Window, label: []const u8, target: Target) bool {
    const source = win.focusedPane() orelse win.selectedTabPane() orelse return false;
    const source_id = source.id;
    var path_buf: [webpresence.MAX_PATH]u8 = undefined;
    var key_buf: [MAX_KEY]u8 = undefined;
    const spec = target.spec(&path_buf) orelse return false;
    const key = spec.key(&key_buf) orelse return false;
    var lease: muxtabs.Lease = .read_only;
    if (find(win, key)) |w| {
        if (w.pane == source) {
            winmod.showToast(win, "Select a destination pane, then choose Show beside pane from the AI badge.");
            return false;
        }
        lease = w.lease;
        // Tab closing is asynchronous. Detach the observation now so the
        // fresh open cannot accidentally find/reuse the retiring watch.
        // onFaceGone schedules removal of its now-empty pane.
        if (w.pane) |pane| pane.detachWeb() else w.teardown();
    }
    // Another viewer of this key may have arrived by drag. Do not
    // repurpose it or change its lease when relocating the first.
    const cl = webface.observerClient(win.allocator, spec) orelse return false;
    return start(win, cl, label, key, lease, source_id);
}

/// Watch (or take control of) the browser of the NAMED MCP instance
/// `instance` (`sketerm mcp --name <instance>`, e.g. a service that
/// drives websites unattended): on `host` through that host's per-user
/// daemon, or locally (`host` null) through the instance's own daemon
/// socket beside the per-user one. `session` names a routed engine's
/// web session; empty = the direct route.
pub fn openInstance(win: *Window, host: ?[]const u8, instance: []const u8, session: []const u8, lease: muxtabs.Lease) bool {
    if (!webpresence.validInstance(instance)) return false;
    if (host) |h| return open(win, instance, .{ .remote = .{ .host = h, .instance = instance, .session = session } }, lease);
    const default_sock = sockpath.defaultSocketPath(win.allocator) catch return false;
    defer win.allocator.free(default_sock);
    var buf: [webpresence.MAX_PATH]u8 = undefined;
    const inst_sock = webpresence.instanceMuxSocket(&buf, default_sock, instance) orelse return false;
    return open(win, instance, .{ .local = .{ .mux_socket = inst_sock, .session = session } }, lease);
}

fn reuse(w: *Watch, lease: muxtabs.Lease) bool {
    // Watch is an explicit read-only request, including on a viewer that
    // previously held control. Beside preserves its lease separately.
    const requested: muxtabs.Lease = if (lease == .default) .read_only else lease;
    // Reassert even an unchanged preference: another viewer may have
    // taken the actual control since the previous request.
    w.setLease(requested);
    w.focus();
    return true;
}

test "reusing a waiting watch honours both control and read-only requests" {
    var w: Watch = .{
        .allocator = std.testing.allocator,
        .win = undefined,
        .cl = undefined,
        .label = &.{},
        .key = &.{},
        .lease = .control,
    };
    try std.testing.expect(reuse(&w, .read_only));
    try std.testing.expectEqual(muxtabs.Lease.read_only, w.lease);
    try std.testing.expect(reuse(&w, .control));
    try std.testing.expectEqual(muxtabs.Lease.control, w.lease);
    try std.testing.expect(reuse(&w, .default));
    try std.testing.expectEqual(muxtabs.Lease.read_only, w.lease);
}

fn testObserver() webface.Client {
    return .{ .observer = true, .state = .connecting, .out = proto.Outbox.init(std.testing.allocator) };
}

test "window shutdown cancels every unannounced watch and pending disconnect" {
    var win: Window = undefined;
    win.allocator = std.testing.allocator;
    win.destroying = false;
    win.web_watches = null;
    var a = testObserver();
    var b = testObserver();
    try std.testing.expect(start(&win, &a, "a", "one", .control, 0));
    try std.testing.expect(start(&win, &b, "b", "two", .read_only, 7));
    onClientLost(&a);
    const pending = watchOf(&a).?.lost_idle;
    onClientLost(&a);
    try std.testing.expect(pending != 0 and watchOf(&a).?.lost_idle == pending);
    win.destroying = true;
    deinitWindow(&win);
    try std.testing.expect(win.web_watches == null and a.watch == null and b.watch == null);
    try std.testing.expect(a.state == .idle and b.state == .idle);
    onClientLost(&a);
    onObserveView(&b, undefined);
}

test "adoption moves only the matching viewer and preserves a same-key destination watch" {
    var src: Window = undefined;
    var dest: Window = undefined;
    for ([_]*Window{ &src, &dest }) |win| {
        win.allocator = std.testing.allocator;
        win.destroying = false;
        win.web_watches = null;
    }
    var a = testObserver();
    var b = testObserver();
    var other = testObserver();
    try std.testing.expect(start(&src, &other, "other", "other", .read_only, 0));
    try std.testing.expect(start(&src, &a, "a", "same", .control, 0));
    try std.testing.expect(start(&dest, &b, "b", "same", .read_only, 0));
    var pane: Pane = undefined;
    pane.faces = .{};
    const moved = watchOf(&a).?;
    moved.pane = &pane;
    onClientLost(&a);
    adoptPane(&src, &dest, &pane);
    try std.testing.expect(find(&src, "same") == null and find(&dest, "same") == watchOf(&b));
    deinitWindow(&src);
    try std.testing.expect(other.watch == null and watchOf(&a) == moved and moved.win == &dest);
    watchOf(&b).?.teardown();
    try std.testing.expect(find(&dest, "same") == moved and moved.lease == .control);
    dest.destroying = true;
    var face: webface.WebFace = undefined;
    try moved.pages.append(moved.allocator, .{ .target = 1, .view = 2, .face = &face });
    moved.onFaceGone(&face);
    try std.testing.expect(dest.web_watches == null and a.watch == null);
}

fn start(win: *Window, cl: *webface.Client, label: []const u8, key: []const u8, lease: muxtabs.Lease, split_source_id: u32) bool {
    if (win.destroying) return false;
    const allocator = win.allocator;
    const w = allocator.create(Watch) catch return false;
    var label_buf: [MAX_LABEL + 1]u8 = undefined;
    webpresence.copyText(&label_buf, label);
    const label_owned = allocator.dupe(u8, std.mem.sliceTo(&label_buf, 0)) catch {
        allocator.destroy(w);
        return false;
    };
    const key_owned = allocator.dupe(u8, key) catch {
        allocator.free(label_owned);
        allocator.destroy(w);
        return false;
    };
    w.* = .{
        .allocator = allocator,
        .win = win,
        .cl = cl,
        .label = label_owned,
        .key = key_owned,
        .lease = if (lease == .default) .read_only else lease,
        .split_source_id = split_source_id,
    };
    w.register(win);
    // Connect BEFORE the watch is reachable from the client: a
    // synchronous failure (no socket, no helper) must not call back
    // into a watch that `start` is still holding.
    cl.ensure(allocator);
    if (cl.state == .unavailable) {
        var msg: [320]u8 = undefined;
        winmod.showToast(win, std.fmt.bufPrint(&msg, "{s}: {s}", .{ w.label, cl.reason }) catch cl.reason);
        w.teardown();
        return false;
    }
    cl.watch = @ptrCast(w);
    return true;
}

// -- callbacks from the observer client (all main thread) -------------

fn watchOf(cl: *webface.Client) ?*Watch {
    const p = cl.watch orelse return null;
    return @ptrCast(@alignCast(p));
}

pub fn onObserveView(cl: *webface.Client, ev: proto.EvObserveView) void {
    const w = watchOf(cl) orelse return;
    switch (ev.state) {
        proto.observe_view_present => w.addPage(ev),
        proto.observe_view_gone => if (w.pageByTarget(ev.target)) |p| w.endPage(p),
        else => {},
    }
}

pub fn onObserveState(cl: *webface.Client, ev: proto.EvObserveState) void {
    const w = watchOf(cl) orelse return;
    w.onState(ev);
}

pub fn onClientLost(cl: *webface.Client) void {
    const w = watchOf(cl) orelse return;
    if (w.lost_idle == 0) w.lost_idle = c.g_idle_add(&Watch.lostIdle, cl);
}

/// The lease chip's text for a pane whose browser is a watch, and
/// whether its Take control button applies. Null when the group has no
/// watch. `buf` receives the text.
pub fn chipText(g: *webgroup.Group, buf: []u8) ?struct { text: []const u8, view_only: bool } {
    const w: *Watch = @ptrCast(@alignCast(g.watch orelse return null));
    if (w.pages.items.len == 1 and w.pages.items[0].target == 0) return .{
        .text = "Following - waiting for the next page",
        .view_only = false,
    };
    // Show the helper-confirmed state of the visible page. The requested
    // lease is only a preference for future pages, not a granted control.
    const controlled = if (g.active()) |face| face.view_live and face.obs_control else false;
    return if (controlled) .{
        .text = std.fmt.bufPrint(buf, "Controlling {s}", .{w.label}) catch "Controlling the assistant's browser",
        .view_only = false,
    } else .{
        .text = std.fmt.bufPrint(buf, "View only - {s}", .{w.label}) catch "View only",
        .view_only = true,
    };
}

/// The pane's Take control button on a watch: escalate the lease.
pub fn takeControl(g: *webgroup.Group) bool {
    const w: *Watch = @ptrCast(@alignCast(g.watch orelse return false));
    w.setLease(.control);
    return true;
}
