//! The halves of the editor's own window: one editor, or two side by side or one above the other, each a whole
//! `EditorView` with its own row of tabs. A document moves between them with its undo steps and unsaved text
//! (`EditorView.moveTab`), or both show it (`EditorView.showBeside`): one text, and each half its own place in it.
//!
//! A half without documents is no half: closing or moving the last one folds the window back into one. Folding
//! always keeps the first view and brings the other's tabs over, so no canvas changes its place in the window.
//! It happens in an idle, because what empties a half (a key, a click, a drop) still runs inside that half.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const Config = @import("../config.zig").Config;
const ecmd = @import("../editor/commands.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;
const editortabs = @import("editortabs.zig");

pub const Split = struct {
    allocator: std.mem.Allocator,
    cfg: *const Config,
    /// The window, for the hooks every half gets.
    host: Host,
    paned: *c.GtkWidget,
    halves: [2]*EditorView = undefined,
    n: usize = 0,
    /// The half with the keyboard, now or last.
    front: usize = 0,
    /// Share of the room to give the first half once the window has a size.
    want_share: ?f64 = null,
    /// What it has.
    last_share: f64 = 0.5,
    on_top: bool = false,
    settle_source: c_uint = 0,
    peers: ev.Peers = undefined,

    pub const Host = struct {
        ctx: *anyopaque,
        changed: *const fn (ctx: *anyopaque) void,
        scrolled: *const fn (ctx: *anyopaque) void,
        /// Another half has the keyboard, or there is one more or less.
        front: *const fn (ctx: *anyopaque) void,
    };

    /// The window's one editor. `self` stays where it is.
    pub fn init(self: *Split, allocator: std.mem.Allocator, cfg: *const Config, host: Host) !void {
        const paned = c.gtk_paned_new(c.GTK_ORIENTATION_HORIZONTAL).?;
        c.gtk_paned_set_shrink_start_child(@ptrCast(paned), 0);
        c.gtk_paned_set_shrink_end_child(@ptrCast(paned), 0);
        self.* = .{ .allocator = allocator, .cfg = cfg, .host = host, .paned = paned };
        self.peers = .{ .ctx = @ptrCast(self), .list = &peerList, .open_beside = &peerOpenBeside };
        _ = c.g_signal_connect_data(paned, "notify::max-position", @ptrCast(&onRoom), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(paned, "notify::position", @ptrCast(&onDivider), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        const first = try self.make();
        c.gtk_paned_set_start_child(@ptrCast(paned), first.root_box);
    }

    fn make(self: *Split) !*EditorView {
        const view = try EditorView.attachStandalone(self.allocator, self.cfg);
        view.changed_ctx = self.host.ctx;
        view.on_changed = self.host.changed;
        view.on_scrolled = self.host.scrolled;
        view.on_focus = &onFocus;
        view.on_half = &onHalf;
        view.peers = &self.peers;
        c.gtk_widget_set_vexpand(view.root_box, 1);
        self.halves[self.n] = view;
        self.n += 1;
        return view;
    }

    pub fn views(self: *Split) []*EditorView {
        return self.halves[0..self.n];
    }

    pub fn current(self: *Split) *EditorView {
        return self.halves[self.front];
    }

    pub fn setFront(self: *Split, half: usize) void {
        self.front = @min(half, self.n - 1);
        self.noteFront();
    }

    pub fn other(self: *Split, of: *EditorView) ?*EditorView {
        if (self.n < 2) return null;
        return if (self.halves[0] == of) self.halves[1] else self.halves[0];
    }

    // The session is written once more when the window's widgets are gone,
    // so what it asks here is remembered, not read from the divider.
    pub fn stacked(self: *const Split) bool {
        return self.on_top;
    }

    pub fn setStacked(self: *Split, on: bool) void {
        if (self.stacked() == on) return;
        const keep = self.share();
        self.on_top = on;
        c.gtk_orientable_set_orientation(@ptrCast(self.paned), if (on) c.GTK_ORIENTATION_VERTICAL else c.GTK_ORIENTATION_HORIZONTAL);
        self.setShare(keep);
    }

    fn room(self: *const Split) f64 {
        return @floatFromInt(if (self.stacked()) c.gtk_widget_get_height(self.paned) else c.gtk_widget_get_width(self.paned));
    }

    pub fn share(self: *const Split) f64 {
        return self.want_share orelse self.last_share;
    }

    fn noteShare(self: *Split) void {
        const all = self.room();
        if (all <= 1 or self.n < 2 or self.want_share != null) return;
        const first: f64 = @floatFromInt(c.gtk_paned_get_position(@ptrCast(self.paned)));
        self.last_share = std.math.clamp(first / all, 0, 1);
    }

    pub fn setShare(self: *Split, to: f64) void {
        self.want_share = std.math.clamp(to, 0.05, 0.95);
        // The next layout tells how much there is to share.
        c.gtk_widget_queue_resize(self.paned);
        self.applyShare();
    }

    fn applyShare(self: *Split) void {
        const to = self.want_share orelse return;
        if (self.n < 2 or self.room() <= 1) return;
        c.gtk_paned_set_position(@ptrCast(self.paned), @intFromFloat(@round(to * self.room())));
    }

    fn onRoom(_: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Split, user);
        self.applyShare();
        // Too small to be shared: the next layout is asked again.
        if (self.room() <= 1) return;
        self.want_share = null;
        self.noteShare();
    }

    fn onDivider(_: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Split, user);
        self.noteShare();
        self.host.scrolled(self.host.ctx);
    }

    /// Which half has the keyboard shows: the other one's row is dimmed and it has no caret.
    fn noteFront(self: *Split) void {
        for (self.views(), 0..) |v, i| {
            v.behind = i != self.front;
            c.gtk_widget_set_opacity(v.tabhost.widget(), if (v.behind) 0.6 else 1);
            v.queueRender();
        }
        self.host.front(self.host.ctx);
    }

    // ---- making and folding ------------------------------------------

    /// The other half, made when the window is whole. Empty when it is new: the caller fills it.
    pub fn ensure(self: *Split) ?*EditorView {
        self.settle();
        if (self.n == 2) return self.halves[1 - self.front];
        const made = self.make() catch return null;
        c.gtk_paned_set_end_child(@ptrCast(self.paned), made.root_box);
        self.setShare(0.5);
        self.noteFront();
        return made;
    }

    /// Two halves in this direction. A new one shows what was used before the document in front, which stays; with
    /// one document it shows that one too.
    fn split(self: *Split, on_top: bool) void {
        const from = self.current();
        const whole = self.n < 2;
        const to = self.ensure() orelse return;
        self.setStacked(on_top);
        if (!whole) return;
        const moved = if (editortabs.lastUsed(from, from.active)) |last| EditorView.moveTab(from, last, to, 0) else false;
        // The only document is shown twice rather than beside an empty note.
        const both = if (moved) null else if (from.active) |tab| to.showBeside(tab) else null;
        if (!moved and both == null) _ = to.newTab(null);
        _ = c.gtk_widget_grab_focus(@ptrCast(to.area));
    }

    /// The document of `from` in both halves, with the keyboard in the other one.
    fn showInBoth(self: *Split, from: *EditorView) void {
        const tab = from.active orelse return;
        const to = self.ensure() orelse return;
        if (to.showBeside(tab) != null) _ = c.gtk_widget_grab_focus(@ptrCast(to.area));
    }

    fn moveOver(self: *Split, from: *EditorView) void {
        const tab = from.active orelse return;
        if (self.n < 2 and from.tabs.items.len < 2) {
            return from.setStatusText("This is the only document that is open.");
        }
        const to = self.ensure() orelse return;
        const at = if (to.active) |t| (to.tabhost.pageIndex(t.page) orelse 0) + 1 else 0;
        if (EditorView.moveTab(from, tab, to, at)) _ = c.gtk_widget_grab_focus(@ptrCast(to.area));
    }

    /// Back to one row of tabs, in the order the halves had, with `keep`'s document in front. Of a document both
    /// halves show, the view in `keep` stays, at the place the first half had it.
    pub fn fold(self: *Split, keep: *EditorView) void {
        if (self.n < 2) return;
        const front_tab = keep.active orelse (self.other(keep) orelse return).active;
        const from = self.halves[1];
        const to = self.halves[0];
        while (from.tabs.items.len > 0) {
            const tab = from.tabs.items[0];
            var at = to.tabs.items.len;
            if (tab.file.tabIn(to)) |twin| {
                if (keep == to) {
                    from.close(tab, false);
                    continue;
                }
                at = to.tabhost.pageIndex(twin.page) orelse at;
            }
            from.letGo(tab);
            _ = to.takeIn(tab, at);
        }
        if (front_tab) |t| to.showTab(t);
        self.front = 0;
        _ = c.gtk_widget_grab_focus(@ptrCast(to.area));
        self.settleSoon();
    }

    /// A document closed somewhere, or a half was left empty.
    pub fn settleSoon(self: *Split) void {
        if (self.settle_source == 0) self.settle_source = c.g_idle_add(@ptrCast(&onSettle), @ptrCast(self));
    }

    fn onSettle(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Split, user);
        self.settle_source = 0;
        self.settle();
        return 0;
    }

    /// Fold when a half is empty, and start a note when the window is.
    fn settle(self: *Split) void {
        if (self.n == 2) {
            if (self.halves[0].tabs.items.len == 0) self.fold(self.halves[1]);
            if (self.halves[1].tabs.items.len == 0) self.dropSecond();
        }
        if (self.n == 1 and self.halves[0].tabs.items.len == 0) _ = self.halves[0].newTab(null);
    }

    fn dropSecond(self: *Split) void {
        const gone = self.halves[1];
        const had = self.front == 1;
        self.n = 1;
        self.front = 0;
        gone.retire();
        c.gtk_paned_set_end_child(@ptrCast(self.paned), null);
        gone.deinit();
        if (had) _ = c.gtk_widget_grab_focus(@ptrCast(self.halves[0].area));
        self.noteFront();
    }

    /// The window is being destroyed: `deinit` follows once that is over.
    pub fn windowGone(self: *Split) void {
        if (self.settle_source != 0) _ = c.g_source_remove(self.settle_source);
        self.settle_source = 0;
        for (self.views()) |v| {
            v.on_changed = null;
            v.on_scrolled = null;
            v.on_focus = null;
            v.windowGone();
        }
    }

    pub fn deinit(self: *Split) void {
        for (self.views()) |v| v.deinit();
        self.n = 0;
    }

    // ---- what the halves ask for -------------------------------------

    /// Run `cmd` for the half `from`.
    pub fn run(self: *Split, from: *EditorView, cmd: ecmd.Command) void {
        switch (cmd) {
            .split_right => self.split(false),
            .split_down => self.split(true),
            .move_to_other_half => self.moveOver(from),
            .show_in_both_halves => self.showInBoth(from),
            .other_half => if (self.other(from)) |to| {
                _ = c.gtk_widget_grab_focus(@ptrCast(to.area));
            } else from.setStatusText("The window has one half. Ctrl+\\ splits it."),
            .close_half => if (self.other(from)) |keep| self.fold(keep) else from.setStatusText("The window has one half."),
            else => {},
        }
    }

    fn splitOf(from: *EditorView) ?*Split {
        const p = from.peers orelse return null;
        return @ptrCast(@alignCast(p.ctx));
    }

    fn onHalf(_: *anyopaque, from: *EditorView, cmd: ecmd.Command) void {
        if (splitOf(from)) |self| self.run(from, cmd);
    }

    fn onFocus(_: *anyopaque, half: *EditorView) void {
        const self = splitOf(half) orelse return;
        for (self.views(), 0..) |v, i| {
            if (v != half or self.front == i) continue;
            self.setFront(i);
        }
    }

    fn peerList(ctx: *anyopaque, out: []*EditorView) usize {
        const self: *Split = @ptrCast(@alignCast(ctx));
        const n = @min(out.len, self.n);
        @memcpy(out[0..n], self.halves[0..n]);
        return n;
    }

    fn peerOpenBeside(ctx: *anyopaque, from: *EditorView, spec: []const u8, place: ?ev.Place) void {
        const self: *Split = @ptrCast(@alignCast(ctx));
        const to = self.other(from) orelse self.ensure() orelse return;
        // Open in this half: the other one shows it too.
        if (from.tabForSpec(spec)) |tab| _ = to.showBeside(tab);
        if (place) |p| to.openSpecAt(spec, p) else to.openSpec(spec, null);
        _ = c.gtk_widget_grab_focus(@ptrCast(to.area));
    }
};
