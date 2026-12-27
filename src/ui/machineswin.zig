//! "Computers and Sessions": every computer sketerm works with, how busy it
//! is, and what runs on it, under the names its person knows. A session is
//! one Enter away, in the tab it has or in a new one, and what a restart
//! ended can be started again.
//!
//! One window for the program, fed by `machinewatch.zig`; what it says is
//! decided in `machines/view.zig`. It never rebuilds what is on screen: a
//! card and a row keep their widgets for as long as their computer and
//! session are there, and rows change places only while nobody points at
//! the window or types in it, so an answer that arrives cannot move a
//! button from under the pointer.
//!
//! A card and a row belong to their widget (qdata) and are freed with it.
//! What they show lives in `Overview.model`, replaced as a whole by `sync`.

const std = @import("std");
const c = @import("../c.zig").c;
const a11y = @import("../a11y/atspi.zig");
const agentbadge = @import("agentbadge.zig");
const assistants = @import("assistants.zig");
const cast = @import("../util/cast.zig");
const classicmenu = @import("browser/classicmenu.zig");
const clock = @import("../util/clock.zig");
const confirm = @import("confirm.zig");
const cssutil = @import("cssutil.zig");
const files_entry = @import("../filebrowser/entry.zig");
const hosts = @import("../machines/hosts.zig");
const iconload = @import("iconload.zig");
const machinewatch = @import("machinewatch.zig");
const muxtabs = @import("muxtabs.zig");
const paths = @import("../filebrowser/paths.zig");
const remotectl = @import("remotectl.zig");
const sessionopen = @import("sessionopen.zig");
const strz = @import("../util/strz.zig");
const view = @import("../machines/view.zig");
const vocab = @import("../agent/vocab.zig");
const winmod = @import("window.zig");
const Window = winmod.Window;
const AppHost = @import("../wlapp.zig").AppHost;
const WsHost = @import("../winapp.zig").WsHost;

pub const TITLE = "Computers and Sessions";

const CSS: [:0]const u8 =
    \\.sketerm-machines row > box { min-height: 44px; }
    \\.sketerm-machines .sketerm-machine-name { font-weight: 800; font-size: 118%; }
    \\.sketerm-machines .sketerm-chip { border-radius: 99px; padding: 2px 12px; min-height: 22px; }
    \\.sketerm-machines .sketerm-state-waiting { font-weight: bold; }
    \\.sketerm-machines .sketerm-row-detail { font-size: 92%; }
    \\.sketerm-machines .sketerm-gauge { font-size: 92%; }
    \\.sketerm-machines .sketerm-assistants row { padding: 2px 12px; }
;

const Overview = struct {
    gpa: std.mem.Allocator,
    app: *c.GtkApplication,
    /// The window sessions open in; another one takes over when it goes.
    win_id: u32,
    window: *c.GtkWidget,
    search: *c.GtkWidget,
    chips: *c.GtkWidget,
    scroll: *c.GtkWidget,
    /// The cards, in the order of the computers.
    cards_box: *c.GtkWidget,
    nothing: *c.GtkWidget,
    apps_part: *c.GtkWidget,
    apps_list: *c.GtkWidget,
    assistants_part: *c.GtkWidget,
    assistants_box: *c.GtkWidget,
    status: *c.GtkWidget,
    refresh_btn: *c.GtkWidget,
    pin: *c.GtkWidget,

    model: std.heap.ArenaAllocator,
    machines: []const view.Machine = &.{},
    cards: std.ArrayList(*Card) = .empty,
    chosen: ?*RowView = null,
    apps_look: u64 = 0,
    chips_look: u64 = 0,
    /// The window whose assistants are shown.
    embedded_in: u32 = 0,
    idle: c.guint = 0,
    tick: c.guint = 0,
    pointer_inside: bool = false,
    /// Nobody has touched the window since it opened, and not every computer
    /// has answered yet: rows may still change places, and the first one is
    /// the chosen one.
    settling: bool = true,
    /// The words of the last thing that went wrong, or of what is going on.
    note: [256]u8 = undefined,
    note_len: usize = 0,
};

/// Whether the window stays when a session is chosen; kept while the
/// program runs.
var keep_open = false;
var overview: ?*Overview = null;

/// Show the window, for `win`: that is where sessions open.
pub fn open(win: *Window) void {
    if (overview) |self| {
        self.win_id = win.id;
        embedAssistants(self);
        c.gtk_window_present(@ptrCast(self.window));
        _ = c.gtk_widget_grab_focus(self.search);
        return;
    }
    const app = c.gtk_window_get_application(@ptrCast(win.app_window)) orelse return;
    const self = win.allocator.create(Overview) catch return;
    build(self, win, app);
    overview = self;
    machinewatch.look(win.allocator, app, .{ .changed = &scheduleSync, .problem = &problem });
    sync(self);
    embedAssistants(self);
    // How long ago something was moves on by itself.
    self.tick = c.g_timeout_add_seconds(30, @ptrCast(&onTick), null);
    c.gtk_window_present(@ptrCast(self.window));
    _ = c.gtk_widget_grab_focus(self.search);
}

/// `win` is about to go: another one takes its place, or none is left to
/// open anything in.
pub fn windowGone(win: *Window) void {
    const self = overview orelse return;
    if (self.win_id != win.id) return;
    self.embedded_in = 0;
    var node = c.gtk_application_get_windows(self.app);
    while (node != null) : (node = node.*.next) {
        const other = remotectl.windowFromGtk(@ptrCast(@alignCast(node.*.data))) orelse continue;
        if (other == win or other.destroying) continue;
        self.win_id = other.id;
        embedAssistants(self);
        return;
    }
    c.gtk_window_destroy(@ptrCast(self.window));
}

fn target(self: *Overview) ?*Window {
    return Window.windowById(self.app, self.win_id);
}

// ── the frame ────────────────────────────────────────────────────

fn build(self: *Overview, win: *Window, app: *c.GtkApplication) void {
    const window = c.adw_window_new().?;
    cssutil.install("machines", window, CSS);
    c.gtk_widget_add_css_class(window, "sketerm-machines");
    c.gtk_window_set_title(@ptrCast(window), TITLE);
    c.gtk_window_set_default_size(@ptrCast(window), 940, 780);

    const toolbar = c.adw_toolbar_view_new().?;
    const header = c.adw_header_bar_new().?;
    const refresh_btn = iconButton(window, "view-refresh-symbolic", "Check Again");
    c.adw_header_bar_pack_end(@ptrCast(header), refresh_btn);
    const pin = c.gtk_toggle_button_new().?;
    c.gtk_button_set_child(@ptrCast(pin), iconload.newImageIcon(window, "view-pin-symbolic", 16));
    c.gtk_widget_add_css_class(pin, "flat");
    c.gtk_widget_set_valign(pin, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_tooltip_text(pin, "Keep Open: the window stays when you choose a session");
    a11y.setLabel(pin, "Keep Open");
    keepKeyboard(pin);
    c.gtk_toggle_button_set_active(@ptrCast(pin), @intFromBool(keep_open));
    c.adw_header_bar_pack_end(@ptrCast(header), pin);
    c.adw_toolbar_view_add_top_bar(@ptrCast(toolbar), header);

    const root = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    const search = c.gtk_search_entry_new().?;
    c.gtk_search_entry_set_placeholder_text(@ptrCast(search), "Search sessions, folders, programs and computers");
    margins(search, 18, 12);
    c.gtk_box_append(@ptrCast(root), search);
    const chips = c.gtk_flow_box_new().?;
    c.gtk_flow_box_set_selection_mode(@ptrCast(chips), c.GTK_SELECTION_NONE);
    c.gtk_flow_box_set_max_children_per_line(@ptrCast(chips), 12);
    c.gtk_flow_box_set_column_spacing(@ptrCast(chips), 6);
    c.gtk_flow_box_set_row_spacing(@ptrCast(chips), 6);
    c.gtk_widget_set_halign(chips, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_start(chips, 18);
    c.gtk_widget_set_margin_end(chips, 18);
    c.gtk_widget_set_margin_bottom(chips, 8);
    c.gtk_box_append(@ptrCast(root), chips);

    const body = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 26).?;
    margins(body, 18, 8);
    c.gtk_widget_set_margin_bottom(body, 24);
    const cards_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 26).?;
    c.gtk_box_append(@ptrCast(body), cards_box);
    const apps_list = newList();
    const apps_part = part(body, "Application Windows", apps_list);
    const assistants_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12).?;
    c.gtk_widget_add_css_class(assistants_box, "sketerm-assistants");
    const assistants_part = part(body, "Sessions of Assistants", assistants_box);
    _ = c.g_object_bind_property(@ptrCast(assistants_box), "visible", @ptrCast(assistants_part), "visible", c.G_BINDING_SYNC_CREATE);
    const nothing = c.gtk_label_new("").?;
    c.gtk_widget_add_css_class(nothing, "dim-label");
    c.gtk_label_set_wrap(@ptrCast(nothing), 1);
    c.gtk_widget_set_margin_top(nothing, 40);
    c.gtk_box_append(@ptrCast(body), nothing);

    const clamp = c.adw_clamp_new().?;
    c.adw_clamp_set_maximum_size(@ptrCast(clamp), 1100);
    c.adw_clamp_set_child(@ptrCast(clamp), body);
    const scroll = c.gtk_scrolled_window_new().?;
    c.gtk_scrolled_window_set_policy(@ptrCast(scroll), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_widget_set_vexpand(scroll, 1);
    c.gtk_scrolled_window_set_child(@ptrCast(scroll), clamp);
    c.gtk_box_append(@ptrCast(root), scroll);

    const status = c.gtk_label_new("").?;
    c.gtk_label_set_xalign(@ptrCast(status), 0);
    c.gtk_label_set_wrap(@ptrCast(status), 1);
    margins(status, 18, 8);
    c.gtk_widget_set_visible(status, 0);
    c.gtk_box_append(@ptrCast(root), status);
    c.adw_toolbar_view_set_content(@ptrCast(toolbar), root);
    c.adw_window_set_content(@ptrCast(window), toolbar);

    self.* = .{
        .gpa = win.allocator,
        .app = app,
        .win_id = win.id,
        .window = window,
        .search = search,
        .chips = chips,
        .scroll = scroll,
        .cards_box = cards_box,
        .nothing = nothing,
        .apps_part = apps_part,
        .apps_list = apps_list,
        .assistants_part = assistants_part,
        .assistants_box = assistants_box,
        .status = status,
        .refresh_btn = refresh_btn,
        .pin = pin,
        .model = .init(win.allocator),
    };
    connect(window, "destroy", &onDestroy, self);
    // "changed", not the delayed "search-changed": Enter acts on the list
    // for what was typed.
    connect(search, "changed", &onSearchChanged, self);
    connect(refresh_btn, "clicked", &onRefresh, self);
    connect(pin, "toggled", &onPin, self);
    connect(apps_list, "row-activated", &onAppActivated, self);
    const keys = c.gtk_event_controller_key_new().?;
    c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKey), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(window, @ptrCast(keys));
    const motion = c.gtk_event_controller_motion_new().?;
    _ = c.g_signal_connect_data(motion, "enter", @ptrCast(&onEnter), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(motion, "motion", @ptrCast(&onMotion), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(motion, "leave", @ptrCast(&onLeave), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(window, @ptrCast(motion));
}

fn onDestroy(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Overview, user);
    overview = null;
    machinewatch.unlook();
    if (Window.windowById(self.app, self.embedded_in)) |win| if (win.assistants) |w| w.unembed(self.assistants_box);
    for ([_]c.guint{ self.idle, self.tick }) |id| if (id != 0) {
        _ = c.g_source_remove(id);
    };
    self.cards.deinit(self.gpa);
    self.model.deinit();
    self.gpa.destroy(self);
}

/// Let the assistants of the window sessions open in fill their part.
fn embedAssistants(self: *Overview) void {
    if (self.embedded_in == self.win_id) return;
    if (Window.windowById(self.app, self.embedded_in)) |old| if (old.assistants) |w| w.unembed(self.assistants_box);
    while (c.gtk_widget_get_first_child(self.assistants_box)) |child| c.gtk_box_remove(@ptrCast(self.assistants_box), child);
    c.gtk_widget_set_visible(self.assistants_box, 0);
    self.embedded_in = self.win_id;
    if (target(self)) |win| if (win.assistants) |w| w.embed(self.assistants_box, .{ .opened = &arrived, .changed = &assistantsChanged });
}

fn assistantsChanged() void {
    applySearch(overview orelse return);
}

fn connect(obj: anytype, signal: [*:0]const u8, handler: anytype, user: anytype) void {
    _ = c.g_signal_connect_data(@as(?*anyopaque, @ptrCast(obj)), signal, @ptrCast(handler), @ptrCast(user), null, c.G_CONNECT_DEFAULT);
}

fn margins(w: *c.GtkWidget, side: c_int, end: c_int) void {
    c.gtk_widget_set_margin_start(w, side);
    c.gtk_widget_set_margin_end(w, side);
    c.gtk_widget_set_margin_top(w, end);
    c.gtk_widget_set_margin_bottom(w, end);
}

fn iconButton(anchor: *c.GtkWidget, icon: [*:0]const u8, name: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_button_new().?;
    c.gtk_button_set_child(@ptrCast(btn), iconload.newImageIcon(anchor, icon, 16));
    c.gtk_widget_add_css_class(btn, "flat");
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_tooltip_text(btn, name);
    a11y.setLabel(btn, name);
    keepKeyboard(btn);
    return btn;
}

/// A click on it leaves the keyboard where one types to search.
fn keepKeyboard(btn: *c.GtkWidget) void {
    c.gtk_widget_set_focus_on_click(btn, 0);
}

fn newList() *c.GtkWidget {
    const list = c.gtk_list_box_new().?;
    c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_SINGLE);
    c.gtk_widget_add_css_class(list, "boxed-list");
    return list;
}

/// A headed part below the computers, hidden until it holds something.
fn part(body: *c.GtkWidget, title: [*:0]const u8, content: *c.GtkWidget) *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8).?;
    const label = newLabel("sketerm-machine-name");
    c.gtk_label_set_text(@ptrCast(label), title);
    c.gtk_box_append(@ptrCast(box), label);
    c.gtk_box_append(@ptrCast(box), content);
    c.gtk_widget_set_visible(box, 0);
    c.gtk_box_append(@ptrCast(body), box);
    return box;
}

fn newLabel(class: ?[*:0]const u8) *c.GtkWidget {
    const label = c.gtk_label_new("").?;
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_END);
    if (class) |name| c.gtk_widget_add_css_class(label, name);
    return label;
}

fn setText(label: *c.GtkWidget, text: []const u8) void {
    var buf: [600:0]u8 = undefined;
    const z = strz.copyZ(&buf, strz.clipUtf8(text, buf.len - 1));
    // A label that is set is measured again, whatever it said before.
    if (std.mem.orderZ(u8, c.gtk_label_get_text(@ptrCast(label)), z) != .eq) c.gtk_label_set_text(@ptrCast(label), z);
}

/// A formatted text for GTK, or `fallback` when it does not fit.
fn textZ(buf: []u8, comptime fmt: []const u8, args: anytype, fallback: [:0]const u8) [*:0]const u8 {
    const z: [:0]const u8 = std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch fallback;
    return z.ptr;
}

/// Text that comes and goes with its widget.
fn setTextOrHide(label: *c.GtkWidget, text: []const u8) void {
    setText(label, text);
    c.gtk_widget_set_visible(label, @intFromBool(text.len > 0));
}

// ── a computer ───────────────────────────────────────────────────

const Gauge = struct {
    box: *c.GtkWidget,
    name: *c.GtkWidget,
    text: *c.GtkWidget,
    bar: *c.GtkWidget,
    used: f64 = 0,
    class: ?[*:0]const u8 = null,

    fn create(parent: *c.GtkWidget) Gauge {
        const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 3).?;
        c.gtk_widget_set_hexpand(box, 1);
        const line = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
        const name = newLabel("dim-label");
        c.gtk_widget_add_css_class(name, "sketerm-gauge");
        c.gtk_widget_set_hexpand(name, 1);
        const text = newLabel("sketerm-gauge");
        c.gtk_box_append(@ptrCast(line), name);
        c.gtk_box_append(@ptrCast(line), text);
        c.gtk_box_append(@ptrCast(box), line);
        const bar = c.gtk_drawing_area_new().?;
        c.gtk_drawing_area_set_content_height(@ptrCast(bar), 6);
        c.gtk_box_append(@ptrCast(box), bar);
        c.gtk_box_append(@ptrCast(parent), box);
        return .{ .box = box, .name = name, .text = text, .bar = bar };
    }

    fn update(self: *Gauge, meter: ?*const view.Meter) void {
        c.gtk_widget_set_visible(self.box, @intFromBool(meter != null));
        const m = meter orelse return;
        setText(self.name, m.label);
        setText(self.text, m.text);
        const class: [*:0]const u8 = switch (m.level) {
            .fine => "accent",
            .high => "warning",
            .full => "error",
        };
        if (self.class != class) {
            if (self.class) |old| c.gtk_widget_remove_css_class(self.bar, old);
            c.gtk_widget_add_css_class(self.bar, class);
            self.class = class;
        } else if (self.used == m.used) return;
        self.used = m.used;
        c.gtk_widget_queue_draw(self.bar);
    }

    fn draw(area: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Gauge, user);
        var color: c.GdkRGBA = undefined;
        c.gtk_widget_get_color(@ptrCast(area), &color);
        const height: f64 = @floatFromInt(h);
        const width: f64 = @floatFromInt(w);
        c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
        c.cairo_set_line_width(cr, height);
        const r = height / 2;
        for ([_]struct { to: f64, alpha: f64 }{ .{ .to = 1, .alpha = 0.18 }, .{ .to = self.used, .alpha = 1 } }) |line| {
            if (line.to <= 0) continue;
            c.cairo_set_source_rgba(cr, color.red, color.green, color.blue, color.alpha * line.alpha);
            c.cairo_move_to(cr, r, r);
            c.cairo_line_to(cr, @max(r, r + (width - 2 * r) * line.to), r);
            c.cairo_stroke(cr);
        }
    }
};

const GAUGES = 3;

const Card = struct {
    gpa: std.mem.Allocator,
    /// How its computer is dialled: what it stands for.
    host: []u8,
    box: *c.GtkWidget,
    name: *c.GtkWidget,
    text: *c.GtkWidget,
    again: *c.GtkWidget,
    gauges_box: *c.GtkWidget,
    gauges: [GAUGES]Gauge,
    list: *c.GtkWidget,
    none: *c.GtkWidget,
    /// "3 more idle shells", at the end of the list.
    fold: *c.GtkWidget,
    fold_label: *c.GtkWidget,
    unfolded: bool = false,
    rows: std.ArrayList(*RowView) = .empty,
    /// Its computer in `Overview.machines`.
    machine: *const view.Machine,

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Card, user);
        self.rows.deinit(self.gpa);
        self.gpa.free(self.host);
        self.gpa.destroy(self);
    }
};

fn newCard(self: *Overview, m: *const view.Machine) ?*Card {
    const card = self.gpa.create(Card) catch return null;
    const host = self.gpa.dupe(u8, m.host) catch {
        self.gpa.destroy(card);
        return null;
    };
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8).?;
    const head = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10).?;
    const name = newLabel("sketerm-machine-name");
    c.gtk_box_append(@ptrCast(head), name);
    const text = newLabel("dim-label");
    c.gtk_widget_set_hexpand(text, 1);
    c.gtk_widget_set_valign(text, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(@ptrCast(head), text);
    const again = c.gtk_button_new_with_label("Start All Again").?;
    keepKeyboard(again);
    c.gtk_widget_set_valign(again, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(@ptrCast(head), again);
    const add = iconButton(self.window, "tab-new-symbolic", "New Terminal Here");
    c.gtk_box_append(@ptrCast(head), add);
    const more = iconButton(self.window, "view-more-symbolic", "More");
    c.gtk_box_append(@ptrCast(head), more);
    c.gtk_box_append(@ptrCast(box), head);

    const gauges_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 24).?;
    c.gtk_box_set_homogeneous(@ptrCast(gauges_box), 1);
    c.gtk_widget_set_margin_bottom(gauges_box, 4);
    c.gtk_box_append(@ptrCast(box), gauges_box);
    const list = newList();
    const none = newLabel("dim-label");
    margins(none, 12, 12);
    c.gtk_list_box_set_placeholder(@ptrCast(list), none);
    c.gtk_box_append(@ptrCast(box), list);

    const fold = c.gtk_list_box_row_new().?;
    const fold_label = newLabel("dim-label");
    margins(fold_label, 12, 6);
    c.gtk_list_box_row_set_child(@ptrCast(fold), fold_label);
    c.gtk_list_box_append(@ptrCast(list), fold);

    card.* = .{
        .gpa = self.gpa,
        .host = host,
        .box = box,
        .name = name,
        .text = text,
        .again = again,
        .gauges_box = gauges_box,
        .gauges = undefined,
        .list = list,
        .none = none,
        .fold = fold,
        .fold_label = fold_label,
        .machine = m,
    };
    for (&card.gauges) |*g| {
        g.* = .create(gauges_box);
        c.gtk_drawing_area_set_draw_func(@ptrCast(g.bar), &Gauge.draw, @ptrCast(g), null);
    }
    c.g_object_set_data_full(@ptrCast(box), "sketerm-machine-card", @ptrCast(card), &Card.free);
    c.gtk_list_box_set_sort_func(@ptrCast(list), &byOrder, null, null);
    connect(list, "row-activated", &onRowActivated, card);
    connect(again, "clicked", &onStartAll, card);
    connect(add, "clicked", &onNewTerminal, card);
    connect(more, "clicked", &onCardMenu, card);
    return card;
}

fn updateCard(self: *Overview, card: *Card, m: *const view.Machine, now: i64, calm: bool) void {
    card.machine = m;
    setText(card.name, m.label);
    var buf: [160]u8 = undefined;
    setText(card.text, view.machineText(&buf, m, now));
    c.gtk_widget_set_tooltip_text(card.name, if (m.here) null else blk: {
        var tip: [300]u8 = undefined;
        break :blk textZ(&tip, "Reached as {s}", .{m.host}, "Reached over the network");
    });

    const meters: []const view.Meter = if (m.facts) |*f| view.meters(self.model.allocator(), f) catch &.{} else &.{};
    c.gtk_widget_set_visible(card.gauges_box, @intFromBool(meters.len > 0));
    for (&card.gauges, 0..) |*g, i| g.update(if (i < meters.len) &meters[i] else null);

    setText(card.none, switch (m.link) {
        .answers => "Nothing is running here.",
        .asking => "Asking what runs here\u{2026}",
        .silent => "It did not answer, and nothing is remembered of it.",
    });
    c.gtk_widget_set_visible(card.again, @intFromBool(m.count(.lost) > 1));

    syncRows(self, card, now, calm);
    const minor = m.minorCount();
    var fold_buf: [64]u8 = undefined;
    setText(card.fold_label, std.fmt.bufPrint(&fold_buf, "{s} {d} idle {s}", .{ if (card.unfolded) "Hide" else "Show", minor, if (minor == 1) "shell" else "shells" }) catch "Idle shells");
}

// ── a session ────────────────────────────────────────────────────

const RowView = struct {
    gpa: std.mem.Allocator,
    card: *Card,
    /// Its session, and whether that is there: what it stands for.
    session: []u8,
    alive: bool,
    row: *c.GtkWidget,
    /// The place of its state glyph, and what that shows now.
    mark: *c.GtkWidget,
    glyph: ?*c.GtkWidget = null,
    shows: ?Mark = null,
    name: *c.GtkWidget,
    sound: *c.GtkWidget,
    sound_text: *c.GtkWidget,
    /// The second line, a label for each of `detailTexts`, and their box.
    details: [DETAILS]*c.GtkWidget,
    detail: *c.GtkWidget,
    state: *c.GtkWidget,
    state_class: ?[*:0]const u8 = null,
    place: *c.GtkWidget,
    again: *c.GtkWidget,
    order: usize = 0,
    /// What a search found it by that cannot be read on it.
    found: *c.GtkWidget,
    matches: bool = true,
    /// Its session in `Overview.machines`, and the words a search finds it
    /// by.
    data: *const view.Row,
    words: []const u8 = "",
    kept: bool = true,

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(RowView, user);
        self.gpa.free(self.session);
        self.gpa.destroy(self);
    }

    fn stands(self: *const RowView, r: *const view.Row) bool {
        return self.alive == r.alive and std.mem.eql(u8, self.session, r.session);
    }
};

/// What a row starts with.
const Mark = union(enum) {
    attention: vocab.Attention,
    terminal,
    ended,

    fn of(r: *const view.Row) Mark {
        return switch (r.state) {
            .waiting => .{ .attention = .needs_input },
            .working => .{ .attention = .working },
            .lost => .ended,
            .busy, .quiet, .unseen => if (r.assistant.len > 0 and r.state != .unseen) .{ .attention = .idle } else .terminal,
        };
    }
};

fn newRow(self: *Overview, card: *Card, r: *const view.Row) ?*RowView {
    const v = self.gpa.create(RowView) catch return null;
    const session = self.gpa.dupe(u8, r.session) catch {
        self.gpa.destroy(v);
        return null;
    };
    const body = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    margins(body, 12, 6);
    const mark = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    c.gtk_widget_set_size_request(mark, 18, -1);
    c.gtk_box_append(@ptrCast(body), mark);
    const texts = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    c.gtk_widget_set_hexpand(texts, 1);
    c.gtk_widget_set_valign(texts, c.GTK_ALIGN_CENTER);
    const line = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    const name = newLabel("heading");
    c.gtk_box_append(@ptrCast(line), name);
    const place = iconload.newImageIcon(self.window, "sketerm-terminal-symbolic", 14);
    c.gtk_widget_add_css_class(place, "dim-label");
    c.gtk_box_append(@ptrCast(line), place);
    const sound = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4).?;
    c.gtk_widget_add_css_class(sound, "accent");
    c.gtk_box_append(@ptrCast(sound), iconload.newImageIcon(self.window, "audio-volume-high-symbolic", 14));
    const sound_text = newLabel("sketerm-row-detail");
    c.gtk_box_append(@ptrCast(sound), sound_text);
    c.gtk_box_append(@ptrCast(line), sound);
    // Beside the name, so that the second line has the row's whole width.
    const state = newLabel(null);
    c.gtk_label_set_ellipsize(@ptrCast(state), c.PANGO_ELLIPSIZE_NONE);
    c.gtk_label_set_xalign(@ptrCast(state), 1);
    c.gtk_widget_set_hexpand(state, 1);
    c.gtk_box_append(@ptrCast(line), state);
    c.gtk_box_append(@ptrCast(texts), line);
    // A label for each, so that a long one leaves the others room.
    const detail = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    var details: [DETAILS]*c.GtkWidget = undefined;
    for (&details) |*label| {
        label.* = newLabel("dim-label");
        c.gtk_widget_add_css_class(label.*, "sketerm-row-detail");
        c.gtk_box_append(@ptrCast(detail), label.*);
    }
    c.gtk_box_append(@ptrCast(texts), detail);
    const found = newLabel("dim-label");
    c.gtk_widget_add_css_class(found, "sketerm-row-detail");
    c.gtk_label_set_wrap(@ptrCast(found), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(found), c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_lines(@ptrCast(found), 3);
    c.gtk_widget_set_visible(found, 0);
    c.gtk_box_append(@ptrCast(texts), found);
    c.gtk_box_append(@ptrCast(body), texts);
    const again = c.gtk_button_new_with_label("Start Again").?;
    keepKeyboard(again);
    c.gtk_widget_set_valign(again, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(@ptrCast(body), again);
    const more = iconButton(self.window, "view-more-symbolic", "More");
    c.gtk_box_append(@ptrCast(body), more);
    const row = c.gtk_list_box_row_new().?;
    c.gtk_list_box_row_set_child(@ptrCast(row), body);

    v.* = .{
        .gpa = self.gpa,
        .card = card,
        .session = session,
        .alive = r.alive,
        .row = row,
        .mark = mark,
        .name = name,
        .sound = sound,
        .sound_text = sound_text,
        .details = details,
        .detail = detail,
        .found = found,
        .state = state,
        .place = place,
        .again = again,
        .data = r,
    };
    c.g_object_set_data_full(@ptrCast(row), "sketerm-machine-row", @ptrCast(v), &RowView.free);
    connect(again, "clicked", &onAgain, v);
    connect(more, "clicked", &onRowMenu, v);
    const click = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(@ptrCast(click), c.GDK_BUTTON_SECONDARY);
    _ = c.g_signal_connect_data(click, "pressed", @ptrCast(&onRowPressed), @ptrCast(v), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(row, @ptrCast(click));
    return v;
}

fn updateRow(self: *Overview, v: *RowView, r: *const view.Row, now: i64) void {
    v.data = r;
    const mark = Mark.of(r);
    if (v.shows == null or !std.meta.eql(v.shows.?, mark)) {
        if (v.glyph) |old| c.gtk_box_remove(@ptrCast(v.mark), old);
        const glyph = switch (mark) {
            .attention => |a| agentbadge.newGlyph(a, .theme),
            .terminal => iconload.newImageIcon(self.window, "sketerm-terminal-symbolic", 16),
            .ended => iconload.newImageIcon(self.window, "view-refresh-symbolic", 16),
        };
        if (mark == .attention) c.gtk_widget_set_size_request(glyph, 16, 16) else c.gtk_widget_add_css_class(glyph, "dim-label");
        c.gtk_widget_set_valign(glyph, c.GTK_ALIGN_CENTER);
        c.gtk_box_append(@ptrCast(v.mark), glyph);
        v.glyph = glyph;
        v.shows = mark;
    }
    setText(v.name, r.name);
    var detail: [500]u8 = undefined;
    var any = false;
    for (v.details, detailTexts(&detail, r)) |label, text| {
        var line: [600]u8 = undefined;
        setTextOrHide(label, if (any and text.len > 0) std.fmt.bufPrint(&line, SEP ++ "{s}", .{text}) catch text else text);
        any = any or text.len > 0;
    }
    c.gtk_widget_set_visible(v.detail, @intFromBool(any));
    var state: [96]u8 = undefined;
    setText(v.state, view.stateText(&state, r, now));
    const class: ?[*:0]const u8 = switch (r.state) {
        .waiting => "warning",
        .working, .busy => "accent",
        .quiet, .lost, .unseen => "dim-label",
    };
    if (v.state_class != class) {
        if (v.state_class) |old| c.gtk_widget_remove_css_class(v.state, old);
        if (class) |new| c.gtk_widget_add_css_class(v.state, new);
        v.state_class = class;
    }
    if (r.state == .waiting) c.gtk_widget_add_css_class(v.state, "sketerm-state-waiting") else c.gtk_widget_remove_css_class(v.state, "sketerm-state-waiting");
    c.gtk_widget_set_visible(v.sound, @intFromBool(r.playing.len > 0));
    setText(v.sound_text, r.playing);
    c.gtk_widget_set_visible(v.place, @intFromBool(r.open != null));
    if (r.open) |place| {
        var tip: [300]u8 = undefined;
        c.gtk_widget_set_tooltip_text(v.place, textZ(&tip, "Open here, in the tab \u{201c}{s}\u{201d}", .{place.tab}, "Open here"));
    }
    c.gtk_widget_set_visible(v.again, @intFromBool(r.state == .lost));
    const busy = machinewatch.isEnding(v.card.host, r.session);
    c.gtk_widget_set_sensitive(v.row, @intFromBool(!busy));
    setTip(v, r);

    var name: [500]u8 = undefined;
    a11y.setLabel(v.row, textZ(&name, "{s}, {s}", .{ r.name, view.stateText(&state, r, now) }, "Session"));
    v.words = folded(self.model.allocator(), view.haystack(self.model.allocator(), v.card.machine, r, now) catch "") catch "";
}

const SEP = "  \u{b7}  ";
const DETAILS = 3;

/// The second line of a row: what it works on, what it is at, and where and
/// with what.
fn detailTexts(buf: []u8, r: *const view.Row) [DETAILS][]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    // The line its person typed says more than the program's name; an
    // assistant's options say less.
    const program = if (r.assistant.len == 0 and r.command.len > 0 and r.command.len <= 60) r.command else r.program;
    for ([_][]const u8{ unlessName(r, r.folder), unlessName(r, program) }) |text| {
        if (text.len > 0) w.print("{s}{s}", .{ if (w.end > 0) SEP else "", text }) catch break;
    }
    if (r.context_pct) |pct| if (pct >= 75) w.print(", context {d}% full", .{pct}) catch {};
    return .{ unlessName(r, r.subject), unlessName(r, r.about), w.buffered() };
}

fn unlessName(r: *const view.Row, text: []const u8) []const u8 {
    return if (std.ascii.eqlIgnoreCase(text, r.name)) "" else text;
}

/// Which texts of a row have no room to be read whole: its name, and each of
/// `detailTexts`.
const Cut = [1 + DETAILS]bool;

fn cutOn(v: *const RowView) Cut {
    var cut: Cut = undefined;
    for (&cut, [_]*c.GtkWidget{v.name} ++ v.details) |*is, label| {
        is.* = assistants.isCut(label);
    }
    return cut;
}

/// What a search for the folded words of `query` found `r` by that cannot be
/// read on its row, so that nobody wonders why it is there; "" = nothing.
fn foundText(arena: std.mem.Allocator, m: *const view.Machine, r: *const view.Row, now: i64, query: []const u8, cut: Cut) error{OutOfMemory}![]const u8 {
    var detail: [500]u8 = undefined;
    var state: [96]u8 = undefined;
    var texts = [_][]const u8{r.name} ++ detailTexts(&detail, r) ++ [_][]const u8{ view.stateText(&state, r, now), r.playing, m.label };
    for (texts[0..cut.len], cut) |*text, is| if (is) {
        text.* = "";
    };
    return whyFound(arena, &texts, &.{
        .{ .what = "Subject", .text = r.subject },
        .{ .what = "Alias", .text = r.alias },
        .{ .what = "Title", .text = r.title },
        .{ .what = "Session", .text = r.session },
        .{ .what = "Tab", .text = if (r.open) |o| o.tab else "" },
        .{ .what = "Title bar", .text = r.doing },
        .{ .what = "Note", .text = r.about },
        .{ .what = "Command", .text = r.command },
        .{ .what = "Program", .text = r.program },
        .{ .what = "Folder", .text = r.cwd },
        .{ .what = "Computer", .text = m.hostname },
        .{ .what = "Address", .text = m.host },
    }, query);
}

/// The facts that have the words of `query` which `shown` has not.
fn whyFound(arena: std.mem.Allocator, shown: []const []const u8, facts: []const assistants.Fact, query: []const u8) error{OutOfMemory}![]const u8 {
    const seen = try folded(arena, try std.mem.join(arena, " ", shown));
    const told = try arena.alloc(bool, facts.len);
    @memset(told, false);
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |word| {
        if (std.mem.indexOf(u8, seen, word) != null) continue;
        for (facts, told) |f, *is| {
            if (std.mem.indexOf(u8, try folded(arena, f.text), word) == null) continue;
            if (!is.*) try out.print(arena, "{s}{s}: {s}", .{ if (out.items.len > 0) SEP else "", f.what, f.text });
            is.* = true;
            break;
        }
    }
    return out.items;
}

const Search = struct {
    arena: std.mem.Allocator,
    query: []const u8,

    /// For `assistants.Watcher.search`.
    fn look(self: Search, shown: []const []const u8, facts: []const assistants.Fact) ?[]const u8 {
        if (self.query.len == 0) return "";
        return self.find(shown, facts) catch null;
    }

    fn find(self: Search, shown: []const []const u8, facts: []const assistants.Fact) error{OutOfMemory}!?[]const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(self.arena, shown);
        for (facts) |f| try all.append(self.arena, f.text);
        if (!hasAll(try folded(self.arena, try std.mem.join(self.arena, " ", all.items)), self.query)) return null;
        return try whyFound(self.arena, shown, facts, self.query);
    }
};

fn setTip(v: *RowView, r: *const view.Row) void {
    var buf: [1200:0]u8 = undefined;
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    w.print("Session {s} on {s}", .{ r.session, v.card.machine.label }) catch {};
    if (r.subject.len > 0) w.print("\nSubject: {s}", .{r.subject}) catch {};
    if (r.about.len > 0 and !std.mem.eql(u8, r.about, r.doing)) w.print("\nNote: {s}", .{r.about}) catch {};
    if (r.alias.len > 0) w.print("\nAlias: {s}", .{r.alias}) catch {};
    if (r.cwd.len > 0) w.print("\nFolder: {s}", .{r.cwd}) catch {};
    if (r.command.len > 0) w.print("\nCommand: {s}", .{r.command}) catch {};
    if (r.context_pct) |pct| w.print("\nIts context is {d}% full", .{pct}) catch {};
    if (r.state == .lost) w.writeAll(if (r.quit) "\nIt ended with the window that showed it" else if (r.crashed) "\nA crash of its program in the background ended it" else "\nA restart ended it") catch {};
    if (r.elsewhere) w.writeAll("\nShown in another program or on another computer") catch {};
    // A text that did not fit may end within a character.
    const n = strz.clipUtf8(w.buffered(), buf.len - 2).len;
    buf[n] = 0;
    for ([_]*c.GtkWidget{ v.name, v.detail }) |on| {
        const old = c.gtk_widget_get_tooltip_text(on);
        if (old == null or std.mem.orderZ(u8, old, buf[0..n :0].ptr) != .eq) c.gtk_widget_set_tooltip_text(on, buf[0..n :0].ptr);
    }
}

fn byOrder(a: [*c]c.GtkListBoxRow, b: [*c]c.GtkListBoxRow, _: c.gpointer) callconv(.c) c_int {
    // The row that folds the idle shells away comes after all others.
    const x = if (rowOf(@ptrCast(a))) |v| v.order else return 1;
    const y = if (rowOf(@ptrCast(b))) |v| v.order else return -1;
    return if (x < y) -1 else @intFromBool(x > y);
}

fn rowOf(row: *c.GtkWidget) ?*RowView {
    return cast.userData(RowView, c.g_object_get_data(@ptrCast(row), "sketerm-machine-row") orelse return null);
}

fn syncRows(self: *Overview, card: *Card, now: i64, calm: bool) void {
    for (card.rows.items) |v| v.kept = false;
    var at: usize = 0;
    for (card.machine.rows) |*r| {
        const found: ?usize = for (card.rows.items, 0..) |v, i| {
            if (!v.kept and v.stands(r)) break i;
        } else null;
        const v = if (found) |i| card.rows.items[i] else new: {
            const made = newRow(self, card, r) orelse continue;
            // Beside the one it follows, wherever that is by now.
            card.rows.insert(self.gpa, @min(at, card.rows.items.len), made) catch {
                _ = c.g_object_ref_sink(made.row);
                c.g_object_unref(made.row);
                continue;
            };
            made.order = std.math.maxInt(usize);
            c.gtk_list_box_append(@ptrCast(card.list), made.row);
            break :new made;
        };
        v.kept = true;
        updateRow(self, v, r, now);
        at = (std.mem.indexOfScalar(*RowView, card.rows.items, v) orelse continue) + 1;
    }
    var i: usize = 0;
    while (i < card.rows.items.len) {
        const v = card.rows.items[i];
        if (v.kept) {
            i += 1;
            continue;
        }
        _ = card.rows.orderedRemove(i);
        if (self.chosen == v) self.chosen = null;
        // Frees it.
        c.gtk_list_box_remove(@ptrCast(card.list), v.row);
    }
    // The model's order, unless somebody could be about to click.
    if (calm) std.sort.insertion(*RowView, card.rows.items, card.machine.rows.ptr, struct {
        fn before(first: [*]const view.Row, a: *RowView, b: *RowView) bool {
            return @intFromPtr(a.data) - @intFromPtr(first) < @intFromPtr(b.data) - @intFromPtr(first);
        }
    }.before);
    for (card.rows.items, 0..) |v, n| v.order = n;
    c.gtk_list_box_invalidate_sort(@ptrCast(card.list));
}

// ── keeping it current ───────────────────────────────────────────

fn scheduleSync() void {
    const self = overview orelse return;
    if (self.idle == 0) self.idle = c.g_idle_add(@ptrCast(&onIdle), null);
}

fn onIdle(_: ?*anyopaque) callconv(.c) c.gboolean {
    const self = overview orelse return 0;
    self.idle = 0;
    sync(self);
    return 0;
}

fn onTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    sync(overview orelse return 0);
    return 1;
}

/// Bring the window in line with what is known now.
fn sync(self: *Overview) void {
    var model: std.heap.ArenaAllocator = .init(self.gpa);
    const machines = machinewatch.build(model.allocator()) catch return model.deinit();
    self.cards.ensureUnusedCapacity(self.gpa, machines.len) catch return model.deinit();
    // Rows point into the old one until they are updated below.
    var old = self.model;
    defer old.deinit();
    self.model = model;
    self.machines = machines;
    const now = clock.wallMs();
    const calm = self.settling or (!self.pointer_inside and c.gtk_window_is_active(@ptrCast(self.window)) == 0);

    var placed: usize = 0;
    var prev: ?*c.GtkWidget = null;
    for (machines) |*m| {
        const found: ?usize = for (self.cards.items[placed..], placed..) |card, i| {
            if (std.mem.eql(u8, card.host, m.host)) break i;
        } else null;
        const card = if (found) |i| self.cards.orderedRemove(i) else new: {
            const made = newCard(self, m) orelse continue;
            c.gtk_box_append(@ptrCast(self.cards_box), made.box);
            break :new made;
        };
        self.cards.insertAssumeCapacity(placed, card);
        placed += 1;
        updateCard(self, card, m, now, calm);
        c.gtk_box_reorder_child_after(@ptrCast(self.cards_box), card.box, prev);
        prev = card.box;
    }
    while (self.cards.items.len > placed) {
        const gone = self.cards.pop().?;
        if (self.chosen) |v| if (v.card == gone) {
            self.chosen = null;
        };
        c.gtk_box_remove(@ptrCast(self.cards_box), gone.box);
    }
    syncApps(self);
    syncChips(self);
    applySearch(self);
    if (machinewatch.settled()) self.settling = false;
}

/// How many there are of what one would look for, each a search away.
fn syncChips(self: *Overview) void {
    var waiting: usize = 0;
    var working: usize = 0;
    var ended: usize = 0;
    var playing: usize = 0;
    for (self.machines) |*m| {
        waiting += m.count(.waiting);
        working += m.count(.working);
        ended += m.count(.lost);
        for (m.rows) |*r| playing += @intFromBool(r.playing.len > 0);
        for (m.apps) |*a| playing += @intFromBool(a.playing.len > 0);
    }
    const look = std.hash.Wyhash.hash(1, std.mem.asBytes(&[_]usize{ waiting, working, ended, playing }));
    if (look == self.chips_look) return;
    self.chips_look = look;
    while (c.gtk_widget_get_first_child(self.chips)) |child| c.gtk_flow_box_remove(@ptrCast(self.chips), child);
    const all = [_]struct { n: usize, words: [*:0]const u8, search: [*:0]const u8 }{
        .{ .n = waiting, .words = "waiting for you", .search = "waiting for you" },
        .{ .n = working, .words = "working", .search = "working" },
        .{ .n = ended, .words = "to start again", .search = "ended" },
        .{ .n = playing, .words = "playing sound", .search = "playing" },
    };
    var any = false;
    for (&all) |*chip| {
        if (chip.n == 0) continue;
        any = true;
        var buf: [64]u8 = undefined;
        const btn = c.gtk_button_new_with_label(textZ(&buf, "{d} {s}", .{ chip.n, chip.words }, "More")).?;
        c.gtk_widget_add_css_class(btn, "sketerm-chip");
        c.g_object_set_data(@ptrCast(btn), "sketerm-chip-search", @constCast(chip.search));
        connect(btn, "clicked", &onChip, self);
        c.gtk_flow_box_append(@ptrCast(self.chips), btn);
        if (c.gtk_widget_get_parent(btn)) |holder| c.gtk_widget_set_focusable(holder, 0);
    }
    c.gtk_widget_set_visible(self.chips, @intFromBool(any));
}

fn onChip(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Overview, user);
    const words: [*:0]const u8 = @ptrCast(c.g_object_get_data(@ptrCast(btn), "sketerm-chip-search") orelse return);
    // Again takes it back.
    const again = std.mem.eql(u8, cast.editableText(self.search), std.mem.span(words));
    c.gtk_editable_set_text(@ptrCast(self.search), if (again) "" else words);
    _ = c.gtk_widget_grab_focus(self.search);
    c.gtk_editable_set_position(@ptrCast(self.search), -1);
}

// ── searching and choosing ───────────────────────────────────────

/// Text as a search compares it. The case of every script counts, so this
/// goes through GLib and not through `util/suggest.zig`, which knows only
/// ASCII's.
fn folded(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const f = c.g_utf8_casefold(text.ptr, @intCast(text.len)) orelse return arena.dupe(u8, text);
    defer c.g_free(f);
    return arena.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(f))));
}

/// Whether every word of `query` is somewhere in `words`; both folded.
fn hasAll(words: []const u8, query: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |word| if (std.mem.indexOf(u8, words, word) == null) return false;
    return true;
}

fn applySearch(self: *Overview) void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const query = folded(arena.allocator(), std.mem.trim(u8, cast.editableText(self.search), " ")) catch return;
    var shown: usize = 0;
    for (self.cards.items) |card| {
        const own = hasAll(folded(arena.allocator(), card.machine.label) catch "", query);
        var visible: usize = 0;
        for (card.rows.items) |v| {
            v.matches = (query.len == 0 and (!v.data.minor or card.unfolded)) or (query.len > 0 and hasAll(v.words, query));
            visible += @intFromBool(v.matches);
            c.gtk_widget_set_visible(v.row, @intFromBool(v.matches));
            const found = if (query.len > 0 and v.matches) foundText(arena.allocator(), card.machine, v.data, clock.wallMs(), query, cutOn(v)) catch "" else "";
            setTextOrHide(v.found, found);
        }
        c.gtk_widget_set_visible(card.fold, @intFromBool(query.len == 0 and card.machine.minorCount() > 0));
        const show = query.len == 0 or own or visible > 0;
        c.gtk_widget_set_visible(card.box, @intFromBool(show));
        shown += @intFromBool(show);
    }
    var apps: usize = 0;
    var child = c.gtk_widget_get_first_child(self.apps_list);
    while (child) |row| : (child = c.gtk_widget_get_next_sibling(row)) {
        const entry = appOf(row) orelse continue;
        const match = hasAll(entry.words, query);
        c.gtk_widget_set_visible(row, @intFromBool(match));
        apps += @intFromBool(match);
    }
    c.gtk_widget_set_visible(self.apps_part, @intFromBool(apps > 0));
    var others: usize = 0;
    if (Window.windowById(self.app, self.embedded_in)) |win| if (win.assistants) |w| {
        others = w.search(Search{ .arena = arena.allocator(), .query = query }, Search.look);
    };
    c.gtk_widget_set_visible(self.nothing, @intFromBool(shown == 0 and apps == 0 and others == 0));
    setText(self.nothing, "Nothing found. A search looks at names, subjects, folders, programs, computers and what a session is doing.");

    if (!self.settling) if (self.chosen) |v| if (v.matches) return choose(self, v, false);
    choose(self, firstShown(self, query.len > 0), false);
}

/// The first session on screen; without a search, the first to need its
/// person.
fn firstShown(self: *Overview, searching: bool) ?*RowView {
    var first: ?*RowView = null;
    for (self.cards.items) |card| for (card.rows.items) |v| {
        if (!v.matches) continue;
        if (first == null) first = v;
        if (!searching and v.data.state == .waiting) return v;
    };
    return first;
}

fn choose(self: *Overview, row: ?*RowView, scroll_to: bool) void {
    self.chosen = row;
    for (self.cards.items) |card| {
        const mine = if (row) |v| v.card == card else false;
        if (!mine) c.gtk_list_box_unselect_all(@ptrCast(card.list));
    }
    const v = row orelse return;
    c.gtk_list_box_select_row(@ptrCast(v.card.list), @ptrCast(v.row));
    if (!scroll_to) return;
    // Focus scrolls; the search keeps the keyboard.
    _ = c.gtk_widget_grab_focus(v.row);
    _ = c.gtk_widget_grab_focus(self.search);
    c.gtk_editable_set_position(@ptrCast(self.search), -1);
}

fn move(self: *Overview, down: bool) void {
    var before: ?*RowView = null;
    var passed = false;
    for (self.cards.items) |card| for (card.rows.items) |v| {
        if (!v.matches) continue;
        if (passed) return choose(self, v, true);
        if (v == self.chosen) {
            if (!down) return if (before) |b| choose(self, b, true);
            passed = true;
        }
        before = v;
    };
    if (!passed) choose(self, firstShown(self, true), true);
}

fn onSearchChanged(_: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Overview, user);
    self.chosen = null;
    applySearch(self);
}

fn onKey(keys: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, mods: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast.userData(Overview, user);
    self.settling = false;
    // A menu or a question over the window has its own keys.
    const focus = c.gtk_root_get_focus(@ptrCast(self.window));
    if (focus) |w| if (c.gtk_widget_get_ancestor(w, c.gtk_popover_get_type()) != null) return 0;
    if (c.adw_window_get_visible_dialog(@ptrCast(self.window)) != null) return 0;
    const typing = if (focus) |w| w == self.search or c.gtk_widget_is_ancestor(w, self.search) != 0 else true;
    switch (keyval) {
        c.GDK_KEY_Escape => {
            if (cast.editableText(self.search).len > 0) {
                c.gtk_editable_set_text(@ptrCast(self.search), "");
                _ = c.gtk_widget_grab_focus(self.search);
            } else c.gtk_window_close(@ptrCast(self.window));
            return 1;
        },
        c.GDK_KEY_Up, c.GDK_KEY_Down => {
            if (!typing) return 0;
            move(self, keyval == c.GDK_KEY_Down);
            return 1;
        },
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => {
            // On a button, Enter is that button's.
            if (!typing) return 0;
            if (self.chosen) |v| activate(self, v) else if (cast.editableText(self.search).len > 0) {
                if (Window.windowById(self.app, self.embedded_in)) |win| if (win.assistants) |w| w.openFirst();
            }
            return 1;
        },
        else => {
            // Letters search, wherever the keyboard is.
            const held = @as(c_uint, @bitCast(mods)) & @as(c_uint, @intCast(c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK));
            if (typing or held != 0 or c.gdk_keyval_to_unicode(keyval) <= ' ') return 0;
            const field = c.gtk_editable_get_delegate(@ptrCast(self.search)) orelse return 0;
            _ = c.gtk_widget_grab_focus(self.search);
            c.gtk_editable_set_position(@ptrCast(self.search), -1);
            return c.gtk_event_controller_key_forward(keys, @ptrCast(@alignCast(field)));
        },
    }
}

fn onEnter(_: *c.GtkEventControllerMotion, _: f64, _: f64, user: ?*anyopaque) callconv(.c) void {
    cast.userData(Overview, user).pointer_inside = true;
}

fn onMotion(_: *c.GtkEventControllerMotion, _: f64, _: f64, user: ?*anyopaque) callconv(.c) void {
    cast.userData(Overview, user).settling = false;
}

fn onLeave(_: *c.GtkEventControllerMotion, user: ?*anyopaque) callconv(.c) void {
    cast.userData(Overview, user).pointer_inside = false;
}

fn onRefresh(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    say(cast.userData(Overview, user), "");
    machinewatch.refresh();
}

fn onPin(btn: *c.GtkToggleButton, _: ?*anyopaque) callconv(.c) void {
    keep_open = c.gtk_toggle_button_get_active(btn) != 0;
}

// ── doing something ──────────────────────────────────────────────

fn say(self: *Overview, text: []const u8) void {
    setTextOrHide(self.status, text);
}

fn problem(text: []const u8) void {
    say(overview orelse return, text);
}

/// A session chosen here is on screen now.
fn arrived() void {
    const self = overview orelse return;
    if (!keep_open) c.gtk_window_close(@ptrCast(self.window));
}

fn onProgress(p: sessionopen.Progress) void {
    const self = overview orelse return;
    var buf: [400]u8 = undefined;
    if (p.problem.len > 0) {
        self.note_len = @min(p.problem.len, self.note.len);
        @memcpy(self.note[0..self.note_len], p.problem[0..self.note_len]);
    }
    if (!p.finished()) return say(self, std.fmt.bufPrint(&buf, "Opened {d} of {d}\u{2026}", .{ p.done, p.of }) catch "");
    if (p.failed == 0) {
        say(self, "");
        return arrived();
    }
    const why = self.note[0..self.note_len];
    say(self, if (p.of == 1)
        std.fmt.bufPrint(&buf, "It could not be opened: {s}.", .{why}) catch why
    else
        std.fmt.bufPrint(&buf, "{d} of {d} could not be opened: {s}.", .{ p.failed, p.of, why }) catch why);
}

fn runTasks(self: *Overview, tasks: []const sessionopen.Task) void {
    const win = target(self) orelse return;
    if (sessionopen.busy()) return;
    if (tasks.len > 1 or (tasks.len == 1 and tasks[0].pane == null)) say(self, if (tasks.len == 1) "Connecting\u{2026}" else "Opening\u{2026}");
    sessionopen.run(win, tasks, &onProgress);
}

fn openRow(self: *Overview, v: *RowView, again: bool, lease: sessionopen.Lease) void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    var task = sessionopen.Task.of(arena.allocator(), v.card.host, v.data, again) catch return;
    task.lease = lease;
    runTasks(self, &.{task});
}

/// Enter: to the session. One that is gone is started again, since there is
/// nothing else to go to.
fn activate(self: *Overview, v: *RowView) void {
    openRow(self, v, v.data.state == .lost and !v.data.alive, .default);
}

fn onRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    const self = overview orelse return;
    const card = cast.userData(Card, user);
    if (@as(*c.GtkWidget, @ptrCast(row)) == card.fold) {
        card.unfolded = !card.unfolded;
        return sync(self);
    }
    const v = rowOf(@ptrCast(row)) orelse return;
    choose(self, v, false);
    activate(self, v);
}

fn onAgain(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    openRow(overview orelse return, cast.userData(RowView, user), true, .default);
}

fn onStartAll(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    openMany(overview orelse return, cast.userData(Card, user), .lost);
}

/// Bring several sessions of a computer into tabs: those that a restart
/// ended, or all that run and have none.
fn openMany(self: *Overview, card: *Card, which: enum { lost, closed }) void {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tasks: std.ArrayList(sessionopen.Task) = .empty;
    for (card.rows.items) |v| {
        const r = v.data;
        const wanted = switch (which) {
            .lost => r.state == .lost,
            .closed => r.alive and r.open == null and !r.minor,
        };
        if (wanted) tasks.append(a, sessionopen.Task.of(a, card.host, r, which == .lost) catch return) catch return;
    }
    runTasks(self, tasks.items);
}

fn onNewTerminal(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = overview orelse return;
    const card = cast.userData(Card, user);
    const win = target(self) orelse return;
    if (card.host.len == 0) {
        win.newShellTab(null) catch return say(self, "A shell could not be started.");
        c.gtk_window_present(@ptrCast(win.app_window));
        return arrived();
    }
    var buf: [64]u8 = undefined;
    runTasks(self, &.{.{ .spec = card.host, .session = Window.nextSessionName(&buf), .alive = false }});
}

// ── menus ────────────────────────────────────────────────────────

const Verb = enum { go, watch, again, files, end, remove };

/// What a menu acts on, by name: its row may be gone when an item is chosen.
const MenuCtx = struct {
    gpa: std.mem.Allocator,
    host: []u8,
    session: []u8,
    alive: bool,

    fn create(gpa: std.mem.Allocator, host: []const u8, session: []const u8, alive: bool) ?*MenuCtx {
        const ctx = gpa.create(MenuCtx) catch return null;
        const h = gpa.dupe(u8, host) catch {
            gpa.destroy(ctx);
            return null;
        };
        const s = gpa.dupe(u8, session) catch {
            gpa.free(h);
            gpa.destroy(ctx);
            return null;
        };
        ctx.* = .{ .gpa = gpa, .host = h, .session = s, .alive = alive };
        return ctx;
    }

    fn free(user: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(MenuCtx, user);
        ctx.gpa.free(ctx.host);
        ctx.gpa.free(ctx.session);
        ctx.gpa.destroy(ctx);
    }

    fn card(ctx: *const MenuCtx, self: *Overview) ?*Card {
        for (self.cards.items) |k| if (std.mem.eql(u8, k.host, ctx.host)) return k;
        return null;
    }

    fn row(ctx: *const MenuCtx, self: *Overview) ?*RowView {
        const k = ctx.card(self) orelse return null;
        for (k.rows.items) |v| if (v.alive == ctx.alive and std.mem.eql(u8, v.session, ctx.session)) return v;
        return null;
    }
};

/// A menu item that does `verb` to the row its menu was opened on.
fn rowVerb(comptime verb: Verb) classicmenu.Handler {
    return struct {
        fn run(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
            const self = overview orelse return;
            const v = cast.userData(MenuCtx, user).row(self) orelse return;
            switch (verb) {
                .go => openRow(self, v, false, .default),
                .watch => openRow(self, v, false, .read_only),
                .again => openRow(self, v, true, .default),
                .files => openFiles(self, v.card.host, v.data.cwd),
                .end => askEnd(self, v),
                .remove => machinewatch.forgetSession(v.card.host, v.session),
            }
        }
    }.run;
}

fn onRowMenu(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const w: *c.GtkWidget = @ptrCast(btn);
    rowMenu(cast.userData(RowView, user), w, 0, @floatFromInt(c.gtk_widget_get_height(w)));
}

fn onRowPressed(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const v = cast.userData(RowView, user);
    rowMenu(v, v.row, x, y);
}

fn rowMenu(v: *RowView, from: *c.GtkWidget, x: f64, y: f64) void {
    const self = overview orelse return;
    choose(self, v, false);
    const r = v.data;
    const ctx = MenuCtx.create(self.gpa, v.card.host, v.session, v.alive) orelse return;
    const root = classicmenu.Root.create(self.gpa) orelse return MenuCtx.free(ctx);
    root.own(&MenuCtx.free, ctx);
    const m = root.top();
    if (r.state == .lost) m.row(.{ .label = "Start Again", .icon = .{ .name = "view-refresh-symbolic" } }, rowVerb(.again), ctx);
    if (r.alive or r.state == .unseen) {
        if (r.open != null) {
            m.row(.{ .label = "Go to Its Tab", .icon = .{ .name = "sketerm-terminal-symbolic" } }, rowVerb(.go), ctx);
        } else {
            m.row(.{ .label = "Open in a Tab", .icon = .{ .name = "sketerm-terminal-symbolic" } }, rowVerb(.go), ctx);
            m.row(.{ .label = "Watch Without Typing", .icon = .{ .name = "sketerm-watch-symbolic" } }, rowVerb(.watch), ctx);
        }
    }
    if (r.cwd.len > 0) m.row(.{ .label = "Show Its Folder", .icon = .{ .name = "folder-symbolic" } }, rowVerb(.files), ctx);
    const last = m.section();
    if (r.state == .lost) last.row(.{ .label = if (r.alive) "Forget What Ran Here" else "Remove from the List", .icon = .{ .name = "list-remove-symbolic" } }, rowVerb(.remove), ctx);
    if (r.alive) last.row(.{ .label = "End Session\u{2026}", .icon = .{ .name = "process-stop-symbolic" } }, rowVerb(.end), ctx);
    _ = root.popupVia(from, self.scroll, x, y);
}

fn askEnd(self: *Overview, v: *RowView) void {
    const r = v.data;
    const ctx = MenuCtx.create(self.gpa, v.card.host, v.session, v.alive) orelse return;
    var heading: [300]u8 = undefined;
    var body: [300]u8 = undefined;
    const program = if (r.state == .lost) "" else r.program;
    const head = textZ(&heading, "End \u{201c}{s}\u{201d}?", .{r.name}, "End this session?");
    const text = if (program.len > 0)
        textZ(&body, "{s} is running in it, and ends with it.", .{program}, "Everything in it ends with it.")
    else
        textZ(&body, "Its shell on {s} ends.", .{v.card.machine.label}, "Its shell ends.");
    if (confirm.present(self.window, .{
        .heading = head,
        .body = text,
        .responses = &.{
            .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
            .{ .id = "end", .label = "End Session", .appearance = .destructive },
        },
    }, .{ .allocator = self.gpa, .cb = &onEndAnswer, .ctx = ctx }) == null) MenuCtx.free(ctx);
}

fn onEndAnswer(user: ?*anyopaque, answer: []const u8) void {
    const ctx = cast.userData(MenuCtx, user);
    defer MenuCtx.free(ctx);
    if (!std.mem.eql(u8, answer, "end")) return;
    const self = overview orelse return;
    const v = ctx.row(self) orelse return;
    say(self, "");
    machinewatch.end(ctx.host, ctx.session, v.data.origin_id);
    scheduleSync();
}

/// Show `folder` of a computer in a tab; "" = where its files begin.
fn openFiles(self: *Overview, host: []const u8, folder: []const u8) void {
    const win = target(self) orelse return;
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const spec = files_entry.startSpec(&buf, paths.browserHost(machinewatch.hostArg(host)), if (folder.len > 0) folder else null);
    win.newBrowserTabFromReveal(null, spec, null) catch return say(self, "The folder could not be shown.");
    c.gtk_window_present(@ptrCast(win.app_window));
    arrived();
}

const CardVerb = enum { open_all, start_all, files, forget };

fn cardVerb(comptime verb: CardVerb) classicmenu.Handler {
    return struct {
        fn run(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
            const self = overview orelse return;
            const card = cast.userData(MenuCtx, user).card(self) orelse return;
            switch (verb) {
                .open_all => openMany(self, card, .closed),
                .start_all => openMany(self, card, .lost),
                .files => openFiles(self, card.host, view.homeOn(card.machine)),
                .forget => machinewatch.forget(card.host),
            }
        }
    }.run;
}

fn onCardMenu(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const self = overview orelse return;
    const card = cast.userData(Card, user);
    const m = card.machine;
    const ctx = MenuCtx.create(self.gpa, card.host, "", true) orelse return;
    const root = classicmenu.Root.create(self.gpa) orelse return MenuCtx.free(ctx);
    root.own(&MenuCtx.free, ctx);
    const menu = root.top();
    var closed: usize = 0;
    for (m.rows) |*r| closed += @intFromBool(r.alive and r.open == null and !r.minor);
    var open_buf: [64]u8 = undefined;
    var start_buf: [64]u8 = undefined;
    menu.row(.{
        .label = textZ(&open_buf, "Open All in Tabs ({d})", .{closed}, "Open All in Tabs"),
        .icon = .{ .name = "sketerm-terminal-symbolic" },
        .enabled = closed > 0,
    }, cardVerb(.open_all), ctx);
    const lost = m.count(.lost);
    if (lost > 0) menu.row(.{
        .label = textZ(&start_buf, "Start All Again ({d})", .{lost}, "Start All Again"),
        .icon = .{ .name = "view-refresh-symbolic" },
    }, cardVerb(.start_all), ctx);
    menu.row(.{ .label = "Show Its Files", .icon = .{ .name = "folder-symbolic" } }, cardVerb(.files), ctx);
    if (machinewatch.canForget(card.host)) {
        menu.section().row(.{ .label = "Forget This Computer", .icon = .{ .name = "list-remove-symbolic" } }, cardVerb(.forget), ctx);
    }
    const w: *c.GtkWidget = @ptrCast(btn);
    _ = root.popupVia(w, self.scroll, 0, @floatFromInt(c.gtk_widget_get_height(w)));
}

// ── windows of applications ──────────────────────────────────────

/// One window an application shows here, or one of its sessions without any.
const AppEntry = struct {
    gpa: std.mem.Allocator,
    words: []const u8,
    kind: union(enum) {
        native: struct { host: *AppHost, surface: u32, pane: ?u32 },
        streamed: struct { host: *WsHost, surface: u32 },
        /// Runs here, its windows closed.
        hidden: *muxtabs.AppSession,
        /// Runs on a computer and is not shown here.
        away: struct { host: []const u8, session: []const u8, origin_id: []const u8 },
    },

    fn free(user: ?*anyopaque) callconv(.c) void {
        const e = cast.userData(AppEntry, user);
        e.gpa.free(e.words);
        if (e.kind == .away) for ([_][]const u8{ e.kind.away.host, e.kind.away.session, e.kind.away.origin_id }) |s| e.gpa.free(s);
        e.gpa.destroy(e);
    }
};

fn appOf(row: *c.GtkWidget) ?*AppEntry {
    return cast.userData(AppEntry, c.g_object_get_data(@ptrCast(row), "sketerm-machine-app") orelse return null);
}

/// These rows are rebuilt, but only when one of them would say something
/// else: a window's picture is live by itself.
fn syncApps(self: *Overview) void {
    const win = target(self) orelse return;
    var hash = std.hash.Wyhash.init(1);
    for (win.app_sessions.items) |as| hashApps(&hash, as.terminal);
    for (win.panes.items) |p| hashApps(&hash, p.terminal);
    for (self.machines) |*m| for (m.apps) |*a| {
        hash.update(a.session);
        hash.update(a.name);
        hash.update(a.playing);
    };
    const look = hash.final();
    if (look == self.apps_look) return;
    self.apps_look = look;
    while (c.gtk_widget_get_first_child(self.apps_list)) |child| c.gtk_list_box_remove(@ptrCast(self.apps_list), child);
    for (win.app_sessions.items) |as| {
        const remote = as.terminal.remote orelse continue;
        if (addWindows(self, as.terminal, null) == 0)
            addApp(self, appName(self, remote.host orelse "", remote.session), "No window is open", null, remote.host orelse "", .{ .hidden = as });
    }
    for (win.panes.items) |p| _ = addWindows(self, p.terminal, p.id);
    for (self.machines) |*m| for (m.apps) |*a| {
        if (win.sessionPlacement(a.session, machinewatch.hostArg(m.host)) != .none) continue;
        const h = self.gpa.dupe(u8, m.host) catch continue;
        const s = self.gpa.dupe(u8, a.session) catch return self.gpa.free(h);
        const o = self.gpa.dupe(u8, a.origin_id) catch {
            self.gpa.free(h);
            return self.gpa.free(s);
        };
        addApp(self, a.name, if (a.playing.len > 0) a.playing else "Not shown here", null, m.host, .{ .away = .{ .host = h, .session = s, .origin_id = o } });
    };
}

/// What the application in `session` is called on the list of its computer.
fn appName(self: *Overview, host: []const u8, session: []const u8) []const u8 {
    for (self.machines) |*m| if (hosts.same(m.host, host)) for (m.apps) |*a| {
        if (std.mem.eql(u8, a.session, session)) return a.name;
    };
    return session;
}

fn hashApps(hash: *std.hash.Wyhash, term: anytype) void {
    const remote = term.remote orelse return;
    var h: u64 = 0;
    for (remote.napps.items) |app| h = app.host.overviewHash(h);
    for (remote.wsapps.items) |app| h = app.host.overviewHash(h);
    hash.update(remote.session);
    hash.update(std.mem.asBytes(&h));
}

/// @return how many windows the application behind `term` shows.
fn addWindows(self: *Overview, term: anytype, pane: ?u32) usize {
    const remote = term.remote orelse return 0;
    const host = remote.host orelse "";
    var n: usize = 0;
    for (remote.napps.items) |app| {
        const infos = app.host.windowInfos(self.gpa);
        defer self.gpa.free(infos);
        for (infos) |info| {
            const title = std.mem.span(info.title);
            addApp(self, if (title.len > 0) title else info.app_id, info.app_id, info.paintable, host, .{ .native = .{ .host = app.host, .surface = info.id, .pane = if (info.embedded) pane else null } });
            if (info.paintable) |p| c.g_object_unref(p);
            n += 1;
        }
    }
    for (remote.wsapps.items) |app| {
        const infos = app.host.windowInfos(self.gpa);
        defer self.gpa.free(infos);
        for (infos) |info| {
            const title = std.mem.span(info.title);
            addApp(self, if (title.len > 0) title else remote.session, "", info.paintable, host, .{ .streamed = .{ .host = app.host, .surface = info.id } });
            if (info.paintable) |p| c.g_object_unref(p);
            n += 1;
        }
    }
    return n;
}

fn addApp(self: *Overview, title: []const u8, about: []const u8, picture: ?*c.GdkPaintable, host: []const u8, kind: @FieldType(AppEntry, "kind")) void {
    const label = for (self.machines) |*m| {
        if (hosts.same(m.host, host)) break m.label;
    } else if (host.len == 0) "This computer" else host;
    const e = self.gpa.create(AppEntry) catch return;
    e.* = .{ .gpa = self.gpa, .words = "", .kind = kind };
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const words = std.mem.join(arena.allocator(), " ", &.{ title, about, label }) catch "";
    e.words = folded(self.gpa, words) catch "";

    const body = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    margins(body, 12, 6);
    if (picture) |p| {
        const pic = c.gtk_picture_new_for_paintable(p).?;
        c.gtk_widget_set_size_request(pic, 110, 66);
        c.gtk_picture_set_content_fit(@ptrCast(pic), c.GTK_CONTENT_FIT_COVER);
        c.gtk_box_append(@ptrCast(body), pic);
    } else c.gtk_box_append(@ptrCast(body), iconload.newImageIcon(self.window, assistants.Kind.app.icon(), 24));
    const texts = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    c.gtk_widget_set_hexpand(texts, 1);
    c.gtk_widget_set_valign(texts, c.GTK_ALIGN_CENTER);
    const name = newLabel("heading");
    setText(name, title);
    c.gtk_box_append(@ptrCast(texts), name);
    const detail = newLabel("dim-label");
    c.gtk_widget_add_css_class(detail, "sketerm-row-detail");
    var buf: [400]u8 = undefined;
    setText(detail, std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ about, if (about.len > 0) "  \u{b7}  " else "", label }) catch label);
    c.gtk_box_append(@ptrCast(texts), detail);
    c.gtk_box_append(@ptrCast(body), texts);
    const row = c.gtk_list_box_row_new().?;
    c.gtk_list_box_row_set_child(@ptrCast(row), body);
    c.g_object_set_data_full(@ptrCast(row), "sketerm-machine-app", @ptrCast(e), &AppEntry.free);
    c.gtk_list_box_append(@ptrCast(self.apps_list), row);
}

fn onAppActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, user: ?*anyopaque) callconv(.c) void {
    const self = cast.userData(Overview, user);
    const win = target(self) orelse return;
    const e = appOf(@ptrCast(row)) orelse return;
    switch (e.kind) {
        .native => |w| {
            if (!hostLive(win, w.host)) return scheduleSync();
            if (w.pane) |id| {
                if (remotectl.livePaneById(id)) |ref| muxtabs.focusPaneTab(ref.win, ref.pane);
            } else w.host.presentSurface(w.surface);
        },
        .streamed => |w| if (hostLive(win, w.host)) w.host.presentWindow(w.surface) else return scheduleSync(),
        .hidden => |as| {
            if (std.mem.indexOfScalar(*muxtabs.AppSession, win.app_sessions.items, as) == null) return scheduleSync();
            if (muxtabs.adoptAppSessionIntoTab(win, as)) |pane| muxtabs.focusPaneTab(win, pane);
        },
        .away => |a| return runTasks(self, &.{.{ .spec = a.host, .session = a.session, .origin_id = a.origin_id, .alive = true }}),
    }
    arrived();
}

/// Whether an application's host is still there: rows keep a plain pointer.
fn hostLive(win: *Window, host: anytype) bool {
    const list = if (@TypeOf(host) == *AppHost) "napps" else "wsapps";
    for (win.app_sessions.items) |as| if (as.terminal.remote) |r| for (@field(r, list).items) |app| if (app.host == host) return true;
    for (win.panes.items) |p| if (p.terminal.remote) |r| for (@field(r, list).items) |app| if (app.host == host) return true;
    return false;
}

const t = std.testing;

test "a search needs every word, in any script's case" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const words = try folded(a, "Magpie Speed up the INDEX ~/magpie claude archdev waiting for you");
    try t.expect(hasAll(words, try folded(a, "index MAGPIE")));
    try t.expect(hasAll(words, try folded(a, "waiting for you")));
    try t.expect(hasAll(words, ""));
    try t.expect(!hasAll(words, try folded(a, "magpie dalaran")));
    try t.expect(hasAll(try folded(a, "M\u{fa}sica"), try folded(a, "M\u{da}SICA")));
}

test "a row's second line says what its name does not" {
    var buf: [500]u8 = undefined;
    const Case = struct { row: view.Row, says: [DETAILS][]const u8 };
    for ([_]Case{
        .{
            .row = .{ .name = "Magpie", .about = "Speed up the index", .folder = "~/magpie", .program = "claude", .assistant = "claude", .command = "cc magpie", .context_pct = 82, .state = .working, .session = "s1-1" },
            .says = .{ "", "Speed up the index", "~/magpie  \u{b7}  claude, context 82% full" },
        },
        .{
            .row = .{ .name = "~/shop", .folder = "~/shop", .program = "node", .command = "npm run dev", .state = .busy, .session = "s1-2" },
            .says = .{ "", "", "npm run dev" },
        },
        .{
            .row = .{ .name = "Shop", .subject = "Checkout", .about = "Fix the total", .folder = "~/shop", .state = .quiet, .session = "s1-3" },
            .says = .{ "Checkout", "Fix the total", "~/shop" },
        },
        .{
            .row = .{ .name = "Blog", .subject = "blog", .folder = "~/work", .state = .quiet, .session = "s1-4" },
            .says = .{ "", "", "~/work" },
        },
    }) |case| for (case.says, detailTexts(&buf, &case.row)) |want, text| try t.expectEqualStrings(want, text);
}

test "a row says what a search found it by when it does not show that" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m: view.Machine = .{ .host = "me@10.0.0.5", .label = "attic", .hostname = "dev7", .here = false, .link = .answers };
    const r: view.Row = .{ .name = "Front page", .subject = "Front page", .alias = "Blog-1", .folder = "~/work", .cwd = "/home/me/work", .program = "claude", .state = .waiting, .session = "s1-4" };
    const whole: Cut = @splat(false);
    for ([_][2][]const u8{
        .{ "page claude waiting attic", "" },
        .{ "blog front", "Alias: Blog-1" },
        .{ "s1-4 10.0", "Session: s1-4  \u{b7}  Address: me@10.0.0.5" },
        .{ "blog blog-1", "Alias: Blog-1" },
    }) |case| try t.expectEqualStrings(case[1], try foundText(arena, &m, &r, 0, case[0], whole));
    // A name too long for its row is told in full.
    try t.expectEqualStrings("Subject: Front page", try foundText(arena, &m, &r, 0, "page claude", .{ true, false, false, false }));
}

test "an assistant's session is found by what is known of it, and says by what" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shown = [_][]const u8{ "npm test", "shop-1", "terminal" };
    const facts = [_]assistants.Fact{ .{ .what = "Title", .text = "npm test" }, .{ .what = "Session", .text = "s8-2" }, .{ .what = "Folder", .text = "/srv/\u{c9}tal" } };
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "", "" },
        .{ "SHOP npm", "" },
        .{ "\u{e9}tal shop", "Folder: /srv/\u{c9}tal" },
        .{ "s8 srv", "Session: s8-2  \u{b7}  Folder: /srv/\u{c9}tal" },
        .{ "npm blog", null },
    }) |case| {
        const why = (Search{ .arena = arena, .query = try folded(arena, case[0]) }).look(&shown, &facts);
        if (case[1]) |says| try t.expectEqualStrings(says, why orelse return error.NotFound) else try t.expect(why == null);
    }
}
