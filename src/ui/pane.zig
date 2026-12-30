//! Pane — the interactive terminal workspace cell of a tab.
//!
//! Composes a `TerminalSurface` (the renderer: GtkGLArea + passes +
//! visual timers, see terminal_surface.zig) and adds everything
//! interactive around it: keyboard/mouse/paste/drop input, selection
//! and context menus, terminal session lifecycle + Window sinks,
//! titlebars/banners, the browser/editor/panel/app faces, and
//! split-pane tree participation.

const std = @import("std");
const cell_mod = @import("../grid/cell.zig");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const TerminalSurface = @import("terminal_surface.zig").TerminalSurface;
const ShaderParamKV = @import("../render/shader_pass.zig").ParamKV;
const scrollbar = @import("../render/scrollbar.zig");
const Screen = @import("../grid/screen.zig").Screen;
const Terminal = @import("../terminal.zig").Terminal;
const DrainHandle = @import("../terminal.zig").DrainHandle;
const mux_client = @import("../mux/client.zig");
const logins = @import("../mux/logins.zig");
const pathz = @import("../util/pathz.zig");
const hosts = @import("../machines/hosts.zig");
const sessname = @import("../mux/sessname.zig");
const namescard = @import("namescard.zig");
const input = @import("input.zig");
const a11y = @import("../a11y/atspi.zig");
const platform = @import("../util/platform.zig");
const render_kick = @import("../util/render_kick.zig");
/// macOS NSAccessibility bridge. GTK4 has no NSAccessibility backend
/// (only AT-SPI, unavailable on macOS), so on macOS the pane's text
/// reaches VoiceOver by attaching an element to the window's GdkMacos
/// content NSView — `a11y` (atspi) does nothing there. On Linux this is
/// a no-op stub so nothing references the macOS-only shim/externs.
const nsax = if (platform.is_macos)
    @import("../a11y/nsax.zig")
else
    struct {
        pub fn contentView(_: *anyopaque) ?*anyopaque {
            return null;
        }
        pub fn attach(_: *anyopaque, _: *Terminal) ?*anyopaque {
            return null;
        }
        pub fn detach(_: *anyopaque, _: *anyopaque) void {}
        pub fn setFrameInParent(_: *anyopaque, _: f64, _: f64, _: f64, _: f64) void {}
        pub fn notifyChanged(_: *anyopaque) void {}
        pub fn selfCheck(_: *anyopaque, _: *anyopaque) c_int {
            return 0;
        }
    };
const menu = @import("menu.zig");
const paneface = @import("paneface.zig");
const panetitlebar = @import("panetitlebar.zig");
const agentbadge = @import("agentbadge.zig");
const AgentTally = @import("../ipc/agentglance.zig").Tally;
const clipboard = @import("clipboard.zig");
const MouseAction = @import("../config.zig").MouseAction;
const Action = input.Action;

pub const FONT_CANDIDATES = @import("terminal_surface.zig").FONT_CANDIDATES;

/// The face an editor face displaced when it was raised. The panel
/// face is deliberately not tracked — it is never the thing an editor
/// is opened on top of, so it folds into `terminal`.
pub const PrevFace = enum { terminal, browser };

/// Everything a Pane forwards to the Window that lists it. `ctx` is
/// that Window, erased (pane.zig must not import window.zig); there is
/// exactly one owner, so there is exactly one context -- it used to be
/// thirteen `win_*_ctx` copies of the same pointer, set side by side.
/// Every callback is optional: a pane outside a Window (tests, the
/// panel host's staging) forwards nothing.
pub const WindowSinks = struct {
    /// The owning `*Window`. Also how code holding only a pane finds
    /// its window (`remotectl.windowOwning`, the panel relay).
    ctx: ?*anyopaque = null,
    on_title: ?*const fn (ctx: ?*anyopaque, pane: *Pane, title: []const u8) void = null,
    on_clipboard: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    /// Desktop notifications (OSC 9 / 99 / 777 / 1337).
    on_notification: ?*const fn (ctx: ?*anyopaque, pane: *Pane, ev: Screen.NotificationEvent) void = null,
    /// OSC 9;4 progress, so Window can drive tab + taskbar.
    on_progress: ?*const fn (ctx: ?*anyopaque, pane: *Pane, state: u8, percent: u8) void = null,
    /// Remote file-transfer lifecycle (upload + download): tab ring +
    /// completion toast.
    on_transfer: ?*const fn (ctx: ?*anyopaque, pane: *Pane, ev: Terminal.TransferEvent) void = null,
    /// OSC 133 command lifecycle: tab status dot + finished notices.
    on_cmd_status: ?*const fn (ctx: ?*anyopaque, pane: *Pane, running: bool, exit: i32, duration_ms: i64) void = null,
    /// OSC 7 cwd updates (tab tooltip).
    on_cwd: ?*const fn (ctx: ?*anyopaque, pane: *Pane, cwd: []const u8) void = null,
    /// The daemon-sampled foreground process name, for a
    /// `{{ PROGRAM }}` title template.
    on_program: ?*const fn (ctx: ?*anyopaque, pane: *Pane, program: []const u8) void = null,
    /// The grid was laid out anew, by a resize that changed the column/row
    /// COUNT or by a snapshot, or its text was cleared: a `{{ COLUMNS }}` / `{{ LINES }}` title and
    /// whatever holds rows of the old layout can follow.
    on_geometry: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// A sentence for the person who used this pane (a toast).
    on_notice: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    /// OSC 1337 ; SetProfile, so Window can restyle this pane.
    on_set_profile: ?*const fn (ctx: ?*anyopaque, pane: *Pane, name: []const u8) void = null,
    /// The titlebar lease chip was clicked (Window opens the assistant
    /// surface for this pane's session).
    on_chip: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// The titlebar agents chip's popover is opening: Window fills it
    /// with this session's agents.
    on_agents: ?*const fn (ctx: ?*anyopaque, pane: *Pane, popover: *c.GtkWidget) void = null,
    /// BEL, for tab-bar attention.
    on_bell: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// The pane gained keyboard focus: Window records it as its tab's
    /// last-focused pane (restored on tab switch).
    on_focus_enter: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// The visible grid changed (tab-activity signal).
    on_activity: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// Fired exactly once when the PTY child exits. Window decides
    /// what to do (close pane / restart shell / hold).
    on_child_exit: ?*const fn (ctx: ?*anyopaque, pane: *Pane, status: i32) void = null,
    /// Continuous rendering changed; Window re-evaluates offload for
    /// every pane because one frame clock drives the whole toplevel.
    /// Cleared before a pane is dropped (`Window.dropPaneRefs`).
    on_continuous_frames: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// The pane follows its session no more, by a crash or a connection that broke for good (`Remote.over`). It says
    /// so and keeps its text.
    on_session_lost: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// The button of the strip that says so: "New Shell Here", or "Open Again".
    on_begin_again: ?*const fn (ctx: ?*anyopaque, pane: *Pane) void = null,
    /// A mux session rename was confirmed; Window retitles the tab.
    on_session_renamed: ?*const fn (ctx: ?*anyopaque, pane: *Pane, name: []const u8) void = null,
};

/// Mouse / link behaviour mirrored from Window.config and pushed down on
/// every config change, so each event's hot path reads the local Pane
/// instead of dereferencing through Window.
pub const MousePrefs = struct {
    copy_on_selection: bool = false,
    clear_select_on_copy: bool = false,
    disable_mouse_paste: bool = false,
    disable_mousewheel_zoom: bool = false,
    link_single_click: bool = false,
    /// Rebindable click actions (config mouse_middle_click /
    /// mouse_right_click). Only consulted when mouse_mode == 0.
    middle_click_action: MouseAction = .paste_primary,
    right_click_action: MouseAction = .menu,
    mouse_autohide: bool = true,
};

/// macOS only: the SketermTermAXElement exposing this pane's text to
/// VoiceOver, and the GdkMacos content NSView it is attached to.
/// Attached on map, detached on unmap/close. Opaque `NSObject *`.
pub const MacAx = struct {
    element: ?*anyopaque = null,
    content_view: ?*anyopaque = null,
    /// One-shot SKETERM_A11Y_SELFCHECK reporting guard.
    selfcheck_done: bool = false,
};

/// How a pane presents its session's forwarded app windows.
pub const AppView = struct {
    /// Current primary AppHost of an app session (erased *AppHost;
    /// pane installs its embed box + callbacks on it).
    host: ?*anyopaque = null,
    /// Container hosting the embedded (in-tab, interactive) app view
    /// — the AppHost reparents its window overlay into this.
    embed_box: ?*c.GtkWidget = null,
    /// True while the embedded view is showing (terminal hidden).
    embed_active: bool = false,
    /// Config app_view pushed by the Window: embed apps in the tab
    /// (true) or float them with a banner tab (false, default).
    view_tab: bool = false,
    /// This pane was placed in a tab by an EXPLICIT request (assistant
    /// Watch / Take control, "Show in Tab"), not by app_view policy.
    /// Config reapply must not re-derive `view_tab` over it, or a
    /// preference save silently pops the watched view back out.
    view_tab_forced: bool = false,
    /// Any floating (non-embedded) app window is open across the
    /// session's app channels.
    windows_open: bool = false,
};

pub const Pane = struct {
    /// Stable monotonic id for remote-control addressing. Assigned
    /// by Window before the PTY spawn so the child env can carry it.
    id: u32 = 0,
    /// The terminal renderer: GtkGLArea + render passes + visual
    /// timers. Pane owns it by value (heap-stable inside this
    /// heap-allocated Pane) and drives it through its public API.
    surface: TerminalSurface,
    terminal: *Terminal,
    /// macOS NSAccessibility attachment (`attachA11y`).
    ax: MacAx = .{},
    allocator: std.mem.Allocator,
    input_ctx: ?*input.Ctx = null,
    /// Pane -> Window forwarding (terminal sinks, focus, child exit).
    /// One owner, wired in one place: `Window.wirePaneSinks`.
    sinks: WindowSinks = .{},
    /// Last reported mouse-motion cell, to suppress duplicates.
    last_motion_row: i32 = -2,
    last_motion_col: i32 = -2,
    /// Sub-line scroll accumulator for high-resolution / touchpad
    /// scroll events. dy is scaled by SCROLL_LINES_PER_NOTCH (3) and
    /// integer-truncated; the fractional remainder carries forward
    /// so a string of small dy events eventually advances by a line.
    scroll_accum: f64 = 0,
    /// xterm button code (0=L,1=M,2=R) currently held, or -1 = none.
    /// Used by DECSET 1002 button-event tracking.
    held_button: i32 = -1,
    /// URI captured at right-click time. menu_pre_popup writes here
    /// when the click landed on an OSC 8 hyperlink cell; the
    /// "copy-link" action reads it on activate.
    menu_link_uri: ?[]u8 = null,
    /// Mouse / link behaviour mirrored from Window.config
    /// (`winconfig.applyPaneMouseFlags`).
    mouse: MousePrefs = .{},
    /// True while mouse_autohide has set the pointer to "none". The
    /// motion handler restores the default cursor on any movement.
    cursor_hidden: bool = false,
    /// True while the pointer is over a hyperlinked cell — cursor
    /// is forced to the "pointer" shape (gnome-terminal / kitty
    /// convention). Cleared when the pointer leaves the link.
    cursor_over_link: bool = false,

    /// Per-pane title bar (Terminator-style). The wrapper Box owns
    /// the header + GLArea; `widget()` returns the wrapper when
    /// present. The label is updated from on_title (OSC 0/1/2).
    /// Active / inactive colouring is handled via CSS classes
    /// "sketerm-titlebar-active" / "sketerm-titlebar-inactive" plus
    /// a Window-level GtkCssProvider that supplies the actual rgba
    /// values from Config.title_*_*.
    wrapper_box: ?*c.GtkWidget = null,
    /// Set from wrapper_box's ::destroy. Pane.deinit is DEFERRED past
    /// GTK's widget-destroy chain, so teardown code (detachBrowser)
    /// can run after the widget tree is gone — this fence is what
    /// tells it the GtkWidget pointers above are no longer callable.
    widgets_dead: bool = false,
    /// The browser / editor / panel / web faces (src/ui/paneface.zig):
    /// widgets in the wrapper box, toggled against the GL area. The
    /// pane owns each face's teardown (`detach*`, reached from
    /// `severFaces`); a face's fd watch or helper must never outlive
    /// the pane.
    faces: paneface.Faces = .{},
    /// Which face the editor displaced when it was last raised, so
    /// hiding it again returns there instead of always falling through
    /// to the terminal ("Edit in Sketerm Editor" from the browser's
    /// context menu converts the pane in place, and the browser has no
    /// visible way back). ONE slot, not a history stack: it is written
    /// only on a raise, and cleared by detachBrowser/detachEditor so a
    /// dead face can never be resurrected.
    editor_prev_face: PrevFace = .terminal,
    /// The face the panel displaced when it was raised, as above.
    panel_prev_face: ?paneface.Kind = null,
    /// True only while the pane-wide teardown choke point is detaching faces.
    /// Panelhost uses it to distinguish viewer loss from an explicit close.
    severing_faces: bool = false,
    /// "File browser hidden - click to show it" strip, shown on the
    /// TERMINAL face while a browser face exists on this pane. Without
    /// it the browser is unreachable once hidden: only its own toolbar
    /// could flip the faces.
    browser_banner: ?*c.GtkWidget = null,
    /// Persistent transport-loss status; click retries immediately.
    connection_banner: ?*c.GtkWidget = null,
    /// The button of the strip that says why the session is over here.
    over_button: ?*c.GtkWidget = null,
    /// The GraphicsOffload wrapping the GLArea — hidden while an app
    /// view (mirror of the session's forwarded windows) is shown.
    offload_widget: ?*c.GtkWidget = null,
    offload_guard: @import("offload.zig").Guard = .{},
    /// Forwarded-app presentation (embedded view, app_view policy).
    app: AppView = .{},
    /// The per-pane title bar (src/ui/panetitlebar.zig).
    titlebar: panetitlebar.Titlebar = .{},
    /// Sub-agents of the MCP servers running in this pane's session, as
    /// last handed in by `setAgentTally`.
    agent_tally: AgentTally = .{},
    /// The terminal was a watcher at the last roster update; its end is
    /// when the grid starts following the allocation again.
    was_watching: bool = false,
    /// User-locked title — when true, on_title sink drops incoming
    /// OSC 0/1/2 updates so the manual string sticks. Cleared via
    /// the menu's "Set Pane Title…" → empty input.
    title_locked: bool = false,
    /// Latest OSC 0/1/2 title text. Owned; freed in deinit.
    titlebar_text: ?[]u8 = null,
    /// Title provided by the visible non-terminal face (web page
    /// title, browser directory, editor document). Shown while such
    /// a face covers the terminal; the OSC/manual title returns when
    /// the terminal face shows again. Owned; freed in deinit.
    face_title: ?[]u8 = null,
    /// What its tab shows beside it; ours to unref.
    face_icon: ?*c.GdkTexture = null,

    /// The saved session this pane is the local stand-in for, until a
    /// reattach replaces the pane. A layout save writes it back, or a
    /// host that was down once would lose its pane for good.
    unrestored_mux: ?UnrestoredMux = null,
    /// A "Discard unsaved changes?" question about this pane is open.
    discard_prompt: bool = false,

    /// Optional group name. When the Window's groupsend mode is `.group`,
    /// keystrokes typed in any pane with the same group name are
    /// fanned out across the group. Owned by the Window (Config arena).
    group: ?[]const u8 = null,
    /// Optional profile name. When set, Window.spawnShellPaneOpts uses
    /// the profile's overrides for shell, scheme, font_size, etc.
    /// Owned by the Window (Config arena).
    active_profile: ?[]const u8 = null,

    /// The ANSI palette the config last pushed onto this pane, or null
    /// when the config never owned those entries. `winconfig`'s palette
    /// push consults it so a reload only rewrites what the config owns
    /// and leaves OSC 4 colours alone on a palette-less config.
    config_palette: ?[16][3]u8 = null,

    /// argv the PTY child was spawned with, deep-copied. Layout save
    /// reads this so a round-trip keeps the real command (`ssh host`,
    /// `nvim .`) instead of collapsing every pane to $SHELL. Owned;
    /// freed in deinit.
    spawn_argv: ?[][]u8 = null,

    /// Overlay-scrollbar drag in progress. While set, every pointer
    /// handler yields to the scrollbar — no selection, no mouse
    /// reports — until the button comes up.
    sb_dragging: bool = false,
    /// Pointer offset inside the thumb at grab time (framebuffer
    /// pixels), so the thumb doesn't jump to centre on the pointer.
    sb_drag_dy: f32 = 0,

    pub fn init(allocator: std.mem.Allocator, terminal: *Terminal) !*Pane {
        const self = try allocator.create(Pane);
        errdefer allocator.destroy(self);

        // The renderer half: creates the GtkGLArea (a SketermTermArea
        // subclass for AT-SPI), connects the GL lifecycle signals and
        // installs the first frame tick. Constructed in place — the
        // surface's address is baked into GTK signal user-data, and
        // this Pane allocation is its final home.
        self.* = .{
            .surface = undefined,
            .terminal = terminal,
            .allocator = allocator,
        };
        TerminalSurface.initInPlace(&self.surface, allocator, terminal);
        // What the surface noticed but the session owner must act on.
        self.surface.host_ctx = @ptrCast(self);
        self.surface.on_child_exit = onSurfaceChildExit;
        self.surface.on_before_redraw = onSurfaceBeforeRedraw;
        self.surface.on_grid_geometry = onGridGeometry;
        self.surface.on_continuous_frames = onSurfaceContinuousFrames;
        const area_widget: *c.GtkWidget = self.surface.widget();
        // Widget → Pane back-pointer for tree walks that only have
        // the GTK side (tab transfer between windows adopts panes by
        // walking the page's widget tree).
        c.g_object_set_data(@ptrCast(@alignCast(area_widget)), "sketerm-pane", @ptrCast(self));

        // Titlebar header: hidden by default. The label has 6 px
        // horizontal padding so text doesn't sit flush against the
        // window edge; the wrapping box gets CSS classes for active
        // / inactive colouring (resolved by Window-level provider).
        const tb_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
        c.gtk_widget_add_css_class(tb_box, "sketerm-titlebar");
        c.gtk_widget_add_css_class(tb_box, "sketerm-titlebar-inactive");
        c.gtk_widget_set_visible(tb_box, 0);
        // Pane menu button (Terminator-style): the same single context
        // menu the right-click path opens, one click away.
        const tb_menu = c.gtk_button_new_from_icon_name("open-menu-symbolic");
        c.gtk_widget_add_css_class(tb_menu, "flat");
        c.gtk_widget_add_css_class(tb_menu, "sketerm-titlebar-btn");
        c.gtk_widget_set_tooltip_text(tb_menu, "Pane menu");
        _ = c.g_signal_connect_data(tb_menu, "clicked", @ptrCast(&onTitlebarMenuClicked), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(tb_box), tb_menu);
        // Before the title, which can then never push it away.
        const tb_host = panetitlebar.HostBadge.build();
        c.gtk_box_append(@ptrCast(tb_box), tb_host.root);
        const tb_label_w = c.gtk_label_new("Terminal");
        c.gtk_widget_add_css_class(tb_label_w, "sketerm-titlebar-label");
        c.gtk_label_set_xalign(@ptrCast(@alignCast(tb_label_w)), 0.0);
        c.gtk_label_set_ellipsize(@ptrCast(@alignCast(tb_label_w)), c.PANGO_ELLIPSIZE_END);
        c.gtk_widget_set_hexpand(tb_label_w, 1);
        c.gtk_widget_set_margin_start(tb_label_w, 6);
        c.gtk_widget_set_margin_end(tb_label_w, 6);
        c.gtk_widget_set_margin_top(tb_label_w, 1);
        c.gtk_widget_set_margin_bottom(tb_label_w, 1);
        c.gtk_box_append(@ptrCast(tb_box), tb_label_w);

        // Per-window taskbar buttons for the session's floating app
        // windows (populated by rebuildTitlebarApps).
        const tb_apps = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 2);
        c.gtk_widget_set_visible(tb_apps, 0);
        c.gtk_box_append(@ptrCast(tb_box), tb_apps);

        // Sub-agents chip: what the assistants running in this session
        // have delegated, and the way to their agents. Its popover is
        // filled by the Window each time it opens.
        const tb_agents = agentbadge.Chip.build();
        _ = c.g_signal_connect_data(tb_agents.popover, "show", @ptrCast(&onAgentsPopoverShow), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(tb_box), tb_agents.button);

        // Lease/roster chip: who is driving this session, and the way
        // back to the controller lease from a view-only attach.
        const tb_chip = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
        c.gtk_widget_set_visible(tb_chip, 0);
        const tb_chip_label = c.gtk_label_new("");
        // Assistant-supplied names must not widen a split pane or push
        // its Take control button out of reach.
        c.gtk_label_set_ellipsize(@ptrCast(tb_chip_label), c.PANGO_ELLIPSIZE_END);
        c.gtk_label_set_max_width_chars(@ptrCast(tb_chip_label), 32);
        const tb_chip_btn = c.gtk_button_new();
        c.gtk_button_set_child(@ptrCast(tb_chip_btn), tb_chip_label);
        c.gtk_widget_add_css_class(tb_chip_btn, "opaque");
        c.gtk_widget_add_css_class(tb_chip_btn, "sketerm-titlebar-chip");
        c.gtk_widget_set_valign(tb_chip_btn, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_can_focus(tb_chip_btn, 0);
        _ = c.g_signal_connect_data(tb_chip_btn, "clicked", @ptrCast(&onChipClicked), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(tb_chip), tb_chip_btn);
        const tb_take = c.gtk_button_new_with_label("Take control");
        c.gtk_widget_add_css_class(tb_take, "flat");
        c.gtk_widget_add_css_class(tb_take, "sketerm-titlebar-btn");
        c.gtk_widget_set_tooltip_text(tb_take, "Take this session's controller lease so your input reaches it");
        c.gtk_widget_set_visible(tb_take, 0);
        _ = c.g_signal_connect_data(tb_take, "clicked", @ptrCast(&onTakeControlClicked), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_box_append(@ptrCast(tb_chip), tb_take);
        c.gtk_widget_set_tooltip_text(tb_chip, "Click to see what the assistant is doing");
        c.gtk_box_append(@ptrCast(tb_box), tb_chip);

        // Click on the titlebar to focus the underlying GLArea so
        // typing immediately reaches that pane.
        const tb_click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(tb_click), 1);
        _ = c.g_signal_connect_data(
            tb_click,
            "pressed",
            @ptrCast(&onTitlebarClicked),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        c.gtk_widget_add_controller(tb_box, @ptrCast(tb_click));

        // Right-click on the titlebar opens the pane's own context
        // menu. It forwards to the GLArea's popover rather than
        // attaching a second one, so there is exactly one menu, one
        // action group and one pre-popup hook per pane.
        const tb_rclick = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(tb_rclick), 3);
        _ = c.g_signal_connect_data(
            tb_rclick,
            "pressed",
            @ptrCast(&onTitlebarRightClicked),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        c.gtk_widget_add_controller(tb_box, @ptrCast(tb_rclick));

        // Wrap the GLArea in a GtkGraphicsOffload (GTK ≥ 4.16). The
        // offload widget tells GTK4 to attach our rendered output as
        // a Wayland subsurface with a dmabuf, bypassing GSK's
        // offscreen-FBO + composite step. Without this, the FBO blit
        // + GTK chrome composite holds the GPU after every frame,
        // and our next `glBufferData` stalls 5-8 ms on the implicit
        // sync — visible as sluggish menu hover whenever content
        // updates. Maintainer reference + the chain that makes this
        // work for GLArea specifically: the GTK 4.16 release added
        // dmabuf export to GLArea so offload can pass-through.
        //
        // black_background=true draws a solid black under the
        // offloaded subsurface — avoids the brief transparency flash
        // on first realise while the dmabuf is still being attached.
        // ENABLED forces the offload path even when GTK can't fully
        // verify the offload is safe (fall-through is automatic if
        // the compositor or driver actually rejects it).
        //
        // Verify this is hitting the fast path with `GDK_DEBUG=offload`
        // — every frame logs either an offload success or the reason
        // it fell back (CSS effects, overlapping siblings, etc.).
        const offload = c.gtk_graphics_offload_new(area_widget);
        // Window policy is authoritative and cannot run until this pane
        // is registered. Keep it disabled across construction so a new
        // pane cannot bypass an already-animating sibling or dialog.
        c.gtk_graphics_offload_set_enabled(@ptrCast(offload), c.GTK_GRAPHICS_OFFLOAD_DISABLED);
        self.offload_guard.init(offload);
        errdefer self.offload_guard.deinit();
        c.gtk_graphics_offload_set_black_background(@ptrCast(offload), 1);
        c.gtk_widget_set_vexpand(offload, 1);
        c.gtk_widget_set_hexpand(offload, 1);

        // Wrapper that holds [titlebar][offload(GLArea)] vertically.
        // We make the wrapper the publicly-exposed widget so splits /
        // layout restore reparent the whole stack rather than just
        // the area.
        const wrap = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        const installDrag = @import("panechrome.zig").installDrag;
        installDrag(tb_label_w);
        c.gtk_widget_set_tooltip_text(tb_label_w, "Drag onto another pane to swap positions");
        installDrag(tb_host.label);
        // A press that ends where it began, and is no drag to another pane.
        const tb_host_click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(tb_host_click), 1);
        _ = c.g_signal_connect_data(tb_host_click, "released", @ptrCast(&onComputerClicked), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(tb_host.label, @ptrCast(tb_host_click));
        c.gtk_widget_set_cursor_from_name(tb_host.label, "pointer");
        c.gtk_widget_set_hexpand(wrap, 1);
        c.gtk_widget_set_vexpand(wrap, 1);
        c.gtk_box_append(@ptrCast(wrap), tb_box);
        c.gtk_box_append(@ptrCast(wrap), offload);

        self.wrapper_box = wrap;
        self.offload_widget = offload;
        self.titlebar.box = tb_box;
        self.titlebar.host = tb_host;
        self.titlebar.label = @ptrCast(@alignCast(tb_label_w));
        self.titlebar.apps_box = tb_apps;
        self.titlebar.chip = tb_chip;
        self.titlebar.chip_label = @ptrCast(@alignCast(tb_chip_label));
        self.titlebar.take_btn = tb_take;
        self.titlebar.agents = tb_agents;

        // The widgets-dead fence: closing a pane destroys its widget
        // subtree immediately while Pane.deinit is deferred, so late
        // teardown must know when the pointers stop being widgets.
        _ = c.g_signal_connect_data(wrap, "destroy", @ptrCast(&onWrapperDestroy), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        // Pane is the Terminal's user_ctx for ALL sink callbacks.
        // Pane dispatches: image → its own store, clipboard/title →
        // forwarded to Window if its sinks are set.
        terminal.user_ctx = @ptrCast(self);
        terminal.on_image = onImageEvent;
        terminal.on_image_delete_full = onImageDeleteFullEvent;
        terminal.on_image_animation = onImageAnimationEvent;
        terminal.on_title = onTitleEvent;
        terminal.on_cwd_changed = onCwdEvent;
        terminal.on_program_changed = onProgramEvent;
        terminal.on_clipboard_set = onClipboardEvent;
        terminal.on_clipboard_get = onClipboardGetEvent;
        terminal.on_glyph_coverage = onGlyphCoverageEvent;
        terminal.on_render_request = onRenderRequest;
        terminal.on_snapshot = onGridGeometry;
        terminal.on_text_cleared = onGridGeometry;
        terminal.on_connection_state = onConnectionStateEvent;
        terminal.on_activity = onActivityEvent;
        terminal.on_notification = onNotificationEvent;
        terminal.on_progress = onProgressEvent;
        terminal.on_transfer = onTransferEvent;
        terminal.on_cmd_status = onCmdStatusEvent;
        terminal.on_bell = onBellEvent;
        terminal.on_pointer_shape = onPointerShapeEvent;
        terminal.on_set_profile = onSetProfileEvent;
        terminal.on_session_renamed = onSessionRenamedEvent;
        terminal.on_rename_refused = onRenameRefusedEvent;
        terminal.on_session_peer = onSessionPeerEvent;
        terminal.on_peers = onPeersChanged;
        terminal.on_app_view = onAppViewEvent;
        terminal.on_app_window = onAppWindowEvent;

        // M4: keyboard input → PTY (also handles shortcuts).
        self.input_ctx = try input.attach(area_widget, terminal, allocator);
        if (self.input_ctx) |ictx| {
            ictx.pane_ctx = @ptrCast(self);
            ictx.autohide_set = setCursorHiddenSink;
            ictx.browser_toggle = toggleBrowserFaceSink;
            ictx.editor_toggle = toggleEditorFaceSink;
            ictx.web_toggle = toggleWebFaceSink;
            ictx.panel_toggle = togglePanelFaceSink;
            ictx.link_verb = linkVerbSink;
            ictx.selection_changed = selectionChangedSink;
            ictx.notice = noticeSink;
            ictx.context_menu = contextMenuAtCursorSink;
        }

        // Mouse-wheel scroll → adjust view_offset.
        // (Resize → grid geometry → TIOCSWINSZ is the surface's.)
        const scroll_ctrl = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
        _ = c.g_signal_connect_data(
            scroll_ctrl,
            "scroll",
            @ptrCast(&onScroll),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        c.gtk_widget_add_controller(area_widget, @ptrCast(scroll_ctrl));

        // Left-button drag → selection (and ctrl-click on links).
        const drag = c.gtk_gesture_drag_new();
        c.gtk_gesture_single_set_button(@ptrCast(drag), 1);
        _ = c.g_signal_connect_data(drag, "drag-begin", @ptrCast(&onDragBegin), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(drag, "drag-update", @ptrCast(&onDragUpdate), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(drag, "drag-end", @ptrCast(&onDragEnd), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(drag));

        // Right-click context allocations are owned by their GTK closures and
        // may be released after Pane teardown while the widget tree unwinds.
        try menu.attachWithPrePopup(area_widget, allocator, paneMenuSink, @ptrCast(self), .{
            .instead = paneRightClick,
            .pre_popup = paneMenuPrePopup,
            .ctx = @ptrCast(self),
        });

        // Mouse reporting (DECSET 1006). Click controller covers
        // press / release for any button; emits the SGR sequence
        // when mouse_mode is enabled by the shell-side app.
        const click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(click), 0); // any button
        _ = c.g_signal_connect_data(click, "pressed", @ptrCast(&onMousePressed), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(click, "released", @ptrCast(&onMouseReleased), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(click));

        // Mouse motion → hover tooltip for OSC 8 hyperlinks.
        const motion = c.gtk_event_controller_motion_new();
        _ = c.g_signal_connect_data(
            motion,
            "motion",
            @ptrCast(&onMotion),
            @ptrCast(self),
            null,
            c.G_CONNECT_DEFAULT,
        );
        c.gtk_widget_add_controller(area_widget, @ptrCast(motion));
        c.gtk_widget_set_has_tooltip(area_widget, 1);

        // File drag & drop → paste shell-quoted path(s). Accepts a
        // sketerm browser drag (its host-qualified specs, never a
        // fetched copy), file lists from file managers and plain text
        // as fallback.
        const drop = c.gtk_drop_target_new(c.G_TYPE_INVALID, @intCast(c.GDK_ACTION_COPY));
        var drop_types = [_]c.GType{ dragspecs.gtype(), c.gdk_file_list_get_type(), c.G_TYPE_STRING };
        c.gtk_drop_target_set_gtypes(drop, &drop_types, drop_types.len);
        _ = c.g_signal_connect_data(drop, "drop", @ptrCast(&onFileDrop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(drop));

        // Focus reporting (DECSET 1004). Apps that opt in get
        // \x1b[I on enter, \x1b[O on leave.
        const focus = c.gtk_event_controller_focus_new();
        _ = c.g_signal_connect_data(focus, "enter", @ptrCast(&onFocusEnter), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(focus, "leave", @ptrCast(&onFocusLeave), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(focus));

        // macOS: (de)attach the VoiceOver element as the pane's window
        // backing comes and goes (no-op signal handlers on Linux).
        // The surface has its own "map" handler for tick/animation
        // resume; these carry only the a11y half.
        _ = c.g_signal_connect_data(area_widget, "map", @ptrCast(&onAreaMap), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(area_widget, "unmap", @ptrCast(&onAreaUnmap), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        return self;
    }

    /// Run `action` on this pane: its own input tier first, then the
    /// Window's shortcut sink, which is the same path a keybind takes.
    /// A verb the pane declines (no face to swap to, no link captured)
    /// still reaches the Window, which explains itself instead of doing
    /// nothing.
    pub fn runAction(self: *Pane, action: Action) void {
        const ictx = self.input_ctx orelse return;
        if (input.runAction(ictx, action) != 0) return;
        if (ictx.shortcut_sink) |f| f(ictx.shortcut_ctx, action);
    }

    /// Whether `action` has something to act on in this pane now. The
    /// pane's menu greys out the rows that have not and the palette
    /// leaves them out; what asks nothing of a pane always has.
    pub fn canAct(self: *Pane, action: Action) bool {
        const screen = self.terminal.screen;
        const remote = self.terminal.remote;
        const front = self.faces.raised();
        return switch (action) {
            // hasContent, not isActive: a bare left click leaves an
            // active selection with nothing in it.
            .copy_selection => if (self.webFaceVisible()) self.pageCanAct(action) else screen.selection.hasContent(),
            .paste_clipboard => !self.webFaceVisible() or self.pageCanAct(action),
            .search_open => front == null or front.?.search != null,
            .font_inc, .font_dec => front == null or front.?.zoom != null,
            .font_reset => if (self.webFaceVisible()) self.pageCanAct(action) else front == null or front.?.zoom != null,
            .copy_command_output, .select_command_output => screen.lastCommandOutputAvailable(),
            .clear_scrollback => screen.scrollbackCount() > 0,
            .scrollback_top, .scrollback_page_up => screen.clampedViewOffset() < screen.viewableScrollback(),
            .scrollback_bottom, .scrollback_page_down => screen.clampedViewOffset() > 0,
            .prompt_prev, .prompt_next => screen.prompt_marks_len > 0,
            // A session that ends with its pane has nothing to detach.
            .mux_detach, .mux_rename, .mux_kill => if (remote) |r| !r.ephemeral else false,
            .upload_file, .download_file => if (remote) |r| r.host != null else false,
            .set_peer_subject => self.terminal.sessionPeer() != null,
            .session_names => remote != null,
            .record_session => !self.terminal.recording,
            .record_session_stop => self.terminal.recording,
            .toggle_browser_face => self.hasBrowserFace(),
            .toggle_editor_face => self.hasEditorFace(),
            .toggle_web_face => self.hasWebFace(),
            .toggle_panel_face => self.hasPanelFace(),
            .web_hints,
            .web_reader,
            .web_devtools,
            .web_print_pdf,
            .web_print,
            .web_fill_password,
            .web_site_info,
            .web_route_menu,
            .web_route_direct,
            .web_route_tor,
            => self.pageCanAct(action),
            else => true,
        };
    }

    /// `canAct` for the pane's web page; false when it has none.
    fn pageCanAct(self: *Pane, action: Action) bool {
        const page = @import("webface.zig").WebFace.fromPane(self) orelse return false;
        return page.canAct(action);
    }

    /// Wired into input.zig's `context_menu`: the Menu key / Shift+F10
    /// path. Pops the SAME popover a right-click does, anchored at the
    /// caret, and runs the same pre-popup hook — so link rows, session
    /// rows and every sensitivity below reflect current state.
    fn contextMenuAtCursorSink(ctx: ?*anyopaque) bool {
        const self = cast.userData(Pane, ctx);
        if (self.nonTerminalFaceVisible()) return false;
        const at = self.surface.cursorAnchor();
        return menu.popupAt(@ptrCast(self.surface.area), at.x, at.y);
    }

    /// True while a face (editor/browser/web) covers the grid. The pane
    /// menu's gesture lives on the GLArea, which is UNMAPPED then, so
    /// the only paths that can still reach it are the titlebar and the
    /// keyboard sink — and neither is about the terminal any more.
    /// Popping it would offer Reset Terminal over an editor, against a
    /// widget that is not on screen.
    pub fn nonTerminalFaceVisible(self: *Pane) bool {
        return self.editorFaceVisible() or self.browserFaceVisible() or self.webFaceVisible();
    }

    /// Send a font size request to the face in front.
    /// @return true when a face covers the terminal, whose font must
    ///         then stay as it is, also when that face has one size.
    pub fn faceZoom(self: *Pane, delta: i32, reset: bool) bool {
        const face = self.faces.raised() orelse return false;
        if (face.zoom) |zoom| zoom(face.ctx.?, delta, reset);
        return true;
    }

    /// Open the search of the face in front.
    /// @return null while the terminal shows, false for a face that has
    ///         nothing to search.
    pub fn faceSearch(self: *Pane) ?bool {
        const face = self.faces.raised() orelse return null;
        const search = face.search orelse return false;
        search(face.ctx.?);
        return true;
    }

    /// Wired into input.zig's autohide_set. Lets onKeyPressed flip
    /// Pane.cursor_hidden without input.zig importing pane.zig.
    fn setCursorHiddenSink(ctx: ?*anyopaque, hidden: bool) void {
        const self = cast.userData(Pane, ctx);
        self.cursor_hidden = hidden;
    }

    /// Wired into input.zig's browser_toggle: the `toggle_browser_face`
    /// action, dispatched without input.zig importing pane.zig.
    fn toggleBrowserFaceSink(ctx: ?*anyopaque) bool {
        const self = cast.userData(Pane, ctx);
        return self.toggleBrowserFace();
    }

    /// Wired into input.zig's editor_toggle: the `toggle_editor_face`
    /// action, dispatched without input.zig importing pane.zig.
    fn toggleEditorFaceSink(ctx: ?*anyopaque) bool {
        const self = cast.userData(Pane, ctx);
        return self.toggleEditorFace();
    }

    /// Wired into input.zig's web_toggle: the `toggle_web_face`
    /// action, dispatched without input.zig importing pane.zig.
    fn toggleWebFaceSink(ctx: ?*anyopaque) bool {
        const self = cast.userData(Pane, ctx);
        if (!self.hasWebFace()) return false;
        self.setWebVisible(!self.webFaceVisible());
        return true;
    }

    fn togglePanelFaceSink(ctx: ?*anyopaque) bool {
        return cast.userData(Pane, ctx).togglePanelFace();
    }

    /// Wired into input.zig's link_verb: open or copy the link the
    /// context menu captured at popup time.
    fn linkVerbSink(ctx: ?*anyopaque, copy: bool) bool {
        const self = cast.userData(Pane, ctx);
        const uri = self.menu_link_uri orelse return false;
        if (uri.len == 0) return false;
        if (copy) {
            clipboard.copyText(self.allocator, @ptrCast(self.surface.area), uri);
        } else {
            launchUri(uri);
        }
        return true;
    }

    fn selectionChangedSink(ctx: ?*anyopaque) void {
        cast.userData(Pane, ctx).a11yNudge();
    }

    /// Push the current selection to PRIMARY (always, for middle-
    /// click paste) and optionally to the SYSTEM clipboard
    /// (`copy_on_selection`). No-op when the selection is empty.
    fn pushSelectionToClipboards(self: *Pane) void {
        const screen = self.terminal.screen;
        if (!screen.selection.isActive()) return;
        const text = screen.extractSelection(self.allocator) catch return;
        defer self.allocator.free(text);
        if (text.len == 0) return;
        const cstr = self.allocator.allocSentinel(u8, text.len, 0) catch return;
        defer self.allocator.free(cstr);
        @memcpy(cstr, text);
        clipboard.copyToPrimary(@ptrCast(self.surface.area), cstr);
        if (self.mouse.copy_on_selection) {
            clipboard.copyToClipboard(@ptrCast(self.surface.area), cstr);
        }
    }

    pub const CellPos = TerminalSurface.CellPos;

    /// Hover tooltip for a link: the URI, plus the Ctrl+click hint
    /// when single-click open is off (otherwise the pointer-cursor
    /// affordance lies — plain clicks do nothing).
    fn setLinkTooltip(self: *Pane, uri: []const u8) void {
        const hint = "\nCtrl+click to open";
        var buf: [4096 + hint.len]u8 = undefined;
        const n = @min(uri.len, 4095);
        @memcpy(buf[0..n], uri[0..n]);
        var end = n;
        if (!self.mouse.link_single_click) {
            @memcpy(buf[end .. end + hint.len], hint);
            end += hint.len;
        }
        buf[end] = 0;
        c.gtk_widget_set_tooltip_text(@ptrCast(self.surface.area), &buf);
    }

    pub fn deinit(self: *Pane) void {
        // Defensive: unmap normally detaches first, but a pane torn down
        // while still mapped must not leave a dangling AX child.
        detachA11y(self);
        // Last-resort sever for a teardown path that never called
        // severFaces() while the widgets were alive. Idempotent, so it
        // is a no-op on every ordinary path.
        self.severFaces();
        // A pane deinited while its widgets still exist (window
        // teardown order varies) must not leave the destroy fence
        // pointing at freed memory.
        if (!self.widgets_dead) {
            if (self.wrapper_box) |wrap| {
                _ = c.g_signal_handlers_disconnect_matched(
                    @ptrCast(wrap),
                    c.G_SIGNAL_MATCH_FUNC | c.G_SIGNAL_MATCH_DATA,
                    0,
                    0,
                    null,
                    @ptrCast(@constCast(&onWrapperDestroy)),
                    @ptrCast(self),
                );
            }
        }
        self.surface.deinit();
        if (self.input_ctx) |ictx| self.allocator.destroy(ictx);
        if (self.menu_link_uri) |uri| self.allocator.free(uri);
        if (self.titlebar_text) |t| self.allocator.free(t);
        if (self.face_title) |t| self.allocator.free(t);
        self.dropFaceIcon();
        self.setUnrestoredMux("", "", "");
        self.freeSpawnArgv();
        self.allocator.destroy(self);
    }

    /// Sever the renderer callbacks and every face while the pane's widget subtree is still alive.
    ///
    /// THE single teardown entry point: every path that is about to
    /// destroy a pane's widgets (close, split-collapse, mux takeover,
    /// tab-close sweep, `Window.unlistPane`) calls this and nothing
    /// else. It used to be a hand-copied list of `detachIm();
    /// detachBrowser();` at four call sites, and the editor face —
    /// added later — was never added to any of them, so it was severed
    /// only from the deferred `Pane.deinit`, i.e. against widgets GTK
    /// had already finalized.
    /// Re-read the lease chip (a watch's lease changed, a page ended).
    pub fn refreshLeaseChip(self: *Pane) void {
        updateTitlebarActivity(self);
    }

    /// The agents of this pane's session (`assistants.zig`, every roster
    /// refresh). An unchanged tally touches no widget, so the 3 s tick
    /// can never flap the titlebar or resize the grid.
    pub fn setAgentTally(self: *Pane, tally: AgentTally) void {
        if (self.widgets_dead or self.agent_tally.eql(tally)) return;
        const was_shown = self.agent_tally.total > 0;
        self.agent_tally = tally;
        if (self.titlebar.agents) |*chip| _ = chip.set(tally);
        if (was_shown != (tally.total > 0)) updateTitlebarActivity(self);
    }

    pub fn severFaces(self: *Pane) void {
        const was_severing = self.severing_faces;
        self.severing_faces = true;
        defer self.severing_faces = was_severing;
        self.offload_guard.deinit();
        if (!self.widgets_dead and !self.surface.callbacks_severed) {
            self.setGraphicsOffload(false);
            detachA11y(self);
            inline for (.{ &onAreaMap, &onAreaUnmap }) |handler| {
                _ = c.g_signal_handlers_disconnect_matched(
                    @ptrCast(self.surface.area),
                    c.G_SIGNAL_MATCH_FUNC | c.G_SIGNAL_MATCH_DATA,
                    0,
                    0,
                    null,
                    @ptrCast(@constCast(handler)),
                    @ptrCast(self),
                );
            }
        }
        self.surface.sever(self.widgets_dead);
        self.detachIm();
        self.detachBrowser();
        self.detachEditor();
        self.detachPanel();
        self.detachWeb();
        self.detachAppHost();
        // AT-SPI bridge: drop the Terminal back-pointer and cancel the
        // coalescing timer before the Terminal can die. The area's own
        // ::destroy severs too, but on ordinary paths the Terminal is
        // torn down first — this call is the one that runs in time.
        // Skip once the widgets are gone (last-resort deinit call): the
        // destroy signal already severed, and self.surface.area then dangles.
        if (!platform.is_macos and !self.widgets_dead) a11y.sever(@ptrCast(self.surface.area));
    }

    /// Nudge the AT-SPI bridge after a host-side selection mutation —
    /// selection lives GUI-side, so no daemon drain (and thus no
    /// onRenderRequest) announces it. Coalesced in the bridge; free
    /// when no screen reader is attached.
    fn a11yNudge(self: *Pane) void {
        if (platform.is_macos) return;
        a11y.notifyChanged(@ptrCast(self.surface.area));
    }

    /// Adopt an existing AppHost (a tabless session materialized
    /// into this pane): wire the pane callbacks and embed its
    /// primary window.
    pub fn adoptAppHost(self: *Pane, host_opaque: *anyopaque) void {
        const AppHost = @import("../wlapp.zig").AppHost;
        const h: *AppHost = @ptrCast(@alignCast(host_opaque));
        self.app.host = host_opaque;
        h.embed_ctx = @ptrCast(self);
        h.on_embed = onAppEmbedChanged;
        h.on_request_embed = onAppRequestEmbed;
        installEmbedBox(self, h);
        h.popIn();
    }

    /// Attach a file-browser face (src/ui/browser.zig): the widget
    /// joins the pane's wrapper box as a second face; the terminal
    /// stays alive underneath (it IS "Open Terminal Here"). The pane
    /// owns teardown: `deinit_cb(ctx)` runs from detachBrowser.
    pub fn attachBrowser(
        self: *Pane,
        face: *c.GtkWidget,
        ctx: *anyopaque,
        prepare_destroy_cb: *const fn (*anyopaque, widgets_dead: bool) void,
        deinit_cb: *const fn (*anyopaque) void,
        focus_cb: *const fn (*anyopaque) void,
    ) void {
        const wrap = self.wrapper_box orelse return;
        self.detachBrowser();
        self.faces.browser.install(wrap, face, ctx, prepare_destroy_cb, deinit_cb, focus_cb);
        self.setBrowserVisible(true);
    }

    /// Flip between the browser face and the terminal face. Hiding the
    /// browser raises the strip that flips back: the terminal face has
    /// no browser toolbar to click, so without it the trip is one-way.
    pub fn setBrowserVisible(self: *Pane, show: bool) void {
        const bw = self.faces.browser.widget orelse return;
        c.gtk_widget_set_visible(bw, if (show) @as(c_int, 1) else 0);
        // The face title belongs to whichever face is raised: drop it
        // on every flip; the focus callback below re-asserts it.
        self.clearFaceTitle();
        if (show) {
            // Faces are exclusive: raising the browser hides an
            // editor, panel or web face too.
            self.faces.hideAllBut(.browser);
        }
        if (self.offload_widget) |ow|
            c.gtk_widget_set_visible(ow, if (show) @as(c_int, 0) else 1);
        setBrowserBanner(self, !show);
        // Focus follows the visible face, in BOTH directions. A hidden
        // widget cannot hold GTK focus, so leaving it on the GL area
        // while the browser shows left the keyboard talking to nothing:
        // no chord, no type-ahead, and no way back by keyboard either.
        if (show) {
            self.faces.browser.grabFocus();
        } else {
            _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
        }
        self.refreshComputer();
    }

    /// True when this pane has a browser face at all (visible or not).
    pub fn hasBrowserFace(self: *Pane) bool {
        return self.faces.browser.present();
    }

    /// Put the keyboard in what the pane shows: the raised face, else
    /// the terminal. A face hides the terminal's area, and a hidden
    /// widget cannot hold the focus: aiming at that loses the keyboard.
    pub fn focusFace(self: *Pane) void {
        if (self.faces.raised()) |slot| return slot.grabFocus();
        _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
    }

    /// Its title bar grey and its terminal dimmed as configured: the
    /// keyboard is somewhere else.
    pub fn lookInactive(self: *Pane) void {
        self.setTitlebarActive(false);
        self.surface.stopBlinkTimer();
        self.surface.setFocused(false);
    }

    /// `focusFace` for a pane that comes to the front, unless the
    /// keyboard is somewhere in it already (a web page's address bar).
    pub fn grabFocus(self: *Pane) void {
        const mine = self.widget();
        if (c.gtk_widget_get_root(mine)) |root| if (c.gtk_root_get_focus(root)) |focus| {
            if (c.gtk_widget_is_visible(focus) != 0 and c.gtk_widget_is_ancestor(focus, mine) != 0) {
                // Asked for again all the same: after a reparent GTK
                // still has it here, and takes it away at the next frame.
                return c.gtk_root_set_focus(root, focus);
            }
        };
        self.focusFace();
    }

    /// End a face its `detach` took off the pane. One behind another
    /// leaves that as it is; one in front uncovers the terminal, and the
    /// keyboard that was in it goes there: left to itself GTK looks for
    /// the next button that takes a focus, and the shell gets no keys.
    fn dropFace(self: *Pane, old: paneface.Slot) void {
        if (!self.widgets_dead and self.faces.raised() != null)
            return old.teardown(false, self.wrapper_box, null);
        const had_keyboard = !self.widgets_dead and !self.severing_faces and old.hasFocus();
        self.clearFaceTitle();
        old.teardown(self.widgets_dead, self.wrapper_box, self.offload_widget);
        if (had_keyboard) self.focusFace();
        self.refreshComputer();
    }

    /// Whether the pane's shell is one the user knows of. A file browser,
    /// a web page and an editor each come with a shell underneath: until
    /// it has been brought up once, closing the pane loses nothing with it.
    pub fn shellKnown(self: *Pane) bool {
        return self.surface.painted or self.faces.raised() == null;
    }

    /// True while the browser face is the one showing.
    pub fn browserFaceVisible(self: *Pane) bool {
        return self.faces.browser.visible();
    }

    /// Swap the pane's two faces. @return false when there is no
    /// browser face to swap to, so a caller can say so instead of
    /// silently doing nothing.
    pub fn toggleBrowserFace(self: *Pane) bool {
        if (!self.hasBrowserFace()) return false;
        self.setBrowserVisible(!self.browserFaceVisible());
        return true;
    }

    /// Tear the browser face down without freeing its state during GTK destruction signals.
    pub fn detachBrowser(self: *Pane) void {
        // Clear pane ownership first so widget-destruction signals cannot
        // re-enter through the pane and try to detach the same face again.
        const old = self.faces.browser.take();
        // No browser face left to return to.
        self.editor_prev_face = .terminal;
        self.dropFace(old);
        // No face left to go back to.
        if (!self.widgets_dead) setBrowserBanner(self, false);
    }

    /// Attach a text-editor face: the widget joins the pane's wrapper
    /// box as another face; the terminal stays alive underneath. Same
    /// ownership contract as attachBrowser.
    pub fn attachEditor(
        self: *Pane,
        face: *c.GtkWidget,
        ctx: *anyopaque,
        prepare_destroy_cb: *const fn (*anyopaque, widgets_dead: bool) void,
        deinit_cb: *const fn (*anyopaque) void,
        focus_cb: *const fn (*anyopaque) void,
    ) void {
        const wrap = self.wrapper_box orelse return;
        self.detachEditor();
        self.faces.editor.install(wrap, face, ctx, prepare_destroy_cb, deinit_cb, focus_cb);
        self.setEditorVisible(true);
    }

    /// Flip between the editor face and whatever else the pane shows
    /// (terminal, or a browser face — showing the editor hides both).
    /// Hiding it returns to whichever face the raise displaced, so a
    /// pane converted from the file browser goes back to the browser.
    pub fn setEditorVisible(self: *Pane, show: bool) void {
        const ew = self.faces.editor.widget orelse return;
        // Record the displaced face on the RAISE only. A raise over a
        // visible browser is the interesting case; `terminal` is only
        // recorded when the editor was actually down, so a redundant
        // show (the attach path re-raising an existing face) cannot
        // overwrite the memory. GTK4 widgets are visible by default,
        // so a freshly appended face reads as visible here — hence the
        // browser check comes first.
        if (show) {
            if (self.browserFaceVisible())
                self.editor_prev_face = .browser
            else if (c.gtk_widget_get_visible(ew) == 0)
                self.editor_prev_face = .terminal;
        }
        c.gtk_widget_set_visible(ew, if (show) @as(c_int, 1) else 0);
        // Face title follows the raised face; the focus callback (or
        // setBrowserVisible below) re-asserts the new face's title.
        self.clearFaceTitle();
        if (!show and self.editor_prev_face == .browser and self.hasBrowserFace()) {
            // setBrowserVisible owns the rest: offload widget, banner
            // and focus.
            self.setBrowserVisible(true);
            return;
        }
        if (show) {
            self.faces.hideAllBut(.editor);
            if (self.offload_widget) |ow| c.gtk_widget_set_visible(ow, 0);
            self.faces.editor.grabFocus();
        } else {
            if (self.offload_widget) |ow| c.gtk_widget_set_visible(ow, 1);
            _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
        }
        self.refreshComputer();
    }

    pub fn hasEditorFace(self: *Pane) bool {
        return self.faces.editor.present();
    }

    /// True when hiding the editor face will raise the file browser
    /// rather than the shell — the editor's "back" affordance names
    /// its destination from this.
    pub fn editorReturnsToBrowser(self: *Pane) bool {
        return self.editor_prev_face == .browser and self.hasBrowserFace();
    }

    pub fn editorFaceVisible(self: *Pane) bool {
        return self.faces.editor.visible();
    }

    /// Swap editor face and shell. @return false when there is no
    /// editor face to swap to.
    pub fn toggleEditorFace(self: *Pane) bool {
        if (!self.hasEditorFace()) return false;
        self.setEditorVisible(!self.editorFaceVisible());
        return true;
    }

    /// Two-phase editor teardown, tolerant of dead widgets — mirror
    /// of detachBrowser.
    pub fn detachEditor(self: *Pane) void {
        const old = self.faces.editor.take();
        self.editor_prev_face = .terminal;
        self.dropFace(old);
    }

    /// Attach a panel face (src/ui/panel/view.zig): the widget joins
    /// the pane's wrapper box as another face; the terminal stays alive
    /// underneath. Identical ownership contract to attachEditor — the
    /// view's exported `prepareDestroyCb`/`destroyCb`/`focusCb`
    /// trampolines match these parameters by design.
    pub fn attachPanel(
        self: *Pane,
        face: *c.GtkWidget,
        ctx: *anyopaque,
        prepare_destroy_cb: *const fn (*anyopaque, widgets_dead: bool) void,
        deinit_cb: *const fn (*anyopaque) void,
        focus_cb: *const fn (*anyopaque) void,
    ) bool {
        const wrap = self.wrapper_box orelse return false;
        self.detachPanel();
        self.faces.panel.install(wrap, face, ctx, prepare_destroy_cb, deinit_cb, focus_cb);
        self.setPanelVisible(true);
        return true;
    }

    pub fn canAdoptPanelFace(self: *const Pane) bool {
        return !self.widgets_dead and !self.severing_faces and
            self.wrapper_box != null and self.faces.panel.ctx == null;
    }

    pub fn isSeveringFaces(self: *const Pane) bool {
        return self.severing_faces;
    }

    /// Flip between the panel face and whatever else the pane shows
    /// (terminal, browser or editor — showing the panel hides them all).
    pub fn setPanelVisible(self: *Pane, show: bool) void {
        const pw = self.faces.panel.widget orelse return;
        if (show) {
            // A panel just attached reads as visible already, so the
            // others are asked first.
            const covered: ?paneface.Kind = for ([_]paneface.Kind{ .browser, .editor, .web }) |kind| {
                if (self.faces.slot(kind).visible()) break kind;
            } else null;
            if (covered != null or c.gtk_widget_get_visible(pw) == 0) self.panel_prev_face = covered;
        }
        c.gtk_widget_set_visible(pw, if (show) @as(c_int, 1) else 0);
        if (!show and self.uncover(self.panel_prev_face, true)) return;
        // The panel face carries no title of its own; drop any other
        // face's leftover so the OSC title shows underneath.
        self.clearFaceTitle();
        if (show) {
            self.faces.hideAllBut(.panel);
            if (self.offload_widget) |ow| c.gtk_widget_set_visible(ow, 0);
            self.faces.panel.grabFocus();
        } else {
            if (self.offload_widget) |ow| c.gtk_widget_set_visible(ow, 1);
            _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
        }
        self.refreshComputer();
    }

    /// Raise `kind`, the face something above it covered. `keyboard` gives
    /// it the keyboard too; without it that stays where it is, which may be
    /// another pane. @return false when that face is gone.
    fn uncover(self: *Pane, kind: ?paneface.Kind, keyboard: bool) bool {
        const face = kind orelse return false;
        if (!self.faces.slot(face).present()) return false;
        const root = c.gtk_widget_get_root(self.widget());
        const elsewhere = if (keyboard or root == null) null else c.gtk_root_get_focus(root);
        const editor_prev = self.editor_prev_face;
        switch (face) {
            .browser => self.setBrowserVisible(true),
            .editor => self.setEditorVisible(true),
            .web => self.setWebVisible(true),
            .panel => self.setPanelVisible(true),
        }
        // Coming back is no raise: the editor still came from where it did.
        self.editor_prev_face = editor_prev;
        if (elsewhere) |w| c.gtk_root_set_focus(root, w);
        return true;
    }

    pub fn hasPanelFace(self: *Pane) bool {
        return self.faces.panel.present();
    }

    pub fn panelFaceVisible(self: *Pane) bool {
        return self.faces.panel.visible();
    }

    /// Swap panel face and shell. @return false when there is no panel
    /// face to swap to.
    pub fn togglePanelFace(self: *Pane) bool {
        if (!self.hasPanelFace()) return false;
        self.setPanelVisible(!self.panelFaceVisible());
        return true;
    }

    /// Two-phase panel teardown, tolerant of dead widgets — mirror of
    /// detachEditor. Reached from `severFaces`, never from a call site.
    pub fn detachPanel(self: *Pane) void {
        const old = self.faces.panel.take();
        const covered = self.panel_prev_face;
        self.panel_prev_face = null;
        if (!self.widgets_dead and !self.severing_faces and old.visible()) _ = self.uncover(covered, old.hasFocus());
        self.dropFace(old);
    }

    /// Attach a web face (src/ui/webface.zig): the widget joins the
    /// pane's wrapper box as another face; the terminal stays alive
    /// underneath. Identical ownership contract to attachPanel.
    pub fn attachWeb(
        self: *Pane,
        face: *c.GtkWidget,
        ctx: *anyopaque,
        prepare_destroy_cb: *const fn (*anyopaque, widgets_dead: bool) void,
        deinit_cb: *const fn (*anyopaque) void,
        focus_cb: *const fn (*anyopaque) void,
    ) bool {
        const wrap = self.wrapper_box orelse return false;
        self.detachWeb();
        self.faces.web.install(wrap, face, ctx, prepare_destroy_cb, deinit_cb, focus_cb);
        self.setWebVisible(true);
        return true;
    }

    /// Flip between the web face and whatever else the pane shows
    /// (terminal, browser, editor or panel — showing it hides them all).
    pub fn setWebVisible(self: *Pane, show: bool) void {
        const ww = self.faces.web.widget orelse return;
        c.gtk_widget_set_visible(ww, if (show) @as(c_int, 1) else 0);
        // The tab sidebar lists this pane's browser PAGES only while
        // the web face is visible; flipping the face flips what the
        // sidebar should be showing.
        if (c.gtk_widget_get_root(ww)) |root| {
            if (@import("remotectl.zig").windowFromGtk(@ptrCast(@alignCast(root)))) |win|
                win.sidebarRefresh();
        }
        // Face title follows the raised face; the focus callback
        // re-asserts the web face's page title.
        self.clearFaceTitle();
        if (show) {
            self.faces.hideAllBut(.web);
            if (self.offload_widget) |ow| c.gtk_widget_set_visible(ow, 0);
            self.faces.web.grabFocus();
        } else {
            if (self.offload_widget) |ow| c.gtk_widget_set_visible(ow, 1);
            _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
        }
        self.refreshComputer();
    }

    pub fn hasWebFace(self: *Pane) bool {
        return self.faces.web.present();
    }

    pub fn webFaceVisible(self: *Pane) bool {
        return self.faces.web.visible();
    }

    /// Two-phase web teardown, tolerant of dead widgets — mirror of
    /// detachPanel. Reached from `severFaces`, never from a call site.
    pub fn detachWeb(self: *Pane) void {
        const old = self.faces.web.take();
        self.dropFace(old);
    }

    fn onWrapperDestroy(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Pane, user);
        self.widgets_dead = true;
    }

    /// Sever the pane from its AppHost: return any embedded view to
    /// its hidden window and drop the host's pane callbacks. Must run
    /// BEFORE the pane's widget tree is torn down (the embedded
    /// overlay lives inside it). Idempotent.
    pub fn detachAppHost(self: *Pane) void {
        const AppHost = @import("../wlapp.zig").AppHost;
        if (self.app.host) |hp| {
            const h: *AppHost = @ptrCast(@alignCast(hp));
            h.releaseEmbed();
        }
        self.app.host = null;
        self.app.embed_active = false;
    }

    /// Sever the terminal face's IM context NOW. Prefer `severFaces`;
    /// this is the per-face half of it. The IM context is not owned by
    /// the widget tree, so GTK can still emit `commit` /
    /// `preedit-changed` (fcitx5/ibus route asynchronously through
    /// D-Bus) between the widget surgery and the deferred `Pane.deinit`,
    /// and those handlers dereference the dangling GLArea (Gtk-CRITICAL
    /// in gtk_gl_area_queue_render). Idempotent. Dropping the ref here
    /// also plugs the one-IM-context-per-closed-pane leak (and its
    /// inner D-Bus name watch).
    pub fn detachIm(self: *Pane) void {
        const ictx = self.input_ctx orelse return;
        const im = ictx.im orelse return;
        ictx.im = null;
        im.deinit();
    }

    fn freeSpawnArgv(self: *Pane) void {
        if (self.spawn_argv) |av| {
            for (av) |a| self.allocator.free(a);
            self.allocator.free(av);
            self.spawn_argv = null;
        }
    }

    /// Record the child's argv (NUL-terminated form, as handed to
    /// Pty.spawn). Best-effort: on OOM the pane simply keeps no argv
    /// and layout save falls back to $SHELL.
    pub fn setSpawnArgv(self: *Pane, argv: []const [*:0]const u8) void {
        self.freeSpawnArgv();
        const out = self.allocator.alloc([]u8, argv.len) catch return;
        for (argv, 0..) |a, i| {
            out[i] = self.allocator.dupe(u8, std.mem.span(a)) catch {
                for (out[0..i]) |s| self.allocator.free(s);
                self.allocator.free(out);
                return;
            };
        }
        self.spawn_argv = out;
    }

    pub const UnrestoredMux = struct { session: []u8, host: []u8, cwd: []u8 };

    /// Remember (or with an empty `session` forget) the saved session a
    /// restore has yet to bring back into this pane, and its folder there.
    pub fn setUnrestoredMux(self: *Pane, session: []const u8, host: []const u8, cwd: []const u8) void {
        if (self.unrestored_mux) |old| {
            self.allocator.free(old.session);
            self.allocator.free(old.host);
            self.allocator.free(old.cwd);
            self.unrestored_mux = null;
        }
        if (session.len == 0) return;
        const s = self.allocator.dupe(u8, session) catch return;
        const h = self.allocator.dupe(u8, host) catch return self.allocator.free(s);
        const d = self.allocator.dupe(u8, cwd) catch {
            self.allocator.free(s);
            return self.allocator.free(h);
        };
        self.unrestored_mux = .{ .session = s, .host = h, .cwd = d };
    }

    pub fn widget(self: *Pane) *c.GtkWidget {
        if (self.wrapper_box) |w| return w;
        return @ptrCast(self.surface.area);
    }

    // ── TerminalSurface forwarders ───────────────────────────────
    // The render half lives in `surface` (terminal_surface.zig).
    // These one-liners are the pane's public render API so callers
    // (Window config pushes, layout save/restore, remote control)
    // keep one entry point per operation; Pane itself never reaches
    // into a pass.

    pub fn queueRender(self: *Pane) void {
        self.surface.queueRender();
    }

    pub fn applyDim(self: *Pane) void {
        self.surface.applyDim();
    }

    pub fn restartBlinkTimer(self: *Pane) void {
        self.surface.restartBlinkTimer();
    }

    pub fn applyTrailConfig(self: *Pane, enabled: bool, duration_ms: u32) void {
        self.surface.applyTrailConfig(enabled, duration_ms);
    }

    pub fn setFontSize(self: *Pane, new_size: u16) void {
        self.surface.setFontSize(new_size);
    }

    pub fn refreshFont(self: *Pane) void {
        self.surface.refreshFont();
    }

    pub fn updateShaderTick(self: *Pane) void {
        self.surface.updateShaderTick();
    }

    pub fn setCustomShader(self: *Pane, path: ?[]const u8, animate: bool, user_pick: bool) bool {
        return self.surface.setCustomShader(path, animate, user_pick);
    }

    pub fn refreshShaderBinding(self: *Pane) void {
        self.surface.refreshShaderBinding();
    }

    pub fn applyShaderPresetParams(self: *Pane, name: []const u8, params: []const ShaderParamKV) void {
        self.surface.applyShaderPresetParams(name, params);
    }

    pub fn hasOwnShaderParams(self: *const Pane) bool {
        return self.surface.hasOwnShaderParams();
    }

    pub fn unbindPresetName(self: *Pane) void {
        self.surface.unbindPresetName();
    }

    pub fn setPresetParam(self: *Pane, name: []const u8, value: f32, color: ?[3]f32) void {
        self.surface.setPresetParam(name, value, color);
    }

    pub fn dropShaderPreset(self: *Pane, global_overrides: []const ShaderParamKV) void {
        self.surface.dropShaderPreset(global_overrides);
    }

    pub fn clearShader(self: *Pane) void {
        self.surface.clearShader();
    }

    /// Toggle the GtkGraphicsOffload fast path (config
    /// `graphics_offload`). DISABLED falls back to normal GSK
    /// compositing — no Wayland subsurfaces, no dmabuf scanout.
    pub fn setGraphicsOffload(self: *Pane, enabled: bool) void {
        const w = self.offload_widget orelse return;
        // While an in-window dialog has offload suspended (render_kick),
        // enabling now would put the subsurface back above the dialog —
        // the suspend mark already means "re-enable on dialog close".
        if (enabled and render_kick.offloadSuspended(w)) return;
        if (!enabled) render_kick.clearOffloadSuspended(w);
        c.gtk_graphics_offload_set_enabled(
            @ptrCast(w),
            if (enabled) c.GTK_GRAPHICS_OFFLOAD_ENABLED else c.GTK_GRAPHICS_OFFLOAD_DISABLED,
        );
    }

    pub fn clearGraphicsOffloadSuspension(self: *Pane) void {
        if (self.offload_widget) |offload| render_kick.clearOffloadSuspended(offload);
    }

    pub fn deferGraphicsOffloadEnable(self: *Pane) void {
        if (self.offload_widget) |offload| render_kick.deferOffloadEnable(offload);
    }

    /// Set the per-pane title bar text. Called from the on_title sink
    /// when the running shell emits an OSC 0/1/2 escape. Idempotent
    /// when the new text matches the cached value. The label is set
    /// even if the bar is hidden — it'll display when revealed.
    /// Drops the call when `title_locked` is set so the user's manual
    /// override sticks across subsequent OSC updates.
    pub fn setTitle(self: *Pane, text: []const u8) void {
        if (self.title_locked) return;
        self.applyTitle(text);
    }

    /// Internal: same as setTitle but bypasses the lock. Used by
    /// `lockTitle` so the manual string is applied at lock time.
    fn applyTitle(self: *Pane, text: []const u8) void {
        if (self.titlebar_text) |old| {
            if (std.mem.eql(u8, old, text)) return;
            self.allocator.free(old);
        }
        self.titlebar_text = self.allocator.dupe(u8, text) catch null;
        // Screen readers announce the pane by its accessible label:
        // keep it tracking the terminal title (OSC 0/1/2).
        if (!platform.is_macos and !self.widgets_dead and text.len > 0) {
            if (self.allocator.allocSentinel(u8, text.len, 0) catch null) |z| {
                defer self.allocator.free(z);
                @memcpy(z, text);
                a11y.setLabel(@ptrCast(self.surface.area), z.ptr);
            }
        }
        self.refreshTitlebarLabel();
    }

    /// Title from the visible non-terminal face (web page, browser
    /// directory, editor document). Displayed only while such a face
    /// covers the terminal, and never over a user-locked title.
    pub fn setFaceTitle(self: *Pane, text: []const u8) void {
        // Two computers can have a file of the same name.
        self.refreshComputer();
        if (self.face_title) |old| {
            if (std.mem.eql(u8, old, text)) return;
            self.allocator.free(old);
        }
        self.face_title = self.allocator.dupe(u8, text) catch null;
        self.refreshTitlebarLabel();
        self.notifyTitleFact();
    }

    /// The icon that goes with the face title: of the site a page is at.
    pub fn setFaceIcon(self: *Pane, icon: ?*c.GdkTexture) void {
        if (self.face_icon == icon) return;
        self.dropFaceIcon();
        if (icon) |t| self.face_icon = @ptrCast(c.g_object_ref(t));
        self.notifyTitleFact();
    }

    fn dropFaceIcon(self: *Pane) void {
        if (self.face_icon) |old| c.g_object_unref(old);
        self.face_icon = null;
    }

    /// Drop the face-provided title and icon; the OSC/manual title returns.
    pub fn clearFaceTitle(self: *Pane) void {
        if (self.face_title == null and self.face_icon == null) return;
        if (self.face_title) |old| self.allocator.free(old);
        self.face_title = null;
        self.dropFaceIcon();
        self.refreshTitlebarLabel();
        self.notifyTitleFact();
    }

    /// The face title the pane currently shows in place of the
    /// terminal's, or null while the terminal (or a manual lock) owns
    /// the title. The window's tab label reads this too: a Files
    /// window whose every tab read the hidden shell's cwd ("/tmp")
    /// was this fact missing from the tab-title facts.
    pub fn shownFaceTitle(self: *Pane) ?[]const u8 {
        if (self.title_locked) return null;
        const ft = self.face_title orelse return null;
        return if (self.faceCoversTerminal()) ft else null;
    }

    pub fn shownFaceIcon(self: *Pane) ?*c.GdkTexture {
        return if (self.faceCoversTerminal()) self.face_icon else null;
    }

    /// The `{{ TITLE }}` fact moved (face raised, lowered or retitled):
    /// the window re-renders the tab label from its facts, exactly as
    /// it does for an OSC title, whose text it likewise ignores.
    fn notifyTitleFact(self: *Pane) void {
        if (self.widgets_dead) return;
        if (self.sinks.on_title) |f| f(self.sinks.ctx, self, self.face_title orelse "");
    }

    /// True while a non-terminal face covers the terminal face.
    fn faceCoversTerminal(self: *Pane) bool {
        return self.browserFaceVisible() or self.editorFaceVisible() or
            self.panelFaceVisible() or self.webFaceVisible();
    }

    /// What this pane's session is called, for `sessname.called`. The name
    /// of a session that only shows an app says nothing: the app does. The
    /// title of the tab is the tab's, and stands above this pane already.
    pub fn knownNames(self: *const Pane) sessname.Known {
        const remote = self.terminal.remote;
        return .{
            .title = if (self.title_locked) self.titlebar_text orelse "" else "",
            .name = if (remote) |r| (if (r.is_app) "" else r.session) else "",
            .subject = self.terminal.peerSubject() orelse "",
            .program = self.terminal.screen.last_title orelse "",
        };
    }

    /// What the title bar says: a title set by hand, else that of the face
    /// in front of the terminal, else what the session is called; null when
    /// nothing is known yet.
    fn displayTitle(self: *Pane) ?[]const u8 {
        if (self.shownFaceTitle()) |face| return face;
        const known = self.knownNames();
        return switch (sessname.called(known) orelse return null) {
            inline else => |by| @field(known, @tagName(by)),
        };
    }

    fn refreshTitlebarLabel(self: *Pane) void {
        if (self.widgets_dead) return;
        // It runs whenever one of the names moved.
        defer namescard.changed(self.id);
        const lbl = self.titlebar.label orelse return;
        const text = self.displayTitle() orelse "Terminal";
        const z = self.allocator.allocSentinel(u8, text.len, 0) catch return;
        defer self.allocator.free(z);
        @memcpy(z, text);
        c.gtk_label_set_text(lbl, z.ptr);
    }

    /// Lock the title bar to a manual string. Subsequent OSC 0/1/2
    /// updates are dropped until `unlockTitle` is called.
    pub fn lockTitle(self: *Pane, text: []const u8) void {
        // Locked BEFORE applying so the refresh inside applyTitle
        // already prefers the manual string over any face title.
        self.title_locked = true;
        self.applyTitle(text);
        self.refreshTitlebarLabel();
        self.notifyTitleFact();
    }

    /// Go by what the session is called again, and by its program's title
    /// as it is by now.
    pub fn unlockTitle(self: *Pane) void {
        self.title_locked = false;
        self.applyTitle(self.terminal.screen.last_title orelse "");
        self.refreshTitlebarLabel();
        self.notifyTitleFact();
    }

    /// The title the user gave this pane's session: the locked pane
    /// title, else `tab_title` (the tab's user-set title), else "". Never
    /// an OSC title: the program sets that.
    pub fn userTitle(self: *const Pane, tab_title: ?[]const u8) []const u8 {
        if (self.title_locked) if (self.titlebar_text) |t| if (t.len > 0) return t;
        return tab_title orelse "";
    }

    /// While a shell is on its way to this pane, a second click must not ask for another.
    pub fn setOverBusy(self: *Pane, busy: bool) void {
        if (self.over_button) |button| c.gtk_widget_set_sensitive(button, @intFromBool(!busy));
    }

    /// Set the config-driven baseline for the per-pane title bar.
    /// Session activity (floating app windows, a view-only lease, an
    /// attached assistant) can still force the bar visible on top of
    /// a hidden baseline — the bar doubles as the activity strip.
    pub fn setTitlebarVisible(self: *Pane, visible: bool) void {
        self.titlebar.setConfigVisible(visible);
    }

    /// Name the computer the session runs on in the title bar, which then
    /// always shows; null when it is this one.
    pub fn setComputer(self: *Pane, name: ?[]const u8) void {
        if (self.widgets_dead) return;
        // Another session can be behind this now, with another name.
        self.refreshTitlebarLabel();
        const badge = if (self.titlebar.host) |*b| b else return;
        const spec = self.sessionHost();
        self.titlebar.away = name != null and spec != null;
        if (self.titlebar.away) {
            var buf: [512]u8 = undefined;
            badge.set(name.?, hosts.placeLabel(null, &buf, spec.?));
        }
        self.refreshComputer();
        self.applyTitlebarVisibility();
    }

    /// Say how to learn which computer the content of the face `kind`
    /// comes from (`paneface.Slot.computer`).
    pub fn setFaceComputer(self: *Pane, kind: paneface.Kind, computer: *const fn (*anyopaque) ?[]const u8) void {
        self.faces.slot(kind).computer = computer;
        self.refreshComputer();
    }

    /// Take the computer's name off the bar while a face in front of the
    /// terminal shows something of another one: a file or a page from here.
    /// Runs at every switch of a face and whenever one has a new title.
    fn refreshComputer(self: *Pane) void {
        if (self.widgets_dead) return;
        const badge = self.titlebar.host orelse return;
        const covered = if (self.faces.raised()) |face| !hosts.sameComputer(face.shownComputer(), self.sessionHost()) else false;
        c.gtk_widget_set_visible(badge.root, @intFromBool(self.titlebar.away and !covered));
    }

    /// The computer of the session, as it is dialled; null = this one.
    fn sessionHost(self: *const Pane) ?[]const u8 {
        return if (self.terminal.remote) |remote| remote.host else null;
    }

    fn applyTitlebarVisibility(self: *Pane) void {
        self.titlebar.applyVisibility();
    }

    /// Toggle active / inactive CSS class on the title bar. The
    /// Window-level CSS provider supplies the actual rgba colours.
    pub fn setTitlebarActive(self: *Pane, active: bool) void {
        self.titlebar.setActive(active);
    }
};

// ── TerminalSurface host hooks ───────────────────────────────────
// The surface's tick/resize notice things only the session owner can
// act on; these land them back on the Pane.

/// The surface's tick saw the PTY child exit. Fire the once-per-exit
/// Window callback; Window decides what to do (close pane / restart
/// shell / hold) and may tear the pane down from inside the call.
fn onSurfaceChildExit(ctx: ?*anyopaque, status: i32) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_child_exit) |f| f(self.sinks.ctx, self, status);
}

fn onSurfaceContinuousFrames(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_continuous_frames) |callback| callback(self.sinks.ctx, self);
}

/// A dirty redraw is about to be queued: update the IME cursor
/// location so fcitx5 / ibus position their popups at the right
/// cell. ImHost.setCursorLocation debounces against the last
/// rectangle sent (the call can hop into IBus/fcitx over D-Bus), so
/// this may run per dirty redraw.
fn onSurfaceBeforeRedraw(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    const screen = self.terminal.screen;
    if (self.input_ctx) |ictx| if (ictx.im) |im| if (self.surface.cellPixelSize()) |cell| {
        im.setCursorLocation(.{
            .x = @as(c_int, screen.col) * @as(c_int, cell.w),
            .y = @as(c_int, screen.row) * @as(c_int, cell.h),
            .width = cell.w,
            .height = cell.h,
        });
    };
}

fn noticeSink(ctx: ?*anyopaque, text: []const u8) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_notice) |f| f(self.sinks.ctx, text);
}

/// The surface resized the grid, a snapshot replaced it or it was cleared.
fn onGridGeometry(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_geometry) |f| f(self.sinks.ctx, self);
}

fn onImageEvent(ctx: ?*anyopaque, img: Screen.ImageEvent) void {
    const self = cast.userData(Pane, ctx);
    self.surface.addImage(img);
}

fn onImageDeleteFullEvent(ctx: ?*anyopaque, ev: @import("../grid/screen.zig").Screen.ImageDeleteEvent) void {
    const self = cast.userData(Pane, ctx);
    self.surface.deleteImages(ev);
}

fn onImageAnimationEvent(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    // This callback runs while the kitty command is being applied,
    // before any frame-clock tick can observe the new playback state.
    self.surface.imageAnimationChanged();
}

fn onTitleEvent(ctx: ?*anyopaque, title: []const u8) void {
    const self = cast.userData(Pane, ctx);
    self.setTitle(title);
    if (self.sinks.on_title) |f| f(self.sinks.ctx, self, title);
}

fn onCwdEvent(ctx: ?*anyopaque, cwd: []const u8) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_cwd) |f| f(self.sinks.ctx, self, cwd);
}

fn onProgramEvent(ctx: ?*anyopaque, program: []const u8) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_program) |f| f(self.sinks.ctx, self, program);
}

/// Drain finished a batch with screen.dirty set — schedule a GL
/// render now instead of waiting for the next frame's tick to
/// notice. Also clears the dirty flag so the tick path doesn't
/// queue a redundant render this frame.
fn onRenderRequest(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    self.terminal.screen.dirty = false;
    self.surface.queueRender();
    // DECSCUSR can switch a steady shape to a blinking one mid-
    // session; the blink timer self-removed while the shape was
    // steady, so re-arm here (no-op unless focused + blink shape).
    self.surface.ensureBlinkTimer();
    // Child exit is acted on by the surface's tick (deferring to
    // the next frame avoids tearing the pane down from inside its
    // own apply; it lands back here via on_child_exit). The tick may
    // have self-removed while idle — put it back or the exit_action
    // would only fire on the next unrelated tick trigger.
    if (self.terminal.screen.child_exited) self.surface.ensureTickRunning();
    // Nudge AT clients (Orca/braille) that the caret/contents may have
    // moved. A no-op cost when no screen reader is attached, since GTK only
    // activates its AT-SPI backend on demand. On macOS GTK has no
    // NSAccessibility backend, so poke our own element instead.
    if (platform.is_macos) {
        if (self.ax.element) |el| {
            nsax.notifyChanged(el);
            updateA11yFrame(self);
            selfCheckA11y(self);
        }
    } else {
        a11y.notifyChanged(@ptrCast(self.surface.area));
    }
}

// ── macOS NSAccessibility attachment ─────────────────────────────────
// GTK4 exposes no NSAccessibility, so reach the window's GdkMacos
// content NSView and add a SketermTermAXElement for this pane's text.

/// Attach the pane's accessibility element to the current window's
/// content view (idempotent). Called on map — once realized + mapped
/// the GdkMacosSurface has its NSWindow.
fn attachA11y(self: *Pane) void {
    if (!platform.is_macos) return;
    if (self.ax.element != null) return;
    const native = c.gtk_widget_get_native(@ptrCast(self.surface.area)) orelse return;
    const surface = c.gtk_native_get_surface(native) orelse return;
    const cv = nsax.contentView(@ptrCast(surface)) orelse return;
    const el = nsax.attach(cv, self.terminal) orelse return;
    self.ax.content_view = cv;
    self.ax.element = el;
    self.ax.selfcheck_done = false;
    updateA11yFrame(self);
}

/// Detach + release the element (on unmap, reparent, or close). The
/// next map re-attaches against the (possibly new) window.
fn detachA11y(self: *Pane) void {
    if (!platform.is_macos) return;
    const el = self.ax.element orelse return;
    if (self.ax.content_view) |cv| nsax.detach(cv, el);
    self.ax.element = null;
    self.ax.content_view = null;
}

/// Re-point the element's frame at the pane's on-screen rect (GTK
/// widget coords relative to the window; the shim handles AppKit's flip).
fn updateA11yFrame(self: *Pane) void {
    if (!platform.is_macos) return;
    const el = self.ax.element orelse return;
    const native = c.gtk_widget_get_native(@ptrCast(self.surface.area)) orelse return;
    var r: c.graphene_rect_t = undefined;
    const native_widget: *c.GtkWidget = @ptrCast(@alignCast(native));
    if (c.gtk_widget_compute_bounds(@ptrCast(self.surface.area), native_widget, &r) == 0) return;
    nsax.setFrameInParent(el, r.origin.x, r.origin.y, r.size.width, r.size.height);
}

/// SKETERM_A11Y_SELFCHECK=1: log once whether a VoiceOver client would
/// find this pane's text via window→contentView→child. No TCC needed.
fn selfCheckA11y(self: *Pane) void {
    if (!platform.is_macos) return;
    if (self.ax.selfcheck_done) return;
    if (c.getenv("SKETERM_A11Y_SELFCHECK") == null) return;
    const cv = self.ax.content_view orelse return;
    const el = self.ax.element orelse return;
    // Retry across renders until the screen has content (bit2), so a
    // first render that beats the shell prompt isn't a false FAIL.
    const bits = nsax.selfCheck(cv, el);
    if (bits == 7) {
        self.ax.selfcheck_done = true;
        std.debug.print("A11Y-SELFCHECK: pane={d} bits={d} (PASS)\n", .{ self.id, bits });
    }
}

fn onActivityEvent(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_activity) |f| f(self.sinks.ctx, self);
}

fn onConnectionStateEvent(ctx: ?*anyopaque, state: Terminal.ConnectionState, retry_seconds: u32) void {
    const self = cast.userData(Pane, ctx);
    if (self.widgets_dead) return;
    if (state == .connected) {
        if (self.connection_banner) |banner| c.gtk_widget_set_visible(banner, 0);
        return;
    }
    switch (state) {
        .crashed, .garbled, .unproven => return showOver(self, state),
        .lost, .reconnecting, .retry_wait, .unavailable, .connected => {},
    }
    if (self.connection_banner == null) {
        const btn = c.gtk_button_new_with_label("");
        c.gtk_widget_add_css_class(btn, "sketerm-app-banner");
        c.gtk_widget_set_hexpand(btn, 1);
        _ = c.g_signal_connect_data(btn, "clicked", @ptrCast(&onConnectionBannerClick), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        if (self.wrapper_box) |wrap| c.gtk_box_prepend(@ptrCast(wrap), btn);
        self.connection_banner = btn;
    }
    // Without the connection nobody knows whether it still runs.
    c.gtk_widget_set_tooltip_text(self.connection_banner.?, if (state == .unavailable)
        "Its computer answers and no longer has this session. The text below is what it showed last."
    else
        "The session goes on without this window, unless its computer was stopped. Click to try now.");
    var buf: [360:0]u8 = undefined;
    switch (state) {
        .lost, .reconnecting => c.gtk_button_set_label(@ptrCast(self.connection_banner.?), "Connection lost. Reconnecting..."),
        .retry_wait => {
            const host = if (self.terminal.remote) |remote| remote.host orelse "" else "";
            var why_buf: [300]u8 = undefined;
            const why = logins.sentence(&why_buf, host, mux_client.RemoteSpec.parse(host).host);
            const text = (if (logins.givenUp(host))
                std.fmt.bufPrintSentinel(&buf, "Reconnect failed: {s}. Click to try again.", .{why}, 0)
            else if (logins.turnedDown(host))
                std.fmt.bufPrintSentinel(&buf, "Reconnect failed: {s}. Retrying in {d}s. Click to retry now.", .{ why, retry_seconds }, 0)
            else
                std.fmt.bufPrintSentinel(&buf, "Reconnect failed. Retrying in {d}s. Click to retry now.", .{retry_seconds}, 0)) catch {
                c.gtk_button_set_label(@ptrCast(self.connection_banner.?), "Reconnect failed. Click to retry now.");
                c.gtk_widget_set_visible(self.connection_banner.?, 1);
                return;
            };
            c.gtk_button_set_label(@ptrCast(self.connection_banner.?), text.ptr);
        },
        .unavailable => c.gtk_button_set_label(@ptrCast(self.connection_banner.?), "Session is no longer available. Click to try again."),
        .connected, .crashed, .garbled, .unproven => unreachable,
    }
    c.gtk_widget_set_visible(self.connection_banner.?, 1);
}

/// Say above the text, which stays, why the session is over in this pane, and offer what is left to do.
fn showOver(self: *Pane, state: Terminal.ConnectionState) void {
    if (self.connection_banner) |banner| c.gtk_widget_set_visible(banner, 0);
    const remote = self.terminal.remote orelse return;
    if (self.over_button != null) return;
    const wrap = self.wrapper_box orelse return;
    const home: ?[]const u8 = if (c.getenv("HOME")) |h| std.mem.span(h) else null;
    var buf: [1024:0]u8 = undefined;
    const label = c.gtk_label_new(overText(&buf, state, if (remote.crash) |*crash| crash else null, remote.host, home).ptr);
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(label), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_widget_set_hexpand(label, 1);
    const crashed = state == .crashed;
    const button = c.gtk_button_new_with_label(if (crashed) "New Shell Here" else "Open Again").?;
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    var short_buf: [512]u8 = undefined;
    const cwd = self.terminal.cwd orelse "";
    const folder = if (remote.host == null) pathz.abbreviateHome(cwd, home, &short_buf) else cwd;
    const what = if (crashed) "Start a new shell in this pane" else "Open the session in this pane again, or a new shell when it has ended";
    const tip = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}. It takes the place of the text.", .{ what, if (folder.len > 0) ", in " else "", folder }, 0);
    if (tip) |text| c.gtk_widget_set_tooltip_text(button, text.ptr) else |_| {}
    _ = c.g_signal_connect_data(button, "clicked", @ptrCast(&onBeginAgain), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    c.gtk_widget_add_css_class(box, "sketerm-app-banner");
    c.gtk_box_append(@ptrCast(box), label);
    c.gtk_box_append(@ptrCast(box), button);
    c.gtk_box_prepend(@ptrCast(wrap), box);
    self.over_button = button;
    if (self.sinks.on_session_lost) |f| f(self.sinks.ctx, self);
}

fn onBeginAgain(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (self.sinks.on_begin_again) |f| f(self.sinks.ctx, self);
}

const READABLE = " The text below stays readable.";

/// `crash` is told of when `state` is `.crashed`; `host` as it is dialled, null = this computer.
fn overText(buf: *[1024:0]u8, state: Terminal.ConnectionState, of: ?*const Terminal.Crash, host: ?[]const u8, home: ?[]const u8) [:0]const u8 {
    var w: std.Io.Writer = .fixed(buf[0..buf.len]);
    write: {
        const crash = if (state == .crashed) of orelse break :write else {
            w.writeAll(if (state == .unproven)
                "The connection to this session was lost, and the sketerm-mux it runs in is too old for this pane to find it again by itself. It may still be running."
            else
                "What came from this session could not be read, so this pane let go of it. It may still be running.") catch break :write;
            w.writeAll(READABLE) catch break :write;
            break :write;
        };
        w.writeAll("This session's program in the background ") catch break :write;
        if (@import("../util/crashlog.zig").isCrash(crash.signal))
            w.writeAll("crashed") catch break :write
        else
            w.print("was ended from outside (signal {d})", .{crash.signal}) catch break :write;
        w.writeAll("; its shell is gone." ++ READABLE) catch break :write;
        if (crash.log().len == 0) break :write;
        var short_buf: [512]u8 = undefined;
        w.print(" The details are in {s}", .{if (host == null) pathz.abbreviateHome(crash.log(), home, &short_buf) else crash.log()}) catch break :write;
        if (host) |h| w.print(" on {s}", .{mux_client.RemoteSpec.parse(h).host}) catch break :write;
        w.writeAll(".") catch break :write;
    }
    const n = w.buffered().len;
    buf[n] = 0;
    return buf[0..n :0];
}

fn onConnectionBannerClick(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    self.terminal.retryRemoteNow();
}

fn onClipboardEvent(ctx: ?*anyopaque, text: []const u8) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_clipboard) |f| f(self.sinks.ctx, text);
}

/// OSC 52 read query (config-gated upstream). GDK clipboard reads
/// are async; the reply ctx rides the terminal's DrainHandle so a
/// pane/terminal teardown between request and callback is detected
/// instead of dereferenced.
const ClipReadCtx = struct {
    allocator: std.mem.Allocator,
    drain: DrainHandle,
    selection: u8,
};

fn onGlyphCoverageEvent(ctx: ?*anyopaque, cp: u32) bool {
    const self = cast.userData(Pane, ctx);
    return self.surface.hasGlyph(cp);
}

fn onClipboardGetEvent(ctx: ?*anyopaque, selection: u8) void {
    const self = cast.userData(Pane, ctx);
    const which: clipboard.Which = if (selection == 'p') .primary else .clipboard;
    const clip = clipboard.clipboardFor(@ptrCast(self.surface.area), which) orelse return;
    const rctx = self.allocator.create(ClipReadCtx) catch return;
    rctx.* = .{
        .allocator = self.allocator,
        .drain = self.terminal.drain,
        .selection = selection,
    };
    if (!clipboard.readFrom(self.allocator, clip, onClipReadDone, @ptrCast(rctx)))
        self.allocator.destroy(rctx);
}

fn onClipReadDone(user: ?*anyopaque, text_opt: ?[]const u8) void {
    const rctx: *ClipReadCtx = @ptrCast(@alignCast(user.?));
    defer rctx.allocator.destroy(rctx);
    const term = rctx.drain.resolve() orelse return;

    var text: []const u8 = text_opt orelse "";
    // Bound the reply: the response flows through the PTY input
    // path; cap mirrors the 1 MB write-side limit.
    if (text.len > 1_000_000) text = text[0..1_000_000];

    const enc_len = std.base64.standard.Encoder.calcSize(text.len);
    const buf = rctx.allocator.alloc(u8, enc_len + 16) catch return;
    defer rctx.allocator.free(buf);
    var w: usize = 0;
    const head = std.fmt.bufPrint(buf[0..16], "\x1b]52;{c};", .{rctx.selection}) catch return;
    w += head.len;
    const b64 = std.base64.standard.Encoder.encode(buf[w .. w + enc_len], text);
    w += b64.len;
    buf[w] = 0x1b;
    buf[w + 1] = '\\';
    w += 2;
    term.writeRaw(buf[0..w]);
}

fn onProgressEvent(ctx: ?*anyopaque, state: u8, percent: u8) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_progress) |f| f(self.sinks.ctx, self, state, percent);
}

fn onTransferEvent(ctx: ?*anyopaque, ev: Terminal.TransferEvent) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_transfer) |f| f(self.sinks.ctx, self, ev);
}

fn onCmdStatusEvent(ctx: ?*anyopaque, running: bool, exit: i32, duration_ms: i64) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_cmd_status) |f| f(self.sinks.ctx, self, running, exit, duration_ms);
}

fn onNotificationEvent(ctx: ?*anyopaque, ev: Screen.NotificationEvent) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_notification) |f| f(self.sinks.ctx, self, ev);
}

fn onSessionRenamedEvent(ctx: ?*anyopaque, name: []const u8) void {
    const self = cast.userData(Pane, ctx);
    self.refreshTitlebarLabel();
    if (self.sinks.on_session_renamed) |f| f(self.sinks.ctx, self, name);
}

fn onRenameRefusedEvent(ctx: ?*anyopaque, why: []const u8) void {
    const self = cast.userData(Pane, ctx);
    if (namescard.refused(self.id, why)) return;
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "The session was not renamed. {s}", .{namescard.inWords(why)}) catch return;
    if (self.sinks.on_notice) |f| f(self.sinks.ctx, text);
}

/// The daemon said which peer runs in this session, or its subject
/// moved, which is one of the things the session is called by.
fn onSessionPeerEvent(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    self.refreshTitlebarLabel();
    self.notifyTitleFact();
}

/// The session's primary app host changed (fires at channel open —
/// BEFORE the first frame, so embed_box installed here catches the
/// first toplevel). Null host = last app channel gone: the terminal
/// (app log) returns.
fn onAppViewEvent(ctx: ?*anyopaque, host_opaque: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    const AppHost = @import("../wlapp.zig").AppHost;
    const is_app = if (self.terminal.remote) |r| r.is_app else false;
    if (!is_app) {
        // Shell pane: no embed behavior, but apps launched FROM the
        // shell still float windows. Recompute the banner (this also
        // wires window-count tracking on every host) so it retires
        // when the last app goes away instead of going stale.
        updateAppBanner(self);
        return;
    }
    const old: ?*AppHost = @ptrCast(@alignCast(self.app.host));
    const new: ?*AppHost = @ptrCast(@alignCast(host_opaque));
    if (old == new) return;
    if (old) |h| h.releaseEmbed();
    self.app.host = host_opaque;
    setAppEmbedActive(self, false);
    if (new) |h| {
        h.embed_ctx = @ptrCast(self);
        h.on_embed = onAppEmbedChanged;
        h.on_request_embed = onAppRequestEmbed;
        h.on_windows_changed = onAppWindowsChanged;
        if (self.app.view_tab) installEmbedBox(self, h);
    } else {
        setAppBanner(self, false);
    }
}

/// The app's first real window appeared. In window view mode (or
/// after a pop-out) the tab shows the raise banner over the log.
fn onAppWindowEvent(ctx: ?*anyopaque) void {
    updateAppBanner(cast.userData(Pane, ctx));
}

/// The embedded app view appeared/disappeared: swap it against the
/// terminal (app log). A disappearance with windows still open
/// (pop-out) brings the banner back.
fn onAppEmbedChanged(ctx: ?*anyopaque, active: bool) void {
    const self = cast.userData(Pane, ctx);
    setAppEmbedActive(self, active);
    updateAppBanner(self);
}

/// Host menu "Show in Tab" on a floating window: install the embed
/// box and pull the primary window in.
fn onAppRequestEmbed(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    const AppHost = @import("../wlapp.zig").AppHost;
    const h: *AppHost = @ptrCast(@alignCast(self.app.host orelse return));
    installEmbedBox(self, h);
    h.popIn();
}

/// User-data of one per-window taskbar button in the titlebar. The
/// button owns it (destroy notify); the host pointer is validated
/// against the live napps list on every click, since a host can die
/// between the windows-changed event and the strip rebuild it queues.
const TbWinCtx = struct {
    allocator: std.mem.Allocator,
    pane: *Pane,
    host: *anyopaque,
    surface: u32,
};

fn onTitlebarAppClicked(_: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(TbWinCtx, user);
    const remote = ctx.pane.terminal.remote orelse return;
    for (remote.napps.items) |na| {
        if (@as(*anyopaque, @ptrCast(na.host)) == ctx.host) {
            na.host.presentSurface(ctx.surface);
            return;
        }
    }
}

/// The app's open-window count changed. Zero windows across every
/// channel (app exit, mode switch, single-instance handoff) must
/// retire the banner — clicking it would be a silent no-op; a later
/// window brings it back.
fn onAppWindowsChanged(ctx: ?*anyopaque, count: usize) void {
    _ = count; // one host's count; the banner needs the cross-host sum
    updateAppBanner(cast.userData(Pane, ctx));
}

/// Recompute banner visibility from ground truth: any live window
/// across ALL of the terminal's app channels. Also (re)wires window-
/// count tracking on every host — hosts beyond napps[0] never arrive
/// via on_app_view, and shell panes skip the app-view path entirely,
/// so this is the only place they get wired. Terminal.clearSinks
/// fences these callbacks again at pane teardown.
fn updateAppBanner(self: *Pane) void {
    var open: usize = 0;
    if (self.terminal.remote) |r| {
        for (r.napps.items) |na| {
            na.host.embed_ctx = @ptrCast(self);
            na.host.on_windows_changed = onAppWindowsChanged;
            open += na.host.windowCount();
        }
    }
    setAppBanner(self, open > 0 and !self.app.embed_active);
}

/// Ensure the embed container exists and hand it to the host (the
/// AppHost reparents its window overlay into it on the next embed).
fn installEmbedBox(self: *Pane, host: *@import("../wlapp.zig").AppHost) void {
    if (self.app.embed_box == null) {
        const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        c.gtk_widget_set_hexpand(box, 1);
        c.gtk_widget_set_vexpand(box, 1);
        c.gtk_widget_set_visible(box, 0);
        if (self.wrapper_box) |wrap| c.gtk_box_append(@ptrCast(wrap), box);
        self.app.embed_box = box;
    }
    host.embed_box = self.app.embed_box;
}

/// Swap the embedded app view against the terminal (app log).
fn setAppEmbedActive(self: *Pane, active: bool) void {
    if (self.app.embed_active == active) return;
    self.app.embed_active = active;
    if (self.app.embed_box) |box| c.gtk_widget_set_visible(box, @intFromBool(active));
    if (self.offload_widget) |o| c.gtk_widget_set_visible(o, @intFromBool(!active));
}

/// Show/hide the "back to the file browser" strip above the terminal.
///
/// The browser face is a sibling widget with its own toolbar; the
/// terminal face has nothing that mentions it, so this strip is what
/// makes the browser reachable again by pointing at it. Same idiom (and
/// CSS class) as the app-window banner.
fn setBrowserBanner(self: *Pane, show: bool) void {
    if (show) {
        if (self.browser_banner == null) {
            const btn = c.gtk_button_new_with_label("File browser hidden - click to show it (Ctrl+Shift+B)");
            c.gtk_widget_add_css_class(btn, "sketerm-app-banner");
            c.gtk_widget_set_hexpand(btn, 1);
            c.gtk_widget_set_tooltip_text(btn, "Show this pane's file browser again. The shell keeps running underneath either way.");
            _ = c.g_signal_connect_data(@ptrCast(btn), "clicked", @ptrCast(&onBrowserBannerClick), @ptrCast(self), null, 0);
            if (self.wrapper_box) |wrap| c.gtk_box_prepend(@ptrCast(wrap), btn);
            self.browser_banner = btn;
        }
        c.gtk_widget_set_visible(self.browser_banner.?, 1);
    } else if (self.browser_banner) |b| {
        c.gtk_widget_set_visible(b, 0);
    }
}

fn onBrowserBannerClick(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    self.setBrowserVisible(true);
}

/// Floating-app-window presence changed: refresh the titlebar strip.
/// (Absorbed the old "App window open — click to raise" banner; the
/// strip's per-window buttons are the click-to-raise now.)
fn setAppBanner(self: *Pane, show: bool) void {
    self.app.windows_open = show;
    updateTitlebarActivity(self);
}

/// Recompute the whole titlebar activity surface: per-window taskbar
/// buttons, the lease/roster chip, and whether activity forces the
/// bar visible over a hidden config baseline.
fn updateTitlebarActivity(self: *Pane) void {
    if (self.widgets_dead) return;
    rebuildTitlebarApps(self);
    const view_only = updateControlChip(self);
    self.titlebar.auto = self.titlebar.apps_shown or view_only or
        self.terminal.peer_drivers > 0 or self.agent_tally.total > 0;
    self.applyTitlebarVisibility();
}

/// One button per floating (non-embedded) app window of the session,
/// labelled with the window title. Rebuilt from ground truth on every
/// windows-changed event; contexts are owned by their buttons.
fn rebuildTitlebarApps(self: *Pane) void {
    const box = self.titlebar.apps_box orelse return;
    while (c.gtk_widget_get_first_child(box)) |child| c.gtk_box_remove(@ptrCast(box), child);
    var buttons: usize = 0;
    if (self.app.windows_open) {
        if (self.terminal.remote) |remote| {
            for (remote.napps.items) |na| {
                const infos = na.host.windowInfos(self.allocator);
                defer self.allocator.free(infos);
                for (infos) |info| {
                    defer if (info.paintable) |p| c.g_object_unref(p);
                    if (info.embedded) continue;
                    const title = std.mem.span(info.title);
                    var buf: [96:0]u8 = undefined;
                    const label = std.fmt.bufPrintSentinel(&buf, "{s}", .{
                        if (title.len > 0) title else if (info.app_id.len > 0) info.app_id else "App",
                    }, 0) catch "App";
                    const btn = c.gtk_button_new_with_label(label.ptr);
                    c.gtk_widget_add_css_class(btn, "flat");
                    c.gtk_widget_add_css_class(btn, "sketerm-titlebar-btn");
                    c.gtk_widget_set_tooltip_text(btn, "Raise this app window");
                    if (c.gtk_button_get_child(@ptrCast(btn))) |bl|
                        c.gtk_label_set_ellipsize(@ptrCast(@alignCast(bl)), c.PANGO_ELLIPSIZE_END);
                    const ctx = self.allocator.create(TbWinCtx) catch {
                        _ = c.g_object_ref_sink(btn);
                        c.g_object_unref(btn);
                        continue;
                    };
                    ctx.* = .{
                        .allocator = self.allocator,
                        .pane = self,
                        .host = @ptrCast(na.host),
                        .surface = info.id,
                    };
                    _ = c.g_signal_connect_data(
                        btn,
                        "clicked",
                        @ptrCast(&onTitlebarAppClicked),
                        @ptrCast(ctx),
                        @ptrCast(cast.destroyCtx(TbWinCtx)),
                        c.G_CONNECT_DEFAULT,
                    );
                    c.gtk_box_append(@ptrCast(box), btn);
                    buttons += 1;
                }
            }
        }
    }
    self.titlebar.apps_shown = buttons > 0;
    c.gtk_widget_set_visible(box, @intFromBool(buttons > 0));
}

/// Refresh the lease/roster chip from Terminal state. Returns true
/// when this client is a view-only attach (lease not held).
fn updateControlChip(self: *Pane) bool {
    const chip = self.titlebar.chip orelse return false;
    // A browser watching an assistant: the chip is the watch's lease
    // (`webwatch.zig`), and Take control escalates it there.
    if (@import("webgroup.zig").Group.fromPane(self)) |g| {
        var wbuf: [192]u8 = undefined;
        if (@import("webwatch.zig").chipText(g, &wbuf)) |ct| {
            var z: [200:0]u8 = undefined;
            const tz = std.fmt.bufPrintSentinel(&z, "{s}", .{ct.text}, 0) catch "View only";
            if (self.titlebar.chip_label) |lbl| c.gtk_label_set_text(lbl, tz.ptr);
            c.gtk_widget_set_tooltip_text(chip, "This browser shows an assistant's pages");
            if (self.titlebar.take_btn) |btn| c.gtk_widget_set_visible(btn, @intFromBool(ct.view_only));
            c.gtk_widget_set_visible(chip, 1);
            return true;
        }
    }
    const term = self.terminal;
    const watching = term.isViewOnly();
    const view_only = watching or if (term.remote) |r| r.control_known and !term.has_control else false;
    const driven = term.peer_drivers > 0;
    if (!view_only and !driven) {
        c.gtk_widget_set_visible(chip, 0);
        return false;
    }
    var buf: [128:0]u8 = undefined;
    const holder = term.control_holder[0..term.control_holder_len];
    // A watcher on a daemon that would accept its input says so: only
    // this GUI is holding the keys back.
    const unenforced = watching and !term.viewOnlyEnforced();
    const text = if (unenforced)
        std.fmt.bufPrintSentinel(&buf, "View only - not enforced by this daemon", .{}, 0) catch "View only"
    else if (view_only)
        (if (holder.len > 0)
            std.fmt.bufPrintSentinel(&buf, "View only - {s} controls", .{holder}, 0) catch "View only"
        else
            std.fmt.bufPrintSentinel(&buf, "View only", .{}, 0) catch "View only")
    else
        std.fmt.bufPrintSentinel(&buf, "AI attached", .{}, 0) catch "AI attached";
    if (self.titlebar.chip_label) |lbl| c.gtk_label_set_text(lbl, text.ptr);
    var tip: [256:0]u8 = undefined;
    const tip_z = if (unenforced)
        std.fmt.bufPrintSentinel(&tip, "Watching: this window sends no input, but the daemon serving this session is too old to refuse it. {d} viewer(s) attached. Take control to type.", .{term.peer_viewers}, 0) catch null
    else if (watching)
        std.fmt.bufPrintSentinel(&tip, "Watching: the daemon drops this window's input and resize. {d} viewer(s) attached. Take control to type.", .{term.peer_viewers}, 0) catch null
    else
        std.fmt.bufPrintSentinel(&tip, "{d} viewer(s) attached to this session", .{term.peer_viewers}, 0) catch null;
    c.gtk_widget_set_tooltip_text(chip, if (tip_z) |t| t.ptr else null);
    if (self.titlebar.take_btn) |btn| c.gtk_widget_set_visible(btn, @intFromBool(view_only));
    c.gtk_widget_set_visible(chip, 1);
    return view_only;
}

/// Titlebar lease chip clicked: hand the pane to the window's assistant
/// surface.
fn onChipClicked(_: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (self.widgets_dead) return;
    if (self.sinks.on_chip) |f| f(self.sinks.ctx, self);
}

/// The agents chip's popover is opening: let the Window fill it.
fn onAgentsPopoverShow(popover: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (self.widgets_dead) return;
    if (self.sinks.on_agents) |f| f(self.sinks.ctx, self, popover);
}

/// Titlebar "Take control": acquire the lease if free, evict the
/// holder otherwise (the daemon answers with a control_state frame
/// either way, which refreshes the chip).
fn onTakeControlClicked(_: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (@import("webgroup.zig").Group.fromPane(self)) |g| {
        if (@import("webwatch.zig").takeControl(g)) return;
    }
    self.terminal.requestControl(self.terminal.control_holder_len != 0);
}

/// Titlebar menu button: open the pane's single context menu (same
/// popover, action group and pre-popup hook as the right-click path),
/// anchored at the button.
fn onTitlebarMenuClicked(btn: ?*c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (self.nonTerminalFaceVisible()) {
        const w: *c.GtkWidget = @ptrCast(btn orelse return);
        return @import("panechrome.zig").faceMenu(self, w, 0, @floatFromInt(c.gtk_widget_get_height(w)));
    }
    var out: c.graphene_point_t = undefined;
    const from = c.graphene_point_t{ .x = 0, .y = 0 };
    if (c.gtk_widget_compute_point(@ptrCast(@alignCast(btn)), @ptrCast(self.surface.area), &from, &out) == 0) return;
    _ = menu.popupAt(@ptrCast(self.surface.area), @floatCast(out.x), @floatCast(out.y));
}

/// Attach roster changed: show/hide the "assistant is driving"
/// indicator — an accent border on the pane, plus the AI badge on
/// every forwarded app window of this session.
fn onPeersChanged(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    if (self.widgets_dead) return;
    const driven = self.terminal.peer_drivers > 0;
    if (self.wrapper_box) |wrap| {
        if (driven)
            c.gtk_widget_add_css_class(wrap, "sketerm-driven")
        else
            c.gtk_widget_remove_css_class(wrap, "sketerm-driven");
    }
    if (self.terminal.remote) |remote| {
        for (remote.napps.items) |na| na.host.setDriven(driven);
    }
    // A watcher that took control sizes the session like any pane again.
    const watching = self.terminal.isViewOnly();
    if (self.was_watching and !watching) self.surface.refit();
    self.was_watching = watching;
    // Lease chip + auto-shown titlebar track the same roster.
    updateTitlebarActivity(self);
}

fn onSetProfileEvent(ctx: ?*anyopaque, name: []const u8) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_set_profile) |f| f(self.sinks.ctx, self, name);
}

fn onBellEvent(ctx: ?*anyopaque) void {
    const self = cast.userData(Pane, ctx);
    if (self.sinks.on_bell) |f| f(self.sinks.ctx, self);
    // Visual bell flash: the surface drives the 200 ms fade.
    self.surface.flashBell();
}

/// OSC 22 — set the GTK pointer (mouse cursor) shape over this pane.
/// Empty name → restore default. Names are X cursor identifiers like
/// "default", "hand2", "watch", "crosshair", "text".
fn onPointerShapeEvent(ctx: ?*anyopaque, name: []const u8) void {
    const self = cast.userData(Pane, ctx);
    if (name.len == 0) {
        c.gtk_widget_set_cursor(@ptrCast(self.surface.area), null);
        return;
    }
    // Need a NUL-terminated copy for gtk_widget_set_cursor_from_name.
    var buf: [64]u8 = undefined;
    if (name.len >= buf.len) return;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    c.gtk_widget_set_cursor_from_name(@ptrCast(self.surface.area), &buf);
}

const Shell = @import("../util/shellquote.zig").Shell;
const dragspecs = @import("dragspecs.zig");

fn onFileDrop(_: *c.GtkDropTarget, value: [*c]const c.GValue, _: f64, _: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Pane, user);

    // A browser drag pastes exactly the text its plain-text flavor
    // carries; listing the specs type first only keeps GTK from
    // preferring the file list (and fetching remote entries for it).
    if (dragspecs.holds(value)) {
        const txt = dragspecs.quotedText(self.allocator, value, .of(self.terminal.program())) catch return 0;
        defer self.allocator.free(txt);
        if (txt.len == 0) return 0;
        clipboard.pasteText(self.terminal, txt);
        _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
        return 1;
    }

    if (c.g_type_check_value_holds(value, c.gdk_file_list_get_type()) != 0) {
        const flist: ?*c.GdkFileList = @ptrCast(c.g_value_get_boxed(value));
        // get_files is transfer-container: free the list, not the GFiles.
        const files = c.gdk_file_list_get_files(flist);
        defer c.g_slist_free(files);

        // Another computer's session has no such path: the file is uploaded
        // to its working directory. A local one is a `remote` as well.
        const remote = self.terminal.remote;
        if (remote != null and @import("../filebrowser/paths.zig").browserHost(remote.?.host) != null) {
            var paths: std.ArrayList([]const u8) = .empty;
            defer {
                for (paths.items) |p| self.allocator.free(p);
                paths.deinit(self.allocator);
            }
            var rnode = files;
            while (rnode != null) : (rnode = rnode.*.next) {
                const gfile: ?*c.GFile = @ptrCast(rnode.*.data);
                const path_c = c.g_file_get_path(gfile);
                if (path_c == null) continue; // non-local URI (e.g. sftp://)
                defer c.g_free(path_c);
                const span = std.mem.span(@as([*:0]const u8, @ptrCast(path_c)));
                const owned = self.allocator.dupe(u8, span) catch continue;
                paths.append(self.allocator, owned) catch self.allocator.free(owned);
            }
            if (paths.items.len == 0) return 0;
            self.terminal.startUpload(paths.items);
            _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
            return 1;
        }

        const shell: Shell = .of(self.terminal.program());
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        var node = files;
        while (node != null) : (node = node.*.next) {
            const gfile: ?*c.GFile = @ptrCast(node.*.data);
            const path_c = c.g_file_get_path(gfile);
            if (path_c == null) continue; // non-local URI (e.g. sftp://)
            defer c.g_free(path_c);
            if (out.items.len > 0) out.append(self.allocator, ' ') catch return 0;
            const path = std.mem.span(@as([*:0]const u8, @ptrCast(path_c)));
            shell.appendArg(&out, self.allocator, path) catch return 0;
        }
        if (out.items.len == 0) return 0;
        // Trailing space so the user can keep typing arguments.
        out.append(self.allocator, ' ') catch return 0;
        clipboard.pasteText(self.terminal, out.items);
        _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
        return 1;
    }

    if (c.g_type_check_value_holds(value, c.G_TYPE_STRING) != 0) {
        const s = c.g_value_get_string(value);
        if (s == null) return 0;
        const txt = std.mem.span(@as([*:0]const u8, @ptrCast(s)));
        if (txt.len == 0) return 0;
        clipboard.pasteText(self.terminal, txt);
        _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));
        return 1;
    }

    return 0;
}

test "a pane says how its session ended, and where the details are" {
    const t = std.testing;
    var crash: Terminal.Crash = .{ .signal = 11 };
    const log = "/home/me/.local/state/sketerm/crash.log";
    @memcpy(crash.log_buf[0..log.len], log);
    crash.log_len = log.len;
    var buf: [1024:0]u8 = undefined;
    const start = "This session's program in the background ";
    const rest = "; its shell is gone. The text below stays readable.";
    try t.expectEqualStrings(start ++ "crashed" ++ rest ++ " The details are in ~/.local/state/sketerm/crash.log.", overText(&buf, .crashed, &crash, null, "/home/me"));
    try t.expectEqualStrings(start ++ "crashed" ++ rest ++ " The details are in " ++ log ++ " on box.", overText(&buf, .crashed, &crash, "ssh:box", "/home/me"));
    crash = .{ .signal = 9 };
    try t.expectEqualStrings(start ++ "was ended from outside (signal 9)" ++ rest, overText(&buf, .crashed, &crash, null, null));
    // Neither of these is a crash, and the session may live on.
    for ([_]Terminal.ConnectionState{ .garbled, .unproven }) |state| {
        const text = overText(&buf, state, null, null, null);
        try t.expect(std.mem.indexOf(u8, text, "crash") == null);
        try t.expect(std.mem.endsWith(u8, text, "It may still be running." ++ READABLE));
    }
}

fn onAreaMap(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    // Re-enable only through window policy (animation/dialogs may forbid it).
    onSurfaceContinuousFrames(user);
    // Tick/animation resume is the surface's own map handler. The
    // window's GdkMacosSurface now has its NSWindow; expose the
    // pane's text to VoiceOver. No-op on Linux.
    attachA11y(self);
}

fn onAreaUnmap(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    // GTK requests frame callbacks even for unmapped offload subsurfaces.
    // Retire ours now, before hidden tabs accumulate a teardown-time burst.
    self.setGraphicsOffload(false);
    // Reparent (tab move / split) unmaps before unrealizing, and a
    // closed pane unmaps too — drop the AX element from the old window's
    // content view so a later map re-attaches against the right one.
    detachA11y(self);
}

fn paneMenuSink(ctx: ?*anyopaque, action: Action) void {
    cast.userData(Pane, ctx).runAction(action);
}

/// Called just before the right-click context menu pops up. We
/// inspect the cell under the click for an OSC 8 link, and toggle
/// the `term.copy-link` action's enabled state accordingly.
/// What the right button does when its person chose something else than
/// the menu; false = the menu it is. The keyboard and the titlebar open
/// the menu all the same.
fn paneRightClick(ctx: ?*anyopaque) bool {
    const self = cast.userData(Pane, ctx);
    if (self.mouse.right_click_action == .menu) return false;
    // With mouse_mode on the program had the click already (SGR 1006).
    if (self.terminal.screen.mouse_mode == 0) switch (self.mouse.right_click_action) {
        .paste_primary => clipboard.pastePrimaryFromClipboard(@ptrCast(self.surface.area), self.terminal),
        .paste_clipboard => clipboard.pasteFromClipboard(@ptrCast(self.surface.area), self.terminal),
        .menu, .none => {},
    };
    return true;
}

fn paneMenuPrePopup(ctx: ?*anyopaque, group: *c.GSimpleActionGroup, x: f64, y: f64) bool {
    const self = cast.userData(Pane, ctx);
    const screen = self.terminal.screen;

    // Menu rows act on the FOCUSED pane (the window-level sink has no
    // other handle on the pane the click landed in), so take the focus
    // here: right-clicking pane B while pane A had it must not run the
    // row against A.
    _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));

    // menu.zig hides the rows of a session group, and its submenu, when
    // the action that stands for the group is left disabled.
    for (std.enums.values(Action)) |a| menu.setEnabled(group, a, self.canAct(a));

    // Free any URI captured from a previous popup.
    if (self.menu_link_uri) |old| {
        self.allocator.free(old);
        self.menu_link_uri = null;
    }

    var has_link = false;
    const cell = self.surface.cellAt(x, y);
    // A negative anchor means the menu was opened from OUTSIDE the
    // grid (the pane titlebar, which sits above it). cellAt clamps
    // such coordinates to cell (0,0), so probing would report a link
    // belonging to the top-left cell that the user never pointed at.
    const on_grid = x >= 0 and y >= 0;
    if (on_grid and cell.col >= 0 and cell.col < screen.cols) {
        // cellAt's row can be negative when the click landed in
        // scrollback. Resolve via lineCellsAt (negative rows index
        // scrollback from the bottom).
        const cells_at = screen.lineCellsAt(cell.row);
        if (cells_at) |cells| {
            // Bidi remap: cellAt returns the *visual* column. For
            // mixed/RTL rows, the logical cell at that visual col
            // may be different. Resolve via fribidi when the row
            // contains any non-ASCII codepoint.
            var logical_col: usize = @intCast(cell.col);
            if (self.surface.bidiEnabled()) {
                var any_non_ascii = false;
                for (cells) |rc| {
                    if (rc.rune > 0x7F) {
                        any_non_ascii = true;
                        break;
                    }
                }
                if (any_non_ascii) {
                    const bidi = @import("../grid/bidi.zig");
                    // One allocation, three views. Stack-buffer fast
                    // path covers typical row widths (<~630 cols);
                    // wider rows fall back to the heap.
                    var stack_buf: [8192]u8 align(@alignOf(usize)) = undefined;
                    const need_bytes =
                        cells.len * @sizeOf(usize) +
                        cells.len * @sizeOf(u32) +
                        cells.len * @sizeOf(u8);
                    var heap_buf: ?[]align(@alignOf(usize)) u8 = null;
                    defer if (heap_buf) |hb| self.allocator.free(hb);
                    var got_buf: bool = true;
                    const buf: []align(@alignOf(usize)) u8 = if (need_bytes <= stack_buf.len)
                        stack_buf[0..need_bytes]
                    else blk: {
                        const hb = self.allocator.alignedAlloc(u8, .of(usize), need_bytes) catch {
                            got_buf = false;
                            break :blk stack_buf[0..0];
                        };
                        heap_buf = hb;
                        break :blk hb;
                    };
                    if (got_buf) {
                        // Largest alignment first (usize), then u32,
                        // then u8 — keeps each view properly aligned.
                        var off: usize = 0;
                        const idx_bytes: []align(@alignOf(usize)) u8 = @alignCast(buf[off .. off + cells.len * @sizeOf(usize)]);
                        const idx_buf = std.mem.bytesAsSlice(usize, idx_bytes);
                        off += cells.len * @sizeOf(usize);
                        const cps_bytes: []align(@alignOf(u32)) u8 = @alignCast(buf[off .. off + cells.len * @sizeOf(u32)]);
                        const cps_buf = std.mem.bytesAsSlice(u32, cps_bytes);
                        off += cells.len * @sizeOf(u32);
                        const lvls_buf = buf[off .. off + cells.len];
                        for (cells, 0..) |rc, i| {
                            cps_buf[i] = if (rc.rune == 0) ' ' else rc.rune;
                            idx_buf[i] = i;
                        }
                        _ = bidi.lineLevels(cps_buf, lvls_buf, .auto);
                        bidi.levelsToVisualOrder(lvls_buf, idx_buf);
                        const v: usize = @intCast(cell.col);
                        if (v < idx_buf.len) logical_col = idx_buf[v];
                    }
                }
            }
            if (logical_col < cells.len) {
                const c_cell = cells[logical_col];
                if (screen.linkUri(c_cell.linkId())) |uri| {
                    if (self.allocator.dupe(u8, uri)) |copy| {
                        self.menu_link_uri = copy;
                        has_link = true;
                    } else |_| {}
                }
            }
        }
    }

    // No OSC 8 link — fall back to the auto-URL detector, same as
    // hover and Ctrl+click do.
    if (on_grid and !has_link and self.surface.urlDetectEnabled()) {
        if (screen.urlAtVisible(self.allocator, cell.row, cell.col) catch null) |url| {
            self.menu_link_uri = url;
            has_link = true;
        }
    }

    menu.setEnabled(group, .copy_link, has_link);
    menu.setEnabled(group, .open_link, has_link);
    return true;
}

/// Click on the per-pane title bar. Focuses the underlying GLArea
/// so the running shell receives keystrokes — without this, clicking
/// the bar would just trap focus on the (un-focusable) Box.
fn onTitlebarClicked(g: *c.GtkGestureClick, n_press: c_int, _: f64, _: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (!onBar(g)) return;
    self.focusFace();
    // Double-click → dispatch the menu's `set_pane_title` action
    // (same path as the right-click "Set Pane Title…" entry).
    if (n_press == 2) {
        paneMenuSink(@ptrCast(self), .set_pane_title);
    }
}

/// Whether a press is on the title bar itself. GTK hands one in a popover on
/// to everything the popover hangs from.
fn onBar(g: *c.GtkGestureClick) bool {
    const widget = c.gtk_event_controller_get_widget(@ptrCast(@alignCast(g))) orelse return false;
    const event = c.gtk_event_controller_get_current_event(@ptrCast(@alignCast(g))) orelse return false;
    return c.gdk_event_get_surface(event) == c.gtk_native_get_surface(c.gtk_widget_get_native(widget));
}

fn onComputerClicked(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    const badge = if (self.titlebar.host) |*b| b else return;
    if (c.gtk_widget_contains(badge.label, x, y) != 0) @import("hostpop.zig").open(self, badge.root, badge.label);
}

/// Right-click on the per-pane titlebar → the pane's context menu.
/// The popover is parented to the GLArea, so the titlebar-local
/// pointer position is translated into area coordinates first; the
/// resulting y is NEGATIVE (the bar sits above the grid), which is
/// exactly what tells `paneMenuPrePopup` not to probe for a link.
fn onTitlebarRightClicked(g: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    const widget = c.gtk_event_controller_get_widget(@ptrCast(@alignCast(g))) orelse return;
    if (!onBar(g)) return;
    if (self.nonTerminalFaceVisible()) {
        _ = c.gtk_gesture_set_state(@ptrCast(g), c.GTK_EVENT_SEQUENCE_CLAIMED);
        return @import("panechrome.zig").faceMenu(self, widget, x, y);
    }
    var out: c.graphene_point_t = undefined;
    const from = c.graphene_point_t{ .x = @floatCast(x), .y = @floatCast(y) };
    if (c.gtk_widget_compute_point(widget, @ptrCast(self.surface.area), &from, &out) == 0) return;
    // Claim before popping up, for the same reason menu.zig's own
    // gesture does: an unclaimed RELEASE dismisses the fresh popover.
    _ = c.gtk_gesture_set_state(@ptrCast(@alignCast(g)), c.GTK_EVENT_SEQUENCE_CLAIMED);
    _ = menu.popupAt(@ptrCast(self.surface.area), @floatCast(out.x), @floatCast(out.y));
}

fn onFocusEnter(_: *c.GtkEventControllerFocus, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (self.terminal.screen.focus_reports) {
        self.terminal.writeRaw("\x1b[I");
    }
    // Tell the IM context this widget owns focus. Required for both:
    // (1) dead-key state tracking in the simple IM module
    // (2) Wayland text-input-v3 enable (compositor only routes
    //     composed text to enabled clients). GtkEventControllerKey
    //     does NOT auto-fire focus_in/out — GtkText/GtkEntry call
    //     it from their own focus handlers; we have to do the same.
    if (self.input_ctx) |ictx| if (ictx.im) |im| im.focusIn();
    // Cursor style + focus border switch on focus change — force a
    // repaint so the swap is immediate.
    self.terminal.screen.cursor_blink_on = true;
    self.terminal.screen.dirty = true;
    c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
    // Per-pane titlebar: red (active) when this pane has focus.
    self.setTitlebarActive(true);
    // Inactive-pane dimming: full brightness now.
    self.surface.setFocused(true);
    // Record this pane as its tab's last-focused, for tab-switch restore.
    if (self.sinks.on_focus_enter) |f| f(self.sinks.ctx, self);
    // Cursor blink starts now (timer self-removes on focus loss).
    self.surface.ensureBlinkTimer();
}

fn onFocusLeave(_: *c.GtkEventControllerFocus, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (self.terminal.screen.focus_reports) {
        self.terminal.writeRaw("\x1b[O");
    }
    if (self.input_ctx) |ictx| if (ictx.im) |im| im.focusOut();
    self.terminal.screen.cursor_blink_on = true;
    self.terminal.screen.dirty = true;
    c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
    // It still is the pane one is in while its own popover has the keyboard.
    if (!@import("hostpop.zig").isOpenOn(self.id)) self.lookInactive();
}

fn onMotion(g: *c.GtkEventControllerMotion, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);

    // Restore the cursor if mouse_autohide hid it on the last keystroke.
    if (self.cursor_hidden) {
        self.cursor_hidden = false;
        c.gtk_widget_set_cursor(@ptrCast(self.surface.area), null);
    }

    // A held thumb owns the pointer; a hover over the track keeps
    // motion reports (and link hovers) off the app's plate.
    if (self.sb_dragging) return;
    if (overScrollbar(self, x, y)) {
        c.gtk_widget_set_tooltip_text(@ptrCast(self.surface.area), null);
        if (self.cursor_over_link) {
            c.gtk_widget_set_cursor(@ptrCast(self.surface.area), null);
            self.cursor_over_link = false;
        }
        return;
    }

    const cell = self.surface.cellAt(x, y);
    const screen = self.terminal.screen;

    // Mouse-motion reporting:
    //   DECSET 1003 = any motion
    //   DECSET 1002 = motion only while a button is held
    // Suppress duplicates within the same cell.
    if (cell.row >= 0 and cell.col >= 0) {
        const want_motion =
            (screen.mouse_mode == 1003) or
            (screen.mouse_mode == 1002 and self.held_button >= 0);
        if (want_motion and
            (cell.row != self.last_motion_row or cell.col != self.last_motion_col))
        {
            self.last_motion_row = cell.row;
            self.last_motion_col = cell.col;
            // Button bits: 32=motion, base 0=L,1=M,2=R or 3=no-button.
            var base: u32 = if (self.held_button >= 0)
                @intCast(self.held_button)
            else
                3;
            // Modifier bits (SGR 1006): +4 shift, +8 alt, +16 ctrl.
            const ev = c.gtk_event_controller_get_current_event(@ptrCast(g));
            if (ev != null) {
                const mods = c.gdk_event_get_modifier_state(ev);
                if (mods & c.GDK_SHIFT_MASK != 0) base += 4;
                if (mods & c.GDK_ALT_MASK != 0) base += 8;
                if (mods & c.GDK_CONTROL_MASK != 0) base += 16;
            }
            writeMouseEvent(self, 32 + base, @as(u32, @intCast(cell.col + 1)), @as(u32, @intCast(cell.row + 1)), x, y, true);
        }
    }

    // Hyperlink hover tooltip + pointer cursor — OSC 8 first, then
    // auto-detected URL. Cursor flips to "pointer" while over a link
    // and back to default on leave (gnome-terminal / kitty convention).
    var over_link = false;
    if (cell.row >= 0 and cell.col >= 0 and
        cell.row < screen.rows and cell.col < screen.cols)
    {
        const c_row: u16 = @intCast(cell.row);
        const c_col: u16 = @intCast(cell.col);
        const cell_data = screen.cellAt(c_row, c_col);
        if (screen.linkUri(cell_data.linkId())) |uri| {
            self.setLinkTooltip(uri);
            over_link = true;
        }
        if (!over_link and self.surface.urlDetectEnabled()) {
            if (screen.urlAtVisible(self.allocator, @intCast(c_row), @intCast(c_col)) catch null) |url| {
                defer self.allocator.free(url);
                self.setLinkTooltip(url);
                over_link = true;
            }
        }
    }
    if (!over_link) c.gtk_widget_set_tooltip_text(@ptrCast(self.surface.area), null);

    // Cursor shape flip — only on transitions, not every motion event,
    // to avoid hammering gtk_widget_set_cursor with redundant calls.
    if (over_link and !self.cursor_over_link) {
        c.gtk_widget_set_cursor_from_name(@ptrCast(self.surface.area), "pointer");
        self.cursor_over_link = true;
    } else if (!over_link and self.cursor_over_link) {
        c.gtk_widget_set_cursor(@ptrCast(self.surface.area), null);
        self.cursor_over_link = false;
    }
}

/// True when the pointer is over the scrollbar track. Consulted
/// BEFORE mouse reporting so the scrollbar stays usable while an app
/// holds the mouse — but only for points actually over it, so every
/// other pixel of the pane keeps reaching the app.
fn overScrollbar(self: *Pane, x: f64, y: f64) bool {
    const g = self.surface.scrollbarGeom() orelse return false;
    return scrollbar.hitTest(g.layout, self.surface.toPhysical(x), self.surface.toPhysical(y)) != .none;
}

fn setViewOffset(self: *Pane, off: u32) void {
    if (self.terminal.screen.view_offset == off) return;
    self.terminal.screen.view_offset = off;
    c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
}

/// Button-1 press over the scrollbar: grab the thumb, or page toward
/// a click in the trough. Returns true when the press was consumed.
fn scrollbarPress(self: *Pane, x: f64, y: f64) bool {
    const g = self.surface.scrollbarGeom() orelse return false;
    const py = self.surface.toPhysical(y);
    switch (scrollbar.hitTest(g.layout, self.surface.toPhysical(x), py)) {
        .none => return false,
        .thumb => {
            self.sb_dragging = true;
            self.sb_drag_dy = py - g.layout.thumb_y;
        },
        .page_up => setViewOffset(self, scrollbar.pageOffset(g.view, true)),
        .page_down => setViewOffset(self, scrollbar.pageOffset(g.view, false)),
    }
    return true;
}

/// Pointer moved while the thumb is held: map its top edge back to a
/// view offset.
fn scrollbarDrag(self: *Pane, y: f64) void {
    const g = self.surface.scrollbarGeom() orelse return;
    const thumb_y = self.surface.toPhysical(y) - self.sb_drag_dy;
    setViewOffset(self, scrollbar.offsetForThumbTop(g.view, g.layout, thumb_y));
}

fn onDragBegin(g: *c.GtkGestureDrag, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    // Always grab focus on click.
    _ = c.gtk_widget_grab_focus(@ptrCast(self.surface.area));

    // Overlay scrollbar first — it outranks selection AND the app's
    // mouse mode, but only for presses actually on the track.
    if (scrollbarPress(self, x, y)) return;

    // Read modifiers up-front — Shift overrides app-level mouse
    // tracking (xterm/kitty/gnome-terminal convention).
    var mods: c.GdkModifierType = 0;
    const ev = c.gtk_event_controller_get_current_event(@ptrCast(g));
    if (ev != null) mods = c.gdk_event_get_modifier_state(ev);
    const shift_held = (mods & c.GDK_SHIFT_MASK) != 0;
    const alt_held = (mods & c.GDK_ALT_MASK) != 0;

    // App captures the mouse (e.g. tmux mouse-mode, vim/htop):
    // forward the click as a mouse report unless Shift is held.
    // Without this, host-side selection is impossible inside a
    // tmux/mosh session.
    if (self.terminal.screen.mouse_mode != 0 and !shift_held) {
        if (self.terminal.screen.selection.isActive()) {
            self.terminal.screen.selection.clear();
            self.terminal.screen.dirty = true;
            c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
            self.a11yNudge();
        }
        return;
    }

    // On the alternate screen (TUIs like vim, htop, less), the
    // running app owns the mouse model — host-side selection is
    // usually noise. Require Shift to override (matches xterm /
    // gnome-terminal / kitty conventions). Wipe any leftover
    // selection from the main screen so the user doesn't see a
    // ghost highlight.
    if (self.terminal.screen.use_alt and !shift_held) {
        if (self.terminal.screen.selection.isActive()) {
            self.terminal.screen.selection.clear();
            self.terminal.screen.dirty = true;
            c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
            self.a11yNudge();
        }
        return;
    }

    const cell = self.surface.cellAtLogical(x, y);
    const mode: @import("../grid/selection.zig").Mode = if (alt_held) .rectangular else .normal;
    self.terminal.screen.selection.start(cell.row, cell.col, mode);
    c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
    self.a11yNudge();
}

fn onMousePressed(g: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    const button = c.gtk_gesture_single_get_current_button(@ptrCast(g));

    // A press on the overlay scrollbar belongs to it (the drag
    // gesture already acted on it) — never to the app, and never to
    // middle-click paste or the gutter/word-selection paths.
    if (self.sb_dragging or overScrollbar(self, x, y)) return;

    // Middle-click PRIMARY paste when the running app isn't asking
    // for mouse reports. With mouse_mode > 0 the app sees the click.
    // `disable_mouse_paste` opts out of this entirely.
    if (button == 2 and self.terminal.screen.mouse_mode == 0) {
        if (self.mouse.disable_mouse_paste) return;
        switch (self.mouse.middle_click_action) {
            .paste_primary => clipboard.pastePrimaryFromClipboard(@ptrCast(self.surface.area), self.terminal),
            .paste_clipboard => clipboard.pasteFromClipboard(@ptrCast(self.surface.area), self.terminal),
            .menu, .none => {},
        }
        return;
    }

    // Gutter click — a single left click in the left padding strip
    // on a row inside an OSC 133 command zone selects that command's
    // whole output (line-wise) and primes PRIMARY, Warp-block style.
    if (button == 1 and self.terminal.screen.mouse_mode == 0 and n_press == 1 and
        !self.terminal.screen.use_alt)
    {
        const scale: f64 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.surface.area)));
        if (x * scale < @as(f64, @floatCast(self.surface.padPhysical()))) {
            const cell = self.surface.cellAt(x, y);
            if (self.terminal.screen.selectCmdZoneAt(cell.row)) {
                self.pushSelectionToClipboards();
                c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
                self.a11yNudge();
                return;
            }
        }
    }

    // Left double / triple click → word / line selection.
    if (button == 1 and self.terminal.screen.mouse_mode == 0 and n_press >= 2) {
        // On alt screen (TUIs), host-side selection is opt-in via
        // Shift. Same rule as drag selection — keeps the running
        // app's mouse model uncontested.
        var mods_d: c.GdkModifierType = 0;
        const ev_d = c.gtk_event_controller_get_current_event(@ptrCast(g));
        if (ev_d != null) mods_d = c.gdk_event_get_modifier_state(ev_d);
        const shift_d = (mods_d & c.GDK_SHIFT_MASK) != 0;
        if (self.terminal.screen.use_alt and !shift_d) {
            if (self.terminal.screen.selection.isActive()) {
                self.terminal.screen.selection.clear();
                self.terminal.screen.dirty = true;
                c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
                self.a11yNudge();
            }
            return;
        }

        const cell = self.surface.cellAtLogical(x, y);
        const screen = self.terminal.screen;
        if (n_press == 2) {
            screen.selectWordAt(cell.row, cell.col);
        } else { // 3+
            screen.selectLineAt(cell.row);
        }
        // Push the new selection text to PRIMARY for middle-click
        // paste; also to SYSTEM clipboard if copy_on_selection is on.
        self.pushSelectionToClipboards();
        c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
        self.a11yNudge();
        return;
    }

    if (self.terminal.screen.mouse_mode == 0) return;
    // Shift-bypass: a Shift-held click belongs to the host
    // (selection / link follow), not the running app.
    if (shiftHeld(@ptrCast(g))) return;
    emitMouseSeq(self, g, x, y, true);
}

fn onMouseReleased(g: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    if (self.sb_dragging or overScrollbar(self, x, y)) return;
    if (self.terminal.screen.mouse_mode == 0) return;
    if (shiftHeld(@ptrCast(g))) return;
    emitMouseSeq(self, g, x, y, false);
}

fn shiftHeld(g: *c.GtkEventController) bool {
    const ev = c.gtk_event_controller_get_current_event(g);
    if (ev == null) return false;
    return (c.gdk_event_get_modifier_state(ev) & c.GDK_SHIFT_MASK) != 0;
}

fn emitMouseSeq(self: *Pane, g: *c.GtkGestureClick, x: f64, y: f64, press: bool) void {
    const button_raw = c.gtk_gesture_single_get_current_button(@ptrCast(g));
    if (button_raw == 0) return;
    // Map GTK button numbers (1=L, 2=M, 3=R) to xterm button bits
    // (0=L, 1=M, 2=R per SGR 1006).
    var xterm_button: i32 = switch (button_raw) {
        1 => 0,
        2 => 1,
        3 => 2,
        else => return,
    };
    if (press) {
        self.held_button = xterm_button;
    } else if (self.held_button == xterm_button) {
        self.held_button = -1;
    }
    // Encode modifiers per xterm SGR 1006: +4 shift, +8 meta/alt, +16 ctrl.
    const ev = c.gtk_event_controller_get_current_event(@ptrCast(g));
    if (ev != null) {
        const mods = c.gdk_event_get_modifier_state(ev);
        if (mods & c.GDK_SHIFT_MASK != 0) xterm_button += 4;
        if (mods & c.GDK_ALT_MASK != 0) xterm_button += 8;
        if (mods & c.GDK_CONTROL_MASK != 0) xterm_button += 16;
    }
    const cell = self.surface.cellAt(x, y);
    if (cell.row < 0 or cell.col < 0) return;
    writeMouseEvent(self, @intCast(xterm_button), @intCast(cell.col + 1), @intCast(cell.row + 1), x, y, press);
}

/// Encode a single mouse event using the screen's currently-active
/// encoding flavour and write it back to the PTY. Cell coords are
/// 1-based; pixel coords are widget-local pixels (used by
/// DECSET 1016 only). `press=true` is press / motion / wheel;
/// `press=false` is button release (only emitted by SGR/SGR-pixel).
fn writeMouseEvent(self: *Pane, button: u32, col_1: u32, row_1: u32, px_x: f64, px_y: f64, press: bool) void {
    const screen = self.terminal.screen;
    const px_x_u: u32 = @intFromFloat(@max(@as(f64, 0), px_x));
    const px_y_u: u32 = @intFromFloat(@max(@as(f64, 0), px_y));
    var buf: [64]u8 = undefined;
    switch (screen.mouse_enc) {
        .sgr => {
            const final: u8 = if (press) 'M' else 'm';
            const seq = std.fmt.bufPrint(&buf, "\x1b[<{d};{d};{d}{c}", .{ button, col_1, row_1, final }) catch return;
            self.terminal.writeRaw(seq);
        },
        .sgr_pixel => {
            const final: u8 = if (press) 'M' else 'm';
            const seq = std.fmt.bufPrint(&buf, "\x1b[<{d};{d};{d}{c}", .{ button, px_x_u, px_y_u, final }) catch return;
            self.terminal.writeRaw(seq);
        },
        .urxvt => {
            // urxvt: ESC [ b+32 ; col ; row M  — releases not distinct;
            // apps reading 1015 expect a press-shaped event with
            // button = 3 + modifier bits when buttons go up.
            const b: u32 = if (press) button else 3 | (button & 0x1C);
            const seq = std.fmt.bufPrint(&buf, "\x1b[{d};{d};{d}M", .{ b + 32, col_1, row_1 }) catch return;
            self.terminal.writeRaw(seq);
        },
        .legacy => {
            const cb_val: u32 = if (press) button + 32 else (3 | (button & 0x1C)) + 32;
            const cx_clamp: u32 = @min(col_1 + 32, 255);
            const cy_clamp: u32 = @min(row_1 + 32, 255);
            const out = [_]u8{
                0x1B,                         '[',                'M',
                @intCast(@min(cb_val, 0xFF)), @intCast(cx_clamp), @intCast(cy_clamp),
            };
            self.terminal.writeRaw(&out);
        },
        .utf8 => {
            const cb_val: u32 = if (press) button + 32 else (3 | (button & 0x1C)) + 32;
            var off: usize = 0;
            buf[off] = 0x1B;
            off += 1;
            buf[off] = '[';
            off += 1;
            buf[off] = 'M';
            off += 1;
            buf[off] = @intCast(@min(cb_val, 0xFF));
            off += 1;
            off += encodeUtf8Cp(buf[off..], col_1 + 32);
            off += encodeUtf8Cp(buf[off..], row_1 + 32);
            self.terminal.writeRaw(buf[0..off]);
        },
    }
}

/// Minimal UTF-8 encoder for mouse-mode 1005. Codepoints up to
/// 0x7FF need 2 bytes; >0x7FF (very wide windows) need 3.
fn encodeUtf8Cp(out: []u8, cp: u32) usize {
    if (cp < 0x80) {
        if (out.len < 1) return 0;
        out[0] = @intCast(cp);
        return 1;
    } else if (cp < 0x800) {
        if (out.len < 2) return 0;
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        if (out.len < 3) return 0;
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    return 0;
}

fn onDragUpdate(g: *c.GtkGestureDrag, dx: f64, dy: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);
    var sx: f64 = 0;
    var sy: f64 = 0;
    _ = c.gtk_gesture_drag_get_start_point(g, &sx, &sy);
    if (self.sb_dragging) {
        scrollbarDrag(self, sy + dy);
        return;
    }
    const cell = self.surface.cellAtLogical(sx + dx, sy + dy);
    self.terminal.screen.selection.extend(cell.row, cell.col);
    c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
    self.a11yNudge();
}

fn onDragEnd(g: *c.GtkGestureDrag, dx: f64, dy: f64, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Pane, user);

    // Scrollbar drag: no selection to push, no link to follow.
    if (self.sb_dragging) {
        self.sb_dragging = false;
        return;
    }

    // Tiny drags = a click. If Ctrl was held and the click landed on
    // a hyperlinked cell, launch its URI.
    const moved = @abs(dx) > 4 or @abs(dy) > 4;
    if (moved) {
        // Real drag: push the selection text to PRIMARY so middle-click
        // paste works (Linux convention); also to SYSTEM clipboard if
        // copy_on_selection is on.
        self.pushSelectionToClipboards();
        return;
    }

    // Ctrl+click hyperlink launch — but ONLY when the running app
    // isn't capturing the mouse (mouse_mode 1000+). Otherwise we'd
    // hijack a click that the app expected to receive.
    if (self.terminal.screen.mouse_mode != 0) return;

    const event = c.gtk_event_controller_get_current_event(@ptrCast(g));
    if (event == null) return;
    const mods = c.gdk_event_get_modifier_state(event);
    // Plain click activates links when `link_single_click` is set;
    // otherwise require Ctrl.
    if (!self.mouse.link_single_click and (mods & c.GDK_CONTROL_MASK) == 0) return;

    var sx: f64 = 0;
    var sy: f64 = 0;
    _ = c.gtk_gesture_drag_get_start_point(g, &sx, &sy);
    const cell = self.surface.cellAt(sx, sy);
    if (cell.row < 0 or cell.col < 0) return;
    const screen = self.terminal.screen;
    if (cell.row >= screen.rows or cell.col >= screen.cols) return;
    const cell_data = screen.cellAt(@intCast(cell.row), @intCast(cell.col));

    // OSC 8 hyperlink — preferred path when the cell carries one.
    if (screen.linkUri(cell_data.linkId())) |uri| {
        launchUri(uri);
        return;
    }

    // No OSC 8 — fall back to the auto-URL detector.
    if (!self.surface.urlDetectEnabled()) return;
    const url = (screen.urlAtVisible(self.allocator, cell.row, cell.col) catch null) orelse return;
    defer self.allocator.free(url);
    launchUri(url);
}

/// Open a URI with the desktop's default handler.
fn launchUri(uri: []const u8) void {
    var buf: [4096]u8 = undefined;
    const n = @min(uri.len, buf.len - 1);
    @memcpy(buf[0..n], uri[0..n]);
    buf[n] = 0;
    var err: ?*c.GError = null;
    if (c.g_app_info_launch_default_for_uri(&buf, null, &err) == 0) {
        if (err) |e| {
            std.log.warn("open link failed: {s}", .{e.message});
            c.g_error_free(e);
        }
    }
}

fn onScroll(g: *c.GtkEventControllerScroll, _: f64, dy: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Pane, user);
    const screen = self.terminal.screen;

    // Ctrl+wheel = font-size zoom (Terminator/gnome-terminal/iTerm
    // convention). Only active when not disabled and not currently
    // captured by a TUI's mouse model.
    if (!self.mouse.disable_mousewheel_zoom and screen.mouse_mode == 0) {
        const ev_z = c.gtk_event_controller_get_current_event(@ptrCast(g));
        if (ev_z != null) {
            const mods_z = c.gdk_event_get_modifier_state(ev_z);
            if (mods_z & c.GDK_CONTROL_MASK != 0) {
                if (dy < 0) {
                    self.surface.setFontSize(@min(self.surface.font_size + 1, 72));
                } else if (dy > 0) {
                    self.surface.setFontSize(@max(self.surface.font_size - 1, 6));
                }
                return 1;
            }
        }
    }

    // Apps in alt-screen + mouse mode (htop, vim, less, …) want
    // wheel events as mouse buttons 4 / 5. Send those instead of
    // adjusting the (irrelevant) scrollback view.
    if (screen.mouse_mode > 0 and screen.use_alt) {
        if (dy == 0) return 1;
        var button: u32 = if (dy < 0) 64 else 65; // 64 = btn4, 65 = btn5
        // Modifier bits: +4 shift, +8 alt, +16 ctrl.
        const ev = c.gtk_event_controller_get_current_event(@ptrCast(g));
        if (ev != null) {
            const mods = c.gdk_event_get_modifier_state(ev);
            if (mods & c.GDK_SHIFT_MASK != 0) button += 4;
            if (mods & c.GDK_ALT_MASK != 0) button += 8;
            if (mods & c.GDK_CONTROL_MASK != 0) button += 16;
        }
        const row: i32 = if (self.last_motion_row >= 0) self.last_motion_row else 0;
        const col: i32 = if (self.last_motion_col >= 0) self.last_motion_col else 0;
        const cw_px: f64 = if (self.surface.cellPixelSize()) |cs| @floatFromInt(cs.w) else 0.0;
        const ch_px: f64 = if (self.surface.cellPixelSize()) |cs| @floatFromInt(cs.h) else 0.0;
        const px = @as(f64, @floatFromInt(col)) * cw_px;
        const py = @as(f64, @floatFromInt(row)) * ch_px;
        writeMouseEvent(self, button, @as(u32, @intCast(col + 1)), @as(u32, @intCast(row + 1)), px, py, true);
        return 1;
    }

    // Smooth-scroll accumulator. Notched wheels (dy = ±1) still
    // scroll a full 3 lines per click — the accumulator just lets
    // touchpad / high-res wheels send fractional dy without each
    // micro-event flooring to a 3-line jump.
    const SCROLL_LINES_PER_NOTCH: f64 = 3.0;
    self.scroll_accum -= dy * SCROLL_LINES_PER_NOTCH; // up = positive view_offset
    const whole: f64 = @trunc(self.scroll_accum);
    self.scroll_accum -= whole;
    const delta_lines: i32 = @intFromFloat(whole);
    if (delta_lines == 0) return 1;

    const sb = screen.viewableScrollback();
    if (delta_lines > 0) {
        const want: u64 = @as(u64, @intCast(screen.view_offset)) + @as(u64, @intCast(delta_lines));
        screen.view_offset = if (want > sb) sb else @intCast(want);
    } else {
        const dec: u32 = @intCast(-delta_lines);
        screen.view_offset = if (screen.view_offset >= dec) screen.view_offset - dec else 0;
    }
    c.gtk_gl_area_queue_render(@ptrCast(self.surface.area));
    return 1;
}
