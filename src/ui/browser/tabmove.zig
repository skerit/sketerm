//! A folder tab moves to another window of this process as it is: listing,
//! selection, scroll place, history, search, and the work started in it.
//!
//! No connection is made. Every pane has a `HostConn` of its own on the
//! process's one link to a computer, and the link hands every frame to all of
//! them, so what the tab asked for before is answered in its new window.
//!
//! The copies and the undo steps are the window's, and go along by the folder
//! they were made in (`tabmoves.takes`); the last tab takes all of them.

const std = @import("std");
const c = @import("../../c.zig").c;
const cast = @import("../../util/cast.zig");
const reflect = @import("../../util/reflect.zig");
const tabmoves = @import("../../filebrowser/tabmoves.zig");
const hostEq = @import("../../filebrowser/paths.zig").hostEq;
const types = @import("types.zig");
const nav = @import("nav.zig");
const ops = @import("ops.zig");
const jobs = @import("jobs.zig");
const conn = @import("conn.zig");
const props = @import("props.zig");
const tabs = @import("tabs.zig");
const tabdrag = @import("tabdrag.zig");
const opbatch = @import("opbatch.zig");
const conflict = @import("conflict.zig");
const classicmenu = @import("classicmenu.zig");
const mountbypass = @import("mountbypass.zig");
const colview = @import("colview.zig");
const CompareCtx = @import("compare.zig").CompareCtx;
const winfaces = @import("../winfaces.zig");
const remotectl = @import("../remotectl.zig");
const logActionError = @import("../window.zig").logActionError;
const BrowserView = @import("view.zig").BrowserView;
const BTab = types.BTab;
const HostConn = types.HostConn;
const Place = tabmoves.Place;

/// Windows a menu lists at most.
pub const MAX_WINDOWS = 24;

/// Whether `tab` can leave its window: a picker has one window, and may use a
/// connection lent to it.
pub fn movable(tab: *const BTab) bool {
    const view = tab.view;
    return !view.widgets_dead and view.picker == null and view.lender == null;
}

/// Whether a tab can still come to this window.
pub fn accepts(self: *const BrowserView) bool {
    return !self.widgets_dead and self.picker == null and self.lender == null and
        (self.close_pane_src == 0 or self.tabs.items.len == 0);
}

/// The file browsers a folder of this window can go to: one for every other
/// window that has one, the window used last first.
pub fn others(self: *BrowserView, buf: *[MAX_WINDOWS]*BrowserView) []*BrowserView {
    const own = self.ownerWindow() orelse return buf[0..0];
    const wins = remotectl.liveWindows(self.allocator, c.gtk_window_get_application(@ptrCast(own.app_window))) catch return buf[0..0];
    defer self.allocator.free(wins);
    var n: usize = 0;
    for (wins) |win| {
        if (win == own or win.destroying or n == buf.len) continue;
        const view = winfaces.frontBrowser(win) orelse continue;
        if (!accepts(view) or view.tabs.items.len == 0) continue;
        buf[n] = view;
        n += 1;
    }
    return buf[0..n];
}

/// What a menu calls the window of `views[index]`.
pub fn nameOf(buf: []u8, views: []const *BrowserView, index: usize) []const u8 {
    var shown: [MAX_WINDOWS]tabmoves.Shown = undefined;
    var titles: [MAX_WINDOWS][160]u8 = undefined;
    for (views, 0..) |view, i| {
        const tab = view.currentTab() orelse view.tabs.items[0];
        shown[i] = .{ .title = nav.folderTitle(tab, &titles[i]), .path = tab.root.path, .more = view.tabs.items.len - 1 };
    }
    return tabmoves.windowName(buf, shown[0..views.len], index);
}

/// Give `tab` a window of its own.
pub fn toNewWindow(tab: *BTab) void {
    if (!movable(tab)) return;
    const win = tab.view.ownerWindow() orelse return;
    const to = winfaces.openBareFilesWindow(win) catch |err| return logActionError("move_to_new_window", err);
    if (move(tab, to, 0)) return;
    if (to.ownerWindow()) |empty| empty.destroyToplevel();
}

/// Put `tab` at `index` of the tabs of `to`, a browser of another pane, and
/// show it there. A window left without a folder closes.
/// @return false when nothing moved, which the tab's window then says
pub fn move(tab: *BTab, to: *BrowserView, index: usize) bool {
    const from = tab.view;
    if (from == to or !movable(tab) or !accepts(to)) return false;
    carry(tab, to, index) catch {
        from.setStatus("cannot move the tab: out of memory");
        return false;
    };
    return true;
}

fn carry(tab: *BTab, to: *BrowserView, index: usize) Error!void {
    const from = tab.view;
    const a = to.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var m: Move = .{ .from = from, .to = to, .tab = tab, .last = from.tabs.items.len == 1, .arena = arena.allocator() };

    try m.prepare();
    const unnamed = if (ops.unfinishedRename(from, tab)) |file| try m.arena.dupe(u8, file) else null;

    if (from.preview_state.quick_look != null and from.currentTab() == tab) from.quickLookClose();
    if (from.templates.tab == tab) @import("templates.zig").closeMenu(from);
    @import("dnd.zig").clearHover(tab);
    conflict.closeDialog(from);
    ops.cancelInlineRename(from, tab);
    const lost = tab.hc.state == .dead;
    const place = colview.placeOf(tab);

    const at = m.hand(index);
    // A page that comes to the front gives the focus to the next widget in it:
    // that took the cursor along, and in the icon view the selection.
    c.gtk_widget_set_can_focus(tab.page, 0);
    to.tabhost.adopt(&from.tabhost, tab.page, at);
    tabdrag.install(tab);
    to.refreshStrip();
    from.refreshStrip();
    to.tabhost.setCurrentPage(tab.page);
    c.gtk_widget_set_can_focus(tab.page, 1);

    @import("preview.zig").shareThumbs(from, to, tab.root.path);
    // Bound rows wait for pictures the old window asked for, and so do tiles.
    tab.changed_all = true;
    @import("render.zig").renewWaitingTiles(tab);
    if (lost) {
        if (tab.hc.state == .dead) {
            to.scheduleReconnect(tab.hc.host);
        } else conn.rebindTab(to, tab, tab.hc);
    }
    if (mountbypass.dropProbesFor(from, tab)) mountbypass.onTabOpened(to, tab);
    m.resume_(to);
    m.resume_(from);
    winfaces.showBrowser(to);
    colview.holdPlace(tab, place);
    if (unnamed) |file| say(to, "{s} keeps its name: Enter finishes a rename", .{file});
    if (tab.hc.state == .dead) say(to, "{s} is not connected; trying again", .{tab.hc.label()});
    if (m.stopped) |what| say(to, "{s} was stopped: this window is doing one already", .{what});
    if (from.tabs.items.len == 0) leaveEmpty(from);
}

/// `carry` without its widgets, for the tests of the work that goes along.
pub fn carryWork(tab: *BTab, to: *BrowserView) Error!void {
    var arena = std.heap.ArenaAllocator.init(to.allocator);
    defer arena.deinit();
    const from = tab.view;
    var m: Move = .{ .from = from, .to = to, .tab = tab, .last = from.tabs.items.len == 1, .arena = arena.allocator() };
    try m.prepare();
    _ = m.hand(to.tabs.items.len);
    m.resume_(to);
    m.resume_(from);
}

/// In a toast, because the tab is drawn anew after the move and takes the
/// status line for its count.
fn say(self: *BrowserView, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
    if (self.ownerWindow()) |win| @import("../window.zig").showToast(win, text);
}

const Error = std.mem.Allocator.Error;

/// `weigh` picks what goes along and finds its connections, `reserve` makes
/// room for it, `commit` moves it and cannot fail.
const Pass = enum { weigh, reserve, commit };

const Move = struct {
    from: *BrowserView,
    to: *BrowserView,
    tab: *BTab,
    /// The window's last tab: everything of the window goes with it.
    last: bool,
    arena: std.mem.Allocator,
    staying: std.ArrayList(Place) = .empty,
    /// Connections of the old window with those of the new one to the same
    /// computers.
    hosts: std.ArrayList([2]*HostConn) = .empty,
    /// The records that go along, by `keyOf`.
    going: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Work the new window had no place for.
    stopped: ?[]const u8 = null,

    /// Everything that can fail. Asking for the connections can start work in
    /// `to`, so room there is made after it.
    fn prepare(m: *Move) Error!void {
        for (m.from.tabs.items) |other| if (other != m.tab) try m.staying.append(m.arena, placeOfTab(other));
        try m.all(.weigh);
        try m.all(.reserve);
        try m.to.tabs.ensureUnusedCapacity(m.to.allocator, 1);
    }

    /// Hand over the tab and what goes along.
    /// @return its place among the tabs of `to`
    fn hand(m: *Move, index: usize) usize {
        m.all(.commit) catch unreachable;
        for (m.from.tabs.items, 0..) |t, i| if (t == m.tab) {
            _ = m.from.tabs.orderedRemove(i);
            break;
        };
        const at = @min(index, m.to.tabs.items.len);
        m.to.tabs.insertAssumeCapacity(at, m.tab);
        return at;
    }

    /// Every field of a `BrowserView` that knows a tab or a connection, or
    /// that belongs to one; a test holds this list to the struct.
    fn all(m: *Move, comptime pass: Pass) Error!void {
        const f = m.from;
        const t = m.to;
        try m.rehome(pass, m.tab);
        if (m.tab.query) |q| try m.rehome(pass, q);
        if (m.tab.usage) |u| try m.rehome(pass, u);

        try m.list(pass, &f.op_batches.entries, &t.op_batches.entries);
        try m.list(pass, &f.pending, &t.pending);
        try m.list(pass, &f.pending_opens, &t.pending_opens);
        try m.list(pass, &f.pending_jobs, &t.pending_jobs);
        try m.list(pass, &f.drop_probes, &t.drop_probes);
        try m.list(pass, &f.paste_runs, &t.paste_runs);
        try m.list(pass, &f.conflicts.queue, &t.conflicts.queue);
        try m.list(pass, &f.jobs, &t.jobs);
        try m.list(pass, &f.transfers, &t.transfers);
        try m.list(pass, &f.copy_queue.items, &t.copy_queue.items);
        try m.list(pass, &f.retry_pending, &t.retry_pending);
        try m.list(pass, &f.mediated_retry_tokens, &t.mediated_retry_tokens);
        try m.list(pass, &f.copy_acks, &t.copy_acks);
        try m.list(pass, &f.deferred_transfers, &t.deferred_transfers);
        try m.list(pass, &f.watches, &t.watches);
        try m.list(pass, &f.undo_stack, &t.undo_stack);
        try m.list(pass, &f.redo_stack, &t.redo_stack);
        try m.list(pass, &f.pending_undo, &t.pending_undo);
        try m.list(pass, &f.pending_history, &t.pending_history);
        try m.list(pass, &f.rename_runs, &t.rename_runs);

        try m.slot(pass, "external_paste", "The paste");
        try m.slot(pass, "restore_read", "The restore from the trash");
        try m.slot(pass, "dup", "The search for duplicates");
        try m.slot(pass, "compare", "Compare / Sync");
        try m.slot(pass, "editor_rename", "The rename in your editor");
        try m.scans(pass);
        try m.dialogs(pass);
        try m.unclaimed(pass);
        if (pass == .commit and m.last) m.closedTabs();
    }

    fn list(m: *Move, comptime pass: Pass, from: anytype, to: @TypeOf(from)) Error!void {
        const a = m.to.allocator;
        switch (pass) {
            .weigh => for (from.items) |*rec| {
                if (!m.goes(rec.*)) continue;
                try m.going.put(m.arena, keyOf(rec.*), {});
                try m.rehome(pass, rec);
            },
            .reserve => {
                var n: usize = 0;
                for (from.items) |rec| n += @intFromBool(m.going.contains(keyOf(rec)));
                try to.ensureUnusedCapacity(a, n);
            },
            .commit => {
                var i: usize = 0;
                while (i < from.items.len) {
                    if (!m.going.contains(keyOf(from.items[i]))) {
                        i += 1;
                        continue;
                    }
                    to.appendAssumeCapacity(from.orderedRemove(i));
                    try m.rehome(pass, &to.items[to.items.len - 1]);
                }
            },
        }
    }

    /// One of a kind per window. When the new window has one too, this one
    /// stays behind and ends with the old window.
    fn slot(m: *Move, comptime pass: Pass, comptime name: []const u8, what: []const u8) Error!void {
        const mine = &@field(m.from, name);
        const theirs = &@field(m.to, name);
        const rec = mine.* orelse return;
        if (!m.goes(rec)) return;
        if (pass == .weigh) return m.rehome(pass, rec);
        if (pass == .reserve) return;
        if (theirs.* != null) {
            m.stopped = what;
            if (comptime std.mem.eql(u8, name, "external_paste")) ops.cancelExternalPaste(m.from, m.tab);
            return;
        }
        theirs.* = rec;
        mine.* = null;
        try m.rehome(pass, rec);
    }

    /// The one-of-a-kind jobs that are not behind a pointer.
    fn scans(m: *Move, comptime pass: Pass) Error!void {
        const f = m.from;
        const t = m.to;
        if (f.arch_tab == m.tab) {
            if (f.arch_hc) |hc| _ = try m.host(pass, hc);
            if (pass == .commit) {
                if (t.arch_job == 0) {
                    t.arch_tab = m.tab;
                    t.arch_job = f.arch_job;
                    t.arch_hc = if (f.arch_hc) |hc| try m.host(pass, hc) else null;
                } else if (f.arch_job != 0) m.stopped = "Listing the archive";
                f.arch_tab = null;
                f.arch_job = 0;
                f.arch_hc = null;
            }
        }
        if (pass == .commit and f.register_tab == m.tab) {
            f.register_tab = null;
            t.register_tab = m.tab;
        }
        if (pass == .commit and f.props_stat_tab == m.tab) {
            if (t.props_stat_req == 0) {
                t.props_stat_req = f.props_stat_req;
                t.props_stat_tab = m.tab;
                std.mem.swap(?[]u8, &t.props_stat_path, &f.props_stat_path);
                t.props_stat_for = f.props_stat_for;
            }
            f.props_stat_req = 0;
            f.props_stat_tab = null;
        }
        if (!m.last) return;
        if (f.calc_job != 0) if (f.calc_hc) |hc| {
            const mapped = try m.host(pass, hc);
            if (pass == .commit and t.calc_job == 0) {
                t.calc_job = f.calc_job;
                t.calc_hc = mapped;
                t.calc_total = f.calc_total;
                t.calc_files = f.calc_files;
                f.calc_job = 0;
            }
        };
        if (f.diff.hc) |hc| {
            const mapped = try m.host(pass, hc);
            if (pass == .commit) {
                if (t.diff.hc == null) {
                    std.mem.swap(@TypeOf(t.diff), &t.diff, &f.diff);
                    t.diff.hc = mapped;
                } else m.stopped = "Comparing two files";
            }
        }
    }

    /// The tab's Properties windows, with what they still wait for.
    fn dialogs(m: *Move, comptime pass: Pass) Error!void {
        const f = m.from;
        const t = m.to;
        for (props.open_props.items) |*open| {
            const ctx = props.dialogOf(open.window) orelse continue;
            if (ctx.tab != m.tab) continue;
            try m.rehome(pass, ctx);
            if (pass != .commit) continue;
            open.view = t;
            if (t.ownerWindow()) |win| c.gtk_window_set_transient_for(@ptrCast(open.window), @ptrCast(win.app_window));
        }
        try m.list(pass, &f.probes, &t.probes);
        if (f.attr_request) |*request| if (m.inDialog(request.box)) {
            try m.rehome(pass, request);
            if (pass == .commit) {
                if (t.attr_request == null) {
                    t.attr_request = request.*;
                    f.attr_request = null;
                } else f.endAttrRequest();
            }
        };
        if (f.snap_request) |request| if (m.inDialog(request.box)) {
            try m.rehome(pass, request);
            if (pass == .commit) {
                if (t.snap_request == null) {
                    t.snap_request = request;
                    f.snap_request = null;
                } else props.snapDegrade(f);
            }
        };
    }

    fn inDialog(m: *const Move, widget: *c.GtkWidget) bool {
        const ctx = props.dialogOf(widget) orelse return false;
        return ctx.tab == m.tab;
    }

    /// Changes that nothing waits for but an error message.
    fn unclaimed(m: *Move, comptime pass: Pass) Error!void {
        if (!m.last or pass == .weigh) return;
        const a = m.to.allocator;
        for (m.hosts.items) |pair| {
            if (pass == .reserve) {
                try pair[1].pending_mutations.ensureUnusedCapacity(a, pair[0].pending_mutations.count());
                continue;
            }
            var it = pair[0].pending_mutations.keyIterator();
            while (it.next()) |req| pair[1].pending_mutations.putAssumeCapacity(req.*, {});
            pair[0].pending_mutations.clearRetainingCapacity();
        }
    }

    /// Reopen Closed Tab goes on with the old window's, below the new one's own.
    fn closedTabs(m: *Move) void {
        const theirs = &m.to.closed_tabs.closed;
        const mine = &m.from.closed_tabs.closed;
        while (mine.items.len > 0 and theirs.items.len < tabs.MAX_CLOSED_TABS) {
            theirs.insert(m.to.allocator, 0, mine.items[mine.items.len - 1]) catch return;
            _ = mine.pop();
        }
    }

    // ---- which --------------------------------------------------------

    fn goes(m: *Move, rec: anytype) bool {
        if (m.last) return true;
        return switch (@TypeOf(rec)) {
            *types.Pending, *ops.DropProbe, *ops.PasteRun, *ops.ExternalPaste, *conflict.Item => rec.tab == m.tab,
            *types.PendingJob => switch (rec.kind) {
                .archive_list => m.from.arch_tab == m.tab,
                .query, .disk_usage => rec.tab == m.tab,
                .normal => m.jobGoes(rec.hc, rec.req, 0, placeOfJob(rec)),
                else => false,
            },
            *types.JobRow => m.jobGoes(rec.hc, 0, rec.job, placeOfJob(rec)),
            // A sync-back belongs to its watch, which stays.
            *types.ActiveTransfer => rec.upload_watch == null and m.takes(.{ .host = rec.dst_hc.host, .path = rec.x.dst_root }),
            *jobs.CopyItem, *types.CopyRetry, *jobs.DeferredTransfer => m.takes(.{ .host = rec.dst_hc.host, .path = rec.dst_path }),
            *types.UndoOp => m.takes(placeOfUndo(rec)),
            types.PendingUndo, types.PendingHistory => m.takes(placeOfUndo(rec.op)),
            *types.RenameRun => rec.pairs.items.len > 0 and m.takes(.{ .host = rec.hc.host, .path = rec.pairs.items[0][0] }),
            opbatch.Entry => m.tallyGoes(rec.tally),
            props.LabelProbe => m.inDialog(rec.label),
            jobs.CopyAck => for (m.from.jobs.items) |row| {
                if (row.retry) |copy| if (std.mem.eql(u8, copy.token, rec.token)) break m.goes(row);
            } else false,
            else => false,
        };
    }

    fn takes(m: *const Move, place: Place) bool {
        return tabmoves.takes(place, placeOfTab(m.tab), m.staying.items);
    }

    /// The jobs of one command stay together, or its summary would wait for
    /// answers the other window gets.
    fn jobGoes(m: *Move, hc: *HostConn, req: u32, job: u64, place: Place) bool {
        for (m.from.op_batches.entries.items) |e| {
            if (e.hc == hc and ((req != 0 and e.req == req) or (job != 0 and e.job == job))) return m.tallyGoes(e.tally);
        }
        return m.takes(place);
    }

    fn tallyGoes(m: *Move, tally: @FieldType(opbatch.Entry, "tally")) bool {
        for (m.from.op_batches.entries.items) |e| {
            if (e.tally != tally) continue;
            for (m.from.jobs.items) |row| if (row.hc == e.hc and row.job == e.job and e.job != 0) return m.takes(placeOfJob(row));
            for (m.from.pending_jobs.items) |pj| if (pj.hc == e.hc and pj.req == e.req) return m.takes(placeOfJob(pj));
        }
        return false;
    }

    // ---- where to -----------------------------------------------------

    /// Point what `record` holds of the old window at the new one: its view,
    /// and its connections.
    fn rehome(m: *Move, comptime pass: Pass, record: anytype) Error!void {
        if (pass == .reserve) return;
        const T = @typeInfo(@TypeOf(record)).pointer.child;
        switch (@typeInfo(T)) {
            .pointer => |p| return if (p.size == .one) m.rehome(pass, record.*),
            .@"struct" => {},
            else => return,
        }
        inline for (comptime reflect.fields(T)) |field| {
            const value = &@field(record, field.name);
            switch (field.type) {
                *HostConn => {
                    const hc = try m.host(pass, value.*);
                    if (pass == .commit) value.* = hc;
                },
                ?*HostConn => if (value.*) |old| {
                    const hc = try m.host(pass, old);
                    if (pass == .commit) value.* = hc;
                },
                *BrowserView, ?*BrowserView => if (pass == .commit) {
                    value.* = m.to;
                },
                ?*types.CopyRetry => if (value.*) |retry| try m.rehome(pass, retry),
                CompareCtx.CmpSide => try m.rehome(pass, value),
                else => {},
            }
        }
    }

    fn host(m: *Move, comptime pass: Pass, hc: *HostConn) Error!*HostConn {
        for (m.hosts.items) |pair| if (pair[0] == hc) return pair[1];
        // What the commit asks for was weighed.
        if (pass == .commit) unreachable;
        const new = try hostFor(m.to, hc);
        try m.hosts.append(m.arena, .{ hc, new });
        return new;
    }

    /// Let `self` go on with what it holds now.
    fn resume_(m: *Move, self: *BrowserView) void {
        ops.trimHistory(self, &self.undo_stack);
        ops.trimHistory(self, &self.redo_stack);
        ops.recountHistory(self);
        if (self == m.to) jobs.reclaimMediated(self);
        for (self.pending.items) |p| if (!p.sent and p.hc.state == .ready) self.sendListingOp(p);
        for (self.tabs.items) |t| if (t.hc.state == .ready) {
            _ = @import("search.zig").dispatchQueuedQuery(self, t);
        };
        self.pumpTransferQueue();
        self.pumpCopyQueue();
        self.pumpDeferredTransfers();
        jobs.pumpCopyAcks(self);
        ops.armPaste(self);
        if (self.conflicts.queue.items.len > 0) conflict.showDialog(self);
        self.renderJobs();
    }
};

fn keyOf(rec: anytype) usize {
    return switch (@TypeOf(rec)) {
        types.PendingUndo, types.PendingHistory => @intFromPtr(rec.op),
        jobs.CopyAck => @intFromPtr(rec.token.ptr),
        opbatch.Entry => @intFromPtr(rec.path.ptr),
        props.LabelProbe => @intFromPtr(rec.label),
        []u8 => @intFromPtr(rec.ptr),
        else => @intFromPtr(rec),
    };
}

/// The connection `to` has to the computer of `hc`. One that is lost is not
/// dialed for this: that can ask for a login.
fn hostFor(to: *BrowserView, hc: *HostConn) Error!*HostConn {
    if (hc.state != .dead) return to.hostConnFor(hc.host) orelse error.OutOfMemory;
    var lost: ?*HostConn = null;
    for (to.conns.items) |other| if (hostEq(other.host, hc.host)) {
        if (other.state != .dead) return other;
        lost = other;
    };
    if (lost) |other| return other;
    const new = conn.newHostConn(to, hc.host) orelse return error.OutOfMemory;
    new.state = .dead;
    return new;
}

fn placeOfTab(tab: *const BTab) Place {
    return .{ .host = tab.hc.host, .path = tab.root.path };
}

/// Where a job works: what it makes, else what it takes away. A copy between
/// two computers may run on either, or on a third.
fn placeOfJob(job: anytype) Place {
    if (job.retry) |copy| return .{ .host = copy.dst_hc.host, .path = copy.dst_path };
    return .{ .host = job.hc.host, .path = if (job.paths.dst_len > 0) job.paths.dstPath() else job.paths.srcPath() };
}

fn placeOfUndo(op: *const types.UndoOp) Place {
    return .{ .host = op.host, .path = switch (op.kind) {
        .trash_restore => op.b,
        .rename_batch => std.mem.sliceTo(op.a, 0),
        else => op.a,
    } };
}

// ── menus ────────────────────────────────────────────────────────

const ROW_LABEL = @import("../../filebrowser/commands.zig").label(.move_to_window);
const ROW_ICON: classicmenu.Icon = .{ .name = @import("../../filebrowser/commands.zig").icon(.move_to_window).ptr };

/// The command's name, which says the window while there is only one.
pub fn label(self: *BrowserView, buf: []u8) [:0]const u8 {
    var found: [MAX_WINDOWS]*BrowserView = undefined;
    const views = others(self, &found);
    if (views.len != 1) return ROW_LABEL;
    var name: [160]u8 = undefined;
    return std.fmt.bufPrintSentinel(buf, "{s} “{s}”", .{ ROW_LABEL, nameOf(&name, views, 0) }, 0) catch ROW_LABEL;
}

/// The row that takes `tab` to the other window, with a submenu when there are
/// several.
pub fn addRow(m: classicmenu.Menu, self: *BrowserView, tab: ?*BTab) void {
    var found: [MAX_WINDOWS]*BrowserView = undefined;
    const views = others(self, &found);
    const moving = if (tab) |t| (if (movable(t)) t else null) else null;
    if (views.len == 0 or moving == null) return m.itemIconEnabled(ROW_LABEL, ROW_ICON, false, &onRow, null);
    if (views.len > 1) return addWindows(m.submenuIcon(ROW_LABEL, ROW_ICON), moving.?, views);
    var buf: [256]u8 = undefined;
    m.itemIcon(label(self, &buf), ROW_ICON, &onRow, rowFor(m, moving.?, views[0]) orelse return);
}

fn addWindows(m: classicmenu.Menu, tab: *BTab, views: []const *BrowserView) void {
    for (views, 0..) |to, i| {
        var name: [160]u8 = undefined;
        var z: [200]u8 = undefined;
        m.itemIcon(classicmenu.escapeLabel(nameOf(&name, views, i), &z), .{ .name = "folder-symbolic" }, &onRow, rowFor(m, tab, to) orelse return);
    }
}

/// Take `tab` to the other window, or ask which.
pub fn choose(self: *BrowserView, tab: *BTab) void {
    var found: [MAX_WINDOWS]*BrowserView = undefined;
    const views = others(self, &found);
    if (views.len == 0) return self.setStatus("there is no other window to move this tab to");
    if (views.len == 1) {
        _ = move(tab, views[0], views[0].tabs.items.len);
        return;
    }
    const root = self.newMenu() orelse return;
    addWindows(root.top(), tab, views);
    _ = root.popup(self.root_box, @as(f64, @floatFromInt(c.gtk_widget_get_width(self.root_box))) / 3, 40);
}

/// One row's context, owned by its menu.
const Row = struct { allocator: std.mem.Allocator, tab: *BTab, from: *BrowserView, to: *BrowserView };

fn rowFor(m: classicmenu.Menu, tab: *BTab, to: *BrowserView) ?*Row {
    const row = m.root.allocator.create(Row) catch return null;
    row.* = .{ .allocator = m.root.allocator, .tab = tab, .from = tab.view, .to = to };
    m.root.own(cast.destroyCtx(Row), @ptrCast(row));
    return row;
}

fn onRow(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const row = cast.userData(Row, user orelse return);
    // Either can have gone while the menu was open.
    var found: [MAX_WINDOWS]*BrowserView = undefined;
    if (!row.from.tabAlive(row.tab) or std.mem.indexOfScalar(*BrowserView, others(row.from, &found), row.to) == null) return;
    _ = move(row.tab, row.to, row.to.tabs.items.len);
}

// ── the window left behind ───────────────────────────────────────

/// How long the menu that moved the tab takes to go (`closePaneDeferred`).
const MENU_GONE_MS = 250;

/// The last folder left: end this browser as soon as nothing stands on its
/// widgets any more.
fn leaveEmpty(self: *BrowserView) void {
    if (self.close_pane_src != 0) _ = c.g_source_remove(self.close_pane_src);
    self.close_pane_src = c.g_timeout_add(MENU_GONE_MS, @ptrCast(&onEmpty), @ptrCast(self));
    // Nothing is left to see in it, nor to count.
    self.setStatus("");
    const win = self.ownerWindow() orelse return;
    const pane = self.pane orelse return;
    if (win.panes.items.len == 1 and !pane.shellKnown() and !tabdrag.underway())
        c.gtk_widget_set_visible(win.app_window, 0);
}

fn onEmpty(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    // A drag keeps the window it began in until it ends.
    if (tabdrag.underway()) return 1;
    self.close_pane_src = 0;
    if (self.widgets_dead) return 0;
    const win = self.ownerWindow() orelse return 0;
    const pane = self.pane orelse return 0;
    if (self.tabs.items.len > 0) {
        // A folder came in meanwhile.
        c.gtk_widget_set_visible(win.app_window, 1);
    } else if (pane.shellKnown()) {
        pane.detachBrowser();
        pane.grabFocus();
    } else win.closePaneUnprompted(pane);
    return 0;
}

// ── tests ────────────────────────────────────────────────────────

const t_ = std.testing;

/// Whether a value of `T` reaches a tab or a connection in that many steps.
fn holds(comptime T: type, comptime steps: usize) bool {
    if (T == HostConn or T == BTab) return true;
    if (T == BrowserView or T == @import("../pane.zig").Pane or T == @import("../window.zig").Window or steps == 0) return false;
    return switch (@typeInfo(T)) {
        .pointer => |p| holds(p.child, steps - 1),
        .optional => |o| holds(o.child, steps),
        .@"struct" => for (reflect.fields(T)) |field| {
            if (holds(field.type, steps - 1)) break true;
        } else false,
        else => false,
    };
}

test "every field of a browser that knows a tab or a connection has an answer for a move" {
    @setEvalBranchQuota(400_000);
    const moved = [_][]const u8{
        "op_batches", "pending",         "pending_opens", "pending_jobs",   "drop_probes",        "paste_runs",
        "conflicts",  "jobs",            "transfers",     "copy_queue",     "retry_pending",      "copy_acks",
        "watches",    "pending_history", "rename_runs",   "external_paste", "deferred_transfers", "restore_read",
        "dup",        "compare",         "arch_hc",       "arch_tab",       "register_tab",       "props_stat_tab",
        "calc_hc",    "diff",            "probes",        "attr_request",   "snap_request",       "inline_rename",
        "conns",      "tabs",
    };
    // Asked for again by the new window, or closed on the way.
    const left = [_][]const u8{
        "completion_request", "templates",     "preview_read",  "preview_state", "remote_thumbs", "remote_thumb_queue",
        "openwith",           "git_rhc",       "bypass_probes", "locbar",        "media",         "jobs_panel",
        "thumb_ctx",          "preview_image",
    };
    inline for (comptime reflect.fields(BrowserView)) |field| {
        if (comptime !holds(field.type, 7)) continue;
        const known = for (moved ++ left) |name| {
            if (std.mem.eql(u8, name, field.name)) break true;
        } else false;
        errdefer std.debug.print("BrowserView.{s}: say in tabmove.zig what becomes of it\n", .{field.name});
        try t_.expect(known);
    }
}
