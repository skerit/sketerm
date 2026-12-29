//! Window — wraps an AdwApplicationWindow with AdwTabView + TabBar.
//!
//! Each tab owns a PaneTree (src/ui/tree.zig) of one or more split
//! Panes, each wrapping a Terminal.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const confirm = @import("confirm.zig");
const Pane = @import("pane.zig").Pane;
const Terminal = @import("../terminal.zig").Terminal;
const layout_mod = @import("../layout.zig");
const palette_mod = @import("palette.zig");
const clipboard = @import("clipboard.zig");
const remotectl_mod = @import("remotectl.zig");
const modes_mod = @import("modes.zig");
const winlayout_mod = @import("winlayout.zig");
const winconfig_mod = @import("winconfig.zig");
const quake = @import("quake.zig");
const siblingapp = @import("siblingapp.zig");
const termsinks_mod = @import("termsinks.zig");
const tabchrome_mod = @import("tabchrome.zig");
const Config = @import("../config.zig").Config;
const ipc_server = @import("../ipc/server.zig");
const bg_pass_mod = @import("../render/bg_pass.zig");
const shader_pass_mod = @import("../render/shader_pass.zig");
const shader_preset_mod = @import("../shader_preset.zig");
const tree_mod = @import("tree.zig");
const tabbar_mod = @import("tabbar.zig");
const taboverview = @import("taboverview.zig");
const tab_effects = @import("tab_effects.zig");
const file_transfers = @import("file_transfers.zig");
const files_entry = @import("../filebrowser/entry.zig");
const crashlog = @import("../util/crashlog.zig");
const shellintegration = @import("../util/shellintegration.zig");

/// Toolkit-free pane-tree model — one per tab, attached to the
/// AdwTabPage as qdata (travels with cross-window tab drags). The
/// GtkPaned nesting is a VIEW of this; every widget-tree mutation
/// below also updates the model. See src/ui/tree.zig.
pub const PaneTree = tree_mod.Tree(*Pane);
const TAB_TREE_KEY = "sketerm-tree";
const tabforest_mod = @import("tabforest.zig");
const tabsidebar_mod = @import("tabsidebar.zig");
const Debounce = @import("debounce.zig").State;
const webgroup = @import("webgroup.zig");

/// Drag limits for the tree-sidebar divider. Wider than the config
/// key's own range check on purpose: the clamp that matters is the one
/// that stops a stray position from being SAVED.
const SIDEBAR_MIN_PX: c_int = 120;
const SIDEBAR_MAX_PX: c_int = 800;

/// Toolkit-free tab-forest model — window-level tree-style-tabs
/// nesting (parent/child + collapse per AdwTabPage), one per Window.
/// The strip (hidden tabs) and the vertical sidebar are VIEWS of it;
/// every mutation goes through Window methods that call
/// `forestChanged`. See src/ui/tabforest.zig.
pub const TabForest = tabforest_mod.Forest(*c.AdwTabPage);
const ipc_protocol = @import("../ipc/protocol.zig");
const pathZ = @import("../util/pathz.zig").pathZ;
const picker = @import("picker.zig");
const fpicker = @import("../filebrowser/picker.zig");
const Screen = @import("../grid/screen.zig").Screen;

/// One-shot hint. Reset to false at startup; flipped on first
/// `always_on_top = true` so we don't spam the log on every
/// applyConfigChange.
var always_on_top_warned: bool = false;

/// Pane, tab and window ids are PROCESS-global, not per-window: they
/// address panes across every window of this process (`sketerm cli
/// --pane N`, `sketerm files --here`), and a per-window counter handed
/// two windows a pane 1 each, so "the window owning pane N" had no
/// answer.
pub var next_tab_id: u32 = 1;
var next_window_id: u32 = 1;

/// This PROCESS serves the dedicated file-manager identity (launched
/// as `sketerm files`): its own GApplication id, its own taskbar icon,
/// no layout persistence, and a control socket kept out of `sketerm
/// cli` auto-discovery. Set once by main.zig before the first window.
///
/// It says nothing about browser FACES: a browser pane inside an
/// ordinary terminal window is a first-class thing and never depends on
/// this flag.
var files_identity: bool = false;

/// Window title of the file-manager identity, and the icon name its
/// desktop entry installs (data/dev.sker.sketerm.files.desktop).
pub const FILES_TITLE = "Sketerm Files";
pub const FILES_ICON = "dev.sker.sketerm.files";
pub const TERMINAL_ICON = "dev.sker.sketerm";

/// Same for the browser identity (`sketerm web` / the `sketerm-web`
/// hardlink). As with files, a web FACE in a terminal window is
/// unrelated to this and never sets it.
var web_identity: bool = false;
pub const WEB_TITLE = "Sketerm Web";
pub const WEB_ICON = "dev.sker.sketerm.web";

/// Broadcast typing mode. Off / group / all — Terminator semantics.
pub const GroupSend = enum { off, group, all };

/// Copy-mode selection kind. `cell` = v (char-wise), `line` = V,
/// `rect` = Ctrl+v / r.
pub const CopyModeSel = enum { none, cell, line, rect };

/// Each recently closed tab's ring entry owns the arena for its copied strings.
pub const ClosedTab = struct {
    title: []const u8,
    cwd: ?[]const u8 = null,
    profile_name: ?[]const u8 = null,
};

/// Zoomed pane (tmux z): `pane` is non-null while one pane fills its
/// tab. `hidden` holds the sibling subtrees we hid, each with a strong
/// ref so the pointers stay valid for the restore even if GTK
/// re-shuffles the tree in between. Zoom only hides widgets; the tab's
/// tree model is untouched.
pub const Zoom = struct {
    pane: ?*Pane = null,
    hidden: std.ArrayList(*c.GtkWidget) = .empty,
};

/// One OSC 99 notification that may still be activated from the
/// desktop. `id` is the sanitized protocol identifier (owned),
/// echoed back in the activation report.
const NotifySlot = struct {
    token: u32,
    pane: *Pane,
    id: []u8,
    want_report: bool,
    want_focus: bool,
};

/// Smallest M such that `scale * M` is integer (within 1e-3 tolerance).
/// 1.0 → 1, 1.5 → 2, 1.25/1.75 → 4. Caps at 16; anything past that we
/// pretend is integer (no realistic compositor reports those scales).
///
/// Used to snap GtkPaned divider positions to a logical-pixel grid that
/// maps onto integer device pixels at the current surface scale —
/// without this, GtkGraphicsOffload rejects every frame at fractional
/// scale and GTK silently falls back to the GSK FBO composite path
/// (which c3db441 was supposed to escape). Diagnose with
/// `GDK_DEBUG=offload` — the "Non-integral device coordinates" line
/// is the rejection.
pub fn alignmentForScale(scale: f64) u32 {
    if (scale <= 0) return 1;
    const tol: f64 = 1e-3;
    var m: u32 = 1;
    while (m <= 16) : (m += 1) {
        const v = scale * @as(f64, @floatFromInt(m));
        if (@abs(v - @round(v)) < tol) return m;
    }
    return 1;
}

/// Surface scale for `widget`'s native, or 1.0 if not realized yet.
pub fn widgetSurfaceScale(widget: *c.GtkWidget) f64 {
    const native = c.gtk_widget_get_native(widget) orelse return 1.0;
    const surface = c.gtk_native_get_surface(native) orelse return 1.0;
    return c.gdk_surface_get_scale(surface);
}

/// Round `pos` down to the nearest multiple of M that's still > 0.
pub fn snapDown(pos: c_int, m: u32) c_int {
    if (m <= 1) return pos;
    if (pos <= 0) return pos;
    const im: c_int = @intCast(m);
    const snapped = @divFloor(pos, im) * im;
    return if (snapped <= 0) im else snapped;
}

/// Called from user-triggered action dispatch (menu items, keybinds,
/// window callbacks) when a fallible op (`newShellTab`, `splitFocused`,
/// …) fails. The previous `catch {}` swallowed errors silently — the
/// user clicked, nothing happened, and there was no log line.
pub fn logActionError(action: []const u8, err: anyerror) void {
    std.debug.print("sketerm: action '{s}' failed: {s}\n", .{ action, @errorName(err) });
}

/// "closed" handler for popovers we build fresh per-open and parent
/// manually with gtk_widget_set_parent. GTK does NOT destroy such a
/// popover on popdown — it stays parented and leaks (the widget
/// subtree plus every heap ctx whose GDestroyNotify only fires when
/// its child widget is destroyed). Unparenting here on every dismissal
/// (click-away, Escape, action-completed — "closed" covers all three)
/// destroys the popover and its children, which in turn fires the
/// child-signal GDestroyNotify callbacks that free the ctxs. `user` is
/// the popover itself (same convention as menu.zig onItemClicked), so
/// no extra heap state or destroy-notify is needed here.
fn onManualPopoverClosed(_: *c.GtkPopover, user: ?*anyopaque) callconv(.c) void {
    if (user) |u| {
        const pop: *c.GtkWidget = @ptrCast(@alignCast(u));
        if (c.gtk_widget_get_parent(pop) != null) {
            returnPopoverFocus(pop);
            c.gtk_widget_unparent(pop);
        }
    }
}

/// Give the focus a closing manual popover still holds back to the widget
/// that had it. GTK would look from the popover's parent upwards, which ends
/// on a tab-strip button or, below a hidden title bar, on nothing at all:
/// the next keys would never reach the pane.
fn returnPopoverFocus(pop: *c.GtkWidget) void {
    const back: *c.GtkWidget = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(@alignCast(pop)), FOCUS_BACK_KEY) orelse return));
    const root = c.gtk_widget_get_root(pop) orelse return;
    if (c.gtk_widget_get_root(back) != root or c.gtk_widget_get_mapped(back) == 0) return;
    // What the popover did may have moved the focus on purpose.
    if (c.gtk_root_get_focus(root)) |now| if (now != pop and c.gtk_widget_is_ancestor(now, pop) == 0) return;
    _ = c.gtk_widget_grab_focus(back);
}

/// Remember on `popover` who has the focus in the window of `parent`. A
/// popover opened from another one takes over what that one remembered.
fn rememberFocus(popover: *c.GtkWidget, parent: *c.GtkWidget) void {
    const root = c.gtk_widget_get_root(parent) orelse return;
    const focus = c.gtk_root_get_focus(root) orelse return;
    var back: *c.GtkWidget = focus;
    var up: ?*c.GtkWidget = focus;
    while (up) |w| : (up = c.gtk_widget_get_parent(w)) {
        if (c.g_object_get_data(@ptrCast(@alignCast(w)), FOCUS_BACK_KEY)) |b| {
            back = @ptrCast(@alignCast(b));
            break;
        }
    }
    c.g_object_set_data_full(@ptrCast(@alignCast(popover)), FOCUS_BACK_KEY, c.g_object_ref(@ptrCast(back)), c.g_object_unref);
}

/// The pane's "AI attached" chip was clicked: open the assistant
/// surface scoped to that session's assistant.
fn onPaneChipClicked(ctx: ?*anyopaque, pane: *Pane) void {
    const self = cast.userData(Window, ctx);
    @import("assistants.zig").openForPane(self, pane);
}

/// The pane's agents chip is opening its popover: fill it with the
/// agents of that session.
fn onPaneAgentsPopover(ctx: ?*anyopaque, pane: *Pane, popover: *c.GtkWidget) void {
    const self = cast.userData(Window, ctx);
    @import("assistants.zig").fillPaneAgents(self, pane, popover);
}

fn onPaneContinuousFrames(ctx: ?*anyopaque, _: *Pane) void {
    const self = cast.userData(Window, ctx);
    self.syncWindowGraphicsOffload();
}

const MANUAL_POPOVER_KEY = "sketerm-manual-popover";
const FOCUS_BACK_KEY = "sketerm-focus-back";

/// Parent a per-open popover on `parent`; on close, unparent it and return
/// the focus to the widget that has it now.
/// Any manual popover still open on `parent` is closed first: reopening
/// would otherwise stack a second grabbing popup on a non-topmost parent,
/// which GDK warns about on every open.
pub fn parentManualPopover(popover: *c.GtkWidget, parent: *c.GtkWidget) void {
    // Collected first: closing one unparents it mid-walk.
    var stale: [8]*c.GtkWidget = undefined;
    var n: usize = 0;
    var child = c.gtk_widget_get_first_child(parent);
    while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) {
        if (n == stale.len) break;
        if (c.g_object_get_data(@ptrCast(@alignCast(w)), MANUAL_POPOVER_KEY) != null) {
            stale[n] = w;
            n += 1;
        }
    }
    for (stale[0..n]) |old| {
        c.gtk_popover_popdown(@ptrCast(@alignCast(old)));
        // A popover that was never mapped emits no "closed".
        if (c.gtk_widget_get_parent(old) != null) c.gtk_widget_unparent(old);
    }

    rememberFocus(popover, parent);
    c.gtk_widget_set_parent(popover, parent);
    c.g_object_set_data(@ptrCast(@alignCast(popover)), MANUAL_POPOVER_KEY, @ptrCast(popover));
    _ = c.g_signal_connect_data(
        popover,
        "closed",
        @ptrCast(&onManualPopoverClosed),
        @ptrCast(popover),
        null,
        c.G_CONNECT_DEFAULT,
    );
}

var theme_flip_installed = false;

/// Test hook: `SKETERM_THEME_FLIP_MS=<ms>` flips the process-global
/// colour scheme on a timer. It exists because `notify::dark` has no
/// other trigger a test rig can reach — libadwaita 1.9 takes the
/// system preference from the desktop portal only (its GSettings
/// fallback is gone; `system_supports_color_schemes` reads 0 without a
/// portal), so nothing outside the process can emit that signal.
/// Unset, this costs one getenv per process.
fn installThemeFlipHook() void {
    if (theme_flip_installed) return; // the style manager is a singleton
    const raw = c.getenv("SKETERM_THEME_FLIP_MS") orelse return;
    const ms = std.fmt.parseInt(c_uint, std.mem.span(raw), 10) catch return;
    if (ms == 0) return;
    theme_flip_installed = true;
    _ = c.g_timeout_add(ms, @ptrCast(&onThemeFlipTick), null);
}

fn onThemeFlipTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    const sm = c.adw_style_manager_get_default();
    c.adw_style_manager_set_color_scheme(sm, if (c.adw_style_manager_get_color_scheme(sm) == c.ADW_COLOR_SCHEME_FORCE_DARK)
        c.ADW_COLOR_SCHEME_FORCE_LIGHT
    else
        c.ADW_COLOR_SCHEME_FORCE_DARK);
    return 1; // G_SOURCE_CONTINUE
}

pub const Window = struct {
    app_window: *c.GtkWidget,
    tab_view: *c.AdwTabView,
    /// Held so applyConfigChange can re-parent the tab bar between
    /// top and bottom of the toolbar view at runtime.
    tab_bar: *c.GtkWidget,
    /// Custom tab strip controller (owns rendering; bound to tab_view).
    /// `tab_bar` is its root widget, used for show/hide + toolbar moves.
    tabbar: *tabbar_mod.TabBar,
    /// The AdwHeaderBar and its "+" button. Held so a web popup window
    /// can measure its chrome and drop the new-tab affordance.
    header_bar: *c.GtkWidget,
    new_tab_btn: *c.GtkWidget,
    /// What `toggle_tab_bar` made of the tab row, while that is not what
    /// `refreshTabRow` would do by itself.
    tab_row_set: ?bool = null,
    /// The tab overview's button; see `refreshTabRow`.
    tab_btn: *c.GtkWidget,
    toolbar_view: *c.GtkWidget,
    /// Floats transient notices (upload finished/failed) over the grid.
    toast_overlay: *c.AdwToastOverlay,
    /// Tree-style tabs model: parent/child + collapse per page.
    tab_forest: TabForest,
    /// Vertical tree sidebar (view of tab_forest). Null only when its
    /// creation failed; visibility follows Config.show_tab_sidebar +
    /// the toggle_tab_sidebar action.
    tab_sidebar: ?*tabsidebar_mod.Sidebar = null,
    /// Set once this window's sidebar visibility was chosen by hand
    /// (shortcut / menu / palette). Sidebar visibility is PER WINDOW:
    /// `show_tab_sidebar` is only the default a new window opens with,
    /// so a config reload must not push one window's choice into every
    /// other window.
    sidebar_user_set: bool = false,
    /// Debounce for writing config.conf back to disk. Every in-app
    /// config write coalesces here: a divider drag emits
    /// notify::position per pixel and a shader slider one value-changed
    /// per frame, and each write is a full serialize plus two fsyncs on
    /// the GTK main loop. `beginDestroy` FLUSHES it, so nothing the user
    /// changed in the last 400ms is lost on close.
    config_save: Debounce = .{},
    /// Suppresses a repeated "could not be saved" toast; a failing disk
    /// fails on every debounce tick and would stack them 4 seconds deep.
    persist_toast: winconfig_mod.ToastGate = .{},
    /// HBox holding [sidebar | toast_overlay] as the toolbar content.
    content_box: *c.GtkWidget,
    /// Opener page consumed by the NEXT page-attached, so a web popup /
    /// open-link-in-new-tab nests as a CHILD of the tab that opened it.
    forest_pending_parent: ?*c.AdwTabPage = null,
    /// Reentrancy guard for the close-subtree policy sweep.
    closing_subtree: bool = false,
    title_buf: [256]u8 = undefined,
    panes: std.ArrayList(*Pane) = .empty,
    terminals: std.ArrayList(*Terminal) = .empty,
    /// Tabless forwarded-app sessions (window view mode): the mux
    /// attach client feeding the app's floating windows — no pane,
    /// no tab, nothing in the workspace. A tab materializes only on
    /// "Show in Tab" or when the app exits without ever opening a
    /// window (the log is the user's only diagnostic).
    app_sessions: std.ArrayList(*AppSession) = .empty,
    /// In-flight async remote-mux reattaches from layout restore
    /// (one background thread each; results land via g_idle_add).
    /// Window teardown marks them canceled — the idle frees them.
    mux_restore_jobs: std.ArrayList(*MuxRestoreJob) = .empty,
    allocator: std.mem.Allocator,
    /// Process-shared durable download/edit-sync service, acquired
    /// lazily when this window creates its first browser face.
    file_transfer_service: ?*file_transfers.Service = null,
    /// Last directory a web download's save dialog picked in THIS
    /// window (owned spec, possibly host-qualified); the next dialog
    /// starts there.
    web_download_dir: ?[]u8 = null,
    tab_counter: u32 = 0,
    /// Process-global identity of this window, for cross-window
    /// addressing (the `window` field of an IPC `list`). The pane / tab
    /// id counters are process-global too; see next_pane_id.
    id: u32 = 0,
    /// Daemon's reason for the last failed `attachMux`, so the IPC /
    /// `sketerm app` layer surfaces it ("no such session") instead of a
    /// bare "DaemonError".
    mux_attach_err: [192]u8 = undefined,
    mux_attach_err_len: usize = 0,
    /// OSC 99 notifications awaiting a possible activation: token →
    /// originating pane + sanitized id (owned). Bounded ring — oldest
    /// evicted at 32; entries for closing panes dropped in unlistPane.
    notify_slots: std.ArrayList(NotifySlot) = .empty,
    /// tmux-style pane zoom (`toggleZoomPane`).
    zoom: Zoom = .{},
    /// Shared background-layer source (one image decode for every
    /// pane). Panes hold a pointer; refreshBgSource mutates + bumps
    /// the generation.
    bg_source: bg_pass_mod.Source = .{},
    /// Custom post-process shader source (one file read shared by
    /// every pane). `src` is window-allocator-owned.
    shader_source: shader_pass_mod.Source = .{},
    /// A web POPUP window (`openWebPopupWindow`): a secondary window
    /// presenting one engine-opened page, transient for its opener,
    /// with no tab bar, no sidebar and no confirm-close prompts. It
    /// closes whole when its page closes itself.
    popup_window: bool = false,
    /// A tab close the close-page gate must accept without asking:
    /// set by `closePaneUnprompted` right before the close it requests,
    /// consumed by `onClosePage` on that very page.
    unprompted_close: ?*c.AdwTabPage = null,
    /// Window title before the broadcast suffix. The file-manager
    /// identity titles its windows "Sketerm Files"; a terminal window
    /// is never relabelled, whatever faces its panes wear.
    title_base: []const u8 = "sketerm",
    /// Resolved auto shell-integration paths (allocator-owned,
    /// sentinel-terminated). All null when the script dir wasn't
    /// found; gated on Config.shell_integration at spawn time.
    shell_integration: shellintegration.Cache = .{},
    debug_events: bool = false,
    /// Last (visible|urgent|percent) published to the taskbar via
    /// the Unity LauncherEntry signal; dedups OSC progress floods.
    taskbar_sent: u32 = 0xFFFF_FFFF,
    debug_images: bool = false,
    /// --hold: per-invocation exit_action override. Lives outside
    /// Config so a SIGUSR1 config reload can't clear it.
    hold_override: bool = false,
    /// Set before deinit starts so lifecycle helpers do not enqueue GTK work
    /// carrying this Window beyond its final teardown.
    destroying: bool = false,
    /// `present()` ran before; it runs again on a quake reveal and a
    /// layout restore.
    shown_once: bool = false,
    /// Keep the page refs and source IDs reachable even if quit stops GLib.
    pending_page_detaches: ?*PendingPageDetach = null,
    /// Destroyed secondaries leave GTK's window list before their finalizer runs.
    next_retired: ?*Window = null,
    free_idle: c.guint = 0,
    free_after_detaches: bool = false,
    config: Config = .{},
    /// GFileMonitor on config.conf (`config_auto_reload`). Null when
    /// the key is off or no monitor could be created.
    config_watch: ?*@import("configwatch.zig").Watcher = null,
    /// Running-assistant registry watcher + the tab-bar chip it drives
    /// (`assistants.zig`). Null when the registry directory cannot be
    /// watched; "Computers and Sessions" then lists no assistants.
    assistants: ?*@import("assistants.zig").Watcher = null,
    /// Intrusive registry: adopting a viewer cannot fail after disownPane.
    web_watches: ?*@import("webwatch.zig").Watch = null,
    /// Interactive overlay modes (src/ui/modes.zig). Each holds a raw
    /// pane pointer that `dropPaneRefs` clears on pane close.
    search: modes_mod.Search = .{},
    hints: modes_mod.Hints = .{},
    copymode: modes_mod.CopyMode = .{},
    /// Resolved custom keybinding table. Built from
    /// `Config.keybinds` overlaid on `input.default_bindings`, sorted
    /// for first-match dispatch in `onKeyPressed`. Re-resolved on
    /// every `applyConfigChange`.
    bindings: std.ArrayList(@import("input.zig").Binding) = .empty,

    /// CSS provider for the per-pane titlebar colour classes
    /// (sketerm-titlebar-active / -inactive). Loaded lazily on first
    /// applyConfigChange or initial show; regenerated whenever
    /// title_*_* colours change.
    titlebar_css: ?*c.GtkCssProvider = null,

    /// Sub-notch accumulator for tab-bar scroll → tab switch.
    /// Touchpads emit many small dy events per gesture; we sum them
    /// and only flip a tab once |accum| crosses 1.0.
    tab_scroll_accum: f64 = 0,
    /// Pending delayed tab-acknowledge (tabchrome.zig).
    tab_ack: tabchrome_mod.TabAck = .{},
    /// Most recent page created via appendOrInsertTab — the tab
    /// overview's create-tab callback returns it.
    last_created_page: ?*c.AdwTabPage = null,
    /// The currently-selected page, tracked so a selection change can anchor
    /// the silence countdown on the tab being LEFT (the inactive-warning
    /// measures quiet from when you walk away). null before the first select.
    selected_page_now: ?*c.AdwTabPage = null,
    /// Broadcast typing mode. Off = each pane gets its own keystrokes
    /// (default). Group = fan out to every pane sharing the source's
    /// `group` name. All = fan out to every pane in this window.
    groupsend: GroupSend = .off,
    /// The page that has the whole screen (webfull.zig).
    page_full: @import("webfull.zig").State = .{},
    /// Recently-closed tab ring (winlayout.zig).
    closed: winlayout_mod.ClosedTabs = .{},

    /// The config's symbol maps in the atlas's own type, rebuilt once
    /// per config generation (`winconfig.rebuildSymbolSpecs`). Panes
    /// borrow this slice, so nothing else may reallocate it.
    symbol_specs: std.ArrayList(@import("../render/atlas.zig").Atlas.SymbolMapSpec) = .empty,

    /// The remote-control socket belongs to the process: whichever window
    /// is there answers (`any`), from the first one's start to the end.
    pub var control: ?*ipc_server.Server = null;

    /// The window `--toggle` shows and hides, and the only one the
    /// `quake_*` settings place: the first of the process. No other takes
    /// that over when it closes; the next toggle makes a new one.
    pub var dropdown: ?*Window = null;

    /// $SKETERM_SOCKET of what this process starts.
    pub fn controlPath() []const u8 {
        return if (control) |server| server.path else "";
    }

    /// A window that stays, the one used last first; a web popup only when
    /// there is no other. Null when only windows of another kind are left
    /// (a cast being played).
    pub fn any() ?*Window {
        return other(null) orelse live(null, true);
    }

    /// Like `any`, but not `self`, and never a popup.
    pub fn other(self: ?*Window) ?*Window {
        return live(self, false);
    }

    fn live(besides: ?*Window, popups: bool) ?*Window {
        const app = c.g_application_get_default() orelse return null;
        var node = c.gtk_application_get_windows(@ptrCast(@alignCast(app)));
        while (node != null) : (node = node.*.next) {
            const win = remotectl.windowFromGtk(@ptrCast(@alignCast(node.*.data))) orelse continue;
            if (win != besides and !win.destroying and (popups or !win.popup_window)) return win;
        }
        return null;
    }

    pub fn init(allocator: std.mem.Allocator, app: ?*c.GtkApplication) !*Window {
        return initWithConfig(allocator, app, null, true);
    }

    /// Declare this PROCESS the dedicated file manager (`sketerm
    /// files`). Call before the first window; see `files_identity`.
    pub fn setFilesIdentity() void {
        files_identity = true;
    }

    /// Declare this PROCESS the dedicated browser (`sketerm web`).
    /// Call before the first window; see `web_identity`.
    pub fn setWebIdentity() void {
        web_identity = true;
    }

    /// True when this process IS the file manager (`sketerm files`).
    /// Read by the browser chrome for defaults that only make sense
    /// for a dedicated file manager (the places sidebar starts open).
    pub fn filesIdentity() bool {
        return files_identity;
    }

    /// True when this process IS the dedicated browser (`sketerm
    /// web`). Like the files identity, the per-pane titlebar is
    /// suppressed here: the URL toolbar already names the pane.
    pub fn webIdentity() bool {
        return web_identity;
    }

    /// Which of the applications this process is, for the catalogue of
    /// commands its windows offer.
    pub fn application() @import("commandcat.zig").App {
        return if (files_identity) .files else if (web_identity) .web else .terminal;
    }

    pub fn initWithConfig(
        allocator: std.mem.Allocator,
        app: ?*c.GtkApplication,
        config_override: ?Config,
        is_dropdown: bool,
    ) !*Window {
        const self = try allocator.create(Window);
        errdefer allocator.destroy(self);

        const app_window = c.adw_application_window_new(app);
        c.gtk_window_set_title(@ptrCast(app_window), "sketerm");
        // refreshWindowTitle re-applies once groupsend / etc. settle.
        c.gtk_window_set_default_size(@ptrCast(app_window), 1000, 700);

        // Adw toolbar layout — gives us a header bar (= draggable
        // title region) on top, the tab bar under that, and the tab
        // view as the main content. Without the header bar there's
        // no drag handle for the window.
        const toolbar_view = c.adw_toolbar_view_new();
        const header_bar = c.adw_header_bar_new();
        const tab_view_w = c.adw_tab_view_new();
        // Custom tab strip in place of AdwTabBar — we own the rendering
        // (activity glow). AdwTabView still owns the page model.
        const tabbar = try tabbar_mod.TabBar.create(allocator, @ptrCast(tab_view_w));
        const tab_bar_w = tabbar.root;
        c.gtk_widget_set_vexpand(@ptrCast(@alignCast(tab_view_w)), 1);

        // "+" button in the header bar to create a new tab even when
        // there are no panes left to right-click on.
        const new_tab_btn = c.gtk_button_new_from_icon_name("list-add-symbolic");
        c.gtk_widget_set_tooltip_text(new_tab_btn, if (files_identity or web_identity) "New Tab (Ctrl+T)" else "New Tab (Ctrl+Shift+T)");
        c.gtk_actionable_set_action_name(@ptrCast(new_tab_btn), "win.new-tab");
        c.adw_header_bar_pack_start(@ptrCast(header_bar), new_tab_btn);

        c.adw_toolbar_view_add_top_bar(@ptrCast(toolbar_view), header_bar);
        // Files mode gets a classic menubar (Nemo-style) between the
        // header and the tab strip. `self` is only STORED by the
        // buttons here; nothing dereferences it until a menu opens.
        if (files_identity)
            c.adw_toolbar_view_add_top_bar(@ptrCast(toolbar_view), @import("browser/menubar.zig").build(allocator, self, @ptrCast(app_window)));
        c.adw_toolbar_view_add_top_bar(@ptrCast(toolbar_view), @ptrCast(@alignCast(tab_bar_w)));
        // Toast overlay wraps the tab area so transient notices (file
        // upload finished / failed) float over the terminal grid.
        const toast_overlay = c.adw_toast_overlay_new();
        c.gtk_widget_set_vexpand(toast_overlay, 1);
        c.gtk_widget_set_hexpand(toast_overlay, 1);
        c.adw_toast_overlay_set_child(@ptrCast(@alignCast(toast_overlay)), @ptrCast(@alignCast(tab_view_w)));
        // Content splitter: the (initially absent/hidden) tree-style
        // tab sidebar becomes the start child after `self` is
        // initialized. A GtkPaned rather than a box so the sidebar is
        // draggable; with no start child it lays out exactly like the
        // box did, and a hidden start child draws no handle either.
        const content_box = c.gtk_paned_new(c.GTK_ORIENTATION_HORIZONTAL);
        c.gtk_widget_add_css_class(content_box, "sketerm-tst-paned");
        c.gtk_paned_set_end_child(@ptrCast(content_box), toast_overlay);
        // The tab area absorbs window resizes; the sidebar keeps the
        // width the user gave it (the file-browser places-sidebar rule).
        c.gtk_paned_set_resize_end_child(@ptrCast(content_box), 1);
        c.gtk_paned_set_shrink_end_child(@ptrCast(content_box), 0);
        c.adw_toolbar_view_set_content(@ptrCast(toolbar_view), content_box);

        // Scrollback search bar — bottom of the window. Hidden by
        // default; revealed by Ctrl+F (search_open shortcut).
        const search_bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
        c.gtk_widget_set_margin_start(search_bar, 8);
        c.gtk_widget_set_margin_end(search_bar, 8);
        c.gtk_widget_set_margin_top(search_bar, 4);
        c.gtk_widget_set_margin_bottom(search_bar, 4);
        c.gtk_widget_set_visible(search_bar, 0);
        const search_entry = c.gtk_search_entry_new();
        c.gtk_widget_set_hexpand(search_entry, 1);
        const search_label = c.gtk_label_new("");
        const prev_btn = c.gtk_button_new_from_icon_name("go-up-symbolic");
        c.gtk_widget_set_tooltip_text(prev_btn, "Previous match (Shift+Enter)");
        const next_btn = c.gtk_button_new_from_icon_name("go-down-symbolic");
        c.gtk_widget_set_tooltip_text(next_btn, "Next match (Enter)");
        const close_btn = c.gtk_button_new_from_icon_name("window-close-symbolic");
        c.gtk_widget_set_tooltip_text(close_btn, "Close search (Esc)");
        c.gtk_box_append(@ptrCast(search_bar), search_entry);
        c.gtk_box_append(@ptrCast(search_bar), search_label);
        c.gtk_box_append(@ptrCast(search_bar), prev_btn);
        c.gtk_box_append(@ptrCast(search_bar), next_btn);
        c.gtk_box_append(@ptrCast(search_bar), close_btn);
        c.adw_toolbar_view_add_bottom_bar(@ptrCast(toolbar_view), search_bar);

        // Tab overview: a grid of live thumbnails of every tab's pane
        // (AdwTabOverview snapshots each page child on open — the GL
        // panes render via the same paintable path as screenshots).
        // Wraps the whole toolbar view; a tab-count button in the
        // header toggles it, and its "+" creates a tab.
        const overview = taboverview.create(toolbar_view.?);
        // A new tab is a folder in the file manager, and the folder tabs
        // are the browser's: they are not among these pages.
        c.adw_tab_overview_set_enable_new_tab(@ptrCast(overview), @intFromBool(!files_identity));
        _ = c.g_signal_connect_data(overview, "create-tab", @ptrCast(&onOverviewCreateTab), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(overview, "notify::open", @ptrCast(&onOverviewOpen), null, null, c.G_CONNECT_DEFAULT);
        const tab_btn = c.adw_tab_button_new();
        c.adw_tab_button_set_view(@ptrCast(tab_btn), @ptrCast(tab_view_w));
        c.gtk_widget_set_tooltip_text(tab_btn, "Tab Overview");
        _ = c.g_signal_connect_data(tab_btn, "clicked", @ptrCast(&onTabButton), overview, null, c.G_CONNECT_DEFAULT);
        // AdwHeaderBar spaces packed children against each other but
        // not against the window edge; without CSD window controls the
        // last pack_end child sits flush right. 6 px mirrors the pane
        // titlebar's margin convention.
        // The hamburger is the END-MOST item on every sketerm toolbar,
        // so it takes over the flush-right margin and the overview
        // button packs after it (pack_end fills right-to-left). The
        // files identity has a menubar plus the browser view's own
        // hamburger, and the web identity has the web face's — a
        // second one in the headerbar there would be two primary
        // menus in one window.
        if (!files_identity and !web_identity) {
            const burger = @import("winmenu.zig").button(self, @ptrCast(@alignCast(app_window)));
            c.gtk_widget_set_margin_end(burger, 6);
            c.adw_header_bar_pack_end(@ptrCast(header_bar), burger);
        } else {
            c.gtk_widget_set_margin_end(tab_btn, 6);
        }
        c.adw_header_bar_pack_end(@ptrCast(header_bar), tab_btn);
        c.adw_application_window_set_content(@ptrCast(app_window), @ptrCast(@alignCast(overview)));

        // Double-click on the tab bar → rename the selected tab.
        // AdwTabBar handles single-click selection internally, so
        // by the time n_press == 2 fires, the tab is already current.
        const tabbar_dblclk = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(tabbar_dblclk), 1);
        _ = c.g_signal_connect_data(
            tabbar_dblclk,
            "pressed",
            @ptrCast(&tabchrome_mod.onTabBarPressed),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        c.gtk_widget_add_controller(@ptrCast(@alignCast(tab_bar_w)), @ptrCast(tabbar_dblclk));

        // Scroll on the tab bar → switch tabs (Firefox / GNOME-Terminal
        // convention). dy<0 = scroll up = previous, dy>0 = scroll down
        // = next. Uses an `accum` field so a touchpad's many small
        // delta events still snap to one tab change per "notch"-ish.
        const tabbar_scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        // CAPTURE phase: AdwTabBar uses scroll internally to pan its
        // tab strip when tabs overflow; with the default BUBBLE phase
        // we'd never see the event. CAPTURE fires before children, so
        // we get first dibs and return TRUE to stop further handling.
        c.gtk_event_controller_set_propagation_phase(
            @ptrCast(tabbar_scroll),
            c.GTK_PHASE_CAPTURE,
        );
        _ = c.g_signal_connect_data(
            tabbar_scroll,
            "scroll",
            @ptrCast(&tabchrome_mod.onTabBarScroll),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        c.gtk_widget_add_controller(@ptrCast(@alignCast(tab_bar_w)), @ptrCast(tabbar_scroll));

        self.* = .{
            .app_window = app_window,
            .tab_view = @ptrCast(tab_view_w),
            .tab_bar = @ptrCast(@alignCast(tab_bar_w)),
            .tabbar = tabbar,
            .header_bar = header_bar,
            .new_tab_btn = new_tab_btn,
            .tab_btn = tab_btn,
            .toolbar_view = @ptrCast(@alignCast(toolbar_view)),
            .toast_overlay = @ptrCast(@alignCast(toast_overlay)),
            .tab_forest = TabForest.init(allocator),
            .content_box = @ptrCast(@alignCast(content_box)),
            .allocator = allocator,
            .config = if (config_override) |co| co else Config.load(allocator),
            .id = next_window_id,
            .title_base = if (files_identity) FILES_TITLE else if (web_identity) WEB_TITLE else "sketerm",
            .search = .{ .bar = search_bar, .entry = search_entry, .label = search_label },
        };
        next_window_id += 1;

        // Forwarded-app video codecs every mux hello offers (app-level,
        // module-level in mux/client.zig; set before any pane connects).
        @import("../mux/client.zig").video_preference = self.config.app_video_codec;
        // This process renders forwarded apps: its hellos say it answers
        // the daemon's host-paste requests (wlapp.zig).
        @import("../mux/client.zig").app_viewer = true;

        winconfig_mod.applyWebConfig(&self.config);
        // Permission answers outlive the face that made them: the
        // daemon web store is where they go.
        @import("webface.zig").installStoreSiteSink(allocator);
        // IM strategy is an app-level key; every face reads it at
        // construction time (imhost.resolve).
        @import("imhost.zig").setPreference(switch (self.config.input_method) {
            .auto => .auto,
            .simple => .simple,
            .multi => .multi,
        });

        // The file-manager identity dresses EVERY window it owns. The
        // icon name matters on X11 (_NET_WM_ICON); on Wayland the icon
        // follows the app id / prgname main.zig sets, which is why files
        // mode is its own GApplication rather than a window flag.
        c.gtk_window_set_icon_name(@ptrCast(app_window), if (files_identity)
            FILES_ICON
        else if (web_identity)
            WEB_ICON
        else
            TERMINAL_ICON);
        if (files_identity) {
            c.gtk_window_set_title(@ptrCast(app_window), FILES_TITLE);
        } else if (web_identity) {
            c.gtk_window_set_title(@ptrCast(app_window), WEB_TITLE);
        }

        // Make this Zig Window reachable from its GtkWindow, so any
        // window can be found by walking gtk_application_get_windows
        // (cross-window pane resolution for IPC / `sketerm mux`).
        c.g_object_set_data(@ptrCast(@alignCast(app_window)), remotectl_mod.WINDOW_QDATA, @ptrCast(self));

        // Drag-a-tab-out-of-the-strip → new window.
        self.tabbar.detach_ctx = @ptrCast(self);
        self.tabbar.on_detach = onTabDetach;
        self.tabbar.transfer_ctx = @ptrCast(self);
        self.tabbar.on_transfer = onTabTransfer;
        // Right-click-a-tab → context menu.
        self.tabbar.context_ctx = @ptrCast(self);
        self.tabbar.on_context = tabchrome_mod.onTabContextMenu;
        // A relabelled selected tab re-renders the window title.
        self.tabbar.title_ctx = @ptrCast(self);
        self.tabbar.on_title = termsinks_mod.onTabTitleChanged;
        // Let the tab effects read this window's live config (gates,
        // thresholds). The Config value is embedded in Window, so its
        // address is stable across applyConfigChange.
        self.tabbar.config = &self.config;

        // Honor the configured GTK theme (libadwaita otherwise ignores
        // it) so the user's tab styling applies to our real `tab` nodes.
        tabbar_mod.loadTheme(self.tabbar, self.config.gtk_theme);

        if (web_identity) {
            const tab_keys = c.gtk_event_controller_key_new();
            c.gtk_event_controller_set_propagation_phase(tab_keys, c.GTK_PHASE_CAPTURE);
            _ = c.g_signal_connect_data(tab_keys, "key-pressed", @ptrCast(&wintabforest.onTabKey), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
            c.gtk_widget_add_controller(app_window, tab_keys);
        }

        self.refreshTabRow();
        if (files_identity or web_identity) _ = c.g_signal_connect_data(tab_view_w, "notify::n-pages", @ptrCast(&onPageCount), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        // Which daemon holds history/bookmarks (empty = resolve at
        // connect time). Set before any face can issue a store request.
        @import("webstore.zig").setStoreSocket(self.config.web_store_socket);

        // Filter-list subscriptions. Published to each helper as it
        // becomes ready (see webface.publishFilterSubs); the helper
        // fetches, because the daemon has no TLS and the GUI must not
        // block its main loop on a download.
        @import("webface.zig").setFilterSubscriptions(allocator, self.config.filter_lists.items, self.config.filter_update_hours);

        // Pull the stored browser containers in before anything can
        // restore a web pane: a face bound to a container holds its view
        // back until the registry has landed. Idempotent.
        //
        // This MUST come after setStoreSocket, not before `self.config`
        // exists: kicking it first sent container_list to whatever
        // daemon was default, and the socket then moving underneath it
        // killed the in-flight request — whose failure path opened the
        // gate with an EMPTY registry, so for the rest of the session
        // the manager listed nothing, every per-site rule was inert, and
        // a restored container tab silently loaded in the shared jar.
        @import("webface.zig").loadContainers(allocator);

        // Tree-style tabs: the strip hides pages inside a collapsed
        // subtree; the vertical sidebar renders the tree itself.
        self.tabbar.hidden_ctx = @ptrCast(self);
        self.tabbar.is_hidden = tabForestHiddenHook;
        if (tabsidebar_mod.Sidebar.create(allocator, self)) |sb| {
            self.tab_sidebar = sb;
            c.gtk_paned_set_start_child(@ptrCast(content_box), sb.root);
            c.gtk_paned_set_resize_start_child(@ptrCast(content_box), 0);
            c.gtk_paned_set_shrink_start_child(@ptrCast(content_box), 0);
            c.gtk_paned_set_position(@ptrCast(content_box), self.config.tab_sidebar_width);
            _ = c.g_signal_connect_data(
                content_box,
                "notify::position",
                @ptrCast(&onSidebarPosition),
                @ptrCast(self),
                null,
                c.G_CONNECT_DEFAULT,
            );
            c.gtk_widget_set_visible(sb.root, @intFromBool(self.config.show_tab_sidebar));
        } else |err| {
            std.debug.print("sketerm: tab sidebar init failed: {s}\n", .{@errorName(err)});
        }

        // Search wiring.
        _ = c.g_signal_connect_data(search_entry, "search-changed", @ptrCast(&modes_mod.onSearchChanged), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(search_entry, "activate", @ptrCast(&modes_mod.onSearchActivate), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(search_entry, "stop-search", @ptrCast(&modes_mod.onSearchStop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(prev_btn, "clicked", @ptrCast(&modes_mod.onSearchPrev), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(next_btn, "clicked", @ptrCast(&modes_mod.onSearchNext), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(close_btn, "clicked", @ptrCast(&modes_mod.onSearchClose), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        // Shift+Enter on the entry → previous (entry "activate" only
        // fires plain Enter; intercept via a key-controller).
        const search_keys = c.gtk_event_controller_key_new();
        _ = c.g_signal_connect_data(search_keys, "key-pressed", @ptrCast(&modes_mod.onSearchKeyPressed), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(search_entry, @ptrCast(search_keys));
        palette_mod.addKey(self);

        // When a tab is removed (close button, Ctrl+Shift+W, etc),
        // tear down the Pane + Terminal Zig-side state. AdwTabView
        // emits "page-detached" after the page is gone.
        _ = c.g_signal_connect_data(
            tab_view_w,
            "page-detached",
            @ptrCast(&onPageDetached),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        // The WebExtension mirror models GTK focus, not merely mapped
        // widgets: one focused window and one focused pane/page in it.
        _ = c.g_signal_connect_data(
            app_window,
            "notify::is-active",
            @ptrCast(&onWebextFocusChanged),
            null,
            null,
            c.G_CONNECT_DEFAULT,
        );
        _ = c.g_signal_connect_data(
            app_window,
            "notify::focus-widget",
            @ptrCast(&onWebextFocusChanged),
            null,
            null,
            c.G_CONNECT_DEFAULT,
        );
        // The window title names the focused pane, and the tab remembers
        // it. `notify::focus-widget` fires for every focus move, including
        // ones the window is not active for (IPC and MCP focus), which a
        // pane's focus-enter does not.
        _ = c.g_signal_connect_data(
            app_window,
            "notify::focus-widget",
            @ptrCast(&onFocusWidget),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Detachable tabs: dragging a tab out of the tab bar asks for
        // a window to drop it into; we spawn a fresh (secondary)
        // Window and hand back its tab view.
        _ = c.g_signal_connect_data(
            tab_view_w,
            "create-window",
            @ptrCast(&onCreateWindow),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Counterpart of page-detached for cross-window transfers:
        // adopt the panes living in the attached page (move them out
        // of the source Window's bookkeeping into ours).
        _ = c.g_signal_connect_data(
            tab_view_w,
            "page-attached",
            @ptrCast(&onPageAttached),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Tab ORDER changes shift every `{{ INDEX }}` after the moved
        // tab, so re-render the labels. Connected after the attach /
        // detach handlers above so the pane bookkeeping is already
        // settled by the time we walk it; a no-op unless a template
        // actually mentions the index.
        for ([_][*:0]const u8{ "page-reordered", "page-attached", "page-detached" }) |sig| {
            _ = c.g_signal_connect_data(
                tab_view_w,
                sig,
                @ptrCast(&onPageOrderChanged),
                @ptrCast(self),
                null,
                c.G_CONNECT_AFTER,
            );
        }

        // Confirm-on-close gate. AdwTabView emits "close-page" before
        // detaching; returning TRUE = "I'll handle it asynchronously",
        // then we MUST call adw_tab_view_close_page_finish(view, page,
        // accept) once the user has decided. Returning FALSE on some
        // branches and TRUE on others races — always TRUE.
        _ = c.g_signal_connect_data(
            tab_view_w,
            "close-page",
            @ptrCast(&onClosePage),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Window-level close-request gate. Same idea: when there are
        // multiple panes/tabs, prompt before letting the toplevel die.
        _ = c.g_signal_connect_data(
            app_window,
            "close-request",
            @ptrCast(&onWindowCloseRequest),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Multi-window lifecycle: a window frees its Zig state, and the last
        // one ends the program
        // once the GTK destroy chain has unwound.
        _ = c.g_signal_connect_data(
            app_window,
            "destroy",
            @ptrCast(&onWindowDestroyed),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Window-level "new-tab" GAction so the header-bar "+" button
        // works without a focused pane.
        const new_tab_action = c.g_simple_action_new("new-tab", null);
        _ = c.g_signal_connect_data(
            new_tab_action,
            "activate",
            @ptrCast(&onNewTabAction),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        c.g_action_map_add_action(@ptrCast(@alignCast(app_window)), @ptrCast(new_tab_action));
        c.g_object_unref(new_tab_action);

        // App-scoped action for desktop-notification activation (GIO
        // requires "app." actions on GNotifications). Target (uu) =
        // (slot token, button number; 0 = the notification body).
        // Registered ONCE for the application's lifetime with no window
        // as user-data: the handler resolves the token across every
        // window (`remotectl.liveNotifySlotAnyWindow`), so there is no
        // owner to hand it off from when a window dies.
        if (app) |a| {
            if (c.g_action_map_lookup_action(@ptrCast(a), "notify-act") == null) {
                const vt = c.g_variant_type_new("(uu)");
                defer c.g_variant_type_free(vt);
                const act = c.g_simple_action_new("notify-act", vt);
                _ = c.g_signal_connect_data(
                    act,
                    "activate",
                    @ptrCast(&termsinks_mod.onNotifyActivate),
                    null,
                    null,
                    c.G_CONNECT_DEFAULT,
                );
                c.g_action_map_add_action(@ptrCast(a), @ptrCast(act));
                c.g_object_unref(act);
            }
        }

        // Move keyboard focus to the newly selected tab's pane.
        _ = c.g_signal_connect_data(
            tab_view_w,
            "notify::selected-page",
            @ptrCast(&tabchrome_mod.onSelectedPageChanged),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Theme reactivity — when AdwStyleManager flips dark/light
        // (system-driven or user toggle), repaint every pane with
        // updated default colours (only when auto_theme is on).
        const sm = c.adw_style_manager_get_default();
        _ = c.g_signal_connect_data(
            @ptrCast(sm),
            "notify::dark",
            @ptrCast(&winconfig_mod.onThemeChanged),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        installThemeFlipHook();

        // Apply persisted tab_position. Init defaults to top via the
        // add_top_bar call earlier; only reposition on bottom.
        if (self.config.tab_position == .bottom) {
            self.setTabPosition(.bottom);
        }

        // Persisted search default + always-on-top advisory.
        self.search.force_cs = self.config.search_case_sensitive;
        self.setAlwaysOnTop(self.config.always_on_top);

        // Per-pane titlebar CSS — install once at startup. Pane init
        // adds the inactive class by default; refreshTitlebarCss
        // populates the colours.
        self.refreshTitlebarCss();

        // Resolve keybinds from defaults + Config overrides.
        self.refreshBindings();

        // Translate `symbol_map.*` into the atlas's own type. Must run
        // before the first pane: applyPaneConfig hands the pane a slice
        // of this list, and an empty one meant a configured symbol map
        // did nothing at all until the first config reload.
        winconfig_mod.rebuildSymbolSpecs(self);

        // Background image / gradient layer.
        self.refreshBgSource();

        // Custom post-process shader.
        self.refreshShaderSource();

        // Auto shell-integration script discovery.
        self.resolveShellIntegration();

        // Live config reload: watch the file this process reads.
        @import("configwatch.zig").install(self);

        // Ambient assistant activity: the chip at the end of the tab
        // bar and the registry watch behind it.
        self.assistants = @import("assistants.zig").Watcher.start(self);

        // Remote-control socket (sketerm cli). Failure is non-fatal:
        // the terminal works fine without scripting.
        if (control == null) {
            if (ipc_server.defaultSocketPath(allocator, files_identity)) |sock_path| {
                control = ipc_server.start(allocator, sock_path, ipcDispatchTrampoline) catch |err| blk: {
                    std.debug.print("sketerm: remote control disabled: {s}\n", .{@errorName(err)});
                    allocator.free(sock_path);
                    break :blk null;
                };
            } else |_| {}
        }

        // After the window is realized we have a GdkSurface and can
        // tell the compositor not to assume our content is opaque.
        // Without this, blending behind transparent areas may not
        // happen even if our framebuffer alpha is < 1.0.
        _ = c.g_signal_connect_data(
            app_window,
            "realize",
            @ptrCast(&onWindowRealized),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );

        // Quake placement replaces the 1000x700 default size, and
        // under layer-shell this is what turns the window into a layer
        // surface: it MUST run before the first map (nothing above
        // realizes the window).
        if (is_dropdown) {
            dropdown = self;
            self.applyQuakeGeometry();
        }

        return self;
    }

    pub fn deinit(self: *Window) void {
        self.beginDestroy();
        if (self.tab_ack.timer_id != 0 and c.getenv("SKETERM_VERIFY_WINDOW_TEARDOWN") != null) {
            std.debug.print("sketerm: a tab timer outlived the widgets of its window\n", .{});
            c.abort();
        }
        self.detachGlobalSignals();
        while (self.pending_page_detaches) |pending| {
            _ = c.g_source_remove(pending.source);
            resolvePageDetach(pending);
            releasePageDetach(pending);
        }
        // Teardown order matters. Steps:
        //
        // 0. Pane.severFaces on every pane while its Terminal is alive:
        //    face teardown calls back through the pane (titles, focus)
        //    and those callbacks read pane.terminal.
        // 1. Null every Terminal sink + user_ctx so any idle/deferred
        //    callback already queued on the main loop can't reach into
        //    a Pane via stale callback pointers — it sees the cleared
        //    sinks and produces no calls into Pane.
        // 2. Deinit terminals (removes fd watches and timers, detaches
        //    the daemon connections, frees parser + screen + pool).
        //    After this returns, no further terminal activity is
        //    possible against any of these terminals.
        // 3. Deinit panes (GL passes, atlas, IM context, arenas,
        //    GObject unrefs). Safe now that the terminal-side
        //    machinery is fully quiesced.
        //
        // Reversing #2 and #3 — the obvious order — would let a
        // late queued callback dispatch into a freed Pane.
        if (self.assistants) |watcher| {
            watcher.stop();
            self.assistants = null;
        }
        // Relay-origin cleanup may close panel tabs and therefore mutate the
        // pane/terminal arrays. Finish it before iterating those arrays for
        // terminal teardown.
        while (true) {
            var origin: ?*Terminal = null;
            for (self.terminals.items) |terminal| {
                if (terminal.on_panel_origin_close != null) {
                    origin = terminal;
                    break;
                }
            }
            const terminal = origin orelse break;
            terminal.closePanelOrigin();
        }
        for (self.panes.items) |p| {
            // Pane.deinit stops frame-clock callbacks. Suppress their
            // window-wide offload notification before freeing any pane,
            // because the remaining array entries otherwise include
            // panes already destroyed earlier in the loop below.
            p.sinks.on_continuous_frames = null;
            // Sever every face NOW, while each pane's Terminal is still
            // alive — the same order the tab-close sweep uses. Leaving it
            // to Pane.deinit's last-resort call ran face teardown (e.g.
            // clearFaceTitle -> tab-title refresh -> paneFacts reading
            // pane.terminal) after the terminals below were freed.
            p.severFaces();
        }
        @import("webwatch.zig").deinitWindow(self);
        for (self.terminals.items) |t| t.clearSinks();
        for (self.terminals.items) |t| t.deinit();
        for (self.panes.items) |p| p.deinit();
        if (self.file_transfer_service) |service| file_transfers.release(service, @ptrCast(self));
        if (self.web_download_dir) |d| self.allocator.free(d);
        self.panes.deinit(self.allocator);
        self.terminals.deinit(self.allocator);
        // Tabless app sessions: detach (apps are durable — they keep
        // running in the daemon like any other session).
        for (self.app_sessions.items) |as| {
            if (as.reap_idle_id != 0) _ = c.g_source_remove(as.reap_idle_id);
            as.terminal.clearSinks();
            as.terminal.deinit();
            self.allocator.destroy(as);
        }
        self.app_sessions.deinit(self.allocator);
        // In-flight async reattaches: mark canceled so their idle
        // callbacks drop results without touching the freed window
        // (each idle frees its own job).
        for (self.mux_restore_jobs.items) |job| job.canceled = true;
        self.mux_restore_jobs.deinit(self.allocator);
        for (self.zoom.hidden.items) |w| c.g_object_unref(w);
        self.zoom.hidden.deinit(self.allocator);
        for (self.notify_slots.items) |slot| self.allocator.free(slot.id);
        self.notify_slots.deinit(self.allocator);
        self.search.matches.deinit(self.allocator);
        @import("hints.zig").freeMatches(self.allocator, self.hints.matches);
        self.allocator.free(self.hints.matches);
        self.hints.overlay_buf.deinit(self.allocator);
        self.hints.collected.deinit(self.allocator);
        self.symbol_specs.deinit(self.allocator);
        self.bindings.deinit(self.allocator);
        self.closed.deinit(self.allocator);
        if (self.bg_source.pixels) |px| c.stbi_image_free(px);
        if (self.shader_source.src) |s| self.allocator.free(s);
        if (self.shader_source.dir) |d| self.allocator.free(d);
        self.shell_integration.deinit(self.allocator);
        self.tabbar.deinit();
        self.tab_forest.deinit();
        self.config.deinit();
        self.allocator.destroy(self);
    }

    /// The one place where a dying window stops what can still call into
    /// it, and writes a config save that is still pending. Its widgets go
    /// before the Window does, and the main loop turns in between: whatever
    /// holds this Window and touches `tab_view` or `app_window` ends here,
    /// not in `deinit`; what cannot be stopped asks `destroying`.
    fn beginDestroy(self: *Window) void {
        if (self.destroying) return;
        self.destroying = true;
        @import("machineswin.zig").windowGone(self);
        @import("webfull.zig").sever(self);
        self.tabbar.sever();
        tabchrome.cancelTabAck(self);
        // An app without a tab has only this window to show a panel in. This
        // also ends its watch on the daemon, so nothing more arrives for it.
        for (self.app_sessions.items) |as| as.terminal.closePanelOrigin();
        if (self.assistants) |watcher| watcher.sever();
        @import("prefs.zig").closeForWindow(@ptrCast(self));
        self.closeTools();
        if (self.tab_sidebar) |sb| sb.sever();
        self.tab_sidebar = null;
        const sidebar_flush = self.config_save.teardown();
        if (sidebar_flush.source != 0) _ = c.g_source_remove(sidebar_flush.source);
        if (sidebar_flush.persist) winconfig_mod.persistConfig(self);
        @import("configwatch.zig").uninstall(self);
    }

    /// The lists and managers opened from this window hold a pointer to it
    /// and go with it. A web popup is a window of its own and stays.
    fn closeTools(self: *Window) void {
        const toplevels = c.gtk_window_get_toplevels();
        var i: c.guint = 0;
        while (c.g_list_model_get_item(toplevels, i)) |item| {
            defer c.g_object_unref(item);
            const tool: *c.GtkWindow = @ptrCast(@alignCast(item));
            const mine = @intFromPtr(c.gtk_window_get_transient_for(tool)) == @intFromPtr(self.app_window);
            if (mine and remotectl.windowFromGtk(tool) == null) {
                c.gtk_window_destroy(tool);
                // It may have taken others along.
                i = 0;
            } else i += 1;
        }
    }

    pub fn destroyToplevel(self: *Window) void {
        self.beginDestroy();
        c.gtk_window_destroy(@ptrCast(self.app_window));
    }

    /// Drop every signal handler this Window installed on an object
    /// that OUTLIVES it — the `AdwStyleManager` singleton and the
    /// application's own action map. Both are process-global, so a
    /// handler left behind dispatches into freed memory the next time
    /// the desktop flips light/dark or a notification is activated.
    ///
    /// Mechanism 2 of CLAUDE.md's memory-ownership rules (disconnect at
    /// teardown, `G_SIGNAL_MATCH_DATA`), which is sound here because
    /// `deinit` is the single choke point every teardown path reaches:
    /// a secondary window's `onWindowDestroyed` -> `deferredWindowFree`
    /// idle, and `shutdownWindow` in `main.zig` for app shutdown.
    /// A `GDestroyNotify` (mechanism 1) is wrong for the same reason —
    /// the data must outlive the widgets, not die with them.
    fn detachGlobalSignals(self: *Window) void {
        _ = c.g_signal_handlers_disconnect_matched(
            @as(c.gpointer, @ptrCast(c.adw_style_manager_get_default())),
            c.G_SIGNAL_MATCH_DATA,
            0,
            0,
            null,
            null,
            @as(c.gpointer, @ptrCast(self)),
        );
    }

    // ── Tab chrome: split out to ui/tabchrome.zig ──
    const tabchrome = @import("tabchrome.zig");
    pub const scheduleTabAck = tabchrome.scheduleTabAck;
    pub const setTabColor = tabchrome.setTabColor;
    pub const setTabProgress = tabchrome.setTabProgress;
    pub const setTabCmdStatus = tabchrome.setTabCmdStatus;
    pub const updateTaskbarProgress = tabchrome.updateTaskbarProgress;
    pub const tabColorOf = tabchrome.tabColorOf;
    pub const parseHexRGB = tabchrome.parseHexRGB;
    const addTabMenuAction = tabchrome.addTabMenuAction;
    const addTabMenuToggle = tabchrome.addTabMenuToggle;
    const onTabMenuActionClicked = tabchrome.onTabMenuActionClicked;
    const onTabMenuToggled = tabchrome.onTabMenuToggled;
    const iconTexture64 = tabchrome.iconTexture64;
    const drawTabCmdDot = tabchrome.drawTabCmdDot;
    const chooseTabColor = tabchrome.chooseTabColor;
    const onTabColorChosen = tabchrome.onTabColorChosen;
    const pageStillOpen = tabchrome.pageStillOpen;

    // ── Terminal sink callbacks: split out to ui/termsinks.zig ──
    const termsinks = @import("termsinks.zig");

    // ── Config / profiles / shaders: split out to ui/winconfig.zig ──
    const winconfig = @import("winconfig.zig");
    pub const findProfile = winconfig.findProfile;
    pub const setPaneShaderParam = winconfig.setPaneShaderParam;
    pub const applyShaderPresetByName = winconfig.applyShaderPresetByName;
    pub const syncWindowGraphicsOffload = winconfig.syncWindowGraphicsOffload;
    pub const setShaderParam = winconfig.setShaderParam;
    pub const applyPaneConfigByName = winconfig.applyPaneConfigByName;
    pub const applyPaneConfig = winconfig.applyPaneConfig;
    pub const applyPaneMouseFlags = winconfig.applyPaneMouseFlags;
    pub const openProfilePicker = winconfig.openProfilePicker;
    pub const openApplyProfilePicker = winconfig.openApplyProfilePicker;
    pub const applyProfileToPane = winconfig.applyProfileToPane;
    pub const openShaderPresetPicker = winconfig.openShaderPresetPicker;
    /// winconfig's pane push, then the faces that keep their own
    /// resolved copies. Editor faces MUST re-read here: their settings
    /// came out of the config arena winconfig just freed.
    pub fn applyConfigChange(self: *Window, new_cfg: *const Config) void {
        self.applyConfigChangeOpts(new_cfg, .{});
    }
    pub fn applyConfigChangeOpts(self: *Window, new_cfg: *const Config, opts: winconfig.ApplyOpts) void {
        const quake_moved = quake.settingsChanged(&self.config, new_cfg);
        winconfig.applyConfigChangeOpts(self, new_cfg, opts);
        if (quake_moved) self.applyQuakeGeometry();
        for (self.panes.items) |p| {
            if (@import("editorview.zig").EditorView.fromPane(p)) |ev| ev.syncConfig();
        }
    }
    pub const refreshBindings = winconfig.refreshBindings;
    pub const scheduleConfigSave = winconfig.scheduleConfigSave;
    pub const reloadConfigFromDisk = winconfig.reloadConfigFromDisk;
    const pickPaneShader = winconfig.pickPaneShader;
    const shaderPresetDirZ = winconfig.shaderPresetDirZ;
    const repointShaderOverrides = winconfig.repointShaderOverrides;
    const clearPaneShader = winconfig.clearPaneShader;
    const resolvePalette = winconfig.resolvePalette;
    const presentPanePopover = winconfig.presentPanePopover;
    const addApplyProfileButtons = winconfig.addApplyProfileButtons;
    const resolveDefaultColors = winconfig.resolveDefaultColors;
    const resolveColorsFor = winconfig.resolveColorsFor;
    pub const openPrefs = winconfig.openPrefs;
    pub const openPrefsAt = winconfig.openPrefsAt;
    const persistConfig = winconfig.persistConfig;
    const refreshBgSource = winconfig.refreshBgSource;
    const refreshShaderSource = winconfig.refreshShaderSource;
    const refreshTitlebarCss = winconfig.refreshTitlebarCss;

    // ── Layout persistence: split out to ui/winlayout.zig ──
    const winlayout = @import("winlayout.zig");
    pub const newTabFromSpec = winlayout.newTabFromSpec;
    pub const tabSpec = winlayout.tabSpec;
    pub const restoreLastClosed = winlayout.restoreLastClosed;
    pub const loadLayoutFromPath = winlayout.loadLayoutFromPath;
    pub const collectLayout = winlayout.collectLayout;
    pub const restoreTabs = winlayout.restoreTabsWithTree;
    pub const saveLayoutAs = winlayout.saveLayoutAs;
    pub const loadLayoutAs = winlayout.loadLayoutAs;
    pub const duplicateCurrentTab = winlayout.duplicateCurrentTab;
    pub const saveDefaultLayout = winlayout.saveDefaultLayout;
    pub const loadDefaultLayoutIfPresent = winlayout.loadDefaultLayoutIfPresent;
    const restorePaneShader = winlayout.restorePaneShader;
    const buildTreeWidget = winlayout.buildTreeWidget;
    const captureClosedTab = winlayout.captureClosedTab;
    const loadLayoutSimple = winlayout.loadLayoutSimple;
    const collectTree = winlayout.collectTree;
    pub const paneSpec = winlayout.paneSpec;
    const modelTreeToLayout = winlayout.modelTreeToLayout;
    const verifyTreeModel = winlayout.verifyTreeModel;
    const verifyAllTabs = winlayout.verifyAllTabs;
    pub const verifyTabForest = winlayout.verifyTabForest;
    const widgetMatchesNode = winlayout.widgetMatchesNode;

    // ── Hints / search / copy mode: split out to ui/modes.zig ──
    const modes = @import("modes.zig");
    pub const openHints = modes.openHints;
    pub const exitHints = modes.exitHints;
    pub const openSearch = modes.openSearch;
    pub const closeSearch = modes.closeSearch;
    pub const openCopyMode = modes.openCopyMode;
    pub const exitCopyMode = modes.exitCopyMode;
    const refreshHintOverlay = modes.refreshHintOverlay;
    const activateHint = modes.activateHint;
    const openPathInEditor = modes.openPathInEditor;
    const updateSearch = modes.updateSearch;
    const refreshSearchLabel = modes.refreshSearchLabel;
    const applyCurrentMatch = modes.applyCurrentMatch;
    const nextMatch = modes.nextMatch;
    const prevMatch = modes.prevMatch;
    const handleCopyModeKey = modes.handleCopyModeKey;
    const copyModeToggleSel = modes.copyModeToggleSel;
    const copyModeMoveTo = modes.copyModeMoveTo;
    const WordDir = modes.WordDir;
    const copyModeWord = modes.copyModeWord;
    const copyModeYank = modes.copyModeYank;
    const copyModeRefresh = modes.copyModeRefresh;

    pub fn present(self: *Window) void {
        c.gtk_window_present(@ptrCast(self.app_window));
        // What follows is for the first time only, not for a quake
        // reveal or a restore.
        if (self.shown_once) return;
        self.shown_once = true;
        // A face that covered its terminal before the window was up has
        // the focus only until the first frame, when GTK moves it out of
        // the hidden terminal. Asked again now, it stays.
        if (self.selectedTabPane()) |pane| pane.focusFace();
        // First-run tour, once per user. Deferred to an idle so the
        // window is mapped before a dialog is attached to it.
        if (@import("welcome.zig").shouldShow())
            _ = c.g_idle_add(@ptrCast(&welcomeIdle), @ptrCast(self));
    }

    /// Open the welcome tour on demand, independent of first-run state.
    pub fn openWelcome(self: *Window) void {
        @import("welcome.zig").open(self);
    }

    // ── Quake mode: winquake.zig ─────────────────────────────────
    const winquake = @import("winquake.zig");
    pub const toggleQuake = winquake.toggleQuake;
    pub const applyQuakeGeometry = winquake.applyQuakeGeometry;

    /// Spawn a new shell pane and add it as a tab.
    /// If title == null, a "Tab N" default is used.
    pub fn newShellTab(self: *Window, title_opt: ?[*:0]const u8) !void {
        return self.newShellTabWithProfile(title_opt, null);
    }

    // ── Face tabs and splits: winfaces.zig ─────────────────────────
    const winfaces = @import("winfaces.zig");
    pub const newBrowserTab = winfaces.newBrowserTab;
    pub const newBrowserTabFrom = winfaces.newBrowserTabFrom;
    pub const newBrowserTabFromReveal = winfaces.newBrowserTabFromReveal;
    pub const newBrowserTabOn = winfaces.newBrowserTabOn;
    pub const openFolders = winfaces.openFolders;
    pub const newWebTab = winfaces.newWebTab;
    pub const newWebTabAt = winfaces.newWebTabAt;
    pub const newSavedWebTab = winfaces.newSavedWebTab;
    pub const newWebTabInContainer = winfaces.newWebTabInContainer;
    pub const newIncognitoWebTab = winfaces.newIncognitoWebTab;
    pub const newTorWebTab = winfaces.newTorWebTab;
    pub const openWebTabs = winfaces.openWebTabs;
    pub const openWebWindow = winfaces.openWebWindow;
    pub const openWebLinks = winfaces.openWebLinks;
    pub const newWebSplit = winfaces.newWebSplit;
    pub const newWebSplitOn = winfaces.newWebSplitOn;
    pub const discardBackgroundWebTabs = winfaces.discardBackgroundWebTabs;
    pub const webFaceAction = winfaces.webFaceAction;
    pub const openDevToolsSplit = winfaces.openDevToolsSplit;
    pub const newEditorTab = winfaces.newEditorTab;
    pub const newEditorTabAt = winfaces.newEditorTabAt;
    pub const newEditorSplit = winfaces.newEditorSplit;
    pub const openEditorOn = winfaces.openEditorOn;
    pub const closeToll = winfaces.closeToll;
    pub const paneDirtyCount = winfaces.paneDirtyCount;
    pub const openBrowserHere = winfaces.openBrowserHere;
    pub const newBrowserSplit = winfaces.newBrowserSplit;
    pub const folderTabAction = winfaces.folderTabAction;
    pub const transferService = winfaces.transferService;
    pub const installBrowserHooks = winfaces.installBrowserHooks;

    pub fn newShellTabWithProfile(self: *Window, title_opt: ?[*:0]const u8, profile_name: ?[]const u8) !void {
        _ = try self.spawnShellTab(title_opt, profile_name);
    }

    /// The user's "New Tab" command (header and sidebar "+", the
    /// `new_tab` keybind). A tab holds what the application is for: a
    /// folder in the file manager, a page in the browser and where one
    /// owns the sidebar, else a terminal.
    pub fn newTabCommand(self: *Window) !void {
        if (self.folderTabAction(.new_tab) or self.newTabInBrowser()) return;
        if (web_identity) return self.newWebTabAt(null);
        try self.newTerminalTab();
    }

    /// A user-requested shell tab, split left/right when `new_tab_split` is set.
    fn newTerminalTab(self: *Window) !void {
        const pane = try self.spawnShellTab(null, null);
        if (self.config.new_tab_split)
            try self.splitPane(pane, @intCast(c.GTK_ORIENTATION_HORIZONTAL));
    }

    /// @return the tab's only pane.
    fn spawnShellTab(self: *Window, title_opt: ?[*:0]const u8, profile_name: ?[]const u8) !*Pane {
        var num_buf: [32]u8 = undefined;
        const title = if (title_opt) |t| t else blk: {
            self.tab_counter += 1;
            const slice = std.fmt.bufPrintSentinel(&num_buf, "Tab {d}", .{self.tab_counter}, 0) catch "shell";
            break :blk @as([*:0]const u8, slice.ptr);
        };
        // Inherit the focused pane's last-reported cwd (OSC 7) so a
        // new tab starts in the same directory — matches gnome-terminal /
        // kitty / wezterm convention. Falls back to inherited cwd
        // when no focused pane has reported one.
        const cwd = self.focusedPaneCwd();
        return self.addTabWithProfile(title, cwd, profile_name);
    }

    /// Spawn a tab via spawnShellPaneOpts (which honours the profile)
    /// and wrap it in an AdwTabPage. Used by newShellTabWithProfile
    /// and the right-click "as <profile>…" menu items.
    pub fn addTabWithProfile(
        self: *Window,
        title_z: [*:0]const u8,
        cwd: ?[]const u8,
        profile_name: ?[]const u8,
    ) !*Pane {
        const pane = try self.spawnShellPaneOpts(cwd, profile_name);
        // spawnShellPaneOpts already appended to self.panes / .terminals.
        // Wrap pane.widget() in a Box so layout reparenting on splits
        // matches the addTabInternal path.
        const wrapper = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        c.gtk_widget_set_hexpand(wrapper, 1);
        c.gtk_widget_set_vexpand(wrapper, 1);
        c.gtk_box_append(@ptrCast(wrapper), pane.widget());

        const page = self.appendOrInsertTab(wrapper, .{ .leaf = pane }, false);
        c.adw_tab_page_set_title(page, title_z);
        c.adw_tab_page_set_tooltip(page, title_z);
        return pane;
    }

    /// Host-qualified browser location for `pane`: its last-reported
    /// cwd (OSC 7) on the host its session actually runs on. A remote
    /// pane's cwd is a path on THAT host, so passing the bare path to a
    /// browser face would open a local directory that usually does not
    /// exist. Writes into `buf`; null when the pane reported no cwd.
    pub fn paneBrowserSpec(pane: *Pane, buf: []u8) ?[]const u8 {
        const raw: ?[]const u8 = if (pane.terminal.remote) |r| r.host else null;
        const host = @import("../filebrowser/paths.zig").browserHost(raw);
        return files_entry.startSpec(buf, host, pane.terminal.cwd);
    }

    /// "Open in Sketerm Files": hand the focused pane's host-qualified
    /// location to the SEPARATE file-manager application by spawning
    /// our own executable as `sketerm files <spec>`. GApplication
    /// uniqueness forwards a second invocation into an already-running
    /// files instance, which shows the folder in the window it has
    /// open, or with `new_window` in another one. The
    /// child inherits this process's environment (an isolated test rig
    /// keeps its own XDG dirs / app id); without G_SPAWN_DO_NOT_REAP_CHILD
    /// GLib reaps the child itself, so no zombie and nothing for us to
    /// waitpid.
    fn openInFilesApp(self: *Window, new_window: bool) void {
        var spec_buf: [@import("browser.zig").SPEC_BUF_LEN]u8 = undefined;
        const spec: ?[]const u8 = if (self.focusedPane()) |p|
            paneBrowserSpec(p, &spec_buf)
        else
            null;

        // Connection-ticket brokering: when the focused pane's session
        // runs on a host we reach over UDP, pre-mint a ticket over
        // that live connection and hand it to the files process via
        // env — it then dials the daemon directly, no ssh bootstrap.
        // The spawn is deferred by one daemon round trip (bounded 3s);
        // any failure degrades to the plain spawn.
        if (spec != null) blk: {
            const pane = self.focusedPane() orelse break :blk;
            const remote = pane.terminal.remote orelse break :blk;
            // Gate on the ORIGINAL spec: browserHost strips `ssh:`/`udp:`
            // for connection sharing, so it cannot answer "may this
            // transport ride a ticket".
            if (!@import("../mux/client.zig").udpTicketEligible(remote.host orelse "")) break :blk;
            const bare = @import("../filebrowser/paths.zig").browserHost(remote.host) orelse break :blk;
            const launch = FilesLaunch.create(self.allocator, spec.?, bare, new_window) catch break :blk;
            if (self.mintUdpTicket(bare, @ptrCast(launch), onFilesLaunchTicket)) return;
            launch.destroy();
        }

        if (!spawnFilesProcess(spec, new_window, .{})) {
            showToast(self, "Sketerm Files: launch failed");
        }
    }

    /// Deferred `openInFilesApp` spawn: self-contained (the Window may
    /// have closed during the mint round trip, so nothing here may
    /// touch it — a launch failure logs instead of toasting).
    const FilesLaunch = struct {
        allocator: std.mem.Allocator,
        spec: []u8,
        host: []u8,
        new_window: bool,
        /// Asked for at the click, which is over when the ticket is there.
        token: ?[*:0]u8,

        fn create(allocator: std.mem.Allocator, spec: []const u8, host: []const u8, new_window: bool) !*FilesLaunch {
            const self = try allocator.create(FilesLaunch);
            errdefer allocator.destroy(self);
            const own_spec = try allocator.dupe(u8, spec);
            errdefer allocator.free(own_spec);
            self.* = .{
                .allocator = allocator,
                .spec = own_spec,
                .host = try allocator.dupe(u8, host),
                .new_window = new_window,
                .token = siblingapp.activationToken(),
            };
            return self;
        }

        fn destroy(self: *FilesLaunch) void {
            if (self.token) |token| c.g_free(token);
            self.allocator.free(self.spec);
            self.allocator.free(self.host);
            self.allocator.destroy(self);
        }
    };

    fn onFilesLaunchTicket(ctx: ?*anyopaque, ticket: ?@import("../mux/client.zig").UdpTicket) void {
        const l = cast.userData(FilesLaunch, ctx);
        defer l.destroy();
        var how: siblingapp.How = .{ .token = l.token };
        // The ticket rides the child's environment.
        var ticket_buf: [512:0]u8 = undefined;
        if (ticket) |t| {
            if (std.fmt.bufPrintSentinel(&ticket_buf, "{s} {d} {s}", .{ l.host, t.port, t.keyhex() }, 0)) |v|
                how.env = .{ .name = "SKETERM_UDP_TICKET", .value = v.ptr }
            else |_| {}
        }
        if (!spawnFilesProcess(l.spec, l.new_window, how)) {
            std.debug.print("sketerm: files launch failed (deferred spawn)\n", .{});
        }
    }

    /// Start the files application on `spec`. Window-independent
    /// (callable from a deferred callback after the spawning Window
    /// closed).
    fn spawnFilesProcess(spec: ?[]const u8, new_window: bool, how: siblingapp.How) bool {
        var args: [2][]const u8 = undefined;
        var n: usize = 0;
        if (new_window) {
            args[n] = "--new-window";
            n += 1;
        }
        if (spec) |s| {
            args[n] = s;
            n += 1;
        }
        return siblingapp.start(.files, args[0..n], how);
    }

    /// Last-reported cwd of the focused pane (OSC 7), or null if no
    /// pane has the focus or no cwd has been reported. Bare path, for
    /// spawning a shell -- browser faces want `paneBrowserSpec`.
    pub fn focusedPaneCwd(self: *Window) ?[]const u8 {
        const focus = c.gtk_window_get_focus(@ptrCast(self.app_window)) orelse return null;
        for (self.panes.items) |p| {
            if (focus == @as(*c.GtkWidget, @ptrCast(p.surface.area))) {
                return p.terminal.cwd;
            }
        }
        return null;
    }

    pub fn addTabInternal(
        self: *Window,
        title_z: [*:0]const u8,
        argv: []const [*:0]const u8,
        cwd: ?[]const u8,
    ) !void {
        // Convert the null-terminated argv to slices for the wire spawn.
        var argv_slices: std.ArrayList([]const u8) = .empty;
        defer argv_slices.deinit(self.allocator);
        for (argv) |a| try argv_slices.append(self.allocator, std.mem.span(a));

        // Daemon-backed pane (the factory tracks it in panes/terminals).
        const pane = try self.daemonSpawnPane(.{
            .argv = argv_slices.items,
            .cwd = cwd,
            .login_shell = self.config.settings.login_shell,
            .si = self.shellIntegrationFor(argv[0]),
        });
        pane.setSpawnArgv(argv);

        // Wrap pane.widget() in a Box so we can swap it for a Paned
        // when splits happen. Box always has exactly one child.
        const wrapper = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        c.gtk_widget_set_hexpand(wrapper, 1);
        c.gtk_widget_set_vexpand(wrapper, 1);
        c.gtk_box_append(@ptrCast(wrapper), pane.widget());

        const page = self.appendOrInsertTab(wrapper, .{ .leaf = pane }, false);
        c.adw_tab_page_set_title(page, title_z);
        // Full-title tooltip — useful when titles are truncated.
        c.adw_tab_page_set_tooltip(page, title_z);
    }

    pub fn makePane(self: *Window, term: *Terminal) !*Pane {
        const pane = try Pane.init(self.allocator, term);
        if (pane.input_ctx) |ictx| {
            ictx.shortcut_sink = onShortcut;
            ictx.shortcut_ctx = @ptrCast(self);
            ictx.bindings = self.bindings.items;
        }
        pane.surface.image_store.debug = self.debug_images;
        pane.surface.image_store.budget_bytes = @as(usize, self.config.image_memory_mb) * 1024 * 1024;
        pane.surface.image_pass.debug = self.debug_images;
        pane.terminal.screen.kitty_images.debug = self.debug_images;
        pane.terminal.screen.kitty_images.budget_bytes = @as(usize, self.config.image_memory_mb) * 1024 * 1024;
        self.applyPaneMouseFlags(pane);
        pane.surface.bg_pass.source = &self.bg_source;
        pane.surface.shader_default_source = &self.shader_source;
        pane.refreshShaderBinding();
        pane.updateShaderTick();
        // Renderer bold flags.
        pane.surface.grid_pass.allow_bold = self.config.allow_bold;
        pane.surface.grid_pass.bold_is_bright = self.config.bold_is_bright;
        pane.surface.cell_pass.allow_bold = self.config.allow_bold;
        pane.surface.cell_pass.bold_is_bright = self.config.bold_is_bright;
        pane.surface.grid_pass.min_contrast = self.config.minimum_contrast;
        pane.surface.cell_pass.min_contrast = self.config.minimum_contrast;
        pane.surface.grid_pass.enable_url_underline = self.config.auto_url_detect;
        // Per-pane titlebar visibility. The file-manager and browser
        // identities never show it: their panes wear a face whose own
        // location/URL bar already names the pane, so the strip under
        // the tab bar is pure redundancy there.
        pane.setTitlebarVisible(self.config.show_titlebar and !files_identity and !web_identity);
        self.nameComputer(pane);
        // Inactive-pane dimming factors.
        pane.surface.inactive_darken = self.config.inactive_darken;
        pane.surface.inactive_desaturate = self.config.inactive_desaturate;
        pane.applyDim();
        return pane;
    }

    /// Have `pane` say which computer it is on, when that is another one.
    /// Not in the file manager and the browser, whose panes show no title
    /// bar (see `makePane`).
    pub fn nameComputer(self: *Window, pane: *Pane) void {
        const spec = if (pane.terminal.remote) |remote| remote.host else null;
        var buf: [512]u8 = undefined;
        const name = if (files_identity or web_identity) null else @import("machinewatch.zig").placeName(&self.config, &buf, spec);
        pane.setComputer(name);
    }

    /// Spawn a shell with an optional starting cwd and named profile.
    /// The pane gets the profile's complete settings bundle (shell,
    /// font, colors, scrollback, shader, …); empty/null profile = the
    /// window default profile, falling back to the Default settings.
    pub fn spawnShellPaneOpts(self: *Window, inherit_cwd: ?[]const u8, profile_name: ?[]const u8) !*Pane {
        const profile: ?*const @import("../config.zig").Profile = if (profile_name) |n|
            self.findProfile(n)
        else if (self.config.default_profile.len > 0)
            self.findProfile(self.config.default_profile)
        else
            null;
        const s: *const @import("../config.zig").ProfileSettings =
            if (profile) |p| &p.settings else &self.config.settings;

        // Pick effective shell: settings.shell → $SHELL env → /bin/bash.
        var shell_buf: [256:0]u8 = undefined;
        const shell: [*:0]const u8 = if (s.shell) |sh| blk: {
            const n = @min(sh.len, shell_buf.len);
            @memcpy(shell_buf[0..n], sh[0..n]);
            shell_buf[n] = 0;
            break :blk @ptrCast(&shell_buf);
        } else if (c.getenv("SHELL")) |env_ptr| @as([*:0]const u8, @ptrCast(env_ptr)) else "/bin/bash";

        const pane = try self.daemonSpawnPane(.{
            .argv = &[_][]const u8{std.mem.span(shell)},
            .cwd = inherit_cwd,
            .term = s.term_env,
            .color_term = s.color_term_env,
            .login_shell = s.login_shell,
            .si = self.shellIntegrationFor(shell),
            .profile = profile,
        });
        // Record the spawn argv so layout-save serializes the real command
        // (profile shell override included), not a $SHELL fallback — and so a
        // restored ephemeral pane re-spawns the same shell. setSpawnArgv copies.
        pane.setSpawnArgv(&[_][*:0]const u8{shell});
        return pane;
    }

    const SiWire = struct { kind: []const u8, script: []const u8, shim_dir: []const u8 };

    /// Process-global counter for daemon session names. MUST NOT be per-window:
    /// two windows in one process (e.g. palette "Load layout" opens a new
    /// window) share the same pid, so a per-window counter mints colliding
    /// `s<pid>-N` names and the daemon rejects the dupes ("session name already
    /// exists" → DaemonError), which dropped most tabs on a multi-tab load.
    /// pid + this counter is unique within and across GUI processes. The one
    /// that takes this process over at a restart has the same pid and goes on
    /// counting (`restart.zig`).
    pub var session_seq: u64 = 0;
    pub fn nextSessionName(buf: []u8) []const u8 {
        session_seq += 1;
        return @import("../mux/sessname.zig").print(buf, .shell, c.getpid(), session_seq) catch "s0";
    }

    /// Everything needed to spawn one local pane through the daemon. Built by
    /// each call site (new-tab/split, editor/scrollback, layout restore).
    const DaemonSpawnSpec = struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        term: []const u8 = "",
        color_term: []const u8 = "",
        login_shell: bool = false,
        si: ?@import("../pty.zig").ShellIntegration = null,
        profile: ?*const @import("../config.zig").Profile = null,
    };

    /// THE local-pane factory. Now that there is no in-process PTY path, every
    /// local shell is a GUI-owned (ephemeral) session on the auto-started local
    /// daemon that the GUI attaches to — durable across a GUI crash, shareable,
    /// one session model. Exports the pane id + IPC socket for
    /// `sketerm cli --pane self`, forwards TERM/COLORTERM/login-shell/
    /// shell-integration for full parity with the old in-process spawn, and
    /// disables the predictor (the local socket hop is sub-ms, so speculative
    /// echo would only add flicker).
    pub fn daemonSpawnPane(self: *Window, spec: DaemonSpawnSpec) !*Pane {
        var name_buf: [64]u8 = undefined;
        const name = nextSessionName(&name_buf);
        const pane_id = self.allocPaneId();

        const si_wire: ?SiWire = if (spec.si) |si| .{
            .kind = switch (si.kind) {
                .zsh => "zsh",
                .fish => "fish",
                .bash => "bash",
            },
            .script = std.mem.span(si.script),
            .shim_dir = std.mem.span(si.shim_dir),
        } else null;

        var conn = try self.muxConnect(null);
        var attached: @import("../mux/client.zig").Conn.GuiAttachResult = undefined;
        {
            errdefer conn.deinit();
            // Local GUI-owned pane: let its child GUI apps render on
            // THIS desktop's compositor (no sketerm Wayland hub). Pass
            // our own $WAYLAND_DISPLAY so the daemon points the child at
            // it directly (its inherited value may be stale/absent).
            const host_wl: []const u8 = if (c.getenv("WAYLAND_DISPLAY")) |w|
                std.mem.span(w)
            else
                "";
            try conn.sendJson(.spawn, .{
                .name = name,
                .argv = spec.argv,
                .cwd = spec.cwd,
                .rows = @as(u16, 24),
                .cols = @as(u16, 80),
                .pane_id = pane_id,
                .socket = controlPath(),
                .term = spec.term,
                .color_term = spec.color_term,
                .login_shell = spec.login_shell,
                .shell_integration = si_wire,
                .local = true,
                .host_wayland_display = host_wl,
            });
            (try conn.recvExpect(&.{.ok})).deinit(self.allocator);
            try conn.sendAttach(name, .{ .kind = "gui", .panel_rpc = conn.panel_rpc });
            attached = try conn.recvGuiAttach();
        }
        defer attached.snapshot.deinit(self.allocator);
        // Pass the pre-allocated id so it isn't double-allocated (keeps pane
        // ids contiguous + matches the env-exported SKETERM_PANE_ID).
        const pane = try self.makeRemotePaneFromSnap(conn, name, null, attached.snapshot.payload, attached.identity, pane_id, .default, true);
        if (pane.terminal.remote) |r| {
            r.ephemeral = true; // GUI-owned → close kills the session (no leak)
            pane.terminal.markLocalEcho();
        }
        // Profile visuals: makeRemotePaneFromSnap applied the base config, so
        // re-apply with the profile to pick up its font/colours.
        if (spec.profile) |p| {
            pane.active_profile = p.name;
            self.applyPaneConfig(pane, .{ .profile = p });
        }
        return pane;
    }

    /// Wire every Window-level sink onto a fresh pane. THE single
    /// place pane→window callbacks are connected — every pane
    /// creation path (tab, split, layout restore, mux attach) goes
    /// through here, so a new sink added here reaches all of them.
    /// All handlers are pane-aware and no-op when irrelevant.
    /// Child-exit (the session's child exited, or the session was
    /// killed) applies exit_action / --hold via exitDisposition.
    pub fn wirePaneSinks(self: *Window, pane: *Pane) void {
        pane.terminal.on_panel_request = onPanePanelRequest;
        pane.terminal.on_panel_origin_close = @import("panelhost.zig").closeOrigin;
        pane.terminal.on_panel_origin_renamed = @import("panelhost.zig").renameOrigin;
        pane.terminal.on_panel_work_cancel = @import("panelhost.zig").cancelPanelWork;
        @import("panelhost.zig").attachOrigin(pane.terminal, pane);
        pane.sinks = .{
            .ctx = @ptrCast(self),
            .on_clipboard = termsinks_mod.onTermClipboardSet,
            .on_notification = termsinks_mod.onTermNotification,
            .on_progress = termsinks_mod.onTermProgress,
            .on_transfer = termsinks_mod.onTermTransfer,
            .on_cmd_status = termsinks_mod.onTermCmdStatus,
            .on_bell = termsinks_mod.onTermBell,
            .on_chip = onPaneChipClicked,
            .on_agents = onPaneAgentsPopover,
            .on_child_exit = termsinks_mod.onTermChildExit,
            .on_continuous_frames = onPaneContinuousFrames,
            .on_session_lost = onSessionLost,
            .on_begin_again = onBeginAgain,
            .on_cwd = termsinks_mod.onTermCwdChanged,
            .on_set_profile = termsinks_mod.onTermSetProfile,
            .on_focus_enter = termsinks_mod.onPaneFocused,
            .on_activity = termsinks_mod.onTermActivity,
            // OSC 0/1/2 titles drive the AdwTabPage title -- but only
            // until the user explicitly renames the tab (which sets the
            // "user-locked" flag on the page). Renaming with an empty
            // string clears the lock and lets OSC tracking resume.
            .on_title = termsinks_mod.onTermTitleChanged,
            .on_program = termsinks_mod.onTermProgramChanged,
            .on_geometry = termsinks_mod.onPaneGeometryChanged,
            .on_notice = termsinks_mod.onPaneNotice,
            .on_session_renamed = termsinks_mod.onTermSessionRenamed,
        };
    }

    fn onPanePanelRequest(
        ctx: ?*anyopaque,
        terminal: *Terminal,
        request_id: u64,
        request: []const u8,
    ) void {
        const pane = cast.userData(Pane, ctx);
        const owner: *Window = if (pane.sinks.ctx) |win| @ptrCast(@alignCast(win)) else {
            terminal.replyPanelRequest(request_id, "{\"ok\":false,\"error\":\"panel pane has no window\"}");
            return;
        };
        @import("panelhost.zig").dispatchRelay(owner, terminal, pane, request_id, request);
    }

    /// The two policy bits on which the pane-close path and the
    /// tab-close sweep differ; everything else about dropping a pane
    /// is identical and lives in `dropPaneRefs`.
    const DropPaneOpts = struct {
        /// Unzoom even when `pane` is not the zoomed one: a pane close
        /// collapses a GtkPaned, and that surgery inside a hidden tree
        /// leaves half-restored visibility behind (tmux semantics).
        /// The tab-close sweep sets this false because the zoomed pane
        /// may live in a tab that SURVIVES this close.
        unzoom_always: bool = true,
        /// Re-evaluate window-wide graphics offload against the panes
        /// that remain. The tab-close sweep sets this false: it can run
        /// from an idle whose toplevel is already destroyed, and the
        /// sync dereferences `app_window`.
        sync_offload: bool = true,
    };

    /// Drop every window-level pointer into `pane` and unlist it and
    /// its terminal. The ONE home for that list -- a new `Window` field
    /// holding a raw `*Pane` is added here, never in a second sweep.
    /// The search bar has to close rather than just forget the pane:
    /// applyCurrentMatch / nextMatch would deref the dead Pane, and
    /// `search_highlights` would dangle into freed Window memory.
    fn dropPaneRefs(self: *Window, pane: *Pane, opts: DropPaneOpts) void {
        pane.sinks.on_continuous_frames = null;
        if (self.search.pane == pane) self.closeSearch();
        if (self.hints.pane == pane) self.exitHints();
        if (self.copymode.pane == pane) self.exitCopyMode();
        if (opts.unzoom_always or self.zoom.pane == pane) self.unzoomPane();
        self.dropNotifySlotsForPane(pane);
        for (self.panes.items, 0..) |p, idx| {
            if (p == pane) {
                _ = self.panes.orderedRemove(idx);
                break;
            }
        }
        const term = pane.terminal;
        for (self.terminals.items, 0..) |t, ti| {
            if (t == term) {
                _ = self.terminals.orderedRemove(ti);
                break;
            }
        }
        if (opts.sync_offload) self.syncWindowGraphicsOffload();
    }

    /// Drop every window-level pointer into a pane (search / hints /
    /// copy mode / zoom / notify slots) and unlist it + its terminal —
    /// WITHOUT tearing the pane down. Shared by the close path
    /// (unlistPane) and cross-window tab adoption, where the pane
    /// lives on under another Window.
    pub fn disownPane(self: *Window, pane: *Pane) void {
        self.dropPaneRefs(pane, .{});
    }

    /// Sever a pane from the window before teardown: disown it, fence
    /// the terminal's sinks, and defer the actual deinit past GTK's
    /// widget-destroy chain. Counterpart of wirePaneSinks — the
    /// single removal path.
    pub fn unlistPane(self: *Window, pane: *Pane) void {
        @import("machinewatch.zig").closed(pane.terminal);
        self.disownPane(pane);
        // Not in disownPane: adoption (cross-window tab drag) also
        // disowns, but there the pane lives on and must keep its faces.
        pane.severFaces();
        // A severed web face frees its page group, and the tree sidebar
        // may have been listing that group's pages.
        self.sidebarRefresh();
        const term = pane.terminal;
        term.clearSinks();
        schedulePaneTeardown(pane, term);
    }

    /// Quit can strand both retired secondary windows and the panes their teardown queues.
    pub fn flushTeardowns() void {
        while (retired_windows) |win| {
            if (win.free_idle != 0) _ = c.g_source_remove(win.free_idle);
            freeRetiredWindow(win);
        }
        while (pane_teardown_idle != 0) {
            _ = c.g_source_remove(pane_teardown_idle);
            _ = deferredPaneTeardown(null);
        }
    }

    /// Spawn an empty secondary Window sharing this one's config.
    /// Used by tab drag-out (AdwTabView "create-window") and the
    /// detach_tab action.
    pub fn spawnSecondaryWindow(self: *Window) ?*Window {
        const win = self.spawnSecondaryWindowHidden() orelse return null;
        c.gtk_window_present(@ptrCast(win.app_window));
        return win;
    }

    /// `spawnSecondaryWindow` without the present, for a caller that
    /// must shape the window (size, transient parent, chrome) before
    /// the compositor sees it.
    pub fn spawnSecondaryWindowHidden(self: *Window) ?*Window {
        const app = c.gtk_window_get_application(@ptrCast(self.app_window));
        const cfg = self.config.clone(self.allocator) catch null;
        const win = Window.initWithConfig(self.allocator, @ptrCast(app), cfg, false) catch |err| {
            std.debug.print("sketerm: secondary window spawn failed: {s}\n", .{@errorName(err)});
            return null;
        };
        win.debug_events = self.debug_events;
        win.hold_override = self.hold_override;
        return win;
    }

    /// A real popup WINDOW for an engine-opened page (`window.open`
    /// with popup features): a secondary window transient for this
    /// one, sized to the page's requested `w` x `h` viewport plus the
    /// chrome above it, clamped to this window's monitor, showing no
    /// tab bar or sidebar. The page's address bar stays (read-only) so
    /// the origin of a login prompt is visible.
    ///
    /// Built on the ordinary secondary-window path, so closing it by
    /// hand tears the page down exactly like closing any tab does
    /// (`ViewDestroy` from the face's deinit), and the tab tree model,
    /// drag-out and every other window rule keep applying.
    pub fn openWebPopupWindow(self: *Window, view: u32, opener: *@import("webface.zig").WebFace, w: u16, h: u16) !*Window {
        const win = self.spawnSecondaryWindowHidden() orelse return error.WindowSpawnFailed;
        win.popup_window = true;
        c.gtk_window_set_transient_for(@ptrCast(win.app_window), @ptrCast(self.app_window));
        win.refreshTabRow();
        c.gtk_widget_set_visible(win.new_tab_btn, 0);
        if (win.tab_sidebar) |sb| c.gtk_widget_set_visible(sb.root, 0);
        win.newWebTabForView(view, opener, .window) catch |err| {
            win.destroyToplevel();
            return err;
        };
        // Viewport + chrome, then the monitor cap. The face's bar is in
        // the tree already, so both heights are measurable.
        var want_w: c_int = @max(@as(c_int, w), 200);
        var want_h: c_int = @max(@as(c_int, h), 100) + win.popupChromeHeight();
        if (self.monitorGeometry()) |geo| {
            want_w = @min(want_w, geo.width);
            want_h = @min(want_h, geo.height);
        }
        c.gtk_window_set_default_size(@ptrCast(win.app_window), want_w, want_h);
        c.gtk_window_present(@ptrCast(win.app_window));
        return win;
    }

    /// Natural height of everything a popup window stacks above its
    /// page: the header bar and the page's own address bar.
    fn popupChromeHeight(self: *Window) c_int {
        var total: c_int = 0;
        var min: c_int = 0;
        var nat: c_int = 0;
        c.gtk_widget_measure(self.header_bar, c.GTK_ORIENTATION_VERTICAL, -1, &min, &nat, null, null);
        total += @max(min, nat);
        if (self.panes.items.len > 0) {
            if (@import("webface.zig").WebFace.fromPane(self.panes.items[self.panes.items.len - 1])) |face| {
                c.gtk_widget_measure(face.bar, c.GTK_ORIENTATION_VERTICAL, -1, &min, &nat, null, null);
                total += @max(min, nat);
            }
        }
        return total;
    }

    /// Logical geometry of the monitor this window is on, once it has
    /// a surface; null before that or on a display without monitors.
    fn monitorGeometry(self: *Window) ?c.GdkRectangle {
        const surface = c.gtk_native_get_surface(@ptrCast(self.app_window)) orelse return null;
        const display = c.gtk_widget_get_display(self.app_window) orelse return null;
        const mon = c.gdk_display_get_monitor_at_surface(display, surface) orelse return null;
        var geo: c.GdkRectangle = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        c.gdk_monitor_get_geometry(mon, &geo);
        if (geo.width <= 0 or geo.height <= 0) return null;
        return geo;
    }

    /// Close `pane` the way an engine-closed popup needs: its whole
    /// window when this is a popup window, its tab WITHOUT the
    /// confirm-close prompt when it is the only pane of that tab, and
    /// the ordinary split collapse otherwise (a user who split the
    /// popup's tab keeps the sibling).
    pub fn closePaneUnprompted(self: *Window, pane: *Pane) void {
        if (self.popup_window) {
            self.destroyToplevel();
            return;
        }
        if (c.gtk_widget_get_parent(pane.widget()) == null) return;
        if (!paneInSplit(pane)) {
            if (tabPageForPane(self, pane)) |page| {
                self.unprompted_close = page;
                _ = c.adw_tab_view_close_page(self.tab_view, page);
                return;
            }
        }
        self.closePaneImpl(pane);
    }

    /// A repeat launch of this identity (`sketerm` again, no args):
    /// another window with one shell tab.
    pub fn openShellWindow(self: *Window) !*Window {
        const win = self.spawnSecondaryWindow() orelse return error.WindowSpawnFailed;
        try win.newShellTab(null);
        return win;
    }

    /// A repeat launch of the file-manager identity without a folder
    /// (`sketerm files` again): another browser window, the way a file
    /// manager behaves; one with folders is `openFolders`, unless it asks
    /// for a window of its own.
    /// Inherits this window's config; wears the files title/icon because
    /// the whole PROCESS does.
    pub fn openFilesWindow(self: *Window, specs: []const []const u8, reveal: ?[]const u8) !*Window {
        const win = self.spawnSecondaryWindow() orelse return error.WindowSpawnFailed;
        try win.newBrowserTabOn(null, specs, reveal);
        return win;
    }

    /// detach_tab action: move the selected tab into a fresh window —
    /// keyboard/palette equivalent of dragging it out of the tab bar.
    fn detachCurrentTab(self: *Window) void {
        const page = c.adw_tab_view_get_selected_page(self.tab_view) orelse return;
        const win = self.spawnSecondaryWindow() orelse return;
        if (!win.transferPageFrom(self.tab_view, page, 0))
            win.destroyToplevel();
    }

    /// Take ownership of a pane that arrived from another Window via
    /// tab drag-out/drag-in: unhook it there, list it here, rewire
    /// every sink and config-derived field against this window.
    fn adoptPane(self: *Window, pane: *Pane) void {
        const src_any = pane.sinks.ctx orelse return;
        const src: *Window = @ptrCast(@alignCast(src_any));
        if (src == self) return;
        // Reserve here, before unhooking the source. transferPageFrom and
        // onCreateWindow reserve up front so a doomed move is refused before
        // libadwaita reparents anything, but a page can also arrive through a
        // path neither of them sees (dragging between two tab OVERVIEWS), so
        // this must never assume the capacity is already there.
        self.reserveAdoptionCapacity(1) catch {
            showToast(self, "Could not move the tab: out of memory");
            return;
        };
        src.disownPane(pane);
        // A dialog in the source window may have marked this widget for
        // re-enable on close. It no longer belongs to that widget tree.
        pane.clearGraphicsOffloadSuspension();
        self.panes.appendAssumeCapacity(pane);
        self.terminals.appendAssumeCapacity(pane.terminal);
        @import("webwatch.zig").adoptPane(src, self, pane);
        self.wirePaneSinks(pane);
        if (pane.input_ctx) |ictx| {
            ictx.shortcut_sink = onShortcut;
            ictx.shortcut_ctx = @ptrCast(self);
            // Same re-point makePane does. The Ctx borrows a SLICE of
            // the owning window's `bindings` ArrayList: left alone it
            // keeps pointing into the source window's buffer, which
            // that window's `refreshBindings` can reallocate and its
            // `deinit` frees -- and a source window emptied by this
            // very drag deinits immediately. applyPaneConfigByName
            // below does NOT cover it; only refreshBindings and
            // applyConfigChange ever touch it.
            ictx.bindings = self.bindings.items;
        }
        // The mouse/copy flags on the Ctx and the Pane are plain values
        // copied from a window's config, so they follow the window the
        // pane now lives in -- the one list makePane and
        // applyConfigChange apply.
        self.applyPaneMouseFlags(pane);
        if (@import("browser.zig").BrowserView.fromPane(pane)) |bv| self.installBrowserHooks(bv);
        // Re-point active_profile off the SOURCE window's config arena
        // (which is freed on its next applyConfigChange / deinit) onto
        // a name owned by OUR arena — same pattern as applyConfigChange.
        // The source name is still valid here (source window is alive),
        // so capture it before re-pointing. No matching profile in this
        // window → drop to Default (null).
        if (pane.active_profile) |pn| {
            pane.active_profile = null;
            for (self.config.profiles.items) |*pr| {
                if (std.mem.eql(u8, pr.name, pn)) {
                    pane.active_profile = pr.name;
                    break;
                }
            }
        }
        // Re-point bg/shader sources and push this window's config,
        // resolving the pane's profile BY NAME so it keeps its
        // font/colors/scrollback. This does NOT reach the input Ctx --
        // its bindings slice and mouse/copy flags are re-pointed above.
        // The pane now renders under our atlas settings; per-pane font
        // zoom resets, same as a config reload.
        self.applyPaneConfigByName(pane);
    }

    /// Walk a transferred page's widget tree and adopt every pane in
    /// it (split trees carry several).
    pub fn adoptPanesInTree(self: *Window, w: *c.GtkWidget) void {
        if (c.g_object_get_data(@ptrCast(@alignCast(w)), "sketerm-pane")) |data| {
            const pane: *Pane = @ptrCast(@alignCast(data));
            self.adoptPane(pane);
            return;
        }
        var child = c.gtk_widget_get_first_child(w);
        while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
            self.adoptPanesInTree(ch);
        }
    }

    fn foreignPaneCount(self: *Window, w: *c.GtkWidget) usize {
        if (c.g_object_get_data(@ptrCast(@alignCast(w)), "sketerm-pane")) |data| {
            const pane: *Pane = @ptrCast(@alignCast(data));
            const src_any = pane.sinks.ctx orelse return 0;
            const src: *Window = @ptrCast(@alignCast(src_any));
            return @intFromBool(src != self);
        }
        var count: usize = 0;
        var child = c.gtk_widget_get_first_child(w);
        while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch))
            count += self.foreignPaneCount(ch);
        return count;
    }

    fn reserveAdoptionCapacity(self: *Window, count: usize) !void {
        if (count == 0) return;
        try self.panes.ensureUnusedCapacity(self.allocator, count);
        try self.terminals.ensureUnusedCapacity(self.allocator, count);
    }

    /// Reserve ownership before libadwaita reparents the page.
    pub fn transferPageFrom(
        self: *Window,
        source: *c.AdwTabView,
        page: *c.AdwTabPage,
        position: c_int,
    ) bool {
        const child = c.adw_tab_page_get_child(page) orelse return false;
        const count = self.foreignPaneCount(@ptrCast(child));
        self.reserveAdoptionCapacity(count) catch {
            showToast(self, "Could not move the tab: out of memory");
            return false;
        };
        c.adw_tab_view_transfer_page(source, page, self.tab_view, position);
        return true;
    }

    pub const PaneConfigOpts = struct {
        profile: ?*const @import("../config.zig").Profile = null,
        /// Saved per-pane font size (layout restore / Ctrl± zoom).
        /// Wins over the profile's font_size.
        font_size_override: ?u16 = null,
    };

    /// Split the focused pane: spawn a new pane and place the two
    /// inside a GtkPaned. orientation = HORIZONTAL splits side-by-side,
    /// VERTICAL splits top/bottom.
    /// Toggle tmux-style pane zoom: the focused pane fills its tab;
    /// toggling again restores the split layout. Implemented by
    /// hiding the sibling subtree at every GtkPaned level on the path
    /// to the tab root — a paned with one hidden child gives the
    /// other the full allocation and hides its handle, so nested
    /// splits collapse cleanly with NO reparenting (reparenting would
    /// unrealize the GLArea and tear down its GL context).
    pub fn toggleZoomPane(self: *Window) void {
        if (self.zoom.pane != null) {
            self.unzoomPane();
            return;
        }
        self.zoomPane(self.focusedPane() orelse return);
    }

    pub fn zoomPane(self: *Window, pane: *Pane) void {
        if (self.zoom.pane != null) return;
        const page = tabPageForPane(self, pane) orelse return;
        const tab_child = c.adw_tab_page_get_child(page) orelse return;

        var w: *c.GtkWidget = pane.widget();
        while (w != @as(*c.GtkWidget, @ptrCast(tab_child))) {
            const parent = c.gtk_widget_get_parent(w) orelse break;
            if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(parent)), c.gtk_paned_get_type()) != 0) {
                const start = c.gtk_paned_get_start_child(@ptrCast(parent));
                const end = c.gtk_paned_get_end_child(@ptrCast(parent));
                const sibling: ?*c.GtkWidget = if (start == w) end else start;
                if (sibling) |sib| {
                    // Strong ref so the restore pointers stay valid no
                    // matter what happens to the tree in between.
                    _ = c.g_object_ref(sib);
                    c.gtk_widget_set_visible(sib, 0);
                    self.zoom.hidden.append(self.allocator, sib) catch {
                        c.gtk_widget_set_visible(sib, 1);
                        c.g_object_unref(sib);
                    };
                }
            }
            w = parent;
        }
        if (self.zoom.hidden.items.len == 0) return; // single pane — nothing to zoom
        self.zoom.pane = pane;
        termsinks_mod.titleFactChanged(self, pane, .zoom);
        if (page == c.adw_tab_view_get_selected_page(self.tab_view)) pane.grabFocus();
    }

    pub fn unzoomPane(self: *Window) void {
        const pane = self.zoom.pane orelse return;
        self.zoom.pane = null;
        termsinks_mod.titleFactChanged(self, pane, .zoom);
        for (self.zoom.hidden.items) |w| {
            if (!self.destroying) c.gtk_widget_set_visible(w, 1);
            c.g_object_unref(w);
        }
        self.zoom.hidden.clearRetainingCapacity();
        if (!self.destroying) pane.grabFocus();
    }

    /// Split whatever currently has keyboard focus. A no-op when focus
    /// is not on a pane (an empty window, a dialog, a background tab).
    pub fn splitFocused(self: *Window, orientation: c_uint) !void {
        // Find the focused Pane. The wrapper Box isn't focusable, so
        // gtk_window_get_focus returns the inner GLArea. Match against
        // p.surface.area, then operate on p.widget() (== the wrapper) for
        // reparenting.
        const focused_pane = self.focusedPane() orelse return;
        try self.splitPane(focused_pane, orientation);
    }

    /// Split a SPECIFIC pane. Callers that already know which pane they
    /// mean — `sketerm cli split --pane N`, the palette acting on a
    /// referenced pane — must use this rather than focusing the pane and
    /// calling splitFocused: focus does not follow a `grab_focus` on a
    /// widget in a background tab, so that route silently split whatever
    /// happened to be focused instead, or nothing at all.
    pub fn splitPane(self: *Window, focused_pane: *Pane, orientation: c_uint) !void {
        // Splitting a zoomed layout would wire the new pane into a
        // hidden tree — restore the real layout first.
        self.unzoomPane();
        const focused_w = focused_pane.widget();

        const parent = c.gtk_widget_get_parent(focused_w) orelse return;

        // Inherit the focused pane's last-reported cwd (OSC 7) when
        // available, so the new shell starts in the same directory.
        // Falls back to inherited (parent process) cwd when null.
        const inherit_cwd: ?[]const u8 = focused_pane.terminal.cwd;
        // Splits inherit the focused pane's profile (matches Terminator).
        const new_pane = try self.spawnShellPaneOpts(inherit_cwd, focused_pane.active_profile);
        const new_w = new_pane.widget();

        const paned = try winlayout_mod.newSplitPaned(self.allocator, orientation, 0.5);
        // Without an explicit position, GtkPaned defaults to start_
        // child's natural size (which is 0 for an empty GLArea) — the
        // new pane ends up with zero width and renders black. Pre-
        // seed position to half the focused widget's current dim; the
        // paned's tracker corrects it on the first allocation.
        const focused_dim: c_int = if (orientation == c.GTK_ORIENTATION_HORIZONTAL)
            c.gtk_widget_get_width(focused_w)
        else
            c.gtk_widget_get_height(focused_w);
        if (focused_dim > 0) {
            c.gtk_paned_set_position(@ptrCast(paned), @divFloor(focused_dim, 2));
        }

        // Hold an extra reference to focused_w during reparent — without
        // it, gtk_box_remove / gtk_paned_set_*_child(NULL) drops the
        // parent's only ref and destroys the widget before we can put
        // it in its new home.
        _ = c.g_object_ref(@ptrCast(@alignCast(focused_w)));
        defer c.g_object_unref(@ptrCast(@alignCast(focused_w)));

        const is_paned = c.g_type_check_instance_is_a(
            @ptrCast(@alignCast(parent)),
            c.gtk_paned_get_type(),
        ) != 0;
        const is_box = c.g_type_check_instance_is_a(
            @ptrCast(@alignCast(parent)),
            c.gtk_box_get_type(),
        ) != 0;

        if (is_paned) {
            const start = c.gtk_paned_get_start_child(@ptrCast(parent));
            const end = c.gtk_paned_get_end_child(@ptrCast(parent));
            if (start == focused_w) {
                c.gtk_paned_set_start_child(@ptrCast(parent), null);
                c.gtk_paned_set_start_child(@ptrCast(paned), focused_w);
                c.gtk_paned_set_end_child(@ptrCast(paned), new_w);
                c.gtk_paned_set_start_child(@ptrCast(parent), paned);
            } else if (end == focused_w) {
                c.gtk_paned_set_end_child(@ptrCast(parent), null);
                c.gtk_paned_set_start_child(@ptrCast(paned), focused_w);
                c.gtk_paned_set_end_child(@ptrCast(paned), new_w);
                c.gtk_paned_set_end_child(@ptrCast(parent), paned);
            }
        } else if (is_box) {
            c.gtk_box_remove(@ptrCast(parent), focused_w);
            c.gtk_paned_set_start_child(@ptrCast(paned), focused_w);
            c.gtk_paned_set_end_child(@ptrCast(paned), new_w);
            c.gtk_box_append(@ptrCast(parent), paned);
        }

        // Mirror the widget surgery in the tab's tree model: focused
        // keeps the first slot (start child), new pane the second.
        if (is_paned or is_box) {
            if (tabPageForPane(self, focused_pane)) |page| {
                if (tabTreeOf(page)) |t| {
                    const orient: tree_mod.Orient = if (orientation == c.GTK_ORIENTATION_HORIZONTAL) .horizontal else .vertical;
                    t.splitLeaf(focused_pane, new_pane, orient, 0.5, paned) catch
                        std.debug.print("sketerm: tree model split desync (leaf not found)\n", .{});
                }
            }
        }

        self.verifyAllTabs();

        // Make sure the new GLArea has actually been kicked into life:
        // realize the GL context now (instead of waiting for the first
        // frame clock tick) and queue a draw so render fires.
        c.gtk_widget_queue_resize(new_w);
        // new_w is the wrapper Box when padding is set — queue the
        // render on the GLArea itself, not the wrapper.
        c.gtk_gl_area_queue_render(@ptrCast(new_pane.surface.area));
        c.gtk_widget_queue_resize(@ptrCast(paned));

        // The reparent dropped the focus, so give it back.
        focused_pane.grabFocus();
    }

    /// Show the window's tab row and its overview button: as
    /// `show_tab_bar` says and, in the file manager and the browser, from
    /// the second tab on. There the folders and the pages have a row or a
    /// tree of their own, and a lone window tab holds all of them.
    pub fn refreshTabRow(self: *Window) void {
        c.gtk_widget_set_visible(self.tab_bar, @intFromBool(self.tab_row_set orelse self.tabRowByItself()));
        c.gtk_widget_set_visible(self.tab_btn, @intFromBool(self.severalTabs()));
        if (self.assistants) |watcher| watcher.placeChip();
    }

    fn severalTabs(self: *Window) bool {
        if (self.popup_window) return false;
        return !(files_identity or web_identity) or c.adw_tab_view_get_n_pages(self.tab_view) > 1;
    }

    fn tabRowByItself(self: *Window) bool {
        if (self.popup_window or !self.config.show_tab_bar) return false;
        if (self.severalTabs()) return true;
        // Only the colour of a tab says that it is private, or of another
        // identity. The tree sidebar has it too.
        if (!web_identity or self.browserPagesInSidebar()) return false;
        const only = c.adw_tab_view_get_selected_page(self.tab_view) orelse return false;
        return tabchrome_mod.tabColorOf(only) != null;
    }

    fn onPageCount(_: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Window, user);
        if (!windowEnding(self)) self.refreshTabRow();
    }

    pub fn closeCurrentTab(self: *Window) void {
        const sel = c.adw_tab_view_get_selected_page(self.tab_view);
        if (sel == null) return;
        _ = c.adw_tab_view_close_page(self.tab_view, sel);
        // Auto-spawn-on-last-close is handled in onPageDetached so it
        // also covers the AdwTabView "X" button path.
    }

    fn closeCurrentTreeItem(self: *Window) void {
        if (self.browserPagesInSidebar()) {
            if (self.sidebarGroup()) |g| {
                if (g.active()) |face| {
                    g.closePage(face, g.closePolicy());
                    return;
                }
            }
        }
        self.closeCurrentTab();
    }

    pub fn nextTab(self: *Window) void {
        _ = c.adw_tab_view_select_next_page(self.tab_view);
    }

    pub fn prevTab(self: *Window) void {
        _ = c.adw_tab_view_select_previous_page(self.tab_view);
    }

    const RenameCtx = struct {
        page: *c.AdwTabPage,
        popover: *c.GtkWidget,
        entry: *c.GtkWidget,
        allocator: std.mem.Allocator,
        window: *Window,
    };

    /// Show a popover with an entry pre-filled to the current tab's
    /// title. Pressing Enter renames; Escape dismisses.
    pub fn renameCurrentTab(self: *Window) void {
        self.renameCurrentTabAt(null);
    }

    /// Variant that anchors the popover at a specific point inside the
    /// tab bar — used by the double-click gesture so the popover
    /// pops up next to the tab the user double-clicked rather than
    /// dropping below the toplevel window (which puts it off-screen
    /// when the window is maximized).
    pub fn renameCurrentTabAt(self: *Window, click: ?struct { x: f64, y: f64 }) void {
        const page = c.adw_tab_view_get_selected_page(self.tab_view) orelse return;

        const popover = c.gtk_popover_new();
        const entry = c.gtk_entry_new();
        c.gtk_entry_set_placeholder_text(@ptrCast(entry), "Tab title");

        const current = c.adw_tab_page_get_title(page);
        if (current != null) {
            c.gtk_editable_set_text(@ptrCast(entry), current);
            c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
        }

        c.gtk_popover_set_child(@ptrCast(popover), entry);
        // Parent on the tab bar so the popover lands beneath the tab
        // strip, not beneath the whole window. Pointing_to narrows the
        // anchor point to the click location when known; otherwise we
        // anchor the popover under the visual center of the tab bar.
        parentManualPopover(popover, self.tab_bar);
        var alloc_w: c_int = 0;
        var alloc_h: c_int = 0;
        if (click) |pt| {
            const rect = c.GdkRectangle{
                .x = @intFromFloat(pt.x),
                .y = @intFromFloat(pt.y),
                .width = 1,
                .height = 1,
            };
            c.gtk_popover_set_pointing_to(@ptrCast(popover), &rect);
        } else {
            alloc_w = c.gtk_widget_get_width(self.tab_bar);
            alloc_h = c.gtk_widget_get_height(self.tab_bar);
            const rect = c.GdkRectangle{
                .x = @divFloor(alloc_w, 2),
                .y = @divFloor(alloc_h, 2),
                .width = 1,
                .height = 1,
            };
            c.gtk_popover_set_pointing_to(@ptrCast(popover), &rect);
        }

        const ctx = self.allocator.create(RenameCtx) catch return;
        ctx.* = .{
            .page = page,
            .popover = popover,
            .entry = entry,
            .allocator = self.allocator,
            .window = self,
        };

        _ = c.g_signal_connect_data(
            entry,
            "activate",
            @ptrCast(&onRenameActivate),
            @ptrCast(ctx),
            @ptrCast(cast.destroyCtx(Window.RenameCtx)),
            c.G_CONNECT_DEFAULT,
        );

        c.gtk_popover_popup(@ptrCast(popover));
        _ = c.gtk_widget_grab_focus(entry);
    }

    // ── tab context menu (right-click a tab) ─────────────────────────

    const PaneTitleCtx = struct {
        pane_id: u32,
        popover: *c.GtkWidget,
        allocator: std.mem.Allocator,
    };

    /// Show a popover anchored on the focused pane with an entry to
    /// set its title manually. Empty input → unlock (resume OSC
    /// tracking). Non-empty → lock the title against further OSC
    /// 0/1/2 updates so the user's string sticks.
    pub fn setFocusedPaneTitle(self: *Window) void {
        const pane = self.focusedPane() orelse return;

        const popover = c.gtk_popover_new();
        const entry = c.gtk_entry_new();
        c.gtk_entry_set_placeholder_text(@ptrCast(entry), "Pane title (empty = follow OSC)");

        if (pane.titlebar_text) |cur| {
            const z = self.allocator.allocSentinel(u8, cur.len, 0) catch null;
            if (z) |zz| {
                defer self.allocator.free(zz);
                @memcpy(zz, cur);
                c.gtk_editable_set_text(@ptrCast(entry), zz.ptr);
                c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
            }
        }

        c.gtk_popover_set_child(@ptrCast(popover), entry);
        // Anchor on the per-pane title bar when it's visible — that's
        // the natural visual anchor for "set pane title". Falls back
        // to a thin rect at the top of the pane so the popover lands
        // there instead of dropping below it.
        const bar: ?*c.GtkWidget = if (pane.titlebar.box) |tb| (if (c.gtk_widget_get_visible(tb) != 0) tb else null) else null;
        if (bar) |tb| {
            parentManualPopover(popover, tb);
        } else {
            parentManualPopover(popover, pane.widget());
            const w = c.gtk_widget_get_width(pane.widget());
            const rect = c.GdkRectangle{
                .x = @divFloor(w, 2),
                .y = 1,
                .width = 1,
                .height = 1,
            };
            c.gtk_popover_set_pointing_to(@ptrCast(popover), &rect);
        }

        const ctx = self.allocator.create(PaneTitleCtx) catch return;
        ctx.* = .{
            .pane_id = pane.id,
            .popover = popover,
            .allocator = self.allocator,
        };

        _ = c.g_signal_connect_data(
            entry,
            "activate",
            @ptrCast(&onPaneTitleActivate),
            @ptrCast(ctx),
            @ptrCast(cast.destroyCtx(Window.PaneTitleCtx)),
            c.G_CONNECT_DEFAULT,
        );

        c.gtk_popover_popup(@ptrCast(popover));
        _ = c.gtk_widget_grab_focus(entry);
    }

    const MuxRenameCtx = PaneTitleCtx;

    /// "Rename Session…" on a mux pane: popover entry pre-filled with
    /// the session name. Enter sends the rename to the daemon; the
    /// tab retitles only when the daemon's OK comes back.
    pub fn renameFocusedMuxSession(self: *Window) void {
        const pane = self.focusedPane() orelse return;
        const remote = pane.terminal.remote orelse return;

        const popover = c.gtk_popover_new();
        const entry = c.gtk_entry_new();
        c.gtk_entry_set_placeholder_text(@ptrCast(entry), "Session name");

        const z = self.allocator.allocSentinel(u8, remote.session.len, 0) catch null;
        if (z) |zz| {
            defer self.allocator.free(zz);
            @memcpy(zz, remote.session);
            c.gtk_editable_set_text(@ptrCast(entry), zz.ptr);
            c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
        }

        c.gtk_popover_set_child(@ptrCast(popover), entry);
        parentManualPopover(popover, @ptrCast(pane.surface.area));
        const w = c.gtk_widget_get_width(@ptrCast(pane.surface.area));
        const rect = c.GdkRectangle{
            .x = @divFloor(w, 2),
            .y = 1,
            .width = 1,
            .height = 1,
        };
        c.gtk_popover_set_pointing_to(@ptrCast(popover), &rect);

        const ctx = self.allocator.create(MuxRenameCtx) catch return;
        ctx.* = .{
            .pane_id = pane.id,
            .popover = popover,
            .allocator = self.allocator,
        };

        _ = c.g_signal_connect_data(
            entry,
            "activate",
            @ptrCast(&onMuxRenameActivate),
            @ptrCast(ctx),
            @ptrCast(cast.destroyCtx(Window.MuxRenameCtx)),
            c.G_CONNECT_DEFAULT,
        );

        c.gtk_popover_popup(@ptrCast(popover));
        _ = c.gtk_widget_grab_focus(entry);
    }

    /// "Set Subject…": a popover entry pre-filled with the subject of the
    /// peer running in the focused pane's session. Enter sends it to the
    /// daemon (empty clears it); the title follows the daemon's push.
    pub fn setFocusedPeerSubject(self: *Window) void {
        const pane = self.focusedPane() orelse return;
        if (pane.terminal.sessionPeer() == null) return;
        const popover = c.gtk_popover_new();
        const entry = c.gtk_entry_new();
        c.gtk_entry_set_placeholder_text(@ptrCast(entry), "What this session works on (empty = clear)");
        if (pane.terminal.peerSubject()) |cur| {
            if (self.allocator.dupeSentinel(u8, cur, 0) catch null) |zz| {
                defer self.allocator.free(zz);
                c.gtk_editable_set_text(@ptrCast(entry), zz.ptr);
                c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
            }
        }
        c.gtk_popover_set_child(@ptrCast(popover), entry);
        parentManualPopover(popover, @ptrCast(pane.surface.area));
        const w = c.gtk_widget_get_width(@ptrCast(pane.surface.area));
        const rect = c.GdkRectangle{ .x = @divFloor(w, 2), .y = 1, .width = 1, .height = 1 };
        c.gtk_popover_set_pointing_to(@ptrCast(popover), &rect);
        const ctx = self.allocator.create(PaneTitleCtx) catch return;
        ctx.* = .{ .pane_id = pane.id, .popover = popover, .allocator = self.allocator };
        _ = c.g_signal_connect_data(
            entry,
            "activate",
            @ptrCast(&onPeerSubjectActivate),
            @ptrCast(ctx),
            @ptrCast(cast.destroyCtx(Window.PaneTitleCtx)),
            c.G_CONNECT_DEFAULT,
        );
        c.gtk_popover_popup(@ptrCast(popover));
        _ = c.gtk_widget_grab_focus(entry);
    }

    /// "Kill Session" on a mux pane: tell the daemon to tear the
    /// session down, then close the pane. The daemon's GONE broadcast
    /// covers any other client attached to the same session.
    pub fn killFocusedMuxSession(self: *Window) void {
        const pane = self.focusedPane() orelse return;
        const remote = pane.terminal.remote orelse return;
        if (!remote.closed and remote.connected) {
            remote.conn.sendKill(.{
                .name = remote.session,
                .origin_id = remote.origin_id,
            }) catch {};
        }
        self.closeFocusedPane();
    }

    /// Bump the focused pane's font size by `delta` points (clamped
    /// 6..72) and rebuild the atlas. -1 / +1 / reset are exposed via
    /// Ctrl+- / Ctrl+= / Ctrl+0.
    pub fn adjustFocusedFontSize(self: *Window, delta: i32) void {
        const pane = self.focusedPane() orelse return;
        // A visible non-terminal face owns the zoom; resizing the
        // hidden terminal behind it would be invisible and surprising.
        if (pane.faceZoom(delta, false)) return;
        const new: i32 = @as(i32, @intCast(pane.surface.font_size)) + delta;
        const clamped: u16 = @intCast(std.math.clamp(new, 6, 72));
        if (clamped == pane.surface.font_size) return;
        pane.setFontSize(clamped);
    }

    pub fn resetFocusedFontSize(self: *Window) void {
        const pane = self.focusedPane() orelse return;
        if (pane.faceZoom(0, true)) return;
        const base = self.config.profileSettings(pane.active_profile orelse "").font_size;
        if (pane.surface.font_size == base) return;
        pane.setFontSize(base);
    }

    const PromptDir = enum { prev, next };

    fn jumpPromptOnFocused(self: *Window, dir: PromptDir) void {
        const pane = self.focusedPane() orelse return;
        const screen = pane.terminal.screen;
        _ = switch (dir) {
            .prev => screen.jumpPrevPrompt(),
            .next => screen.jumpNextPrompt(),
        };
        c.gtk_gl_area_queue_render(@ptrCast(pane.surface.area));
    }

    /// The pane keyboard focus sits in, or null when there is none. A
    /// focus widget GTK has not yet moved out of an unparented subtree
    /// (a popover torn down before the after-paint focus move) has no
    /// root and belongs to no pane; it is reported as no focus rather
    /// than walked, so callers fall back instead of silently doing
    /// nothing.
    pub fn focusedPane(self: *Window) ?*Pane {
        const focus = c.gtk_window_get_focus(@ptrCast(self.app_window)) orelse return null;
        if (c.gtk_widget_get_root(focus) == null) return null;
        return self.paneForWidget(focus);
    }

    /// The pane a person means in this window: the focused one, else, while a search bar or the sidebar has the focus,
    /// the one the selected tab was last focused on. Null in a window without tabs.
    pub fn currentPane(self: *Window) ?*Pane {
        return self.focusedPane() orelse self.selectedTabPane();
    }

    /// The pane owning `widget`. Matching the GLArea alone is not
    /// enough: a pane wearing the browser face has focus on a browser
    /// widget, so climb to the wrapper each pane owns.
    pub fn paneForWidget(self: *Window, widget: *c.GtkWidget) ?*Pane {
        var w: ?*c.GtkWidget = widget;
        while (w) |cur| : (w = c.gtk_widget_get_parent(cur)) {
            for (self.panes.items) |p| {
                if (@intFromPtr(p.surface.area) == @intFromPtr(cur)) return p;
                if (@intFromPtr(p.widget()) == @intFromPtr(cur)) return p;
            }
        }
        return null;
    }

    const PaneDir = enum { prev, next };

    /// Cycle keyboard focus through panes inside the current tab.
    /// Wraps at either end. With the keyboard in no pane, the menu bar's
    /// say, it goes on from the one used last.
    fn cyclePane(self: *Window, dir: PaneDir) void {
        const page = c.adw_tab_view_get_selected_page(self.tab_view) orelse return;
        const root = c.adw_tab_page_get_child(page) orelse return;
        var in_tab: std.ArrayList(*Pane) = .empty;
        defer in_tab.deinit(self.allocator);
        for (self.panes.items) |p| {
            if (widgetIsAncestor(@ptrCast(root), @ptrCast(p.widget()))) {
                in_tab.append(self.allocator, p) catch return;
            }
        }
        if (in_tab.items.len <= 1) return;
        const focused = self.focusedPane() orelse self.selectedTabPane();
        const idx = for (in_tab.items, 0..) |p, i| {
            if (p == focused) break i;
        } else 0;
        const n = in_tab.items.len;
        const next = switch (dir) {
            .next => (idx + 1) % n,
            .prev => (idx + n - 1) % n,
        };
        in_tab.items[next].grabFocus();
    }

    /// Insert a new tab into self.tab_view, honouring the
    /// `new_tab_after_current` config: at the end (default) or
    /// immediately after the currently-selected page. Returns the
    /// AdwTabPage so callers can set its title/tooltip.
    /// `at_end` forces an append regardless of the `new_tab_after_current`
    /// preference — used by layout restore, which must preserve the saved
    /// tab order (insert-after-current would reverse a bulk load).
    pub fn appendOrInsertTab(self: *Window, child: *c.GtkWidget, tree_root: PaneTree.Node, at_end: bool) *c.AdwTabPage {
        const page = blk: {
            if (!at_end and self.config.new_tab_after_current) {
                const sel = c.adw_tab_view_get_selected_page(self.tab_view);
                if (sel != null) {
                    const idx = c.adw_tab_view_get_page_position(self.tab_view, sel);
                    if (c.adw_tab_view_insert(self.tab_view, child, idx + 1)) |p| break :blk p;
                }
            }
            break :blk c.adw_tab_view_append(self.tab_view, child).?;
        };
        // Stable id for remote-control addressing, stored on the
        // GObject (survives reorder; pages are never re-tagged).
        c.g_object_set_data(@ptrCast(@alignCast(page)), "sketerm-tab-id", @ptrFromInt(next_tab_id));
        next_tab_id += 1;
        self.attachTabTree(page, tree_root);
        self.last_created_page = page;
        // A tab the user just asked for becomes the current one —
        // AdwTabView selects nothing on append, so without this the new
        // tab (and the tree-sidebar row that mirrors it) opened behind
        // the old one and keyboard focus stayed on the "+" button.
        // `at_end` marks the bulk paths (layout restore), which pick
        // their own selection once every tab exists.
        if (!at_end) c.adw_tab_view_set_selected_page(self.tab_view, page);
        return page;
    }

    fn onTabButton(button: *c.AdwTabButton, overview: ?*anyopaque) callconv(.c) void {
        taboverview.open(@ptrCast(@alignCast(overview)), c.adw_tab_button_get_view(button) orelse return);
    }

    fn onOverviewOpen(overview: *c.AdwTabOverview, _: *c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
        const root = c.gtk_widget_get_root(@ptrCast(@alignCast(overview))) orelse return;
        const render_kick = @import("../util/render_kick.zig");
        // Overview scales/caches page snapshots; do not let those snapshots
        // retain live offload surfaces while sibling pages keep painting.
        if (c.adw_tab_overview_get_open(overview) != 0)
            render_kick.dialogPresented(@ptrCast(@alignCast(root)))
        else
            render_kick.onDialogClosed(null, @ptrCast(root));
    }

    /// AdwTabOverview "create-tab": the "+" tile in the overview.
    /// Must return the new page so the overview can select it.
    fn onOverviewCreateTab(_: *c.AdwTabOverview, user: ?*anyopaque) callconv(.c) ?*c.AdwTabPage {
        const self = cast.userData(Window, user);
        self.last_created_page = null;
        self.newTerminalTab() catch |err| {
            logActionError("overview_create_tab", err);
            return null;
        };
        return self.last_created_page;
    }

    /// Attach the pane-tree model to a tab page. Best-effort on OOM
    /// (queries fall back gracefully on a missing tree).
    pub fn attachTabTree(self: *Window, page: *c.AdwTabPage, root: PaneTree.Node) void {
        const t = self.allocator.create(PaneTree) catch return;
        t.* = .{ .allocator = self.allocator, .root = root };
        c.g_object_set_data(@ptrCast(@alignCast(page)), TAB_TREE_KEY, @ptrCast(t));
    }

    pub fn tabTreeOf(page: *c.AdwTabPage) ?*PaneTree {
        const p = c.g_object_get_data(@ptrCast(@alignCast(page)), TAB_TREE_KEY) orelse return null;
        return @ptrCast(@alignCast(p));
    }

    /// Free a page's tree model — call ONLY on true tab teardown
    /// (close/shutdown), never on cross-window transfer (the qdata
    /// must travel with the page).
    pub fn freeTabTree(self: *Window, page: *c.AdwTabPage) void {
        if (tabTreeOf(page)) |t| {
            t.deinit();
            self.allocator.destroy(t);
            c.g_object_set_data(@ptrCast(@alignCast(page)), TAB_TREE_KEY, null);
        }
    }

    // ── Remote control (sketerm cli): split out to ui/remotectl.zig ──
    // Aliased like the muxtabs split.
    const remotectl = @import("remotectl.zig");
    pub const allocPaneId = remotectl.allocPaneId;
    pub const paneById = remotectl.paneById;
    pub const liveWindows = remotectl.liveWindows;
    pub const windowForPane = remotectl.windowForPane;
    pub const windowById = remotectl.windowById;
    pub const PaneRef = remotectl.PaneRef;
    pub const detachWindowSignals = remotectl.detachWindowSignals;
    pub const findPaneAcrossWindows = remotectl.findPaneAcrossWindows;
    pub const paneBySession = remotectl.paneBySession;
    pub const mintUdpTicket = remotectl.mintUdpTicket;
    pub const canMintUdpTicket = remotectl.canMintUdpTicket;
    pub const TabRef = remotectl.TabRef;
    const registerNotifySlot = remotectl.registerNotifySlot;
    const dropNotifySlotsForPane = remotectl.dropNotifySlotsForPane;
    const ipcDispatchTrampoline = remotectl.ipcDispatchTrampoline;

    // ── Durable tabs + app sessions: split out to ui/muxtabs.zig ──
    // Aliased so `self.method()` call sites and Window.Type references
    // keep working unchanged on both sides of the split.
    const muxtabs = @import("muxtabs.zig");
    pub const attachSessionByHost = muxtabs.attachSessionByHost;
    pub const focusPaneTab = muxtabs.focusPaneTab;
    pub const newDurableTab = muxtabs.newDurableTab;
    pub const newDurableSessionAt = muxtabs.newDurableSessionAt;
    pub const newDurableSession = muxtabs.newDurableSession;
    pub const attachMuxTab = muxtabs.attachMuxTab;
    pub const sessionShown = muxtabs.sessionShown;
    pub const sessionPlacement = muxtabs.sessionPlacement;
    pub const escalateTablessSession = muxtabs.escalateTablessSession;
    pub const attachAllSessions = muxtabs.attachAllSessions;
    pub const focusOrAttachSession = muxtabs.focusOrAttachSession;
    pub const AppSession = muxtabs.AppSession;
    pub const launchRemoteAppSession = muxtabs.launchRemoteAppSession;
    pub const Lease = muxtabs.Lease;
    pub const attachMux = muxtabs.attachMux;
    const muxConnect = muxtabs.muxConnect;
    const makeRemotePaneFromSnap = muxtabs.makeRemotePaneFromSnap;
    const restoreMuxPane = muxtabs.restoreMuxPane;
    const MuxRestoreJob = muxtabs.MuxRestoreJob;
    const startMuxRestoreJob = muxtabs.startMuxRestoreJob;
    const muxRestoreJobFor = muxtabs.muxRestoreJobFor;
    const attachMuxLease = muxtabs.attachMuxLease;

    /// Carry a pane's per-pane shader choice onto its in-place
    /// replacement, so a mux takeover or a detach-to-shell doesn't
    /// silently snap the shader back to the profile/global default.
    /// Mirrors the layout save/restore precedence (preset, then an
    /// explicit pick, then a sticky clear); `new` already had the
    /// default applied by its config push, so this is an override.
    pub fn transferPaneShader(self: *Window, old: *Pane, new: *Pane) void {
        if (old.surface.preset_name) |pn| {
            if (self.applyShaderPresetByName(new, pn)) return;
        }
        if (old.surface.custom_shader_user) {
            if (old.surface.custom_shader_path) |sp| {
                _ = new.setCustomShader(sp, self.config.custom_shader_animation, true);
                return;
            }
        }
        if (old.surface.shader_cleared) new.clearShader();
    }

    /// Put `pane` into `old`'s slot — tree model and widget tree in
    /// the same function — then unlist `old` (its teardown is
    /// deferred past GTK's destroy chain). Shared by the mux takeover
    /// and the detach-to-local-shell path.
    pub fn swapPaneInPlace(self: *Window, old: *Pane, pane: *Pane) !*c.AdwTabPage {
        // Resolve BOTH failure conditions before touching anything: an
        // error after the model swap would leave the model pointing at a
        // pane the widget tree doesn't have (and the caller then frees that
        // pane, leaving the model holding freed memory).
        const page = tabPageForPane(self, old) orelse return error.PaneHasNoTab;
        const old_w = old.widget();
        const parent = c.gtk_widget_get_parent(old_w) orelse return error.PaneHasNoTab;
        // Preserve the user's per-pane shader across the swap (old's
        // Zig-side shader fields stay valid until the deferred unlist).
        self.transferPaneShader(old, pane);
        // Mirror in the tree model: the new pane takes the old
        // leaf's slot in place.
        if (tabTreeOf(page)) |t| {
            t.replaceLeaf(old, pane) catch
                std.debug.print("sketerm: tree model takeover desync (leaf not found)\n", .{});
        }
        const is_paned = c.g_type_check_instance_is_a(
            @ptrCast(@alignCast(parent)),
            c.gtk_paned_get_type(),
        ) != 0;
        // Drop the new pane into the old one's slot. Replacing /
        // removing the child destroys old_w's widget subtree;
        // Zig-side teardown is deferred below — but every face must
        // be severed BEFORE the destroy, or its still-connected
        // handlers fire against the dangling GLArea in the gap.
        old.severFaces();
        self.sidebarRefresh();
        if (is_paned) {
            if (c.gtk_paned_get_start_child(@ptrCast(parent)) == old_w) {
                c.gtk_paned_set_start_child(@ptrCast(parent), pane.widget());
            } else {
                c.gtk_paned_set_end_child(@ptrCast(parent), pane.widget());
            }
        } else {
            c.gtk_box_remove(@ptrCast(parent), old_w);
            c.gtk_box_append(@ptrCast(parent), pane.widget());
        }

        self.unlistPane(old);
        return page;
    }

    /// Detach a remote (mux) pane back into a fresh local shell in
    /// the same slot — the session keeps running on the daemon; the
    /// pane does NOT close (tmux semantics: detach lands you in a
    /// shell). Also the landing path when a remote session ends or
    /// the connection drops. Falls back to closing the pane only if
    /// the local shell spawn itself fails.
    pub fn detachPaneToShell(self: *Window, pane: *Pane) void {
        if (pane.terminal.remote == null or deferPaneDiscard(self, pane, .detach)) return;
        self.detachPaneToShellNow(pane);
    }

    fn detachPaneToShellNow(self: *Window, pane: *Pane) void {
        if (pane.terminal.remote == null) return;
        self.shellInPlace(pane, null, null);
    }

    /// Put a new shell of this computer in the place of `pane`.
    fn shellInPlace(self: *Window, pane: *Pane, cwd: ?[]const u8, profile: ?[]const u8) void {
        const fresh = self.spawnShellPaneOpts(cwd, profile) catch {
            std.debug.print("sketerm: detach: local shell spawn failed — closing pane\n", .{});
            self.closePaneUnprompted(pane);
            return;
        };
        const page = self.swapPaneInPlace(pane, fresh) catch {
            // No tab slot to land in (mid-teardown) — drop the fresh
            // pane again and close the remote one.
            self.unlistPane(fresh);
            self.closePaneUnprompted(pane);
            return;
        };
        // The "⌁ session @ host" title is stale now; hand the tab
        // back to OSC tracking unless the user renamed it.
        if (c.g_object_get_data(@ptrCast(@alignCast(page)), "sketerm-title-locked") == null) {
            var num_buf: [32]u8 = undefined;
            self.tab_counter += 1;
            const t = std.fmt.bufPrintSentinel(&num_buf, "Tab {d}", .{self.tab_counter}, 0) catch "shell";
            c.adw_tab_page_set_title(page, t.ptr);
            c.adw_tab_page_set_tooltip(page, t.ptr);
        }
        _ = c.gtk_widget_grab_focus(@ptrCast(fresh.surface.area));
    }

    /// A forwarded app (`sketerm app`) exited before ever showing a
    /// window — almost always a failed launch. Keep the pane and its
    /// now-frozen log on screen (the user's only diagnostic) instead of
    /// detaching to a shell, and retitle the tab to flag the exit. The
    /// user reads the log and closes the tab manually.
    pub fn holdExitedAppPane(self: *Window, pane: *Pane, status: i32) void {
        std.debug.print("sketerm: forwarded app exited ({d}) without opening a window — holding pane so the log stays visible\n", .{status});
        const page = tabPageForPane(self, pane) orelse return;
        var buf: [96:0]u8 = undefined;
        const t = std.fmt.bufPrintSentinel(&buf, "app exited ({d})", .{status}, 0) catch "app exited";
        c.adw_tab_page_set_title(page, t.ptr);
        c.adw_tab_page_set_tooltip(page, "The app exited without opening a window here. " ++
            "Single-instance apps hand off to an already-running instance " ++
            "(its window opened THERE); otherwise the launch failed — " ++
            "see the log in this tab.");
        if (page != c.adw_tab_view_get_selected_page(self.tab_view))
            c.adw_tab_page_set_needs_attention(page, 1);
    }

    pub fn holdUnavailableAppPane(self: *Window, pane: *Pane) void {
        const page = tabPageForPane(self, pane) orelse return;
        c.adw_tab_page_set_title(page, "app session unavailable");
        c.adw_tab_page_set_tooltip(page, "The remote daemon no longer has this app session. Its last log remains in this tab.");
        if (page != c.adw_tab_view_get_selected_page(self.tab_view))
            c.adw_tab_page_set_needs_attention(page, 1);
    }

    /// The session of `pane` is over in this window, whose text stays until its user has read it.
    fn onSessionLost(ctx: ?*anyopaque, pane: *Pane) void {
        const self = cast.userData(Window, ctx);
        if (pane.terminal.remote) |r| @import("machinewatch.zig").askAgain(r.host orelse "");
        const page = tabPageForPane(self, pane) orelse return;
        if (page != c.adw_tab_view_get_selected_page(self.tab_view)) c.adw_tab_page_set_needs_attention(page, 1);
    }

    /// Open the session of `pane` again when it still runs, else a shell where it was: on its computer, in its folder,
    /// and under its name when that is one that was given.
    fn onBeginAgain(ctx: ?*anyopaque, pane: *Pane) void {
        const self = cast.userData(Window, ctx);
        const remote = pane.terminal.remote orelse return;
        if (remote.over == .crashed and remote.host == null and @import("../mux/sessname.zig").isMinted(remote.session)) {
            if (!deferPaneDiscard(self, pane, .new_shell)) self.newShellNow(pane);
            return;
        }
        // Editor text that is not saved keeps its pane: the shell then gets a tab of its own.
        const started = muxtabs.AttachJob.start(self, .{
            .host = remote.host,
            .session = remote.session,
            .placement = .{ .takeover = pane.id },
            .fresh = muxtabs.FreshShell.of(self, pane.active_profile orelse "", remote.session, pane.terminal.cwd orelse ""),
        }, onBegunAgain, if (remote.ephemeral) @ptrCast(self) else null);
        if (started) pane.setOverBusy(true) else showToast(self, "Out of memory");
    }

    fn newShellNow(self: *Window, pane: *Pane) void {
        self.shellInPlace(pane, pane.terminal.cwd, pane.active_profile);
    }

    /// `owned` is not null when the session ends with its tab: what is opened again does too.
    fn onBegunAgain(owned: ?*anyopaque, job: *muxtabs.AttachJob) void {
        const win = job.targetWindow() orelse return;
        if (job.finish()) {
            const ref = remotectl.livePaneById(job.pane_id orelse return) orelse return;
            if (owned != null) if (ref.pane.terminal.remote) |r| {
                r.ephemeral = true;
            };
            return;
        }
        const crashed = if (remotectl.livePaneById(job.placement.takeover)) |ref| over: {
            ref.pane.setOverBusy(false);
            break :over if (ref.pane.terminal.remote) |r| r.over == .crashed else false;
        } else false;
        var buf: [320]u8 = undefined;
        const why = job.failureReason();
        showToast(win, std.fmt.bufPrint(&buf, "{s}: {s}", .{
            if (crashed) "A new shell could not be started" else "The session could not be opened",
            if (why.len > 0) why else "its computer did not answer",
        }) catch return);
    }

    // ── Background layer (image / gradient) ─────────────────────

    /// Locate the shell-integration script directory (shared
    /// resolution in util/shellintegration.zig) and cache the
    /// per-shell script + shim paths. Missing dir = feature
    /// silently off.
    pub fn resolveShellIntegration(self: *Window) void {
        self.shell_integration.deinit(self.allocator);
        self.shell_integration = shellintegration.Cache.init(self.allocator);
    }

    /// Pick the injection setup for the program being spawned, or
    /// null (no injection) for shells we don't auto-integrate.
    pub fn shellIntegrationFor(self: *const Window, argv0: [*:0]const u8) ?@import("../pty.zig").ShellIntegration {
        if (!self.config.shell_integration) return null;
        const got = self.shell_integration.pick(std.mem.span(argv0)) orelse return null;
        return .{
            .kind = switch (got.kind) {
                .zsh => .zsh,
                .fish => .fish,
                .bash => .bash,
            },
            .script = got.script.ptr,
            .shim_dir = got.shim.ptr,
        };
    }

    // ── Per-tab colours ──────────────────────────────────────────

    /// Tell the compositor that our content is no longer opaque when
    /// background_opacity < 1.0. Only takes effect under Wayland with
    /// a compositor that honours surface alpha (KWin / Mutter do).
    /// X11 ignores opaque regions silently.
    ///
    /// Caveat: once we override the region, GTK's auto-tracking is
    /// permanently bypassed for this surface. Live-toggling back to
    /// 1.0 won't reinstate compositor optimisations until the window
    /// is recreated. We document this and accept it.
    pub fn refreshOpaqueRegion(self: *Window) void {
        if (self.config.background_opacity >= 0.999) return;
        const native = c.gtk_widget_get_native(self.app_window);
        if (native == null) return;
        const surface = c.gtk_native_get_surface(@ptrCast(@alignCast(native)));
        if (surface == null) return;
        // NULL region → "nothing in this surface is opaque" → the
        // compositor blends every pixel against what's behind us.
        c.gdk_surface_set_opaque_region(surface, null);
    }

    /// Broadcast user input from `source` across the broadcast set,
    /// per the current groupsend mode. ALWAYS writes to source first
    /// (so the typing pane sees its own keystrokes immediately).
    /// Mouse selections / paste interactions on receivers should not
    /// fire from here — only keystrokes route through this path.
    pub fn broadcastBytes(self: *Window, source: *Terminal, bytes: []const u8) void {
        // Source always gets the bytes — direct PTY write to avoid
        // re-entering the broadcast sink.
        source.writeRaw(bytes);

        if (self.groupsend == .off) return;

        for (self.terminals.items) |t| {
            if (t == source) continue;
            switch (self.groupsend) {
                .off => unreachable,
                .all => t.writeRaw(bytes),
                .group => {
                    // Find the source pane's group + this pane's group.
                    const src_group: ?[]const u8 = self.groupForTerminal(source);
                    const dst_group: ?[]const u8 = self.groupForTerminal(t);
                    if (src_group) |sg| {
                        if (dst_group) |dg| {
                            if (std.mem.eql(u8, sg, dg)) t.writeRaw(bytes);
                        }
                    }
                },
            }
        }
    }

    fn groupForTerminal(self: *Window, term: *Terminal) ?[]const u8 {
        for (self.panes.items) |p| {
            if (p.terminal == term) return p.group;
        }
        return null;
    }

    /// Cycle the broadcast mode (off → group → all → off). UI binds
    /// this to Ctrl+Shift+G via the Action enum.
    pub fn cycleGroupSend(self: *Window) void {
        self.groupsend = switch (self.groupsend) {
            .off => .group,
            .group => .all,
            .all => .off,
        };
        self.refreshBroadcastSink();
        // Visual indicator on the focused pane: queue a draw so
        // the titlebar's broadcast CSS class refresh is immediate.
        for (self.panes.items) |p| {
            self.applyBroadcastCss(p);
            c.gtk_widget_queue_draw(p.widget());
        }
        self.refreshWindowTitle();
    }

    /// Re-render the window title; the broadcast suffix (visible
    /// regardless of `show_titlebar`) is appended by setWindowTitleText.
    fn refreshWindowTitle(self: *Window) void {
        termsinks_mod.refreshWindowTitle(self);
    }

    /// Set the GTK window title to `base` plus the broadcast suffix.
    /// The suffix is the one thing that must survive whatever supplies
    /// the base — a fixed name, a file-manager identity, or a rendered
    /// title template.
    pub fn setWindowTitleText(self: *Window, base: []const u8) void {
        const suffix: []const u8 = switch (self.groupsend) {
            .off => "",
            .group => " — broadcast: group",
            .all => " — broadcast: all",
        };
        // title_base as the fallback, not a literal: a file-manager
        // window keeps its own name when a template renders empty.
        const text = if (base.len > 0) base else self.title_base;
        var buf: [640:0]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ text, suffix }, 0) catch return;
        c.gtk_window_set_title(@ptrCast(self.app_window), title.ptr);
    }

    /// Wire / unwire each Terminal's broadcast_sink based on the
    /// current groupsend mode. Off = no sink installed (direct writes).
    pub fn refreshBroadcastSink(self: *Window) void {
        const sink: ?*const fn (ctx: ?*anyopaque, source: *Terminal, bytes: []const u8) void = if (self.groupsend == .off) null else termsinks_mod.broadcastSinkFn;
        for (self.terminals.items) |t| {
            t.broadcast_sink = sink;
            t.broadcast_ctx = if (sink != null) @ptrCast(self) else null;
        }
    }

    pub fn applyBroadcastCss(self: *Window, p: *Pane) void {
        if (p.titlebar.box) |tb| {
            const w: *c.GtkWidget = @ptrCast(@alignCast(tb));
            if (self.groupsend != .off) {
                c.gtk_widget_add_css_class(w, "sketerm-broadcast");
            } else {
                c.gtk_widget_remove_css_class(w, "sketerm-broadcast");
            }
        }
    }

    /// Stay-above-other-windows hint. GTK4 dropped the X11-era
    /// `gtk_window_set_keep_above`; on modern Wayland clients can't
    /// request this directly. We log a one-time hint pointing the
    /// user at their compositor's window-rules feature and remember
    /// the setting so config round-trips.
    pub fn setAlwaysOnTop(self: *Window, on: bool) void {
        _ = self;
        if (!on) return;
        if (always_on_top_warned) return;
        always_on_top_warned = true;
        std.debug.print(
            \\sketerm: always_on_top: GTK4 doesn't expose a "keep above" API.
            \\  Set this via your compositor's window rules:
            \\    KDE Plasma: System Settings → Window Management → Window Rules
            \\    GNOME:      gnome-tweaks → Workspaces (or `wmctrl -r sketerm -b add,above`)
            \\
        , .{});
    }

    /// Move the tab bar to the top or bottom of the toolbar view.
    /// Idempotent — safe to call when the bar is already there.
    pub fn setTabPosition(self: *Window, pos: @import("../config.zig").TabPosition) void {
        // Remove from whichever bar holds it now (Adw allows safe
        // removal from top OR bottom regardless of current location).
        c.adw_toolbar_view_remove(@ptrCast(@alignCast(self.toolbar_view)), self.tab_bar);
        switch (pos) {
            .top => c.adw_toolbar_view_add_top_bar(@ptrCast(@alignCast(self.toolbar_view)), self.tab_bar),
            .bottom => c.adw_toolbar_view_add_bottom_bar(@ptrCast(@alignCast(self.toolbar_view)), self.tab_bar),
        }
    }

    /// Close a SPECIFIC pane (exit_action=close, `cli close-pane`, the
    /// MCP close_pane tool, a detached panel tab). Callers that already
    /// know which pane they mean must use this rather than focusing the
    /// pane and calling closeFocusedPane: a `grab_focus` does not move
    /// focus onto a widget in a background tab, behind a browser/editor
    /// face, or inside a subtree hidden by zoom, so that route closed
    /// whatever happened to be focused instead, or nothing at all.
    ///
    /// Unsaved editor buffers on the pane ask first, so the pane can
    /// still be there when this returns.
    pub fn closePane(self: *Window, target: *Pane) void {
        if (deferPaneDiscard(self, target, .close)) return;
        self.closePaneImpl(target);
    }

    /// Close whichever pane holds keyboard focus; a no-op when focus is
    /// not on a pane.
    pub fn closeFocusedPane(self: *Window) void {
        const focus = c.gtk_window_get_focus(@ptrCast(self.app_window)) orelse return;
        const pane = self.paneForWidget(focus) orelse return;
        self.closePane(pane);
    }

    /// Remove `pane` from its tab: the sibling subtree takes the
    /// collapsing GtkPaned's place, or the whole tab closes when the
    /// pane was the last one in it. The one body both entry points run,
    /// because the widget surgery and the tree model's `removeLeaf`
    /// must stay in the same function.
    fn closePaneImpl(self: *Window, pane: *Pane) void {
        const w = pane.widget();
        const parent = c.gtk_widget_get_parent(w) orelse return;
        // Resolve the page BEFORE the widget surgery below detaches
        // the pane from it — needed for the tree-model update and for
        // the last-pane-in-tab close below.
        const tree_page = tabPageForPane(self, pane);

        const is_paned = c.g_type_check_instance_is_a(
            @ptrCast(@alignCast(parent)),
            c.gtk_paned_get_type(),
        ) != 0;

        if (!is_paned) {
            // Last pane in tab: close the whole tab. Its OWN page, not
            // the selected one -- the pane may sit in a background tab.
            const page = tree_page orelse return;
            _ = c.adw_tab_view_close_page(self.tab_view, page);
            return;
        }

        const start = c.gtk_paned_get_start_child(@ptrCast(parent));
        const end = c.gtk_paned_get_end_child(@ptrCast(parent));
        const sibling = if (start == w) end else start;
        if (sibling == null) return;

        // Take an explicit ref on sibling — detaching from the paned
        // drops the paned's only ref, which would destroy the widget
        // before we can re-parent it. Same pattern splitFocused uses
        // around its reparent. (Don't lose this — symptom is the
        // entire tab going blank when closing a split pane.)
        _ = c.g_object_ref(@ptrCast(@alignCast(sibling.?)));
        defer c.g_object_unref(@ptrCast(@alignCast(sibling.?)));

        // Also ref the paned itself so removing it from the grandparent
        // (gtk_box_remove / gtk_paned_set_*_child(..., new)) doesn't
        // destroy it before we're done detaching the closing pane's
        // child relationship. Otherwise w could be torn down via the
        // paned's destructor mid-cleanup.
        _ = c.g_object_ref(@ptrCast(@alignCast(parent)));
        defer c.g_object_unref(@ptrCast(@alignCast(parent)));

        // The widget surgery below destroys the pane's GLArea while
        // Pane.deinit is still an idle away — sever every face first,
        // so nothing (IM commit/preedit, browser fd watch, editor
        // shortcut restore) fires against dead widgets in that gap.
        pane.severFaces();
        self.sidebarRefresh();

        // Detach sibling from paned.
        if (start == w) {
            c.gtk_paned_set_end_child(@ptrCast(parent), null);
        } else {
            c.gtk_paned_set_start_child(@ptrCast(parent), null);
        }

        // Replace paned with sibling in grandparent.
        const gp = c.gtk_widget_get_parent(parent) orelse return;
        const gp_is_paned = c.g_type_check_instance_is_a(
            @ptrCast(@alignCast(gp)),
            c.gtk_paned_get_type(),
        ) != 0;

        if (gp_is_paned) {
            const gp_start = c.gtk_paned_get_start_child(@ptrCast(gp));
            if (gp_start == parent) {
                c.gtk_paned_set_start_child(@ptrCast(gp), sibling);
            } else {
                c.gtk_paned_set_end_child(@ptrCast(gp), sibling);
            }
        } else {
            c.gtk_box_remove(@ptrCast(gp), parent);
            c.gtk_box_append(@ptrCast(gp), sibling);
        }

        // Clean up. Terminal.deinit kills worker + closes PTY.
        // Pane.deinit frees Zig-side state; GL resources are tied
        // to the GL context which GTK tears down on unparent.
        // Defer the actual `Pane.deinit` / `Terminal.deinit` to a
        // `g_idle_add` so the trailing widget-destroy chain can fire
        // its controller / signal-closure cleanups before Pane teardown.
        // Mirror the collapse in the tab's tree model.
        var focus_hint: ?*Pane = null;
        if (tree_page) |page| {
            if (tabTreeOf(page)) |t| {
                if (t.removeLeaf(pane)) |r| {
                    focus_hint = r.focus_hint;
                } else |_| {
                    std.debug.print("sketerm: tree model close desync (leaf not found)\n", .{});
                }
            }
        }

        // The search bar / hint mode hold raw pane pointers — drop
        // them before the pane is freed.
        self.unlistPane(pane);

        // Move focus to the first pane of the surviving sibling
        // subtree (model hint) — without this, focus can land on the
        // now-empty GtkPaned wrapper and keypresses go nowhere.
        if (focus_hint) |fp| {
            fp.grabFocus();
        } else if (sibling) |sib| {
            for (self.panes.items) |p| {
                if (widgetIsAncestor(@ptrCast(sib), @ptrCast(p.widget()))) {
                    p.grabFocus();
                    break;
                }
            }
        }

        self.verifyAllTabs();
    }

    /// Open the focused pane's scrollback + screen in a pager tab.
    /// Kitty's show_scrollback: dump to a 0600 temp file, spawn
    /// `less -R +G <file>` (or `$PAGER <file>`) in a new tab; the
    /// wrapping `sh -c` rm's the file once the pager exits.
    pub fn openScrollbackPager(self: *Window) void {
        const pane = self.focusedPane() orelse return;
        const screen = pane.terminal.screen;
        const text = screen.extractScrollback(self.allocator) catch return;
        defer self.allocator.free(text);

        const dir = @import("../util/profile.zig").getenv("XDG_RUNTIME_DIR") orelse "/tmp";
        var path_buf: [512]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(
            &path_buf,
            "{s}/sketerm-scrollback-{d}-{d}.txt",
            .{ dir, c.getpid(), @import("../util/profile.zig").milliTimestamp() },
            0,
        ) catch return;

        const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o600));
        if (fd < 0) return;
        var off: usize = 0;
        while (off < text.len) {
            const n = c.write(fd, text.ptr + off, text.len - off);
            if (n <= 0) {
                _ = c.close(fd);
                _ = c.unlink(path.ptr);
                return;
            }
            off += @intCast(n);
        }
        if (c.close(fd) != 0) {
            _ = c.unlink(path.ptr);
            return;
        }

        // $PAGER overrides; default matches kitty (-R raw colours,
        // +G jump to end). The path is single-quoted — safe because
        // we generated it from safe chars (XDG_RUNTIME_DIR/tmp +
        // pid + timestamp, no quotes possible).
        const pager = blk: {
            const env = @import("../util/profile.zig").getenv("PAGER") orelse break :blk "less -R +G";
            break :blk if (env.len == 0) "less -R +G" else env;
        };
        var cmd_buf: [1024]u8 = undefined;
        const cmd = std.fmt.bufPrintSentinel(
            &cmd_buf,
            "{s} '{s}'; rm -f '{s}'",
            .{ pager, path, path },
            0,
        ) catch {
            _ = c.unlink(path.ptr);
            return;
        };
        const argv = [_][*:0]const u8{ "/bin/sh", "-c", cmd.ptr };
        self.addTabInternal("Scrollback", &argv, null) catch |err| {
            _ = c.unlink(path.ptr);
            logActionError("show_scrollback", err);
        };
    }

    /// Show / hide the tab bar. Bound via keybind.toggle_tab_bar
    /// (no default — common terminator-style binding is Ctrl+Shift+B
    /// but we leave it user-configurable). This window keeps it so while
    /// tabs come and go, until it is toggled back or `show_tab_bar` changes.
    pub fn toggleTabBarVisibility(self: *Window) void {
        const show = c.gtk_widget_get_visible(self.tab_bar) == 0;
        self.tab_row_set = if (show == self.tabRowByItself()) null else show;
        self.refreshTabRow();
    }

    /// Jump to a specific tab by 0-based index. No-op if the index
    /// is out of range (fewer tabs than requested).
    pub fn gotoTab(self: *Window, index: c_int) void {
        const n = c.adw_tab_view_get_n_pages(self.tab_view);
        if (index < 0 or index >= n) return;
        const page = c.adw_tab_view_get_nth_page(self.tab_view, index);
        if (page == null) return;
        c.adw_tab_view_set_selected_page(self.tab_view, page);
    }

    /// Toggle the current tab's pinned state. Pinned tabs sit in a
    /// separate region at the start of the tab bar (AdwTabView
    /// native): close button is hidden, drag-reorder is restricted
    /// to among the pinned set.
    pub fn togglePinCurrentTab(self: *Window) void {
        const page = c.adw_tab_view_get_selected_page(self.tab_view) orelse return;
        const is_pinned = c.adw_tab_page_get_pinned(page) != 0;
        c.adw_tab_view_set_page_pinned(self.tab_view, page, if (is_pinned) 0 else 1);
    }

    // ── Tree-style tabs: wintabforest.zig ────────────────────────
    const wintabforest = @import("wintabforest.zig");
    pub const childInsertPos = wintabforest.childInsertPos;
    pub const forestChanged = wintabforest.forestChanged;
    pub const setTabCollapsed = wintabforest.setTabCollapsed;
    pub const closeTabSubtree = wintabforest.closeTabSubtree;
    pub const moveTabToNewWindow = wintabforest.moveTabToNewWindow;
    pub const tabForestReparent = wintabforest.tabForestReparent;
    pub const tabForestMoveNextTo = wintabforest.tabForestMoveNextTo;
    pub const toggleTabSidebarVisibility = wintabforest.toggleTabSidebarVisibility;
    pub const setTabSidebarVisible = wintabforest.setTabSidebarVisible;
    pub const browserPagesInSidebar = wintabforest.browserPagesInSidebar;
    pub const selectedTabPane = wintabforest.selectedTabPane;
    pub const sidebarGroup = wintabforest.sidebarGroup;
    pub const sidebarListsGroup = wintabforest.sidebarListsGroup;
    pub const webGroupChanged = wintabforest.webGroupChanged;
    pub const sidebarRefresh = wintabforest.sidebarRefresh;
    pub const sidebarRefreshSelection = wintabforest.sidebarRefreshSelection;
    pub const sidebarNoteWebTitle = wintabforest.sidebarNoteWebTitle;
    pub const sidebarNoteWebIcon = wintabforest.sidebarNoteWebIcon;
    pub const newTabInBrowser = wintabforest.newTabInBrowser;
    pub const collapseCurrentTab = wintabforest.collapseCurrentTab;
    pub const tabTreeStep = wintabforest.tabTreeStep;
    pub const pageTabAction = wintabforest.pageTabAction;
    pub const newWebTabFrom = wintabforest.newWebTabFrom;
    pub const newWebTabObserving = wintabforest.newWebTabObserving;
    pub const newWebTabForView = wintabforest.newWebTabForView;
};

fn onShortcut(ctx: ?*anyopaque, action: @import("input.zig").Action) void {
    const self = cast.userData(Window, ctx);
    if (self.folderTabAction(action) or self.pageTabAction(action)) return;
    switch (action) {
        // A browser owning the sidebar takes "new tab" for itself.
        .new_tab => self.newTabCommand() catch |err| logActionError("new_tab", err),
        .close_tab => self.closeCurrentTreeItem(),
        .next_tab => self.nextTab(),
        .prev_tab => self.prevTab(),
        .split_h => self.splitFocused(@intCast(c.GTK_ORIENTATION_HORIZONTAL)) catch |err| logActionError("split_h", err),
        .split_v => self.splitFocused(@intCast(c.GTK_ORIENTATION_VERTICAL)) catch |err| logActionError("split_v", err),
        .font_inc => self.adjustFocusedFontSize(1),
        .font_dec => self.adjustFocusedFontSize(-1),
        .font_reset => self.resetFocusedFontSize(),
        .search_open => self.openSearch(),
        .cross_search => @import("xsearch.zig").open(self) catch |err| logActionError("cross_search", err),
        .attach_all => _ = self.attachAllSessions(null),
        // The user asked for this one, so a silent no-op is a lie: a
        // toast on top of the log line, but still no dialog.
        .save_layout => @import("winsession.zig").saveNow(self.allocator) catch |err| {
            logActionError("save_layout", err);
            var msg: [160]u8 = undefined;
            showToast(self, std.fmt.bufPrint(&msg, "Could not save layout: {s}", .{@errorName(err)}) catch "Could not save layout");
        },
        .save_layout_as => self.saveLayoutAs(),
        .save_default_layout => self.saveDefaultLayout(),
        .load_layout => self.loadLayoutAs(),
        .prompt_prev => self.jumpPromptOnFocused(.prev),
        .prompt_next => self.jumpPromptOnFocused(.next),
        // tmux semantics: navigating away from a zoomed pane unzooms.
        .pane_prev => {
            self.unzoomPane();
            self.cyclePane(.prev);
        },
        .pane_next => {
            self.unzoomPane();
            self.cyclePane(.next);
        },
        .zoom_pane => self.toggleZoomPane(),
        .prefs_open => self.openPrefs(),
        .welcome_open => self.openWelcome(),
        .broadcast_cycle => self.cycleGroupSend(),
        .restore_closed_tab => self.restoreLastClosed(),
        .toggle_pin_tab => self.togglePinCurrentTab(),
        .toggle_tab_bar => self.toggleTabBarVisibility(),
        .toggle_tab_sidebar => self.toggleTabSidebarVisibility(),
        .tab_collapse => self.collapseCurrentTab(true),
        .tab_expand => self.collapseCurrentTab(false),
        .tab_tree_next => self.tabTreeStep(true),
        .tab_tree_prev => self.tabTreeStep(false),
        .reload_config => self.reloadConfigFromDisk(),
        .restart => @import("restart.zig").ask(),
        .launch_app => if (self.focusedPane()) |p| @import("app_launcher.zig").open(self, p),
        .app_windows => @import("machineswin.zig").open(self),
        .goto_tab_1 => self.gotoTab(0),
        .goto_tab_2 => self.gotoTab(1),
        .goto_tab_3 => self.gotoTab(2),
        .goto_tab_4 => self.gotoTab(3),
        .goto_tab_5 => self.gotoTab(4),
        .goto_tab_6 => self.gotoTab(5),
        .goto_tab_7 => self.gotoTab(6),
        .goto_tab_8 => self.gotoTab(7),
        .goto_tab_9 => self.gotoTab(8),
        .duplicate_tab => self.duplicateCurrentTab(),
        .detach_tab => self.detachCurrentTab(),
        .configure_shader => {
            if (!@import("shader_dialog.zig").open(self)) self.pickPaneShader();
        },
        .shader_preset_pick => self.openShaderPresetPicker(),
        .apply_profile => self.openApplyProfilePicker(),
        .show_scrollback => self.openScrollbackPager(),
        .new_durable_tab => self.newDurableTab(null) catch |err| logActionError("new_durable_tab", err),
        .new_browser_tab => self.newBrowserTab() catch |err| logActionError("new_browser_tab", err),
        .new_browser_split => self.newBrowserSplit(@intCast(c.GTK_ORIENTATION_HORIZONTAL)) catch |err| logActionError("new_browser_split", err),
        .new_web_tab => if (!self.newTabInBrowser())
            self.newWebTab() catch |err| logActionError("new_web_tab", err),
        .new_web_split => self.newWebSplit(@intCast(c.GTK_ORIENTATION_HORIZONTAL)) catch |err| logActionError("new_web_split", err),
        .new_incognito_web_tab => self.newIncognitoWebTab() catch |err| logActionError("new_incognito_web_tab", err),
        .new_tor_web_tab => self.newTorWebTab() catch |err| logActionError("new_tor_web_tab", err),
        .web_route_menu => self.webFaceAction(.route_menu),
        .web_route_direct => self.webFaceAction(.route_direct),
        .web_route_tor => self.webFaceAction(.route_tor),
        // Only reached when the focused pane shows NO web face (the
        // pane-local dispatch consumes it otherwise).
        .web_hints => showToast(self, "This pane shows no web page. Use New Web Tab."),
        // Reader mode belongs to the face, not the window; the window
        // only routes the action to the focused pane's web face.
        .web_reader => if (self.focusedPane()) |p| {
            if (@import("webface.zig").WebFace.fromPane(p)) |face|
                face.toggleReader()
            else
                showToast(self, "This pane has no web page. Use New Web Tab.");
        },
        .web_discard_background => self.discardBackgroundWebTabs(),
        .web_devtools => self.webFaceAction(.devtools),
        .web_print_pdf => self.webFaceAction(.print_pdf),
        .web_print => self.webFaceAction(.print),
        .web_fill_password => self.webFaceAction(.fill_password),
        .web_site_info => self.webFaceAction(.site_info),
        // Both windows work with no web pane in sight: they list the
        // daemon's store, and a row without a face to navigate opens a
        // new web tab.
        .web_history => @import("webhistory.zig").openHistory(self, self.focusedPane()),
        .web_bookmarks => @import("webhistory.zig").openBookmarks(self, self.focusedPane()),
        .web_extensions => @import("webext.zig").openManager(self.allocator, @ptrCast(@alignCast(self.app_window))),
        .web_userscripts => @import("webuserscripts.zig").openManager(self),
        .web_filter_lists => @import("webfilters.zig").openManager(self),
        .motion_trainer => @import("motiontrainer.zig").open(self.allocator, c.gtk_window_get_application(@ptrCast(self.app_window)), @ptrCast(self.app_window), .{}),
        .close_pane => self.closeFocusedPane(),
        // Only reached when the focused pane has NO browser face (the
        // pane-local dispatch consumes it otherwise): say so, rather
        // than let the action look broken.
        .toggle_browser_face => showToast(self, "This pane has no file browser. Use New File Browser Tab."),
        .new_editor_tab => self.newEditorTab() catch |err| logActionError("new_editor_tab", err),
        .new_editor_split => self.newEditorSplit(@intCast(c.GTK_ORIENTATION_HORIZONTAL)) catch |err| logActionError("new_editor_split", err),
        // Only reached when the focused pane has NO editor face.
        .toggle_editor_face => showToast(self, "This pane has no editor. Use New Editor Tab."),
        // Only reached when the focused pane has NO web face.
        .toggle_web_face => showToast(self, "This pane has no web page. Use New Web Tab."),
        .panel_open => @import("panelpicker.zig").open(self),
        .panel_open_window => @import("panelpicker.zig").openIn(self, .window),
        .panel_close => if (!@import("panelhost.zig").closeNearest(self, self.focusedPane()))
            showToast(self, "No panel to close here. Use Open Saved Panel… to show one."),
        // Only reached when the focused pane has NO panel face.
        .toggle_panel_face => showToast(self, "This pane shows no panel. Use Open Saved Panel… to show one."),
        .mux_detach => if (self.focusedPane()) |p| self.detachPaneToShell(p),
        .mux_rename => self.renameFocusedMuxSession(),
        .mux_kill => self.killFocusedMuxSession(),
        .command_palette => palette_mod.open(self) catch |err| logActionError("command_palette", err),
        .hints_open => self.openHints(),
        .copy_mode => self.openCopyMode(),
        .new_tab_as_profile => self.openProfilePicker(),
        .rename_tab => self.renameCurrentTab(),
        .color_tab => self.chooseTabColor(),
        .shader_pick => self.pickPaneShader(),
        .shader_clear => self.clearPaneShader(),
        .set_pane_title => self.setFocusedPaneTitle(),
        .set_peer_subject => self.setFocusedPeerSubject(),
        .screenshot_pane => screenshotFocusedPane(self),
        .record_session => recordFocusedSession(self),
        .record_session_stop => if (self.focusedPane()) |p| p.terminal.requestRecordStop(),
        .upload_file => openUploadDialog(self),
        .download_file => if (self.focusedPane()) |p| @import("remote_browser.zig").open(self, p),
        .files_browse_here => if (self.focusedPane()) |p| self.openBrowserHere(p, &.{}) catch |err|
            logActionError("files_browse_here", err),
        .files_open_app => self.openInFilesApp(false),
        .files_open_window => self.openInFilesApp(true),
        // Reached only when the pane holds no link captured by its
        // context menu: the verbs act on what the menu was raised on.
        .open_link, .copy_link => showToast(self, "No link here. Right-click a link to open or copy it."),
        // Pane-tier verbs `input.runAction` always consumes; they get
        // here only when no pane with an input context is focused.
        .paste_clipboard,
        .copy_selection,
        .copy_screen,
        .copy_scrollback,
        .copy_command_output,
        .select_command_output,
        .interrupt_or_copy,
        .clear_and_scrollback,
        .clear_scrollback,
        .scrollback_page_up,
        .scrollback_page_down,
        .scrollback_top,
        .scrollback_bottom,
        .select_all,
        .context_menu,
        .reset_terminal,
        => {},
    }
}

fn onWebextFocusChanged(_: *c.GObject, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    @import("webface.zig").tabsChanged();
}

/// Like the window's other `self`-carrying handlers this relies on the
/// GtkWindow dying before the Window is freed; `destroying` covers the
/// focus moves pane teardown itself causes.
fn onFocusWidget(_: *c.GObject, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    if (self.destroying) return;
    termsinks_mod.rememberFocusedPane(self);
    termsinks_mod.refreshWindowTitle(self);
}

/// Run `action` against the focused pane (the palette, the window
/// hamburger, the tab-strip menu, remote control): `Pane.runAction`,
/// i.e. exactly the path a keybind takes, or straight to the window
/// tier when no pane is focused.
pub fn dispatchAction(window: *Window, action: @import("input.zig").Action) void {
    if (window.focusedPane()) |pane| {
        if (pane.input_ctx != null) return pane.runAction(action);
    }
    onShortcut(@ptrCast(window), action);
}

// ── Destination/source pickers: winpickers.zig ────────────────
const winpickers = @import("winpickers.zig");
const recordFocusedSession = winpickers.recordFocusedSession;
const screenshotFocusedPane = winpickers.screenshotFocusedPane;
const openUploadDialog = winpickers.openUploadDialog;

/// Float a transient toast over the grid (transfer finished / failed).
pub fn showToast(self: *Window, text: []const u8) void {
    if (self.destroying) return;
    var buf: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch return;
    const toast = c.adw_toast_new(z.ptr);
    c.adw_toast_set_timeout(toast, 4);
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

fn onRenameActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Window.RenameCtx, user);
    const text = cast.editableText(entry);

    if (text.len == 0) {
        // Empty input → clear the user-lock and resume OSC tracking.
        // Pull the current title from the page's first pane's
        // `titlebar_text` so the tab doesn't stay frozen on whatever
        // we last wrote — that field tracks OSC 0/1/2 in real time.
        c.g_object_set_data(@ptrCast(@alignCast(ctx.page)), "sketerm-title-locked", null);
        // Find Window via the dialog's parent — RenameCtx doesn't
        // carry it, but the tab view does via the page.
        const win = ctx.window;
        const child = c.adw_tab_page_get_child(ctx.page);
        if (child != null) {
            for (win.panes.items) |p| {
                if (widgetIsAncestor(@ptrCast(child), p.widget())) {
                    const t: []const u8 = if (p.titlebar_text) |tt| tt else "sketerm";
                    termsinks_mod.setTabPageTitleFromUtf8(win.allocator, ctx.page, t);
                    break;
                }
            }
        }
    } else {
        c.adw_tab_page_set_title(ctx.page, text.ptr);
        c.adw_tab_page_set_tooltip(ctx.page, text.ptr);
        // Mark the page as user-renamed so subsequent OSC titles
        // don't overwrite it. Stored as a non-null marker; the
        // pointer value is unused — `g_object_get_data` only checks
        // for presence.
        c.g_object_set_data(@ptrCast(@alignCast(ctx.page)), "sketerm-title-locked", @ptrCast(ctx.page));
    }
    syncSessionTitles(ctx.window, ctx.page);
    c.gtk_popover_popdown(@ptrCast(ctx.popover));
    // ctx is freed via GDestroyNotify when the
    // signal closure is destroyed.
}

fn onPaneTitleActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Window.PaneTitleCtx, user);
    if (Window.remotectl.livePaneById(ctx.pane_id)) |ref| {
        const text_c = c.gtk_editable_get_text(@ptrCast(entry));
        if (text_c != null) {
            const text = std.mem.span(@as([*:0]const u8, @ptrCast(text_c)));
            if (text.len == 0) {
                ref.pane.unlockTitle();
            } else {
                ref.pane.lockTitle(text);
            }
            if (tabPageForPane(ref.win, ref.pane)) |page| syncSessionTitles(ref.win, page);
        }
    }
    c.gtk_popover_popdown(@ptrCast(ctx.popover));
}

fn onMuxRenameActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Window.MuxRenameCtx, user);
    if (Window.remotectl.livePaneById(ctx.pane_id)) |ref| {
        const text_c = c.gtk_editable_get_text(@ptrCast(entry));
        if (text_c != null) {
            const text = std.mem.span(@as([*:0]const u8, @ptrCast(text_c)));
            if (text.len > 0) ref.pane.terminal.renameSession(text);
        }
    }
    c.gtk_popover_popdown(@ptrCast(ctx.popover));
}

fn onPeerSubjectActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Window.PaneTitleCtx, user);
    if (Window.remotectl.livePaneById(ctx.pane_id)) |ref| {
        const text_c = c.gtk_editable_get_text(@ptrCast(entry));
        const text: []const u8 = if (text_c != null) std.mem.span(@as([*:0]const u8, @ptrCast(text_c))) else "";
        _ = ref.pane.terminal.setPeerSubject(text);
    }
    c.gtk_popover_popdown(@ptrCast(ctx.popover));
}

/// Tell the daemon the title the user gave each pane session of `page`
/// (`Pane.userTitle`: its locked pane title, else the tab's user-set
/// title): the session's peer takes its alias and default subject from
/// the first one, so a restored layout's titles find their aliases again.
pub fn syncSessionTitles(self: *Window, page: *c.AdwTabPage) void {
    const tree = Window.tabTreeOf(page) orelse return;
    var panes: std.ArrayList(*Pane) = .empty;
    defer panes.deinit(self.allocator);
    tree.appendLeaves(self.allocator, &panes) catch return;
    const locked = c.g_object_get_data(@ptrCast(@alignCast(page)), "sketerm-title-locked") != null;
    const tab_title: ?[]const u8 = if (locked) std.mem.span(c.adw_tab_page_get_title(page)) else null;
    for (panes.items) |p| p.terminal.setSessionTitle(p.userTitle(tab_title));
}

/// Walk every tab page and return the one whose widget tree contains
/// `pane`. O(tabs × panes-per-tab) — both small for any realistic
/// session.
pub fn tabPageForPane(self: *Window, pane: *Pane) ?*c.AdwTabPage {
    const n = c.adw_tab_view_get_n_pages(self.tab_view);
    // Model first: pure data, correct even while a pane is zoomed
    // (zoom reparents widgets but never touches the model).
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        const page = c.adw_tab_view_get_nth_page(self.tab_view, i) orelse continue;
        if (Window.tabTreeOf(page)) |t| {
            if (t.contains(pane)) return page;
        }
    }
    // Widget-walk fallback for pages without a model (shouldn't
    // happen; kept for robustness during the model rollout).
    i = 0;
    while (i < n) : (i += 1) {
        const page = c.adw_tab_view_get_nth_page(self.tab_view, i) orelse continue;
        const child = c.adw_tab_page_get_child(page);
        if (child == null) continue;
        if (widgetIsAncestor(@ptrCast(child), pane.widget())) return page;
    }
    return null;
}

/// Dark/light classification of an effective background, for the
/// DSR ?996 / mode 2031 color-scheme reports (relative luminance).
pub fn isDarkBg(bg: [4]f32) bool {
    return (0.2126 * bg[0] + 0.7152 * bg[1] + 0.0722 * bg[2]) < 0.5;
}

/// `win.new-tab` GAction — fires from the header-bar "+" button
/// and is the safety net when no pane has focus.
fn onNewTabAction(_: *c.GSimpleAction, _: ?*c.GVariant, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    self.newTabCommand() catch |err| {
        std.debug.print("sketerm: new-tab action failed: {s}\n", .{@errorName(err)});
    };
}

/// Called once after the toplevel realizes. Tell the compositor to
/// blend everything behind us (no opaque hint) when background_opacity
/// < 1.0, otherwise we restore an opaque region matching the window
/// for compositor efficiency.
fn onWindowRealized(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    // Re-applied any time the opacity changes — see refreshOpaqueRegion.
    self.refreshOpaqueRegion();
}

/// Count the shells inside `root` that closing it would end, as
/// `closeToll` counts them. Used by the confirm-on-close gate.
fn countShellsInTree(self: *Window, root: *c.GtkWidget) usize {
    var n: usize = 0;
    for (self.panes.items) |p| {
        if (p.shellKnown() and widgetIsAncestor(root, p.widget())) n += 1;
    }
    return n;
}

/// Show the first-run tour once the window is mapped.
///
/// The raw Window survives the hop because `destroying` is set before
/// any teardown enqueues GTK work, and the idle is added from
/// `present()` — a window cannot begin dying between those two points
/// without setting it.
fn welcomeIdle(user: ?*anyopaque) callconv(.c) c_int {
    const win = cast.userData(Window, user);
    if (!win.destroying) win.openWelcome();
    return 0; // G_SOURCE_REMOVE
}

/// Pending close-page request. Heap-allocated so the AdwAlertDialog's
/// async response can find its way back to a finish-the-close call.
const PendingCloseTab = struct {
    win: *Window,
    page: *c.AdwTabPage,
};

/// Pending window close-request. Same idea.
const PendingCloseWin = struct { win: *Window };

/// Pending discard of one pane's editor. By id: the pane can close or
/// move to another window while the question is open.
const PendingPaneDiscard = struct {
    allocator: std.mem.Allocator,
    pane_id: u32,
    then: Then,

    const Then = enum { close, detach, new_shell };
};

/// Whether removing `pane` waits for the user to give up its unsaved
/// editor buffers. The tab close asks for a tab's last pane itself.
fn deferPaneDiscard(self: *Window, pane: *Pane, then: PendingPaneDiscard.Then) bool {
    if (Window.paneDirtyCount(pane) == 0) return false;
    if (then == .close and !paneInSplit(pane)) return false;
    if (pane.discard_prompt) return true;
    const pending = self.allocator.create(PendingPaneDiscard) catch return true;
    pending.* = .{ .allocator = self.allocator, .pane_id = pane.id, .then = then };
    pane.discard_prompt = confirm.present(self.app_window, .{
        .heading = "Discard unsaved changes?",
        .body = "This pane has editor files with unsaved changes. Closing it discards them.",
        .responses = &.{
            .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
            .{ .id = "close", .label = "Discard and Close", .appearance = .destructive },
        },
        .kick_root = self.app_window,
    }, .{ .allocator = self.allocator, .cb = &onPaneDiscardResponse, .ctx = @ptrCast(pending) }) != null;
    if (!pane.discard_prompt) self.allocator.destroy(pending);
    return true;
}

fn onPaneDiscardResponse(user: ?*anyopaque, resp: []const u8) void {
    const pending = cast.userData(PendingPaneDiscard, user);
    defer pending.allocator.destroy(pending);
    const ref = Window.remotectl.livePaneById(pending.pane_id) orelse return;
    ref.pane.discard_prompt = false;
    if (!std.mem.eql(u8, resp, "close")) return;
    switch (pending.then) {
        .close => ref.win.closePaneUnprompted(ref.pane),
        .detach => ref.win.detachPaneToShellNow(ref.pane),
        .new_shell => ref.win.newShellNow(ref.pane),
    }
}

fn paneInSplit(pane: *Pane) bool {
    const parent = c.gtk_widget_get_parent(pane.widget()) orelse return false;
    return c.g_type_check_instance_is_a(@ptrCast(@alignCast(parent)), c.gtk_paned_get_type()) != 0;
}

/// No later main-loop turn can be counted on: the window is going away.
/// Being unmapped is not that; a hidden quake window is alive.
fn windowEnding(self: *Window) bool {
    return self.destroying or c.gtk_widget_in_destruction(self.app_window) != 0;
}

/// Accept a pending tab close. Single funnel for every accept branch
/// of the close-page gate, so the tree-style `tab_close_parent =
/// close-subtree` policy applies uniformly: the tab's descendants
/// (captured BEFORE finish detaches the page and the forest promotes
/// them) are closed along with it. Each descendant close re-enters
/// onClosePage with `closing_subtree` set, so it neither re-collects
/// nor recurses; its own dirty-editor veto still applies.
fn acceptTabClose(self: *Window, view: *c.AdwTabView, page: *c.AdwTabPage) void {
    var subtree: std.ArrayList(*c.AdwTabPage) = .empty;
    defer subtree.deinit(self.allocator);
    const close_kids = self.config.tab_close_parent == .close_subtree and !self.closing_subtree;
    if (close_kids) self.tab_forest.appendSubtree(self.allocator, page, &subtree) catch {};
    c.adw_tab_view_close_page_finish(view, page, 1);
    if (close_kids and subtree.items.len > 1) {
        self.closing_subtree = true;
        defer self.closing_subtree = false;
        for (subtree.items[1..]) |desc| _ = c.adw_tab_view_close_page(self.tab_view, desc);
    }
}

/// AdwTabView "close-page" gate. Always returns GDK_EVENT_STOP (TRUE)
/// so we own the close lifecycle; subsequent
/// adw_tab_view_close_page_finish(view, page, accept) actually
/// commits or aborts. Returning FALSE conditionally races.
fn onClosePage(view: *c.AdwTabView, page: *c.AdwTabPage, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Window, user);

    // An engine-closed popup's tab, or any tab of a popup window: the
    // page is already gone, so there is nothing to confirm.
    if (self.unprompted_close == page or self.popup_window) {
        self.unprompted_close = null;
        acceptTabClose(self, view, page);
        return 1;
    }

    // Unsaved editor buffers in this tab veto the close until the
    // user confirms discarding them (saving happens inside the
    // editor face; this gate only prevents silent loss).
    {
        const child = c.adw_tab_page_get_child(page);
        var dirty: usize = 0;
        if (child != null) {
            for (self.panes.items) |p| {
                if (widgetIsAncestor(@ptrCast(child), p.widget())) dirty += Window.paneDirtyCount(p);
            }
        }
        if (dirty > 0) {
            const pending = self.allocator.create(PendingCloseTab) catch {
                acceptTabClose(self, view, page);
                return 1;
            };
            pending.* = .{ .win = self, .page = page };
            if (confirm.present(self.app_window, .{
                .heading = "Discard unsaved changes?",
                .body = "This tab has editor files with unsaved changes. Closing it discards them.",
                .responses = &.{
                    .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
                    .{ .id = "close", .label = "Discard and Close", .appearance = .destructive },
                },
                .kick_root = self.app_window,
            }, .{ .allocator = self.allocator, .cb = &onCloseTabResponse, .ctx = @ptrCast(pending) }) == null) {
                self.allocator.destroy(pending);
                acceptTabClose(self, view, page);
            }
            return 1;
        }
    }

    if (self.config.confirm_close == .never) {
        acceptTabClose(self, view, page);
        return 1;
    }

    // The "multiple" policy only asks when the tab holds more than one
    // pane; "always" asks for a single shell too, so the text differs.
    const child = c.adw_tab_page_get_child(page);
    const nshells: usize = if (child != null) countShellsInTree(self, @ptrCast(child)) else 0;
    if (nshells == 0 or (self.config.confirm_close == .multiple and nshells == 1)) {
        acceptTabClose(self, view, page);
        return 1;
    }

    const pending = self.allocator.create(PendingCloseTab) catch {
        // OOM — bail safely by accepting the close.
        acceptTabClose(self, view, page);
        return 1;
    };
    pending.* = .{ .win = self, .page = page };

    if (confirm.present(self.app_window, .{
        .heading = "Close tab?",
        .body = if (nshells > 1)
            "This tab has split panes. Closing it will end every shell inside."
        else
            "Closing this tab ends the shell inside.",
        .responses = &.{
            .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
            .{ .id = "close", .label = "Close", .appearance = .destructive },
        },
        .kick_root = self.app_window,
    }, .{ .allocator = self.allocator, .cb = &onCloseTabResponse, .ctx = @ptrCast(pending) }) == null) {
        self.allocator.destroy(pending);
        acceptTabClose(self, view, page);
    }
    return 1;
}

fn onCloseTabResponse(user: ?*anyopaque, resp: []const u8) void {
    const pending = cast.userData(PendingCloseTab, user);
    defer pending.win.allocator.destroy(pending);
    if (std.mem.eql(u8, resp, "close")) {
        acceptTabClose(pending.win, pending.win.tab_view, pending.page);
    } else {
        c.adw_tab_view_close_page_finish(pending.win.tab_view, pending.page, 0);
    }
}

/// Window-level close-request gate that prepares accepted closes before GTK disposal.
fn onWindowCloseRequest(_: *c.GtkWindow, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Window, user);

    if (deferWindowClose(self)) return 1;
    windowCloses(self);
    self.beginDestroy();
    return 0;
}

/// What is remembered of a window whose close nothing stops any more, before
/// GTK takes its tabs apart.
fn windowCloses(self: *Window) void {
    @import("machinewatch.zig").windowClosing(self);
    @import("websession.zig").windowClosing(self);
    @import("winsession.zig").windowClosing(self);
}

fn deferWindowClose(self: *Window) bool {
    // A web popup window holds one engine-opened page and no shell
    // worth a prompt: it closes like the browser popup it is.
    if (self.popup_window) return false;

    const toll = self.closeToll();

    // Unsaved editor buffers veto the close regardless of the
    // confirm_close policy — silent loss of edits is never OK.
    {
        const dirty = toll.dirty;
        if (dirty > 0) {
            var body: [192:0]u8 = undefined;
            const b = std.fmt.bufPrintSentinel(&body, "There {s} {d} editor file{s} with unsaved changes. Closing the window discards {s}.", .{
                if (dirty == 1) @as([]const u8, "is") else @as([]const u8, "are"),
                dirty,
                if (dirty == 1) @as([]const u8, "") else @as([]const u8, "s"),
                if (dirty == 1) @as([]const u8, "it") else @as([]const u8, "them"),
            }, 0) catch "There are editor files with unsaved changes.";
            const pending = self.allocator.create(PendingCloseWin) catch return true;
            pending.* = .{ .win = self };
            if (confirm.present(self.app_window, .{
                .heading = "Discard unsaved changes?",
                .body = b.ptr,
                .responses = &.{
                    .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
                    .{ .id = "close", .label = "Discard and Close", .appearance = .destructive },
                },
                .kick_root = self.app_window,
            }, .{ .allocator = self.allocator, .cb = &onCloseWinResponse, .ctx = @ptrCast(pending) }) == null) {
                self.allocator.destroy(pending);
            }
            return true;
        }
    }

    if (self.config.confirm_close == .never) return false;
    const nshells = toll.shells;
    if (nshells == 0 or (self.config.confirm_close == .multiple and nshells == 1)) return false;

    const body_buf = std.fmt.allocPrintSentinel(
        self.allocator,
        "There {s} {d} {s} in this window. Closing it ends {s}.",
        .{
            if (nshells == 1) @as([]const u8, "is") else @as([]const u8, "are"),
            nshells,
            if (nshells == 1) @as([]const u8, "shell") else @as([]const u8, "shells"),
            if (nshells == 1) @as([]const u8, "it") else @as([]const u8, "them"),
        },
        0,
    ) catch return false;
    defer self.allocator.free(body_buf);

    const pending = self.allocator.create(PendingCloseWin) catch return false;
    pending.* = .{ .win = self };

    if (confirm.present(self.app_window, .{
        .heading = "Close window?",
        .body = body_buf.ptr,
        .responses = &.{
            .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
            .{ .id = "close", .label = "Close", .appearance = .destructive },
        },
        .kick_root = self.app_window,
    }, .{ .allocator = self.allocator, .cb = &onCloseWinResponse, .ctx = @ptrCast(pending) }) == null) {
        self.allocator.destroy(pending);
        return false;
    }
    return true;
}

fn onCloseWinResponse(user: ?*anyopaque, resp: []const u8) void {
    const pending = cast.userData(PendingCloseWin, user);
    defer pending.win.allocator.destroy(pending);
    if (std.mem.eql(u8, resp, "close")) {
        windowCloses(pending.win);
        // Enter the same pre-destroy choke point as unprompted closes.
        pending.win.destroyToplevel();
    }
}

/// A tab left this view — closed by the user, OR mid-transfer to
/// another window (drag-out). Which one isn't knowable here: during
/// a transfer the destination's "page-attached" hasn't fired yet. So
/// defer the close-vs-transfer decision one main-loop iteration; by
/// then an adopted page's panes are gone from our lists and the
/// teardown below finds nothing to free.
/// Tab order moved: `{{ INDEX }}` in a title template is now stale for
/// every tab at or after the change. Cheap when no template uses it.
fn onPageOrderChanged(_: *c.AdwTabView, _: *c.AdwTabPage, _: c_int, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    if (!termsinks_mod.titlefmtUses(self, .index)) return;
    termsinks_mod.refreshAllTitles(self);
}

fn onPageDetached(_: *c.AdwTabView, page: *c.AdwTabPage, _: c_int, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    // Tree-style tabs: drop the page's forest node, PROMOTING its
    // children (they stay in this window whether the page was closed
    // or dragged to another window — a transfer moves one page).
    if (self.tab_forest.find(page) != null) {
        self.tab_forest.remove(page) catch {};
        self.forestChanged();
    }
    const child = c.adw_tab_page_get_child(page);
    if (child == null) return;

    // App/window shutdown: no transfer is possible, and idles may
    // never run again — tear down synchronously (prior behaviour).
    if (windowEnding(self)) {
        collectAndFreePanes(self, @ptrCast(child));
        self.freeTabTree(page);
        return;
    }

    const pending = std.heap.c_allocator.create(PendingPageDetach) catch {
        // OOM — fall back to the synchronous path; a mid-transfer
        // page would be freed under the destination window, but
        // we're in OOM territory anyway.
        self.captureClosedTab(page, @ptrCast(child));
        collectAndFreePanes(self, @ptrCast(child));
        self.freeTabTree(page);
        return;
    };
    _ = c.g_object_ref(@ptrCast(@alignCast(page)));
    pending.* = .{
        .win = self,
        .page = page,
        .next = self.pending_page_detaches,
        .source = c.g_idle_add(&onPageDetachedIdle, pending),
    };
    self.pending_page_detaches = pending;
}

const PendingPageDetach = struct {
    win: *Window,
    page: *c.AdwTabPage,
    next: ?*PendingPageDetach,
    source: c.guint,
    reattached: bool = false,
};

fn onPageDetachedIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const pending = cast.userData(PendingPageDetach, user);
    const self = pending.win;
    defer {
        releasePageDetach(pending);
        if (self.free_after_detaches and self.pending_page_detaches == null) freeRetiredWindow(self);
    }
    resolvePageDetach(pending);
    if (self.destroying) return 0;
    return afterPageDetached(self);
}

fn releasePageDetach(pending: *PendingPageDetach) void {
    // Keep the finalization fence up through widget destruction callbacks.
    c.g_object_unref(@ptrCast(@alignCast(pending.page)));
    var link = &pending.win.pending_page_detaches;
    while (link.* != pending) link = &link.*.?.next;
    link.* = pending.next;
    std.heap.c_allocator.destroy(pending);
}

fn resolvePageDetach(pending: *PendingPageDetach) void {
    const self = pending.win;
    const page = pending.page;
    if (pending.reattached) return;
    if (c.adw_tab_page_get_child(page)) |child| {
        // Closed (not transferred) ⟺ some pane under this page is
        // still in OUR lists — a cross-window adoption would have
        // disowned them all by now.
        var was_close = false;
        for (self.panes.items) |p| {
            if (widgetIsAncestor(@ptrCast(child), p.widget())) {
                was_close = true;
                break;
            }
        }
        if (was_close) {
            // Capture the tab's basic state into the recently-closed
            // ring BEFORE we tear the panes down. We keep title +
            // first-pane's cwd + profile; split trees aren't preserved.
            if (!self.destroying) self.captureClosedTab(page, @ptrCast(child));
            collectAndFreePanes(self, @ptrCast(child));
            self.freeTabTree(page);
        }
    }
}

fn afterPageDetached(self: *Window) c.gboolean {
    // Window-alive bookkeeping. Bail if the window died or the
    // tab_view has been finalised in the meantime (visible as
    // `ADW_IS_TAB_VIEW` assertion warnings during quit).
    if (windowEnding(self)) return 0;
    if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(self.tab_view)), c.adw_tab_view_get_type()) == 0) return 0;
    if (c.adw_tab_view_get_n_pages(self.tab_view) == 0) {
        if (Window.application() == .terminal and !self.popup_window and Window.other(self) == null) {
            // The only terminal window stays, with a fresh shell.
            self.newShellTab(null) catch |err| {
                std.debug.print("sketerm: replacement tab spawn failed: {s}\n", .{@errorName(err)});
            };
        } else {
            // A window with no tabs left has no reason to exist — its
            // last tab was closed or dragged elsewhere. A shell would be
            // no replacement for a folder or a web page.
            self.destroyToplevel();
            return 0;
        }
    }

    // The closed page may have carried progress; re-aggregate so the
    // taskbar doesn't stay stuck at the dead tab's value.
    self.updateTaskbarProgress();
    return 0; // G_SOURCE_REMOVE
}

/// Destination side of a tab transfer: adopt every pane in the
/// arriving page. Pages attached by our own tab-creation paths are
/// already ours — adoptPane no-ops on them.
fn onPageAttached(_: *c.AdwTabView, page: *c.AdwTabPage, _: c_int, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    // A round trip before the idle restores ownership to the source too.
    var cursor = self.pending_page_detaches;
    while (cursor) |pending| : (cursor = pending.next) {
        if (pending.page == page) pending.reattached = true;
    }
    // Tree-style tabs: every page entering this view gets a forest
    // node — a child of its opener when one is pending (the popup /
    // open-in-new-tab path), a root otherwise (plain new tab, tab
    // transferred in from another window).
    if (self.tab_forest.find(page) == null) {
        const opener = self.forest_pending_parent;
        self.forest_pending_parent = null;
        var nested = false;
        if (opener) |parent| {
            if (self.tab_forest.find(parent) != null) {
                _ = self.tab_forest.addChild(page, parent, self.childInsertPos()) catch null;
                nested = self.tab_forest.find(page) != null;
            }
        }
        if (!nested) @import("wintabforest.zig").addTabRoot(self, page);
        self.forestChanged();
    }
    const child = c.adw_tab_page_get_child(page) orelse return;
    self.adoptPanesInTree(@ptrCast(child));
    self.updateTaskbarProgress();
}

/// TabBar hidden-page predicate (tree-style tabs): a page inside a
/// collapsed subtree is hidden from the strip.
fn tabForestHiddenHook(ctx: ?*anyopaque, page: *c.AdwTabPage) bool {
    const self = cast.userData(Window, ctx);
    return self.tab_forest.isHidden(page);
}

/// Custom-strip drag-out: a tab was dropped outside any strip. Spawn a
/// secondary window and transfer the page into it (mirrors the AdwTabBar
/// "create-window" behaviour, but driven by our own GtkDragSource).
fn onTabDetach(ctx: ?*anyopaque, view: *c.AdwTabView, page: *c.AdwTabPage) void {
    const self = cast.userData(Window, ctx);
    const win = self.spawnSecondaryWindow() orelse return;
    if (!win.transferPageFrom(view, page, 0))
        win.destroyToplevel();
}

fn onTabTransfer(
    ctx: ?*anyopaque,
    source: *c.AdwTabView,
    page: *c.AdwTabPage,
    position: c_int,
) bool {
    const self = cast.userData(Window, ctx);
    return self.transferPageFrom(source, page, position);
}

/// AdwTabView "create-window": a tab is being dragged out of every
/// existing window. Spawn an empty secondary Window and return its
/// view; libadwaita transfers the page into it.
fn onCreateWindow(_: *c.AdwTabView, user: ?*anyopaque) callconv(.c) ?*c.AdwTabView {
    const self = cast.userData(Window, user);
    const win = self.spawnSecondaryWindow() orelse return null;
    reserveNativeDragDestination(self, win) catch {
        showToast(self, "Could not move the tab: out of memory");
        win.destroyToplevel();
        return null;
    };
    return win.tab_view;
}

/// `create-window` does not identify the dragged page, so reserve for the
/// largest page the source can provide before libadwaita attaches anything.
fn reserveNativeDragDestination(source: *Window, destination: *Window) !void {
    try destination.reserveAdoptionCapacity(source.panes.items.len);
}

/// GTK destroy of the toplevel. The program ends with its last window, of
/// whatever kind; the Zig-side Window is freed once the destroy chain has
/// unwound, its pages already torn down via the unmapped path in
/// onPageDetached.
fn onWindowDestroyed(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    if (!self.destroying) {
        // `close-request` fires for user closes and `gtk_window_close`,
        // never for a plain `gtk_window_destroy`, and a toolkit shutdown
        // may destroy windows before this RUN_LAST handler. Recover by
        // running the pre-destroy work here rather than killing a session
        // with live shells; the smoke rigs still fail loudly.
        std.debug.print("sketerm: GtkWindow destroyed before Window.beginDestroy\n", .{});
        if (c.getenv("SKETERM_VERIFY_WINDOW_TEARDOWN") != null) c.abort();
        self.beginDestroy();
    }
    if (Window.dropdown == self) Window.dropdown = null;
    const app = c.g_application_get_default();
    if (app == null or isLastToplevel(self, @ptrCast(@alignCast(app)))) {
        @import("secondstart.zig").beginClose();
        if (app != null) c.g_application_quit(@ptrCast(@alignCast(app)));
    }
    // A theme flip before the idle must not walk destroyed pane widgets.
    self.detachGlobalSignals();
    self.next_retired = retired_windows;
    retired_windows = self;
    self.free_idle = c.g_idle_add(&deferredWindowFree, self);
}

fn isLastToplevel(self: *Window, app: *c.GtkApplication) bool {
    var node = c.gtk_application_get_windows(app);
    while (node != null) : (node = node.*.next) {
        if (@intFromPtr(node.*.data) != @intFromPtr(self.app_window)) return false;
    }
    return true;
}

var retired_windows: ?*Window = null;

fn deferredWindowFree(user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Window, user);
    self.free_idle = 0;
    if (self.pending_page_detaches != null) {
        // The last idle takes over, unless quit drains the retired list first.
        self.free_after_detaches = true;
    } else freeRetiredWindow(self);
    return 0;
}

fn freeRetiredWindow(self: *Window) void {
    var link = &retired_windows;
    while (link.* != self) link = &link.*.?.next_retired;
    link.* = self.next_retired;
    self.deinit();
}

// Main-thread only. A retired pane may outlive its Window.
var pending_panes: std.ArrayList(PendingPaneFree) = .empty;
var pane_teardown_idle: c.guint = 0;
const PendingPaneFree = struct {
    pane: *Pane,
    term: *Terminal,
};

/// `g_idle_add` callback — runs after the current main-loop iteration
/// unwinds, so the widget destroy chain has fully fired its
/// controller / signal-closure cleanups before we tear our own
/// per-Pane state down. Without this defer, callbacks from the same
/// widget subtree can still observe partially torn-down Pane state.
fn deferredPaneTeardown(_: ?*anyopaque) callconv(.c) c.gboolean {
    pane_teardown_idle = 0;
    var batch = pending_panes;
    pending_panes = .empty;
    defer batch.deinit(std.heap.c_allocator);
    for (batch.items) |holder| {
        holder.term.deinit();
        holder.pane.deinit();
    }
    return 0; // G_SOURCE_REMOVE
}

fn schedulePaneTeardown(pane: *Pane, term: *Terminal) void {
    pending_panes.append(std.heap.c_allocator, .{ .pane = pane, .term = term }) catch {
        // OOM — fall back to synchronous teardown. Risks the same
        // crash this defer was added to dodge, but at least we're
        // not silently leaking the Pane + Terminal.
        term.deinit();
        pane.deinit();
        return;
    };
    if (pane_teardown_idle == 0) pane_teardown_idle = c.g_idle_add(&deferredPaneTeardown, null);
}

fn collectAndFreePanes(self: *Window, root: *c.GtkWidget) void {
    // Walk the widget tree under `root` (Box / Paned / GLArea), find
    // matching Panes by their .widget(), and free them + their Terminal.
    // Closing a relay origin may itself close a panel tab and mutate these
    // arrays, so retire all origins under this root before index iteration.
    while (true) {
        var origin: ?*Terminal = null;
        for (self.panes.items) |pane| {
            if (widgetIsAncestor(root, pane.widget()) and pane.terminal.on_panel_origin_close != null) {
                origin = pane.terminal;
                break;
            }
        }
        const terminal = origin orelse break;
        terminal.closePanelOrigin();
    }
    var i: usize = 0;
    while (i < self.panes.items.len) {
        const pane = self.panes.items[i];
        if (widgetIsAncestor(root, pane.widget())) {
            const term = pane.terminal;
            // Every window-level pointer into the pane is dropped in
            // ONE place. This used to be a hand-copied subset that
            // missed the notify slots, so an OSC 99 notification whose
            // tab had been closed dereferenced a freed Pane when the
            // desktop activated it. `DropPaneOpts` documents why the
            // tab-close sweep opts out of the unconditional unzoom and
            // the graphics-offload re-sync.
            self.dropPaneRefs(pane, .{ .unzoom_always = false, .sync_offload = false });
            // Pane.terminal sinks reach into Terminal/Pane state that
            // we're about to free — null them now so any callback
            // already queued on the main loop that fires before the
            // deferred teardown runs sees a quiesced Terminal and
            // produces no callbacks.
            // Same story for every face: their widgets die when the
            // detached page drops its last ref, before the deferred
            // Pane.deinit idle runs.
            pane.severFaces();
            self.sidebarRefresh();
            term.clearSinks();
            schedulePaneTeardown(pane, term);
            continue;
        }
        i += 1;
    }
}

/// The sidebar divider moved. A drag emits this per pixel, so the
/// config write is debounced — one save per resize, not hundreds.
/// A position reported while the sidebar is hidden is meaningless
/// (GtkPaned gives the whole width to the visible child) and must not
/// be mistaken for a preference.
fn onSidebarPosition(_: *c.GObject, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Window, user);
    if (self.destroying) return;
    const sb = self.tab_sidebar orelse return;
    if (c.gtk_widget_get_visible(sb.root) == 0) return;
    const pos = c.gtk_paned_get_position(@ptrCast(self.content_box));
    if (pos < SIDEBAR_MIN_PX or pos > SIDEBAR_MAX_PX) return;
    const w: u16 = @intCast(pos);
    if (w == self.config.tab_sidebar_width) return;
    self.config.tab_sidebar_width = w;
    self.scheduleConfigSave();
}

pub fn widgetIsAncestor(ancestor: *c.GtkWidget, w: *c.GtkWidget) bool {
    var cur: ?*c.GtkWidget = w;
    while (cur) |x| : (cur = c.gtk_widget_get_parent(x)) {
        if (x == ancestor) return true;
    }
    return false;
}

test "fresh native drag window reserve failure leaves ownership unchanged" {
    const a = std.testing.allocator;
    var pane: Pane = undefined;
    var terminal: Terminal = undefined;

    var source: Window = undefined;
    source.allocator = a;
    source.panes = .empty;
    source.terminals = .empty;
    defer source.panes.deinit(a);
    defer source.terminals.deinit(a);
    try source.panes.append(a, &pane);
    try source.terminals.append(a, &terminal);

    for ([_]usize{ 0, 1 }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        var destination: Window = undefined;
        destination.allocator = failing.allocator();
        destination.panes = .empty;
        destination.terminals = .empty;
        defer destination.panes.deinit(destination.allocator);
        defer destination.terminals.deinit(destination.allocator);

        try std.testing.expectError(error.OutOfMemory, reserveNativeDragDestination(&source, &destination));
        try std.testing.expectEqualSlices(*Pane, &.{&pane}, source.panes.items);
        try std.testing.expectEqualSlices(*Terminal, &.{&terminal}, source.terminals.items);
        try std.testing.expectEqual(@as(usize, 0), destination.panes.items.len);
        try std.testing.expectEqual(@as(usize, 0), destination.terminals.items.len);
    }
}
