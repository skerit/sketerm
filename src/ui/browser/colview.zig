//! The GtkColumnView listing (details/compact/miller-right): ONE
//! widget owns the header AND the rows, so their columns cannot
//! disagree — resizing, the expand column, the horizontal scrollbar
//! and the rubber band are all GTK's own, exactly the machinery
//! GNOME Files runs on.
//!
//! The model is a flat GListStore of FbItem GObjects rebuilt by
//! renderList (grouping, tree expansion and filtering resolve into
//! the item list, same as the old row walk). Items own all
//! they hold: a row names its file by path, and a cell that is bound
//! asks the tab's directories for the entry of it (`listedRow`).
//!
//! Cells are recycled: factories build the widget tree once (setup)
//! and re-point it per item (bind). Every cell root carries qdata
//! "sketerm-item" (*ItemData, bind-scoped) and "sketerm-cellobj"
//! (the GtkColumnViewCell, for positions), which is what the pick
//! based hit-testing (context menu, sticky click, drops) climbs to.

const std = @import("std");
const c = @import("../../c.zig").c;
const browser_model = @import("../../filebrowser/model.zig");
const colkeys = @import("../../filebrowser/colkeys.zig");
const fileicon = @import("../../filebrowser/fileicon.zig");
const grouping = @import("../../filebrowser/grouping.zig");
const gitstatus = @import("../../filebrowser/gitstatus.zig");
const iconload = @import("../iconload.zig");
const dnd = @import("dnd.zig");
const cssutil = @import("../cssutil.zig");
const profile = @import("../../util/profile.zig");
const render_mod = @import("render.zig");
const colfit = @import("../../filebrowser/colfit.zig");
const selection = @import("selection.zig");
const views = @import("views.zig");
const winlayout = @import("../winlayout.zig");

const BTab = @import("types.zig").BTab;
const BrowserView = @import("view.zig").BrowserView;
const Dir = @import("types.zig").Dir;
const Entry = @import("types.zig").Entry;
const ColumnRef = render_mod.ColumnRef;
const copyZ = @import("../../filebrowser/format.zig").copyZ;
const copyZN = @import("../../filebrowser/format.zig").copyZN;
const isPreviewMediaName = @import("../../filebrowser/paths.zig").isPreviewMediaName;
const tagColorHex = @import("../../filebrowser/format.zig").tagColorHex;
const cast = @import("../../util/cast.zig");

/// Width of the expander stand-in on rows that cannot expand.
pub const EXPANDER_PX = 16;

// ── the item GObject ─────────────────────────────────────────────

/// The Zig-side payload of one FbItem. Owned by the item; freed in
/// its GObject finalize.
pub const ItemData = struct {
    allocator: std.mem.Allocator,
    tab: *BTab,
    kind: enum { entry, group },
    /// Full path (owned). Empty for group headers.
    path: []u8 = &.{},
    /// Where the listing has its entry, as a guess: news and another order
    /// move it before the next render. `GONE` when it has none any more.
    at: usize = 0,
    depth: u16 = 0,
    is_dir: bool = false,
    /// Zebra parity by ENTRY index (group headers reset it), so the
    /// stripes stay in phase across grouped listings.
    alt: bool = false,
    group_id: u64 = 0,
    group_label: [96:0]u8 = undefined,
    group_count: usize = 0,
};

const GONE = std.math.maxInt(usize);

const FbItem = extern struct {
    parent: c.GObject,
    data: ?*ItemData,
};

const FbItemClass = extern struct {
    parent_class: c.GObjectClass,
};

var fb_item_type: c.GType = 0;
var fb_parent_class: ?*c.GObjectClass = null;

fn itemClassInit(class: c.gpointer, _: c.gpointer) callconv(.c) void {
    fb_parent_class = @ptrCast(@alignCast(c.g_type_class_peek_parent(class)));
    const oc: *c.GObjectClass = @ptrCast(@alignCast(class));
    oc.finalize = itemFinalize;
}

fn itemFinalize(obj: [*c]c.GObject) callconv(.c) void {
    const it: *FbItem = @ptrCast(@alignCast(obj));
    if (it.data) |d| {
        if (d.path.len > 0) d.allocator.free(d.path);
        d.allocator.destroy(d);
        it.data = null;
    }
    if (fb_parent_class.?.finalize) |f| f(obj);
}

fn itemType() c.GType {
    if (fb_item_type == 0) {
        fb_item_type = c.g_type_register_static_simple(
            c.G_TYPE_OBJECT,
            "SkFbItem",
            @sizeOf(FbItemClass),
            @ptrCast(&itemClassInit),
            @sizeOf(FbItem),
            null,
            0,
        );
    }
    return fb_item_type;
}

fn newItem(data: *ItemData) ?*c.GObject {
    const obj: ?*c.GObject = @ptrCast(@alignCast(c.g_object_new(itemType(), null)));
    if (obj) |o| {
        const it: *FbItem = @ptrCast(@alignCast(o));
        it.data = data;
    }
    return obj;
}

fn itemPayload(obj: ?*anyopaque) ?*ItemData {
    const o = obj orelse return null;
    const it: *FbItem = @ptrCast(@alignCast(o));
    return it.data;
}

// ── model access helpers ─────────────────────────────────────────

pub fn itemCount(tab: *BTab) c.guint {
    return c.g_list_model_get_n_items(@ptrCast(@alignCast(tab.store)));
}

/// Borrowed payload of the item at `pos` (the item ref is dropped
/// before returning; the store keeps it alive).
pub fn itemDataAt(tab: *BTab, pos: c.guint) ?*ItemData {
    const obj = c.g_list_model_get_item(@ptrCast(@alignCast(tab.store)), pos) orelse return null;
    defer c.g_object_unref(obj);
    return itemPayload(obj);
}

/// Position of the entry item whose path equals `path`.
pub fn positionForPath(tab: *BTab, path: []const u8) ?c.guint {
    const n = itemCount(tab);
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const d = itemDataAt(tab, i) orelse continue;
        if (d.kind != .entry) continue;
        if (std.mem.eql(u8, d.path, path)) return i;
    }
    return null;
}

/// What `refreshEntryRow` does for one entry: resplice its row (the
/// payload is that row's position), decline a row the model still
/// holds, or find no row for it at all.
pub const RowRefresh = union(enum) {
    resplices: c.guint,
    stale,
    absent,
};

/// The single home of `refreshEntryRow`'s guards, exported because the
/// caller has to compensate for a declined refresh: a `stale` row keeps
/// its old cells through the next renderList (identity did not move, so
/// the windowed splice REUSES it) unless the caller names the value as
/// changed, while `absent` needs nothing. Mirroring these three
/// conditions at a call site is how the fourth one gets missed.
/// The two cheap guards answer first: the scan below is O(model) and
/// must not run for a decision that does not depend on it.
pub fn rowRefreshFor(self: *BrowserView, tab: *BTab, dir: *Dir, at: usize) RowRefresh {
    // Nothing renders again, and the model must not be read past the
    // widget teardown fence.
    if (self.widgets_dead) return .absent;
    // The icons view renders from the entries, not from this model, and
    // a full rebuild is already on its way, or waits for a rename: all
    // leave a held row exactly as it is. Reported as `stale` without looking for the row
    // -- naming an absent path as changed costs a lookup miss at the
    // next splice, while missing a held one shows a stale cell.
    if (tab.view_mode == .icons or self.listing_render_src != 0) return .stale;
    if (@import("ops.zig").renameHoldsRender(self, tab)) return .stale;
    var buf: [4096]u8 = undefined;
    const path = dir.fullPath(dir.entries.items[at], &buf) orelse return .absent;
    return .{ .resplices = positionForPath(tab, path) orelse return .absent };
}

/// Rebind ONE live row after an in-place entry update (the async
/// child count): a fresh item is spliced over the old position, so
/// only that row's cells rebind — the rest of the view keeps its
/// hover, selection and scroll untouched, which a full renderList
/// cannot promise. `pos` is `rowRefreshFor`'s `resplices` position:
/// only a row it named may be spliced.
pub fn refreshEntryRow(self: *BrowserView, tab: *BTab, pos: c.guint, dir: *Dir, at: usize) void {
    const old = itemDataAt(tab, pos) orelse return;
    const d = self.allocator.create(ItemData) catch return;
    d.* = .{
        .allocator = self.allocator,
        .tab = tab,
        .kind = .entry,
        .path = self.allocator.dupe(u8, old.path) catch {
            self.allocator.destroy(d);
            return;
        },
        .at = at,
        .depth = old.depth,
        .is_dir = dir.entries.items[at].tdir,
        .alt = old.alt,
    };
    const obj = newItem(d) orelse {
        self.allocator.free(d.path);
        self.allocator.destroy(d);
        return;
    };
    const was_selected = c.gtk_selection_model_is_selected(selModel(tab), pos) != 0;
    // `rendering` fences the selection-changed handler exactly like
    // renderList's splice: the swap must not rewrite tab.selected.
    tab.rendering = true;
    defer tab.rendering = false;
    const focus_keep = FocusKeep.capture(tab, pos, pos + 1);
    var items = [_]?*anyopaque{@ptrCast(obj)};
    c.g_list_store_splice(tab.store, pos, 1, &items, 1);
    c.g_object_unref(@as(?*anyopaque, @ptrCast(obj)));
    if (was_selected) _ = c.gtk_selection_model_select_item(selModel(tab), pos, 0);
    if (focus_keep) |*k| k.restore(tab);
}

fn selModel(tab: *BTab) *c.GtkSelectionModel {
    return @ptrCast(@alignCast(tab.selmodel));
}

pub fn unselectAll(tab: *BTab) void {
    _ = c.gtk_selection_model_unselect_all(selModel(tab));
}

pub fn countSelected(tab: *BTab) usize {
    const bs = c.gtk_selection_model_get_selection(selModel(tab));
    defer c.gtk_bitset_unref(bs);
    return @intCast(c.gtk_bitset_get_size(bs));
}

/// Select exactly the positions in `want` (every other position is
/// deselected). Takes ownership of nothing; caller unrefs.
pub fn setExactSelection(tab: *BTab, want: *c.GtkBitset) void {
    setSelection(tab, want);
}

fn setSelection(tab: *BTab, want: *c.GtkBitset) void {
    const mask = c.gtk_bitset_new_empty() orelse return;
    defer c.gtk_bitset_unref(mask);
    c.gtk_bitset_add_range(mask, 0, itemCount(tab));
    _ = c.gtk_selection_model_set_selection(selModel(tab), want, mask);
}

/// Focus (and optionally exclusively select) the row at `pos`.
pub fn focusRow(tab: *BTab, pos: c.guint, select: bool) void {
    if (select) _ = c.gtk_selection_model_select_item(selModel(tab), pos, 1);
    c.gtk_column_view_scroll_to(tab.colview, pos, null, c.GTK_LIST_SCROLL_FOCUS, null);
}

// ── pick-based hit testing ───────────────────────────────────────

/// Climb from a (deep) picked widget to the nearest cell root that
/// carries an item.
fn findItemWidget(w0: ?*c.GtkWidget) ?*c.GtkWidget {
    var w = w0;
    while (w) |x| : (w = c.gtk_widget_get_parent(x)) {
        if (c.g_object_get_data(@ptrCast(@alignCast(x)), "sketerm-item") != null) return x;
    }
    return null;
}

/// GtkColumnView wraps each application cell child in a cell widget
/// and then a row widget. Tagging that row makes its padding hit-test
/// as the same item instead of false empty space.
fn rowWidget(cell_child: *c.GtkWidget) ?*c.GtkWidget {
    const cell = c.gtk_widget_get_parent(cell_child) orelse return null;
    return c.gtk_widget_get_parent(cell);
}

/// The ROW widget (the listview's direct child) holding a tagged
/// cell root or row: what a whole-row highlight class goes on.
fn rowOf(tagged: *c.GtkWidget) ?*c.GtkWidget {
    var w = tagged;
    while (c.gtk_widget_get_parent(w)) |parent| : (w = parent) {
        const tn = std.mem.span(c.g_type_name_from_instance(@ptrCast(@alignCast(parent))));
        if (std.mem.eql(u8, tn, "GtkListView")) return w;
    }
    return null;
}

/// The GtkListView inside the column view, which holds the rows and draws the rubber band.
pub fn rowsWidget(tab: *BTab) ?*c.GtkWidget {
    var child = c.gtk_widget_get_first_child(@ptrCast(@alignCast(tab.colview)));
    while (child) |w| : (child = c.gtk_widget_get_next_sibling(w)) {
        if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(w)), c.gtk_list_view_get_type()) != 0) return w;
    }
    return null;
}

/// A pending rubber band can cover the destination until GTK finishes the drop.
fn pickItemRoot(tab: *BTab, x: f64, y: f64) ?*c.GtkWidget {
    const view: *c.GtkWidget = @ptrCast(@alignCast(tab.colview));
    const hit = c.gtk_widget_pick(view, x, y, c.GTK_PICK_DEFAULT) orelse return null;
    if (findItemWidget(hit)) |root| return root;
    if (!std.mem.eql(u8, std.mem.span(c.gtk_widget_get_css_name(hit)), "rubberband")) return null;

    var rows = boundRows(tab);
    while (rows.next()) |br| {
        var b: c.graphene_rect_t = undefined;
        if (c.gtk_widget_get_mapped(br.row) == 0 or c.gtk_widget_compute_bounds(br.row, view, &b) == 0) continue;
        if (x >= b.origin.x and x < b.origin.x + b.size.width and
            y >= b.origin.y and y < b.origin.y + b.size.height) return br.root;
    }
    return null;
}

/// dnd.HoverFn for the column view: the folder row a drop at (x, y)
/// would land in, null for a file row or empty space (the tab root).
pub fn dropHoverWidget(tab: *BTab, x: f64, y: f64) ?*c.GtkWidget {
    const root = pickItemRoot(tab, x, y) orelse return null;
    const data: *ItemData = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-item") orelse return null));
    if (data.kind != .entry or !data.is_dir) return null;
    return rowOf(root);
}

pub const Picked = struct { data: *ItemData, pos: c.guint };

/// The item under (x, y) in columnview coords, with its CURRENT
/// position (read live from the cell, so it survives model shifts).
pub fn pickItem(tab: *BTab, x: f64, y: f64) ?Picked {
    const root = pickItemRoot(tab, x, y) orelse return null;
    const data: *ItemData = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-item") orelse return null));
    const cellobj = c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-cellobj") orelse return null;
    const pos = c.gtk_column_view_cell_get_position(@ptrCast(@alignCast(cellobj)));
    if (pos == c.GTK_INVALID_LIST_POSITION) return null;
    return .{ .data = data, .pos = pos };
}

/// True when (x, y) lands on the column header strip (a
/// GtkColumnViewTitle or anything inside one).
pub fn pickIsHeader(tab: *BTab, x: f64, y: f64) bool {
    var w = c.gtk_widget_pick(@ptrCast(@alignCast(tab.colview)), x, y, c.GTK_PICK_DEFAULT);
    while (w) |x2| : (w = c.gtk_widget_get_parent(x2)) {
        const tn = std.mem.span(c.g_type_name_from_instance(@ptrCast(@alignCast(x2))));
        if (std.mem.eql(u8, tn, "GtkColumnViewTitle")) return true;
        if (x2 == @as(*c.GtkWidget, @ptrCast(@alignCast(tab.colview)))) break;
    }
    return false;
}

/// True when (x, y) lands on a row's tree chevron.
pub fn pickIsExpander(tab: *BTab, x: f64, y: f64) bool {
    var w = c.gtk_widget_pick(@ptrCast(@alignCast(tab.colview)), x, y, c.GTK_PICK_DEFAULT);
    while (w) |x2| : (w = c.gtk_widget_get_parent(x2)) {
        if (c.gtk_widget_has_css_class(x2, "sketerm-fb-expander") != 0) return true;
        if (c.g_object_get_data(@ptrCast(@alignCast(x2)), "sketerm-namecell") != null) break;
    }
    return false;
}

/// Payload + position of the row holding keyboard focus, resolved
/// through the focus chain (columnview → listview → row widget →
/// first cell).
pub fn focusedItem(tab: *BTab) ?Picked {
    var w = c.gtk_widget_get_focus_child(@ptrCast(@alignCast(tab.colview))) orelse return null;
    while (c.gtk_widget_get_focus_child(w)) |inner| w = inner;
    // `w` is (usually) the row widget; its children are the cell
    // wrappers whose child is our tagged root.
    if (findPickedIn(w, 3)) |p| return p;
    return null;
}

fn findPickedIn(w: *c.GtkWidget, depth: u32) ?Picked {
    if (c.g_object_get_data(@ptrCast(@alignCast(w)), "sketerm-item")) |d| {
        const cellobj = c.g_object_get_data(@ptrCast(@alignCast(w)), "sketerm-cellobj") orelse return null;
        const pos = c.gtk_column_view_cell_get_position(@ptrCast(@alignCast(cellobj)));
        if (pos == c.GTK_INVALID_LIST_POSITION) return null;
        return .{ .data = @ptrCast(@alignCast(d)), .pos = pos };
    }
    if (depth == 0) return null;
    var child = c.gtk_widget_get_first_child(w);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (findPickedIn(ch, depth - 1)) |p| return p;
    }
    return null;
}

// ── construction ─────────────────────────────────────────────────

/// Per-column signal context (factories, width persistence, header
/// clicks). Freed with the owning signal connection.
const ColCtx = struct {
    allocator: std.mem.Allocator,
    tab: *BTab,
    ref: ColumnRef,

    fn free(user: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(ColCtx, user);
        ctx.allocator.destroy(ctx);
    }
};

/// Build the tab's column view, model and controllers. Returns the
/// widget to parent into the tab's scroller.
pub fn installColumnView(self: *BrowserView, tab: *BTab) *c.GtkWidget {
    const store = c.g_list_store_new(itemType());
    const sel = c.gtk_multi_selection_new(@ptrCast(@alignCast(store)));
    const cv = c.gtk_column_view_new(@ptrCast(@alignCast(sel)));
    tab.store = @ptrCast(@alignCast(store));
    tab.selmodel = @ptrCast(@alignCast(sel));
    tab.colview = @ptrCast(@alignCast(cv));

    c.gtk_widget_add_css_class(cv, "sketerm-fb-cv");
    // Nemo's flat look: GTK's data-table density, no separators.
    c.gtk_widget_add_css_class(cv, "data-table");
    c.gtk_column_view_set_show_row_separators(tab.colview, 0);
    c.gtk_column_view_set_show_column_separators(tab.colview, 0);
    c.gtk_column_view_set_single_click_activate(tab.colview, 0);
    c.gtk_column_view_set_reorderable(tab.colview, 0);
    // GTK's own drag-to-select on empty space (and Nemo's click-on-
    // empty-space-deselects falls out of it).
    c.gtk_column_view_set_enable_rubberband(tab.colview, 1);

    // Group headers must not act like rows.
    const rowf = c.gtk_signal_list_item_factory_new();
    _ = c.g_signal_connect_data(rowf, "bind", @ptrCast(&onRowBind), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    c.gtk_column_view_set_row_factory(tab.colview, @ptrCast(@alignCast(rowf)));
    c.g_object_unref(rowf);

    _ = c.g_signal_connect_data(cv, "activate", @ptrCast(&onActivate), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(sel, "selection-changed", @ptrCast(&onSelectionChanged), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);

    // Header clicks change OUR sort state (the model is spliced
    // pre-sorted; GTK only tracks the clicked column and draws the
    // arrows).
    const sorter = c.gtk_column_view_get_sorter(tab.colview);
    tab.sorter = sorter;
    _ = c.g_object_ref(sorter);
    tab.sorter_handler = c.g_signal_connect_data(sorter, "changed", @ptrCast(&onSorterChanged), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);

    // Capture phase: the context menu must claim the press before
    // the view's own gestures, or a right-click inside a
    // multi-selection collapses the selection the menu acts on.
    const rclick = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(rclick), 3);
    c.gtk_event_controller_set_propagation_phase(@ptrCast(rclick), c.GTK_PHASE_CAPTURE);
    _ = c.g_signal_connect_data(rclick, "pressed", @ptrCast(&@import("menu.zig").onRightClick), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(cv, @ptrCast(rclick));

    // Sticky-click toggling, group-header collapse, and the
    // selection keys — capture phase for the same reason.
    self.installSelectionGestures(tab, cv.?, false);

    // A plain CLICK on empty listing space clears the selection,
    // like every file manager. GTK's rubberband only replaces the
    // selection once it becomes a drag; the zero-travel case is ours.
    const empty_click = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(empty_click), 1);
    _ = c.g_signal_connect_data(empty_click, "pressed", @ptrCast(&onEmptyPressed), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(empty_click, "released", @ptrCast(&onEmptyReleased), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(cv, @ptrCast(empty_click));

    // Any part of a row drags its file, the gaps between the cells
    // included, as a drag that begins there draws no rubber band either
    // (selection.zig `onBandBegin`).
    const dsrc = c.gtk_drag_source_new();
    dnd.configureSource(dsrc.?);
    _ = c.g_signal_connect_data(dsrc, "prepare", @ptrCast(&onDragPrepare), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(cv, @ptrCast(dsrc));

    // Middle-click a folder row: open in a new tab.
    const mid = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(mid), c.GDK_BUTTON_MIDDLE);
    _ = c.g_signal_connect_data(mid, "pressed", @ptrCast(&onMiddleClick), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(cv, @ptrCast(mid));

    // Internal DnD target: dropping an entry spec moves/copies into
    // the row's directory (or the tab's).
    const dropt = dnd.newTarget(tab, &dropHoverWidget);
    _ = c.g_signal_connect_data(dropt, "drop", @ptrCast(&@import("ops.zig").onListDrop), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    c.gtk_widget_add_controller(cv, @ptrCast(dropt));

    return cv.?;
}

fn onRowBind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, user: ?*anyopaque) callconv(.c) void {
    _ = user;
    const row: *c.GtkColumnViewRow = @ptrCast(@alignCast(obj));
    const data = itemPayload(c.gtk_column_view_row_get_item(row)) orelse return;
    const is_entry = data.kind == .entry;
    c.gtk_column_view_row_set_selectable(row, @intFromBool(is_entry));
    c.gtk_column_view_row_set_activatable(row, @intFromBool(is_entry));
}

fn onEmptyPressed(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const tab = cast.userData(BTab, user);
    if (pickItem(tab, x, y) != null or pickIsHeader(tab, x, y)) {
        tab.empty_press = null;
        return;
    }
    tab.empty_press = .{ .x = x, .y = y };
}

fn onEmptyReleased(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const tab = cast.userData(BTab, user);
    const press = tab.empty_press orelse return;
    tab.empty_press = null;
    // A release that travelled is a rubber band (GTK's), not a click.
    if (@abs(x - press.x) > 2 or @abs(y - press.y) > 2) return;
    if (pickItem(tab, x, y) != null) return;
    if (pickIsHeader(tab, x, y)) return;
    unselectAll(tab);
}

fn onMiddleClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
    const tab = cast.userData(BTab, user);
    const p = pickItem(tab, x, y) orelse return;
    if (p.data.kind != .entry or !p.data.is_dir) return;
    @import("tabs.zig").openInNewTab(tab, p.data.path);
}

fn onActivate(_: *c.GtkColumnView, pos: c.guint, user: ?*anyopaque) callconv(.c) void {
    const tab = cast.userData(BTab, user);
    const d = itemDataAt(tab, pos) orelse return;
    if (d.kind != .entry) return;
    render_mod.activatePath(tab, d.path, d.is_dir);
}

fn onSelectionChanged(_: *c.GtkSelectionModel, _: c.guint, _: c.guint, user: ?*anyopaque) callconv(.c) void {
    const tab = cast.userData(BTab, user);
    if (tab.rendering) return;
    syncSelectedMirror(tab);
    tab.view.updatePreview();
}

/// Rebuild `tab.selected` (the path mirror every verb reads) from
/// the GTK selection.
pub fn syncSelectedMirror(tab: *BTab) void {
    const a = tab.view.allocator;
    tab.selected.clear(a);
    const bs = c.gtk_selection_model_get_selection(selModel(tab));
    defer c.gtk_bitset_unref(bs);
    var iter: c.GtkBitsetIter = undefined;
    var pos: c.guint = 0;
    if (c.gtk_bitset_iter_init_first(&iter, bs, &pos) == 0) return;
    while (true) {
        if (itemDataAt(tab, pos)) |d| {
            if (d.kind == .entry) _ = tab.selected.add(a, d.path);
        }
        if (c.gtk_bitset_iter_next(&iter, &pos) == 0) break;
    }
}

// ── columns ──────────────────────────────────────────────────────

/// Encoding of a ColumnRef as qdata on its GtkColumnViewColumn.
fn colRefCode(ref: ColumnRef) usize {
    return switch (ref) {
        .name => 1,
        .fixed => |col| 2 + @as(usize, @intFromEnum(col)),
        .attr => |i| 1000 + i,
    };
}

fn colRefFromCode(code: usize) ?ColumnRef {
    if (code == 1) return .name;
    if (code >= 1000) return .{ .attr = code - 1000 };
    if (code >= 2) {
        const v = code - 2;
        if (v <= @intFromEnum(browser_model.Column.target))
            return .{ .fixed = @enumFromInt(v) };
    }
    return null;
}

/// The desired column set, as a comparable signature.
fn columnSignature(tab: *BTab) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(if (tab.view_mode == .details) "d" else "c");
    for (std.enums.values(browser_model.Column)) |col| {
        if (tab.columns.contains(col)) h.update(col.title()[0..std.mem.len(col.title())]);
    }
    for (tab.attr_columns.items) |name| {
        h.update(name);
        h.update("|");
    }
    return h.final();
}

/// A sorter that never sorts: the model is spliced pre-sorted; the
/// sorter exists so GTK makes the header clickable and draws the
/// direction arrow.
fn dummyCompare(_: c.gconstpointer, _: c.gconstpointer, _: c.gpointer) callconv(.c) c_int {
    return 0;
}

fn appendColumn(self: *BrowserView, tab: *BTab, title: [*:0]const u8, ref: ColumnRef) void {
    const setup_ctx = self.allocator.create(ColCtx) catch return;
    setup_ctx.* = .{ .allocator = self.allocator, .tab = tab, .ref = ref };
    const factory = c.gtk_signal_list_item_factory_new();
    if (ref == .name) {
        _ = c.g_signal_connect_data(factory, "setup", @ptrCast(&onNameSetup), @ptrCast(setup_ctx), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(factory, "bind", @ptrCast(&onNameBind), @ptrCast(setup_ctx), @ptrCast(&ColCtx.free), c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(factory, "unbind", @ptrCast(&onNameUnbind), @ptrCast(setup_ctx), null, c.G_CONNECT_DEFAULT);
    } else {
        _ = c.g_signal_connect_data(factory, "setup", @ptrCast(&onCellSetup), @ptrCast(setup_ctx), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(factory, "bind", @ptrCast(&onCellBind), @ptrCast(setup_ctx), @ptrCast(&ColCtx.free), c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(factory, "unbind", @ptrCast(&onCellUnbind), @ptrCast(setup_ctx), null, c.G_CONNECT_DEFAULT);
    }

    const col = c.gtk_column_view_column_new(title, @ptrCast(@alignCast(factory)));
    c.g_object_set_data(@ptrCast(@alignCast(col)), "sketerm-colref", @ptrFromInt(colRefCode(ref)));
    c.gtk_column_view_column_set_resizable(col, 1);
    const sorter = c.gtk_custom_sorter_new(@ptrCast(&dummyCompare), null, null);
    c.gtk_column_view_column_set_sorter(col, @ptrCast(@alignCast(sorter)));
    c.g_object_unref(sorter);

    // Width persistence: GTK writes the dragged width into
    // fixed-width; it joins the folder's remembered view.
    const wctx = self.allocator.create(ColCtx) catch {
        c.gtk_column_view_append_column(tab.colview, col);
        c.g_object_unref(col);
        return;
    };
    wctx.* = .{ .allocator = self.allocator, .tab = tab, .ref = ref };
    _ = c.g_signal_connect_data(col, "notify::fixed-width", @ptrCast(&onColumnWidthChanged), @ptrCast(wctx), @ptrCast(&ColCtx.free), c.G_CONNECT_DEFAULT);

    c.gtk_column_view_append_column(tab.colview, col);
    c.g_object_unref(col);
}

/// GtkColumnViewTitle owns a horizontal box containing its label and
/// native sort indicator. GTK leaves the label at its natural width
/// (which reads as centered once it expands); expanding it puts the
/// indicator against the column's right edge, and xalign 0 keeps the
/// title itself left-aligned like every other file manager.
fn alignHeaderIndicators(w: *c.GtkWidget) void {
    const tn = std.mem.span(c.g_type_name_from_instance(@ptrCast(@alignCast(w))));
    if (std.mem.eql(u8, tn, "GtkColumnViewTitle")) {
        const box = c.gtk_widget_get_first_child(w) orelse return;
        const label = c.gtk_widget_get_first_child(box) orelse return;
        c.gtk_widget_set_hexpand(label, 1);
        if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(label)), c.gtk_label_get_type()) != 0)
            c.gtk_label_set_xalign(@ptrCast(@alignCast(label)), 0);
        return;
    }
    var child = c.gtk_widget_get_first_child(w);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch))
        alignHeaderIndicators(ch);
}

fn onColumnWidthChanged(obj: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ColCtx, user);
    const tab = ctx.tab;
    if (tab.col_syncing or tab.rendering) return;
    const width = c.gtk_column_view_column_get_fixed_width(@ptrCast(@alignCast(obj)));
    // -1 is GTK's double-click reset; 0 is a drag pushed past the
    // column's left edge (gtkcolumnview.c clamps it there), which
    // setColumnWidth raises to the minimum rather than a reset.
    if (width < 0) {
        render_mod.resetColumnWidth(tab, ctx.ref);
    } else {
        // GtkColumnView's edge autoscroll widens a grip-dragged column
        // on EVERY frame the pointer rests near the view's edge, pointer
        // still (gtkcolumnview.c autoscroll_cb). Keep only what this
        // viewport can show beside a usable Name column.
        render_mod.setColumnWidth(tab, ctx.ref, @min(width, dragCap(tab, ctx.ref)));
    }
    // Re-apply at once: the clamp must reach GTK mid-drag, a reset must
    // land on the default (GTK's own -1 sizes the column by content),
    // and the other columns refit around the new width.
    tab.col_syncing = true;
    applyWidths(tab);
    applyExpandPolicy(tab);
    tab.col_syncing = false;
    // Debounced: a drag emits one notify per frame.
    if (tab.width_save_src != 0) _ = c.g_source_remove(tab.width_save_src);
    tab.width_save_src = c.g_timeout_add(400, @ptrCast(&onWidthSaveTick), @ptrCast(tab));
}

fn onWidthSaveTick(user: ?*anyopaque) callconv(.c) c.gboolean {
    const tab = cast.userData(BTab, user);
    tab.width_save_src = 0;
    views.rememberFolder(tab.view, tab);
    return 0;
}

/// Make the view's columns match the tab (set, titles, widths, sort
/// indicator). Cheap when only widths/sort changed; a changed SET
/// rebuilds the GtkColumnViewColumn list.
pub fn syncColumns(self: *BrowserView, tab: *BTab) void {
    installCss(@ptrCast(@alignCast(tab.colview)));
    const sig = columnSignature(tab);
    tab.col_syncing = true;
    defer tab.col_syncing = false;
    if (sig != tab.col_sig) {
        tab.col_sig = sig;
        clearColumns(tab);
        appendColumn(self, tab, "Name", .name);
        if (tab.view_mode == .details) {
            for (std.enums.values(browser_model.Column)) |col| {
                if (!tab.columns.contains(col)) continue;
                appendColumn(self, tab, col.title(), .{ .fixed = col });
            }
            for (tab.attr_columns.items, 0..) |name, i| {
                var cb: [64:0]u8 = undefined;
                const txt: [*:0]const u8 = if (std.fmt.bufPrintSentinel(&cb, "{s}", .{colkeys.label(name)}, 0)) |v| v.ptr else |_| "column";
                appendColumn(self, tab, txt, .{ .attr = i });
            }
        }
    }
    applyWidths(tab);
    applyExpandPolicy(tab);
    alignHeaderIndicators(@ptrCast(@alignCast(tab.colview)));
    applySortIndicator(tab);
}

/// GTK 4.24 retains the next column each time it removes the focused one from the front.
pub fn clearColumns(tab: *BTab) void {
    const cols = c.gtk_column_view_get_columns(tab.colview);
    var n = c.g_list_model_get_n_items(cols);
    while (n > 0) {
        n -= 1;
        const col = c.g_list_model_get_item(cols, n) orelse continue;
        c.gtk_column_view_remove_column(tab.colview, @ptrCast(@alignCast(col)));
        c.g_object_unref(col);
    }
}

/// `clearColumns` for a tab that is freed right after. The cell that has the
/// keyboard lives until the key that closes the tab is dealt with, and its
/// unbind would look into the tab.
pub fn clearColumnsForGood(tab: *BTab) void {
    const cols = c.gtk_column_view_get_columns(tab.colview);
    for (0..c.g_list_model_get_n_items(cols)) |i| {
        const col = c.g_list_model_get_item(cols, @intCast(i)) orelse continue;
        defer c.g_object_unref(col);
        const factory = c.gtk_column_view_column_get_factory(@ptrCast(@alignCast(col))) orelse continue;
        _ = c.g_signal_handlers_disconnect_matched(@ptrCast(factory), c.G_SIGNAL_MATCH_FUNC, 0, 0, null, @ptrCast(@constCast(&onNameUnbind)), null);
    }
    clearColumns(tab);
}

/// Auto-width Name consumes spare room. Once the user gives Name an
/// explicit width, NO column expands: surplus room stays blank at the
/// right, like Nemo. Handing the surplus to the last visible column
/// grew Modified/Created to absurd widths whenever a split closed, and
/// handing it back to Name would snap a just-narrowed Name straight
/// back. A Name width the viewport cannot honour counts as auto here
/// too, so a shrunken pane never hides every other column behind a
/// horizontal scrollbar.
fn applyExpandPolicy(tab: *BTab) void {
    const cols = c.gtk_column_view_get_columns(tab.colview);
    const n = c.g_list_model_get_n_items(cols);
    if (n == 0) return;
    const name_expands = fittedNameWidth(tab) <= 0;
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const obj = c.g_list_model_get_item(cols, i) orelse continue;
        defer c.g_object_unref(obj);
        c.gtk_column_view_column_set_expand(@ptrCast(@alignCast(obj)), @intFromBool(i == 0 and name_expands));
    }
}

/// Up to this many columns take part in the width fit.
const MAX_FIT_COLUMNS = 64;

/// The widths the non-Name columns actually get in the current
/// viewport (colfit.fit), in column order.
const Fitted = struct {
    n: usize = 0,
    refs: [MAX_FIT_COLUMNS]ColumnRef = undefined,
    widths: [MAX_FIT_COLUMNS]i32 = undefined,

    fn of(tab: *BTab) Fitted {
        var f: Fitted = .{};
        var wants: [MAX_FIT_COLUMNS]colfit.Want = undefined;
        const cols = c.gtk_column_view_get_columns(tab.colview);
        const n = c.g_list_model_get_n_items(cols);
        var i: c.guint = 0;
        while (i < n and f.n < MAX_FIT_COLUMNS) : (i += 1) {
            const obj = c.g_list_model_get_item(cols, i) orelse continue;
            defer c.g_object_unref(obj);
            const code = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(obj)), "sketerm-colref"));
            const ref = colRefFromCode(code) orelse continue;
            if (ref == .name) continue;
            f.refs[f.n] = ref;
            wants[f.n] = .{ .pref = render_mod.columnWidthOf(tab, ref), .default = render_mod.defaultColumnWidth(ref) };
            f.n += 1;
        }
        colfit.fit(c.gtk_widget_get_width(tab.scroller), wants[0..f.n], f.widths[0..f.n]);
        return f;
    }

    fn widthOf(self: *const Fitted, ref: ColumnRef) ?i32 {
        for (self.refs[0..self.n], self.widths[0..self.n]) |r, w| if (std.meta.eql(r, ref)) return w;
        return null;
    }

    fn total(self: *const Fitted) c_int {
        var sum: c_int = 0;
        for (self.widths[0..self.n]) |w| sum += w;
        return sum;
    }
};

/// The Name width to actually apply beside `others` px of other
/// columns: -1 means "auto, take what is left".
///
/// A dragged width is a PREFERENCE, never a floor. Splitting a pane
/// halves the listing, and honouring a width measured in the old,
/// wider pane left Name alone on screen with every other column behind
/// a horizontal scrollbar. So the stored width is clamped to the room
/// this viewport actually has; widening the pane again restores it,
/// because the stored value is never rewritten from here.
fn nameWidthBeside(tab: *BTab, others: c_int) c_int {
    if (tab.name_width <= 0) return -1;
    const avail = c.gtk_widget_get_width(tab.scroller);
    // Before the first allocation there is nothing to fit against.
    if (avail <= 0) return tab.name_width;
    const room = avail - others;
    if (room < render_mod.MIN_NAME_WIDTH) return -1;
    return @min(tab.name_width, room);
}

fn fittedNameWidth(tab: *BTab) c_int {
    const f = Fitted.of(tab);
    return nameWidthBeside(tab, f.total());
}

/// The widest a grip drag may make `ref` in the current viewport.
fn dragCap(tab: *BTab, ref: ColumnRef) i32 {
    const avail = c.gtk_widget_get_width(tab.scroller);
    if (avail <= 0) return std.math.maxInt(i32);
    const f = Fitted.of(tab);
    if (ref == .name) return @max(avail - f.total(), render_mod.MIN_NAME_WIDTH);
    // Against the others' PREFERENCES: capping there makes the fit hand
    // this column exactly the cap, so the grip stays under the pointer.
    var others: i32 = 0;
    for (f.refs[0..f.n]) |r| {
        if (!std.meta.eql(r, ref)) others += render_mod.columnWidthOf(tab, r);
    }
    return colfit.dragCap(avail, others, render_mod.defaultColumnWidth(ref));
}

fn applyWidths(tab: *BTab) void {
    const f = Fitted.of(tab);
    const name_want = nameWidthBeside(tab, f.total());
    const cols = c.gtk_column_view_get_columns(tab.colview);
    const n = c.g_list_model_get_n_items(cols);
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const obj = c.g_list_model_get_item(cols, i) orelse continue;
        defer c.g_object_unref(obj);
        const col: *c.GtkColumnViewColumn = @ptrCast(@alignCast(obj));
        const code = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(col)), "sketerm-colref"));
        const ref = colRefFromCode(code) orelse continue;
        const want: c_int = switch (ref) {
            // Auto: the expand column takes the leftover.
            .name => name_want,
            else => f.widthOf(ref) orelse render_mod.columnWidthOf(tab, ref),
        };
        if (c.gtk_column_view_column_get_fixed_width(col) != want)
            c.gtk_column_view_column_set_fixed_width(col, want);
    }
}

/// Re-fit after the listing viewport changed size. The scrolled
/// window's horizontal adjustment is the resize signal GtkWidget does
/// not offer: its page size IS the viewport width.
pub fn installWidthFit(tab: *BTab) void {
    const adj = c.gtk_scrolled_window_get_hadjustment(@ptrCast(@alignCast(tab.scroller))) orelse return;
    _ = c.g_signal_connect_data(adj, "notify::page-size", @ptrCast(&onViewportWidthChanged), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
}

fn onViewportWidthChanged(_: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    const tab = cast.userData(BTab, user);
    // Any stored width can need re-fitting: Name's against the room,
    // the others' so Name keeps its minimum (colfit.fit).
    if (tab.width_fit_src != 0) return;
    tab.width_fit_src = c.g_idle_add(@ptrCast(&onWidthFitTick), @ptrCast(tab));
}

/// Deferred so the widths are read AFTER allocation settled. Applying
/// a width feeds back into the adjustment, so the idle is one-shot and
/// re-arms only when the target actually moved.
fn onWidthFitTick(user: ?*anyopaque) callconv(.c) c.gboolean {
    const tab = cast.userData(BTab, user);
    tab.width_fit_src = 0;
    if (tab.view.widgets_dead) return 0;
    tab.col_syncing = true;
    defer tab.col_syncing = false;
    applyWidths(tab);
    applyExpandPolicy(tab);
    return 0;
}

/// One details column's live geometry, as the `browser-columns`
/// verification command reports it.
pub const ColumnGeometry = struct {
    title: []const u8,
    /// GTK's fixed-width (-1 = sized by content / expand).
    fixed_width: c_int,
    expand: bool,
    /// Width the tab state records for the column (0 = default/auto).
    stored: i32,
    /// Allocated header extent in the window surface's coordinates.
    x: f64,
    width: f64,
    /// Vertical centre of the header row, same coordinates.
    y: f64,
};

fn collectTitles(w: *c.GtkWidget, out: []*c.GtkWidget, n: *usize) void {
    const tn = std.mem.span(c.g_type_name_from_instance(@ptrCast(@alignCast(w))));
    if (std.mem.eql(u8, tn, "GtkColumnViewTitle")) {
        if (n.* < out.len) out[n.*] = w;
        n.* += 1;
        return;
    }
    var child = c.gtk_widget_get_first_child(w);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        // The rows below the header hold no titles; skip the listview.
        if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(ch)), c.gtk_list_view_get_type()) != 0) continue;
        collectTitles(ch, out, n);
    }
}

/// The current columns of `tab`, left to right, into `out`.
/// @return how many were written.
pub fn columnGeometry(tab: *BTab, out: []ColumnGeometry) usize {
    var titles: [64]*c.GtkWidget = undefined;
    var n_titles: usize = 0;
    collectTitles(@ptrCast(@alignCast(tab.colview)), &titles, &n_titles);
    const native = c.gtk_widget_get_native(@ptrCast(@alignCast(tab.colview)));
    var sx: f64 = 0;
    var sy: f64 = 0;
    if (native) |nat| c.gtk_native_get_surface_transform(nat, &sx, &sy);
    const cols = c.gtk_column_view_get_columns(tab.colview);
    const n = c.g_list_model_get_n_items(cols);
    var written: usize = 0;
    var i: c.guint = 0;
    while (i < n and written < out.len) : (i += 1) {
        const obj = c.g_list_model_get_item(cols, i) orelse continue;
        defer c.g_object_unref(obj);
        const col: *c.GtkColumnViewColumn = @ptrCast(@alignCast(obj));
        const code = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(col)), "sketerm-colref"));
        const ref = colRefFromCode(code) orelse continue;
        const title: []const u8 = switch (ref) {
            .name => "Name",
            .fixed => |fc| std.mem.span(fc.title()),
            .attr => |ai| if (ai < tab.attr_columns.items.len) tab.attr_columns.items[ai] else "?",
        };
        var g: ColumnGeometry = .{
            .title = title,
            .fixed_width = c.gtk_column_view_column_get_fixed_width(col),
            .expand = c.gtk_column_view_column_get_expand(col) != 0,
            .stored = switch (ref) {
                .name => tab.name_width,
                .fixed => |fc| tab.col_widths.get(fc),
                .attr => |ai| if (ai < tab.attr_col_widths.items.len) tab.attr_col_widths.items[ai] else 0,
            },
            .x = 0,
            .width = 0,
            .y = 0,
        };
        if (i < n_titles) if (native) |nat| {
            var b: c.graphene_rect_t = undefined;
            if (c.gtk_widget_compute_bounds(titles[i], @ptrCast(@alignCast(nat)), &b) != 0) {
                g.x = sx + b.origin.x;
                g.width = b.size.width;
                g.y = sy + b.origin.y + b.size.height / 2;
            }
        };
        out[written] = g;
        written += 1;
    }
    return written;
}

/// One entry on screen, a details row or an icon tile, as the
/// `browser-rows` verification command reports it. Coordinates are the
/// window surface's.
pub const RowGeometry = struct {
    path: []const u8,
    pos: c.guint,
    depth: u32 = 0,
    expanded: bool = false,
    /// Vertical centre of the row, or of a tile's name.
    y: f64,
    /// Centre of the expander chevron; 0 when the row has none.
    expander_x: f64 = 0,
    expander_y: f64 = 0,
    /// Horizontal centre of the name label (a plain row click lands here).
    label_x: f64 = 0,
    /// The name label's box, for a rig that reads the name off the picture.
    name: ?c.graphene_rect_t = null,
    /// The row carries the zebra stripe class.
    alt: bool = false,
    /// The version-control mark beside the name and its tooltip; "" without one.
    git: []const u8 = "",
    git_tip: []const u8 = "",
    /// The name on screen, which has to be the last part of `path`.
    reads: []const u8 = "",
};

/// Centres of the controls around the rows, for a rig that points at
/// one; null when it is not on screen.
pub const Controls = struct {
    back: ?c.graphene_point_t,
    info: ?c.graphene_point_t,
    transfers: ?c.graphene_point_t,
    filter: ?c.graphene_point_t,
    folder_tab: ?c.graphene_point_t,

    fn around(tab: *BTab) Controls {
        const view = tab.view;
        return .{
            .back = center(view.back_button),
            .info = center(@ptrCast(@alignCast(view.info_toggle))),
            .transfers = center(view.jobs_panel.button),
            .filter = center(@ptrCast(@alignCast(view.views.filter_entry))),
            .folder_tab = center(@ptrCast(@alignCast(tab.tab_label))),
        };
    }

    pub fn center(widget: ?*c.GtkWidget) ?c.graphene_point_t {
        const w = widget orelse return null;
        // One that has no place yet still has bounds: its padding.
        if (c.gtk_widget_get_mapped(w) == 0 or c.gtk_widget_get_width(w) == 0) return null;
        return winlayout.surfaceCenter(w);
    }
};

/// The folder, scroll, keyboard focus, selection and visible rows of `tab`.
pub const RowsReport = struct {
    path: []const u8,
    scroll: f64,
    upper: f64,
    page: f64,
    n_items: c.guint,
    /// Frames the window has drawn. Each report asks for one more, so the
    /// places in a later report with a higher count were laid out after this one.
    frame: i64 = 0,
    /// Position of the row holding keyboard focus, -1 when none does.
    focus: i64,
    focus_path: []const u8,
    /// Name cells bound since the tab was created (rebind cost probe).
    binds: u64,
    /// Visible rows the path -> name-cell map does not lead back to (a
    /// thumbnail or inline rename aimed at them would miss).
    unmapped: u32 = 0,
    /// `BTab.strayed`.
    strayed: u64 = 0,
    /// Listing renders so far and the last one's cost (`BTab.render_*`).
    renders: u64 = 0,
    render_us: u64 = 0,
    sort_us: u64 = 0,
    list_us: u64 = 0,
    /// The pane's folder tabs, which one is `tab`, and whether their row
    /// and the window's own tab row are on screen.
    folders: usize = 0,
    folder: usize = 0,
    folder_row: bool = false,
    window_row: bool = false,
    /// The headline that stands in the place of the rows when there are none.
    instead: []const u8 = "",
    /// What is typed as the new name in a row, "" without a rename, and
    /// whether a render waits for its end.
    renaming: []const u8 = "",
    render_waits: bool = false,
    /// The fixed column that sorts the rows.
    sort: []const u8 = "",
    /// Whether a rubber band is being drawn.
    band: bool = false,
    controls: Controls,
    /// The folders of the address bar, the one shown first.
    bar: [4]?c.graphene_point_t = @splat(null),
    selected: []const []u8,
    rows: []RowGeometry,
};

/// The visible rows of `tab` in surface coordinates, ordered by position.
/// @return the report; its `rows` borrow `out` and the tab's item paths.
pub fn rowsReport(tab: *BTab, out: []RowGeometry) RowsReport {
    const vadj = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(tab.scroller)));
    var rep: RowsReport = .{
        .path = tab.root.path,
        .controls = .around(tab),
        .scroll = if (vadj) |a| c.gtk_adjustment_get_value(a) else 0,
        .upper = if (vadj) |a| c.gtk_adjustment_get_upper(a) else 0,
        .page = if (vadj) |a| c.gtk_adjustment_get_page_size(a) else 0,
        .n_items = itemCount(tab),
        .focus = -1,
        .focus_path = "",
        .binds = tab.name_binds,
        .strayed = tab.strayed,
        .renders = tab.render_count,
        .render_us = tab.render_ns / 1000,
        .sort_us = tab.render_sort_ns / 1000,
        .list_us = tab.render_list_ns / 1000,
        .selected = tab.selected.items,
        .rows = out[0..0],
    };
    // The list has no clock before it was shown, which it never is under icons.
    if (c.gtk_widget_get_frame_clock(@ptrCast(@alignCast(tab.view.notebook)))) |clock| {
        rep.frame = c.gdk_frame_clock_get_frame_counter(clock);
        c.gdk_frame_clock_request_phase(clock, c.GDK_FRAME_CLOCK_PHASE_LAYOUT);
    }
    rep.folders = tab.view.tabs.items.len;
    rep.folder = std.mem.indexOfScalar(*BTab, tab.view.tabs.items, tab) orelse 0;
    rep.folder_row = c.gtk_notebook_get_show_tabs(tab.view.notebook) != 0;
    if (tab.view.ownerWindow()) |win| rep.window_row = c.gtk_widget_get_visible(win.tab_bar) != 0;
    if (c.gtk_widget_get_visible(tab.empty_box) != 0) rep.instead = std.mem.span(c.gtk_label_get_text(tab.empty_title));
    rep.render_waits = tab.view.render_after_rename;
    rep.sort = @tagName(tab.sort_key);
    rep.band = @import("selection.zig").bandDrawn(tab);
    @import("locbar.zig").segments(tab.view, &rep.bar);
    if (tab.view.inline_rename) |edit| if (edit.tab == tab) {
        rep.renaming = std.mem.span(c.gtk_editable_get_text(@ptrCast(edit.text)));
    };
    if (focusedItem(tab)) |f| {
        rep.focus = f.pos;
        rep.focus_path = f.data.path;
    }
    if (tab.view_mode == .icons) {
        rep.rows = iconRows(tab, out);
        return rep;
    }
    const native = c.gtk_widget_get_native(@ptrCast(@alignCast(tab.colview))) orelse return rep;
    const nat: *c.GtkWidget = @ptrCast(@alignCast(native));
    var sx: f64 = 0;
    var sy: f64 = 0;
    c.gtk_native_get_surface_transform(native, &sx, &sy);
    var vb: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(tab.scroller, nat, &vb) == 0) return rep;
    var n: usize = 0;
    var it = boundRows(tab);
    while (it.next()) |br| {
        if (n >= out.len) break;
        const r = br.row;
        const root = br.root;
        const d = br.data;
        if (c.gtk_widget_get_mapped(r) == 0 or d.kind != .entry) continue;
        const cellobj = c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-cellobj") orelse continue;
        const pos = c.gtk_column_view_cell_get_position(@ptrCast(@alignCast(cellobj)));
        if (pos == c.GTK_INVALID_LIST_POSITION) continue;
        var rb: c.graphene_rect_t = undefined;
        if (c.gtk_widget_compute_bounds(r, nat, &rb) == 0) continue;
        const cy = rb.origin.y + rb.size.height / 2;
        if (cy < vb.origin.y or cy > vb.origin.y + vb.size.height) continue;
        const nc = nameCellOf(root) orelse continue;
        if (tab.name_cells.get(d.path) != root) rep.unmapped += 1;
        var g: RowGeometry = .{
            .path = d.path,
            .pos = pos,
            .depth = d.depth,
            .expanded = tab.subdirByPath(d.path) != null,
            .y = sy + cy,
            .alt = c.gtk_widget_has_css_class(r, "sketerm-fb-alt") != 0,
            .reads = std.mem.span(c.gtk_label_get_text(@ptrCast(nc.label))),
        };
        var eb: c.graphene_rect_t = undefined;
        if (c.gtk_widget_get_visible(nc.expander) != 0 and c.gtk_widget_compute_bounds(nc.expander, nat, &eb) != 0) {
            g.expander_x = sx + eb.origin.x + eb.size.width / 2;
            g.expander_y = sy + eb.origin.y + eb.size.height / 2;
        }
        if (winlayout.surfaceBox(nc.label)) |name| {
            g.name = name;
            g.label_x = name.origin.x + @min(name.size.width / 2, 40);
        }
        if (c.gtk_widget_get_mapped(nc.git) != 0) {
            g.git = std.mem.span(c.gtk_label_get_text(@ptrCast(nc.git)));
            if (c.gtk_widget_get_tooltip_text(nc.git)) |tip| g.git_tip = std.mem.span(tip);
        }
        out[n] = g;
        n += 1;
    }
    std.mem.sort(RowGeometry, out[0..n], {}, struct {
        fn lt(_: void, a: RowGeometry, b: RowGeometry) bool {
            return a.pos < b.pos;
        }
    }.lt);
    rep.rows = out[0..n];
    return rep;
}

/// The tile that takes the keyboard in the icon view, where the grid itself
/// cannot: the one that was selected last, else the first on screen.
pub fn keyboardTile(tab: *const BTab) ?*c.GtkWidget {
    const flow = tab.flowbox orelse return null;
    const wanted = tab.selected.last() orelse "";
    const top = scrolledTo(tab);
    var first: ?*c.GtkWidget = null;
    var i: c_int = 0;
    while (c.gtk_flow_box_get_child_at_index(flow, i)) |child| : (i += 1) {
        const tile: *c.GtkWidget = @ptrCast(@alignCast(child));
        const ctx: *render_mod.RowCtx = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(child), "sketerm-row") orelse continue));
        if (std.mem.eql(u8, ctx.path, wanted)) return tile;
        var at: c.graphene_rect_t = undefined;
        if (first == null and c.gtk_widget_compute_bounds(tile, @ptrCast(@alignCast(flow)), &at) != 0 and at.origin.y >= top) first = tile;
    }
    return first orelse @ptrCast(@alignCast(c.gtk_flow_box_get_child_at_index(flow, 0)));
}

/// The icon view's visible tiles, for `rowsReport`.
fn iconRows(tab: *BTab, out: []RowGeometry) []RowGeometry {
    const flow = tab.flowbox orelse return out[0..0];
    const view = winlayout.surfaceBox(tab.flow_scroller orelse return out[0..0]) orelse return out[0..0];
    var n: usize = 0;
    var i: c_int = 0;
    while (c.gtk_flow_box_get_child_at_index(flow, i)) |child| : (i += 1) {
        if (n == out.len) break;
        const ctx: *render_mod.RowCtx = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(child), "sketerm-row") orelse continue));
        // The name is the last widget of a tile (`render.insertTile`).
        const label = c.gtk_widget_get_last_child(c.gtk_flow_box_child_get_child(child)) orelse continue;
        if (c.gtk_widget_get_mapped(label) == 0) continue;
        const name = winlayout.surfaceBox(label) orelse continue;
        const y = name.origin.y + name.size.height / 2;
        if (y < view.origin.y or y > view.origin.y + view.size.height) continue;
        out[n] = .{ .path = ctx.path, .pos = @intCast(i), .y = y, .label_x = name.origin.x + name.size.width / 2, .name = name, .reads = std.mem.span(c.gtk_label_get_text(@ptrCast(label))) };
        n += 1;
    }
    return out[0..n];
}

/// One realized row of the column view: its row widget, its name-cell
/// root and the item that root is bound to.
const BoundRow = struct { row: *c.GtkWidget, root: *c.GtkWidget, data: *ItemData };

/// Walks the row widgets GTK currently keeps bound (a screenful plus a
/// margin), in widget order, which is not necessarily position order.
const BoundRows = struct {
    next_row: ?*c.GtkWidget,

    fn next(self: *BoundRows) ?BoundRow {
        while (self.next_row) |r| {
            self.next_row = c.gtk_widget_get_next_sibling(r);
            const root = findNameRoot(r, 2) orelse continue;
            const dp = c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-item") orelse continue;
            return .{ .row = r, .root = root, .data = @ptrCast(@alignCast(dp)) };
        }
        return null;
    }
};

fn boundRows(tab: *BTab) BoundRows {
    var list: ?*c.GtkWidget = c.gtk_widget_get_first_child(@ptrCast(@alignCast(tab.colview)));
    while (list) |l| : (list = c.gtk_widget_get_next_sibling(l)) {
        if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(l)), c.gtk_list_view_get_type()) != 0) break;
    }
    return .{ .next_row = if (list) |l| c.gtk_widget_get_first_child(l) else null };
}

fn findNameRoot(w: *c.GtkWidget, depth: u32) ?*c.GtkWidget {
    var child = c.gtk_widget_get_first_child(w);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (c.g_object_get_data(@ptrCast(@alignCast(ch)), "sketerm-namecell") != null) return ch;
        if (depth > 0) if (findNameRoot(ch, depth - 1)) |r| return r;
    }
    return null;
}

/// Make `path`'s on-screen row GTK's scroll anchor, where it sits now,
/// without scrolling or moving focus. GtkListBase derives the scroll
/// offset from its anchor item, which is the last focused or clicked
/// row: rows inserted between that and a toggled directory above it
/// would otherwise push the toggled row (and the pointer's target) up.
pub fn anchorRow(tab: *BTab, path: []const u8) void {
    if (tab.view.widgets_dead) return;
    var it = boundRows(tab);
    while (it.next()) |br| {
        if (br.data.kind != .entry or !std.mem.eql(u8, br.data.path, path)) continue;
        const cellobj = c.g_object_get_data(@ptrCast(@alignCast(br.root)), "sketerm-cellobj") orelse return;
        const pos = c.gtk_column_view_cell_get_position(@ptrCast(@alignCast(cellobj)));
        if (pos == c.GTK_INVALID_LIST_POSITION) return;
        scrollToFixed(tab, pos, c.GTK_LIST_SCROLL_NONE);
        return;
    }
}

/// `gtk_column_view_scroll_to` with both scroll axes disabled: the row
/// becomes the anchor at its current place (and, with FOCUS, the
/// keyboard cursor), and the viewport does not move.
fn scrollToFixed(tab: *BTab, pos: c.guint, flags: c.GtkListScrollFlags) void {
    const info = c.gtk_scroll_info_new() orelse return;
    c.gtk_scroll_info_set_enable_horizontal(info, 0);
    c.gtk_scroll_info_set_enable_vertical(info, 0);
    c.gtk_column_view_scroll_to(tab.colview, pos, null, flags, info); // takes info
}

/// Put the keyboard cursor, GTK's Shift-range anchor and the selection
/// on `path`'s row without scrolling or rebinding, then restore the rest
/// of `tab.selected` onto the rows. For a selection handed to a row by
/// the model (a collapse), not by a user gesture: the mirror is already
/// right, so GTK's selection-changed is not read back into it.
pub fn takeCursor(tab: *BTab, path: []const u8) void {
    if (tab.view.widgets_dead) return;
    const pos = positionForPath(tab, path) orelse return;
    const was_rendering = tab.rendering;
    tab.rendering = true;
    defer tab.rendering = was_rendering;
    // SELECT is what moves GtkListBase's range anchor (its `selected`
    // tracker); focusing alone leaves it on the hidden row's old place,
    // and selecting the item through the model moves neither.
    scrollToFixed(tab, pos, c.GTK_LIST_SCROLL_FOCUS | c.GTK_LIST_SCROLL_SELECT);
    // SELECT selected the row exclusively; other visible selected rows
    // come back from the mirror.
    syncSelectionFromPaths(tab);
    const cvw: *c.GtkWidget = @ptrCast(@alignCast(tab.colview));
    if (c.gtk_widget_get_state_flags(cvw) & c.GTK_STATE_FLAG_FOCUS_WITHIN == 0)
        _ = c.gtk_widget_grab_focus(cvw);
}

/// Point the chevron of `path`'s bound row at its current expansion
/// state, without rebinding the row. Expanding or collapsing leaves
/// that row's identity alone, so the windowed splice keeps its item --
/// and replacing it instead would drop GTK's keyboard focus and scroll
/// anchor along with the old item.
pub fn refreshExpander(tab: *BTab, path: []const u8) void {
    if (tab.view.widgets_dead) return;
    const icon: [*:0]const u8 = if (tab.subdirByPath(path) != null) "pan-down-symbolic" else "pan-end-symbolic";
    var it = boundRows(tab);
    while (it.next()) |br| {
        if (br.data.kind != .entry or !std.mem.eql(u8, br.data.path, path)) continue;
        const nc = nameCellOf(br.root) orelse continue;
        c.gtk_button_set_icon_name(@ptrCast(nc.expander), icon);
    }
}

/// Re-stamp the zebra parity of every bound row from its item, for
/// rows the windowed splice kept while an insertion above them flipped
/// their parity.
fn restampZebra(tab: *BTab) void {
    var it = boundRows(tab);
    while (it.next()) |br| zebraClass(br.root, br.data);
}

/// Point GTK's header arrows at the tab's current sort.
fn applySortIndicator(tab: *BTab) void {
    const cols = c.gtk_column_view_get_columns(tab.colview);
    const n = c.g_list_model_get_n_items(cols);
    var active: ?*c.GtkColumnViewColumn = null;
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const obj = c.g_list_model_get_item(cols, i) orelse continue;
        defer c.g_object_unref(obj);
        const col: *c.GtkColumnViewColumn = @ptrCast(@alignCast(obj));
        const code = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(col)), "sketerm-colref"));
        const ref = colRefFromCode(code) orelse continue;
        const marked = switch (ref) {
            .name => tab.sort_key == .name and tab.attr_sort == null,
            .fixed => |fc| tab.attr_sort == null and fc != .target and tab.sort_key == fc.sortKey(),
            .attr => |ai| tab.attr_sort != null and tab.attr_sort.? == ai,
        };
        if (marked and active == null) active = col;
    }
    c.gtk_column_view_sort_by_column(
        tab.colview,
        active,
        if (tab.descending) c.GTK_SORT_DESCENDING else c.GTK_SORT_ASCENDING,
    );
}

/// A header click cycled GTK's column sorter; mirror it into the
/// tab's sort state and re-render.
fn onSorterChanged(sorter: *c.GtkSorter, _: c_int, user: ?*anyopaque) callconv(.c) void {
    const tab = cast.userData(BTab, user);
    if (tab.col_syncing) return;
    // The sorter also fires while GTK tears the columnview down;
    // re-rendering then touches dead widgets, and re-applying a sort
    // column re-registers it into the DISPOSING GtkColumnViewSorter
    // (fatal g_sequence_is_empty assertion).
    if (tab.view.widgets_dead) return;
    tab.view.commitVisual(tab);
    const cvs: *c.GtkColumnViewSorter = @ptrCast(@alignCast(sorter));
    const col = c.gtk_column_view_sorter_get_primary_sort_column(cvs);
    const order = c.gtk_column_view_sorter_get_primary_sort_order(cvs);
    var ref: ColumnRef = .name;
    if (col) |cc| {
        const code = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(cc)), "sketerm-colref"));
        ref = colRefFromCode(code) orelse .name;
    }
    // GTK's third click means "unsorted"; a listing is always sorted
    // by SOMETHING, so that state maps back to the name default.
    switch (ref) {
        .name => {
            tab.sort_key = .name;
            tab.attr_sort = null;
        },
        .fixed => |fc| {
            tab.sort_key = fc.sortKey();
            tab.attr_sort = null;
        },
        .attr => |ai| {
            if (ai < tab.attr_columns.items.len) {
                tab.attr_sort = ai;
                tab.sort_key = .name;
                if (colkeys.sourceOf(tab.attr_columns.items[ai]) == .media)
                    @import("mediacols.zig").beginSortFill(tab.view);
            }
        },
    }
    tab.descending = col != null and order == c.GTK_SORT_DESCENDING;
    views.rememberFolder(tab.view, tab);
    tab.view.renderTab(tab);
}

// ── the name cell ────────────────────────────────────────────────

/// Widget refs of one recycled name cell, qdata'd on its root box.
const NameCell = struct {
    allocator: std.mem.Allocator,
    expander: *c.GtkWidget,
    spacer: *c.GtkWidget,
    icon: *c.GtkWidget,
    emblem: *c.GtkWidget,
    label: *c.GtkWidget,
    git: *c.GtkWidget,
    tag: *c.GtkWidget,
};

fn onNameSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ColCtx, user);
    const cell: *c.GtkColumnViewCell = @ptrCast(@alignCast(obj));
    const root = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, render_mod.CELL_SPACING);

    const exp = c.gtk_button_new_from_icon_name("pan-end-symbolic");
    c.gtk_button_set_has_frame(@ptrCast(exp), 0);
    c.gtk_widget_add_css_class(exp, "sketerm-fb-expander");
    c.gtk_widget_set_valign(exp, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(exp, 0);
    _ = c.g_signal_connect_data(exp, "clicked", @ptrCast(&onCellExpandClicked), @ptrCast(root), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(root), exp);

    const spacer = c.gtk_label_new("");
    c.gtk_widget_set_size_request(spacer, EXPANDER_PX, -1);
    c.gtk_box_append(@ptrCast(root), spacer);

    const icon = c.gtk_image_new();
    c.gtk_box_append(@ptrCast(root), icon);

    const emblem = c.gtk_image_new();
    c.gtk_image_set_pixel_size(@ptrCast(emblem), 12);
    c.gtk_widget_set_valign(emblem, c.GTK_ALIGN_END);
    c.gtk_widget_set_visible(emblem, 0);
    c.gtk_box_append(@ptrCast(root), emblem);

    const label = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_widget_set_margin_start(label, 4);
    c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_width_chars(@ptrCast(label), 3);
    // Natural stays tiny: the column, not the longest filename,
    // decides the width (GtkColumnView measures cell naturals).
    c.gtk_label_set_max_width_chars(@ptrCast(label), 1);
    c.gtk_box_append(@ptrCast(root), label);

    const git = c.gtk_label_new("");
    c.gtk_widget_set_visible(git, 0);
    c.gtk_box_append(@ptrCast(root), git);

    const tag = c.gtk_label_new("");
    c.gtk_widget_set_visible(tag, 0);
    c.gtk_box_append(@ptrCast(root), tag);

    const nc = ctx.allocator.create(NameCell) catch return;
    nc.* = .{
        .allocator = ctx.allocator,
        .expander = exp.?,
        .spacer = spacer.?,
        .icon = icon.?,
        .emblem = emblem.?,
        .label = label.?,
        .git = git.?,
        .tag = tag.?,
    };
    c.g_object_set_data_full(@ptrCast(@alignCast(root)), "sketerm-namecell", @ptrCast(nc), @ptrCast(cast.destroyCtx(NameCell)));
    c.g_object_set_data(@ptrCast(@alignCast(root)), "sketerm-cellobj", @ptrCast(cell));

    c.gtk_column_view_cell_set_child(cell, root);
}

/// The bound name-cell root widget currently showing `path`, if any
/// (inline rename edits inside it).
pub fn nameCellForPath(tab: *BTab, path: []const u8) ?*c.GtkWidget {
    return tab.name_cells.get(path);
}

/// The name label inside a name-cell root (inline rename hides it
/// and inserts its editor after it).
pub fn labelOfNameCellRoot(root: *c.GtkWidget) ?*c.GtkWidget {
    const nc = nameCellOf(root) orelse return null;
    return nc.label;
}

/// The icon image of a bound name cell, from its qdata payload
/// (render.zig's thumbnail landing path uses this).
pub fn iconOfNameCell(nc_data: *anyopaque) ?*c.GtkWidget {
    const nc: *NameCell = @ptrCast(@alignCast(nc_data));
    return nc.icon;
}

fn nameCellOf(root: *c.GtkWidget) ?*NameCell {
    const d = c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-namecell") orelse return null;
    return @ptrCast(@alignCast(d));
}

fn onCellExpandClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    _ = btn;
    const root = cast.userData(c.GtkWidget, user);
    const d: *ItemData = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-item") orelse return));
    const tab = d.tab;
    if (d.kind == .group) {
        views.toggleGroup(tab.view, tab, d.group_id);
        return;
    }
    // toggleExpand re-renders (frees d); copy the path out first.
    var buf: [4096]u8 = undefined;
    if (d.path.len >= buf.len) return;
    @memcpy(buf[0..d.path.len], d.path);
    tab.view.toggleExpand(tab, buf[0..d.path.len]);
}

fn onDragPrepare(_: *c.GtkDragSource, x: f64, y: f64, user: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
    const tab = cast.userData(BTab, user);
    const p = pickItem(tab, x, y) orelse return null;
    if (p.data.kind != .entry) return null;
    return dnd.provider(tab, p.data.path);
}

const ListedRow = struct { dir: *Dir, entry: *Entry };

/// What the listing says of the file of `d`, null when it is gone.
///
/// Asked each time a cell is bound, and never kept: GTK binds rows whenever it
/// likes, also between news of the folder or another order of it and the render
/// that follows. A row that kept the entry then showed one file and acted on
/// another, for good, as the render finds nothing changed about it.
fn listedRow(d: *ItemData) ?ListedRow {
    if (d.at == GONE) return null;
    const root = [_]*Dir{d.tab.root};
    for (if (d.depth == 0) &root else d.tab.subdirs.items) |dir| {
        const at = dir.indexOfPath(d.path, d.at) orelse continue;
        d.tab.strayed +%= @max(at, d.at) - @min(at, d.at);
        d.at = at;
        return .{ .dir = dir, .entry = &dir.entries.items[at] };
    }
    // Should it come back, its row has to be drawn anew: this one is empty.
    d.at = GONE;
    d.tab.noteChangedFull(d.path);
    return null;
}

/// The row of a file that is gone, until the next render takes it away: its
/// own name, and nothing of the file the cell showed before.
fn showGone(nc: *const NameCell, d: *const ItemData) void {
    for ([_]*c.GtkWidget{ nc.expander, nc.icon, nc.emblem, nc.git, nc.tag }) |w| c.gtk_widget_set_visible(w, 0);
    c.gtk_widget_set_visible(nc.spacer, 1);
    var name: [512:0]u8 = undefined;
    c.gtk_label_set_text(@ptrCast(nc.label), copyZN(&name, std.fs.path.basename(d.path)));
}

fn onNameBind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ColCtx, user);
    const cell: *c.GtkColumnViewCell = @ptrCast(@alignCast(obj));
    const root = c.gtk_column_view_cell_get_child(cell) orelse return;
    const nc = nameCellOf(root) orelse return;
    const d = itemPayload(c.gtk_column_view_cell_get_item(cell)) orelse return;
    const tab = ctx.tab;
    const self = tab.view;
    tab.name_binds +%= 1;
    c.g_object_set_data(@ptrCast(@alignCast(root)), "sketerm-item", @ptrCast(d));
    if (rowWidget(root)) |row| {
        c.g_object_set_data(@ptrCast(@alignCast(row)), "sketerm-item", @ptrCast(d));
        c.g_object_set_data(@ptrCast(@alignCast(row)), "sketerm-cellobj", @ptrCast(cell));
    }
    zebraClass(root, d);

    if (d.kind == .group) {
        const collapsed = views.groupCollapsed(tab, d.group_id);
        c.gtk_widget_set_visible(nc.expander, 1);
        c.gtk_button_set_icon_name(@ptrCast(nc.expander), if (collapsed) "pan-end-symbolic" else "pan-down-symbolic");
        c.gtk_widget_set_visible(nc.spacer, 0);
        c.gtk_widget_set_visible(nc.icon, 0);
        c.gtk_widget_set_visible(nc.emblem, 0);
        c.gtk_widget_set_visible(nc.git, 0);
        c.gtk_widget_set_visible(nc.tag, 0);
        var text: [128:0]u8 = undefined;
        const label: [*:0]const u8 = if (std.fmt.bufPrintSentinel(&text, "{s}  ({d})", .{
            d.group_label[0..std.mem.len(@as([*:0]const u8, &d.group_label))],
            d.group_count,
        }, 0)) |v| v.ptr else |_| "group";
        c.gtk_label_set_text(@ptrCast(nc.label), label);
        c.gtk_widget_add_css_class(nc.label, "heading");
        c.gtk_widget_set_margin_start(root, 0);
        c.gtk_widget_set_margin_top(root, 4);
        c.gtk_widget_set_margin_bottom(root, 2);
        return;
    }
    c.gtk_widget_remove_css_class(nc.label, "heading");

    const step = tab.vs.step();
    c.gtk_widget_set_margin_start(root, @intCast(@as(u32, d.depth) * 18));
    c.gtk_widget_set_margin_top(root, step.row_pad);
    c.gtk_widget_set_margin_bottom(root, step.row_pad);
    const row = listedRow(d) orelse return showGone(nc, d);
    const e = row.entry;
    const dir = row.dir;

    // Expander vs stand-in spacer.
    const can_expand = e.tdir and !dir.flat;
    c.gtk_widget_set_visible(nc.expander, @intFromBool(can_expand));
    c.gtk_widget_set_visible(nc.spacer, @intFromBool(!can_expand));
    if (can_expand) {
        const expanded = tab.subdirByPath(d.path) != null;
        c.gtk_button_set_icon_name(@ptrCast(nc.expander), if (expanded) "pan-down-symbolic" else "pan-end-symbolic");
    }

    // Icon or thumbnail (async thumbs land via applyThumbTexture).
    c.gtk_widget_set_visible(nc.icon, 1);
    var thumb_pending = false;
    if (self.thumbLookup(tab.hc, d.path, e.*)) |tex| {
        c.gtk_image_set_from_paintable(@ptrCast(nc.icon), @ptrCast(tex));
        c.gtk_image_set_pixel_size(@ptrCast(nc.icon), step.icon_px);
    } else {
        thumb_pending = std.mem.eql(u8, e.kind, "file") and isPreviewMediaName(e.name);
        setEntryIcon(nc.icon, @ptrCast(@alignCast(tab.colview)), e.*, step.icon_px);
    }
    c.g_object_set_data(@ptrCast(@alignCast(root)), "sketerm-thumb-pending", if (thumb_pending) @as(?*anyopaque, @ptrFromInt(1)) else null);

    if (render_mod.emblemFor(self, tab, e.*)) |emblem| {
        var iz: [128:0]u8 = undefined;
        iconload.setImageIcon(nc.emblem, @ptrCast(@alignCast(tab.colview)), copyZ(@ptrCast(&iz), emblem), 12);
        c.gtk_widget_set_visible(nc.emblem, 1);
    } else {
        c.gtk_widget_set_visible(nc.emblem, 0);
    }

    var name_buf: [512:0]u8 = undefined;
    const nn = @min(e.name.len, name_buf.len - 1);
    @memcpy(name_buf[0..nn], e.name[0..nn]);
    name_buf[nn] = 0;
    if (self.fileColorFor(e.name)) |color| {
        const esc = c.g_markup_escape_text(&name_buf, -1);
        var mk: [640:0]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&mk, "<span foreground=\"{s}\">{s}</span>", .{
            color, std.mem.span(@as([*:0]const u8, @ptrCast(esc))),
        }, 0)) |m| {
            c.gtk_label_set_markup(@ptrCast(nc.label), m.ptr);
        } else |_| {
            c.gtk_label_set_text(@ptrCast(nc.label), &name_buf);
        }
        c.g_free(esc);
    } else {
        c.gtk_label_set_text(@ptrCast(nc.label), &name_buf);
    }

    // Version-control chip. The state travels the same daemon job on
    // every host, so a remote repository marks its rows identically.
    var git_tip: [512]u8 = undefined;
    applyGitBadge(nc, self.gitBadgeFor(tab, dir, e.*), self.gitTooltipFor(tab, dir, e.*, &git_tip));

    if (e.tags.len > 0) {
        var tag_z: [128:0]u8 = undefined;
        const ttxt = std.fmt.bufPrintSentinel(&tag_z, "[{s}]", .{e.tags}, 0) catch "";
        c.gtk_widget_remove_css_class(nc.tag, "dim-label");
        if (std.mem.indexOfAny(u8, e.tags, "<>&\"") == null) {
            var mk: [192:0]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&mk, "<span foreground=\"{s}\">[{s}]</span>", .{
                tagColorHex(e.tags), e.tags,
            }, 0)) |m| {
                c.gtk_label_set_markup(@ptrCast(nc.tag), m.ptr);
            } else |_| {
                c.gtk_label_set_text(@ptrCast(nc.tag), ttxt.ptr);
            }
        } else {
            c.gtk_label_set_text(@ptrCast(nc.tag), ttxt.ptr);
            c.gtk_widget_add_css_class(nc.tag, "dim-label");
        }
        c.gtk_widget_set_visible(nc.tag, 1);
    } else {
        c.gtk_widget_set_visible(nc.tag, 0);
    }

    // Live lookup for thumbnails and inline rename.
    noteNameCell(&tab.name_cells, self.allocator, d.path, root) catch {};
}

/// Record the cell now showing `key`, re-aiming the stored key at it.
///
/// Keys borrow the bound item's path, and a re-splice binds a row's new
/// item before its old one unbinds. `put` would keep the old item's key, and
/// that unbind leaves an entry naming another cell alone, so the key would
/// dangle once the old item is finalized and the next probe of that slot
/// faults (the 2026-10 sketerm-files SIGSEGVs, on git overlay refreshes).
fn noteNameCell(map: *std.StringHashMapUnmanaged(*c.GtkWidget), allocator: std.mem.Allocator, key: []const u8, cell: *c.GtkWidget) !void {
    const slot = try map.getOrPut(allocator, key);
    slot.key_ptr.* = key;
    slot.value_ptr.* = cell;
}

test "a rebound name cell's key survives the old item being freed" {
    const t = std.testing;
    var map: std.StringHashMapUnmanaged(*c.GtkWidget) = .empty;
    defer map.deinit(t.allocator);
    var old_item = "/repo/file".*;
    const new_item = "/repo/file".*;
    const old_cell: *c.GtkWidget = @ptrFromInt(0x1000);
    const new_cell: *c.GtkWidget = @ptrFromInt(0x2000);
    try noteNameCell(&map, t.allocator, &old_item, old_cell);
    try noteNameCell(&map, t.allocator, &new_item, new_cell);
    // The old item's unbind sees another cell and leaves the entry; then it is freed.
    @memset(&old_item, 0xAA);
    try t.expectEqual(new_cell, map.get("/repo/file").?);
    try t.expectEqual(@as(usize, @intFromPtr(&new_item)), @intFromPtr(map.getKey("/repo/file").?.ptr));
}

/// Paint (or clear) the version-control chip of a name cell.
///
/// Colour comes from libadwaita's status classes, never a hardcoded
/// hex, so light and dark themes both stay readable. Ignored entries
/// get no chip at all -- their NAME fades instead, which says
/// "deliberately not tracked" without competing with real changes.
/// The chip text is git's own column pair (`M.` staged, `.M` unstaged,
/// `MM` both), so staged and unstaged are distinguishable at a glance
/// and the tooltip spells the same thing out in words.
fn applyGitBadge(nc: *const NameCell, badge: ?gitstatus.Badge, tip: []const u8) void {
    for (GIT_CSS_CLASSES) |cls| c.gtk_widget_remove_css_class(nc.git, cls.ptr);
    c.gtk_widget_remove_css_class(nc.label, "dim-label");
    const b = badge orelse return c.gtk_widget_set_visible(nc.git, 0);
    if (b.dim_name) c.gtk_widget_add_css_class(nc.label, "dim-label");
    if (b.code_len == 0) return c.gtk_widget_set_visible(nc.git, 0);
    var gz: [8:0]u8 = undefined;
    const gtxt = std.fmt.bufPrintSentinel(&gz, "{s}", .{b.text()}, 0) catch "";
    c.gtk_label_set_text(@ptrCast(nc.git), gtxt.ptr);
    c.gtk_widget_add_css_class(nc.git, b.css.ptr);
    if (tip.len > 0) {
        var tz: [576:0]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&tz, "{s}", .{tip}, 0)) |t|
            c.gtk_widget_set_tooltip_text(nc.git, t.ptr)
        else |_|
            c.gtk_widget_set_tooltip_text(nc.git, null);
    } else c.gtk_widget_set_tooltip_text(nc.git, null);
    c.gtk_widget_set_visible(nc.git, 1);
}

/// Every class applyGitBadge can add, so a recycled cell is stripped
/// clean before the next one is applied.
const GIT_CSS_CLASSES = [_][:0]const u8{ "dim-label", "warning", "success", "error", "accent" };

fn onNameUnbind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ColCtx, user);
    const cell: *c.GtkColumnViewCell = @ptrCast(@alignCast(obj));
    const root = c.gtk_column_view_cell_get_child(cell) orelse return;
    if (c.g_object_get_data(@ptrCast(@alignCast(root)), "sketerm-item")) |dp| {
        const d: *ItemData = @ptrCast(@alignCast(dp));
        if (rowWidget(root)) |row| {
            if (c.g_object_get_data(@ptrCast(@alignCast(row)), "sketerm-item") == dp) {
                c.g_object_set_data(@ptrCast(@alignCast(row)), "sketerm-item", null);
                c.g_object_set_data(@ptrCast(@alignCast(row)), "sketerm-cellobj", null);
            }
        }
        if (d.kind == .entry) {
            if (ctx.tab.name_cells.get(d.path)) |w| {
                if (w == root) _ = ctx.tab.name_cells.remove(d.path);
            }
        }
    }
    c.g_object_set_data(@ptrCast(@alignCast(root)), "sketerm-item", null);
}

/// Themed icon for an entry, set onto an existing image (cells are
/// recycled). Same resolution rules as the grid tiles: kind first,
/// then the content type guessed FROM THE NAME.
fn setEntryIcon(img: *c.GtkWidget, anchor: *c.GtkWidget, e: Entry, px: i32) void {
    if (fileicon.folderIconName(e.kind, e.tdir)) |name| {
        var fz: [32:0]u8 = undefined;
        iconload.setImageIcon(img, anchor, copyZN(&fz, name), px);
        return;
    }
    var nz: [512:0]u8 = undefined;
    _ = copyZN(&nz, e.name);
    var uncertain: c.gboolean = 0;
    const ctype = c.g_content_type_guess(&nz, null, 0, &uncertain);
    if (ctype != null) {
        defer c.g_free(ctype);
        if (c.g_content_type_get_icon(ctype)) |gicon| {
            defer c.g_object_unref(gicon);
            iconload.setImageGicon(img, anchor, @ptrCast(gicon), px);
            return;
        }
    }
    var gz: [32:0]u8 = undefined;
    iconload.setImageIcon(img, anchor, copyZN(&gz, fileicon.GENERIC_ICON), px);
}

// ── data cells ───────────────────────────────────────────────────

fn onCellSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ColCtx, user);
    const cell: *c.GtkColumnViewCell = @ptrCast(@alignCast(obj));
    const label = c.gtk_label_new("");
    c.gtk_widget_add_css_class(label, "sketerm-fb-cell");
    c.gtk_widget_add_css_class(label, "dim-label");
    const xalign: f32 = switch (ctx.ref) {
        .fixed => |col| col.xalign(),
        else => 0,
    };
    c.gtk_label_set_xalign(@ptrCast(label), xalign);
    c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_label_set_max_width_chars(@ptrCast(label), 1);
    switch (ctx.ref) {
        .fixed => |col| if (col == .permissions or col == .octal)
            c.gtk_widget_add_css_class(label, "monospace"),
        else => {},
    }
    c.g_object_set_data(@ptrCast(@alignCast(label)), "sketerm-cellobj", @ptrCast(cell));
    c.gtk_column_view_cell_set_child(cell, label);
}

fn onCellBind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(ColCtx, user);
    const cell: *c.GtkColumnViewCell = @ptrCast(@alignCast(obj));
    const label = c.gtk_column_view_cell_get_child(cell) orelse return;
    const d = itemPayload(c.gtk_column_view_cell_get_item(cell)) orelse return;
    c.g_object_set_data(@ptrCast(@alignCast(label)), "sketerm-item", @ptrCast(d));
    zebraClass(label, d);
    if (d.kind == .group) {
        c.gtk_label_set_text(@ptrCast(label), "");
        return;
    }
    const row = listedRow(d) orelse return c.gtk_label_set_text(@ptrCast(label), "");
    const e = row.entry;
    const dir = row.dir;
    var buf: [256:0]u8 = undefined;
    switch (ctx.ref) {
        .fixed => |col| {
            var mode_buf: [16:0]u8 = undefined;
            var size_buf: [48:0]u8 = undefined;
            var items_buf: [32]u8 = undefined;
            var time_buf: [40:0]u8 = undefined;
            c.gtk_label_set_text(@ptrCast(label), render_mod.fixedCellText(dir, e.*, col, &buf, &mode_buf, &size_buf, &items_buf, &time_buf));
        },
        .attr => |i| {
            if (i >= ctx.tab.attr_columns.items.len) {
                c.gtk_label_set_text(@ptrCast(label), "");
                return;
            }
            var disp_buf: [256]u8 = undefined;
            const text = render_mod.columnCellText(ctx.tab, dir, e.*, ctx.tab.attr_columns.items[i], i, &disp_buf);
            c.gtk_label_set_text(@ptrCast(label), copyZ(@ptrCast(&buf), text));
        },
        .name => unreachable,
    }
}

fn onCellUnbind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, user: ?*anyopaque) callconv(.c) void {
    _ = user;
    const cell: *c.GtkColumnViewCell = @ptrCast(@alignCast(obj));
    const label = c.gtk_column_view_cell_get_child(cell) orelse return;
    c.g_object_set_data(@ptrCast(@alignCast(label)), "sketerm-item", null);
}

/// Zebra parity class, stamped on the internal ROW widget (two
/// parents above the cell child: cell node, then row node) so the
/// stripe spans the full row. The class is always maintained;
/// whether it PAINTS is the `sketerm-fb-zebra` class on the view
/// (toggled without a re-render). Every cell of a row stamps the
/// same verdict, which is idempotent.
fn zebraClass(w: *c.GtkWidget, d: *ItemData) void {
    const cell = c.gtk_widget_get_parent(w) orelse return;
    const row = c.gtk_widget_get_parent(cell) orelse return;
    if (d.kind == .entry and d.alt) {
        c.gtk_widget_add_css_class(row, "sketerm-fb-alt");
    } else {
        c.gtk_widget_remove_css_class(row, "sketerm-fb-alt");
    }
}

// ── CSS ──────────────────────────────────────────────────────────

const rename_selection_css =
    \\text.sketerm-fb-rename > selection {
    \\  background-color: @theme_selected_bg_color;
    \\  color: @theme_selected_fg_color;
    \\}
;

/// Density + zebra + rename-editor styling for the column view.
/// Installed once per process at APPLICATION priority, scoped to
/// the sketerm-fb-cv class.
pub fn installCss(any_widget: *c.GtkWidget) void {
    const css =
        \\columnview.sketerm-fb-cv > listview > row {
        \\  padding: 0;
        \\  min-height: 0;
        \\}
        \\columnview.sketerm-fb-cv > listview > row > cell {
        \\  padding: 0 6px;
        \\}
        \\columnview.sketerm-fb-cv > header > button {
        \\  padding: 4px 6px;
        \\}
        \\button.sketerm-fb-expander {
        \\  padding: 0;
        \\  margin: 0;
        \\  border: none;
        \\  min-width: 16px;
        \\  min-height: 16px;
        \\}
        \\columnview.sketerm-fb-cv.sketerm-fb-zebra > listview > row.sketerm-fb-alt:not(:selected):not(:hover) {
        \\  background: alpha(currentColor, 0.035);
        \\}
        \\columnview.sketerm-fb-cv > listview > row:hover:not(:selected) {
        \\  background: alpha(currentColor, 0.1);
        \\}
        \\columnview.sketerm-fb-cv > listview > row:selected,
        \\flowbox.sketerm-fb-flow > flowboxchild:selected {
        \\  background-color: @theme_selected_bg_color;
        \\  color: @theme_selected_fg_color;
        \\}
        \\columnview.sketerm-fb-cv > listview > row.sketerm-fb-drop,
        \\columnview.sketerm-fb-cv > listview > row.sketerm-fb-drop:hover,
        \\flowbox.sketerm-fb-flow > flowboxchild.sketerm-fb-drop,
        \\flowbox.sketerm-fb-flow > flowboxchild.sketerm-fb-drop:hover {
        \\  background-color: alpha(@theme_selected_bg_color, 0.35);
        \\  box-shadow: inset 0 0 0 2px @theme_selected_bg_color;
        \\  border-radius: 4px;
        \\}
        \\text.sketerm-fb-rename {
        \\  padding: 0 2px;
        \\  min-height: 0;
        \\  border-radius: 3px;
        \\  background-color: @theme_base_color;
        \\  color: @theme_text_color;
        \\  caret-color: @theme_text_color;
        \\}
    ++ rename_selection_css;
    cssutil.install("browser_colview", any_widget, css);
}

test "inline rename styles the text selection node" {
    try std.testing.expect(std.mem.indexOf(u8, rename_selection_css, "text.sketerm-fb-rename > selection") != null);
    try std.testing.expect(std.mem.indexOf(u8, rename_selection_css, "@theme_selected_bg_color") != null);
    try std.testing.expect(std.mem.indexOf(u8, rename_selection_css, "@theme_selected_fg_color") != null);
}

// ── rendering (model splice) ─────────────────────────────────────

/// Rebuild the item list for the tab's current listing state and
/// splice it into the store. Widgets are recycled by GTK; scroll
/// position is pinned across the splice for a same-listing render.
pub fn renderList(self: *BrowserView, tab: *BTab) void {
    // A live inline-rename editor cannot survive rebinding; cancel
    // it explicitly rather than trust focus-out to fire.
    if (self.inline_rename) |ir| {
        if (ir.tab == tab) @import("ops.zig").finishInlineRenameDeferred(ir, false);
    }
    const navigated = listingChanged(tab);
    const keep_scroll = if (navigated) null else scrollToKeep(tab);
    tab.rendering = true;
    defer tab.rendering = false;

    const cvw: *c.GtkWidget = @ptrCast(@alignCast(tab.colview));
    if (self.zebra) {
        c.gtk_widget_add_css_class(cvw, "sketerm-fb-zebra");
    } else {
        c.gtk_widget_remove_css_class(cvw, "sketerm-fb-zebra");
    }

    // Rows are described first, by value in a per-render arena, and only
    // the spliced window becomes GObjects: building all 50k of a big
    // folder's items on every render, to drop all but a few unchanged,
    // was most of its render cost.
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    var rows: RowList = .{ .arena = arena_state.allocator() };
    var alt = false;
    if (tab.vs.grouped) {
        buildGroupedItems(self, tab, &rows);
    } else {
        buildDirItems(self, tab, tab.root, 0, &rows, &alt);
    }
    const new_rows = rows.list.items;

    const old_n = itemCount(tab);
    const new_n: c.guint = @intCast(new_rows.len);

    // Visual ranges are positional. Keep them through content refreshes,
    // but commit before a different ordered set of identities takes over.
    if (tab.sel.anchor != null) {
        const unchanged = same_order: {
            if (old_n != new_n) break :same_order false;
            for (new_rows, 0..) |*nd, i| {
                const od = itemDataAt(tab, @intCast(i)) orelse break :same_order false;
                if (!sameStructuralItem(od, nd)) break :same_order false;
            }
            break :same_order true;
        };
        if (!unchanged) self.commitVisual(tab);
    }

    // Windowed splice: rows whose identity AND content are unchanged
    // keep their exact GObjects, so GTK never rebinds them — a
    // watch-delta storm on a busy directory repaints only the rows
    // that changed instead of flickering the whole listing and eating
    // the click under the cursor. Rows named by `changed_paths`
    // (structural deltas, fresh media values) are forced into the
    // window; `changed_all` widens it to everything.
    var prefix: c.guint = 0;
    var suffix: c.guint = 0;
    if (!tab.changed_all) {
        const lim = @min(old_n, new_n);
        while (prefix < lim) : (prefix += 1) {
            const od = itemDataAt(tab, prefix) orelse break;
            if (!reusableItem(tab, od, &new_rows[prefix])) break;
        }
        while (suffix < lim - prefix) : (suffix += 1) {
            const od = itemDataAt(tab, old_n - 1 - suffix) orelse break;
            if (!reusableItem(tab, od, &new_rows[new_n - 1 - suffix])) break;
        }
    }
    // Reused rows keep their item, but their entries may stand elsewhere now.
    const parity_moved = rebindReused(tab, new_rows, prefix, suffix, old_n, new_n);
    // The cursor's row is about to be replaced or removed.
    const focus_keep: ?FocusKeep = if (navigated) null else FocusKeep.capture(tab, prefix, old_n - suffix);

    if (prefix == 0 and suffix == 0) {
        // Full replacement: rebinding drops stale path→cell entries as
        // it goes, but cells that stay unbound would keep pointers to
        // freed items. Partial splices keep out-of-window cells bound
        // and valid, so their map entries must survive.
        tab.name_cells.clearRetainingCapacity();
    }
    var window: std.ArrayList(?*anyopaque) = .empty;
    defer window.deinit(self.allocator);
    window.ensureTotalCapacity(self.allocator, new_n - prefix - suffix) catch {};
    for (new_rows[prefix .. new_n - suffix]) |*row| {
        const obj = materialize(row) orelse continue;
        window.append(self.allocator, @ptrCast(obj)) catch c.g_object_unref(@as(?*anyopaque, @ptrCast(obj)));
    }
    c.g_list_store_splice(
        tab.store,
        prefix,
        old_n - prefix - suffix,
        window.items.ptr,
        @intCast(window.items.len),
    );
    for (window.items) |it| {
        if (it) |o| c.g_object_unref(@as(?*anyopaque, o));
    }
    tab.clearChanged();

    // Restore the path selection onto the new items.
    syncSelectionFromPaths(tab);
    // Kept rows whose parity flipped (an odd number of rows went in or
    // out above them) show their new stripe without being rebound.
    if (parity_moved) restampZebra(tab);
    if (focus_keep) |*k| k.restore(tab);

    if (keep_scroll) |value| restoreScroll(tab, value);
}

/// Push `tab.selected` (the path mirror) onto the GTK selection:
/// exactly the rows whose path is in the mirror end up selected. The
/// inverse of `syncSelectedMirror`.
pub fn syncSelectionFromPaths(tab: *BTab) void {
    const want = c.gtk_bitset_new_empty() orelse return;
    defer c.gtk_bitset_unref(want);
    const n = itemCount(tab);
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const d = itemDataAt(tab, i) orelse continue;
        if (d.kind == .entry and tab.selected.contains(d.path)) _ = c.gtk_bitset_add(want, i);
    }
    setSelection(tab, want);
}

fn sameStructuralItem(od: *const ItemData, nd: *const ItemData) bool {
    if (od.kind != nd.kind) return false;
    if (od.kind == .group) return od.group_id == nd.group_id;
    return od.depth == nd.depth and std.mem.eql(u8, od.path, nd.path);
}

/// Structural identity plus presentation/content decides GObject reuse.
/// Zebra parity is deliberately not part of it: a row's stripe follows
/// from its position, and rebinding every row below an insertion of an
/// odd number of rows just to repaint it was the expand "flash".
fn reusableItem(tab: *BTab, od: *ItemData, nd: *ItemData) bool {
    if (!sameStructuralItem(od, nd)) return false;
    if (od.kind == .group) {
        return od.group_count == nd.group_count and
            std.mem.eql(
                u8,
                std.mem.sliceTo(&od.group_label, 0),
                std.mem.sliceTo(&nd.group_label, 0),
            );
    }
    if (od.is_dir != nd.is_dir) return false;
    for (tab.changed_paths.items) |chp| {
        if (std.mem.eql(u8, chp, od.path)) return false;
    }
    return true;
}

test "visual row identity ignores content but distinguishes paths depth and headers" {
    const t = std.testing;
    const old = ItemData{ .allocator = t.allocator, .tab = undefined, .kind = .entry, .path = @constCast("/data/B") };
    var fresh = old;
    fresh.alt = true;
    fresh.is_dir = true;
    try t.expect(sameStructuralItem(&old, &fresh));
    fresh.path = @constCast("/data/C");
    try t.expect(!sameStructuralItem(&old, &fresh));
    fresh = old;
    fresh.depth = 1;
    try t.expect(!sameStructuralItem(&old, &fresh));
    fresh = old;
    fresh.kind = .group;
    fresh.group_id = 7;
    try t.expect(!sameStructuralItem(&old, &fresh));
    var header = fresh;
    header.group_count = 42;
    header.group_label[0] = 0;
    try t.expect(sameStructuralItem(&header, &fresh));
    header.group_id = 8;
    try t.expect(!sameStructuralItem(&header, &fresh));
}

test "visual render boundary commits structural changes but keeps content refreshes" {
    const opt_in = c.getenv("SKETERM_TEST_BROWSER_UI") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(opt_in), "1")) return error.SkipZigTest;
    const t = std.testing;
    try t.expect(c.gtk_init_check() != 0);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = @import("types.zig");
    var view = BrowserView{ .allocator = a, .pane = null };
    view.notebook = @ptrCast(c.gtk_notebook_new().?);
    _ = c.g_object_ref_sink(view.notebook);
    defer c.g_object_unref(view.notebook);
    view.status_label = @ptrCast(c.gtk_label_new(null).?);
    _ = c.g_object_ref_sink(view.status_label);
    defer c.g_object_unref(view.status_label);
    var hc = types.HostConn{ .view = &view, .host = null };
    var root = Dir{ .allocator = a, .path = @constCast("/data"), .view_id = 1 };
    const store = c.g_list_store_new(itemType()).?;
    const model = c.gtk_multi_selection_new(@ptrCast(store)).?; // takes store
    const cv = c.gtk_column_view_new(@ptrCast(model)).?; // takes model
    const scroller = c.gtk_scrolled_window_new().?;
    _ = c.g_object_ref_sink(scroller);
    defer c.g_object_unref(scroller);
    c.gtk_scrolled_window_set_child(@ptrCast(scroller), cv);
    var tab = BTab{
        .view = &view,
        .hc = &hc,
        .root = &root,
        .page = scroller,
        .listing_box = scroller,
        .colview = @ptrCast(cv),
        .tab_label = view.status_label,
        .store = store,
        .selmodel = @ptrCast(model),
        .scroller = scroller,
    };
    try view.tabs.append(a, &tab);
    const Change = enum { content, count, insert, reorder, delete_before, delete_anchor, empty, group, gone };
    for (std.enums.values(Change)) |change| {
        for (root.entries.items) |*e| e.deinit(a);
        root.entries.clearRetainingCapacity();
        for ([_][]const u8{ "A", "B", "C" }) |name|
            try root.entries.append(a, try types.testEntry(a, name, null));
        tab.vs.grouped = false;
        tab.selected.clear(a);
        renderList(&view, &tab);
        _ = tab.selected.add(a, "/data/B");
        _ = tab.selected.add(a, "/data/C");
        try tab.sel.saved.append(a, try a.dupe(u8, "/data/A"));
        tab.sel.anchor = 1;
        syncSelectionFromPaths(&tab);

        switch (change) {
            .content => {
                root.entries.items[1].size += 1;
                tab.changed_all = true; // even a full content resplice is not a reorder
            },
            .count => {
                root.entries.items[1].children = 5;
                refreshEntryRow(&view, &tab, 1, &root, 1);
                try t.expectEqual(@as(?c_int, 1), tab.sel.anchor);
            },
            .insert => try root.entries.insert(a, 1, try types.testEntry(a, "AA", null)),
            .reorder => std.mem.swap(Entry, &root.entries.items[1], &root.entries.items[2]),
            .delete_before, .delete_anchor => {
                const name: []const u8 = if (change == .delete_before) "A" else "B";
                selection.forgetDeleted(&tab, if (change == .delete_before) "/data/A" else "/data/B");
                root.del(name);
            },
            .empty => {
                selection.forgetDeleted(&tab, "/data");
                for (root.entries.items) |*e| e.deinit(a);
                root.entries.clearRetainingCapacity();
            },
            .group => tab.vs.grouped = true,
            .gone => try t.expect(@import("conn.zig").onDelta(&view, &hc,
                \\{"view":1,"gone":true}
            )),
        }
        renderList(&view, &tab);
        const content_only = change == .content or change == .count;
        try t.expectEqual(if (content_only) @as(?c_int, 1) else null, tab.sel.anchor);
        try t.expectEqual(@as(usize, if (content_only) 1 else 0), tab.sel.saved.items.len);
        const expected: usize = if (change == .empty or change == .gone) 0 else if (change == .delete_anchor) 1 else 2;
        try t.expectEqual(expected, tab.selected.items.len);
        try t.expectEqual(expected, countSelected(&tab));
        if (expected == 2) try t.expectEqualStrings("/data/B", tab.selected.items[0]);
        if (expected > 0) try t.expectEqualStrings("/data/C", tab.selected.items[expected - 1]);
        selection.commitVisual(&view, &tab);
    }
}

/// Give reused rows the zebra parity, and the place of the entry, that the
/// matching new items carry.
/// @return whether any reused row's parity changed.
fn rebindReused(tab: *BTab, new_rows: []const ItemData, prefix: c.guint, suffix: c.guint, old_n: c.guint, new_n: c.guint) bool {
    var moved = false;
    var i: c.guint = 0;
    while (i < prefix + suffix) : (i += 1) {
        const old_pos = if (i < prefix) i else old_n - 1 - (i - prefix);
        const new_pos = if (i < prefix) i else new_n - 1 - (i - prefix);
        const od = itemDataAt(tab, old_pos) orelse continue;
        const nd = &new_rows[new_pos];
        od.at = nd.at;
        if (od.alt != nd.alt) moved = true;
        od.alt = nd.alt;
    }
    return moved;
}

/// One render's rows, described by value before any becomes a GObject.
/// Paths live in `arena`; `materialize` gives a row its own copy.
const RowList = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(ItemData) = .empty,
};

/// A model item owning a copy of `row` (and of its path).
fn materialize(row: *const ItemData) ?*c.GObject {
    const d = row.allocator.create(ItemData) catch return null;
    d.* = row.*;
    if (row.path.len > 0) {
        d.path = row.allocator.dupe(u8, row.path) catch {
            row.allocator.destroy(d);
            return null;
        };
    }
    return newItem(d) orelse {
        if (d.path.len > 0) row.allocator.free(d.path);
        row.allocator.destroy(d);
        return null;
    };
}

fn appendEntryItem(
    self: *BrowserView,
    tab: *BTab,
    dir: *Dir,
    at: usize,
    depth: u32,
    alt: *bool,
    rows: *RowList,
) void {
    var full_buf: [4096]u8 = undefined;
    const e = dir.entries.items[at];
    const full = dir.fullPath(e, &full_buf) orelse return;
    rows.list.append(rows.arena, .{
        .allocator = self.allocator,
        .tab = tab,
        .kind = .entry,
        .path = rows.arena.dupe(u8, full) catch return,
        .at = at,
        .depth = @intCast(@min(depth, 64)),
        .is_dir = e.tdir,
        .alt = alt.*,
    }) catch return;
    alt.* = !alt.*;
}

fn buildDirItems(
    self: *BrowserView,
    tab: *BTab,
    dir: *Dir,
    depth: u32,
    rows: *RowList,
    alt: *bool,
) void {
    for (dir.entries.items, 0..) |*e, at| {
        if (!views.entryVisible(tab, e.*)) continue;
        appendEntryItem(self, tab, dir, at, depth, alt, rows);
        if (!e.tdir) continue;
        var buf: [4096]u8 = undefined;
        const child = dir.fullPath(e.*, &buf) orelse continue;
        const sub = tab.subdirByPath(child) orelse continue;
        if (sub.loaded) buildDirItems(self, tab, sub, depth + 1, rows, alt);
    }
}

fn appendGroupItem(self: *BrowserView, tab: *BTab, g: grouping.Group, count: usize, rows: *RowList) void {
    var d: ItemData = .{
        .allocator = self.allocator,
        .tab = tab,
        .kind = .group,
        .group_id = g.id,
        .group_count = count,
    };
    _ = std.fmt.bufPrintSentinel(&d.group_label, "{s}", .{g.label()}, 0) catch {
        d.group_label[0] = 0;
    };
    rows.list.append(rows.arena, d) catch {};
}

/// One group run of the root listing, for the header's count.
const GroupRun = struct { id: u64, count: usize };

/// Grouped rendering: one collapsible header item per bucket of the
/// ROOT listing. Entries are already sorted by the bucket key, so a
/// run ends exactly when the bucket id changes. Zebra parity resets
/// at every header so the stripes stay in phase per group.
fn buildGroupedItems(self: *BrowserView, tab: *BTab, rows: *RowList) void {
    const now_ms = profile.milliTimestamp();
    var runs: std.ArrayList(GroupRun) = .empty;
    defer runs.deinit(self.allocator);
    for (tab.root.entries.items) |e| {
        if (!views.entryVisible(tab, e)) continue;
        const g = views.groupFor(tab, e, now_ms);
        if (runs.items.len > 0 and runs.items[runs.items.len - 1].id == g.id) {
            runs.items[runs.items.len - 1].count += 1;
            continue;
        }
        runs.append(self.allocator, .{ .id = g.id, .count = 1 }) catch return;
    }
    var run: usize = 0;
    var last_id: ?u64 = null;
    var alt = false;
    for (tab.root.entries.items, 0..) |*e, at| {
        if (!views.entryVisible(tab, e.*)) continue;
        const g = views.groupFor(tab, e.*, now_ms);
        if (last_id == null or last_id.? != g.id) {
            last_id = g.id;
            const count = if (run < runs.items.len) runs.items[run].count else 0;
            run += 1;
            appendGroupItem(self, tab, g, count, rows);
            alt = false;
        }
        if (views.groupCollapsed(tab, g.id)) continue;
        appendEntryItem(self, tab, tab.root, at, 0, &alt, rows);
        if (e.tdir) {
            var buf: [4096]u8 = undefined;
            if (dirChildLoaded(tab, tab.root, e.*, &buf)) |sub|
                buildDirItems(self, tab, sub, 1, rows, &alt);
        }
    }
}

fn dirChildLoaded(tab: *BTab, dir: *Dir, e: Entry, buf: *[4096]u8) ?*Dir {
    const child = dir.fullPath(e, buf) orelse return null;
    const sub = tab.subdirByPath(child) orelse return null;
    return if (sub.loaded) sub else null;
}

// ── scroll preservation ──────────────────────────────────────────

/// Whether this render shows a different listing than the last one (a
/// navigation: scroll and cursor start over at the top).
fn listingChanged(tab: *BTab) bool {
    var hasher = std.hash.Wyhash.init(0);
    if (tab.hc.host) |h| hasher.update(h);
    hasher.update(":");
    hasher.update(tab.root.path);
    const hash = hasher.final();
    if (hash == tab.scroll_path_hash) return false;
    tab.scroll_path_hash = hash;
    return true;
}

/// The scroll position to pin across the rebuild.
fn scrollToKeep(tab: *BTab) ?f64 {
    const vadj = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(tab.scroller))) orelse return null;
    const value = c.gtk_adjustment_get_value(vadj);
    return if (value > 0) value else null;
}

/// The scroller of what `tab` shows, rows or tiles.
fn shownScroller(tab: *const BTab) *c.GtkWidget {
    return if (tab.view_mode == .icons) tab.flow_scroller orelse tab.scroller else tab.scroller;
}

/// How far down `tab` is scrolled.
fn scrolledTo(tab: *const BTab) f64 {
    const vadj = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(shownScroller(tab)))) orelse return 0;
    return c.gtk_adjustment_get_value(vadj);
}

/// Where `tab` is scrolled to, for `holdPlace`: past every value at the end,
/// which is the end in a lower window as well.
pub fn placeOf(tab: *const BTab) f64 {
    const vadj = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(shownScroller(tab)))) orelse return 0;
    const value = c.gtk_adjustment_get_value(vadj);
    const end = c.gtk_adjustment_get_upper(vadj) - c.gtk_adjustment_get_page_size(vadj);
    return if (value > 0 and value > end - 1) std.math.floatMax(f64) else value;
}

/// Keep `tab` at `value`, its `placeOf` before it went to another window,
/// through its first frames there. GTK moves the list in them: its
/// anchor row keeps its share of a height that is another now, the row that
/// gets the focus is brought on screen, and of the rows that the first render
/// replaced it only guesses the places.
pub fn holdPlace(tab: *BTab, value: f64) void {
    const held = tab.view.allocator.create(HeldPlace) catch return;
    held.* = .{ .allocator = tab.view.allocator, .value = value };
    tab.held_place = c.gtk_widget_add_tick_callback(shownScroller(tab), @ptrCast(&onHeldTick), @ptrCast(held), cast.destroyCtx(HeldPlace));
}

/// A key in the list scrolls it from now on: its first frames in a window can
/// be slow ones, and Home came back from the top. An id that is gone is none to GTK.
pub fn releasePlace(tab: *BTab) void {
    if (tab.held_place != 0) c.gtk_widget_remove_tick_callback(shownScroller(tab), tab.held_place);
    tab.held_place = 0;
}

/// Owned by its tick callback, which goes with the scroller.
const HeldPlace = struct {
    allocator: std.mem.Allocator,
    value: f64,
    /// Enough for the layout and the render after a move, and over before
    /// anybody turns a wheel there.
    frames: u8 = 8,
};

fn onHeldTick(scroller: *c.GtkWidget, _: ?*c.GdkFrameClock, user: ?*anyopaque) callconv(.c) c.gboolean {
    const held = cast.userData(HeldPlace, user);
    const vadj = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(scroller))) orelse return 0;
    c.gtk_adjustment_set_value(vadj, held.value);
    held.frames -= 1;
    return @intFromBool(held.frames > 0);
}

// ── keyboard cursor preservation ─────────────────────────────────

/// GTK's keyboard cursor across a splice that replaces or removes the
/// item of the focused row.
///
/// GtkListBase tracks the cursor by item. Once that item leaves the
/// store the focused row widget goes with it, the window is left
/// without focus, and the next grab (`refocusListingIfLost`, or GTK's
/// own) lands on a stale tracker position -- row 0 -- and scrolls there:
/// the "collapse/refresh sends me back to the top" bug. The cursor is
/// put back on the same path, else its nearest surviving ancestor row
/// (a collapsed parent), else the same position, all without scrolling.
pub const FocusKeep = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    pos: c.guint = 0,

    /// Capture the cursor when its row lies in the replaced window
    /// [`lo`, `hi`) of the current store; null when the splice leaves
    /// it alone (GTK then follows it by itself) or the listing does
    /// not hold keyboard focus.
    pub fn capture(tab: *BTab, lo: c.guint, hi: c.guint) ?FocusKeep {
        const f = focusedItem(tab) orelse return null;
        if (f.pos < lo or f.pos >= hi) return null;
        var k: FocusKeep = .{ .pos = f.pos };
        if (f.data.kind == .entry and f.data.path.len <= k.buf.len) {
            @memcpy(k.buf[0..f.data.path.len], f.data.path);
            k.len = f.data.path.len;
        }
        return k;
    }

    pub fn restore(self: *const FocusKeep, tab: *BTab) void {
        const n = itemCount(tab);
        if (n == 0) return;
        const pos = cursorTarget(self.buf[0..self.len], tab.root.path, self.pos, n, tab, positionForPath);
        scrollToFixed(tab, pos, c.GTK_LIST_SCROLL_FOCUS);
        // The splice took the focused widget with it; the listing held
        // focus a moment ago, so it takes it back. GTK scrolls on a
        // grab only when the cursor position changes, and it was just
        // set, so the viewport stays put.
        const cvw: *c.GtkWidget = @ptrCast(@alignCast(tab.colview));
        if (c.gtk_widget_get_state_flags(cvw) & c.GTK_STATE_FLAG_FOCUS_WITHIN == 0)
            _ = c.gtk_widget_grab_focus(cvw);
    }
};

/// Where a displaced cursor goes: the row of `path`, else of its nearest
/// ancestor below `root`, else `old_pos` clamped to the `n` rows.
fn cursorTarget(
    path: []const u8,
    root: []const u8,
    old_pos: c.guint,
    n: c.guint,
    ctx: anytype,
    comptime lookup: fn (@TypeOf(ctx), []const u8) ?c.guint,
) c.guint {
    var p = path;
    while (p.len > root.len and std.mem.startsWith(u8, p, root)) {
        if (lookup(ctx, p)) |pos| return pos;
        p = std.fs.path.dirname(p) orelse break;
    }
    return @min(old_pos, n - 1);
}

test "a displaced cursor goes to its path, then its nearest row ancestor, then its old position" {
    const t = std.testing;
    const Rows = struct {
        names: []const []const u8,
        fn lookup(self: *const @This(), path: []const u8) ?c.guint {
            for (self.names, 0..) |name, i| if (std.mem.eql(u8, name, path)) return @intCast(i);
            return null;
        }
    };
    const rows = Rows{ .names = &.{ "/r/a", "/r/b", "/r/b/x", "/r/c" } };
    try t.expectEqual(@as(c.guint, 2), cursorTarget("/r/b/x", "/r", 9, 4, &rows, Rows.lookup));
    // A collapsed parent: the child row is gone, the directory row stays.
    try t.expectEqual(@as(c.guint, 1), cursorTarget("/r/b/y/z", "/r", 3, 4, &rows, Rows.lookup));
    // Gone without a row ancestor (the root itself is not a row).
    try t.expectEqual(@as(c.guint, 3), cursorTarget("/r/zz", "/r", 7, 4, &rows, Rows.lookup));
    try t.expectEqual(@as(c.guint, 0), cursorTarget("/r/zz", "/r", 0, 4, &rows, Rows.lookup));
    // A group header (no path) keeps its position.
    try t.expectEqual(@as(c.guint, 2), cursorTarget("", "/r", 2, 4, &rows, Rows.lookup));
    // The filesystem root as the listing root.
    const top = Rows{ .names = &.{ "/etc", "/usr" } };
    try t.expectEqual(@as(c.guint, 1), cursorTarget("/usr/lib/x", "/", 0, 2, &top, Rows.lookup));
}

const ScrollKeep = struct {
    allocator: std.mem.Allocator,
    adj: *c.GtkAdjustment,
    value: f64,
};

/// Re-assert the captured value from an idle: the splice's clamp
/// happens during the next layout, which runs before idles.
fn restoreScroll(tab: *BTab, value: f64) void {
    const vadj = c.gtk_scrolled_window_get_vadjustment(@ptrCast(@alignCast(tab.scroller))) orelse return;
    const ctx = tab.view.allocator.create(ScrollKeep) catch return;
    ctx.* = .{ .allocator = tab.view.allocator, .adj = vadj, .value = value };
    _ = c.g_object_ref(@as(?*anyopaque, @ptrCast(vadj)));
    _ = c.g_idle_add(@ptrCast(&scrollKeepIdle), @ptrCast(ctx));
}

fn scrollKeepIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const ctx = cast.userData(ScrollKeep, user);
    c.gtk_adjustment_set_value(ctx.adj, ctx.value);
    c.g_object_unref(@as(?*anyopaque, @ptrCast(ctx.adj)));
    ctx.allocator.destroy(ctx);
    return 0;
}
