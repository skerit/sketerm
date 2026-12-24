//! The editor's quick file picker (Ctrl+P): a dialog over the editor
//! with every open document and every file of the project, or of the
//! document's own folder when it has no project.
//!
//! `editor/quickopen.zig` has the list and the matching. The names come
//! from the daemon on the file's own computer (`tree_files`), read on a
//! worker and shown as they arrive. The last listing is kept, so the
//! dialog opens full and is brought up to date behind.
//!
//! The dialog can outlive the view (a pane closed from a script), so it
//! holds the view's fence and never the view.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const pathz = @import("../util/pathz.zig");
const render_kick = @import("../util/render_kick.zig");
const quickopen = @import("../editor/quickopen.zig");
const paths = @import("../filebrowser/paths.zig");
const fsdrive = @import("../ipc/fsdrive.zig");
const servers = @import("../lsp/servers.zig");
const listdialog = @import("listdialog.zig");
const cssutil = @import("cssutil.zig");
const iconload = @import("iconload.zig");
const input = @import("input.zig");
const editorio = @import("editorio.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;
const Fence = ev.Fence;

/// Shared with the worker, like every editor job's.
const wa = std.heap.c_allocator;

/// Rows the list has at most; whoever wants a later one types.
const MAX_SHOWN: usize = 2000;
/// How long a listing may take.
const JOB_TIMEOUT_MS: i64 = 120_000;
/// The worker hands over what it has this often, not per event.
const HANDOVER_MS: i64 = 60;
/// Enter pressed this soon after opening waits for the names: what is on
/// top then is the best of a list that has only begun.
const ENTER_WAIT_MS: i64 = 500;
const PAGE_ROWS: i32 = 10;
const ICON_PX = 16;

/// What a view keeps between two uses.
pub const State = struct {
    /// Host-qualified folder `names` are below; empty before the first.
    root: []u8 = &.{},
    /// The last whole listing, one path per line.
    names: std.ArrayList(u8) = .empty,
    truncated: bool = false,
    /// The listing under way (0 = none), its folder and what it brought
    /// so far.
    gen: u64 = 0,
    coming_root: []u8 = &.{},
    coming: std.ArrayList(u8) = .empty,
    dialog: ?*Ctx = null,

    pub fn deinit(self: *State) void {
        wa.free(self.root);
        wa.free(self.coming_root);
        self.names.deinit(wa);
        self.coming.deinit(wa);
        self.* = .{};
    }

    fn forget(self: *State) void {
        wa.free(self.root);
        self.root = &.{};
        self.names.clearAndFree(wa);
        self.truncated = false;
    }
};

const Ctx = struct {
    allocator: std.mem.Allocator,
    fence: *Fence,
    dialog: *c.AdwDialog = undefined,
    entry: *c.GtkWidget = undefined,
    view: *c.GtkWidget = undefined,
    /// The list, or the words for an empty one.
    stack: *c.GtkWidget = undefined,
    caption: *c.GtkLabel = undefined,
    strings: *c.GtkStringList = undefined,
    selection: *c.GtkSingleSelection = undefined,
    list: quickopen.List,
    shown: usize = 0,
    /// The names of the folder are all there (or never will be).
    complete: bool = false,
    failed: bool = false,
    /// An arrow key chose the row, which then stays chosen.
    moved: bool = false,
    beside: bool = false,
    opened_ms: i64 = 0,
    /// Enter was pressed before there was anything to act on.
    enter_waits: bool = false,
    enter_beside: bool = false,
    enter_timer: c_uint = 0,

    fn editor(self: *Ctx) ?*EditorView {
        return self.fence.viewIfAlive();
    }

    fn query(self: *Ctx) quickopen.Query {
        return quickopen.Query.parse(cast.editableText(@as(*c.GtkEditable, @ptrCast(self.entry))));
    }
};

// ---- opening ---------------------------------------------------------

/// Which folder's files are listed: the project of the document in
/// front, or its own folder. One without a file lends the folder of the
/// document used before it.
fn folderFor(view: *EditorView, buf: []u8) ?[]const u8 {
    var from: ?*ETab = null;
    for (view.tabs.items) |t| {
        if (t.file.spec == null) continue;
        if (t == view.active) {
            from = t;
            break;
        }
        if (from == null or t.last_used > from.?.last_used) from = t;
    }
    const tab = from orelse return null;
    if (tab.project) |p| return p.rootSpec(buf);
    const loc = paths.parseSpec(tab.file.spec.?);
    if (loc.path.len == 0 or loc.path[0] != '/') return null;
    return paths.formatSpec(buf, loc.host, servers.dirnameOf(loc.path));
}

/// Every editor view of the window, this one included.
fn viewsOf(view: *EditorView, buf: []*EditorView) []*EditorView {
    if (view.peers) |p| {
        const n = p.list(p.ctx, buf);
        if (n > 0) return buf[0..n];
    }
    buf[0] = view;
    return buf[0..1];
}

fn collectOpen(view: *EditorView, arena: std.mem.Allocator) ![]const quickopen.Open {
    var out: std.ArrayList(quickopen.Open) = .empty;
    var views: [ev.MAX_PEERS]*EditorView = undefined;
    for (viewsOf(view, &views)) |v| {
        for (v.tabs.items) |t| {
            // Both halves show it: the one it is asked from counts.
            if (v != view and t.file.tabIn(view) != null) continue;
            // An empty new document has nothing to be found by.
            if (t.file.spec == null and !t.file.unloaded and t.doc.rope.len() == 0 and t != view.active) continue;
            try out.append(arena, .{
                .id = t.id,
                .spec = t.file.spec orelse "",
                .name = if (t.file.spec == null) try arena.dupe(u8, t.title()) else "",
                .last_used = t.last_used,
                .current = v == view and t == view.active,
                .modified = t.isDirty(),
            });
        }
    }
    return out.items;
}

pub fn open(view: *EditorView) void {
    const parent = view.dialogParent() orelse return;
    if (view.quick.dialog != null) return;
    build(view, parent) catch view.setStatusText("Not enough memory to list the files.");
}

fn build(view: *EditorView, parent: *c.GtkWidget) !void {
    const state = &view.quick;
    var arena_state = std.heap.ArenaAllocator.init(view.allocator);
    defer arena_state.deinit();
    var root_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const root = folderFor(view, &root_buf) orelse "";
    if (!std.mem.eql(u8, state.root, root)) state.forget();

    const ctx = try view.allocator.create(Ctx);
    ctx.* = .{ .allocator = view.allocator, .fence = view.fence, .list = .init(view.allocator) };
    errdefer {
        ctx.list.deinit();
        view.allocator.destroy(ctx);
    }
    try ctx.list.reset(root, try collectOpen(view, arena_state.allocator()));
    try ctx.list.addFiles(state.names.items);
    ctx.list.truncated = ctx.list.truncated or state.truncated;
    ctx.complete = root.len == 0 or state.root.len > 0;
    ctx.opened_ms = clock.nowMs();
    ctx.beside = view.peers != null;

    ctx.strings = c.gtk_string_list_new(null).?;
    ctx.selection = c.gtk_single_selection_new(@ptrCast(ctx.strings)).?;
    const factory = c.gtk_signal_list_item_factory_new();
    ctx.view = c.gtk_list_view_new(@ptrCast(ctx.selection), factory).?;
    makeDense(ctx.view);
    c.gtk_widget_set_focusable(ctx.view, 0);
    _ = c.g_signal_connect_data(factory, "setup", @ptrCast(&onSetup), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(factory, "bind", @ptrCast(&onBind), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);

    const f = listdialog.frame(.{
        .title = "Open a File",
        .width = std.math.clamp(@divTrunc(c.gtk_widget_get_width(parent) * 2, 5), 860, 1200),
        .height = std.math.clamp(@divTrunc(c.gtk_widget_get_height(parent) * 3, 5), 560, 900),
        .search_placeholder = "File name, or name:line",
    }, ctx.view);
    ctx.dialog = f.dialog;
    ctx.entry = f.search.?;
    // From here the dialog owns the context, whatever becomes of it.
    view.fence.ref();
    c.g_object_set_data_full(@ptrCast(@alignCast(f.dialog)), "sketerm-quick-open", @ptrCast(ctx), @ptrCast(&freeCtx));
    state.dialog = ctx;

    const caption = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(caption), 0);
    c.gtk_label_set_ellipsize(@ptrCast(caption), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_add_css_class(caption, "dim-label");
    c.gtk_widget_add_css_class(caption, "caption");
    c.gtk_widget_set_margin_top(caption, 8);
    c.gtk_box_append(@ptrCast(f.root), caption);
    ctx.caption = @ptrCast(@alignCast(caption));

    _ = c.g_signal_connect_data(ctx.entry, "changed", @ptrCast(&onTyped), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
    // Capture, like the palette's: the entry's own text widget swallows
    // Enter.
    const keys = c.gtk_event_controller_key_new();
    c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKey), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(ctx.entry, @ptrCast(keys));

    show(ctx);
    c.adw_dialog_set_child(f.dialog, f.root);
    _ = c.g_signal_connect_data(f.dialog, "closed", @ptrCast(&render_kick.onDialogClosed), @ptrCast(parent), null, c.G_CONNECT_DEFAULT);
    c.adw_dialog_present(f.dialog, parent);
    render_kick.dialogPresented(parent);
    _ = c.gtk_widget_grab_focus(ctx.entry);
    // See the palette: what is typed before the dialog shows gets here.
    c.gtk_widget_realize(ctx.entry);
    c.adw_dialog_set_focus(f.dialog, ctx.entry);

    if (root.len > 0) startListing(view, root);
}

/// Rows for reading: `navigation-sidebar` alone has them for a finger.
pub fn makeDense(list: *c.GtkWidget) void {
    c.gtk_widget_add_css_class(list, "navigation-sidebar");
    c.gtk_widget_add_css_class(list, "sketerm-quick-open");
    cssutil.install("quickopen", list, ".sketerm-quick-open > row { min-height: 0; padding: 3px 8px; }");
}

/// The project of the document in front became known while the dialog
/// lists its folder.
pub fn onProject(view: *EditorView) void {
    const ctx = view.quick.dialog orelse return;
    var root_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const root = folderFor(view, &root_buf) orelse return;
    if (std.mem.eql(u8, ctx.list.root, root)) return;
    view.quick.forget();
    ctx.complete = false;
    relist(view, ctx, root, "") catch return;
    startListing(view, root);
}

fn freeCtx(user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Ctx, user);
    if (ctx.editor()) |view| {
        if (view.quick.dialog == ctx) view.quick.dialog = null;
    }
    if (ctx.enter_timer != 0) _ = c.g_source_remove(ctx.enter_timer);
    ctx.fence.unref();
    ctx.list.deinit();
    ctx.allocator.destroy(ctx);
}

// ---- the list --------------------------------------------------------

/// Rank for what is typed and show it, with the row Enter acts on in
/// view.
fn show(ctx: *Ctx) void {
    var kept_buf: [4096]u8 = undefined;
    const kept: ?Kept = if (ctx.moved) keep(ctx, &kept_buf) else null;
    const q = ctx.query();
    // Out of memory lists nothing, and the next letter tries again.
    ctx.list.rank(q.text) catch {};
    var at = ctx.list.firstChoice(q.text.len > 0 or q.line != null);
    if (kept) |k| {
        if (k.find(&ctx.list)) |i| at = i;
    }
    fill(ctx, @min(ctx.list.hits.items.len, MAX_SHOWN));
    // From the top, so that the row above the chosen one shows too.
    if (ctx.shown > 0) c.gtk_list_view_scroll_to(@ptrCast(ctx.view), 0, c.GTK_LIST_SCROLL_NONE, null);
    select(ctx, at);
    setCaption(ctx);
}

/// A row by what it stands for: rows move when files are added.
const Kept = struct {
    open_id: u64,
    path: []const u8,

    fn find(self: Kept, list: *const quickopen.List) ?usize {
        for (list.hits.items, 0..) |h, i| {
            const r = &list.rows.items[h.row];
            if (r.open_id == self.open_id and std.mem.eql(u8, list.pathOf(r), self.path)) return i;
        }
        return null;
    }
};

fn keep(ctx: *Ctx, buf: []u8) ?Kept {
    const r = rowAt(ctx, selected(ctx) orelse return null) orelse return null;
    const path = ctx.list.pathOf(r);
    if (path.len > buf.len) return null;
    @memcpy(buf[0..path.len], path);
    return .{ .open_id = r.open_id, .path = buf[0..path.len] };
}

/// Give the list view `n` new rows. They are all new, because it asks
/// again only for rows that are.
fn fill(ctx: *Ctx, n: usize) void {
    var blank: [MAX_SHOWN + 1]?[*:0]const u8 = undefined;
    @memset(blank[0..n], "");
    blank[n] = null;
    c.gtk_string_list_splice(ctx.strings, 0, @intCast(ctx.shown), @ptrCast(&blank));
    ctx.shown = n;
}

fn select(ctx: *Ctx, at: usize) void {
    if (at >= ctx.shown) return;
    c.gtk_single_selection_set_selected(ctx.selection, @intCast(at));
    // A list without a size yet would scroll the row to its very top.
    if (c.gtk_widget_get_height(ctx.view) == 0) return;
    c.gtk_list_view_scroll_to(@ptrCast(ctx.view), @intCast(at), c.GTK_LIST_SCROLL_NONE, null);
}

fn selected(ctx: *Ctx) ?usize {
    const at = c.gtk_single_selection_get_selected(ctx.selection);
    return if (at < ctx.shown) at else null;
}

fn rowAt(ctx: *Ctx, at: usize) ?*const quickopen.Row {
    if (at >= ctx.list.hits.items.len) return null;
    return &ctx.list.rows.items[ctx.list.hits.items[at].row];
}

fn setCaption(ctx: *Ctx) void {
    var home_buf: [4096]u8 = undefined;
    const loc = paths.parseSpec(ctx.list.root);
    const where = shortFolder(loc.host, if (loc.host == null) loc.path else ctx.list.root, &home_buf);
    var buf: [5000:0]u8 = undefined;
    const beside = if (ctx.beside) "   \u{b7}   Ctrl+Enter opens in the other half" else "";
    const text = if (ctx.list.hits.items.len == 0 and ctx.complete)
        std.fmt.bufPrintSentinel(&buf, "Nothing matches", .{}, 0)
    else if (ctx.list.root.len == 0)
        std.fmt.bufPrintSentinel(&buf, "Open documents{s}", .{beside}, 0)
    else if (ctx.failed)
        std.fmt.bufPrintSentinel(&buf, "The files of {s} cannot be read", .{where}, 0)
    else if (!ctx.complete)
        std.fmt.bufPrintSentinel(&buf, "Reading {s}\u{2026}", .{where}, 0)
    else if (ctx.list.truncated)
        std.fmt.bufPrintSentinel(&buf, "The first {d} files of {s}{s}", .{ ctx.list.fileCount(), where, beside }, 0)
    else
        std.fmt.bufPrintSentinel(&buf, "Files of {s}{s}", .{ where, beside }, 0);
    c.gtk_label_set_text(ctx.caption, (text catch return).ptr);
}

fn shortFolder(host: ?[]const u8, folder: []const u8, buf: []u8) []const u8 {
    if (host != null) return folder;
    const home = c.getenv("HOME") orelse return folder;
    return pathz.abbreviateHome(folder, std.mem.span(home), buf);
}

// ---- rows ------------------------------------------------------------

fn onSetup(_: *c.GtkSignalListItemFactory, item: *c.GtkListItem, user: ?*anyopaque) callconv(.c) void {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    c.gtk_box_append(@ptrCast(row), c.gtk_image_new());
    const name = c.gtk_label_new("");
    c.gtk_widget_add_css_class(name, "heading");
    c.gtk_label_set_ellipsize(@ptrCast(name), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_box_append(@ptrCast(row), name);
    const folder = c.gtk_label_new("");
    c.gtk_widget_add_css_class(folder, "dim-label");
    c.gtk_label_set_xalign(@ptrCast(folder), 0);
    c.gtk_widget_set_hexpand(folder, 1);
    // It asks for one letter and is given what the name leaves.
    c.gtk_label_set_max_width_chars(@ptrCast(folder), 1);
    c.gtk_label_set_ellipsize(@ptrCast(folder), c.PANGO_ELLIPSIZE_START);
    c.gtk_box_append(@ptrCast(row), folder);
    const mark = c.gtk_label_new("");
    c.gtk_widget_add_css_class(mark, "dim-label");
    c.gtk_widget_add_css_class(mark, "caption");
    c.gtk_box_append(@ptrCast(row), mark);
    c.gtk_list_item_set_child(item, row);

    // A click opens. The list view's own single click also selects what
    // the pointer merely lies on, and Enter would act on that.
    const click = c.gtk_gesture_click_new();
    c.g_object_set_data(@ptrCast(@alignCast(click)), "item", @ptrCast(item));
    _ = c.g_signal_connect_data(click, "released", @ptrCast(&onRowClicked), user, null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(row, @ptrCast(click));
}

fn onBind(_: *c.GtkSignalListItemFactory, item: *c.GtkListItem, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Ctx, user);
    const r = rowAt(ctx, c.gtk_list_item_get_position(item)) orelse return;
    const icon = c.gtk_widget_get_first_child(c.gtk_list_item_get_child(item)).?;
    const name = c.gtk_widget_get_next_sibling(icon).?;
    const folder = c.gtk_widget_get_next_sibling(name).?;
    const mark = c.gtk_widget_get_next_sibling(folder).?;

    var buf: [4400:0]u8 = undefined;
    setText(name, ctx.list.nameOf(r), &buf);
    // The name was just made into a string of its own.
    if (c.g_content_type_guess(c.gtk_label_get_text(@ptrCast(name)), null, 0, null)) |ctype| {
        defer c.g_free(ctype);
        if (c.g_content_type_get_icon(ctype)) |gicon| {
            defer c.g_object_unref(gicon);
            iconload.setImageGicon(icon, ctx.view, @ptrCast(gicon), ICON_PX);
        }
    }
    var dir_buf: [4200]u8 = undefined;
    var home_buf: [4200]u8 = undefined;
    const dir = ctx.list.folderOf(r, &dir_buf);
    const host = if (r.below_root) paths.parseSpec(ctx.list.root).host else null;
    setText(folder, shortFolder(host, dir, &home_buf), &buf);
    setText(mark, if (!r.has_file) "Not saved" else if (r.modified) "Modified" else if (r.open_id != 0) "Open" else "", &buf);
}

fn setText(label: *c.GtkWidget, text: []const u8, buf: *[4400:0]u8) void {
    const n = @min(text.len, buf.len - 1);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    c.gtk_label_set_text(@ptrCast(label), buf);
}

fn onRowClicked(click: *c.GtkGestureClick, _: c_int, _: f64, _: f64, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Ctx, user);
    const item: *c.GtkListItem = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(@alignCast(click)), "item") orelse return));
    const mods = c.gtk_event_controller_get_current_event_state(@ptrCast(click));
    act(ctx, c.gtk_list_item_get_position(item), mods & c.GDK_CONTROL_MASK != 0);
}

// ---- keys ------------------------------------------------------------

fn onTyped(_: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Ctx, user);
    ctx.moved = false;
    dropEnter(ctx);
    show(ctx);
}

fn onKey(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, state: c.GdkModifierType, user: ?*anyopaque) callconv(.c) c.gboolean {
    const ctx = cast.userData(Ctx, user);
    const ctrl = state & c.GDK_CONTROL_MASK != 0;
    switch (keyval) {
        c.GDK_KEY_Up, c.GDK_KEY_KP_Up => move(ctx, -1),
        c.GDK_KEY_Down, c.GDK_KEY_KP_Down => move(ctx, 1),
        c.GDK_KEY_Page_Up => move(ctx, -PAGE_ROWS),
        c.GDK_KEY_Page_Down => move(ctx, PAGE_ROWS),
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => enter(ctx, ctrl),
        c.GDK_KEY_Escape => close(ctx),
        else => {
            // The key that opened it, pressed again, takes the next row.
            const again = if (ctx.editor()) |view| view.matchEdBinding(keyval, c.gdk_keyval_to_lower(keyval), state & input.SIGNIFICANT_MODS) else null;
            if (again != .quick_open) return @intFromBool(listdialog.typeEarly(ctx.entry, keyval, state));
            move(ctx, 1);
        },
    }
    return 1;
}

fn move(ctx: *Ctx, by: i32) void {
    if (ctx.shown == 0) return;
    const cur: i32 = if (selected(ctx)) |at| @intCast(at) else -1;
    ctx.moved = true;
    select(ctx, @intCast(std.math.clamp(cur + by, 0, @as(i32, @intCast(ctx.shown)) - 1)));
}

fn enter(ctx: *Ctx, beside: bool) void {
    const left = ENTER_WAIT_MS - (clock.nowMs() - ctx.opened_ms);
    const waits = !ctx.complete and !ctx.moved and ctx.query().text.len > 0 and (left > 0 or ctx.shown == 0);
    if (!waits) return if (selected(ctx)) |at| act(ctx, at, beside);
    ctx.enter_waits = true;
    ctx.enter_beside = beside;
    // With nothing in the list there is nothing to wait less long for.
    if (ctx.shown > 0 and ctx.enter_timer == 0)
        ctx.enter_timer = c.g_timeout_add(@intCast(left), @ptrCast(&onEnterWaited), @ptrCast(ctx));
}

fn dropEnter(ctx: *Ctx) void {
    ctx.enter_waits = false;
    if (ctx.enter_timer == 0) return;
    _ = c.g_source_remove(ctx.enter_timer);
    ctx.enter_timer = 0;
}

fn onEnterWaited(user: ?*anyopaque) callconv(.c) c.gboolean {
    const ctx = cast.userData(Ctx, user);
    ctx.enter_timer = 0;
    ctx.enter_waits = false;
    if (selected(ctx)) |at| act(ctx, at, ctx.enter_beside);
    return 0;
}

// ---- opening what was chosen -----------------------------------------

/// Close the dialog. `ctx` may be gone after this.
fn close(ctx: *Ctx) void {
    // The next Ctrl+P must not find a dialog that is only fading out.
    if (ctx.editor()) |view| view.quick.dialog = null;
    c.adw_dialog_force_close(ctx.dialog);
}

fn act(ctx: *Ctx, at: usize, beside: bool) void {
    const view = ctx.editor() orelse return close(ctx);
    const r = rowAt(ctx, at) orelse return;
    const q = ctx.query();
    const id = r.open_id;
    var spec_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const file = if (id == 0) (ctx.list.specOf(r, &spec_buf) orelse return) else "";
    const place: ?ev.Place = if (q.line) |line| .{
        .at = .{ .line = std.math.cast(u32, line -| 1) orelse 0, .character = std.math.cast(u32, q.col - 1) orelse 0 },
        .enc = .utf8,
    } else null;
    close(ctx);

    if (id != 0) {
        var views: [ev.MAX_PEERS]*EditorView = undefined;
        for (viewsOf(view, &views)) |v| {
            const tab = v.findTabById(id) orelse continue;
            if (beside and tab.file.spec != null) {
                if (view.peers) |p| return p.open_beside(p.ctx, view, tab.file.spec.?, place);
            }
            v.showTab(tab);
            if (place) |p| {
                if (tab.file.loading) tab.want_pos = p else v.applyWantPos(tab, p);
            }
            return v.focusFace();
        }
        return;
    }
    if (beside) {
        if (view.peers) |p| return p.open_beside(p.ctx, view, file, place);
    }
    if (place) |p| view.openSpecAt(file, p) else view.openSpec(file, null);
    view.focusFace();
}

// ---- reading the names -----------------------------------------------

const Job = struct {
    fence: *Fence,
    gen: u64,
    host: []u8,
    root: []u8,
    /// The document the picker opened over, below `root`; empty when it
    /// is not there.
    doc: []u8,
    seen_doc: bool = false,
    text: std.ArrayList(u8) = .empty,
    last_ms: i64 = 0,

    fn destroy(self: *Job) void {
        wa.free(self.host);
        wa.free(self.root);
        wa.free(self.doc);
        self.text.deinit(wa);
        self.fence.unref();
        wa.destroy(self);
    }

    /// Hand over what has been read. The last one says how it ended.
    fn post(self: *Job, end: ?Batch.End) void {
        const b = wa.create(Batch) catch return;
        self.fence.ref();
        b.* = .{ .fence = self.fence, .gen = self.gen, .text = self.text, .end = end };
        self.text = .empty;
        _ = c.g_idle_add(@ptrCast(&onBatch), @ptrCast(b));
    }

    fn take(self: *Job, lines: []const u8) error{OutOfMemory}!void {
        self.seen_doc = self.seen_doc or hasLine(lines, self.doc);
        try self.text.appendSlice(wa, lines);
        const now = clock.nowMs();
        if (now - self.last_ms < HANDOVER_MS) return;
        self.last_ms = now;
        self.post(null);
    }

    /// Only a failure to start is returned: that is where a connection
    /// that went stale in the pool shows.
    fn run(self: *Job, fs: *fsdrive.Fs) !void {
        const job = fs.startTreeFiles(self.root) catch |err| {
            if (editorio.isTransportError(err)) return err;
            return self.runFind(fs);
        };
        while (true) {
            var e = (fs.waitJobEvent(job, JOB_TIMEOUT_MS) catch null) orelse return self.post(.failed);
            defer e.deinit();
            if (std.mem.eql(u8, e.ev, "files")) self.take(e.text) catch return self.post(.failed);
            if (!e.terminal()) continue;
            if (!std.mem.eql(u8, e.ev, "done")) return self.post(.failed);
            self.addNeighbours(fs) catch {};
            return self.post(if (e.truncated) .cut else .whole);
        }
    }

    /// A document in a folder that git ignores: the files beside it are
    /// what somebody working there looks for.
    fn addNeighbours(self: *Job, fs: *fsdrive.Fs) !void {
        if (self.doc.len == 0 or self.seen_doc) return;
        const dir = std.fs.path.dirname(self.doc) orelse return;
        const full = try std.fmt.allocPrint(wa, "{s}/{s}", .{ std.mem.trimEnd(u8, self.root, "/"), dir });
        defer wa.free(full);
        var listing = try fs.list(full);
        defer listing.deinit();
        for (listing.entries) |entry| {
            if (!std.mem.eql(u8, entry.kind, "file") or std.mem.indexOfScalar(u8, entry.name, '\n') != null) continue;
            try self.text.print(wa, "{s}/{s}\n", .{ dir, entry.name });
        }
    }

    fn hasLine(lines: []const u8, line: []const u8) bool {
        if (line.len == 0) return false;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, lines, from, line)) |at| {
            const end = at + line.len;
            if ((at == 0 or lines[at - 1] == '\n') and (end == lines.len or lines[end] == '\n')) return true;
            from = at + 1;
        }
        return false;
    }

    /// The daemon there is older than `tree_files`.
    fn runFind(self: *Job, fs: *fsdrive.Fs) !void {
        const job = try fs.startFind(self.root, "*");
        while (true) {
            var e = (fs.waitJobEvent(job, JOB_TIMEOUT_MS) catch null) orelse return self.post(.failed);
            defer e.deinit();
            if (std.mem.eql(u8, e.ev, "match") and std.mem.eql(u8, e.kind, "file")) {
                if (wanted(self.root, e.path)) |rel| {
                    self.take(rel) catch return self.post(.failed);
                    self.text.append(wa, '\n') catch return self.post(.failed);
                }
            }
            if (!e.terminal()) continue;
            return self.post(if (!std.mem.eql(u8, e.ev, "done")) .failed else if (e.truncated) .cut else .whole);
        }
    }

    fn wanted(root: []const u8, path: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, root)) return null;
        const rel = std.mem.trimStart(u8, path[root.len..], "/");
        if (std.mem.indexOfScalar(u8, rel, '\n') != null) return null;
        var dirs = std.mem.splitScalar(u8, std.fs.path.dirname(rel) orelse return rel, '/');
        while (dirs.next()) |d| {
            if (quickopen.skipsDir(d)) return null;
        }
        return rel;
    }
};

const Batch = struct {
    fence: *Fence,
    gen: u64,
    text: std.ArrayList(u8),
    end: ?End,

    const End = enum { whole, cut, failed };
};

fn startListing(view: *EditorView, root: []const u8) void {
    const loc = paths.parseSpec(root);
    const job = wa.create(Job) catch return;
    const host = wa.dupe(u8, loc.host orelse "") catch return wa.destroy(job);
    const path = wa.dupe(u8, loc.path) catch {
        wa.free(host);
        return wa.destroy(job);
    };
    const doc = wa.dupe(u8, docBelow(view, root)) catch {
        wa.free(host);
        wa.free(path);
        return wa.destroy(job);
    };
    view.next_job_gen += 1;
    view.quick.gen = view.next_job_gen;
    view.quick.coming.clearRetainingCapacity();
    wa.free(view.quick.coming_root);
    view.quick.coming_root = wa.dupe(u8, root) catch &.{};
    view.fence.ref();
    job.* = .{ .fence = view.fence, .gen = view.quick.gen, .host = host, .root = path, .doc = doc };
    const th = c.g_thread_new("sketerm-quick", @ptrCast(&listThread), @ptrCast(job)) orelse return job.destroy();
    c.g_thread_unref(th);
}

fn docBelow(view: *EditorView, root: []const u8) []const u8 {
    const tab = view.active orelse return "";
    return quickopen.belowRoot(root, tab.file.spec orelse return "") orelse "";
}

fn listThread(data: ?*anyopaque) callconv(.c) ?*anyopaque {
    const job = cast.userData(Job, data);
    defer job.destroy();
    editorio.withFs(if (job.host.len == 0) null else job.host, job, Job.run) catch job.post(.failed);
    return null;
}

fn onBatch(user: ?*anyopaque) callconv(.c) c.gboolean {
    const b = cast.userData(Batch, user);
    defer {
        b.text.deinit(wa);
        b.fence.unref();
        wa.destroy(b);
    }
    const view = b.fence.viewIfAlive() orelse return 0;
    if (view.quick.gen != b.gen) return 0;
    take(view, b) catch {
        view.quick.gen = 0;
        view.setStatusText("Not enough memory to list the files.");
    };
    return 0;
}

fn take(view: *EditorView, b: *Batch) !void {
    const state = &view.quick;
    try state.coming.appendSlice(wa, b.text.items);
    const dialog = state.dialog;
    // The first listing shows as it comes; a later one waits until it is
    // whole, behind the one from last time.
    if (dialog) |ctx| if (!ctx.complete) {
        try ctx.list.addFiles(b.text.items);
        if (b.end == null) show(ctx);
    };
    const end = b.end orelse return;
    state.gen = 0;
    defer state.coming.clearRetainingCapacity();

    if (end != .failed) {
        const same = std.mem.eql(u8, state.names.items, state.coming.items);
        std.mem.swap(std.ArrayList(u8), &state.names, &state.coming);
        state.truncated = end == .cut;
        std.mem.swap([]u8, &state.root, &state.coming_root);
        if (dialog) |ctx| {
            if (ctx.complete and !same) try relist(view, ctx, null, state.names.items);
        }
    }
    const ctx = dialog orelse return;
    ctx.failed = end == .failed and ctx.list.fileCount() == 0;
    ctx.list.truncated = ctx.list.truncated or end == .cut;
    ctx.complete = true;
    show(ctx);
    if (ctx.enter_waits) {
        dropEnter(ctx);
        if (selected(ctx)) |at| act(ctx, at, ctx.enter_beside);
    }
}

/// Make the list anew from `names`; `root` null keeps the folder.
fn relist(view: *EditorView, ctx: *Ctx, root: ?[]const u8, names: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = try arena.dupe(u8, root orelse ctx.list.root);
    try ctx.list.reset(folder, try collectOpen(view, arena));
    try ctx.list.addFiles(names);
}

test "editorquick: an older daemon's listing leaves the same folders out" {
    try std.testing.expectEqualStrings("a/b.txt", Job.wanted("/w", "/w/a/b.txt").?);
    try std.testing.expectEqualStrings("x", Job.wanted("/", "/x").?);
    try std.testing.expect(Job.wanted("/w", "/w/.git/config") == null);
    try std.testing.expect(Job.wanted("/w", "/w/a/node_modules/b/c.js") == null);
    try std.testing.expectEqualStrings(".env", Job.wanted("/w", "/w/.env").?);
}

test "editorquick: a document is found by its whole line" {
    try std.testing.expect(Job.hasLine("a/b.c\nb.c\n", "b.c"));
    try std.testing.expect(!Job.hasLine("a/b.c\nb.cc\n", "b.c"));
    try std.testing.expect(!Job.hasLine("a\n", ""));
}
