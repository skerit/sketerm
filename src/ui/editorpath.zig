//! The path bar above the text: every folder on the way to the document
//! and the document itself. A click on one lists what is beside it; a
//! file there opens, a folder shows its own contents in the same list.
//!
//! The names come from the daemon on the file's own computer, read on a
//! worker. A list that was closed or moved on before its names arrived
//! does not get them (`State.gen`).

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const pathz = @import("../util/pathz.zig");
const paths = @import("../filebrowser/paths.zig");
const fsdrive = @import("../ipc/fsdrive.zig");
const cssutil = @import("cssutil.zig");
const editorio = @import("editorio.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const Fence = ev.Fence;

const wa = std.heap.c_allocator;

/// Longest list a folder gets; nobody reads further, Quick Open does.
const MAX_ROWS: usize = 5000;

pub const State = struct {
    bar: ?*c.GtkWidget = null,
    row: ?*c.GtkWidget = null,
    on: bool = true,
    chosen: bool = false,
    /// The document the parts are of. Owned.
    shown: []u8 = &.{},
    open: ?*Popup = null,
    gen: u64 = 0,

    pub fn deinit(self: *State) void {
        wa.free(self.shown);
        self.* = .{};
    }
};

/// One part of a path: what it is called, and how much of the path
/// leads to it.
pub const Part = struct { name: []const u8, end: usize };

/// The parts of `path`, the first one `~` for `home` or `/`.
pub fn split(path: []const u8, home: ?[]const u8, out: []Part) []Part {
    var n: usize = 0;
    var at: usize = 1;
    const h = std.mem.trimEnd(u8, home orelse "", "/");
    if (h.len > 0 and std.mem.startsWith(u8, path, h) and path.len > h.len and path[h.len] == '/') {
        out[0] = .{ .name = "~", .end = h.len };
        at = h.len + 1;
    } else out[0] = .{ .name = "/", .end = 1 };
    n = 1;
    while (at < path.len and n < out.len) {
        const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
        if (end > at) {
            out[n] = .{ .name = path[at..end], .end = end };
            n += 1;
        }
        at = end + 1;
    }
    return out[0..n];
}

pub fn build(view: *EditorView) *c.GtkWidget {
    const clip = c.gtk_scrolled_window_new().?;
    c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(clip)), c.GTK_POLICY_EXTERNAL, c.GTK_POLICY_NEVER);
    c.gtk_widget_add_css_class(clip, "sketerm-edpath");
    cssutil.install("edpath", clip,
        \\.sketerm-edpath menubutton > button {
        \\  min-height: 0; min-width: 0; padding: 1px 6px; margin: 1px 0;
        \\  border-radius: 4px; font-weight: normal;
        \\}
        \\.sketerm-edpath menubutton:not(:last-child) > button:not(:hover) { opacity: 0.7; }
    );
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    c.gtk_widget_set_margin_start(row, 4);
    c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(clip)), row);
    // Too long a path shows its end.
    const adj = c.gtk_scrolled_window_get_hadjustment(@ptrCast(@alignCast(clip)));
    _ = c.g_signal_connect_data(adj, "changed", @ptrCast(&onWidth), clip, null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_set_visible(clip, 0);
    view.path.bar = clip;
    view.path.row = row;
    return clip;
}

/// "changed" comes at the end of the layout, where a new place is lost: a
/// path that became too long would show its beginning until the next one.
fn onWidth(_: *c.GtkAdjustment, clip: ?*anyopaque) callconv(.c) void {
    _ = c.gtk_widget_add_tick_callback(@ptrCast(@alignCast(clip)), @ptrCast(&toEnd), null, null);
}

fn toEnd(clip: *c.GtkWidget, _: ?*c.GdkFrameClock, _: ?*anyopaque) callconv(.c) c.gboolean {
    const adj = c.gtk_scrolled_window_get_hadjustment(@ptrCast(@alignCast(clip)));
    c.gtk_adjustment_set_value(adj, c.gtk_adjustment_get_upper(adj));
    return c.G_SOURCE_REMOVE;
}

pub fn setOn(view: *EditorView, on: bool) void {
    view.path.on = on;
    update(view);
}

pub fn toggle(view: *EditorView) void {
    view.path.chosen = true;
    setOn(view, !view.path.on);
}

/// Show the path of the document in front, when it is another one than
/// before.
pub fn update(view: *EditorView) void {
    const s = &view.path;
    const row = s.row orelse return;
    const spec: []const u8 = if (view.active) |t| t.file.spec orelse "" else "";
    c.gtk_widget_set_visible(s.bar.?, @intFromBool(s.on and spec.len > 0));
    if (!s.on or std.mem.eql(u8, spec, s.shown)) return;
    const copy = wa.dupe(u8, spec) catch return;
    wa.free(s.shown);
    s.shown = copy;
    while (c.gtk_widget_get_first_child(row)) |child| c.gtk_box_remove(@ptrCast(row), child);
    if (spec.len == 0) return;

    const loc = paths.parseSpec(copy);
    if (loc.host) |host| addLabel(row, host, "caption");
    const home: ?[]const u8 = if (loc.host != null) null else if (c.getenv("HOME")) |h| std.mem.span(h) else null;
    var parts_buf: [64]Part = undefined;
    for (split(loc.path, home, &parts_buf), 0..) |part, i| {
        if (i > 0) addLabel(row, "\u{203a}", "dim-label");
        const button = c.gtk_menu_button_new().?;
        c.gtk_menu_button_set_has_frame(@ptrCast(button), 0);
        var zbuf: [300:0]u8 = undefined;
        const label = c.gtk_label_new(z(&zbuf, part.name));
        c.gtk_menu_button_set_child(@ptrCast(button), label);
        c.gtk_widget_set_focus_on_click(button, 0);
        c.g_object_set_data(@ptrCast(@alignCast(button)), "end", @ptrFromInt(part.end));
        c.gtk_menu_button_set_create_popup_func(@ptrCast(button), @ptrCast(&onOpen), @ptrCast(view), null);
        c.gtk_box_append(@ptrCast(row), button);
    }
}

fn addLabel(row: *c.GtkWidget, text: []const u8, class: [*:0]const u8) void {
    var zbuf: [300:0]u8 = undefined;
    const label = c.gtk_label_new(z(&zbuf, text));
    c.gtk_widget_add_css_class(label, class);
    c.gtk_box_append(@ptrCast(row), label);
}

fn z(buf: *[300:0]u8, text: []const u8) [*:0]const u8 {
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    return buf;
}

// ---- the list of one folder --------------------------------------------

const Popup = struct {
    fence: *Fence,
    popover: *c.GtkWidget,
    title: *c.GtkWidget,
    up: *c.GtkWidget,
    list: *c.GtkWidget,
    /// "d" or "f", then the name.
    names: *c.GtkStringList,
    selection: *c.GtkSingleSelection,
    host: ?[]u8,
    dir: []u8,
    /// The name to have in view when the folder comes.
    mark: []u8,

    fn free(user: ?*anyopaque) callconv(.c) void {
        const p = cast.userData(Popup, user);
        if (p.fence.viewIfAlive()) |view| {
            if (view.path.open == p) view.path.open = null;
        }
        p.fence.unref();
        if (p.host) |h| wa.free(h);
        wa.free(p.dir);
        wa.free(p.mark);
        wa.destroy(p);
    }
};

/// A part was clicked: its list, made anew every time.
fn onOpen(button: *c.GtkMenuButton, user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(EditorView, user);
    const end = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(button)), "end") orelse return);
    const loc = paths.parseSpec(view.path.shown);
    if (end > loc.path.len) return;
    const whole = loc.path[0..end];
    // The root has nothing beside it: it shows what is in it.
    const dir = if (whole.len <= 1) "/" else std.fs.path.dirname(whole) orelse "/";
    const mark = if (whole.len <= 1) "" else std.fs.path.basename(whole);
    makePopup(view, button, loc.host, dir, mark) catch {};
}

fn makePopup(view: *EditorView, button: *c.GtkMenuButton, host: ?[]const u8, dir: []const u8, mark: []const u8) !void {
    const p = try wa.create(Popup);
    errdefer wa.destroy(p);
    const host_copy = if (host) |h| try wa.dupe(u8, h) else null;
    errdefer if (host_copy) |h| wa.free(h);
    const dir_copy = try wa.dupe(u8, dir);
    errdefer wa.free(dir_copy);
    const mark_copy = try wa.dupe(u8, mark);

    const popover = c.gtk_popover_new().?;
    const names = c.gtk_string_list_new(null).?;
    const selection = c.gtk_single_selection_new(@ptrCast(names)).?;
    c.gtk_single_selection_set_autoselect(selection, 0);
    c.gtk_single_selection_set_can_unselect(selection, 1);
    const factory = c.gtk_signal_list_item_factory_new();
    _ = c.g_signal_connect_data(factory, "setup", @ptrCast(&onSetup), null, null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(factory, "bind", @ptrCast(&onBind), null, null, c.G_CONNECT_DEFAULT);
    const list = c.gtk_list_view_new(@ptrCast(selection), factory).?;
    c.gtk_list_view_set_single_click_activate(@ptrCast(list), 1);
    @import("editorquick.zig").makeDense(list);

    const head = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const up = c.gtk_button_new_from_icon_name("go-up-symbolic").?;
    c.gtk_widget_add_css_class(up, "flat");
    c.gtk_widget_set_tooltip_text(up, "The folder this one is in");
    c.gtk_box_append(@ptrCast(head), up);
    const title = c.gtk_label_new("").?;
    c.gtk_label_set_ellipsize(@ptrCast(title), c.PANGO_ELLIPSIZE_START);
    c.gtk_label_set_xalign(@ptrCast(title), 0);
    c.gtk_label_set_max_width_chars(@ptrCast(title), 1);
    c.gtk_widget_set_hexpand(title, 1);
    c.gtk_widget_add_css_class(title, "dim-label");
    c.gtk_box_append(@ptrCast(head), title);

    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(scrolled)), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(scrolled)), list);
    // One size whatever comes: a popover does not outgrow what it was
    // given when it opened.
    c.gtk_widget_set_size_request(scrolled, 340, 380);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    c.gtk_box_append(@ptrCast(box), head);
    c.gtk_box_append(@ptrCast(box), scrolled);
    c.gtk_popover_set_child(@ptrCast(popover), box);

    view.fence.ref();
    p.* = .{
        .fence = view.fence,
        .popover = popover,
        .title = title,
        .up = up,
        .list = list,
        .names = names,
        .selection = selection,
        .host = host_copy,
        .dir = dir_copy,
        .mark = mark_copy,
    };
    c.g_object_set_data_full(@ptrCast(@alignCast(popover)), "sketerm-path-popup", @ptrCast(p), @ptrCast(&Popup.free));
    _ = c.g_signal_connect_data(list, "activate", @ptrCast(&onActivate), @ptrCast(p), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(up, "clicked", @ptrCast(&onUp), @ptrCast(p), null, c.G_CONNECT_DEFAULT);
    c.gtk_menu_button_set_popover(button, popover);
    view.path.open = p;
    ask(view, p);
}

fn onSetup(_: *c.GtkSignalListItemFactory, item: *c.GtkListItem, _: ?*anyopaque) callconv(.c) void {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    c.gtk_box_append(@ptrCast(row), c.gtk_image_new());
    const name = c.gtk_label_new("");
    c.gtk_label_set_ellipsize(@ptrCast(name), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_label_set_xalign(@ptrCast(name), 0);
    c.gtk_box_append(@ptrCast(row), name);
    c.gtk_list_item_set_child(item, row);
}

fn onBind(_: *c.GtkSignalListItemFactory, item: *c.GtkListItem, _: ?*anyopaque) callconv(.c) void {
    const entry: [*:0]const u8 = c.gtk_string_object_get_string(@ptrCast(@alignCast(c.gtk_list_item_get_item(item) orelse return)));
    const icon = c.gtk_widget_get_first_child(c.gtk_list_item_get_child(item)).?;
    c.gtk_image_set_from_icon_name(@ptrCast(icon), if (entry[0] == 'd') "folder-symbolic" else "text-x-generic-symbolic");
    c.gtk_label_set_text(@ptrCast(c.gtk_widget_get_next_sibling(icon)), entry + 1);
}

fn onActivate(_: *c.GtkListView, at: c_uint, user: ?*anyopaque) callconv(.c) void {
    const p = cast.userData(Popup, user);
    const view = p.fence.viewIfAlive() orelse return;
    const entry = std.mem.span(@as([*:0]const u8, c.gtk_string_list_get_string(p.names, at) orelse return));
    const path = std.fmt.allocPrint(wa, "{s}/{s}", .{ if (p.dir.len == 1) "" else p.dir, entry[1..] }) catch return;
    if (entry[0] == 'd') return goTo(view, p, path, "");
    defer wa.free(path);
    var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const spec = paths.formatSpec(&buf, p.host, path);
    // The list, `p` with it, may be gone after this.
    c.gtk_popover_popdown(@ptrCast(p.popover));
    view.openSpec(spec, null);
    view.focusFace();
}

fn onUp(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const p = cast.userData(Popup, user);
    const view = p.fence.viewIfAlive() orelse return;
    if (p.dir.len <= 1) return;
    const above = wa.dupe(u8, std.fs.path.dirname(p.dir) orelse "/") catch return;
    goTo(view, p, above, std.fs.path.basename(p.dir));
}

/// Show folder `dir`, which is `p`'s from here on.
fn goTo(view: *EditorView, p: *Popup, dir: []u8, mark: []const u8) void {
    const mark_copy = wa.dupe(u8, mark) catch return wa.free(dir);
    wa.free(p.mark);
    wa.free(p.dir);
    p.mark = mark_copy;
    p.dir = dir;
    ask(view, p);
}

// ---- reading a folder ----------------------------------------------------

const Job = struct {
    fence: *Fence,
    gen: u64,
    host: ?[]u8,
    dir: []u8,
    /// "d" or "f" and a name, each with its 0.
    names: std.ArrayList(u8) = .empty,
    failed: bool = true,

    fn destroy(self: *Job) void {
        self.fence.unref();
        if (self.host) |h| wa.free(h);
        wa.free(self.dir);
        self.names.deinit(wa);
        wa.destroy(self);
    }

    fn run(self: *Job, fs: *fsdrive.Fs) !void {
        var listing = try fs.list(self.dir);
        defer listing.deinit();
        self.names.clearRetainingCapacity();
        for (listing.entries[0..@min(listing.entries.len, MAX_ROWS)]) |e| {
            const folder = e.tdir or std.mem.eql(u8, e.kind, "dir");
            if (!folder and !std.mem.eql(u8, e.kind, "file") and !std.mem.eql(u8, e.kind, "link")) continue;
            try self.names.append(wa, if (folder) 'd' else 'f');
            try self.names.appendSlice(wa, e.name);
            try self.names.append(wa, 0);
        }
        self.failed = false;
    }
};

fn ask(view: *EditorView, p: *Popup) void {
    const s = &view.path;
    s.gen += 1;
    var home_buf: [4096]u8 = undefined;
    const home: ?[]const u8 = if (p.host != null) null else if (c.getenv("HOME")) |h| std.mem.span(h) else null;
    var zbuf: [300:0]u8 = undefined;
    c.gtk_label_set_text(@ptrCast(p.title), z(&zbuf, pathz.abbreviateHome(p.dir, home, &home_buf)));
    c.gtk_widget_set_sensitive(p.up, @intFromBool(p.dir.len > 1));

    const job = wa.create(Job) catch return;
    const dir = wa.dupe(u8, p.dir) catch return wa.destroy(job);
    view.fence.ref();
    job.* = .{ .fence = view.fence, .gen = s.gen, .host = null, .dir = dir };
    if (p.host) |h| job.host = wa.dupe(u8, h) catch return job.destroy();
    const th = c.g_thread_new("sketerm-path", @ptrCast(&readThread), @ptrCast(job)) orelse return job.destroy();
    c.g_thread_unref(th);
}

fn readThread(data: ?*anyopaque) callconv(.c) ?*anyopaque {
    const job = cast.userData(Job, data);
    editorio.withFs(job.host, job, Job.run) catch {};
    _ = c.g_idle_add(@ptrCast(&onRead), @ptrCast(job));
    return null;
}

fn onRead(user: ?*anyopaque) callconv(.c) c.gboolean {
    const job = cast.userData(Job, user);
    defer job.destroy();
    const view = job.fence.viewIfAlive() orelse return 0;
    const p = view.path.open orelse return 0;
    if (view.path.gen != job.gen) return 0;
    if (job.failed) {
        c.gtk_label_set_text(@ptrCast(p.title), "This folder cannot be read");
        return 0;
    }
    var rows: std.ArrayList(?[*:0]const u8) = .empty;
    defer rows.deinit(wa);
    var marked: ?usize = null;
    var at: usize = 0;
    while (at < job.names.items.len) {
        const entry = std.mem.span(@as([*:0]const u8, @ptrCast(job.names.items[at..].ptr)));
        if (std.mem.eql(u8, entry[1..], p.mark)) marked = rows.items.len;
        rows.append(wa, entry.ptr) catch return 0;
        at += entry.len + 1;
    }
    rows.append(wa, null) catch return 0;
    c.gtk_string_list_splice(p.names, 0, c.g_list_model_get_n_items(@ptrCast(p.names)), @ptrCast(rows.items.ptr));
    const n: c_uint = @intCast(marked orelse 0);
    if (rows.items.len > 1) c.gtk_list_view_scroll_to(@ptrCast(p.list), n, if (marked != null) c.GTK_LIST_SCROLL_SELECT else c.GTK_LIST_SCROLL_NONE, null);
    return 0;
}

test "editorpath: a path in parts, the home folder as one" {
    const t = std.testing;
    var buf: [8]Part = undefined;
    const a = split("/home/u/notes/today.md", "/home/u/", &buf);
    try t.expectEqual(@as(usize, 3), a.len);
    try t.expectEqualStrings("~", a[0].name);
    try t.expectEqualStrings("notes", a[1].name);
    try t.expectEqualStrings("/home/u/notes", "/home/u/notes/today.md"[0..a[1].end]);
    const b = split("/etc//hosts", null, &buf);
    try t.expectEqualStrings("/", b[0].name);
    try t.expectEqualStrings("etc", b[1].name);
    try t.expectEqualStrings("hosts", b[2].name);
    // Another home that starts the same is not this one.
    try t.expectEqualStrings("/", split("/home/user2/x", "/home/u", &buf)[0].name);
}
