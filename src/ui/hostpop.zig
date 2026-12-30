//! What a click on a pane's computer label shows: how that computer is
//! doing, where it is reached, and the ways on to its files and to
//! "Computers and Sessions".
//!
//! It opens with what `machinewatch.zig` knows already and follows it while
//! it is open (`machinewatch.glance`), which dials nobody. What it says is
//! decided in `machines/view.zig` (`brief`).
//!
//! The popover is a child of the label's outer box, built at the first click
//! and kept. That box lets go of it when it ends itself, and the popover's
//! content owns the `Card`, so whatever takes the label away ends it all; a
//! pane is only ever named by its id. One is open at a time.

const std = @import("std");
const c = @import("../c.zig").c;
const a11y = @import("../a11y/atspi.zig");
const cast = @import("../util/cast.zig");
const cssutil = @import("cssutil.zig");
const iconload = @import("iconload.zig");
const machineparts = @import("machineparts.zig");
const machineswin = @import("machineswin.zig");
const machinewatch = @import("machinewatch.zig");
const remotectl = @import("remotectl.zig");
const files_entry = @import("../filebrowser/entry.zig");
const paths = @import("../filebrowser/paths.zig");
const view = @import("../machines/view.zig");
const Pane = @import("pane.zig").Pane;
const newLabel = machineparts.newLabel;
const setText = machineparts.setText;

/// Its width without the frame a theme puts around it.
const WIDTH = 316;
/// How long a copy button shows that it copied.
const COPIED_MS = 2_000;

const POPOVER = "sketerm-host-popover";

const CSS: [:0]const u8 =
    \\.sketerm-host-copy { min-width: 16px; min-height: 16px; padding: 4px; margin-right: -4px; }
;

const Card = struct {
    gpa: std.mem.Allocator,
    pane: u32,
    /// How the computer is dialled.
    spec: []u8,
    name: *c.GtkWidget,
    line: *c.GtkWidget,
    address: *c.GtkWidget,
    ip: *c.GtkWidget,
    mute: *c.GtkWidget,
    gauges_box: *c.GtkWidget,
    /// The words over gauges of a computer that is gone.
    was: *c.GtkWidget,
    gauges: [machineparts.GAUGES]machineparts.Gauge,
    files: *c.GtkWidget,
    /// The image of a copy button that says it copied, until `timer`.
    copied: ?*c.GtkWidget = null,
    timer: c.guint = 0,

    fn free(user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(Card, user);
        closed(self);
        if (self.timer != 0) _ = c.g_source_remove(self.timer);
        self.gpa.free(self.spec);
        self.gpa.destroy(self);
    }

    fn sync(self: *Card) void {
        const ref = remotectl.livePaneById(self.pane) orelse return;
        const badge = if (ref.pane.titlebar.host) |*b| b else return;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const now = machinewatch.brief(arena_state.allocator(), self.spec) catch return;
        setText(self.name, badge.wholeName());
        machineparts.setTextOrHide(self.line, now.line);
        setText(self.address, badge.address());
        c.gtk_widget_set_tooltip_text(self.address, c.gtk_label_get_text(@ptrCast(self.address)));
        setText(self.ip, now.ip);
        show(c.gtk_widget_get_parent(self.ip), now.ip.len > 0);
        show(self.mute, now.mute);
        show(self.gauges_box, now.meters.len > 0);
        show(self.was, now.old);
        for (&self.gauges, 0..) |*g, i| g.update(if (i < now.meters.len) &now.meters[i] else null, now.old);
        c.gtk_widget_set_sensitive(self.files, @intFromBool(now.link != .silent));
    }
};

/// The one on screen.
var open_card: ?*Card = null;

pub fn isOpenOn(pane: u32) bool {
    return if (open_card) |card| card.pane == pane else false;
}

fn changed() void {
    if (open_card) |card| card.sync();
}

fn closed(card: *Card) void {
    if (open_card != card) return;
    open_card = null;
    machinewatch.unglance();
}

/// Show it under `label`, which is in `root`, for the computer of `pane`.
pub fn open(pane: *Pane, root: *c.GtkWidget, label: *c.GtkWidget) void {
    const pop: *c.GtkWidget = if (c.g_object_get_data(@ptrCast(root), POPOVER)) |known| @ptrCast(@alignCast(known)) else build(pane, root) orelse return;
    const child = c.gtk_popover_get_child(@ptrCast(pop)) orelse return;
    cast.userData(Card, c.g_object_get_data(@ptrCast(child), POPOVER)).sync();
    // The label's margins are the label's own.
    var at: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(label, root, &at) != 0) {
        const rect: c.GdkRectangle = .{ .x = @intFromFloat(at.origin.x), .y = @intFromFloat(at.origin.y), .width = @intFromFloat(at.size.width), .height = @intFromFloat(at.size.height) };
        c.gtk_popover_set_pointing_to(@ptrCast(pop), &rect);
    }
    c.gtk_popover_popup(@ptrCast(pop));
}

fn build(pane: *Pane, root: *c.GtkWidget) ?*c.GtkWidget {
    const remote = pane.terminal.remote orelse return null;
    const gpa = pane.allocator;
    const card = gpa.create(Card) catch return null;
    const spec = gpa.dupe(u8, remote.host orelse "") catch {
        gpa.destroy(card);
        return null;
    };
    cssutil.install("hostpop", root, CSS);
    machineparts.installCss(root);

    const pop = c.gtk_popover_new().?;
    c.gtk_popover_set_position(@ptrCast(pop), c.GTK_POS_BOTTOM);
    // Its left edge stands under that of the label.
    c.gtk_widget_set_halign(pop, c.GTK_ALIGN_START);
    c.gtk_widget_set_parent(pop, root);

    const content = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_widget_add_css_class(content, "sketerm-machines");
    c.gtk_widget_set_size_request(content, WIDTH, -1);
    const said = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12).?;
    c.gtk_widget_set_margin_start(said, 10);
    c.gtk_widget_set_margin_end(said, 10);
    c.gtk_widget_set_margin_top(said, 6);
    c.gtk_widget_set_margin_bottom(said, 4);
    c.gtk_box_append(@ptrCast(content), said);

    const who = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_box_append(@ptrCast(said), who);
    const name = newLabel("sketerm-machine-name");
    narrow(name);
    addFact(who, null, name, "Copy the Name");
    const line = wrapped();
    c.gtk_box_append(@ptrCast(who), line);

    const facts = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    c.gtk_box_append(@ptrCast(said), facts);
    // What the facts are is one column, in every font.
    const whats = c.gtk_size_group_new(c.GTK_SIZE_GROUP_HORIZONTAL);
    defer c.g_object_unref(@ptrCast(whats));
    const address = newLabel(null);
    addFact(facts, factName("Address", whats), address, "Copy the Address");
    const ip = newLabel(null);
    addFact(facts, factName("IP", whats), ip, "Copy the IP");
    // An address of a usual length is whole in a large font too.
    for ([_]*c.GtkWidget{ address, ip }) |value| {
        narrow(value);
        c.gtk_label_set_max_width_chars(@ptrCast(value), 24);
    }

    const mute = wrapped();
    setText(mute, "Its sketerm-mux is too old to say more.");
    c.gtk_box_append(@ptrCast(said), mute);

    const gauges_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8).?;
    c.gtk_box_append(@ptrCast(said), gauges_box);
    const was = newLabel("dim-label");
    c.gtk_widget_add_css_class(was, "sketerm-gauge");
    setText(was, "When it was last seen:");
    c.gtk_box_append(@ptrCast(gauges_box), was);

    const between = c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL).?;
    c.gtk_widget_set_margin_top(between, 6);
    c.gtk_widget_set_margin_bottom(between, 6);
    c.gtk_box_append(@ptrCast(content), between);
    const files = way(content, "folder-symbolic", "Show Its Files", &onFiles);
    _ = way(content, "network-workgroup-symbolic", "Computers and Sessions\u{2026}", &onAll);

    card.* = .{
        .gpa = gpa,
        .pane = pane.id,
        .spec = spec,
        .name = name,
        .line = line,
        .address = address,
        .ip = ip,
        .mute = mute,
        .gauges_box = gauges_box,
        .was = was,
        .gauges = undefined,
        .files = files,
    };
    for (&card.gauges) |*g| {
        g.build(gauges_box);
        // They change while one looks: digits of one width stay in place.
        c.gtk_widget_add_css_class(g.text, "numeric");
    }
    c.g_object_set_data_full(@ptrCast(content), POPOVER, @ptrCast(card), &Card.free);
    connect(content, "map", &onMap, card);
    connect(content, "unmap", &onUnmap, card);
    c.gtk_popover_set_child(@ptrCast(pop), content);
    connect(pop, "closed", &onClosed, @as(?*anyopaque, @ptrFromInt(pane.id)));

    c.g_object_set_data(@ptrCast(root), POPOVER, @ptrCast(pop));
    // What expands in the popover would make the label do so too.
    c.gtk_widget_set_hexpand(root, 0);
    // A pane that is moved, covered or in a tab behind has no label on screen
    // for it to hang from, and it would come back with the label.
    _ = c.g_signal_connect_object(root, "unmap", @ptrCast(&onLabelHidden), pop, c.G_CONNECT_DEFAULT);
    return pop;
}

fn connect(obj: *c.GtkWidget, signal: [*:0]const u8, handler: anytype, user: anytype) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), signal, @ptrCast(handler), @ptrCast(user), null, c.G_CONNECT_DEFAULT);
}

fn show(widget: ?*c.GtkWidget, on: bool) void {
    c.gtk_widget_set_visible(widget, @intFromBool(on));
}

/// A line of pale text that goes on below when it is long.
fn wrapped() *c.GtkWidget {
    const label = newLabel("dim-label");
    c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_NONE);
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_label_set_wrap_mode(@ptrCast(label), c.PANGO_WRAP_WORD_CHAR);
    narrow(label);
    return label;
}

/// `label` takes the room there is and asks for none.
fn narrow(label: *c.GtkWidget) void {
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_label_set_width_chars(@ptrCast(label), 1);
    c.gtk_label_set_max_width_chars(@ptrCast(label), 1);
}

fn factName(text: [*:0]const u8, column: ?*c.GtkSizeGroup) *c.GtkWidget {
    const label = newLabel("dim-label");
    c.gtk_label_set_text(@ptrCast(label), text);
    c.gtk_widget_set_margin_end(label, 8);
    c.gtk_size_group_add_widget(column, label);
    return label;
}

/// `value` with what it is in front of it, and a button that copies all of it.
fn addFact(into: *c.GtkWidget, what: ?*c.GtkWidget, value: *c.GtkWidget, copy: [*:0]const u8) void {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    if (what) |label| c.gtk_box_append(@ptrCast(row), label);
    c.gtk_label_set_ellipsize(@ptrCast(value), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_set_margin_end(value, 4);
    c.gtk_box_append(@ptrCast(row), value);
    const btn = c.gtk_button_new().?;
    c.gtk_button_set_child(@ptrCast(btn), iconload.newImageIcon(into, "edit-copy-symbolic", 16));
    c.gtk_widget_add_css_class(btn, "flat");
    c.gtk_widget_add_css_class(btn, "sketerm-host-copy");
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_tooltip_text(btn, copy);
    a11y.setLabel(btn, copy);
    // `value` is a neighbour of the button and lives as long.
    connect(btn, "clicked", &onCopy, value);
    c.gtk_box_append(@ptrCast(row), btn);
    c.gtk_box_append(@ptrCast(into), row);
}

/// A button over the whole width that leads somewhere else.
fn way(into: *c.GtkWidget, icon: [*:0]const u8, text: [*:0]const u8, handler: *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void) *c.GtkWidget {
    const btn = c.gtk_button_new().?;
    c.gtk_widget_add_css_class(btn, "flat");
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6).?;
    c.gtk_box_append(@ptrCast(row), iconload.newImageIcon(into, icon, 16));
    c.gtk_box_append(@ptrCast(row), c.gtk_label_new(text));
    c.gtk_button_set_child(@ptrCast(btn), row);
    connect(btn, "clicked", handler, @as(?*anyopaque, null));
    c.gtk_box_append(@ptrCast(into), btn);
    return btn;
}

fn onMap(content: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const card = cast.userData(Card, user);
    open_card = card;
    showTip(content, false);
    machinewatch.glance(card.spec, &changed);
}

fn onUnmap(content: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const card = cast.userData(Card, user);
    closed(card);
    uncopy(card);
    showTip(content, true);
}

/// The label's tooltip says what is in here and would lie over it.
fn showTip(content: *c.GtkWidget, on: bool) void {
    const pop = c.gtk_widget_get_ancestor(content, c.gtk_popover_get_type()) orelse return;
    const root = c.gtk_widget_get_parent(pop) orelse return;
    const label = c.gtk_widget_get_first_child(root) orelse return;
    if (label != pop) c.gtk_widget_set_has_tooltip(label, @intFromBool(on));
}

fn onLabelHidden(_: *c.GtkWidget, pop: *c.GtkWidget) callconv(.c) void {
    c.gtk_popover_popdown(@ptrCast(pop));
}

/// What is typed goes to the pane again, unless that is off the screen.
fn onClosed(pop: *c.GtkWidget, id: ?*anyopaque) callconv(.c) void {
    const ref = remotectl.livePaneById(@intCast(@intFromPtr(id))) orelse return;
    const root = c.gtk_widget_get_parent(pop) orelse return;
    if (c.gtk_widget_get_mapped(root) != 0) ref.pane.focusFace() else ref.pane.lookInactive();
}

fn onCopy(btn: *c.GtkButton, value: ?*anyopaque) callconv(.c) void {
    const label = cast.userData(c.GtkWidget, value);
    @import("clipboard.zig").copyToClipboard(label, std.mem.span(c.gtk_label_get_text(@ptrCast(label))));
    const card = open_card orelse return;
    uncopy(card);
    const image = c.gtk_button_get_child(btn) orelse return;
    iconload.setImageIcon(image, label, "object-select-symbolic", 16);
    card.copied = image;
    card.timer = c.g_timeout_add(COPIED_MS, @ptrCast(&onCopiedOver), @ptrCast(card));
}

fn onCopiedOver(user: ?*anyopaque) callconv(.c) c.gboolean {
    const card = cast.userData(Card, user);
    card.timer = 0;
    uncopy(card);
    return 0;
}

fn uncopy(card: *Card) void {
    if (card.timer != 0) _ = c.g_source_remove(card.timer);
    card.timer = 0;
    const image = card.copied orelse return;
    card.copied = null;
    iconload.setImageIcon(image, card.name, "edit-copy-symbolic", 16);
}

/// Close it, and say for which pane it was open.
fn leave() ?remotectl.PaneRef {
    const card = open_card orelse return null;
    const id = card.pane;
    c.gtk_popover_popdown(@ptrCast(c.gtk_widget_get_ancestor(card.name, c.gtk_popover_get_type())));
    return remotectl.livePaneById(id);
}

fn onFiles(_: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const ref = leave() orelse return;
    showFiles(ref) catch @import("window.zig").showToast(ref.win, "The folder could not be shown.");
}

/// The folder the terminal is in, or where that computer's files begin.
fn showFiles(ref: remotectl.PaneRef) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ref.pane.allocator);
    defer arena_state.deinit();
    const cwd = ref.pane.terminal.cwd orelse "";
    const folder = if (cwd.len > 0) cwd else try folderThere(arena_state.allocator(), ref.pane);
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const host = if (ref.pane.terminal.remote) |remote| remote.host else null;
    const spec = files_entry.startSpec(&buf, paths.browserHost(host), if (folder.len > 0) folder else null);
    try ref.win.newBrowserTabFromReveal(null, spec, null);
}

/// What its computer says of a terminal that does not tell its folder; else
/// the home folder there, "" when that is not known either.
fn folderThere(arena: std.mem.Allocator, pane: *Pane) error{OutOfMemory}![]const u8 {
    for (try machinewatch.build(arena)) |*m| for (m.rows) |*r| {
        const place = r.open orelse continue;
        if (place.token == pane.id) return if (r.cwd.len > 0) r.cwd else view.homeOn(m);
    };
    return "";
}

fn onAll(_: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const ref = leave() orelse return;
    machineswin.open(ref.win);
}

/// What is on screen, for the control command.
pub const Shown = struct {
    pane: u32,
    name: []const u8,
    line: []const u8,
    address: []const u8,
    ip: []const u8,
    note: []const u8,
    /// Each as "Memory 24.6 GB of 62.6 GB".
    gauges: []const []const u8,
    old: bool,
    files: bool,
};

pub fn shown(arena: std.mem.Allocator) error{OutOfMemory}!?Shown {
    const card = open_card orelse return null;
    var gauges: std.ArrayList([]const u8) = .empty;
    if (c.gtk_widget_get_visible(card.gauges_box) != 0) for (&card.gauges) |*g| {
        if (c.gtk_widget_get_visible(g.box) == 0) continue;
        try gauges.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ textOf(g.name), textOf(g.text) }));
    };
    return .{
        .pane = card.pane,
        .name = textOf(card.name),
        .line = textOf(card.line),
        .address = textOf(card.address),
        .ip = textOf(card.ip),
        .note = if (c.gtk_widget_get_visible(card.mute) != 0) textOf(card.mute) else "",
        .gauges = gauges.items,
        .old = c.gtk_widget_get_visible(card.was) != 0,
        .files = c.gtk_widget_get_sensitive(card.files) != 0,
    };
}

fn textOf(label: *c.GtkWidget) []const u8 {
    return std.mem.span(c.gtk_label_get_text(@ptrCast(label)));
}
