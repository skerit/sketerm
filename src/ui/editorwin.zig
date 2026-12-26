//! Sketerm Editor's standalone window: an AdwApplicationWindow hosting
//! one or two halves (editorsplit.zig), each
//! a PANELESS `EditorView` (EditorView.attachStandalone), the same way
//! ui/picker.zig hosts a paneless BrowserView. Composition, not a
//! second editor — every document, every keybinding and all the IO is
//! the pane face's code, unchanged.
//!
//! What the window adds on top of the view: the header bar (the view's
//! own toolbar is hidden — the buttons live up there instead), the
//! title (active document + dirty marker), and what becomes of the
//! documents when it closes. With `editor_restore_session` that is the
//! session (`editorsession.zig`): everything is on disk before the
//! window goes, and it only asks about what could not be written.
//! Without it, unsaved text vetoes the close. The STATUS LINE is the
//! view's own footer; this file deliberately does not build a second one.
//!
//! Teardown follows PickerWindow, not ViewerWindow: GtkWindow dispose
//! destroys children before emitting "destroy", so the view's struct
//! teardown is deferred to an idle after the destroy storm has
//! unwound. The qdata is only how a dialog callback finds us again.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const model = @import("../editor_app.zig");
const input = @import("input.zig");
const editorview = @import("editorview.zig");
const EditorView = editorview.EditorView;
const ETab = editorview.ETab;
const confirm = @import("confirm.zig");
const editormenu = @import("editormenu.zig");
const OwnSettings = @import("ownsettings.zig").OwnSettings;
const session = @import("../editor/session.zig");
const editorsession = @import("editorsession.zig");
const editorsplit = @import("editorsplit.zig");
const editorjournal = @import("editorjournal.zig");
const editortabs = @import("editortabs.zig");

const EDITOR_QDATA = "sketerm-editor-window";

/// Poll interval for the two bounded waits below (async load, async
/// save-all). 10s of ticks is far longer than a local file needs and
/// still bounded for a wedged remote host.
const POLL_MS: c_uint = 50;
const POLL_TICKS: u32 = 200;

pub const EditorWindow = struct {
    allocator: std.mem.Allocator,
    window: *c.GtkWidget,
    /// The editor face reads `settings.config` through a pointer; the
    /// address stays (we are heap-allocated).
    settings: OwnSettings,
    split: editorsplit.Split = undefined,
    /// The half with the keyboard.
    view: *EditorView,
    keeper: editorsession.Keeper = undefined,
    /// Asked for as a window of its own (`--new-window`): it never takes the session.
    separate: bool = false,

    /// `--line N[:col]`: applied to the first document once its async
    /// load lands. Bounded — a file that never arrives simply leaves
    /// the caret where it was.
    goto_pos: ?model.Position = null,
    goto_tab: ?*ETab = null,
    goto_timer: c_uint = 0,
    goto_ticks: u32 = 0,

    /// The close waits here for saves that are under way, and for those
    /// "Save All" in its confirmation started.
    close_timer: c_uint = 0,
    close_ticks: u32 = 0,
    /// The close confirmation has been answered: the next close-request
    /// is allowed straight through.
    force_close: bool = false,
    /// Suppresses the "always keep one document open" rule while the
    /// window is on its way out.
    closing: bool = false,
    destroyed: bool = false,
    title_buf: [512:0]u8 = undefined,
    /// For what is not about one document.
    toasts: *c.AdwToastOverlay = undefined,
    /// Down while there are two halves.
    split_button: *c.GtkWidget = undefined,

    /// A window as a restart writes it down (`restart.zig`).
    pub const Saved = struct {
        state: session.State,
        separate: bool = false,
        /// It had the session, which is newer than `state` and comes first.
        owner: bool = false,
    };

    /// Open the standalone editor on `req`'s documents. `req` is
    /// borrowed: every spec is copied into the view's own tabs.
    pub fn open(
        allocator: std.mem.Allocator,
        app: ?*c.GtkApplication,
        req: model.Request,
    ) !*EditorWindow {
        return openWith(allocator, app, req, null);
    }

    pub fn openSaved(allocator: std.mem.Allocator, app: ?*c.GtkApplication, was: Saved) !void {
        _ = try openWith(allocator, app, .empty(allocator), was);
    }

    fn openWith(allocator: std.mem.Allocator, app: ?*c.GtkApplication, req: model.Request, was: ?Saved) !*EditorWindow {
        const self = try allocator.create(EditorWindow);
        errdefer allocator.destroy(self);
        const window = c.adw_application_window_new(app) orelse return error.OutOfMemory;
        errdefer c.gtk_window_destroy(@ptrCast(window));

        self.* = .{
            .allocator = allocator,
            .window = window,
            .settings = OwnSettings.load(allocator, window, .{
                .ctx = @ptrCast(self),
                .changed = &onSettingsChanged,
                .say = &onSettingsSay,
            }),
            .view = undefined,
            .separate = if (was) |w| w.separate else req.new_window,
        };
        errdefer self.settings.deinit();
        self.keeper = .{ .win = self };

        try self.split.init(allocator, &self.settings.config, .{
            .ctx = @ptrCast(self),
            .changed = &onViewChanged,
            .scrolled = &onViewScrolled,
            .front = &onFront,
        });
        self.view = self.split.current();

        c.gtk_window_set_title(@ptrCast(window), model.APP_NAME);
        c.gtk_window_set_default_size(@ptrCast(window), 1000, 740);
        self.buildChrome();

        // Self-ownership, the ViewerWindow way: the notify runs at
        // window FINALIZE, i.e. after the destroy has fully unwound and
        // still inside the main loop, so closing the last window (which
        // quits the application) tears the view down instead of leaking
        // it past the loop. The qdata is also how a dialog callback
        // finds us again.
        c.g_object_set_data_full(@ptrCast(window), EDITOR_QDATA, @ptrCast(self), @ptrCast(&finalizeEditorWindow));
        _ = c.g_signal_connect_data(window, "close-request", @ptrCast(&onCloseRequest), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(window, "destroy", @ptrCast(&onWindowDestroy), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        // Window-level chords, CAPTURE phase like the Viewer's. Only
        // keys the editor itself does NOT claim are handled here; every
        // other press falls through to the document.
        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
        _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKey), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(keys, "key-released", @ptrCast(&onKeyReleased), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(window, @ptrCast(keys));

        const has_session = if (was) |w| w.owner else !self.separate;
        const came_back = self.settings.config.editor_restore_session and has_session and self.keeper.restore() or
            if (was) |w| self.comeBack(w.state) else false;
        self.view.openSpecs(req.specs);
        if (!came_back and req.specs.len == 0) _ = self.view.newTab(null);
        if (req.position) |pos| self.armGoto(pos);

        self.syncTitle();
        c.gtk_window_present(@ptrCast(window));
        _ = c.gtk_widget_grab_focus(@ptrCast(self.view.area));
        return self;
    }

    fn comeBack(self: *EditorWindow, state: session.State) bool {
        self.keeper.applySize(state);
        return self.openHalves(state) > 0;
    }

    /// The live editor window that `window` is, if it is one.
    pub fn of(window: *c.GtkWidget) ?*EditorWindow {
        const data = c.g_object_get_data(@ptrCast(window), EDITOR_QDATA) orelse return null;
        const self: *EditorWindow = @ptrCast(@alignCast(data));
        return if (self.destroyed or self.closing) null else self;
    }

    pub fn saved(self: *EditorWindow, arena: std.mem.Allocator) !Saved {
        self.keeper.noteSize();
        return .{ .state = try self.keeper.state(arena), .separate = self.separate, .owner = self.keeper.lock != null };
    }

    /// Every unsaved text goes to the journal. The number that is not kept.
    pub fn storeTexts(self: *EditorWindow) usize {
        var left: usize = 0;
        for (self.split.views()) |v| left += if (v.crash_recovery) editorsession.storeAll(v) else v.dirtyCount();
        return left;
    }

    /// The editor window a repeat launch should add its documents to:
    /// the one in front (GTK keeps `gtk_application_get_windows` most
    /// recently focused first), skipping windows already on their way
    /// out. Null when the application has no live editor window.
    pub fn find(app: ?*c.GtkApplication) ?*EditorWindow {
        var it = c.gtk_application_get_windows(app);
        while (it != null) : (it = it.*.next) {
            return of(@ptrCast(@alignCast(it.*.data orelse continue))) orelse continue;
        }
        return null;
    }

    /// Open `req`'s documents as tabs of this window and bring it to
    /// the front. `req` is borrowed, exactly as in `open`.
    pub fn openMore(self: *EditorWindow, req: model.Request) void {
        self.view.openSpecs(req.specs);
        if (req.position) |pos| self.armGoto(pos);
        self.syncTitle();
        c.gtk_window_present(@ptrCast(self.window));
        _ = c.gtk_widget_grab_focus(@ptrCast(self.view.area));
    }

    // ---- chrome ------------------------------------------------------

    fn buildChrome(self: *EditorWindow) void {
        const toolbar = c.adw_toolbar_view_new().?;
        const header = c.adw_header_bar_new().?;

        const open_button = c.gtk_button_new_from_icon_name("document-open-symbolic").?;
        c.gtk_widget_set_tooltip_text(open_button, "Open (Ctrl+O)");
        const save_button = c.gtk_button_new_from_icon_name("document-save-symbolic").?;
        c.gtk_widget_set_tooltip_text(save_button, "Save (Ctrl+S)");
        const save_as_button = c.gtk_button_new_from_icon_name("document-save-as-symbolic").?;
        c.gtk_widget_set_tooltip_text(save_as_button, "Save As (Ctrl+Shift+S)");
        const new_button = c.gtk_button_new_from_icon_name("tab-new-symbolic").?;
        c.gtk_widget_set_tooltip_text(new_button, "New Document (Ctrl+N)");
        c.adw_header_bar_pack_start(@ptrCast(header), new_button);
        c.adw_header_bar_pack_start(@ptrCast(header), open_button);
        c.adw_header_bar_pack_start(@ptrCast(header), save_button);
        c.adw_header_bar_pack_start(@ptrCast(header), save_as_button);

        // The hamburger: a flat button whose classic menu is built
        // fresh per open, like every other hamburger in the suite, and
        // END-MOST on the bar.
        const menu_button = c.gtk_button_new_from_icon_name("open-menu-symbolic").?;
        c.gtk_widget_set_tooltip_text(menu_button, "Main Menu");
        _ = c.g_signal_connect_data(menu_button, "clicked", @ptrCast(&onBurgerClicked), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.adw_header_bar_pack_end(@ptrCast(header), menu_button);
        const split_button = c.gtk_toggle_button_new().?;
        c.gtk_button_set_icon_name(@ptrCast(split_button), "view-dual-symbolic");
        c.gtk_widget_set_tooltip_text(split_button, "Two Halves (Ctrl+\\)");
        c.adw_header_bar_pack_end(@ptrCast(header), split_button);
        self.split_button = split_button;
        _ = c.g_signal_connect_data(split_button, "clicked", @ptrCast(&onSplit), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        // A click up here leaves the keyboard in the text, and so does the menu once it closes.
        for ([_]*c.GtkWidget{ new_button, open_button, save_button, save_as_button, split_button, menu_button }) |b|
            c.gtk_widget_set_focus_on_click(b, 0);

        c.adw_toolbar_view_add_top_bar(@ptrCast(toolbar), header);
        self.toasts = @ptrCast(@alignCast(c.adw_toast_overlay_new()));
        c.adw_toast_overlay_set_child(self.toasts, self.split.paned);
        c.adw_toolbar_view_set_content(@ptrCast(toolbar), @ptrCast(@alignCast(self.toasts)));
        c.adw_application_window_set_content(@ptrCast(self.window), toolbar);

        _ = c.g_signal_connect_data(new_button, "clicked", @ptrCast(&onNewDocument), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(open_button, "clicked", @ptrCast(&onOpen), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(save_button, "clicked", @ptrCast(&onSave), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(save_as_button, "clicked", @ptrCast(&onSaveAs), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    }

    fn onBurgerClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorWindow, user);
        if (self.destroyed) return;
        editormenu.showMain(self.view, @ptrCast(@alignCast(btn)), @ptrCast(@alignCast(self.window)), .{
            .bindings = self.settings.bindings.items,
            .open = &onPreferences,
            .ctx = user,
        });
    }

    fn onPreferences(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
        cast.userData(EditorWindow, user).settings.openPrefs(.editor);
    }

    fn onSettingsChanged(ctx: *anyopaque) void {
        const self: *EditorWindow = @ptrCast(@alignCast(ctx));
        for (self.split.views()) |v| v.syncConfig();
        self.keeper.sync(self.settings.config.editor_restore_session);
    }

    fn onSettingsSay(ctx: *anyopaque, text: [:0]const u8) void {
        const self: *EditorWindow = @ptrCast(@alignCast(ctx));
        self.view.setStatusText(text.ptr);
    }

    // ---- title -------------------------------------------------------

    /// The view calls this through `on_changed` whenever the caret,
    /// active tab, tab set or a dirty flag moved.
    fn onViewChanged(ctx: *anyopaque) void {
        const self: *EditorWindow = @ptrCast(@alignCast(ctx));
        self.syncTitle();
        self.keeper.arm();
        // A window without documents is a dead end (there is no shell
        // underneath to fall back to, the way a pane has), and an empty
        // half is no half. Settled in an idle, NEVER inline: this hook
        // fires from the middle of tab bookkeeping.
        if (self.closing or self.destroyed) return;
        for (self.split.views()) |v| if (v.tabs.items.len == 0) self.split.settleSoon();
    }

    fn onViewScrolled(ctx: *anyopaque) void {
        const self: *EditorWindow = @ptrCast(@alignCast(ctx));
        self.keeper.arm();
    }

    /// The keyboard went to the other half, or there is one more or less.
    fn onFront(ctx: *anyopaque) void {
        const self: *EditorWindow = @ptrCast(@alignCast(ctx));
        self.view = self.split.current();
        c.gtk_toggle_button_set_active(@ptrCast(self.split_button), @intFromBool(self.split.n > 1));
        self.syncTitle();
        self.keeper.arm();
    }

    fn onSplit(button: *c.GtkToggleButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorWindow, user);
        const want = c.gtk_toggle_button_get_active(button) != 0;
        if (want != (self.split.n > 1)) self.split.run(self.view, if (want) .split_right else .close_half);
        // What is true, should that not have worked; folding ends in an idle.
        if (want) c.gtk_toggle_button_set_active(button, @intFromBool(self.split.n > 1));
    }

    fn syncTitle(self: *EditorWindow) void {
        if (self.destroyed) return;
        const tab = self.view.active orelse {
            c.gtk_window_set_title(@ptrCast(self.window), model.APP_NAME);
            return;
        };
        const name = tab.title();
        const mark: []const u8 = if (tab.isDirty()) "*" else "";
        const title = std.fmt.bufPrintSentinel(
            &self.title_buf,
            "{s}{s} - {s}",
            .{ mark, name, model.APP_NAME },
            0,
        ) catch model.APP_NAME;
        c.gtk_window_set_title(@ptrCast(self.window), title.ptr);
    }

    // ---- --line ------------------------------------------------------

    fn armGoto(self: *EditorWindow, pos: model.Position) void {
        const tab = self.view.active orelse return;
        self.goto_pos = pos;
        self.goto_tab = tab;
        self.goto_ticks = 0;
        self.goto_timer = c.g_timeout_add(POLL_MS, @ptrCast(&gotoTick), @ptrCast(self));
    }

    fn gotoTick(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorWindow, user);
        const pos = self.goto_pos orelse {
            self.goto_timer = 0;
            return 0;
        };
        const want = self.goto_tab orelse {
            self.goto_timer = 0;
            self.goto_pos = null;
            return 0;
        };
        // The tab may have been closed while the load was in flight.
        var live = false;
        for (self.split.views()) |v| for (v.tabs.items) |t| {
            if (t == want) live = true;
        };
        self.goto_ticks += 1;
        if (!live or self.goto_ticks > POLL_TICKS) {
            self.goto_timer = 0;
            self.goto_pos = null;
            self.goto_tab = null;
            return 0;
        }
        if (want.file.loading) return 1;
        want.view.gotoLineCol(want, pos.line, pos.col);
        self.goto_timer = 0;
        self.goto_pos = null;
        self.goto_tab = null;
        return 0;
    }

    // ---- session -----------------------------------------------------

    /// What the session writes about the documents of this window.
    pub fn halvesState(self: *EditorWindow, arena: std.mem.Allocator) !session.State {
        const halves = try arena.alloc(@import("../editor/model.zig").PaneState, self.split.n);
        for (halves, self.split.views()) |*half, v| half.* = try editorsession.halfState(v, arena);
        return .{
            .halves = halves,
            .stacked = self.split.stacked(),
            // Whole percents: the divider lands on a pixel, not on the same share again.
            .share = @round(self.split.share() * 100) / 100,
            .focused = self.split.front,
        };
    }

    /// Open what `halvesState` wrote. The number of documents that are back.
    pub fn openHalves(self: *EditorWindow, state: session.State) usize {
        var opened: std.ArrayList(editorsession.Used) = .empty;
        defer opened.deinit(self.allocator);
        for (state.halves, 0..) |half, i| {
            if (half.files.len == 0) continue;
            // A window has two halves at most; what a later sketerm splits further comes together in the second.
            const view = if (i == 0) self.split.halves[0] else self.split.ensure() orelse self.split.halves[0];
            editorsession.openHalf(view, state.halves, i, &opened);
        }
        self.split.setStacked(state.stacked);
        self.split.setShare(state.share);
        editorsession.Used.stamp(opened.items);
        self.split.setFront(@intCast(@min(state.focused, 1)));
        for (self.split.views()) |v| v.probeNow();
        if (self.view.active) |tab| tab.last_used = editorview.nextUse();
        return opened.items.len;
    }

    // ---- close -------------------------------------------------------

    fn onCloseRequest(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorWindow, user);
        if (self.force_close) return 0;
        const keeps = self.view.keeps_text;
        if (keeps and self.savesUnderWay()) {
            self.waitToClose();
            return 1;
        }
        var left: usize = 0;
        for (self.split.views()) |v| left += if (keeps) editorsession.storeAll(v) else v.dirtyCount();
        const list_kept = if (self.keeper.saveNow()) |_| true else |_| false;
        if (left == 0 and (list_kept or !keeps)) {
            self.force_close = true;
            for (self.split.views()) |v| v.closing_keeps = keeps;
            return 0;
        }

        var body: [256:0]u8 = undefined;
        const text = if (left == 0)
            std.fmt.bufPrintSentinel(&body, "The list of open documents could not be written to disk.", .{}, 0) catch ""
        else if (keeps)
            std.fmt.bufPrintSentinel(&body, "The unsaved text of {d} document{s} could not be kept for the next start.", .{ left, if (left == 1) "" else "s" }, 0) catch "Unsaved changes."
        else if (left == 1)
            std.fmt.bufPrintSentinel(&body, "One document has unsaved changes.", .{}, 0) catch "Unsaved changes."
        else
            std.fmt.bufPrintSentinel(&body, "{d} documents have unsaved changes.", .{left}, 0) catch "Unsaved changes.";
        // The ref keeps the window (and the qdata resolving back to
        // `self`) alive until the one-shot callback runs.
        _ = c.g_object_ref(@ptrCast(self.window));
        const all = [_]confirm.Response{
            .{ .id = "cancel", .label = "Cancel", .is_close = true },
            .{ .id = "discard", .label = if (left == 0) "Close Anyway" else "Discard", .appearance = .destructive },
            .{ .id = "save", .label = "Save All", .appearance = .suggested, .is_default = true },
        };
        if (confirm.present(self.window, .{
            .heading = if (left == 0) "Close the editor?" else "Save changes?",
            .body = text.ptr,
            .responses = if (left == 0) all[0..2] else &all,
        }, .{ .allocator = self.allocator, .cb = &onCloseResponse, .ctx = @ptrCast(self.window) }) == null) {
            c.g_object_unref(@ptrCast(self.window));
            return 0;
        }
        return 1;
    }

    /// Ctrl+S and then a close: the file is written before the window goes. Words typed into a file that is
    /// still being read are in it by then, too.
    fn savesUnderWay(self: *EditorWindow) bool {
        if (self.close_ticks > POLL_TICKS) return false;
        for (self.split.views()) |v| for (v.tabs.items) |t| {
            if (t.file.saving_state != null or t.waits()) return true;
        };
        return false;
    }

    fn waitToClose(self: *EditorWindow) void {
        if (self.close_timer != 0) return;
        self.close_ticks = 0;
        self.close_timer = c.g_timeout_add(POLL_MS, @ptrCast(&closeTick), @ptrCast(self));
    }

    fn onCloseResponse(user: ?*anyopaque, resp: []const u8) void {
        const window: *c.GtkWidget = @ptrCast(@alignCast(user.?));
        defer c.g_object_unref(@ptrCast(window));
        const raw = c.g_object_get_data(@ptrCast(window), EDITOR_QDATA) orelse return;
        const self: *EditorWindow = @ptrCast(@alignCast(raw));
        if (self.destroyed) return;
        const keeps = self.view.keeps_text;
        if (std.mem.eql(u8, resp, "discard")) {
            self.force_close = true;
            self.closing = true;
            for (self.split.views()) |v| v.closing_keeps = keeps;
            c.gtk_window_destroy(@ptrCast(window));
        } else if (std.mem.eql(u8, resp, "save")) {
            self.closing = true;
            for (self.split.views()) |v| for (v.tabs.items) |t| {
                if (!t.waits() and (!t.isDirty() or !t.speaks() or (keeps and editorjournal.isStored(t)))) continue;
                // Without a session the tab goes once it is saved; with one it is still open next time.
                t.close_after_save = !keeps;
                v.saveTab(t);
            };
            self.waitToClose();
        }
    }

    /// Saves are async; close once they are done. A Save As the user
    /// cancels leaves the window open rather than losing the text.
    fn closeTick(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorWindow, user);
        self.close_ticks += 1;
        const keeps = self.view.keeps_text;
        const waiting = if (keeps) self.savesUnderWay() else for (self.split.views()) |v| {
            if (v.dirtyCount() != 0) break true;
        } else false;
        if (waiting and self.close_ticks <= POLL_TICKS) return 1;
        self.close_timer = 0;
        self.closing = false;
        if (keeps) {
            // The request looks again at what is unsaved, and keeps it.
            c.gtk_window_close(@ptrCast(self.window));
        } else if (!waiting) {
            self.force_close = true;
            c.gtk_window_destroy(@ptrCast(self.window));
        }
        return 0;
    }

    fn onWindowDestroy(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorWindow, user);
        if (self.destroyed) return;
        self.destroyed = true;
        // First: the session is read off tabs and a window that are still there.
        self.keeper.windowGone();
        self.settings.close();
        self.split.windowGone();
        if (self.goto_timer != 0) {
            _ = c.g_source_remove(self.goto_timer);
            self.goto_timer = 0;
        }
        if (self.close_timer != 0) {
            _ = c.g_source_remove(self.close_timer);
            self.close_timer = 0;
        }
        // The struct teardown itself is the qdata notify at finalize,
        // once this destroy has fully unwound.
    }

    fn finalizeEditorWindow(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorWindow, user);
        self.split.deinit();
        self.keeper.deinit();
        self.settings.deinit();
        self.allocator.destroy(self);
    }

    // ---- header-bar and menu handlers --------------------------------

    fn onNewDocument(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        cast.userData(EditorWindow, user).newDocument();
    }

    fn onOpen(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        cast.userData(EditorWindow, user).view.openPicker();
    }

    fn onSave(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorWindow, user);
        if (self.view.active) |tab| self.view.saveTab(tab);
    }

    fn onSaveAs(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorWindow, user);
        if (self.view.active) |tab| self.view.saveTabAs(tab);
    }

    // ---- keys --------------------------------------------------------

    /// What the window itself answers. Every other key is the editor's.
    pub const KEYS = [_]struct { accel: []const u8, label: [:0]const u8, run: *const fn (*EditorWindow) void }{
        .{ .accel = "<Control>n", .label = "New Document", .run = &newDocument },
        .{ .accel = "<Control>q", .label = "Close Window", .run = &closeWindow },
    };

    fn newDocument(self: *EditorWindow) void {
        _ = self.view.newTab(null);
    }

    fn closeWindow(self: *EditorWindow) void {
        c.gtk_window_close(@ptrCast(self.window));
    }

    fn onKeyReleased(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, _: c.GdkModifierType, user: ?*anyopaque) callconv(.c) void {
        if (EditorView.isCtrlKey(keyval)) editortabs.endWalk(cast.userData(EditorWindow, user).view);
    }

    fn onKey(
        _: *c.GtkEventControllerKey,
        keyval: c_uint,
        _: c_uint,
        state: c.GdkModifierType,
        user: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self = cast.userData(EditorWindow, user);
        const mods = state & input.SIGNIFICANT_MODS;
        const lower = c.gdk_keyval_to_lower(keyval);
        // Only chords the editor face does NOT claim: everything else
        // must reach the document (this controller is in CAPTURE).
        if (self.view.matchEdBinding(keyval, lower, mods)) |cmd| {
            // The row of tabs answers wherever the keyboard is.
            return @intFromBool(editortabs.run(self.view, cmd));
        }
        if (self.settings.action(keyval, state)) |action| switch (action) {
            .prefs_open => {
                self.settings.openPrefs(.editor);
                return 1;
            },
            .restart => {
                @import("restart.zig").ask();
                return 1;
            },
            else => {},
        };
        for (KEYS) |k| {
            const accel = input.parseAccel(k.accel) orelse continue;
            if (accel.keyval != lower or accel.mods != mods) continue;
            k.run(self);
            return 1;
        }
        return 0;
    }
};
