//! Per-host mux connections and the fs wire.
//!
//! Remote connects run on a worker thread with a g_idle_add handback
//! (a dead host degrades ONE tab, never the GUI), and every ready
//! connection is watched with g_unix_fd_add so the GLib loop is never
//! blocked on a reply. Listings are subscriptions (open_view): this
//! module owns the request numbering, the pending-listing table, and
//! the reply/delta dispatch into the rest of the view.

const std = @import("std");
const rawname = @import("../../util/rawname.zig");
const c = @import("../../c.zig").c;
const colkeys = @import("../../filebrowser/colkeys.zig");
const colview = @import("colview.zig");
const mediacols = @import("mediacols.zig");
const opbatch = @import("opbatch.zig");
const muxclient = @import("../../mux/client.zig");
const logins = @import("../../mux/logins.zig");
const mux_wire = @import("../../mux/wire.zig");
const DrainHandle = @import("../../terminal.zig").DrainHandle;

const types = @import("types.zig");
const BTab = @import("types.zig").BTab;
const BrowserView = @import("view.zig").BrowserView;
const Dir = @import("types.zig").Dir;
const Entry = @import("types.zig").Entry;
const HostConn = @import("types.zig").HostConn;
const JobRow = @import("types.zig").JobRow;
const MAX_ATTR_COLUMNS = @import("render.zig").MAX_ATTR_COLUMNS;
const Pending = @import("types.zig").Pending;
const WireDelta = @import("types.zig").WireDelta;
const WireReply = @import("types.zig").WireReply;
const DeferredDeltas = @import("../../mux/fs_boundary.zig").Deferred;
const errorPhrase = @import("../../filebrowser/format.zig").errorPhrase;
const hostEq = @import("../../filebrowser/paths.zig").hostEq;
const cast = @import("../../util/cast.zig");
const Backoff = @import("../../util/backoff.zig").Backoff;
const clock = @import("../../util/clock.zig");
const hostlink = @import("../hostlink.zig");

/// The live (ready or connecting) connection for `host`, creating
/// one when needed. Dead connections are skipped, so navigating
/// again after a drop reconnects. null on immediate failure.
///
/// A view never dials for itself: it rides a lending pane's session
/// connection to that pane's host, else the process's shared link to
/// the host (`ui/hostlink.zig`), which a second file-manager pane, a
/// picker or a reopened picker on the same host joins instead of
/// dialing again.
pub fn hostConnFor(self: *BrowserView, host: ?[]const u8) ?*HostConn {
    return hostConnBy(self, host, .user);
}

/// `hostConnFor` for whoever wants it (`logins.zig` says who has to wait).
/// @return null also for a dial on the side that has to: nothing is said of one that nobody knows about.
pub fn hostConnBy(self: *BrowserView, host: ?[]const u8, who: logins.Who) ?*HostConn {
    if (liveConn(self, host)) |hc| return hc;
    if (self.lender) |lender| {
        if (hostEq(lender.host, host)) return leaseHostConn(self, lender.drain, host);
    }
    if (who == .aside and hostlink.resting(host)) return null;
    return sharedHostConn(self, host, who);
}

fn liveConn(self: *BrowserView, host: ?[]const u8) ?*HostConn {
    for (self.conns.items) |hc| {
        if (hc.state != .dead and hostEq(hc.host, host)) return hc;
    }
    return null;
}

/// A HostConn with no connection yet, listed on the view.
pub fn newHostConn(self: *BrowserView, host: ?[]const u8) ?*HostConn {
    const hc = self.allocator.create(HostConn) catch return null;
    hc.* = .{
        .view = self,
        .host = if (host) |h| (self.allocator.dupe(u8, h) catch {
            self.allocator.destroy(hc);
            return null;
        }) else null,
        .conn = .{ .allocator = self.allocator, .fd = -1 },
    };
    self.conns.append(self.allocator, hc) catch {
        if (hc.host) |h| self.allocator.free(h);
        self.allocator.destroy(hc);
        return null;
    };
    return hc;
}

/// A HostConn on the process's shared link to `host`.
fn sharedHostConn(self: *BrowserView, host: ?[]const u8, who: logins.Who) ?*HostConn {
    const hc = newHostConn(self, host) orelse return null;
    hc.lease = .{ .shared = .{
        .ctx = @ptrCast(hc),
        .on_frame = &onLentFrame,
        .on_lost = &onLentLost,
        .on_ready = &onSharedReady,
        .on_failed = &onSharedFailed,
    } };
    var opts: hostlink.DialOptions = .{ .who = who, .window = self.ownerWindow() };
    var cfg: ?@import("../../config.zig").Config = null;
    defer if (cfg) |*loaded| loaded.deinit();
    if (host != null) {
        // Only a remote dial reads the transport settings; the options
        // are copied by the link before the config goes away.
        cfg = @import("../../config.zig").Config.load(self.allocator);
        if (cfg.?.udpRange()) |range| opts.port_range = range;
        opts.tor_socks_endpoint = cfg.?.mux_tor_socks_endpoint;
    }
    switch (hostlink.lease(host, &hc.lease.?.shared, opts)) {
        .ready => self.wireReady(hc),
        .connecting => self.setStatusFmt("connecting to {s}…", .{hc.label()}),
        .dead => {
            hc.state = .dead;
            if (host == null) {
                self.setStatus("local daemon unreachable");
            } else {
                self.setStatusFmt("cannot start connection to {s}", .{hc.label()});
                self.scheduleReconnect(host.?);
            }
        },
    }
    return hc;
}

/// The shared link to a connecting host came up.
fn onSharedReady(ctx: *anyopaque) void {
    const hc: *HostConn = @ptrCast(@alignCast(ctx));
    const view = hc.view;
    if (view.widgets_dead or hc.state != .connecting) return;
    view.wireReady(hc);
    const conn = hc.io();
    const remote = muxclient.RemoteSpec.parse(hc.host orelse return);
    if (conn.buildStale()) {
        // It is busy, or no newer build is installed there. Serving old
        // code silently is how "the fix didn't work" happens. Say it.
        view.setStatusFmt("{s} runs an older build of sketerm than this one", .{remote.host});
    } else if (muxclient.udpUpgradeEligible(hc.host.?) and conn.transport == .ssh) {
        view.setStatusFmt("UDP unavailable; connected to {s} over SSH", .{remote.host});
    } else {
        view.setStatusFmt("connected to {s} over {s}", .{ remote.host, @tagName(conn.transport) });
    }
}

/// The shared link's dial failed.
fn onSharedFailed(ctx: *anyopaque) void {
    const hc: *HostConn = @ptrCast(@alignCast(ctx));
    const view = hc.view;
    hc.state = .dead;
    if (view.widgets_dead) return;
    var buf: [512]u8 = undefined;
    const why = logins.sentence(&buf, hc.host orelse "", hc.label());
    view.setStatusFmt("{s}", .{why});
    view.pumpCopyAcks();
    // Local PDF renders parked on this connection will never start.
    view.previewHostDied(hc);
    // The listings queued while connecting will never be answered.
    // Without this the tabs that asked for them sit at "Listing..."
    // for good, which reads like a slow host rather than a dead one.
    view.failPendingListings(hc, why);
    // A mount that was to be browsed through this host stays one, and says so.
    @import("mountbypass.zig").hostDied(view, hc);
    // Last, for it may say that the host is given up.
    if (hc.host) |h| view.scheduleReconnect(h);
}

/// A HostConn riding the lender pane's session connection instead of a
/// dial of its own. While the lane cannot be lent (the session is
/// reconnecting, or another view holds it) the host is dead and the
/// reconnect timer asks again; this view never dials the lender's host.
fn leaseHostConn(self: *BrowserView, drain: DrainHandle, host: ?[]const u8) ?*HostConn {
    const hc = newHostConn(self, host) orelse return null;
    hc.lease = .{ .pane = .{ .ctx = @ptrCast(hc), .on_frame = &onLentFrame, .on_lost = &onLentLost } };
    const lent = if (drain.resolve()) |t| t.lendFsLane(&hc.lease.?.pane) else false;
    if (!lent) {
        hc.state = .dead;
        self.setStatusFmt("waiting for the session's connection to {s}", .{hc.label()});
        if (host) |h| self.scheduleReconnect(h);
        return hc;
    }
    self.wireReady(hc);
    return hc;
}

/// A frame of the lent lane, dispatched exactly as an own drain would.
fn onLentFrame(ctx: *anyopaque, ftype: mux_wire.FrameType, payload: []const u8) void {
    const hc: *HostConn = @ptrCast(@alignCast(ctx));
    const self = hc.view;
    if (self.widgets_dead or hc.state != .ready) return;
    var effects: FrameEffects = .{};
    feedFrame(self, hc, ftype, payload, &effects);
    if (!self.widgets_dead) finishFrames(self, effects);
}

/// The lender's transport went away: the lane and every view on it died.
fn onLentLost(ctx: *anyopaque) void {
    const hc: *HostConn = @ptrCast(@alignCast(ctx));
    if (hc.state != .ready) return;
    if (hc.view.widgets_dead) {
        hc.state = .dead;
        return;
    }
    hc.view.hostDied(hc);
}

/// A view on a borrowed connection is going away while the connection
/// stays up for others: end what it holds on the daemon (directory
/// subscriptions, a streaming query), which a socket close used to end.
pub fn releaseTabOnLease(self: *BrowserView, tab: *BTab) void {
    const hc = tab.hc;
    if (hc.lease == null or hc.state != .ready) return;
    closeViewOf(self, hc, tab.root);
    for (tab.subdirs.items) |d| closeViewOf(self, hc, d);
    for (tab.ancestors.items) |d| closeViewOf(self, hc, d);
    if (tab.query) |tq| if (tq.job != 0 and tq.hc.state == .ready) {
        tq.hc.io().queueJson(.fs_op, .{ .req = nextReq(self), .op = "job_cancel", .job = tq.job }) catch {};
        self.ensureWriteFlush(tq.hc);
    };
}

/// Refuse every in-flight listing on `hc`, recording `reason` where
/// the listing was going to be shown. A dropped listing that leaves no
/// trace is indistinguishable from a directory that is still loading.
pub fn failPendingListings(self: *BrowserView, hc: *HostConn, reason: []const u8) void {
    var i: usize = 0;
    while (i < self.pending.items.len) {
        const p = self.pending.items[i];
        if (p.hc != hc) {
            i += 1;
            continue;
        }
        if (p.navigation != null) {
            if (p.navigation_generation == p.tab.navigation_generation) p.tab.setNavError(reason);
        } else if (!p.dir.loaded) {
            p.dir.setLoadError(reason);
        }
        self.dropPending(i);
    }
    for (self.tabs.items) |tab| {
        const tq = tab.query orelse continue;
        if (tq.hc != hc) continue;
        if (tq.queued) {
            tab.root.setLoadError(reason);
        } else if (!tq.ended) {
            tab.root.loaded = true;
            tab.root.streaming = false;
            tq.ended = true;
            tq.failed = true;
        }
    }
    self.renderCurrent();
}

/// Make a freshly connected HostConn live: non-blocking fd, GLib
/// watch, and flush every request that queued while connecting.
pub fn wireReady(self: *BrowserView, hc: *HostConn) void {
    hc.state = .ready;
    // A lent connection is read (and watched) by its Terminal.
    if (hc.lease == null) {
        hc.conn.setNonBlocking();
        hc.watch_id = c.g_unix_fd_add(
            hc.conn.fd,
            c.G_IO_IN | c.G_IO_HUP | c.G_IO_ERR,
            @ptrCast(&onFdReadable),
            @ptrCast(hc),
        );
    }
    for (self.pending.items) |p| {
        if (p.sent or p.hc != hc) continue;
        self.sendListingOp(p);
    }
    // Tabs stranded on a DEAD HostConn to this same host adopt the
    // fresh connection and re-subscribe their views (the old view
    // subscriptions died with the old socket).
    for (self.tabs.items) |tab| {
        if (tab.hc != hc and tab.hc.state == .dead and hostEq(tab.hc.host, hc.host))
            rebindTab(self, tab, hc);
        if (tab.hc == hc) _ = @import("search.zig").dispatchQueuedQuery(self, tab);
    }
    self.clearReconnect(hc.host);
    // The overlay for the visible tab was skipped while this host was
    // still connecting (nothing to send it to); ask now that there is.
    if (self.currentTab()) |tab| {
        if (tab.hc == hc) self.refreshGitForced(tab);
    }
    self.requestHostDirs(hc);
    @import("mountbypass.zig").hostReady(self, hc);
    @import("preview.zig").previewHostReady(self, hc);
    self.pumpTransferQueue();
    self.pumpCopyQueue();
    self.pumpDeferredTransfers();
    @import("jobs.zig").pumpCopyAcks(self);
    // Warm the host's FUSE mount NOW, while the user is still
    // browsing: the mount helper's own connect (ssh auth, deploy
    // check) is the whole latency of the first double-click open.
    // A picker never opens what it lists, so it dials nothing extra.
    if (self.picker == null) {
        if (hc.host) |host| _ = @import("../hostmount.zig").ensure(self.allocator, host);
    }
    self.renderCurrent();
}

/// Used both by readiness and an explicit retry while the replacement dials.
pub fn rebindTab(self: *BrowserView, tab: *BTab, hc: *HostConn) void {
    tab.hc = hc;
    @import("diskusage.zig").rebind(tab, hc);
    tab.free_req = 0;
    tab.free_dirty = false;
    tab.free_bytes = null;
    // Results belong to a query/collection, not an open_view subscription.
    if (!tab.root.isFlat() and tab.root.archive.len == 0)
        self.resubscribeDir(tab, tab.root);
    if (tab.query) |tq| if (tq.queued) {
        tq.hc = hc;
        tab.root.clearLoadError();
    };
    for (tab.subdirs.items) |d| self.resubscribeDir(tab, d);
    for (tab.ancestors.items) |d| self.resubscribeDir(tab, d);
}

/// One host being re-dialed after a drop, with backoff. Owned by
/// BrowserView.reconnects; the timer holds the pointer.
pub const Reconnect = struct {
    view: *BrowserView,
    /// Null is this computer.
    host: ?[]u8,
    /// Its `attempts` count the dials made.
    backoff: Backoff = RECONNECT,
    source: c.guint = 0,

    pub fn destroy(self: *Reconnect, allocator: std.mem.Allocator) void {
        if (self.source != 0) _ = c.g_source_remove(self.source);
        if (self.host) |h| allocator.free(h);
        allocator.destroy(self);
    }

    fn name(self: *const Reconnect) []const u8 {
        return self.host orelse "local";
    }

    /// Re-arm the tick after the wait the dials so far impose.
    fn arm(self: *Reconnect) void {
        self.source = c.g_timeout_add(@intCast(self.backoff.next()), @ptrCast(&onReconnectTick), @ptrCast(self));
    }
};

/// Re-dial delays (5 s, 10 s, then 20 s); after three dials the host stays
/// dead until the user refreshes or navigates (every dial may spawn a real
/// ssh). The first is never earlier than the transfer retry floor.
const RECONNECT = Backoff{ .min_ms = 5_000, .max_ms = 20_000, .limit = 3 };

/// The daemon of this computer went away: mostly it made room for a newer
/// build, which answers in well under a second.
const RECONNECT_LOCAL = Backoff{ .min_ms = 300, .max_ms = 5_000, .limit = 4 };

/// A connection dropped while tabs were on it: retry by timer so a
/// rebooted host comes back without the user re-navigating.
pub fn scheduleReconnect(self: *BrowserView, host: ?[]const u8) void {
    if (host) |h| if (dials(self, h) and logins.givenUp(h)) return giveUp(self, h);
    for (self.reconnects.items) |r| {
        if (hostEq(r.host, host)) return;
    }
    const r = self.allocator.create(Reconnect) catch return;
    r.* = .{
        .view = self,
        .host = if (host) |h| self.allocator.dupe(u8, h) catch {
            self.allocator.destroy(r);
            return;
        } else null,
        .backoff = if (host == null) RECONNECT_LOCAL else RECONNECT,
    };
    self.reconnects.append(self.allocator, r) catch {
        r.destroy(self.allocator);
        return;
    };
    r.arm();
}

/// Whether a connection to `host` is a login of this view: the pane that
/// lends it one logs in for itself.
fn dials(self: *BrowserView, host: []const u8) bool {
    return if (self.lender) |lender| !hostEq(lender.host, host) else true;
}

/// The host stays dead until the user asks for it.
fn giveUp(self: *BrowserView, host: []const u8) void {
    var buf: [512]u8 = undefined;
    self.setStatusFmt("{s} -- refresh to retry", .{logins.sentence(&buf, host, host)});
    self.clearReconnect(host);
}

pub fn clearReconnect(self: *BrowserView, host: ?[]const u8) void {
    for (self.reconnects.items, 0..) |r, i| {
        if (!hostEq(r.host, host)) continue;
        _ = self.reconnects.orderedRemove(i);
        r.destroy(self.allocator);
        return;
    }
}

fn onReconnectTick(user: ?*anyopaque) callconv(.c) c.gboolean {
    const r = cast.userData(Reconnect, user);
    const self = r.view;
    r.source = 0;
    if (self.widgets_dead) return 0;
    // A ready connection ends the retry. A slow dial does not: keep
    // this record (and its spent-attempt count) until its handback says
    // success or failure, instead of resetting the bound per dial.
    for (self.conns.items) |hc| {
        if (!hostEq(hc.host, r.host)) continue;
        if (hc.state == .ready) {
            self.clearReconnect(r.host);
            return 0;
        }
        if (hc.state == .connecting) {
            r.arm();
            return 0;
        }
    }
    // Still worth dialing? Tabs and durable deferred transfers both
    // retain a reason to reconnect; neither may spin a worker directly
    // from a failed connection handback.
    var stranded = false;
    for (self.tabs.items) |tab| {
        if (tab.hc.state == .dead and hostEq(tab.hc.host, r.host)) stranded = true;
    }
    for (self.deferred_transfers.items) |d| {
        if ((d.src_hc.state == .dead and hostEq(d.src_hc.host, r.host)) or
            (d.dst_hc.state == .dead and hostEq(d.dst_hc.host, r.host)) or
            (d.coordinator != null and d.coordinator.?.state == .dead and hostEq(d.coordinator.?.host, r.host)))
            stranded = true;
    }
    if (!stranded) {
        self.clearReconnect(r.host);
        return 0;
    }
    if (r.host) |h| {
        if (r.backoff.exhausted() or (dials(self, h) and logins.givenUp(h))) {
            giveUp(self, h);
            return 0;
        }
        if (dials(self, h) and logins.held(h, .itself)) {
            r.arm();
            return 0;
        }
    } else if (r.backoff.exhausted()) {
        self.setStatus("gave up reconnecting to local -- refresh to retry");
        self.clearReconnect(null);
        return 0;
    }
    _ = r.backoff.fail(clock.nowMs());
    self.setStatusFmt("reconnecting to {s} (attempt {d})…", .{ r.name(), r.backoff.attempts });
    var host_buf: [512]u8 = undefined;
    const h = r.host orelse {
        // Answered at once, and a success has retired `r` on the way.
        const hc = self.hostConnFor(null);
        if (hc != null and hc.?.state == .ready) self.setStatus("connected to local again") else r.arm();
        return 0;
    };
    const n = @min(h.len, host_buf.len);
    @memcpy(host_buf[0..n], h[0..n]);
    // First, since a dial that fails at once may end `r`.
    r.arm();
    _ = hostConnBy(self, host_buf[0..n], .itself);
    return 0;
}

/// Ask the host to identify its own directories -- once per
/// connection, at connect time so the answer is there before the
/// first menu needs it.
///
/// This is the single `homedir` request path. templates.zig used to
/// issue its own because this one was never sent (the request number
/// was read and cleared but never assigned), which left two request
/// paths for one reply. Callers read the answer off the HostConn.
pub fn requestHostDirs(self: *BrowserView, hc: *HostConn) void {
    if (hc.dirs_known or hc.dirs_req != 0 or hc.state != .ready) return;
    hc.dirs_req = self.nextReq();
    self.sendOp(hc, .{ .req = hc.dirs_req, .op = "homedir", .path = "/" });
}

/// Copy the reply's user directories onto the connection (all-or-nothing).
fn adoptUserDirs(self: *BrowserView, hc: *HostConn, wire: []const types.WireUserDir) void {
    const list = self.allocator.alloc(types.UserDirEntry, wire.len) catch return;
    var n: usize = 0;
    errdefer_free: {
        for (wire) |w| {
            const label = self.allocator.dupe(u8, w.label) catch break :errdefer_free;
            const path = self.allocator.dupe(u8, w.path) catch {
                self.allocator.free(label);
                break :errdefer_free;
            };
            list[n] = .{ .label = label, .path = path };
            n += 1;
        }
        hc.user_dirs = list;
        return;
    }
    for (list[0..n]) |d| {
        self.allocator.free(d.label);
        self.allocator.free(d.path);
    }
    self.allocator.free(list);
}

/// Connection died: fail its transfers FIRST (they hold *Conn),
/// then release the socket. Tabs keep referencing the dead
/// HostConn; navigating again reconnects.
const LostTransfer = struct { token: []u8, attempt_started: bool };

fn rememberTransferLoss(self: *BrowserView, list: *std.ArrayList(LostTransfer), token: []const u8, attempt_started: bool) void {
    for (list.items) |*existing| if (std.mem.eql(u8, existing.token, token)) {
        existing.attempt_started = existing.attempt_started or attempt_started;
        return;
    };
    const owned = self.allocator.dupe(u8, token) catch return;
    list.append(self.allocator, .{ .token = owned, .attempt_started = attempt_started }) catch self.allocator.free(owned);
}

fn rememberRedispatch(self: *BrowserView, list: *std.ArrayList([]u8), token: []const u8) void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, token)) return;
    const owned = self.allocator.dupe(u8, token) catch return;
    list.append(self.allocator, owned) catch self.allocator.free(owned);
}

pub fn hostDied(self: *BrowserView, hc: *HostConn) void {
    @import("diskusage.zig").hostDied(self, hc);
    var retry_after_loss: std.ArrayList(LostTransfer) = .empty;
    var redispatch_acks: std.ArrayList([]u8) = .empty;
    defer {
        for (retry_after_loss.items) |lost| self.allocator.free(lost.token);
        retry_after_loss.deinit(self.allocator);
        for (redispatch_acks.items) |token| self.allocator.free(token);
        redispatch_acks.deinit(self.allocator);
    }
    mediacols.hostDied(self, hc);
    // In-flight listings can never be answered. A navigation
    // request also OWNS its candidate directory until it commits,
    // so dropping it here is what frees it -- and whatever was
    // waiting for one is told why it is not coming.
    var lost_buf: [256]u8 = undefined;
    const lost = std.fmt.bufPrint(&lost_buf, "connection to {s} lost", .{hc.label()}) catch "connection lost";
    self.failPendingListings(hc, lost);
    var i: usize = 0;
    while (i < self.transfers.items.len) {
        const t = self.transfers.items[i];
        if (t.src_hc == hc or t.dst_hc == hc) {
            self.setStatusFmt("transfer failed: connection to {s} lost", .{hc.label()});
            if (t.upload_watch) |wt| wt.uploading = false;
            if (t.token) |token| rememberTransferLoss(self, &retry_after_loss, token, t.started);
            t.x.deinit();
            self.allocator.free(t.label);
            t.freeExtras(self.allocator);
            self.allocator.destroy(t);
            _ = self.transfers.orderedRemove(i);
        } else i += 1;
    }
    i = 0;
    while (i < self.pending_jobs.items.len) {
        const pj = self.pending_jobs.items[i];
        if (pj.hc != hc or pj.retry == null) {
            i += 1;
            continue;
        }
        if (pj.retry) |retry| {
            rememberTransferLoss(self, &retry_after_loss, retry.token, true);
            retry.destroy(self.allocator);
        }
        self.allocator.free(pj.label);
        self.allocator.destroy(pj);
        _ = self.pending_jobs.orderedRemove(i);
    }
    i = 0;
    while (i < self.drop_probes.items.len) {
        const probe = self.drop_probes.items[i];
        if (probe.dst_hc != hc and probe.src_hc != hc) {
            i += 1;
            continue;
        }
        _ = self.drop_probes.orderedRemove(i);
        if (probe.manifest_token) |token| self.settleUserBatch(token);
        probe.destroy(self.allocator);
        self.setStatus("drop canceled because a host disconnected");
    }
    i = 0;
    while (i < self.jobs.items.len) {
        const row = self.jobs.items[i];
        if (row.hc != hc or row.retry == null or row.terminal()) {
            i += 1;
            continue;
        }
        if (row.retry) |retry| {
            rememberTransferLoss(self, &retry_after_loss, retry.token, true);
            retry.destroy(self.allocator);
        }
        self.allocator.free(row.label);
        self.allocator.destroy(row);
        _ = self.jobs.orderedRemove(i);
    }
    i = 0;
    while (i < self.copy_acks.items.len) {
        const ack = self.copy_acks.items[i];
        if (ack.hc != hc) {
            i += 1;
            continue;
        }
        rememberRedispatch(self, &redispatch_acks, ack.token);
        self.allocator.free(ack.token);
        _ = self.copy_acks.orderedRemove(i);
    }
    i = 0;
    while (i < self.retry_pending.items.len) {
        const retry = self.retry_pending.items[i];
        if (retry.coordinator != hc and retry.src_hc != hc and retry.dst_hc != hc) {
            i += 1;
            continue;
        }
        rememberTransferLoss(self, &retry_after_loss, retry.token, false);
        _ = self.retry_pending.orderedRemove(i);
        retry.destroy(self.allocator);
    }
    @import("ops.zig").abandonRenameRuns(self, hc);
    opbatch.hostDied(self, hc);
    i = 0;
    while (i < self.pending_history.items.len) {
        const ph = self.pending_history.items[i];
        if (ph.hc == hc) {
            ph.op.destroy(self.allocator);
            _ = self.pending_history.orderedRemove(i);
            self.history_busy = false;
            self.setStatus("history outcome unknown after connection loss");
        } else i += 1;
    }
    for (self.pending_jobs.items) |pj| {
        if (pj.hc == hc and pj.history_op != null) {
            pj.history_op.?.destroy(self.allocator);
            pj.history_op = null;
            pj.history_direction = null;
            self.history_busy = false;
        }
    }
    for (self.jobs.items) |job| {
        if (job.hc == hc and job.history_op != null) {
            job.history_op.?.destroy(self.allocator);
            job.history_op = null;
            job.history_direction = null;
            self.history_busy = false;
        }
    }
    self.previewHostDied(hc);
    self.endProbesFor(hc, "host connection lost");
    if (self.git_rhc == hc) {
        self.git_rhc = null;
        self.git_rreq = 0;
        self.git_rjob = 0;
    }
    if (self.diff.hc == hc) {
        self.diff.hc = null;
        self.diff.req = 0;
        self.diff.job = 0;
    }
    if (self.attr_request) |request| {
        if (request.hc == hc) self.endAttrRequest();
    }
    if (self.snap_request) |sr| {
        if (sr.hc == hc) @import("props.zig").snapDegrade(self);
    }
    i = 0;
    while (i < self.remote_thumbs.items.len) {
        const rt = self.remote_thumbs.items[i];
        if (rt.hc == hc or rt.via == hc) {
            _ = self.remote_thumbs.orderedRemove(i);
            rt.destroy(self.allocator);
        } else i += 1;
    }
    i = 0;
    while (i < self.remote_thumb_queue.items.len) {
        const rt = self.remote_thumb_queue.items[i];
        if (rt.hc == hc) {
            _ = self.remote_thumb_queue.orderedRemove(i);
            rt.destroy(self.allocator);
        } else i += 1;
    }
    self.pumpRemoteThumbs();
    hc.watch_id = 0;
    if (hc.write_watch_id != 0) {
        _ = c.g_source_remove(hc.write_watch_id);
        hc.write_watch_id = 0;
    }
    if (hc.drain_idle != 0) {
        _ = c.g_source_remove(hc.drain_idle);
        hc.drain_idle = 0;
    }
    // A lent connection belongs to its Terminal: end the lease, never close it.
    if (hc.lease) |*l| l.release() else hc.conn.deinit();
    hc.pending_mutations.clearAndFree(self.allocator);
    hc.state = .dead;
    // Tabs browsing a mount through this host go back to the mount
    // path before the stranded-tab reconnect logic can see them.
    @import("mountbypass.zig").hostDied(self, hc);
    self.pumpCopyQueue();
    if (self.transfer_service) |service| {
        for (retry_after_loss.items) |transfer_loss| {
            if (service.recordMediatedTransportLoss(transfer_loss.token, lost, transfer_loss.attempt_started))
                _ = @import("jobs.zig").scheduleMediatedRetry(self, transfer_loss.token);
        }
        for (redispatch_acks.items) |token| service.redispatchMediated(token, .itself);
    }
    self.renderJobs();
    // A host with tabs still on it gets re-dialed by timer. So does this
    // computer: without it a listing went on without news of its folder.
    var stranded = false;
    for (self.tabs.items) |tab| {
        if (tab.hc == hc) stranded = true;
    }
    for (self.deferred_transfers.items) |d| {
        if (d.src_hc == hc or d.dst_hc == hc or d.coordinator == hc) stranded = true;
    }
    if (stranded) {
        self.setStatusFmt("connection to {s} lost — reconnecting…", .{hc.label()});
        self.scheduleReconnect(hc.host);
        return;
    }
    self.setStatusFmt("connection to {s} lost — navigate to reconnect", .{hc.label()});
}

pub fn sendOp(self: *BrowserView, hc: *HostConn, args: anytype) void {
    _ = self.sendOpOk(hc, args);
}

pub const SendResult = enum { ok, transport, setup };

pub fn sendOpOk(self: *BrowserView, hc: *HostConn, args: anytype) bool {
    return self.sendOpResult(hc, args) == .ok;
}

// Only these verbs can rely on the fallback toast. Reads, listings and
// job starts have dedicated consumers which may retire before the reply.
fn needsMutationFallback(op: []const u8) bool {
    for ([_][]const u8{
        "mkdir",      "create",   "rename", "delete", "hardlink",   "symlink",
        "tag_set",    "attr_set", "chmod",  "chown",  "job_cancel", "job_pause",
        "job_resume", "unlink",   "rmdir",
    }) |verb| if (std.mem.eql(u8, op, verb)) return true;
    return false;
}

/// One request to the file service. A name that is no text leaves here as the bytes it is (`rawname`).
fn queueFs(self: *BrowserView, hc: *HostConn, args: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    try hc.io().queueJson(.fs_op, try rawname.bytesIn(arena.allocator(), args));
}

pub fn sendOpResult(self: *BrowserView, hc: *HostConn, args: anytype) SendResult {
    if (hc.state != .ready) {
        self.setStatusFmt("not connected to {s}", .{hc.label()});
        return .transport;
    }
    const track = args.req != 0 and needsMutationFallback(args.op);
    if (track) hc.pending_mutations.ensureUnusedCapacity(self.allocator, 1) catch {
        self.setStatus("could not track filesystem request");
        return .setup;
    };
    queueFs(self, hc, args) catch |err| {
        if (err == error.WriteFailed) {
            self.setStatus("daemon connection lost");
            return .transport;
        }
        self.setStatusFmt("could not queue filesystem request: {s}", .{@errorName(err)});
        return .setup;
    };
    if (track) hc.pending_mutations.putAssumeCapacity(args.req, {});
    self.ensureWriteFlush(hc);
    return .ok;
}

pub fn closeViewOf(self: *BrowserView, hc: *HostConn, dir: *Dir) void {
    if (dir.view_id == 0 or hc.state != .ready) return;
    hc.io().queueJson(.fs_op, .{
        .req = @as(u32, 0),
        .op = "close_view",
        .view = dir.view_id,
    }) catch {};
    self.ensureWriteFlush(hc);
}

/// Sends on the GUI thread only queue (a stalled host must degrade
/// its own pane, never wedge the GLib loop on POLLOUT): whenever a
/// send leaves a wbuf remainder, a writable-fd watch finishes the
/// delivery.
pub fn ensureWriteFlush(self: *BrowserView, hc: *HostConn) void {
    _ = self;
    if (hc.state != .ready) return;
    if (hc.lease) |*l| return l.flush();
    if (hc.write_watch_id != 0) return;
    if (hc.conn.wbuf.items.len == 0) return;
    hc.write_watch_id = c.g_unix_fd_add(
        hc.conn.fd,
        c.G_IO_OUT | c.G_IO_HUP | c.G_IO_ERR,
        @ptrCast(&onFdWritable),
        @ptrCast(hc),
    );
}

/// The read watch normally removes itself by returning 0 from
/// onFdReadable; a death discovered on the WRITE side must remove it
/// explicitly or it keeps firing on a dead fd.
fn dropReadWatch(hc: *HostConn) void {
    if (hc.watch_id != 0) {
        _ = c.g_source_remove(hc.watch_id);
        hc.watch_id = 0;
    }
}

fn onFdWritable(fd: c_int, cond: c.GIOCondition, user: ?*anyopaque) callconv(.c) c.gboolean {
    _ = fd;
    const hc = cast.userData(HostConn, user);
    const self = hc.view;
    if (self.widgets_dead) {
        hc.write_watch_id = 0;
        return 0;
    }
    if (cond & (c.G_IO_HUP | c.G_IO_ERR) != 0) {
        hc.write_watch_id = 0;
        dropReadWatch(hc);
        self.hostDied(hc);
        return 0;
    }
    hc.conn.flushQueued() catch {
        hc.write_watch_id = 0;
        dropReadWatch(hc);
        self.hostDied(hc);
        return 0;
    };
    if (hc.conn.wbuf.items.len == 0) {
        hc.write_watch_id = 0;
        return 0;
    }
    return 1;
}

/// The tab's EXTENDED-ATTRIBUTE columns as the wire's
/// comma-separated request. Empty when the tab shows none, so
/// ordinary listings pay nothing for the feature.
///
/// Media columns are deliberately absent: their values are not
/// xattrs, they come from a batched media_meta job (mediacols.zig).
/// That is also why Entry.attrs stays dense over the XATTR columns
/// only, and colkeys.subIndex maps a column position into it.
pub fn attrSpec(self: *BrowserView, tab: *BTab, buf: []u8) []const u8 {
    var emblem_names: [MAX_ATTR_COLUMNS][]const u8 = undefined;
    const wanted = self.emblems.attrNames(&emblem_names);
    const xattr_columns = colkeys.countOf(tab.attr_columns.items, .xattr);
    if (xattr_columns == 0 and wanted.len == 0) return "";
    var w = std.Io.Writer.fixed(buf);
    var n: usize = 0;
    for (tab.attr_columns.items) |name| {
        if (colkeys.sourceOf(name) != .xattr) continue;
        if (n > 0) w.writeByte(',') catch break;
        w.writeAll(name) catch break;
        n += 1;
    }
    // Emblem attributes ride the same listing; the column values
    // stay first so row rendering can index by column position.
    for (wanted) |name| {
        var dup = false;
        for (tab.attr_columns.items) |col| {
            if (colkeys.sourceOf(col) != .xattr) continue;
            if (std.mem.eql(u8, col, name)) dup = true;
        }
        if (dup or n >= MAX_ATTR_COLUMNS) continue;
        if (n > 0) w.writeByte(',') catch break;
        w.writeAll(name) catch break;
        n += 1;
    }
    return w.buffered();
}

pub fn sendListingOp(self: *BrowserView, p: *Pending) void {
    p.sent = true;
    var spec_buf: [1024]u8 = undefined;
    const attrs = self.attrSpec(p.tab, &spec_buf);
    switch (p.op) {
        .open_view => self.sendOp(p.hc, .{
            .req = p.req,
            .op = "open_view",
            .path = p.dir.path,
            .view = p.dir.view_id,
            .attrs = attrs,
            .raw_names = true,
        }),
        .list => self.sendOp(p.hc, .{
            .req = p.req,
            .op = "list",
            .path = p.dir.path,
            .view = p.dir.view_id,
            .attrs = attrs,
            .raw_names = true,
        }),
    }
    // Free space rides every root listing: navigation, reload and
    // resync all keep the status line's figure current for cheap.
    if (p.dir == p.tab.root) self.requestFreeSpace(p.tab);
}

/// Coalesced statfs refresh for one tab's current root.
pub fn requestFreeSpace(self: *BrowserView, tab: *BTab) void {
    if (tab.free_req != 0) {
        tab.free_dirty = true;
        return;
    }
    if (tab.hc.state != .ready) return;
    tab.free_dirty = false;
    tab.free_req = self.nextReq();
    self.sendOp(tab.hc, .{ .req = tab.free_req, .op = "statfs", .path = tab.root.path });
}

const FreeSpaceReply = struct {
    bytes: ?u64,
    refresh: bool,
};

fn freeSpaceReply(ok: bool, bavail: u64, frsize: u64, dirty: bool) FreeSpaceReply {
    if (dirty) return .{ .bytes = null, .refresh = true };
    const bytes = if (ok and frsize > 0 and bavail <= std.math.maxInt(u64) / frsize)
        bavail * frsize
    else
        null;
    return .{ .bytes = bytes, .refresh = false };
}

/// Subscribe a directory and start collecting its listing. When
/// the tab's host is still connecting, the request queues and the
/// connect handback sends it.
pub fn openDir(self: *BrowserView, tab: *BTab, dir: *Dir) void {
    self.queueListing(tab, dir, .open_view);
}

/// Refetch a live dir's entries without dropping its view (the
/// resync path): one-shot `list` reusing the Pending accumulator. One that
/// was refused has no view, and what a `list` shows would never change.
pub fn refreshDir(self: *BrowserView, tab: *BTab, dir: *Dir) void {
    if (dir.unopened) self.resubscribeDir(tab, dir) else self.queueListing(tab, dir, .list);
}

/// Reload in place: reconnect without navigating or moving either history stack.
pub fn refreshTab(self: *BrowserView, tab: *BTab) void {
    self.clearFailureCaches();
    if (tab.hc.state == .dead) {
        const hc = self.hostConnFor(tab.hc.host) orelse return;
        // Local autostart may already have rebound the tab in wireReady.
        if (hc.state != .dead and tab.hc != hc) rebindTab(self, tab, hc);
    } else {
        if (!tab.root.isFlat() and tab.root.archive.len == 0)
            self.refreshDir(tab, tab.root);
        for (tab.subdirs.items) |d| self.refreshDir(tab, d);
        for (tab.ancestors.items) |d| self.refreshDir(tab, d);
    }
    _ = @import("search.zig").dispatchQueuedQuery(self, tab);
    self.renderTab(tab);
    if (!self.widgets_dead) {
        self.syncPathEntry(tab);
        self.refreshGitForced(tab);
    }
}

test "refresh reconnects in place and restores and refreshes Miller ancestors" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Refresh uses caches and listing metadata even with rendering fenced off.
    var view = BrowserView{
        .allocator = a,
        .pane = null,
        .widgets_dead = true,
        .thumb_failed = std.StringHashMap(void).init(a),
        .emblems = .{
            .arena = std.heap.ArenaAllocator.init(a),
            .list = &.{.{ .attr = "user.test", .icon = "test-emblem" }},
        },
    };
    defer view.thumb_failed.deinit();
    defer view.emblems.deinit();
    try view.thumb_failed.put(try a.dupe(u8, "failed-thumbnail"), {});
    var dead = HostConn{ .view = &view, .host = null, .state = .dead };
    var fresh = HostConn{ .view = &view, .host = null };
    // Reuse an in-flight reconnect, without dialing a real daemon in this test.
    try view.conns.append(a, &dead);
    try view.conns.append(a, &fresh);
    const root = view.makeDir("/data") orelse return error.OutOfMemory;
    const sub = view.makeDir("/data/sub") orelse return error.OutOfMemory;
    const ancestor = view.makeDir("/") orelse return error.OutOfMemory;
    var tab = BTab{
        .view = &view,
        .hc = &dead,
        .root = root,
        .page = undefined,
        .listing_box = undefined,
        .colview = undefined,
        .tab_label = undefined,
        .view_mode = .miller,
    };
    try view.tabs.append(a, &tab);
    try tab.subdirs.append(a, sub);
    try tab.ancestors.append(a, ancestor);
    try tab.back.append(a, try a.dupe(u8, "/back"));
    try tab.fwd.append(a, try a.dupe(u8, "/forward"));
    for ([_]*Dir{ root, sub, ancestor }) |dir| {
        dir.loaded = true;
        dir.setLoadError("connection lost");
        try dir.entries.append(a, try types.testEntry(a, "old", null));
    }

    refreshTab(&view, &tab);
    try t.expectEqual(@as(u32, 0), view.thumb_failed.count());
    try t.expect(tab.hc == &fresh);
    try t.expectEqual(@as(usize, 3), view.pending.items.len);
    for (view.pending.items) |p| {
        try t.expect(p.hc == &fresh and !p.sent and p.op == .open_view);
        try t.expect(p.dir.view_id > 3);
        try t.expect(!p.dir.loaded and p.dir.load_error == null);
        try t.expectEqual(@as(usize, 0), p.dir.entries.items.len);
    }
    try t.expectEqual(@as(usize, 1), tab.back.items.len);
    try t.expectEqual(@as(usize, 1), tab.fwd.items.len);
    try t.expectEqualStrings("/back", tab.back.items[0]);
    try t.expectEqualStrings("/forward", tab.fwd.items[0]);

    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[1]);
    fresh.conn = .{ .allocator = a, .fd = pair[0], .proto = 1 };
    defer fresh.conn.deinit();
    fresh.state = .ready;
    var attrs_buf: [64]u8 = undefined;
    try t.expectEqualStrings("user.test", view.attrSpec(&tab, &attrs_buf));
    for (view.pending.items) |p| view.sendListingOp(p);
    refreshTab(&view, &tab);
    try t.expectEqual(@as(usize, 6), view.pending.items.len);
    for (view.pending.items[3..]) |p|
        try t.expect(p.sent and p.op == .list);
    try t.expect(view.pending.items[5].dir == ancestor);

    // Refresh can supersede an initial streaming open before its final chunk.
    root.streaming = true;
    const req = view.pending.items[3].req;
    var buf: [128]u8 = undefined;
    const reply = try std.fmt.bufPrint(&buf, "{{\"req\":{d},\"ok\":true,\"entries\":[]}}", .{req});
    try t.expect(view.onReply(&fresh, reply));
    try t.expect(root.loaded and !root.streaming);

    // The same rebinding used by wireReady also restores ancestor views.
    var replacement = HostConn{ .view = &view, .host = null };
    const old_ancestor_id = ancestor.view_id;
    rebindTab(&view, &tab, &replacement);
    try t.expectEqual(@as(usize, 3), view.pending.items.len);
    try t.expect(ancestor.view_id > old_ancestor_id);
    for (view.pending.items) |p|
        try t.expect(p.hc == &replacement and p.op == .open_view and !p.sent);
}

test "a directory that the host refused to open is opened anew by a refresh" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var view = BrowserView{ .allocator = a, .pane = null, .widgets_dead = true };
    var hc = HostConn{ .view = &view, .host = null };
    const dir = view.makeDir("/data/later") orelse return error.OutOfMemory;
    var tab = BTab{
        .view = &view,
        .hc = &hc,
        .root = dir,
        .page = undefined,
        .listing_box = undefined,
        .colview = undefined,
        .tab_label = undefined,
    };
    var buf: [128]u8 = undefined;
    view.openDir(&tab, dir);
    // Refused twice, then opened, and from then on a live view is kept.
    for ([_]bool{ false, false, true }) |ok| {
        const p = view.pending.items[0];
        const id = dir.view_id;
        try t.expect(view.pending.items.len == 1 and p.op == .open_view);
        _ = view.onReply(&hc, try std.fmt.bufPrint(&buf, "{{\"req\":{d},\"ok\":{},\"error\":\"NOENT\",\"entries\":[]}}", .{ p.req, ok }));
        try t.expectEqual(!ok, dir.load_error != null);
        view.refreshDir(&tab, dir);
        try t.expectEqual(ok, dir.view_id == id);
    }
    try t.expect(view.pending.items.len == 1 and view.pending.items[0].op == .list);
}

test "refresh retries an unsent query after an initial dial failure without subscribing its result root" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var view = BrowserView{
        .allocator = a,
        .pane = null,
        .widgets_dead = true,
        .thumb_failed = std.StringHashMap(void).init(a),
    };
    defer view.thumb_failed.deinit();
    try view.thumb_failed.put(try a.dupe(u8, "failed-thumbnail"), {});
    var old = HostConn{ .view = &view, .host = null };
    var fresh = HostConn{ .view = &view, .host = null };
    try view.conns.append(a, &old);
    try view.conns.append(a, &fresh);
    var root = Dir{ .allocator = a, .path = @constCast("/saved"), .view_id = 0, .flat = true };
    var tab = BTab{
        .view = &view,
        .hc = &old,
        .root = &root,
        .page = undefined,
        .listing_box = undefined,
        .colview = undefined,
        .tab_label = undefined,
    };
    try view.tabs.append(a, &tab);
    try t.expect(view.queryStart(&tab, "/saved", "*.zig", .{ .kind = .live_name, .pattern = "*.zig" }, .results));
    defer view.queryForget(&tab);
    old.state = .dead;
    view.failPendingListings(&old, "dial failed");
    try t.expectEqualStrings("dial failed", root.load_error.?);
    try t.expect(tab.query.?.queued and !tab.query.?.ended and !tab.query.?.failed);
    refreshTab(&view, &tab);
    try t.expectEqual(@as(u32, 0), view.thumb_failed.count());
    try t.expect(tab.query.?.queued and tab.query.?.hc == &fresh);
    try t.expect(!root.loaded and root.load_error == null);
    try t.expectEqual(@as(u32, 0), root.view_id);
    try t.expectEqual(@as(usize, 0), view.pending.items.len);
    try t.expectEqual(@as(usize, 0), view.pending_jobs.items.len);

    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[1]);
    fresh.conn = .{ .allocator = a, .fd = pair[0], .proto = 1 };
    defer fresh.conn.deinit();
    fresh.state = .ready;
    refreshTab(&view, &tab);
    refreshTab(&view, &tab);
    try t.expect(!tab.query.?.queued and !root.loaded);
    try t.expectEqual(@as(usize, 1), view.pending_jobs.items.len);
    try t.expectEqual(@as(usize, 0), view.pending.items.len);
    try t.expectEqual(@as(usize, 0), tab.back.items.len);
    try t.expectEqual(@as(usize, 0), tab.fwd.items.len);

    // A command/query already submitted must not be replayed on the next host.
    fresh.state = .dead;
    view.failPendingListings(&fresh, "connection lost during query");
    const interrupted = tab.query.?;
    var replacement = HostConn{ .view = &view, .host = null, .state = .ready };
    rebindTab(&view, &tab, &replacement);
    refreshTab(&view, &tab);
    try t.expect(tab.query == interrupted and interrupted.failed and interrupted.ended);
    try t.expect(root.loaded and !root.streaming);
    try t.expectEqual(@as(usize, 1), view.pending_jobs.items.len);
    try t.expectEqual(@as(usize, 0), view.pending.items.len);
}

pub fn queueListing(self: *BrowserView, tab: *BTab, dir: *Dir, op: @FieldType(Pending, "op")) void {
    const req = self.nextReq();
    const p = self.allocator.create(Pending) catch return;
    p.* = .{ .req = req, .tab = tab, .dir = dir, .hc = tab.hc, .op = op };
    self.pending.append(self.allocator, p) catch {
        self.allocator.destroy(p);
        return;
    };
    p.listing_generation = dir.snapshot.begin(self.allocator);
    dir.clearLoadError();
    if (tab.hc.state == .ready) {
        self.sendListingOp(p);
    } else if (tab.hc.state == .dead) {
        // Nothing will ever answer this one, so the listing area is
        // told now rather than left looking like a slow host.
        var buf: [256]u8 = undefined;
        const why = std.fmt.bufPrint(&buf, "not connected to {s}", .{tab.hc.label()}) catch "not connected";
        self.setStatus(why);
        dir.setLoadError(why);
        self.dropPending(self.pending.items.len - 1);
    }
}

/// The request counter every view in the process mints from. Views on
/// one host share its connection (`ui/hostlink.zig`) and every frame
/// reaches all of them, so an id must mean one request process-wide.
/// It stays below 0x80000000, the range a lending Terminal's own ranged
/// reads use on the same lane.
pub var shared_next_req: u32 = 1;
/// The same for directory subscriptions (`open_view` ids).
var shared_next_view: u32 = 1;

pub fn nextReq(self: *BrowserView) u32 {
    _ = self;
    return takeReq(&shared_next_req);
}

/// Take one id from `counter`, skipping 0 and the lender's range.
pub fn takeReq(counter: *u32) u32 {
    if (counter.* == 0 or counter.* >= 0x80000000) counter.* = 1;
    const r = counter.*;
    counter.* += 1;
    return r;
}

/// Frame-parse budget per main-loop dispatch. fillAvailable buffers
/// up to 4 MB per call; parsing it all in one dispatch stalls input
/// for as long as a fast host keeps the pipe full. Leftovers continue
/// on an idle so clicks interleave with the parse.
const DRAIN_BUDGET_US: i64 = 8_000;

/// Parse buffered frames for at most the budget.
/// @return true when the budget ran out with frames still buffered.
fn drainFrames(self: *BrowserView, hc: *HostConn) bool {
    const deadline = c.g_get_monotonic_time() + DRAIN_BUDGET_US;
    var effects: FrameEffects = .{};
    var over_budget = false;
    while (true) {
        // A reply can end the view mid-drain: the picker's typed-name
        // probe accepts a path, which delivers and destroys the
        // picker window. Nothing after that fence may be fed.
        if (self.widgets_dead) break;
        if (c.g_get_monotonic_time() > deadline) {
            // Possibly nothing left; the idle drains once for free.
            over_budget = true;
            break;
        }
        const f = (hc.conn.takeFrame() catch null) orelse break;
        // The frame payload belongs to the CONN's allocator (the
        // C allocator for thread-connected remotes), not ours.
        defer f.deinit(hc.conn.allocator);
        feedFrame(self, hc, f.ftype, f.payload, &effects);
    }
    finishFrames(self, effects);
    return over_budget;
}

/// What a run of frames left to do once, after the run.
pub const FrameEffects = struct {
    dirty: bool = false,
    xfer_touched: bool = false,
};

/// Hand one frame to whichever part of the view is waiting for it.
pub fn feedFrame(self: *BrowserView, hc: *HostConn, ftype: mux_wire.FrameType, payload: []const u8, effects: *FrameEffects) void {
    if (self.feedTransfers(hc, ftype, payload)) {
        effects.xfer_touched = true;
        return;
    }
    if (self.feedPreview(hc, ftype, payload)) return;
    if (self.feedRestore(hc, ftype, payload)) return;
    if (self.feedRemoteThumb(hc, ftype, payload)) return;
    if (self.feedProbes(hc, ftype, payload)) return;
    if (self.feedAttrRequest(hc, ftype, payload)) return;
    if (self.feedSnapRequest(hc, ftype, payload)) return;
    if (self.feedGit(hc, ftype, payload)) return;
    if (self.feedDiff(hc, ftype, payload)) return;
    if (mediacols.feed(self, hc, ftype, payload)) return;
    switch (ftype) {
        .fs_reply => {
            if (self.onReply(hc, payload)) effects.dirty = true;
        },
        .fs_delta => {
            if (self.onDelta(hc, payload)) effects.dirty = true;
        },
        .fs_job => self.onJobEvent(hc, payload),
        else => {},
    }
}

fn finishFrames(self: *BrowserView, effects: FrameEffects) void {
    if (effects.xfer_touched) {
        self.reapTransfers();
        self.renderJobs();
        // fstransfer sends only QUEUE; a chunk that outgrew the
        // socket buffer needs the writable watch to finish delivery.
        for (self.transfers.items) |t| {
            self.ensureWriteFlush(t.src_hc);
            self.ensureWriteFlush(t.dst_hc);
        }
    }
    // Socket-driven renders are throttled: chunk runs and delta
    // storms otherwise rebuild the listing model per drain, which
    // eats clicks and flickers hover for as long as the data trickles.
    if (effects.dirty) self.scheduleListingRender();
}

fn ensureDrainIdle(hc: *HostConn) void {
    if (hc.drain_idle != 0) return;
    hc.drain_idle = c.g_idle_add(@ptrCast(&onDrainIdle), @ptrCast(hc));
}

fn onDrainIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const hc = cast.userData(HostConn, user);
    const self = hc.view;
    if (self.widgets_dead or hc.state != .ready) {
        hc.drain_idle = 0;
        return 0;
    }
    const alive = hc.conn.fillAvailable();
    const more = drainFrames(self, hc);
    if (!alive) {
        hc.drain_idle = 0;
        dropReadWatch(hc);
        self.hostDied(hc);
        return 0;
    }
    if (more) return 1;
    hc.drain_idle = 0;
    return 0;
}

pub fn onFdReadable(fd: c_int, cond: c.GIOCondition, user: ?*anyopaque) callconv(.c) c.gboolean {
    _ = fd;
    const hc = cast.userData(HostConn, user);
    const self = hc.view;
    if (self.widgets_dead) {
        hc.watch_id = 0;
        return 0;
    }
    const alive = hc.conn.fillAvailable();
    const more = drainFrames(self, hc);
    if (more) ensureDrainIdle(hc);
    if (!alive or cond & (c.G_IO_HUP | c.G_IO_ERR) != 0) {
        self.hostDied(hc);
        return 0;
    }
    return 1;
}

pub fn onReply(self: *BrowserView, hc: *HostConn, payload: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const rep = rawname.read(WireReply, arena.allocator(), payload) catch return false;
    return dispatchReply(self, hc, rep) catch {
        mutationFailed(self, "operation failed", rep.@"error");
        return false;
    };
}

fn dispatchReply(self: *BrowserView, hc: *HostConn, rep: WireReply) error{MutationFailed}!bool {
    if (rep.req == 0) return false;
    // Retire even when undo, history or a batch consumes the reply below.
    const own_mutation = if (rep.more) hc.pending_mutations.contains(rep.req) else hc.pending_mutations.remove(rep.req);
    const told = opbatch.reply(self, hc, rep);

    if (hc.tag_list_req != 0 and rep.req == hc.tag_list_req) {
        hc.tag_list_req = 0;
        @import("ops.zig").storeKnownTags(self, hc, rep);
        return false;
    }

    for (self.copy_acks.items, 0..) |ack, i| {
        if (ack.req != rep.req) continue;
        if (!rep.ok and !std.mem.eql(u8, rep.@"error", "no such job")) {
            self.copy_acks.items[i].req = 0;
            self.copy_acks.items[i].attempts +|= 1;
            self.copy_acks.items[i].retry_due_ms = @import("../../util/clock.zig").nowMs() + 1_000;
            @import("jobs.zig").armRetryTimer(self);
            return false;
        }
        const completed = self.copy_acks.orderedRemove(i);
        if (self.transfer_service) |service| _ = service.mediatedAcked(completed.token, completed.job);
        if (completed.retry_wanted) @import("jobs.zig").retryAnswered(self, completed.token);
        self.allocator.free(completed.token);
        return false;
    }

    for (self.tabs.items) |tab| {
        if (tab.free_req != 0 and tab.free_req == rep.req) {
            const result = freeSpaceReply(rep.ok, rep.bavail, rep.frsize, tab.free_dirty);
            tab.free_req = 0;
            tab.free_bytes = result.bytes;
            tab.free_dirty = false;
            if (result.refresh) self.requestFreeSpace(tab);
            return if (self.currentTab()) |cur| cur == tab else false;
        }
    }

    if (self.completion_request) |completion| {
        if (completion.hc == hc and completion.req == rep.req) {
            if (!rep.ok) {
                completion.destroy(self.allocator);
                self.completion_request = null;
                return false;
            }
            for (rep.entries) |entry| {
                if (!entry.tdir) continue;
                const name = self.allocator.dupe(u8, entry.name) catch continue;
                completion.names.append(self.allocator, name) catch self.allocator.free(name);
            }
            if (!rep.more) {
                self.showCompletionNames(completion.display_prefix, completion.typed_prefix, completion.names.items);
                completion.destroy(self.allocator);
                self.completion_request = null;
            }
            return false;
        }
    }

    // The file picker's typed-name stat probe?
    if (self.picker) |pk| {
        if (pk.on_reply) |claim| {
            const is_dir: ?bool = if (rep.entry) |e| e.tdir else null;
            if (claim(pk.ctx, rep.req, rep.ok, is_dir)) return false;
        }
    }
    // A breadcrumb segment's sibling listing?
    if (self.feedSiblings(hc, rep)) return false;
    // A parked paste collision waiting on its two stat replies?
    if (self.feedConflicts(hc, rep)) return false;
    // A drag waiting for a destination collision check?
    if (@import("ops.zig").feedDropProbe(self, hc, rep)) return false;
    // A "New from Template" listing?
    if (self.feedTemplates(hc, rep)) return false;
    // A mount-bypass identity stat?
    if (@import("mountbypass.zig").feed(self, hc, rep)) return false;
    // A background-click folder Properties stat?
    if (@import("props.zig").feedFolderProps(self, hc, rep)) return false;

    // Listing chunk run?
    for (self.pending.items, 0..) |p, i| {
        if (p.req != rep.req) continue;
        if (p.op == .open_view) p.dir.unopened = !rep.ok;
        // A newer refresh owns the directory now. Its snapshot is the
        // only baseline allowed to replace the model; consume this old
        // chunk run without touching live rows.
        if (!p.dir.snapshot.isCurrent(p.listing_generation)) {
            if (!rep.more) self.dropPending(i);
            return false;
        }
        if (!rep.ok) {
            var deferred: ?DeferredDeltas = if (p.navigation == null and p.dir.snapshot.finish(p.listing_generation))
                p.dir.snapshot.take()
            else
                null;
            const tab = p.tab;
            const dir = p.dir;
            const hc_pending = p.hc;
            self.listingRefused(p, rep.@"error");
            self.dropPending(i);
            if (deferred) |*batch| {
                defer batch.deinit(self.allocator);
                _ = applyDeferredDeltas(self, tab, dir, hc_pending, batch);
            }
            return true;
        }
        p.dir.clearLoadError();
        // A listing landed, so the directory exists again: a view
        // parked by an earlier `gone` delta was just re-established
        // daemon-side and its deltas resume.
        p.dir.gone = false;
        if (rep.dev != 0) p.dir.dev = rep.dev;
        // Every chunk of the run carries the same answer, and a
        // refresh re-asks it: assign rather than latch, or a
        // directory that got its watch back would keep claiming it
        // is stale forever.
        p.dir.watch_limit = rep.watch_limit;
        p.dir.skipped_names = rep.skipped_names;

        if (p.op == .list) {
            // Refresh of a live directory: the rows on screen stay
            // valid, so chunks accumulate aside and swap in whole at
            // the end — a half-swapped refresh would read as loss.
            for (rep.entries) |we| {
                if (p.dir.own(we)) |e| p.staged.append(self.allocator, e) catch {};
            }
            if (!rep.more) {
                colview.invalidateBackingRefs(p.tab);
                noteSnapshotChanges(self, p.tab, p.dir, p.staged.items);
                for (p.dir.entries.items) |*e| e.deinit(self.allocator);
                p.dir.entries.deinit(self.allocator);
                p.dir.entries = p.staged;
                p.staged = .empty;
                p.dir.loaded = true;
                p.dir.streaming = false;
                p.dir.sort();
                if (rep.truncated) self.setStatus("listing truncated (very large directory)");
                var deferred: ?DeferredDeltas = if (p.dir.snapshot.finish(p.listing_generation))
                    p.dir.snapshot.take()
                else
                    null;
                const tab = p.tab;
                const dir = p.dir;
                const hc_pending = p.hc;
                self.dropPending(i);
                if (deferred) |*batch| {
                    defer batch.deinit(self.allocator);
                    _ = applyDeferredDeltas(self, tab, dir, hc_pending, batch);
                }
                return true;
            }
            return false;
        }

        // open_view (navigation, new tab, subdir expansion): STREAM.
        // Rows land on screen as each chunk arrives instead of the
        // tab sitting at "Listing..." until the run ends. The fence
        // comes FIRST: appending a chunk can move the entry array a
        // bound row points into, exactly as the sort below reorders it.
        colview.invalidateBackingRefs(p.tab);
        for (rep.entries) |we| {
            if (p.dir.own(we)) |e| p.dir.entries.append(self.allocator, e) catch {};
        }
        p.dir.streaming = rep.more;
        if (!rep.more) p.dir.loaded = true;
        p.dir.sort();
        if (rep.truncated and !rep.more) self.setStatus("listing truncated (very large directory)");
        var rendered = false;
        if (p.navigation) |intent| {
            if (p.navigation_generation != p.tab.navigation_generation) {
                self.dropPending(i);
                return false;
            }
            // The navigation lands on the FIRST chunk, Nemo-style:
            // the user is in the folder immediately and the rest of
            // the rows stream in. Ownership of the candidate dir
            // moves to the tab here, so the eventual dropPending
            // must not (and will not: navigation is nulled) free it.
            p.navigation = null;
            self.commitNavigation(p.tab, p.hc, p.dir, intent, rep.path);
            rendered = true;
        }
        if (!rep.more) {
            var deferred: ?DeferredDeltas = if (p.dir.snapshot.finish(p.listing_generation))
                p.dir.snapshot.take()
            else
                null;
            const tab = p.tab;
            const dir = p.dir;
            const hc_pending = p.hc;
            self.dropPending(i);
            const delta_dirty = if (deferred) |*batch| blk: {
                defer batch.deinit(self.allocator);
                break :blk applyDeferredDeltas(self, tab, dir, hc_pending, batch);
            } else false;
            // commitNavigation already rendered this tab; reporting
            // dirty too is needed only when deferred deltas changed it.
            return !rendered or delta_dirty;
        }
        // commitNavigation already rendered this tab; reporting dirty
        // too would rebuild the same listing again in the same drain.
        return !rendered;
    }
    // Job start reply?
    for (self.pending_jobs.items, 0..) |pj, i| {
        if (pj.req != rep.req) continue;
        if (rep.ok and rep.job != 0) {
            var mediated_start_recorded = true;
            if (pj.retry) |retry| {
                if (self.transfer_service) |service|
                    mediated_start_recorded = service.mediatedJobStarted(retry.token, rep.job);
            }
            if (pj.kind == .query) {
                // The tab may have closed since the request went out;
                // its query was forgotten and pj.tab nulled with it.
                if (pj.tab) |t| {
                    if (self.tabAlive(t)) self.queryStarted(t, hc, rep.job);
                }
            }
            if (self.compare) |cmp| {
                if (pj.kind == .compare_left) cmp.left.job = rep.job;
                if (pj.kind == .compare_right) cmp.right.job = rep.job;
            }
            if (pj.kind == .calc_size) {
                self.calc_job = rep.job;
                self.calc_hc = hc;
                self.calc_total = 0;
                self.calc_files = 0;
            }
            if (pj.kind == .dup_scan) {
                if (self.dup) |d| {
                    if (d.hc == hc) d.job = rep.job;
                }
            }
            if (pj.kind == .archive_list) {
                self.arch_job = rep.job;
                self.arch_hc = hc;
            }
            if (pj.kind == .disk_usage) {
                const alive = if (pj.tab) |t|
                    self.tabAlive(t) and @import("diskusage.zig").started(t, hc, rep.job)
                else
                    false;
                if (!alive)
                    self.sendOp(hc, .{ .req = self.nextReq(), .op = "job_cancel", .job = rep.job });
                self.allocator.free(pj.label);
                _ = self.pending_jobs.orderedRemove(i);
                self.allocator.destroy(pj);
                return false;
            }
            const row = self.allocator.create(JobRow) catch {
                if (pj.retry) |retry| {
                    if (self.transfer_service) |service| service.abandonMediated(retry.token);
                    retry.destroy(self.allocator);
                }
                if (pj.undo_op) |u| u.destroy(self.allocator);
                if (pj.undo_trash_orig) |o| self.allocator.free(o);
                if (pj.history_op) |op| self.restoreHistory(op, pj.history_direction.?);
                self.allocator.free(pj.label);
                _ = self.pending_jobs.orderedRemove(i);
                self.allocator.destroy(pj);
                return false;
            };
            row.* = .{
                .hc = hc,
                .job = rep.job,
                .label = pj.label,
                .op = pj.op,
                .batch_id = pj.batch_id,
                .batch_total = pj.batch_total,
                .done = rep.done,
                .total = rep.total,
                .resumed_from = rep.resumed_from,
                .files_done = rep.files_done,
                .files_total = rep.files_total,
                .undo_op = pj.undo_op,
                .undo_trash_orig = pj.undo_trash_orig,
                .open_on_done = pj.open_on_done,
                .history_op = pj.history_op,
                .history_direction = pj.history_direction,
                .paths = pj.paths,
                .select_dst = pj.select_dst,
                .dest_key = pj.dest_key,
                .retry = pj.retry,
            };
            if (rep.file.len > 0) row.setCurrentFile(rep.file);
            self.jobs.append(self.allocator, row) catch {
                if (row.history_op) |op| self.restoreHistory(op, row.history_direction.?);
                if (row.retry) |r| {
                    if (self.transfer_service) |service| service.abandonMediated(r.token);
                    r.destroy(self.allocator);
                }
                self.allocator.destroy(row);
                self.allocator.free(pj.label);
                _ = self.pending_jobs.orderedRemove(i);
                self.allocator.destroy(pj);
                return false;
            };
            _ = self.pending_jobs.orderedRemove(i);
            self.allocator.destroy(pj);
            if (row.retry) |retry| {
                if (self.transfer_service) |service| {
                    if (!mediated_start_recorded) {
                        _ = service.requestMediatedCancel(retry.token);
                        row.setMessage("canceling: transfer job id could not be persisted");
                        self.sendOp(row.hc, .{ .req = self.nextReq(), .op = "job_cancel", .job = row.job });
                    } else if (service.mediatedCancelRequested(retry.token)) {
                        self.sendOp(row.hc, .{ .req = self.nextReq(), .op = "job_cancel", .job = row.job });
                    } else if (service.mediatedPaused(retry.token)) {
                        self.sendOp(row.hc, .{ .req = self.nextReq(), .op = "job_pause", .job = row.job });
                    }
                }
            }
            // A resumed cross-host copy supersedes the failed row it
            // came from; one transfer must read as one row.
            if (row.retry != null) self.dropSupersededRetryRows(row);
            self.renderJobs();
        } else {
            if (!told) mutationFailed(self, "operation failed", rep.@"error");
            if (pj.kind == .compare_left or pj.kind == .compare_right) {
                if (self.compare) |cmp| cmp.sideFailed(pj.kind == .compare_left);
            }
            // A query whose job never started must not sit on its tab
            // claiming to be live.
            if (pj.kind == .query) {
                if (pj.tab) |t| {
                    if (self.tabAlive(t)) {
                        t.root.setLoadError(errorPhrase(rep.@"error"));
                        self.queryForget(t);
                        self.scheduleCoalescedRender();
                    }
                }
            }
            if (pj.kind == .disk_usage) {
                if (pj.tab) |t| if (self.tabAlive(t))
                    @import("diskusage.zig").startFailed(t, rep.@"error");
            }
            if (pj.undo_op) |u| u.destroy(self.allocator);
            if (pj.undo_trash_orig) |o| self.allocator.free(o);
            if (pj.history_op) |op| self.restoreHistory(op, pj.history_direction.?);
            if (pj.retry) |r| {
                pj.retry = null;
                if (@import("jobs.zig").retryRejectedCopy(self, r, rep.@"error", rep.kind))
                    self.setStatusFmt("transfer start failed, retrying shortly: {s} ({s})", .{ pj.label, errorPhrase(rep.@"error") });
            }
            self.allocator.free(pj.label);
            _ = self.pending_jobs.orderedRemove(i);
            self.allocator.destroy(pj);
        }
        return false;
    }
    // One rename of a batch (or of its undo/redo)?
    if (@import("ops.zig").noteRenameRunReply(self, rep.req, rep.ok, rep.@"error")) return false;
    // Undo record for a plain op (rename/mkdir/move)?
    for (self.pending_undo.items, 0..) |pu, i| {
        if (pu.req != rep.req) continue;
        if (rep.ok) {
            // The entry this mutation produced (`a` for every kind
            // that creates or renames one) becomes the selection of
            // the tabs showing its folder, so a new folder is where
            // the next keystroke acts and a rename keeps its row.
            switch (pu.op.kind) {
                .rmdir_created, .created, .link_created, .rename_back => {
                    if (self.hostConnFor(if (pu.op.host) |h| @as(?[]const u8, h) else null)) |op_hc|
                        self.queueSelectOnHost(op_hc, pu.op.a, rep.req);
                },
                .trash_restore, .rename_batch => {},
            }
            self.pushUndo(pu.op);
        } else if (std.mem.eql(u8, rep.@"error", "XDEV") and pu.op.kind == .rename_back) {
            const move_hc = self.hostConnFor(if (pu.op.host) |host| @as(?[]const u8, host) else null);
            if (move_hc) |host_conn| {
                self.startTransfer(host_conn, pu.op.b, host_conn, pu.op.a, .{
                    .delete_src_after = true,
                    .no_replace = pu.no_replace,
                });
                self.setStatusFmt("moving across filesystems: {s}", .{std.fs.path.basename(pu.op.b)});
            } else {
                self.setStatus("move could not be resumed because the host is unavailable");
            }
            pu.op.destroy(self.allocator);
        } else {
            pu.op.destroy(self.allocator);
            if (!told) mutationFailed(self, "operation failed", rep.@"error");
        }
        _ = self.pending_undo.orderedRemove(i);
        return false;
    }
    // Completion of a redo/undo plain mutation.
    for (self.pending_history.items, 0..) |ph, i| {
        if (ph.req != rep.req) continue;
        _ = self.pending_history.orderedRemove(i);
        if (rep.ok and ph.look != .no) {
            @import("ops.zig").undoLinkSeen(self, ph, if (rep.entry) |e| .{ .target = e.target, .dev = e.dev, .ino = e.ino } else .{});
        } else if (rep.ok) {
            self.finishHistory(ph.op, ph.direction);
        } else {
            self.restoreHistory(ph.op, ph.direction);
            mutationFailed(self, "history operation failed", rep.@"error");
        }
        return false;
    }
    // Compare hash-verify start reply?
    if (self.compare) |cmp| {
        if (cmp.consumeHashStart(hc, rep)) return false;
    }
    // Duplicate-finder hash-start reply?
    if (self.dup) |d| {
        if (d.hc == hc) {
            for (d.hashes.items) |*h| {
                if (h.req == rep.req) {
                    if (rep.ok and rep.job != 0) {
                        h.job = rep.job;
                    } else {
                        h.failed = true;
                        h.job = 1; // sentinel: no longer "starting"
                        self.dupMaybeFinish();
                    }
                    return false;
                }
            }
        }
    }
    // Host directory identities (homedir) reply: the Templates dir
    // the New menu lists, resolved on the machine that owns it.
    if (hc.dirs_req != 0 and rep.req == hc.dirs_req) {
        hc.dirs_req = 0;
        hc.dirs_known = true;
        if (rep.ok and rep.templates.len > 0 and hc.templates_dir == null)
            hc.templates_dir = self.allocator.dupe(u8, rep.templates) catch null;
        if (rep.ok and rep.home.len > 0 and hc.home_dir == null)
            hc.home_dir = self.allocator.dupe(u8, rep.home) catch null;
        if (rep.ok and rep.trash.len > 0 and hc.trash_dir == null)
            hc.trash_dir = self.allocator.dupe(u8, rep.trash) catch null;
        if (rep.ok and rep.dirs.len > 0 and hc.user_dirs.len == 0) adoptUserDirs(self, hc, rep.dirs);
        self.templatesHostDirs(hc);
        // The sidebar shows this host's Home and user directories once
        // they are known -- the local section too.
        if (self.places_on) self.renderPlaces();
        return false;
    }
    // Open With host-apps reply?
    if (self.openwith) |ow| {
        if (@import("openwith.zig").wantsReply(ow, rep.req)) {
            @import("openwith.zig").onHostApps(ow, rep.ok, rep.apps);
            return false;
        }
    }
    // Shared links broadcast every reply, including failures from other
    // views. An unmatched request alone is never evidence of a mutation.
    if (own_mutation and !rep.ok and !told) return error.MutationFailed;
    return false;
}

test "broadcast replies report a plain mutation failure only on the originating host connection" {
    const t = std.testing;
    var view = BrowserView{ .allocator = t.allocator, .widgets_dead = true };
    var sibling = BrowserView{ .allocator = t.allocator, .widgets_dead = true };
    var other = HostConn{ .view = &sibling, .host = null, .state = .ready };
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[1]);
    const hc = try t.allocator.create(HostConn);
    hc.* = .{ .view = &view, .host = null, .state = .ready, .conn = .{ .allocator = t.allocator, .fd = pair[0], .proto = 1 } };
    defer hc.destroy(t.allocator);

    hc.templates_dir = try t.allocator.dupe(u8, "/missing/Templates");
    @import("templates.zig").refreshCache(&view, hc);
    const list = hc.templates_cache.req;
    const req = view.nextReq();
    try t.expect(view.sendOpOk(hc, .{ .req = req, .op = "delete", .path = "/protected" }));
    const missing = WireReply{ .req = list, .@"error" = "NOENT" };
    _ = try dispatchReply(&sibling, &other, missing);
    _ = try dispatchReply(&view, hc, .{ .req = list, .ok = true, .more = true });
    try t.expectEqual(list, hc.templates_cache.req);
    _ = try dispatchReply(&view, hc, missing);
    try t.expect(hc.templates_cache.warm and hc.templates_cache.req == 0);

    const denied = WireReply{ .req = req, .@"error" = "ACCES" };
    _ = try dispatchReply(&sibling, &other, denied);
    try t.expectError(error.MutationFailed, dispatchReply(&view, hc, denied));
    _ = try dispatchReply(&view, hc, denied);
    const success = view.nextReq();
    try t.expect(view.sendOpOk(hc, .{ .req = success, .op = "tag_set", .path = "/file", .to = "tag" }));
    _ = try dispatchReply(&view, hc, .{ .req = success, .ok = true });
    try t.expectEqual(@as(usize, 0), hc.pending_mutations.count());
}

fn mutationFailed(self: *BrowserView, prefix: []const u8, reason: []const u8) void {
    var buf: [512]u8 = undefined;
    tell(self, std.fmt.bufPrint(&buf, "{s}: {s}", .{ prefix, errorPhrase(reason) }) catch prefix);
}

pub fn tell(self: *BrowserView, msg: []const u8) void {
    if (self.widgets_dead) return;
    self.setStatus(msg);
    // Live listing counts can replace the status in the same socket drain.
    // Toasts have their own lifetime, independent of directory repaints.
    if (self.ownerWindow()) |window| @import("../window.zig").showToast(window, msg);
}

/// A listing came back refused. Which surface has to say so depends
/// on WHOSE listing it was: the directory a tab shows (or is about to
/// show) owns the listing area, a navigation target that never landed
/// only owns a note, because the rows on screen are still valid.
///
/// `reason` is the daemon's own error field -- errno tags get read out
/// into words by `format.errorPhrase`, everything else is passed
/// through as-is.
pub fn listingRefused(self: *BrowserView, p: *Pending, reason: []const u8) void {
    const why = errorPhrase(reason);
    if (p.navigation != null) {
        // The candidate dir is about to be freed with the Pending, so
        // the refusal is remembered on the tab instead.
        if (p.navigation_generation == p.tab.navigation_generation) {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "cannot open {s}: {s}", .{ p.dir.path, why }) catch why;
            p.tab.setNavError(msg);
            self.syncPathEntry(p.tab);
        }
    } else {
        p.dir.setLoadError(why);
        // The location control has to stop claiming this path opened.
        if (p.dir == p.tab.root) self.syncPathEntry(p.tab);
    }
    // Say it once immediately too: renderTab repeats it from the state
    // above on every later render.
    self.setStatusFmt("cannot open {s}: {s}", .{ p.dir.path, why });
}

pub fn dropPending(self: *BrowserView, i: usize) void {
    const p = self.pending.swapRemove(i);
    p.dir.snapshot.cancel(self.allocator, p.listing_generation);
    for (p.staged.items) |*e| e.deinit(self.allocator);
    p.staged.deinit(self.allocator);
    if (p.navigation != null) {
        self.closeViewOf(p.hc, p.dir);
        p.dir.deinit();
    }
    self.allocator.destroy(p);
}

/// Drop listing accumulators before their target directory is freed.
pub fn cancelPendingDir(self: *BrowserView, dir: *Dir) void {
    var i: usize = 0;
    while (i < self.pending.items.len) {
        if (self.pending.items[i].dir == dir) {
            self.dropPending(i);
        } else {
            i += 1;
        }
    }
}

pub fn onDelta(self: *BrowserView, hc: *HostConn, payload: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const d = rawname.read(WireDelta, arena.allocator(), payload) catch return false;
    for (self.tabs.items) |tab| {
        if (tab.hc != hc) continue;
        const dir = tab.dirByView(d.view) orelse continue;
        if (dir.snapshot.push(self.allocator, payload)) return false;
        if (d.gone) {
            @import("selection.zig").forgetDeleted(tab, dir.path);
            dir.gone = true;
            if (dir == tab.root) {
                // The error view retains the old rows, so no structural
                // splice can retire their visual range for us.
                self.commitVisual(tab);
                // The rows on screen describe a directory that is not
                // there any more; keeping them without saying so is
                // the same lie as an empty listing for a failed one.
                dir.setLoadError("the folder no longer exists");
                self.setStatusFmt("{s} no longer exists", .{dir.path});
                self.syncPathEntry(tab);
            } else {
                // Expanded subdir vanished: its own delta already
                // removed the entry from the parent; drop the view.
                colview.invalidateBackingRefs(tab);
                tab.dropSubdirsUnder(dir.path);
            }
            return true;
        }
        if (d.resync) {
            // Kernel dropped events: deltas alone are no longer
            // sufficient — refetch the whole listing on the SAME
            // live view.
            self.refreshDir(tab, dir);
            return false;
        }
        // Count-only upserts (the daemon's async child counts) are
        // written in place and rebind ONE row: `children` is never a
        // sort input and nothing reallocates, so the listing model
        // stays put — no rebuild, no flicker, no eaten clicks while
        // counts trickle in. Anything structural falls through to
        // the full upsert path and reports dirty. Once one structural
        // change ran, entry pointers may have moved, so the fast path
        // is off for the rest of the batch.
        var structural = false;
        var recount = false;
        for (d.changes) |ch| {
            if (std.mem.eql(u8, ch.op, "upsert")) {
                const we = ch.entry orelse continue;
                if (!structural) {
                    if (dir.countOnlyIndex(we)) |idx| {
                        const e = &dir.entries.items[idx];
                        e.children = we.children;
                        switch (colview.rowRefreshFor(self, tab, e)) {
                            .resplices => |pos| colview.refreshEntryRow(self, tab, pos, dir, e),
                            // The model keeps this row and its identity
                            // did not move, so the next splice would
                            // REUSE it with its stale "N items" unless
                            // the count is named as changed.
                            .stale => {
                                tab.noteChanged(dir, we.name);
                                recount = true;
                            },
                            // No row to keep fresh; whatever renders
                            // next builds one from the new count.
                            .absent => recount = true,
                        }
                        continue;
                    }
                    structural = true;
                }
                // Self-latching (BTab.backing_fence), so no local
                // once-per-batch flag of its own.
                colview.invalidateBackingRefs(tab);
                tab.noteChanged(dir, we.name);
                dir.upsert(we);
            } else if (std.mem.eql(u8, ch.op, "del")) {
                structural = true;
                colview.invalidateBackingRefs(tab);
                tab.noteChanged(dir, ch.name);
                var path_buf: [4200]u8 = undefined;
                if (std.fmt.bufPrint(&path_buf, "{s}/{s}", .{
                    if (dir.path.len == 1) "" else dir.path, ch.name,
                })) |path| @import("selection.zig").forgetDeleted(tab, path) else |_| {}
                dir.del(ch.name);
            }
        }
        if (structural) {
            self.requestFreeSpace(tab);
            // The watch is the browser's only change notification, and
            // it is what a completed file operation shows up as. One
            // debounced git job per burst, never a poll.
            self.scheduleGitRefresh();
        }
        return structural or recount;
    }
    return false;
}

test "authoritative delta deletion disarms selected paths and saved descendants only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var view = BrowserView{ .allocator = a, .pane = null, .widgets_dead = true };
    var hc = HostConn{ .view = &view, .host = null };
    var root = Dir{ .allocator = a, .path = @constCast("/data"), .view_id = 1 };
    var tab = BTab{
        .view = &view,
        .hc = &hc,
        .root = &root,
        .page = undefined,
        .listing_box = undefined,
        .colview = undefined,
        .tab_label = undefined,
    };
    try view.tabs.append(a, &tab);
    for ([_][]const u8{ "/data/B", "/data/B/child", "/data/B/deep/child", "/data/BB/keep", "/not-yet-listed" }) |path| {
        _ = tab.selected.add(a, path);
        for ([_]*std.ArrayList([]u8){ &tab.sel.saved, &tab.pending_select }) |paths|
            try paths.append(a, try a.dupe(u8, path));
    }
    // A partial listing/upsert must not prune identities absent from it.
    try t.expect(onDelta(&view, &hc,
        \\{"view":1,"changes":[{"op":"upsert","entry":{"name":"other","kind":"file"}}]}
    ));
    try t.expectEqual(@as(usize, 5), tab.selected.items.len);
    // The delete is authoritative even if this listing never carried B.
    const deletion =
        \\{"view":1,"changes":[{"op":"del","name":"B"}]}
    ;
    try t.expect(onDelta(&view, &hc, deletion));
    try t.expect(onDelta(&view, &hc, deletion));
    for ([_][]const []u8{ tab.selected.items, tab.sel.saved.items, tab.pending_select.items }) |paths| {
        try t.expectEqual(@as(usize, 2), paths.len);
        try t.expectEqualStrings("/data/BB/keep", paths[0]);
        try t.expectEqualStrings("/not-yet-listed", paths[1]);
    }
    try t.expect(tab.selected.contains("/data/BB/keep"));
    try t.expect(!tab.selected.contains("/data/B/child"));
    try t.expect(onDelta(&view, &hc,
        \\{"view":1,"changes":[{"op":"upsert","entry":{"name":"B","kind":"dir"}}]}
    ));
    try t.expectEqual(@as(usize, 2), tab.selected.items.len);
    try t.expectEqual(@as(usize, 2), tab.sel.saved.items.len);
    try t.expectEqual(@as(usize, 2), tab.pending_select.items.len);
    // Root joining must not form //B, and a deleted link names itself,
    // never its target.
    root.path = @constCast("/");
    try root.entries.append(a, try types.testEntry(a, "link", "/not-yet-listed"));
    _ = tab.selected.add(a, "/link");
    try t.expect(onDelta(&view, &hc,
        \\{"view":1,"changes":[{"op":"del","name":"link"}]}
    ));
    try t.expectEqual(@as(usize, 2), tab.selected.items.len);
    try t.expectEqualStrings("/not-yet-listed", tab.selected.items[1]);
}

fn applyDeferredDeltas(self: *BrowserView, tab: *BTab, dir: *Dir, hc: *HostConn, deferred: *DeferredDeltas) bool {
    if (deferred.resync) {
        self.refreshDir(tab, dir);
        return false;
    }
    var dirty = false;
    for (deferred.payloads.items) |payload| {
        if (self.onDelta(hc, payload)) dirty = true;
    }
    return dirty;
}

/// Mark only added, removed, or content-changed rows before a whole snapshot swap.
fn noteSnapshotChanges(self: *BrowserView, tab: *BTab, dir: *Dir, fresh: []const Entry) void {
    var old: std.StringHashMapUnmanaged(*const Entry) = .empty;
    defer old.deinit(self.allocator);
    for (dir.entries.items) |*entry| {
        old.put(self.allocator, entry.name, entry) catch {
            tab.changed_all = true;
            return;
        };
    }
    for (fresh) |*entry| {
        if (old.fetchRemove(entry.name)) |previous| {
            if (!previous.value.sameListing(entry)) tab.noteChanged(dir, entry.name);
        } else {
            tab.noteChanged(dir, entry.name);
        }
    }
    var remaining = old.iterator();
    while (remaining.next()) |entry| tab.noteChanged(dir, entry.key_ptr.*);
}

pub fn makeDir(self: *BrowserView, path: []const u8) ?*Dir {
    const d = self.allocator.create(Dir) catch return null;
    const owned = self.allocator.dupe(u8, path) catch {
        self.allocator.destroy(d);
        return null;
    };
    d.* = .{ .allocator = self.allocator, .path = owned, .view_id = self.mintViewId() };
    return d;
}

/// The one place a view id comes from: ids must never repeat within a
/// connection, and connections are shared by every view in the process
/// (`shared_next_req`), so every subscription mints a process-wide one.
pub fn mintViewId(self: *BrowserView) u32 {
    _ = self;
    if (shared_next_view == 0) shared_next_view = 1;
    const v = shared_next_view;
    shared_next_view +%= 1;
    return v;
}

/// Re-subscribe a directory on a fresh connection to its host: the
/// old view died with the old socket. The id is minted anew (zeroing
/// it made every re-opened directory ask the daemon for view 0, and
/// the second was refused with "view id in use") and the rows the tab
/// still holds are dropped first, because `open_view` STREAMS its
/// chunks onto `entries` and re-opening a loaded directory listed
/// every file twice.
pub fn resubscribeDir(self: *BrowserView, tab: *BTab, dir: *Dir) void {
    self.cancelPendingDir(dir);
    colview.invalidateBackingRefs(tab);
    var full_buf: [4096]u8 = undefined;
    for (dir.entries.items) |*e| {
        if (std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ dir.path, e.name })) |full| tab.noteChangedFull(full) else |_| {}
    }
    resetForResubscribe(dir, self.allocator, self.mintViewId());
    self.openDir(tab, dir);
}

/// The pure half of `resubscribeDir`: forget the stale listing and
/// take a fresh view id, leaving the directory exactly as a never
/// listed one so the streaming open fills it from empty.
fn resetForResubscribe(dir: *Dir, allocator: std.mem.Allocator, fresh_view: u32) void {
    for (dir.entries.items) |*e| e.deinit(allocator);
    dir.entries.clearRetainingCapacity();
    dir.loaded = false;
    dir.streaming = false;
    dir.unopened = false;
    dir.clearLoadError();
    dir.view_id = fresh_view;
}

test "a re-subscribed directory starts empty under a fresh, non-zero view id" {
    const t = std.testing;
    const a = t.allocator;
    var dir = Dir{ .allocator = a, .path = @constCast("/data"), .view_id = 7 };
    defer dir.entries.deinit(a);
    try dir.entries.append(a, try types.testEntry(a, "one.txt", null));
    try dir.entries.append(a, try types.testEntry(a, "two.txt", null));
    dir.loaded = true;
    resetForResubscribe(&dir, a, 8);
    try t.expectEqual(@as(usize, 0), dir.entries.items.len);
    try t.expect(!dir.loaded and !dir.streaming);
    try t.expectEqual(@as(u32, 8), dir.view_id);
}

test "statfs coalescing discards stale and overflowing replies" {
    const t = std.testing;
    const stale = freeSpaceReply(true, 10, 4096, true);
    try t.expectEqual(@as(?u64, null), stale.bytes);
    try t.expect(stale.refresh);

    const current = freeSpaceReply(true, 10, 4096, false);
    try t.expectEqual(@as(?u64, 40_960), current.bytes);
    try t.expect(!current.refresh);

    const overflow = freeSpaceReply(true, std.math.maxInt(u64), 2, false);
    try t.expectEqual(@as(?u64, null), overflow.bytes);
    try t.expect(!overflow.refresh);
}
