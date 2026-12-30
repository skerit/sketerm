//! Browser tabs, navigation and the path bar.
//!
//! Tabs are cheap VIEW state; history entries are host-qualified SPEC
//! strings so back/forward can cross hosts. Also holds the path-entry
//! completion popover, select-by-pattern and the type-ahead jump.

const std = @import("std");
const c = @import("../../c.zig").c;
const search_job = @import("../../mux/jobs/search.zig");
const input = @import("../input.zig");
const places_mod = @import("../../filebrowser/places.zig");

const BTab = @import("types.zig").BTab;
const BrowserView = @import("view.zig").BrowserView;
const BypassHit = @import("../../filebrowser/paths.zig").BypassHit;
const Dir = @import("types.zig").Dir;
const Entry = @import("types.zig").Entry;
const HostConn = @import("types.zig").HostConn;
const NavigationIntent = @import("types.zig").NavigationIntent;
const Pending = @import("types.zig").Pending;
const SelectionSet = @import("types.zig").SelectionSet;
const colview = @import("colview.zig");
const render_mod = @import("render.zig");
const commands = @import("commands.zig");
const mountbypass = @import("mountbypass.zig");
const completionMatches = @import("../../filebrowser/paths.zig").completionMatches;
const hostEq = @import("../../filebrowser/paths.zig").hostEq;
const hosts = @import("../../machines/hosts.zig");
const mountBypass = @import("../../filebrowser/paths.zig").mountBypass;
const parseSpec = @import("../../filebrowser/paths.zig").parseSpec;
const cast = @import("../../util/cast.zig");
const connectPopoverAutoUnparent = @import("menu.zig").connectPopoverAutoUnparent;

pub const PathCompletion = struct {
    req: u32,
    hc: *HostConn,
    display_prefix: []u8,
    typed_prefix: []u8,
    names: std.ArrayList([]u8) = .empty,

    pub fn destroy(self: *PathCompletion, allocator: std.mem.Allocator) void {
        allocator.free(self.display_prefix);
        allocator.free(self.typed_prefix);
        for (self.names.items) |name| allocator.free(name);
        self.names.deinit(allocator);
        allocator.destroy(self);
    }
};

/// Open a new internal tab from a location spec ("host:/path" /
/// "/path"; bare paths inherit the current tab's host).
pub fn newTabSpec(self: *BrowserView, spec: []const u8) ?*BTab {
    const loc = parseSpec(spec);
    const host = if (loc.current_host)
        (if (self.currentTab()) |t| t.hc.host else null)
    else
        loc.host;
    return self.newTab(if (host) |h| @as(?[]const u8, h) else null, loc.path);
}

pub fn newTab(self: *BrowserView, host: ?[]const u8, path: []const u8) ?*BTab {
    // These three failures are all out-of-memory; say so rather than
    // return null to a caller that has no way to tell the user.
    const hc = self.hostConnFor(host) orelse {
        self.setStatus("cannot open a tab: out of memory");
        return null;
    };
    const dir = self.makeDir(path) orelse {
        self.setStatus("cannot open a tab: out of memory");
        return null;
    };
    const tab = self.allocator.create(BTab) catch {
        dir.deinit();
        self.setStatus("cannot open a tab: out of memory");
        return null;
    };

    const page = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_hexpand(page, 1);
    c.gtk_widget_set_vexpand(page, 1);

    const content = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_set_hexpand(content, 1);
    c.gtk_widget_set_vexpand(content, 1);
    const miller_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_set_visible(miller_box, 0);
    c.gtk_box_append(@ptrCast(content), miller_box);

    // The listing area's own message: shown instead of the rows when
    // there are none, so "empty", "still listing", "no matches" and
    // "refused, and here is why" can never look alike.
    const empty_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_hexpand(empty_box, 1);
    c.gtk_widget_set_vexpand(empty_box, 1);
    c.gtk_widget_set_valign(empty_box, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_halign(empty_box, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(empty_box, 0);
    // Focusable on purpose: while this shows, the rows are hidden, and
    // a hidden widget cannot hold focus. Without somewhere for focus to
    // land inside the browser face, its chords (Ctrl+Shift+B included)
    // stop reaching it the moment a listing comes up empty.
    c.gtk_widget_set_focusable(empty_box, 1);
    const empty_spinner = c.gtk_spinner_new();
    c.gtk_widget_set_size_request(empty_spinner, 32, 32);
    c.gtk_widget_set_halign(empty_spinner, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_margin_bottom(empty_spinner, 6);
    c.gtk_widget_set_visible(empty_spinner, 0);
    c.gtk_box_append(@ptrCast(empty_box), empty_spinner);
    const empty_title = c.gtk_label_new("");
    c.gtk_widget_add_css_class(empty_title, "title-2");
    c.gtk_label_set_wrap(@ptrCast(empty_title), 1);
    c.gtk_label_set_justify(@ptrCast(empty_title), c.GTK_JUSTIFY_CENTER);
    c.gtk_box_append(@ptrCast(empty_box), empty_title);
    const empty_detail = c.gtk_label_new("");
    c.gtk_widget_add_css_class(empty_detail, "dim-label");
    c.gtk_label_set_wrap(@ptrCast(empty_detail), 1);
    c.gtk_label_set_max_width_chars(@ptrCast(empty_detail), 60);
    // NOT selectable: a selectable label is focusable and swallows key
    // presses, which silently killed every browser chord (Ctrl+Shift+B
    // included) as soon as this message was the only thing on screen.
    c.gtk_label_set_justify(@ptrCast(empty_detail), c.GTK_JUSTIFY_CENTER);
    c.gtk_box_append(@ptrCast(empty_box), empty_detail);
    c.gtk_box_append(@ptrCast(content), empty_box);

    const scroller = c.gtk_scrolled_window_new();
    c.gtk_widget_set_hexpand(scroller, 1);
    c.gtk_widget_set_vexpand(scroller, 1);
    // The GtkColumnView is the scrollable child: its header stays
    // pinned while the rows scroll, and an over-wide column set gets
    // a REAL horizontal scrollbar moving header and rows as one
    // widget (they are one widget).
    c.gtk_scrolled_window_set_overlay_scrolling(@ptrCast(scroller), 1);
    c.gtk_box_append(@ptrCast(content), scroller);
    c.gtk_box_append(@ptrCast(page), content);

    tab.* = .{
        .view = self,
        .hc = hc,
        .root = dir,
        .page = page,
        .listing_box = content,
        .colview = undefined,
        .tab_label = undefined,
        .scroller = scroller,
        .miller_box = miller_box,
        .empty_box = empty_box,
        .empty_title = @ptrCast(@alignCast(empty_title)),
        .empty_detail = @ptrCast(@alignCast(empty_detail)),
        .empty_spinner = empty_spinner.?,
    };
    self.tabs.append(self.allocator, tab) catch {
        tab.root.deinit();
        self.allocator.destroy(tab);
        return null;
    };

    // The listing itself: model, columns, activation, selection,
    // context-menu/sticky/key controllers and the DnD target all
    // live in colview.zig.
    const cv = colview.installColumnView(self, tab);
    c.gtk_scrolled_window_set_child(@ptrCast(scroller), cv);
    // A narrower viewport must shrink the Name column, not push the
    // rest of the columns behind a horizontal scrollbar.
    colview.installWidthFit(tab);

    // The content box behind the rows: the background menu for the
    // states where the rows are HIDDEN (empty folder, failed listing)
    // and the column view's gesture therefore cannot fire. Bubble
    // phase and gated on empty_box visibility, so it never doubles
    // the view's own background menu.
    const area_click = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(area_click), 3);
    _ = c.g_signal_connect_data(area_click, "pressed", @ptrCast(&@import("menu.zig").onAreaRightClick), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(content, @ptrCast(area_click));

    // Mouse side buttons navigate history anywhere in the listing;
    // middle click opens folders in tabs and closes this one.
    self.installNavGestures(tab, page);
    // Ctrl+wheel zoom, then the config defaults, then the folder's
    // remembered view settings (an explicit TabState restore runs
    // after newTab and wins over everything).
    self.installViewGestures(tab, page);
    if (self.ownerWindow()) |win| {
        tab.view_mode = win.config.files_default_view;
        tab.show_hidden = win.config.files_show_hidden;
    }
    self.applyFolderMemory(tab);

    // The label + close button + middle-click/scroll gestures are the
    // shared tab-host recipe; the browser layers its own right-click
    // menu and file-drop target on the returned label box.
    const handle = self.tabhost.addPage(page.?, "...") orelse {
        for (self.tabs.items, 0..) |t, j| {
            if (t == tab) {
                _ = self.tabs.orderedRemove(j);
                break;
            }
        }
        tab.deinit();
        self.setStatus("cannot open a tab: out of memory");
        return null;
    };
    tab.tab_label = handle.label;
    self.installTabConveniences(tab, handle.box);
    self.tabhost.setCurrentPage(page.?);
    self.refreshStrip();
    self.updateTabLabel(tab);
    self.openDir(tab, dir);
    // Render once now: the listing area then says "Listing..." (or the
    // refusal, when the host is already known to be unreachable)
    // instead of showing a blank that reads as an empty folder.
    self.renderTab(tab);
    self.syncPathEntry(tab);
    self.refreshGitOverlay(tab);
    if (hc.state == .connecting) self.setStatusFmt("connecting to {s}…", .{hc.label()});
    // A tab opened straight onto a mount path (`sketerm files /mnt/box`,
    // a restored tab) gets the same bypass check a navigation does.
    if (host == null) mountbypass.onTabOpened(self, tab);
    return tab;
}

pub fn currentTab(self: *BrowserView) ?*BTab {
    if (self.widgets_dead) return null;
    const idx = c.gtk_notebook_get_current_page(self.notebook);
    if (idx < 0) return null;
    const page = c.gtk_notebook_get_nth_page(self.notebook, idx) orelse return null;
    for (self.tabs.items) |t| {
        if (t.page == page) return t;
    }
    return null;
}

pub fn closeTab(self: *BrowserView, tab: *BTab) void {
    self.verifyInlineRenameTeardown(tab, "tab");
    self.cancelInlineRename(tab);
    // Snapshot first: undo-close-tab needs the location AND the
    // history this is about to free.
    self.stashClosedTab(tab);
    @import("ops.zig").cancelDropStateForTab(self, tab);
    self.visualForget(tab);
    if (self.register_tab == tab) self.register_tab = null;
    if (self.arch_tab == tab) {
        self.arch_tab = null;
        self.arch_job = 0;
    }
    var i: usize = 0;
    while (i < self.pending.items.len) {
        if (self.pending.items[i].tab == tab) self.dropPending(i) else i += 1;
    }
    // All of this must run while the page's widgets are still alive:
    // the tab's extra reference on the column view's sorter must not
    // outlive the view (BTab.releaseSorter).
    self.severTab(tab, .alone);
    @import("diskusage.zig").forget(tab);
    const page_idx = c.gtk_notebook_page_num(self.notebook, tab.page);
    if (page_idx >= 0) c.gtk_notebook_remove_page(self.notebook, page_idx);
    for (self.tabs.items, 0..) |t, j| {
        if (t == tab) {
            _ = self.tabs.orderedRemove(j);
            break;
        }
    }
    tab.deinit();
    self.refreshStrip();
    if (self.currentTab()) |t| {
        self.syncPathEntry(t);
        self.renderTab(t);
    }
}

/// Navigate a tab to (host, path), recording history. Back/forward
/// traversal goes through navigateSpecMode with its own intent.
pub fn navigate(self: *BrowserView, tab: *BTab, host_in: ?[]const u8, path_in: []const u8) void {
    self.navigateMode(tab, host_in, path_in, .push);
}

pub fn navigateMode(self: *BrowserView, tab: *BTab, host_in: ?[]const u8, path_in: []const u8, intent: NavigationIntent) void {
    // Mount bypass: a local path under an sshfs/NFS mount is browsed
    // through the source host's own daemon (fast listings, push
    // deltas, host-side jobs) -- once that mount has been proven to
    // show the host's files. The first visit lands on the mount and
    // starts the proof (mountbypass.zig); a proven mount reroutes here.
    var host = host_in;
    var path = path_in;
    var bp: BypassHit = .{};
    var probe_mount = false;
    if (host == null and intent != .reroute and mountBypass(path, &bp)) {
        if (mountbypass.verifiedFor(self, bp.mountpoint())) |v| {
            host = v.host;
            path = bp.path();
            mountbypass.linkTab(self, tab, v.mountpoint, v.root, v.host);
            self.setStatusFmt("via sketerm: {s} (bypassed mount {s})", .{ v.host, bp.mountpoint() });
        } else {
            // Probed once this navigation is committed, so the answer
            // is matched against THIS navigation's generation.
            probe_mount = true;
        }
    }
    const same_host = hostEq(tab.hc.host, host);
    if (same_host and tab.hc.state != .dead and !tab.root.isFlat() and
        tab.root.archive.len == 0 and std.mem.eql(u8, tab.root.path, path))
    {
        // Already there: nothing to list, but a history move still
        // has to walk the stacks (a location can repeat in them).
        switch (intent) {
            .push => {},
            else => {
                self.applyHistoryIntent(tab, intent);
                self.syncPathEntry(tab);
            },
        }
        return;
    }
    const new_hc = if (same_host and tab.hc.state != .dead)
        tab.hc
    else
        self.hostConnFor(host) orelse return;
    const new_dir = self.makeDir(path) orelse return;
    tab.navigation_generation +%= 1;
    if (tab.navigation_generation == 0) tab.navigation_generation = 1;
    // Navigation is transactional: the visible root and history do
    // not change until the candidate listing succeeds.
    const p = self.allocator.create(Pending) catch {
        new_dir.deinit();
        return;
    };
    p.* = .{ .req = self.nextReq(), .tab = tab, .dir = new_dir, .hc = new_hc, .op = .open_view, .navigation = intent, .navigation_generation = tab.navigation_generation };
    self.pending.append(self.allocator, p) catch {
        self.allocator.destroy(p);
        new_dir.deinit();
        return;
    };
    p.listing_generation = new_dir.snapshot.begin(self.allocator);
    if (new_hc.state == .dead) {
        self.setStatus("destination host is unavailable");
        self.dropPending(self.pending.items.len - 1);
        return;
    }
    // The location changes NOW: the click's feedback is immediate —
    // an empty streaming page whose rows fill in as chunks land, not
    // a frozen click while a slow host computes the first reply.
    // Ownership of the candidate moves to the tab here (navigation
    // nulled, so no later dropPending frees it); a refused listing
    // lands as a load error on the visible dir, and Back works
    // because the history move already happened.
    new_dir.streaming = true;
    p.navigation = null;
    self.commitNavigation(tab, new_hc, new_dir, intent, "");
    if (new_hc.state == .ready) self.sendListingOp(p);
    if (probe_mount) mountbypass.begin(self, tab, &bp, tab.root.path);
}

/// `path` is called `to` now, or gone (null): whatever tab of any window
/// shows it, or a folder in it, goes along, or to the folder that held it.
pub fn follow(host: ?[]const u8, path: []const u8, to: ?[]const u8) void {
    var each = @import("places.zig").views();
    while (each.next()) |view| {
        if (view.widgets_dead) continue;
        for (view.tabs.items) |tab| {
            // What a search or an archive lists is no folder.
            if (tab.root.isFlat() or tab.root.archive.len > 0 or !hostEq(tab.hc.host, host)) continue;
            var buf: [4096]u8 = undefined;
            const now = @import("../../filebrowser/paths.zig").followed(&buf, tab.root.path, path, to) orelse continue;
            view.navigateMode(tab, host, now, .reroute);
            if (to == null) view.setStatusFmt("{s} is gone, so this is the folder it was in", .{std.fs.path.basename(path)});
        }
    }
}

pub fn navigateSpec(self: *BrowserView, tab: *BTab, spec: []const u8) void {
    self.navigateSpecMode(tab, spec, .push);
}

pub fn navigateSpecMode(self: *BrowserView, tab: *BTab, spec: []const u8, intent: NavigationIntent) void {
    const loc = parseSpec(spec);
    // Spec strings from history/path-entry may alias tab state
    // that navigate() frees — copy to the stack first.
    var hbuf: [256]u8 = undefined;
    var pbuf: [4096]u8 = undefined;
    if (loc.path.len >= pbuf.len) return;
    @memcpy(pbuf[0..loc.path.len], loc.path);
    const path = pbuf[0..loc.path.len];
    var host: ?[]const u8 = null;
    if (loc.current_host) {
        if (tab.hc.host) |h| {
            if (h.len >= hbuf.len) return;
            @memcpy(hbuf[0..h.len], h);
            host = hbuf[0..h.len];
        }
    } else if (loc.host) |h| {
        if (h.len >= hbuf.len) return;
        @memcpy(hbuf[0..h.len], h);
        host = hbuf[0..h.len];
    }
    self.navigateMode(tab, host, path, intent);
}

pub fn goBack(self: *BrowserView, tab: *BTab) void {
    if (@import("diskusage.zig").leave(tab)) return;
    if (tab.back.items.len == 0) return;
    self.navigateSpecMode(tab, tab.back.items[tab.back.items.len - 1], .{ .back = 1 });
}

pub fn goForward(self: *BrowserView, tab: *BTab) void {
    if (tab.usage != null) return;
    if (tab.fwd.items.len == 0) return;
    self.navigateSpecMode(tab, tab.fwd.items[tab.fwd.items.len - 1], .{ .forward = 1 });
}

/// Move the tab's history stacks for a navigation that has landed.
/// A multi-step jump is exactly the sequence of single steps it
/// replaces: every entry it skipped ends up on the opposite stack,
/// nearest first.
pub fn applyHistoryIntent(self: *BrowserView, tab: *BTab, intent: NavigationIntent) void {
    var current_buf: [4300]u8 = undefined;
    const current = self.allocator.dupe(u8, tab.spec(&current_buf)) catch null;
    switch (intent) {
        .push => {
            if (current) |value| tab.back.append(self.allocator, value) catch self.allocator.free(value);
            for (tab.fwd.items) |value| self.allocator.free(value);
            tab.fwd.clearRetainingCapacity();
        },
        .back => |steps| {
            if (current) |value| tab.fwd.append(self.allocator, value) catch self.allocator.free(value);
            var i: usize = 1;
            while (i < steps) : (i += 1) {
                const skipped = tab.back.pop() orelse break;
                tab.fwd.append(self.allocator, skipped) catch self.allocator.free(skipped);
            }
            if (tab.back.pop()) |value| self.allocator.free(value);
        },
        .forward => |steps| {
            if (current) |value| tab.back.append(self.allocator, value) catch self.allocator.free(value);
            var i: usize = 1;
            while (i < steps) : (i += 1) {
                const skipped = tab.fwd.pop() orelse break;
                tab.back.append(self.allocator, skipped) catch self.allocator.free(skipped);
            }
            if (tab.fwd.pop()) |value| self.allocator.free(value);
        },
        // The same place seen through another daemon: history keeps
        // the entry it already has.
        .reroute => if (current) |value| self.allocator.free(value),
    }
    while (tab.back.items.len > 100) self.allocator.free(tab.back.orderedRemove(0));
    while (tab.fwd.items.len > 100) self.allocator.free(tab.fwd.orderedRemove(0));
}

const FreeNavigationState = struct { req: u32, dirty: bool };

fn freeNavigationState(req: u32, previous_host_ready: bool) FreeNavigationState {
    if (req != 0 and previous_host_ready) return .{ .req = req, .dirty = true };
    return .{ .req = 0, .dirty = false };
}

pub fn commitNavigation(self: *BrowserView, tab: *BTab, hc: *HostConn, candidate: *Dir, intent: NavigationIntent, canonical: []const u8) void {
    // The name that is typed in a row goes with the rows of its folder. The
    // toolbar's Back and the mouse's take no focus, which ends it elsewhere,
    // and it would hold back the render of the new folder.
    self.cancelInlineRename(tab);
    @import("diskusage.zig").forget(tab);
    if (tab.pending_reveal) |path| {
        const parent = std.fs.path.dirname(path) orelse "/";
        const reveal_host = tab.pending_reveal_host orelse "";
        const target_host = hc.host orelse "";
        if (!std.mem.eql(u8, parent, candidate.path) or !std.mem.eql(u8, reveal_host, target_host)) {
            self.allocator.free(path);
            tab.pending_reveal = null;
            if (tab.pending_reveal_host) |host| self.allocator.free(host);
            tab.pending_reveal_host = null;
        }
    }
    if (canonical.len > 0 and !std.mem.eql(u8, candidate.path, canonical)) {
        const owned = self.allocator.dupe(u8, canonical) catch null;
        if (owned) |path| {
            self.allocator.free(candidate.path);
            candidate.path = path;
        }
    }
    // A landed navigation settles the previous refusal.
    tab.clearNavError();
    self.applyHistoryIntent(tab, intent);
    mountbypass.onNavigated(self, tab, hc.host, candidate.path);
    tab.selected.clear(self.allocator);
    // The rows the visual range was anchored in are about to go.
    self.visualForget(tab);
    self.ta_len = 0;
    tab.dropSubdirsUnder(tab.root.path);
    self.cancelPendingDir(tab.root);
    self.closeViewOf(tab.hc, tab.root);
    tab.root.deinit();
    tab.root = candidate;
    const free_state = freeNavigationState(tab.free_req, tab.hc.state == .ready);
    tab.hc = hc;
    // The old root may have lived on another filesystem. Never show
    // its capacity while the new root's statfs is in flight. Preserve
    // a request that can still answer: its late reply triggers exactly
    // one refresh for this new root instead of becoming unrecognized.
    tab.free_bytes = null;
    tab.free_req = free_state.req;
    tab.free_dirty = free_state.dirty;
    // A running query (flat view, search results) belonged to the OLD
    // root; the new folder brings its own remembered view settings,
    // and the host job has nothing left to fill.
    self.queryForget(tab);
    // A media batch in flight was asked for rows that no longer
    // exist; its answers would be paid for and thrown away.
    self.mediaResetForNavigation();
    // Queued thumbnail fetches belonged to the rows just left behind;
    // the new folder's rows re-queue theirs at first render.
    self.dropQueuedThumbs();
    self.applyFolderMemory(tab);
    self.updateTabLabel(tab);
    self.syncPathEntry(tab);
    self.renderTab(tab);
    self.refreshGitOverlay(tab);
    var recent_buf: [4300]u8 = undefined;
    self.recordRecentSpec(tab.spec(&recent_buf));
    // The information panel and the picker hook follow LOCATION changes
    // as well as selection ones: the selection was just emptied without
    // a selection-changed signal (the model is rebuilt, not deselected),
    // so without this the panel keeps describing the entry that was
    // selected in the folder just left, and the picker's name entry a
    // name that only meant something there.
    self.updatePreview();
    // The row (or breadcrumb button) that was clicked to get here has
    // just been destroyed with its widget; GTK then moves focus to
    // whatever visible widget it finds -- outside the browser -- and
    // every chord stops working.
    self.refocusListingAfterNav();
}

pub fn goUp(self: *BrowserView, tab: *BTab) void {
    if (tab.usage != null) {
        _ = @import("diskusage.zig").goUp(tab);
        return;
    }
    const parent = std.fs.path.dirname(tab.root.path) orelse return;
    if (parent.len == 0) return;
    var buf: [4096]u8 = undefined;
    const copy = if (parent.len < buf.len) blk: {
        @memcpy(buf[0..parent.len], parent);
        break :blk buf[0..parent.len];
    } else return;
    var hbuf: [256]u8 = undefined;
    var host: ?[]const u8 = null;
    if (tab.hc.host) |h| {
        if (h.len >= hbuf.len) return;
        @memcpy(hbuf[0..h.len], h);
        host = hbuf[0..h.len];
    }
    self.navigate(tab, host, copy);
}

pub fn toggleExpand(self: *BrowserView, tab: *BTab, dir_path: []const u8) void {
    // The row's identity (path, depth, kind) does not change when it
    // expands or collapses, so the windowed splice keeps its item: only
    // the children are inserted or removed. That is what keeps GTK's
    // scroll anchor and keyboard focus on it -- naming the row changed
    // here once replaced its item, which dropped both and sent the
    // listing (and the next Up/Down) to the top. The chevron, the one
    // thing on the row that shows the state, is flipped in place, and
    // the row becomes GTK's scroll anchor so the children push the rows
    // BELOW it rather than the viewport (the anchor is otherwise the
    // last clicked row, which may sit further down).
    colview.anchorRow(tab, dir_path);
    if (tab.subdirByPath(dir_path)) |_| {
        // Selected entries inside the folder go out of sight with it;
        // the selection moves to the folder (Nemo), so the next Down
        // steps on from the folder and no verb acts on hidden rows.
        // Visible selected rows stay selected.
        const handed = tab.selected.collapseInto(self.allocator, dir_path);
        tab.dropSubdirsUnder(dir_path);
        self.renderTab(tab);
        colview.refreshExpander(tab, dir_path);
        if (handed) {
            colview.takeCursor(tab, dir_path);
            self.updatePreview();
        }
        return;
    }
    const d = self.makeDir(dir_path) orelse return;
    tab.subdirs.append(self.allocator, d) catch {
        d.deinit();
        return;
    };
    colview.refreshExpander(tab, dir_path);
    self.openDir(tab, d);
}

pub fn updateTabLabel(_: *BrowserView, tab: *BTab) void {
    var buf: [560]u8 = undefined;
    var z: [560:0]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&z, "{s}", .{folderTitle(tab, &buf)}, 0) catch return;
    c.gtk_label_set_text(tab.tab_label, text.ptr);
}

/// The folder's name, after that of its computer when it is another one.
pub fn folderTitle(tab: *const BTab, buf: []u8) []const u8 {
    const base = std.fs.path.basename(tab.root.path);
    const name = if (base.len == 0) "/" else base;
    var place: [256]u8 = undefined;
    const host = tab.hc.host orelse return name;
    return std.fmt.bufPrint(buf, "{s}: {s}", .{ hosts.placeLabel(null, &place, host), name }) catch name;
}

/// Feed the pane's inner titlebar the current directory's display
/// name (same text as the inner tab label) while the browser face
/// is the one showing.
pub fn applyPaneFaceTitle(self: *BrowserView) void {
    const pane = self.pane orelse return;
    if (!pane.browserFaceVisible()) return;
    const tab = self.currentTab() orelse return;
    var buf: [560]u8 = undefined;
    pane.setFaceTitle(folderTitle(tab, &buf));
}

pub fn syncPathEntry(self: *BrowserView, tab: *BTab) void {
    if (self.currentTab() != tab) return;
    var buf: [4200]u8 = undefined;
    const spec = tab.spec(&buf);
    var z: [4300:0]u8 = undefined;
    const n = @min(spec.len, z.len - 1);
    @memcpy(z[0..n], spec[0..n]);
    z[n] = 0;
    self.syncing_path_entry = true;
    c.gtk_editable_set_text(@ptrCast(self.path_entry), &z);
    self.syncing_path_entry = false;
    // A location that could not be opened must not be presented as the
    // one you are looking at: both faces of the control carry the
    // error style while the tab's own listing is refused.
    const refused = tab.root.load_error != null;
    if (refused)
        c.gtk_widget_add_css_class(@ptrCast(@alignCast(self.path_entry)), "error")
    else
        c.gtk_widget_remove_css_class(@ptrCast(@alignCast(self.path_entry)), "error");
    // The entry no longer holds what the user was completing.
    self.cancelPathCompletion();
    // The breadcrumb is the same location control's other face.
    self.rebuildCrumbs(tab);
    c.gtk_widget_set_sensitive(self.back_button, @intFromBool(tab.back.items.len > 0));
    c.gtk_widget_set_sensitive(self.fwd_button, @intFromBool(tab.fwd.items.len > 0));
    // Every committed navigation (and inner-tab switch) lands here for
    // the current tab: keep the pane's titlebar on the directory name.
    self.applyPaneFaceTitle();
}

pub fn setStatus(self: *BrowserView, msg: []const u8) void {
    // The guard belongs with the widget access, not with each caller:
    // teardown-time paths (savePlaces flushed from `deinit`, which runs
    // with `widgets_dead` already set) report failures through here, and
    // the label is finalized by then.
    if (self.widgets_dead) return;
    var buf: [256:0]u8 = undefined;
    const strz = @import("../../util/strz.zig");
    c.gtk_label_set_text(self.status_label, strz.copyZ(&buf, strz.clipUtf8(msg, buf.len - 1)));
}

pub fn setStatusFmt(self: *BrowserView, comptime fmt: []const u8, args: anytype) void {
    // Two long names and a path: what does not fit would show the format.
    var buf: [4096 + 1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
    self.setStatus(msg);
}

pub fn countSelected(tab: *BTab) usize {
    return colview.countSelected(tab);
}

/// The listing entry `path` names in `tab`, or null when the tab no
/// longer holds it.
///
/// The ordinary case is resolved by parent directory (O(1) dir
/// lookup). A FLAT tab -- search results, panelize output, registers
/// -- has rows from anywhere under one Dir, keyed by `target`, so its
/// root is asked directly; before that, every caller silently got
/// null for a search hit and quietly lost preview metadata,
/// Properties and the file-vs-directory verdict on those rows.
pub fn entryForPath(tab: *BTab, path: []const u8) ?*Entry {
    if (tab.root.findPath(path)) |e| return e;
    // Expanded subdirectories: only the ordinary form can match, and
    // findPath rejects a non-matching parent in one comparison.
    for (tab.subdirs.items) |d| {
        if (d.findPath(path)) |e| return e;
    }
    for (tab.ancestors.items) |d| {
        if (d.findPath(path)) |e| return e;
    }
    return null;
}

/// One chord the browser face claims before the global binding table
/// ever sees it, beyond the commands' own keys (`commands.keys`).
///
/// The two tables ARE the enumeration: `onBrowserKey` dispatches
/// through them, and the audit test below cross-references every entry
/// against `input.default_bindings`, so a chord that starts shadowing a
/// global action fails the suite instead of waiting for a reviewer.
pub const Chord = struct {
    /// Lower-cased keyval (`gdk_keyval_to_lower` is identity for the
    /// non-letter keys, so the handler can match one form).
    keyval: c_uint,
    mods: c_uint,
    /// What the browser face does with it (audit failure message).
    what: []const u8,
    /// Returns true when the chord was consumed; false keeps
    /// dispatching (Escape with no type-ahead prefix).
    /// null = the chord is consumed by a per-tab CAPTURE-phase
    /// controller instead (visual mode's movement keys, which
    /// GtkListBox would otherwise swallow before this handler runs);
    /// it is listed here so the audit still covers it.
    run: ?*const fn (self: *BrowserView) bool = null,
};

/// The chords that are no command of their own: gestures on the
/// listing and its type-ahead, and the transfers popover.
///
/// These and the command keys are HARDCODED: a user who rebinds an
/// action in config.conf changes the global table (which this handler
/// still consults, last), not this list.
pub const browser_chords = [_]Chord{
    .{
        .keyval = c.GDK_KEY_j,
        .mods = c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK,
        .what = "toggle the transfers popover",
        .run = &chordTransfers,
    },
    // Marking is capture phase too: GtkListBox binds Ctrl+Space to
    // activate-cursor-row, which OPENS the focused file.
    .{ .keyval = c.GDK_KEY_Insert, .mods = 0, .what = "toggle mark, step down" },
    .{ .keyval = c.GDK_KEY_space, .mods = c.GDK_CONTROL_MASK, .what = "toggle mark, step down" },
    .{ .keyval = c.GDK_KEY_KP_Space, .mods = c.GDK_CONTROL_MASK, .what = "toggle mark, step down" },
    // Tree navigation, consumed by selection.zig's capture handler.
    .{ .keyval = c.GDK_KEY_Right, .mods = 0, .what = "expand focused directory (tree)" },
    .{ .keyval = c.GDK_KEY_Left, .mods = 0, .what = "collapse focused directory / go to parent row (tree)" },
    .{ .keyval = c.GDK_KEY_BackSpace, .mods = 0, .what = "type-ahead backspace", .run = &chordTypeaheadBackspace },
    .{ .keyval = c.GDK_KEY_Escape, .mods = 0, .what = "clear the type-ahead prefix", .run = &chordTypeaheadReset },
    // Visual mode's own keys: consumed per tab, in capture phase.
    .{ .keyval = c.GDK_KEY_Up, .mods = 0, .what = "visual mode: extend up" },
    .{ .keyval = c.GDK_KEY_Down, .mods = 0, .what = "visual mode: extend down" },
    .{ .keyval = c.GDK_KEY_Home, .mods = 0, .what = "visual mode: extend to the top" },
    .{ .keyval = c.GDK_KEY_End, .mods = 0, .what = "visual mode: extend to the bottom" },
    .{ .keyval = c.GDK_KEY_Return, .mods = 0, .what = "visual mode: commit" },
    .{ .keyval = c.GDK_KEY_KP_Enter, .mods = 0, .what = "visual mode: commit" },
};

/// The global action a command's key DELIBERATELY shadows while the
/// browser face has focus; null means the key must stay free in
/// `input.zig`.
///
/// - Ctrl+Shift+A shadows `copy_screen`. The browser face COVERS the
///   pane's terminal, so copying its screen has no visible subject;
///   Ctrl+Shift+A is Dolphin's invert-selection chord.
/// - Ctrl+Shift+X shadows `copy_mode`. Copy mode is the terminal's
///   keyboard-selection mode; visual select mode is the browser's.
///   Same chord, same concept, whichever face is showing.
fn shadowedAction(cmd: commands.Command) ?input.Action {
    return switch (cmd) {
        .invert_selection => .copy_screen,
        .visual_select => .copy_mode,
        else => null,
    };
}

/// Return whether the browser's bubble handler must see this chord before global bindings.
pub fn hasBubbleChord(keyval: c_uint, state: c.GdkModifierType) bool {
    const lower = c.gdk_keyval_to_lower(keyval);
    const mods = state & input.SIGNIFICANT_MODS;
    if (commands.forKey(lower, mods) != null) return true;
    for (browser_chords) |chord| {
        if (chord.run != null and chord.keyval == lower and chord.mods == mods) return true;
    }
    return false;
}

/// Return whether this key must reach browser type-ahead before global bindings.
pub fn isTypeaheadKey(keyval: c_uint, state: c.GdkModifierType) bool {
    const mods = state & input.SIGNIFICANT_MODS;
    return (mods == 0 or mods == c.GDK_SHIFT_MASK) and printableKey(c.gdk_keyval_to_unicode(keyval));
}

/// Type-ahead's raw material: any printable codepoint, encoded UTF-8
/// into the prefix so it is byte-comparable to a file name.
///
/// It was printable ASCII only, which did not merely make `ü` unusable
/// as a first letter -- mid-word the key was dropped WITHOUT resetting
/// the prefix or its idle stamp, so typing "B", "ü", "c" left "Bc" and
/// jumped to a wrong, plausible-looking row. Control characters and
/// the deletes stay out; space is handled by the caller, since it
/// starts nothing but continues a live prefix.
fn printableKey(uni: u32) bool {
    if (uni < 0x21) return false;
    if (uni == 0x7f) return false;
    return uni <= 0x10ffff and !(uni >= 0xd800 and uni <= 0xdfff);
}

fn chordTransfers(self: *BrowserView) bool {
    @import("jobpanel.zig").togglePopover(self);
    return true;
}

fn chordTypeaheadBackspace(self: *BrowserView) bool {
    return self.typeaheadBackspace();
}

fn chordTypeaheadReset(self: *BrowserView) bool {
    if (self.currentTab()) |tab| if (@import("diskusage.zig").leave(tab)) return true;
    if (!self.typeaheadLive()) return false;
    self.typeaheadReset();
    return true;
}

/// Capture- and bubble-phase entry point for Space. A stale type-ahead
/// prefix must not suppress preview forever after its timeout elapsed.
pub fn quickLookKey(self: *BrowserView) bool {
    if (self.typeaheadLive()) {
        // Mid-word the space belongs to the prefix -- and it must be
        // CONSUMED either way. Returning false handed it to
        // GtkColumnView, whose plain-Space binding selects the focused
        // row ALONE, so a ten-row selection vanished the moment the
        // user started typing a name with a space in it.
        _ = self.typeahead(c.GDK_KEY_space);
        return true;
    }
    return self.quickLookToggle();
}

pub fn onBrowserKey(
    _: *c.GtkEventControllerKey,
    keyval: c_uint,
    _: c_uint,
    state: c.GdkModifierType,
    user: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *BrowserView = @ptrCast(@alignCast(user.?));
    const lower_pre: c_uint = c.gdk_keyval_to_lower(keyval);
    const mods = state & input.SIGNIFICANT_MODS;
    if (commands.forKey(lower_pre, mods)) |cmd| {
        if (commands.key(self, cmd)) return 1;
    }
    for (browser_chords) |chord| {
        if (chord.keyval != lower_pre or chord.mods != mods) continue;
        const run = chord.run orelse continue;
        if (run(self)) return 1;
    }
    // Type-ahead: plain printable keys jump to the first matching
    // name. Runs BEFORE the binding table only for keys no binding
    // claims, since this handler is bubble-phase and a focused
    // entry has already consumed its own input.
    if (isTypeaheadKey(keyval, state) and self.typeahead(keyval)) return 1;
    const pane = self.pane orelse return 0;
    const ictx = pane.input_ctx orelse return 0;
    if (input.fallbackToPaneBindings(ictx, keyval, state)) |handled| return handled;
    return 0;
}

/// The tab action a browser-root CAPTURE controller runs for this key,
/// ahead of the inner widgets whose own bindings would claim it (the
/// folder tabs' GtkNotebook has Ctrl+Tab move the focus out of itself, and
/// a file with the keyboard takes Ctrl+Shift+Left and Right for its own row).
/// @return null for every other key, and for one the browser's own
/// chords or type-ahead own.
pub fn treeChordAction(bindings: []const input.Binding, keyval: c_uint, state: c.GdkModifierType) ?input.Action {
    if (hasBubbleChord(keyval, state) or isTypeaheadKey(keyval, state)) return null;
    const a = input.matchWithDefaults(bindings, keyval, state) orelse return null;
    return switch (a) {
        .toggle_tab_sidebar, .tab_collapse, .tab_expand, .tab_tree_next, .tab_tree_prev => a,
        .next_tab, .prev_tab, .pane_next, .pane_prev => a,
        else => null,
    };
}

pub fn onBrowserTreeKey(
    _: *c.GtkEventControllerKey,
    keyval: c_uint,
    _: c_uint,
    state: c.GdkModifierType,
    user: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *BrowserView = @ptrCast(@alignCast(user.?));
    // An inline-rename editor owns every key while it is up.
    if (self.inline_rename != null) return 0;
    const pane = self.pane orelse return 0;
    const ictx = pane.input_ctx orelse return 0;
    const a = treeChordAction(ictx.bindings, keyval, state) orelse return 0;
    // In the address or a search they select by the word.
    if (a == .pane_next or a == .pane_prev) if (c.gtk_root_get_focus(c.gtk_widget_get_root(self.root_box))) |focus| {
        if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(focus)), c.gtk_editable_get_type()) != 0) return 0;
    };
    return input.runAction(ictx, a);
}

pub fn onBackClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    if (self.currentTab()) |t| self.goBack(t);
}

pub fn onFwdClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    if (self.currentTab()) |t| self.goForward(t);
}

pub fn onUpClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    if (self.currentTab()) |t| self.goUp(t);
}

/// Another tab on the folder the current one shows, with the keyboard
/// in it: the "+" button that asked for it keeps the focus otherwise.
pub fn newTabHere(self: *BrowserView) void {
    defer self.focusListing();
    const tab = self.currentTab() orelse {
        _ = self.newTab(null, "/");
        return;
    };
    var buf: [4096]u8 = undefined;
    const path = tab.root.path;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    _ = self.newTab(tab.hc.host, buf[0..path.len]);
}

pub fn onTerminalClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    commands.run(self, .show_shell);
}

pub fn onHiddenToggled(btn: *c.GtkToggleButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    if (self.currentTab()) |tab| tab.show_hidden = c.gtk_toggle_button_get_active(btn) != 0;
    self.renderCurrent();
}

pub const CompletionCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    text: []u8,
    fn free(user: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(CompletionCtx, user);
        ctx.allocator.free(ctx.text);
        ctx.allocator.destroy(ctx);
    }
};

/// Close the popup AND drop the debounce timer: a timer left armed
/// re-opens the list right after the user has already navigated,
/// leaving a popover nothing dismisses (it is autohide-free).
pub fn cancelPathCompletion(self: *BrowserView) void {
    if (self.completion_source != 0) {
        _ = c.g_source_remove(self.completion_source);
        self.completion_source = 0;
    }
    if (self.completion_request) |request| {
        request.destroy(self.allocator);
        self.completion_request = null;
    }
    self.closePathCompletion();
}

const COMPLETION_OWNER = "sketerm-completion-owner";

/// The completion popover OWNS the pointer the view holds to it
/// (CLAUDE.md mechanism 1): the qdata notify below runs at the
/// popover's finalize -- including the finalize GTK performs when the
/// path entry it is parented to is destroyed -- and nulls
/// `completion_popover` there. Without it, `closePathCompletion` from
/// `BrowserView.deinit` (which runs AFTER `widgets_dead`) read a
/// finalized widget and called `gtk_widget_get_parent` on it.
const CompletionOwner = struct {
    allocator: std.mem.Allocator,
    /// Null once `closePathCompletion` took the popover back.
    view: ?*BrowserView,
    /// The popover this notify speaks for; a newer one must survive an
    /// older one's finalize.
    pop: *c.GtkWidget,

    fn free(user: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(CompletionOwner, user);
        if (ctx.view) |view| if (view.completion_popover == ctx.pop) {
            view.completion_popover = null;
        };
        ctx.allocator.destroy(ctx);
    }
};

pub fn closePathCompletion(self: *BrowserView) void {
    const pop = self.completion_popover orelse return;
    // Something else can still hold a reference, and then the notify above
    // runs when this view may be gone.
    self.completion_popover = null;
    if (c.g_object_get_data(@ptrCast(pop), COMPLETION_OWNER)) |data| cast.userData(CompletionOwner, data).view = null;
    if (c.gtk_widget_get_parent(pop) != null) c.gtk_widget_unparent(pop);
}

pub fn onPathChanged(_: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    if (self.syncing_path_entry) return;
    if (self.completion_source != 0) _ = c.g_source_remove(self.completion_source);
    self.completion_source = c.g_timeout_add(150, @ptrCast(&onCompletionTimeout), @ptrCast(self));
}

pub fn onCompletionTimeout(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    self.completion_source = 0;
    self.renderPathCompletion();
    return 0;
}

pub fn renderPathCompletion(self: *BrowserView) void {
    self.closePathCompletion();
    if (self.completion_request) |request| {
        request.destroy(self.allocator);
        self.completion_request = null;
    }
    const tab = self.currentTab() orelse return;
    const raw = std.mem.span(@as([*:0]const u8, @ptrCast(c.gtk_editable_get_text(@ptrCast(self.path_entry)))));
    const slash = std.mem.lastIndexOfScalar(u8, raw, '/') orelse return;
    const loc = parseSpec(raw);
    if (loc.path.len == 0 or loc.path[0] != '/') return;
    const path_slash = std.mem.lastIndexOfScalar(u8, loc.path, '/') orelse return;
    const candidate_host: ?[]const u8 = if (loc.current_host) tab.hc.host else loc.host;
    // Split at the last slash rather than using dirname: for the
    // trailing-slash case ("/a/b/") dirname answers "/a", so the
    // popup would list the grandparent of what was typed.
    const parent = if (path_slash == 0) "/" else loc.path[0..path_slash];
    const prefix = loc.path[path_slash + 1 ..];
    if (hostEq(candidate_host, tab.hc.host) and std.mem.eql(u8, parent, tab.root.path)) {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        for (tab.root.entries.items) |entry| {
            if (entry.tdir) names.append(self.allocator, entry.name) catch {};
        }
        self.showCompletionNames(raw[0 .. slash + 1], prefix, names.items);
        return;
    }
    // For every letter typed: not where the last dial just failed.
    const hc = @import("conn.zig").hostConnBy(self, candidate_host, .aside) orelse return;
    if (hc.state != .ready) return;
    const request = self.allocator.create(PathCompletion) catch return;
    const display_owned = self.allocator.dupe(u8, raw[0 .. slash + 1]) catch {
        self.allocator.destroy(request);
        return;
    };
    const prefix_owned = self.allocator.dupe(u8, prefix) catch {
        self.allocator.free(display_owned);
        self.allocator.destroy(request);
        return;
    };
    request.* = .{
        .req = self.nextReq(),
        .hc = hc,
        .display_prefix = display_owned,
        .typed_prefix = prefix_owned,
    };
    self.completion_request = request;
    self.sendOp(hc, .{ .req = request.req, .op = "list", .path = parent });
}

/// Dispose a widget that was created but never parented. Its initial
/// reference is still FLOATING, and g_object_unref on a floating
/// object warns and leaks -- it has to be sunk first.
fn unrefFloating(widget: ?*c.GtkWidget) void {
    c.g_object_unref(c.g_object_ref_sink(@ptrCast(widget)));
}

pub fn showCompletionNames(self: *BrowserView, display_prefix: []const u8, prefix: []const u8, names: []const []const u8) void {
    self.closePathCompletion();
    // Decide BEFORE building anything: a popover that is never
    // parented still holds its floating reference, and dropping that
    // with a plain g_object_unref is the GLib warning "A floating
    // object was finalized" plus a leaked child.
    var any = false;
    for (names) |name| {
        if (completionMatches(name, prefix)) {
            any = true;
            break;
        }
    }
    if (!any) return;
    const pop = c.gtk_popover_new();
    const list = c.gtk_list_box_new();
    c.gtk_popover_set_autohide(@ptrCast(pop), 0);
    c.gtk_widget_set_can_focus(pop, 0);
    c.gtk_widget_set_can_focus(list, 0);
    c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_BROWSE);
    c.gtk_list_box_set_activate_on_single_click(@ptrCast(list), 1);
    var count: usize = 0;
    for (names) |name| {
        if (!completionMatches(name, prefix)) continue;
        var text_buf: [4600]u8 = undefined;
        const completed = std.fmt.bufPrint(&text_buf, "{s}{s}/", .{ display_prefix, name }) catch continue;
        const ctx = self.allocator.create(CompletionCtx) catch continue;
        ctx.* = .{ .allocator = self.allocator, .view = self, .text = self.allocator.dupe(u8, completed) catch {
            self.allocator.destroy(ctx);
            continue;
        } };
        const row = c.gtk_list_box_row_new();
        c.gtk_widget_set_can_focus(row, 0);
        const label = c.gtk_label_new(null);
        var name_z: [512:0]u8 = undefined;
        const n = @min(name.len, name_z.len - 1);
        @memcpy(name_z[0..n], name[0..n]);
        name_z[n] = 0;
        c.gtk_label_set_text(@ptrCast(label), &name_z);
        c.gtk_label_set_xalign(@ptrCast(label), 0);
        c.gtk_list_box_row_set_child(@ptrCast(row), label);
        c.g_object_set_data_full(@ptrCast(row), "sketerm-completion", @ptrCast(ctx), @ptrCast(&CompletionCtx.free));
        c.gtk_list_box_append(@ptrCast(list), row);
        count += 1;
        if (count >= 30) break;
    }
    if (count == 0) {
        // Only reachable when every row allocation failed. Sink the
        // floating references before dropping them.
        unrefFloating(list);
        unrefFloating(pop);
        return;
    }
    _ = c.g_signal_connect_data(list, "row-activated", @ptrCast(&onCompletionActivated), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    c.gtk_popover_set_child(@ptrCast(pop), list);
    // Hand the popover ownership of the view's pointer to it BEFORE
    // parenting: from here on, whatever destroys it also clears the
    // field.
    const owner = self.allocator.create(CompletionOwner) catch {
        // No owner, no popover: an unowned one would leave a raw
        // pointer nothing nulls, which is the bug this replaced.
        unrefFloating(pop);
        return;
    };
    owner.* = .{ .allocator = self.allocator, .view = self, .pop = pop };
    c.g_object_set_data_full(
        @ptrCast(pop),
        COMPLETION_OWNER,
        @ptrCast(owner),
        @ptrCast(&CompletionOwner.free),
    );
    c.gtk_widget_set_parent(pop, @ptrCast(@alignCast(self.path_entry)));
    self.completion_popover = pop;
    c.gtk_popover_popup(@ptrCast(pop));
}

pub fn onCompletionActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    const data = c.g_object_get_data(@ptrCast(row), "sketerm-completion") orelse return;
    const ctx: *CompletionCtx = @ptrCast(@alignCast(data));
    self.syncing_path_entry = true;
    var z: [4600:0]u8 = undefined;
    const n = @min(ctx.text.len, z.len - 1);
    @memcpy(z[0..n], ctx.text[0..n]);
    z[n] = 0;
    c.gtk_editable_set_text(@ptrCast(self.path_entry), &z);
    c.gtk_editable_set_position(@ptrCast(self.path_entry), -1);
    self.syncing_path_entry = false;
    self.closePathCompletion();
    if (self.completion_source != 0) _ = c.g_source_remove(self.completion_source);
    self.completion_source = c.g_timeout_add(150, @ptrCast(&onCompletionTimeout), @ptrCast(self));
}

pub fn onPathKey(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, _: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    if (keyval == c.GDK_KEY_Escape) {
        // First Escape dismisses the completion list, the next one
        // abandons the entry face for the breadcrumb.
        if (self.completion_popover != null) {
            self.closePathCompletion();
            return 1;
        }
        if (self.showCrumbFace()) {
            if (self.currentTab()) |tab| self.syncPathEntry(tab);
            return 1;
        }
    }
    if (keyval == c.GDK_KEY_Tab) {
        const pop = self.completion_popover orelse return 0;
        const child = c.gtk_popover_get_child(@ptrCast(pop)) orelse return 0;
        const row = c.gtk_list_box_get_row_at_index(@ptrCast(@alignCast(child)), 0) orelse return 0;
        onCompletionActivated(@ptrCast(@alignCast(child)), row, self);
        return 1;
    }
    return 0;
}

pub const JumpCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    popover: *c.GtkWidget,
    entry: *c.GtkWidget,
    list: *c.GtkWidget,
    fn free(user: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(JumpCtx, user);
        ctx.allocator.destroy(ctx);
    }
};

/// Frecency jump (Ctrl+J): type a substring, land in the directory
/// you visit most, weighted by recency (zoxide model).
pub fn showFrecencyJump(self: *BrowserView) void {
    if (self.frecency.items.len == 0) {
        self.setStatus("no visited folders recorded yet");
        return;
    }
    const pop = c.gtk_popover_new();
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(entry), "Jump to folder (frecency)");
    const list = c.gtk_list_box_new();
    c.gtk_list_box_set_selection_mode(@ptrCast(@alignCast(list)), c.GTK_SELECTION_NONE);
    c.gtk_widget_set_size_request(list, 380, -1);
    c.gtk_box_append(@ptrCast(box), entry);
    c.gtk_box_append(@ptrCast(box), list);
    const ctx = self.allocator.create(JumpCtx) catch {
        unrefFloating(pop);
        unrefFloating(box);
        return;
    };
    ctx.* = .{ .allocator = self.allocator, .view = self, .popover = pop, .entry = entry, .list = list };
    _ = c.g_signal_connect_data(entry, "changed", @ptrCast(&onJumpChanged), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(entry, "activate", @ptrCast(&onJumpActivate), @ptrCast(ctx), @ptrCast(&JumpCtx.free), c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(list, "row-activated", @ptrCast(&onJumpRow), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
    c.gtk_popover_set_child(@ptrCast(pop), box);
    c.gtk_widget_set_parent(pop, @ptrCast(@alignCast(self.path_entry)));
    // Cancellation (Escape/outside click) must release the native popup
    // too; submission alone used to unparent it and abandoned GPU fds.
    connectPopoverAutoUnparent(pop);
    fillJumpList(ctx, "");
    c.gtk_popover_popup(@ptrCast(pop));
    _ = c.gtk_widget_grab_focus(entry);
}

const JUMP_ROWS = 10;

fn fillJumpList(ctx: *JumpCtx, filter: []const u8) void {
    const lb: *c.GtkListBox = @ptrCast(@alignCast(ctx.list));
    while (c.gtk_list_box_get_row_at_index(lb, 0)) |row|
        c.gtk_list_box_remove(lb, @ptrCast(@alignCast(row)));
    var idx: [JUMP_ROWS]usize = undefined;
    const ranked = places_mod.frecencyRank(ctx.view.frecency.items, filter, wallMs(), &idx);
    for (ranked) |i| {
        const spec = ctx.view.frecency.items[i].spec;
        var z: [4300:0]u8 = undefined;
        const n = @min(spec.len, z.len - 1);
        @memcpy(z[0..n], spec[0..n]);
        z[n] = 0;
        const label = c.gtk_label_new(&z);
        c.gtk_label_set_xalign(@ptrCast(label), 0);
        c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_START);
        c.gtk_list_box_append(lb, label);
    }
}

const wallMs = @import("../../util/clock.zig").wallMs;

fn onJumpChanged(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(JumpCtx, user);
    const text = std.mem.span(@as([*:0]const u8, @ptrCast(c.gtk_editable_get_text(@ptrCast(entry)))));
    fillJumpList(ctx, text);
}

fn jumpTo(ctx: *JumpCtx, row_index: c_int) void {
    const lb: *c.GtkListBox = @ptrCast(@alignCast(ctx.list));
    const row = c.gtk_list_box_get_row_at_index(lb, row_index) orelse return;
    const label = c.gtk_list_box_row_get_child(@ptrCast(@alignCast(row))) orelse return;
    const text = c.gtk_label_get_text(@ptrCast(@alignCast(label))) orelse return;
    var spec_buf: [4300]u8 = undefined;
    const spec = std.mem.span(@as([*:0]const u8, @ptrCast(text)));
    const n = @min(spec.len, spec_buf.len);
    @memcpy(spec_buf[0..n], spec[0..n]);
    const self = ctx.view;
    if (c.gtk_widget_get_parent(ctx.popover) != null) c.gtk_widget_unparent(ctx.popover);
    const tab = self.currentTab() orelse return;
    self.navigateSpec(tab, spec_buf[0..n]);
}

fn onJumpActivate(_: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    jumpTo(@ptrCast(@alignCast(user.?)), 0);
}

fn onJumpRow(_: *c.GtkListBox, row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    jumpTo(@ptrCast(@alignCast(user.?)), c.gtk_list_box_row_get_index(row));
}

pub const PatternCtx = struct {
    allocator: std.mem.Allocator,
    view: *BrowserView,
    popover: *c.GtkWidget,
    fn free(user: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(PatternCtx, user);
        ctx.allocator.destroy(ctx);
    }
};

pub fn showSelectPattern(self: *BrowserView) void {
    const pop = c.gtk_popover_new();
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(entry), "Select name/glob (* and ?)");
    const ctx = self.allocator.create(PatternCtx) catch {
        // pop is still floating here (set_parent happens below).
        unrefFloating(pop);
        unrefFloating(entry);
        return;
    };
    ctx.* = .{ .allocator = self.allocator, .view = self, .popover = pop };
    _ = c.g_signal_connect_data(entry, "activate", @ptrCast(&onPatternActivate), @ptrCast(ctx), @ptrCast(&PatternCtx.free), c.G_CONNECT_DEFAULT);
    c.gtk_popover_set_child(@ptrCast(pop), entry);
    c.gtk_widget_set_parent(pop, @ptrCast(@alignCast(self.path_entry)));
    connectPopoverAutoUnparent(pop);
    c.gtk_popover_popup(@ptrCast(pop));
    _ = c.gtk_widget_grab_focus(entry);
}

pub fn onPatternActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(PatternCtx, user);
    const pattern = std.mem.span(@as([*:0]const u8, @ptrCast(c.gtk_editable_get_text(@ptrCast(entry)))));
    if (pattern.len > 0) ctx.view.selectPattern(pattern, false);
    if (c.gtk_widget_get_parent(ctx.popover) != null) c.gtk_widget_unparent(ctx.popover);
}

pub fn selectPattern(self: *BrowserView, pattern: []const u8, invert: bool) void {
    const tab = self.currentTab() orelse return;
    self.selectPatternDirs(tab, pattern, invert);
    self.renderTab(tab);
    self.updatePreview();
    self.setStatusFmt("selected {d} item(s)", .{tab.selected.items.len});
}

pub fn selectPatternDirs(self: *BrowserView, tab: *BTab, pattern: []const u8, invert: bool) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    // Several content hits can name one file. Match any visible hit,
    // then select or invert that file once, using its real identity.
    var matches: std.array_hash_map.String(bool) = .{};
    const subdirs = if (tab.view_mode == .icons) 0 else tab.subdirs.items.len;
    var i: usize = 0;
    while (i <= subdirs) : (i += 1) {
        const dir = if (i == 0) tab.root else tab.subdirs.items[i - 1];
        for (dir.entries.items) |entry| {
            if (!@import("views.zig").entryVisible(tab, entry)) continue;
            var path_buf: [4200]u8 = undefined;
            const path = dir.fullPath(entry, &path_buf) orelse continue;
            const owned = arena.allocator().dupe(u8, path) catch continue;
            const match = matches.getOrPut(arena.allocator(), owned) catch continue;
            if (!match.found_existing) match.value_ptr.* = false;
            match.value_ptr.* = match.value_ptr.* or search_job.nameMatches(pattern, entry.name);
        }
    }
    // The new selection is decided against the OLD one, so it is
    // built aside and swapped in.
    var next: SelectionSet = .empty;
    for (matches.keys(), matches.values()) |path, matched| {
        const selected = if (invert) (tab.selected.contains(path) != matched) else matched;
        if (selected) _ = next.add(self.allocator, path);
    }
    tab.selected.deinit(self.allocator);
    tab.selected = next;
    tab.selected.generation +%= 1;
}

/// Idle gap after which the next keystroke starts a fresh prefix.
pub const TYPEAHEAD_RESET_US: i64 = 1_200_000;

pub fn typeaheadReset(self: *BrowserView) void {
    self.ta_len = 0;
    self.setStatus("");
}

/// Is there a prefix the user is still typing?
///
/// The one answer everything consults, because a prefix past its idle
/// gap is logically GONE: it must not swallow Escape (which then never
/// reaches the search row or the pane), and Backspace must not edit
/// and re-jump a word finished seconds ago. Expiring here is silent --
/// blanking the status would erase the count line nobody asked about.
pub fn typeaheadLive(self: *BrowserView) bool {
    if (self.ta_len == 0) return false;
    if (c.g_get_monotonic_time() - self.ta_last_us <= TYPEAHEAD_RESET_US) return true;
    self.ta_len = 0;
    return false;
}

pub fn typeaheadBackspace(self: *BrowserView) bool {
    if (!self.typeaheadLive()) return false;
    // A whole codepoint, not a byte: the prefix is UTF-8.
    self.ta_len -= 1;
    while (self.ta_len > 0 and self.ta_buf[self.ta_len] & 0xc0 == 0x80) self.ta_len -= 1;
    if (self.ta_len == 0) {
        self.typeaheadReset();
        return true;
    }
    _ = self.typeaheadJump();
    return true;
}

/// Consume a printable key as a jump-to-name prefix. Returns false
/// for keys that are not type-ahead material so the caller can
/// keep dispatching them.
pub fn typeahead(self: *BrowserView, keyval: c_uint) bool {
    const uni = c.gdk_keyval_to_unicode(keyval);
    // Space starts nothing (it is the selection/preview key) but
    // CONTINUES a live prefix, so "my f" reaches "my file.txt".
    const is_space = uni == ' ';
    if (!printableKey(uni) and !is_space) return false;
    _ = self.currentTab() orelse return false;
    const now = c.g_get_monotonic_time();
    if (now - self.ta_last_us > TYPEAHEAD_RESET_US) self.ta_len = 0;
    if (is_space and self.ta_len == 0) return false;
    self.ta_last_us = now;
    var enc: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(uni), &enc) catch return false;
    if (self.ta_len + n > self.ta_buf.len) return true;
    @memcpy(self.ta_buf[self.ta_len..][0..n], enc[0..n]);
    self.ta_len += n;
    if (!self.typeaheadJump()) {
        // Keep the prefix: the user is mid-word and the next
        // keystroke may still match once the listing settles.
        self.setStatusFmt("no match: {s}", .{self.ta_buf[0..self.ta_len]});
    }
    return true;
}

pub fn typeaheadJump(self: *BrowserView) bool {
    const tab = self.currentTab() orelse return false;
    const prefix = self.ta_buf[0..self.ta_len];
    if (tab.view_mode == .icons) {
        const fb = tab.flowbox orelse return false;
        var index: c_int = 0;
        while (c.gtk_flow_box_get_child_at_index(fb, index)) |child| : (index += 1) {
            const data = c.g_object_get_data(@ptrCast(child), "sketerm-row") orelse continue;
            const row: *@import("render.zig").RowCtx = @ptrCast(@alignCast(data));
            if (!typeaheadMatches(row.path, prefix)) continue;
            c.gtk_flow_box_unselect_all(fb);
            c.gtk_flow_box_select_child(fb, child);
            _ = @import("render.zig").focusTile(tab, @ptrCast(@alignCast(child)));
            self.setStatusFmt("jump: {s}", .{prefix});
            return true;
        }
        return false;
    }
    const n = colview.itemCount(tab);
    var idx: c.guint = 0;
    while (idx < n) : (idx += 1) {
        const d = colview.itemDataAt(tab, idx) orelse continue;
        if (d.kind != .entry) continue;
        if (!typeaheadMatches(d.path, prefix)) continue;
        colview.focusRow(tab, idx, true);
        self.setStatusFmt("jump: {s}", .{prefix});
        return true;
    }
    return false;
}

fn typeaheadMatches(path: []const u8, prefix: []const u8) bool {
    const name = std.fs.path.basename(path);
    return name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix);
}

pub fn onPathActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    const tab = self.currentTab() orelse return;
    const txt = c.gtk_editable_get_text(@ptrCast(entry));
    const spec = std.mem.span(@as([*:0]const u8, @ptrCast(txt)));
    if (spec.len == 0) return;
    self.cancelPathCompletion();
    const loc = parseSpec(spec);
    if (loc.path.len == 0 or loc.path[0] != '/') {
        self.setStatus("path must be absolute (host:/path for remote)");
        return;
    }
    self.navigateSpec(tab, spec);
    // The typed location is committed: hand the toolbar back to the
    // breadcrumb face. The navigation's own refocus ran while this
    // entry was still visible and focused, so it left the focus here;
    // folding the face would then park it on a hidden widget, where
    // End, type-ahead and every listing chord go nowhere until a click.
    _ = self.showCrumbFace();
    self.focusListing();
}

pub fn onSwitchPage(_: *c.GtkNotebook, _: *c.GtkWidget, _: c.guint, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(BrowserView, user);
    // Quick Look's batch was built from the old tab's listing. Close it
    // rather than leaving a viewer aimed at another tab's host.
    if (self.preview_state.quick_look != null) self.quickLookClose();
    // currentTab still reports the OLD page during switch-page;
    // defer to idle so path entry + render see the new one.
    if (self.switch_idle == 0)
        self.switch_idle = c.g_idle_add(@ptrCast(&idleAfterSwitch), @ptrCast(self));
}

pub fn idleAfterSwitch(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(BrowserView, user);
    self.switch_idle = 0;
    if (self.currentTab()) |t| {
        c.gtk_toggle_button_set_active(self.hidden_toggle, @intFromBool(t.show_hidden));
        self.syncPathEntry(t);
        // The overlay is per VIEW, not per tab: the newly selected tab
        // shows another root, so its own status has to be asked for
        // (the recency cache makes a flip back to a just-left tab free).
        self.refreshGitOverlay(t);
        self.renderTab(t);
    }
    self.updatePreview();
    // The sidebar's per-host section follows the CURRENT tab's host.
    if (self.places_on) self.renderPlaces();
    return 0;
}

test "entryForPath resolves flat rows, expanded subdirs and miller ancestors" {
    const t = std.testing;
    const a = t.allocator;
    const types = @import("types.zig");

    var root = Dir{ .allocator = a, .path = @constCast("/data"), .view_id = 1 };
    var sub = Dir{ .allocator = a, .path = @constCast("/data/sub"), .view_id = 2 };
    var anc = Dir{ .allocator = a, .path = @constCast("/"), .view_id = 3 };
    defer {
        for ([_]*Dir{ &root, &sub, &anc }) |d| {
            for (d.entries.items) |*e| e.deinit(a);
            d.entries.deinit(a);
        }
    }
    try root.entries.append(a, try types.testEntry(a, "top.txt", null));
    try sub.entries.append(a, try types.testEntry(a, "deep.txt", null));
    try anc.entries.append(a, try types.testEntry(a, "data", null));

    // Only the fields entryForPath reads are set; the rest is widget
    // state it never touches.
    var tab = BTab{
        .view = undefined,
        .hc = undefined,
        .root = &root,
        .page = undefined,
        .listing_box = undefined,
        .colview = undefined,
        .tab_label = undefined,
    };
    defer {
        tab.subdirs.deinit(a);
        tab.ancestors.deinit(a);
    }
    try tab.subdirs.append(a, &sub);
    try tab.ancestors.append(a, &anc);

    try t.expectEqualStrings("top.txt", (entryForPath(&tab, "/data/top.txt") orelse return error.NotFound).name);
    try t.expectEqualStrings("deep.txt", (entryForPath(&tab, "/data/sub/deep.txt") orelse return error.NotFound).name);
    try t.expectEqualStrings("data", (entryForPath(&tab, "/data") orelse return error.NotFound).name);
    try t.expect(entryForPath(&tab, "/data/nope.txt") == null);

    // A FLAT root (search results, panelize output, registers) keeps
    // each row's real location in `target`. Deriving the parent from
    // the path finds nothing there, which is what silently cost these
    // rows their preview metadata, Properties and dir/file verdict.
    var flat = Dir{ .allocator = a, .path = @constCast("/data"), .view_id = 4 };
    flat.flat = true;
    defer {
        for (flat.entries.items) |*e| e.deinit(a);
        flat.entries.deinit(a);
    }
    try flat.entries.append(a, try types.testEntry(a, "hit.txt", "/elsewhere/hit.txt"));
    tab.root = &flat;
    const hit = entryForPath(&tab, "/elsewhere/hit.txt") orelse return error.NotFound;
    try t.expectEqualStrings("hit.txt", hit.name);
}

test "pattern selection uses real paths and inverts duplicate content hits once" {
    const t = std.testing;
    const a = t.allocator;
    const types = @import("types.zig");
    var view = BrowserView{ .allocator = a, .pane = undefined };
    var root = Dir{ .allocator = a, .path = @constCast("/data"), .view_id = 1, .flat = true };
    defer {
        for (root.entries.items) |*e| e.deinit(a);
        root.entries.deinit(a);
    }
    try root.entries.append(a, try types.testEntry(a, "hit.txt:2: first", "/data/hit.txt"));
    try root.entries.append(a, try types.testEntry(a, "hit.txt:7: second", "/data/hit.txt"));
    try root.entries.append(a, try types.testEntry(a, "elsewhere.txt:3: first", "/elsewhere/other.txt"));
    var tab = BTab{
        .view = &view,
        .hc = undefined,
        .root = &root,
        .page = undefined,
        .listing_box = undefined,
        .colview = undefined,
        .tab_label = undefined,
    };
    defer tab.selected.deinit(a);

    selectPatternDirs(&view, &tab, "*", false);
    try t.expectEqual(@as(usize, 2), tab.selected.items.len);
    try t.expectEqualStrings("/data/hit.txt", tab.selected.items[0]);
    try t.expectEqualStrings("/elsewhere/other.txt", tab.selected.items[1]);

    // Only one of the duplicate rows matches, but inversion is per file.
    selectPatternDirs(&view, &tab, "*second*", true);
    try t.expectEqual(@as(usize, 1), tab.selected.items.len);
    try t.expectEqualStrings("/elsewhere/other.txt", tab.selected.items[0]);
    selectPatternDirs(&view, &tab, "*", true);
    try t.expectEqual(@as(usize, 1), tab.selected.items.len);
    try t.expectEqualStrings("/data/hit.txt", tab.selected.items[0]);

    // A hidden hit must neither select nor invert its file.
    tab.filter = @constCast("first");
    selectPatternDirs(&view, &tab, "*second*", true);
    try t.expectEqual(@as(usize, 1), tab.selected.items.len);
    try t.expectEqualStrings("/data/hit.txt", tab.selected.items[0]);

    // Ordinary directory entries retain their own path, not a symlink target.
    tab.filter = &.{};
    root.flat = false;
    try root.entries.append(a, try types.testEntry(a, "link.txt", "/elsewhere/target.txt"));
    selectPatternDirs(&view, &tab, "link.txt", false);
    try t.expectEqual(@as(usize, 1), tab.selected.items.len);
    try t.expectEqualStrings("/data/link.txt", tab.selected.items[0]);
}

test "navigation preserves a live statfs request for one late refresh" {
    const t = std.testing;
    try t.expectEqual(FreeNavigationState{ .req = 41, .dirty = true }, freeNavigationState(41, true));
    try t.expectEqual(FreeNavigationState{ .req = 0, .dirty = false }, freeNavigationState(41, false));
    try t.expectEqual(FreeNavigationState{ .req = 0, .dirty = false }, freeNavigationState(0, true));
}

/// One key the browser takes, against one platform's global table.
/// `declared` is the action it may hide (`shadowedAction`).
fn auditKey(bindings: []const input.Binding, other: []const input.Binding, keyval: c_uint, mods: c_uint, what: []const u8, declared: ?input.Action) !void {
    if (input.matchBinding(bindings, keyval, mods)) |action| {
        const allowed = declared orelse {
            std.debug.print("browser key ({s}) silently shadows the global action {s}\n", .{ what, input.actionName(action) });
            return error.UndeclaredBrowserChordShadow;
        };
        if (allowed != action) {
            std.debug.print("browser key ({s}) declares a shadow of {s} but now shadows {s}\n", .{
                what, input.actionName(allowed), input.actionName(action),
            });
            return error.BrowserChordShadowDrifted;
        }
    } else if (declared) |stale| {
        // The platform tables diverge (macOS globals live on
        // Command), so a key may shadow on one platform only —
        // copy_screen sits on Ctrl+Shift+A on Linux and Cmd+Shift+A on
        // macOS. A declaration is stale only when NEITHER table binds
        // the key.
        if (input.matchBinding(other, keyval, mods) == null) {
            std.debug.print("browser key ({s}) still declares a shadow of {s}, which no longer binds it on any platform\n", .{
                what, input.actionName(stale),
            });
            return error.StaleBrowserChordShadow;
        }
    }
}

fn expectBrowserChordShadowsDeclared(bindings: []const input.Binding, other: []const input.Binding) !void {
    // onBrowserKey runs in the bubble phase and returns 1 for every
    // key it claims, so anything in the two tables is INVISIBLE to the
    // global binding table while a browser face has focus. A shadow is
    // therefore only allowed when it is declared.
    for (browser_chords) |chord| try auditKey(bindings, other, chord.keyval, chord.mods, chord.what, null);
    for (commands.keys()) |k| try auditKey(bindings, other, k.keyval, k.mods, @tagName(k.cmd), shadowedAction(k.cmd));
}

test "no listing chord takes a key a command already has" {
    // The command keys are asked first, so the chord would be dead.
    // Visual mode's Return and the marking keys are capture phase and
    // free here; Space is a command that yields to type-ahead itself.
    for (browser_chords) |chord| {
        if (commands.forKey(chord.keyval, chord.mods)) |cmd| {
            std.debug.print("{s} is the key of {s} too\n", .{ chord.what, @tagName(cmd) });
            return error.DeadBrowserChord;
        }
    }
}

test "no browser-face chord shadows a platform global binding undeclared" {
    try expectBrowserChordShadowsDeclared(&input.linux_default_bindings, &input.macos_default_bindings);
    try expectBrowserChordShadowsDeclared(&input.macos_default_bindings, &input.linux_default_bindings);
}

fn expectTypeaheadDoesNotShadow(bindings: []const input.Binding) !void {
    // Type-ahead claims every printable key with no modifier (or
    // Shift), which would shadow any global bound the same way.
    for (bindings) |b| {
        const mods = b.mods & input.SIGNIFICANT_MODS;
        if (mods != 0 and mods != c.GDK_SHIFT_MASK) continue;
        if (printableKey(c.gdk_keyval_to_unicode(b.keyval))) {
            std.debug.print("global binding {s} uses a bare printable key type-ahead eats first\n", .{
                input.actionName(b.action),
            });
            return error.TypeaheadShadowsGlobalBinding;
        }
    }
}

test "type-ahead cannot swallow an unmodified platform global binding" {
    try expectTypeaheadDoesNotShadow(&input.linux_default_bindings);
    try expectTypeaheadDoesNotShadow(&input.macos_default_bindings);
}

test "type-ahead takes any printable codepoint, not just ASCII" {
    const t = std.testing;
    try t.expect(printableKey('a'));
    try t.expect(printableKey('~'));
    // The reason this matters: a non-ASCII key used to be dropped
    // mid-word WITHOUT resetting the prefix, so "B", "u-umlaut", "c"
    // jumped to whatever "Bc" matched.
    try t.expect(printableKey(0xfc)); // u with diaeresis
    try t.expect(printableKey(0x4e2d)); // a CJK ideograph
    try t.expect(printableKey(0x1f600)); // outside the BMP
    // Space is the caller's business (it continues a prefix, never
    // starts one); controls, DEL and lone surrogates are nobody's.
    try t.expect(!printableKey(' '));
    try t.expect(!printableKey(0));
    try t.expect(!printableKey(0x1b));
    try t.expect(!printableKey(0x7f));
    try t.expect(!printableKey(0xd800));
    try t.expect(!printableKey(0x110000));
}

test "the root capture forwards only tab chords, never browser chords or type-ahead" {
    try std.testing.expect(hasBubbleChord(c.GDK_KEY_l, c.GDK_CONTROL_MASK));
    try std.testing.expect(!hasBubbleChord(c.GDK_KEY_Page_Up, c.GDK_CONTROL_MASK | c.GDK_ALT_MASK));
    try std.testing.expect(!hasBubbleChord(c.GDK_KEY_Up, 0));
    try std.testing.expect(isTypeaheadKey(c.GDK_KEY_a, 0));
    try std.testing.expect(isTypeaheadKey(c.GDK_KEY_A, c.GDK_SHIFT_MASK));
    try std.testing.expect(!isTypeaheadKey(c.GDK_KEY_a, c.GDK_CONTROL_MASK));
    // GtkNotebook binds these four; the capture must win them. Our macOS
    // defaults walk the tree with Command where Linux has Control.
    const tree_mods: c_uint = c.GDK_ALT_MASK | (if (@import("builtin").os.tag == .macos) c.GDK_META_MASK else c.GDK_CONTROL_MASK);
    try std.testing.expectEqual(@as(?input.Action, .tab_tree_prev), treeChordAction(&.{}, c.GDK_KEY_Page_Up, tree_mods));
    try std.testing.expectEqual(@as(?input.Action, .tab_tree_next), treeChordAction(&.{}, c.GDK_KEY_Page_Down, tree_mods));
    try std.testing.expectEqual(@as(?input.Action, .next_tab), treeChordAction(&.{}, c.GDK_KEY_Tab, c.GDK_CONTROL_MASK));
    try std.testing.expectEqual(@as(?input.Action, .prev_tab), treeChordAction(&.{}, c.GDK_KEY_ISO_Left_Tab, c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK));
    const pane_mods: c_uint = c.GDK_SHIFT_MASK | (if (@import("builtin").os.tag == .macos) c.GDK_META_MASK else c.GDK_CONTROL_MASK);
    try std.testing.expectEqual(@as(?input.Action, .pane_next), treeChordAction(&.{}, c.GDK_KEY_Right, pane_mods));
    // A pane binding that is not a tree action still bubbles.
    try std.testing.expectEqual(@as(?input.Action, null), treeChordAction(&.{}, c.GDK_KEY_Page_Up, c.GDK_CONTROL_MASK));
    // A tree action rebound onto a browser chord leaves it to the browser.
    const shadowed = [_]input.Binding{.{ .keyval = c.GDK_KEY_l, .mods = c.GDK_CONTROL_MASK, .action = .tab_tree_next }};
    try std.testing.expectEqual(@as(?input.Action, null), treeChordAction(&shadowed, c.GDK_KEY_l, c.GDK_CONTROL_MASK));
}

test "a status write after teardown never touches the finalized label" {
    // The label is destroyed with the widget tree, so the only honest
    // stand-in here is a pointer that must not be dereferenced: the
    // test reaching its end IS the assertion, and removing the guard
    // faults instead of passing. `savePlaces` reports its failures
    // through these two, and `BrowserView.deinit` flushes a pending
    // sidebar write with `widgets_dead` already set.
    var view = BrowserView{ .allocator = std.testing.allocator, .pane = undefined };
    view.status_label = @ptrFromInt(0x8);
    view.widgets_dead = true;
    view.setStatus("places changed in this session but could not be serialized");
    view.setStatusFmt("could not be saved ({s})", .{"AccessDenied"});
}

test "the completion popover owns the view's pointer to it" {
    // GTK runs `CompletionOwner.free` from the popover's finalize; this
    // calls it directly, because the decision under test is WHICH
    // pointer a finalize clears, not that GTK dispatches the notify.
    var view = BrowserView{ .allocator = std.testing.allocator, .pane = undefined };
    const first: *c.GtkWidget = @ptrFromInt(0x10);
    const second: *c.GtkWidget = @ptrFromInt(0x20);

    view.completion_popover = first;
    var owner = try std.testing.allocator.create(CompletionOwner);
    owner.* = .{ .allocator = std.testing.allocator, .view = &view, .pop = first };
    CompletionOwner.free(@ptrCast(owner));
    try std.testing.expect(view.completion_popover == null);

    // A LATER popover must survive an earlier one's finalize.
    view.completion_popover = second;
    owner = try std.testing.allocator.create(CompletionOwner);
    owner.* = .{ .allocator = std.testing.allocator, .view = &view, .pop = first };
    CompletionOwner.free(@ptrCast(owner));
    try std.testing.expect(view.completion_popover == second);
}

test "closePathCompletion after the widget tree died dereferences nothing" {
    // `BrowserView.deinit` calls this with `widgets_dead` already set,
    // so the popover may be finalized memory. As above, the pointer is
    // a stand-in that must never be dereferenced: reaching the end IS
    // the assertion, and a close that reads the field faults instead.
    var view = BrowserView{ .allocator = std.testing.allocator, .pane = undefined };
    view.completion_popover = @ptrFromInt(0x8);
    view.widgets_dead = true;

    // Destroying the entry finalizes the popover, which runs this.
    const owner = try std.testing.allocator.create(CompletionOwner);
    owner.* = .{
        .allocator = std.testing.allocator,
        .view = &view,
        .pop = view.completion_popover.?,
    };
    CompletionOwner.free(@ptrCast(owner));

    view.closePathCompletion();
    view.cancelPathCompletion();
}

test "dismissed navigation prompts release their widgets and native surfaces" {
    const opt_in = c.getenv("SKETERM_TEST_POPOVER_LIFETIME") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(opt_in), "1")) return error.SkipZigTest;
    const t = std.testing;
    try t.expect(c.gtk_init_check() != 0);
    const window = c.gtk_window_new().?;
    defer c.gtk_window_destroy(@ptrCast(window));
    const entry = c.gtk_entry_new().?;
    c.gtk_window_set_child(@ptrCast(window), entry);
    c.gtk_window_present(@ptrCast(window));

    var view = BrowserView{ .allocator = t.allocator, .pane = null };
    view.path_entry = @ptrCast(entry);
    var spec = [_]u8{'/'};
    try view.frecency.append(t.allocator, .{ .spec = &spec, .count = 1, .last_ms = wallMs() });
    defer view.frecency.deinit(t.allocator);

    // Exercise the actual constructors. Esc/outside-click dismisses via
    // popdown, unlike submission, which already unparented these prompts.
    // Keeping one test reference lets us inspect teardown without using
    // a finalized pointer; the testing allocator checks the owned ctxs.
    for (0..4) |_| {
        for ([_]*const fn (*BrowserView) void{ showSelectPattern, showFrecencyJump }) |open| {
            open(&view);
            const pop = c.gtk_widget_get_last_child(entry) orelse return error.TestUnexpectedResult;
            try t.expect(c.g_type_check_instance_is_a(@ptrCast(pop), c.gtk_popover_get_type()) != 0);
            _ = c.g_object_ref(pop);
            defer {
                if (c.gtk_widget_get_parent(pop) != null) c.gtk_widget_unparent(pop);
                c.g_object_unref(pop);
            }
            const deadline = @import("../../util/clock.zig").nowMs() + 3000;
            while (c.gtk_widget_get_mapped(pop) == 0 and @import("../../util/clock.zig").nowMs() < deadline) {
                _ = c.g_main_context_iteration(null, 0);
                _ = c.usleep(1000);
            }
            try t.expect(c.gtk_widget_get_mapped(pop) != 0);
            c.gtk_popover_popdown(@ptrCast(pop));
            try t.expect(c.gtk_widget_get_parent(pop) == null);
            try t.expect(c.gtk_widget_get_realized(pop) == 0);
        }
    }
}
