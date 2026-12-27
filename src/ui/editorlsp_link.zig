//! Remote LSP transport: one link per host, carrying language servers'
//! raw JSON-RPC as byte channels.
//!
//! The daemon on the file's host spawns the server near the files
//! (`lsp_open`) and relays its stdio; this side relays those bytes into
//! an ordinary `Session`. Only `Conn.pumpWrite` and `handleFrame` know the
//! transport is not a pipe. The link rides the process's shared
//! connection to the host (`hostlink.zig`, the one file-manager panes
//! and pickers on that host use too) rather than dialing its own; it is
//! separate only from the editor's file pool, whose short blocking
//! request/reply pumps would tangle with a long-lived frame stream.
//!
//! ## A dead link is redialed on demand, with backoff
//!
//! The shared link's connect runs on a worker (the ssh bootstrap blocks)
//! and hands back through `g_idle_add`. A link that failed, or whose daemon
//! predates `lsp:true`, stays listed as `.dead` with a retry time; the
//! next attach that needs the host (a feature request, an edit, a newly
//! opened document) redials once that time has passed, doubling the wait
//! from `BACKOFF_MIN_MS` up to `BACKOFF_MAX_MS` after each failure and
//! resetting it on success. So an unreachable host costs one quiet dial
//! per window instead of a storm, and a host that comes back is used
//! again without recreating the editor.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const Backoff = @import("../util/backoff.zig").Backoff;
const editorlsp = @import("editorlsp.zig");
const Manager = editorlsp.Manager;
const ETab = @import("editorview.zig").ETab;
const conn_mod = @import("editorlsp_conn.zig");
const Conn = conn_mod.Conn;
const registry = &conn_mod.registry;
const muxclient = @import("../mux/client.zig");
const wire = @import("../mux/wire.zig");
const servers = @import("../lsp/servers.zig");
const paths = @import("../filebrowser/paths.zig");
const Config = @import("../config.zig").Config;
const hostlink = @import("hostlink.zig");
const dbg = editorlsp.dbg;

/// First wait before redialing a failed host, and the ceiling the
/// doubling stops at.
pub const BACKOFF_MIN_MS: i64 = 2_000;
pub const BACKOFF_MAX_MS: i64 = 5 * 60 * 1000;

pub const RemoteLink = struct {
    /// Host part of the spec ("box", "user@box", "udp:box"), owned.
    host: []u8,
    state: enum { connecting, up, dead } = .connecting,
    /// This link's place on the host's shared connection; joined by
    /// `dial`, left when the link dies or is dropped.
    lessee: hostlink.Lessee = undefined,
    next_req: u32 = 1,
    /// lsp_open requests in flight.
    pending: std.ArrayList(Pending) = .empty,
    /// Tabs parked here until the connect worker hands the socket back.
    waiting: std.ArrayList(Pending) = .empty,
    /// When a dead link may be redialed, and the wait the NEXT failure
    /// will impose.
    backoff: Backoff = .{ .min_ms = BACKOFF_MIN_MS, .max_ms = BACKOFF_MAX_MS },

    const Pending = struct {
        req: u32,
        tab_id: u64,
        epoch: u64,

        fn matches(self: Pending, tab: *const ETab) bool {
            return self.tab_id == tab.id and self.epoch == tab.lsp_epoch;
        }

        pub fn resolve(self: Pending) ?*ETab {
            const mgr = registry.managerForTab(self.tab_id) orelse return null;
            const tab = mgr.view.findTabById(self.tab_id) orelse return null;
            return if (self.matches(tab)) tab else null;
        }

        pub fn dropUnboundSave(self: Pending) void {
            const tab = self.resolve() orelse return;
            const st = tab.lsp orelse return;
            if (st.conn == null) st.talk.clearPendingSave();
        }
    };

    fn ownsHost(self: *const RemoteLink, tab: *const ETab) bool {
        const loc = paths.parseSpec(tab.file.spec orelse return false);
        return std.mem.eql(u8, self.host, loc.host orelse return false);
    }

    pub fn hasOpen(self: *const RemoteLink, tab: *const ETab) bool {
        const entries = if (self.state == .connecting) self.waiting.items else self.pending.items;
        for (entries) |p| if (p.matches(tab)) return true;
        return false;
    }

    fn beginOpen(self: *RemoteLink, tab: *const ETab) ?u32 {
        if (!self.ownsHost(tab)) return null;
        if (self.hasOpen(tab)) return null;
        const req = self.next_req;
        self.next_req += 1;
        self.pending.append(registry.alloc, .{ .req = req, .tab_id = tab.id, .epoch = tab.lsp_epoch }) catch return null;
        return req;
    }

    pub fn destroyLink(self: *RemoteLink) void {
        if (self.state != .dead) self.lessee.release();
        self.state = .dead;
        const a = registry.alloc;
        self.pending.deinit(a);
        self.waiting.deinit(a);
        a.free(self.host);
        a.destroy(self);
    }

    /// The shared connection; valid only while `.up`.
    pub fn io(self: *RemoteLink) *muxclient.Conn {
        return self.lessee.conn().?;
    }

    /// Whether a dead link may be redialed now.
    pub fn due(self: *const RemoteLink, now_ms: i64) bool {
        return self.state == .dead and self.backoff.due(now_ms);
    }

    /// Join (or open) the host's shared connection. The link is
    /// `.connecting` until it is up, so attaches park on it.
    pub fn dial(self: *RemoteLink) void {
        self.state = .connecting;
        self.lessee = .{
            .ctx = @ptrCast(self),
            .on_frame = onLinkFrame,
            .on_lost = onLinkLost,
            .on_ready = onLinkReady,
            .on_failed = onLinkFailed,
        };
        var config = Config.load(std.heap.c_allocator);
        defer config.deinit();
        const opts: hostlink.DialOptions = .{
            .who = .itself,
            .port_range = config.udpRange() orelse "",
            .tor_socks_endpoint = config.mux_tor_socks_endpoint,
        };
        switch (hostlink.lease(self.host, &self.lessee, opts)) {
            .ready => self.linkUp(),
            .connecting => dbg("link {s}: connecting", .{self.host}),
            .dead => self.failed(),
        }
    }

    /// The shared connection is up: serve LSP on it, when its daemon can.
    fn linkUp(self: *RemoteLink) void {
        if (!self.io().caps.lsp) {
            dbg("link {s}: daemon has no lsp support", .{self.host});
            self.lessee.release();
            self.failed();
            return;
        }
        self.state = .up;
        self.backoff.reset();
        dbg("link {s}: up", .{self.host});
        registry.onLinkUp(self);
    }

    fn onLinkReady(ctx: *anyopaque) void {
        const self: *RemoteLink = @ptrCast(@alignCast(ctx));
        if (self.state == .connecting) self.linkUp();
    }

    fn onLinkFailed(ctx: *anyopaque) void {
        const self: *RemoteLink = @ptrCast(@alignCast(ctx));
        dbg("link {s}: connect failed", .{self.host});
        if (self.state == .connecting) self.failed();
    }

    fn onLinkLost(ctx: *anyopaque) void {
        const self: *RemoteLink = @ptrCast(@alignCast(ctx));
        self.markDead();
    }

    fn onLinkFrame(ctx: *anyopaque, ftype: wire.FrameType, payload: []const u8) void {
        const self: *RemoteLink = @ptrCast(@alignCast(ctx));
        if (self.state != .up) return;
        self.handleFrame(ftype, payload);
        // Handlers may have queued replies (didOpen after ready, ...).
        if (self.state == .up) self.armWriteWatch();
    }

    /// A dial did not produce a usable link: stay dead until the backoff
    /// passes.
    fn failed(self: *RemoteLink) void {
        self.state = .dead;
        _ = self.backoff.fail(clock.nowMs());
        for (self.waiting.items) |p| p.dropUnboundSave();
        for (self.pending.items) |p| p.dropUnboundSave();
        self.pending.clearRetainingCapacity();
        self.waiting.clearRetainingCapacity();
    }

    /// The transport failed (EOF, write error, hangup): every server on
    /// it is gone, through the same dead path a local crash takes.
    pub fn markDead(self: *RemoteLink) void {
        if (self.state == .dead) return;
        const was_up = self.state == .up;
        dbg("link {s}: dead", .{self.host});
        // Leaving is a no-op when the link itself died (it let go of
        // every lessee first); otherwise the shared connection stays up
        // for its other users.
        if (was_up or self.state == .connecting) self.lessee.release();
        self.failed();
        for (registry.conns.items) |cn| {
            if (cn.remote) |*rm| {
                if (rm.link == self) {
                    rm.open = false;
                    cn.sess.markDead();
                }
            }
        }
    }

    /// Deliver what was queued; the shared link's writable watch drains
    /// a short write.
    pub fn armWriteWatch(self: *RemoteLink) void {
        if (self.state != .up) return;
        self.lessee.flush();
    }

    fn connByChan(self: *RemoteLink, chan: u32) ?*Conn {
        for (registry.conns.items) |cn| {
            if (cn.closing) continue;
            if (cn.remote) |*rm| {
                if (rm.link == self and rm.chan == chan) return cn;
            }
        }
        return null;
    }

    fn handleFrame(self: *RemoteLink, ftype: wire.FrameType, payload: []const u8) void {
        const f = struct { payload: []const u8 }{ .payload = payload };
        switch (ftype) {
            .lsp_reply => self.onLspReply(f.payload),
            .chan_data => {
                const id = wire.decodeChanId(f.payload) orelse return;
                const cn = self.connByChan(id) orelse return;
                cn.sess.feed(f.payload[4..]);
                if (cn.sess.state != .dead) cn.pumpWrite();
            },
            .chan_close => {
                const id = wire.decodeChanId(f.payload) orelse return;
                const cn = self.connByChan(id) orelse return;
                if (cn.remote) |*rm| rm.open = false;
                // A daemon that keeps the server's stderr ships its tail
                // after the channel id; an older one sends the id alone.
                if (f.payload.len > 4) cn.tail.feed(f.payload[4..]);
                // Same as a local server's stdout EOF.
                cn.sess.markDead();
            },
            // Anything else on the shared connection (file-service
            // frames of the host's other users, peer_info, ...) is not
            // for us.
            else => {},
        }
    }

    /// Queue an lsp_open for `tab`'s document, once. The candidate list
    /// is the CLIENT's config; which of them is installed, and where the
    /// root markers resolve, only the remote host can say.
    pub fn sendOpen(self: *RemoteLink, conf: *const Config, tab: *ETab) void {
        if (self.state != .up or !self.ownsHost(tab)) return;
        const a = registry.alloc;
        const spec = tab.file.spec orelse return;
        const loc = paths.parseSpec(spec);
        const lang = tab.file.language.lspId();
        if (lang.len == 0) return;
        const candidates = conf.lspServerCandidates(lang, a) catch return;
        defer a.free(candidates);
        if (candidates.len == 0) return;
        const req = self.beginOpen(tab) orelse return;
        dbg("link {s}: lsp_open req={d} dir={s} ({d} candidates)", .{ self.host, req, servers.dirnameOf(loc.path), candidates.len });
        self.io().queueJson(.lsp_open, .{
            .req = req,
            .dir = servers.dirnameOf(loc.path),
            .servers = candidates,
        }) catch {
            self.markDead();
            return;
        };
        self.armWriteWatch();
    }

    /// Park `tab` until the dial lands, once.
    pub fn park(self: *RemoteLink, tab: *const ETab) void {
        if (self.hasOpen(tab)) return;
        self.waiting.append(registry.alloc, .{ .req = 0, .tab_id = tab.id, .epoch = tab.lsp_epoch }) catch {};
    }

    fn takePending(self: *RemoteLink, req: u32) ?Pending {
        for (self.pending.items, 0..) |p, i| {
            if (p.req == req) {
                _ = self.pending.swapRemove(i);
                return p;
            }
        }
        return null;
    }

    /// Ask the daemon to close (and thereby kill) a channel we ended up
    /// not using: a reply for a tab that closed meanwhile, or a duplicate
    /// spawn that lost the (name, root) dedupe race.
    pub fn discardChannel(self: *RemoteLink, chan: u32) void {
        if (self.state != .up) return;
        var hdr: [4]u8 = undefined;
        self.io().queueFrame(.chan_close, wire.putChanHeader(&hdr, chan)) catch {
            self.markDead();
            return;
        };
        self.armWriteWatch();
    }

    /// `lsp_reply` from the host's daemon: it picked a server, resolved
    /// the root on ITS filesystem and spawned, or found nothing, in
    /// which case the tab silently stays serverless.
    fn onLspReply(self: *RemoteLink, payload: []const u8) void {
        const Reply = struct {
            req: u32 = 0,
            ok: bool = false,
            chan: u32 = 0,
            name: []const u8 = "",
            root: []const u8 = "",
        };
        var parsed = std.json.parseFromSlice(Reply, registry.alloc, payload, .{
            .ignore_unknown_fields = true,
        }) catch return;
        defer parsed.deinit();
        const rep = parsed.value;
        const pending = self.takePending(rep.req) orelse {
            if (rep.ok) self.discardChannel(rep.chan);
            return;
        };
        defer pending.dropUnboundSave();
        if (!rep.ok) {
            dbg("link {s}: no server for req {d} (remote host has none installed)", .{ self.host, rep.req });
            return;
        }
        const mgr = registry.managerForTab(pending.tab_id) orelse {
            // Closed while the request was in flight; the channel's
            // server was spawned for nothing — take it down.
            self.discardChannel(rep.chan);
            return;
        };
        const tab = pending.resolve() orelse {
            self.discardChannel(rep.chan);
            return;
        };
        if (!self.ownsHost(tab)) {
            self.discardChannel(rep.chan);
            return;
        }
        dbg("link {s}: {s} root={s} chan={d}", .{ self.host, rep.name, rep.root, rep.chan });
        if (registry.findRemoteConn(self, rep.name, rep.root)) |existing| {
            // Two documents of one project raced their lsp_opens: keep
            // the first server, kill the duplicate.
            self.discardChannel(rep.chan);
            _ = mgr.bindTabToConn(tab, existing);
            return;
        }
        const conf = mgr.cfg() orelse {
            self.discardChannel(rep.chan);
            return;
        };
        const cn = registry.createRemoteConn(self, rep.name, rep.root, rep.chan, conf) orelse {
            self.discardChannel(rep.chan);
            return;
        };
        _ = mgr.bindTabToConn(tab, cn);
    }
};

// ======================================================================
// Tests
// ======================================================================

test "editorlsp link: Save As admits the new open before the old reply and rejects obsolete channels" {
    const t = std.testing;
    const a = t.allocator;
    const saved = registry.*;
    defer registry.* = saved;
    registry.* = .{ .alloc = a };
    defer registry.managers.deinit(a);
    defer registry.links.deinit(a);
    defer registry.conns.deinit(a);
    var view = @import("editorview.zig").EditorView{ .allocator = a, .pass = undefined, .widgets_dead = true };
    defer view.tabs.deinit(a);
    var mgr = Manager{ .view = &view, .alloc = a };
    registry.register(&mgr);
    var held: @import("editorfile.zig").TestDoc = undefined;
    try held.init(&view, "");
    defer held.deinit();
    const tab = &held.tab;
    tab.file.spec = @constCast("box:/old/a.zig");
    tab.file.language.lang = .zig;
    defer if (tab.lsp) |st| st.destroy();
    try view.tabs.append(a, tab);
    // A dead link suppresses transport writes; the reply dispatcher and
    // binding still run against the actual registry.
    var link = RemoteLink{ .host = @constCast("box"), .state = .dead };
    defer link.pending.deinit(a);
    try registry.links.append(a, &link);
    var dest = Conn{
        .name = @constCast("test"),
        .root = @constCast("/new"),
        .root_uri = @constCast("file:///new"),
        .remote = .{ .link = &link, .chan = 13 },
        .sess = @import("../lsp/session.zig").Session.init(a, undefined),
    };
    defer dest.sess.deinit();
    try registry.conns.append(a, &dest);
    try t.expectEqual(@as(?u32, 1), link.beginOpen(tab));
    mgr.detachTab(tab);
    tab.file.spec = @constCast("box:/new/b.zig");
    try t.expectEqual(@as(?u32, 2), link.beginOpen(tab));
    try t.expect(link.beginOpen(tab) == null);
    // The pending open has no TabState yet; the save must still snapshot.
    const snapshot = editorlsp.saveSnapshot(tab, a) orelse return error.TestUnexpectedResult;
    defer a.free(snapshot);
    mgr.onSaved(tab, snapshot);
    try t.expect(tab.lsp.?.talk.pending_save != null);
    // Unbound state left by a dropped link counts the same as none at all.
    tab.lsp.?.talk.clearPendingSave();
    a.free(editorlsp.saveSnapshot(tab, a) orelse return error.TestUnexpectedResult);
    mgr.onSaved(tab, snapshot);
    link.onLspReply("{\"req\":1,\"ok\":true,\"chan\":71,\"name\":\"test\",\"root\":\"/new\"}");
    try t.expect(tab.lsp.?.conn == null);
    try t.expectEqualStrings(snapshot, tab.lsp.?.talk.pending_save.?);
    link.onLspReply("{\"req\":2,\"ok\":true,\"chan\":72,\"name\":\"test\",\"root\":\"/new\"}");
    try t.expectEqual(&dest, tab.lsp.?.conn.?);
    try t.expectEqualStrings("file:///new/b.zig", tab.lsp.?.sync.uri);
    try t.expect(!link.hasOpen(tab));
    tab.file.spec = @constCast("elsewhere:/new/b.zig");
    try t.expect(link.beginOpen(tab) == null);
}

test "editorlsp link: the redial wait doubles up to its ceiling" {
    const t = std.testing;
    var link = RemoteLink{ .host = @constCast(@as([]const u8, "box")) };
    try t.expectEqual(BACKOFF_MIN_MS, link.backoff.fail(0));
    try t.expectEqual(BACKOFF_MIN_MS * 2, link.backoff.fail(0));
    for (0..30) |_| _ = link.backoff.fail(0);
    try t.expectEqual(BACKOFF_MAX_MS, link.backoff.delay_ms);
}

test "editorlsp link: a dead link is due only once its wait has passed" {
    const t = std.testing;
    var link = RemoteLink{ .host = @constCast(@as([]const u8, "box")) };
    link.state = .dead;
    link.backoff.retry_at_ms = 5_000;
    try t.expect(!link.due(4_999));
    try t.expect(link.due(5_000));
    link.state = .connecting;
    try t.expect(!link.due(9_999_999));
}

test "editorlsp link: a reply whose tab cannot bind retires the unreferenced remote connection" {
    const t = std.testing;
    const saved = registry.*;
    defer registry.* = saved;
    for ([_]bool{ false, true }) |fail_owned_uri| {
        registry.* = .{ .alloc = t.allocator };
        defer {
            registry.managers.clearRetainingCapacity();
            registry.noteFaceGone();
            registry.conns.deinit(t.allocator);
            registry.links.deinit(t.allocator);
            registry.managers.deinit(t.allocator);
        }
        const conf = Config{};
        var view = @import("editorview.zig").EditorView{
            .allocator = t.allocator,
            .pass = undefined,
            .widgets_dead = true,
            .standalone_config = &conf,
        };
        defer view.tabs.deinit(t.allocator);
        var mgr = Manager{ .view = &view, .alloc = t.allocator };
        registry.register(&mgr);
        var held: @import("editorfile.zig").TestDoc = undefined;
        try held.init(&view, "");
        defer held.deinit();
        const tab = &held.tab;
        tab.file.spec = @constCast("box:/new.zig");
        tab.file.language.lang = .zig;
        const st = editorlsp.TabState.create(t.allocator, tab) orelse return error.OutOfMemory;
        defer st.destroy();
        tab.lsp = st;
        try view.tabs.append(t.allocator, tab);
        try st.sync.setUri("file:///old.zig");
        var old = Conn{
            .name = @constCast("old"),
            .root = @constCast("/old"),
            .root_uri = @constCast("file:///old"),
            .sess = @import("../lsp/session.zig").Session.init(t.allocator, undefined),
            .refs = 1,
        };
        defer old.sess.deinit();
        st.conn = &old;
        st.talk.conn = &old;
        st.talk.bound = 1;
        st.sync.open = true;
        // The reply handler and registry lifecycle need no live transport;
        // a dead test link suppresses channel I/O during construction/removal.
        var link = RemoteLink{ .host = @constCast("box"), .state = .dead };
        defer link.pending.deinit(t.allocator);
        try t.expectEqual(@as(?u32, 1), link.beginOpen(tab));
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        if (fail_owned_uri) st.sync.alloc = failing.allocator() else mgr.alloc = failing.allocator();
        defer st.sync.alloc = t.allocator;
        defer mgr.alloc = t.allocator;
        link.onLspReply("{\"req\":1,\"ok\":true,\"chan\":77,\"name\":\"test\",\"root\":\"/new\"}");
        try t.expect(failing.has_induced_failure);
        try t.expectEqual(&old, st.conn.?);
        try t.expectEqualStrings("file:///old.zig", st.sync.uri);
        try t.expect(st.sync.open);
        try t.expectEqual(@as(usize, 1), old.refs);
        try t.expectEqual(@as(usize, 1), registry.conns.items.len);
        const orphan = registry.conns.items[0];
        try t.expect(orphan.remote != null and orphan.remote.?.chan == 77);
        try t.expect(orphan.closing and orphan.refs == 0 and orphan.remove_idle != 0);
        try editorlsp.testWaitForSourceRemoval(orphan.remove_idle);
        try t.expectEqual(@as(usize, 0), registry.conns.items.len);
    }
}
