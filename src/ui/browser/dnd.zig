//! Shared file-browser drag payloads and COPY/MOVE negotiation.

const std = @import("std");
const c = @import("../../c.zig").c;
const appendAlwaysQuoted = @import("../../util/shellquote.zig").appendAlwaysQuoted;
const hostEq = @import("../../filebrowser/paths.zig").hostEq;
const parseSpec = @import("../../filebrowser/paths.zig").parseSpec;
const BTab = @import("types.zig").BTab;
const cast = @import("../../util/cast.zig");
const oproots = @import("oproots.zig");
const nav = @import("nav.zig");
const dragout = @import("../../filebrowser/dragout.zig");
const dragspecs = @import("../dragspecs.zig");
const export_ = @import("dragout.zig");

const Origin = struct {
    active: bool = false,
    local: bool = true,
    mixed: bool = false,
    host_len: usize = 0,
    host: [512]u8 = undefined,
};

var origin: Origin = .{};

fn strvType() c.GType {
    return c.g_strv_get_type();
}

pub fn useSelection(selected: []const []u8, dragged: []const u8) bool {
    if (selected.len <= 1) return false;
    for (selected) |path| if (std.mem.eql(u8, path, dragged)) return true;
    return false;
}

pub fn clearDragSelection(tab: *BTab) void {
    for (tab.drag_selected.items) |path| tab.view.allocator.free(path);
    tab.drag_selected.clearRetainingCapacity();
}

/// Snapshot a selected row before GtkMultiSelection handles the press.
pub fn armSelection(tab: *BTab, dragged: []const u8) void {
    clearDragSelection(tab);
    if (!tab.selected.actsOnAll(dragged)) return;
    for (tab.selected.items) |path| {
        const copy = tab.view.allocator.dupe(u8, path) catch {
            clearDragSelection(tab);
            return;
        };
        tab.drag_selected.append(tab.view.allocator, copy) catch {
            tab.view.allocator.free(copy);
            clearDragSelection(tab);
            return;
        };
    }
}

fn setOrigin(specs: []const [:0]u8) void {
    origin = .{};
    origin.active = true;
    var first = true;
    for (specs) |spec| {
        const loc = parseSpec(spec);
        const host: ?[]const u8 = if (loc.current_host) null else loc.host;
        if (first) {
            first = false;
            if (host == null) continue;
            const remote = host.?;
            if (remote.len > origin.host.len) {
                origin.active = false;
                return;
            }
            origin.local = false;
            origin.host_len = remote.len;
            @memcpy(origin.host[0..remote.len], remote);
            continue;
        }
        if (!hostEq(sourceHost(), host)) origin.mixed = true;
    }
}

fn normalizedSpec(allocator: std.mem.Allocator, tab: *BTab, raw: []const u8) ![:0]u8 {
    const loc = parseSpec(raw);
    const path = loc.path;
    const host: ?[]const u8 = if (loc.current_host) tab.hc.host else loc.host;
    if (host) |remote| {
        return std.fmt.allocPrintSentinel(allocator, "{s}:{s}", .{ remote, path }, 0);
    }
    return allocator.dupeSentinel(u8, path, 0);
}

pub fn clearOrigin() void {
    origin.active = false;
}

fn sourceHost() ?[]const u8 {
    if (origin.local) return null;
    return origin.host[0..origin.host_len];
}

pub fn preferredAction(internal: bool, same_host: bool, mods: c.GdkModifierType) c.GdkDragAction {
    if (mods & c.GDK_CONTROL_MASK != 0) return c.GDK_ACTION_COPY;
    if (mods & c.GDK_SHIFT_MASK != 0) return c.GDK_ACTION_MOVE;
    return if (internal and same_host) c.GDK_ACTION_MOVE else c.GDK_ACTION_COPY;
}

fn targetAction(target: *c.GtkDropTarget, tab: *BTab) c.GdkDragAction {
    const mods = c.gtk_event_controller_get_current_event_state(@ptrCast(target));
    return preferredAction(origin.active, origin.active and !origin.mixed and hostEq(sourceHost(), tab.hc.host), mods);
}

fn onTargetMotion(target: *c.GtkDropTarget, x: f64, y: f64, user: ?*anyopaque) callconv(.c) c.GdkDragAction {
    const tab = cast.userData(BTab, user);
    const action = targetAction(target, tab);
    c.g_object_set_data(@ptrCast(@alignCast(target)), "sketerm-drop-action", @ptrFromInt(@as(usize, @intCast(action))));
    if (hoverOf(target)) |hover| setHover(tab, hover(tab, x, y));
    return action;
}

fn onTargetLeave(target: *c.GtkDropTarget, user: ?*anyopaque) callconv(.c) void {
    if (hoverOf(target) == null) return;
    clearHover(cast.userData(BTab, user));
}

/// Resolve the folder row or tile a drop at (x, y) would land IN, or
/// null when it would land in the tab's own directory. What it returns
/// is the widget that gets the highlight class.
pub const HoverFn = *const fn (tab: *BTab, x: f64, y: f64) ?*c.GtkWidget;

/// CSS class carried by the one folder row/tile a drag is over.
pub const DROP_CLASS = "sketerm-fb-drop";

fn hoverOf(target: *c.GtkDropTarget) ?HoverFn {
    const raw = c.g_object_get_data(@ptrCast(@alignCast(target)), "sketerm-drop-hover") orelse return null;
    return @ptrCast(@alignCast(raw));
}

/// Move the drop highlight to `widget` (null clears it). The tab owns a
/// reference to the highlighted widget: a listing re-render during the
/// drag can unparent the row, and the class must still come off it
/// rather than off freed memory.
fn setHover(tab: *BTab, widget: ?*c.GtkWidget) void {
    if (tab.drop_hover == widget) return;
    if (tab.drop_hover) |old| {
        c.gtk_widget_remove_css_class(old, DROP_CLASS);
        c.g_object_unref(@as(?*anyopaque, old));
    }
    tab.drop_hover = widget;
    if (widget) |w| {
        _ = c.g_object_ref(@as(?*anyopaque, w));
        c.gtk_widget_add_css_class(w, DROP_CLASS);
    }
}

/// Drop the highlight: on leave, on drop, and at tab teardown.
pub fn clearHover(tab: *BTab) void {
    setHover(tab, null);
}

/// A drop target for one of the browser's surfaces. `hover` names the
/// folder under the pointer for the listing surfaces (rows, tiles), so
/// the drag shows WHERE it will land; surfaces whose whole widget is
/// one destination (a crumb, a tab label) pass null.
pub fn newTarget(tab: *BTab, hover: ?HoverFn) *c.GtkDropTarget {
    const target = c.gtk_drop_target_new(c.G_TYPE_INVALID, c.GDK_ACTION_COPY | c.GDK_ACTION_MOVE);
    var types = [_]c.GType{ c.G_TYPE_STRING, strvType() };
    c.gtk_drop_target_set_gtypes(target, &types, types.len);
    if (hover) |h| c.g_object_set_data(@ptrCast(@alignCast(target)), "sketerm-drop-hover", @ptrCast(@constCast(h)));
    _ = c.g_signal_connect_data(target, "enter", @ptrCast(&onTargetMotion), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(target, "motion", @ptrCast(&onTargetMotion), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(target, "leave", @ptrCast(&onTargetLeave), @ptrCast(tab), null, c.G_CONNECT_DEFAULT);
    return target.?;
}

pub fn dropAction(target: *c.GtkDropTarget, tab: *BTab) c.GdkDragAction {
    // The drop is landing: the highlight has said all it had to say.
    clearHover(tab);
    if (c.gtk_drop_target_get_current_drop(target)) |drop| {
        if (c.gdk_drop_get_drag(drop)) |drag| {
            const selected = c.gdk_drag_get_selected_action(drag);
            if (selected & c.GDK_ACTION_MOVE != 0) return c.GDK_ACTION_MOVE;
            if (selected & c.GDK_ACTION_COPY != 0) return c.GDK_ACTION_COPY;
        }
    }
    if (c.g_object_get_data(@ptrCast(@alignCast(target)), "sketerm-drop-action")) |raw|
        return @intCast(@intFromPtr(raw));
    return targetAction(target, tab);
}

pub fn configureSource(source: *c.GtkDragSource) void {
    c.gtk_drag_source_set_actions(source, c.GDK_ACTION_COPY | c.GDK_ACTION_MOVE);
    _ = c.g_signal_connect_data(source, "drag-end", @ptrCast(&onDragEnd), null, null, c.G_CONNECT_DEFAULT);
}

fn onDragEnd(_: *c.GtkDragSource, _: ?*c.GdkDrag, _: c.gboolean, _: ?*anyopaque) callconv(.c) void {
    clearOrigin();
}

/// Whether files of `tab` can be dragged at all: never while they are picked for a dialog.
pub fn draggable(tab: *BTab) bool {
    const pk = tab.view.picker orelse return true;
    return !pk.suppress_ops;
}

/// What a drag of `dragged` carries. Every drag source of the browser asks here.
pub fn provider(tab: *BTab, dragged: []const u8) ?*c.GdkContentProvider {
    if (!draggable(tab)) return null;
    @import("selection.zig").dropBand(tab);
    const allocator = tab.view.allocator;
    const raw_paths = if (useSelection(tab.drag_selected.items, dragged))
        tab.drag_selected.items
    else
        tab.selected.items;
    const selected = useSelection(raw_paths, dragged);
    const roots = if (selected) oproots.collect(allocator, tab, raw_paths) catch return null else null;
    defer if (roots) |owned| allocator.free(owned);
    const paths: []const []u8 = if (roots) |owned| owned else raw_paths;
    const count: usize = if (selected) paths.len else 1;
    const specs = allocator.alloc([:0]u8, count) catch return null;
    defer allocator.free(specs);
    var made: usize = 0;
    defer for (specs[0..made]) |spec| allocator.free(spec);

    for (0..count) |i| {
        const path = if (selected) paths[i] else dragged;
        specs[i] = normalizedSpec(allocator, tab, path) catch return null;
        made += 1;
    }

    var value: c.GValue = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&value, strvType());
    defer c.g_value_unset(&value);
    const builder = c.g_strv_builder_new() orelse return null;
    defer c.g_strv_builder_unref(builder);
    for (specs) |spec| c.g_strv_builder_add(builder, spec.ptr);
    c.g_value_take_boxed(&value, @ptrCast(c.g_strv_builder_end(builder)));
    const vector_provider = c.gdk_content_provider_new_for_value(&value);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    // Quoted whatever the count. A lone spec used to travel bare, and
    // a terminal pane pastes this flavor VERBATIM -- so a name with a
    // space landed as two arguments and a name with a newline
    // submitted its tail as a command line, while the same drag of two
    // rows was quoted. `ValueIter` decodes both spellings, so the one
    // rule is the safe one.
    dragout.appendQuotedSpecs(&text, allocator, specs) catch {
        c.g_object_unref(vector_provider);
        return null;
    };
    text.append(allocator, 0) catch {
        c.g_object_unref(vector_provider);
        return null;
    };
    const text_provider = c.gdk_content_provider_new_typed(c.G_TYPE_STRING, text.items.ptr);
    const facts = describe(allocator, tab, specs) catch {
        c.g_object_unref(vector_provider);
        c.g_object_unref(text_provider);
        return null;
    };
    defer facts.deinit(allocator);
    const specs_provider = dragspecs.provider(facts.records);
    // Other applications get files: file:// URIs (remote entries are
    // fetched into a local staging copy on their first request).
    const files_provider = export_.newProvider(allocator, facts.sources, @ptrCast(tab.view), .{});
    // Order matters: the browser's own targets match the quoted string
    // first (unlike GStrv it also crosses process boundaries, and the
    // same decoder handles both); the specs flavor is what sketerm's
    // file-list targets prefer; the file list is for everyone else.
    var providers = [_]?*c.GdkContentProvider{ text_provider, vector_provider, specs_provider, files_provider };
    var n: usize = 0;
    for (providers) |p| if (p != null) {
        providers[n] = p;
        n += 1;
    };
    const combined = c.gdk_content_provider_new_union(&providers, n);
    setOrigin(specs);
    clearDragSelection(tab);
    return combined;
}

/// What a drag says about its specs beyond the strings: each entry's
/// kind and, for the file export, its host, path and listing facts.
const Facts = struct {
    records: [][:0]u8,
    sources: []export_.Source,

    fn deinit(self: Facts, allocator: std.mem.Allocator) void {
        for (self.records) |r| allocator.free(r);
        allocator.free(self.records);
        allocator.free(self.sources);
    }
};

/// The returned sources borrow from `specs`.
fn describe(allocator: std.mem.Allocator, tab: *BTab, specs: []const [:0]u8) !Facts {
    const records = try allocator.alloc([:0]u8, specs.len);
    var made: usize = 0;
    errdefer {
        for (records[0..made]) |r| allocator.free(r);
        allocator.free(records);
    }
    const sources = try allocator.alloc(export_.Source, specs.len);
    errdefer allocator.free(sources);
    for (specs, 0..) |spec, i| {
        const loc = parseSpec(spec);
        const host: ?[]const u8 = if (loc.current_host) null else loc.host;
        const fp = fingerprint(tab, host, loc.path);
        records[i] = try dragout.encodeRecord(allocator, if (fp.is_dir) .dir else .file, spec);
        made += 1;
        sources[i] = .{ .host = host, .path = loc.path, .fp = fp };
    }
    return .{ .records = records, .sources = sources };
}

/// What `tab`'s listing says about `path` on `host` (null = local); all
/// zero when the entry is not listed there (no facts: never reused).
pub fn fingerprint(tab: *BTab, host: ?[]const u8, path: []const u8) dragout.Fingerprint {
    // Listing facts exist only for entries of this tab's own host.
    const entry = if (hostEq(host, tab.hc.host)) nav.entryForPath(tab, path) else null;
    const e = entry orelse return .{ .size = 0, .mtime_ms = 0, .is_dir = false };
    return .{
        .size = e.size,
        .mtime_ms = e.mtime_ms,
        .is_dir = std.mem.eql(u8, e.kind, "dir") or e.tdir,
    };
}

pub const ValueIter = struct {
    allocator: std.mem.Allocator,
    strv: c.GStrv = null,
    single: ?[]const u8 = null,
    index: usize = 0,
    quoted_pos: usize = 0,
    decoded: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, value: *c.GValue) ValueIter {
        if (c.g_type_check_value_holds(value, strvType()) != 0) {
            const boxed = c.g_value_get_boxed(value) orelse return .{ .allocator = allocator };
            const strv: c.GStrv = @ptrCast(@alignCast(boxed));
            return .{ .allocator = allocator, .strv = strv };
        }
        const raw = c.g_value_get_string(value) orelse return .{ .allocator = allocator };
        return .{ .allocator = allocator, .single = std.mem.span(@as([*:0]const u8, @ptrCast(raw))) };
    }

    pub fn deinit(self: *ValueIter) void {
        self.decoded.deinit(self.allocator);
    }

    pub fn next(self: *ValueIter) ?[]const u8 {
        if (self.single) |single| {
            if (single.len == 0 or single[0] != '\'') {
                if (self.index != 0) return null;
                self.index = 1;
                return single;
            }
            while (self.quoted_pos < single.len and single[self.quoted_pos] == ' ') self.quoted_pos += 1;
            if (self.quoted_pos >= single.len or single[self.quoted_pos] != '\'') return null;
            self.quoted_pos += 1;
            self.decoded.clearRetainingCapacity();
            while (self.quoted_pos < single.len) {
                if (std.mem.startsWith(u8, single[self.quoted_pos..], "'\\''")) {
                    self.decoded.append(self.allocator, '\'') catch return null;
                    self.quoted_pos += 4;
                    continue;
                }
                if (single[self.quoted_pos] == '\'') {
                    self.quoted_pos += 1;
                    return self.decoded.items;
                }
                self.decoded.append(self.allocator, single[self.quoted_pos]) catch return null;
                self.quoted_pos += 1;
            }
            return null;
        }
        if (self.strv == null) return null;
        const raw = self.strv[self.index];
        if (raw == null) return null;
        self.index += 1;
        return std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
    }
};

test "dragging a selected member carries the whole selection" {
    const selected = [_][]u8{ @constCast("/a"), @constCast("/b") };
    try std.testing.expect(useSelection(&selected, "/a"));
    try std.testing.expect(!useSelection(&selected, "/c"));
    try std.testing.expect(!useSelection(selected[0..1], "/a"));
}

test "drag action follows modifiers and host topology" {
    try std.testing.expectEqual(@as(c.GdkDragAction, @intCast(c.GDK_ACTION_MOVE)), preferredAction(true, true, 0));
    try std.testing.expectEqual(@as(c.GdkDragAction, @intCast(c.GDK_ACTION_COPY)), preferredAction(true, false, 0));
    try std.testing.expectEqual(@as(c.GdkDragAction, @intCast(c.GDK_ACTION_COPY)), preferredAction(true, true, c.GDK_CONTROL_MASK));
    try std.testing.expectEqual(@as(c.GdkDragAction, @intCast(c.GDK_ACTION_MOVE)), preferredAction(true, false, c.GDK_SHIFT_MASK));
    try std.testing.expectEqual(@as(c.GdkDragAction, @intCast(c.GDK_ACTION_COPY)), preferredAction(false, false, 0));
}

test "quoted fallback preserves multiple specs and apostrophes" {
    const t = std.testing;
    var value: c.GValue = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&value, c.G_TYPE_STRING);
    defer c.g_value_unset(&value);
    c.g_value_set_string(&value, "'/a one' 'box:/b'\\''two'");
    var it = ValueIter.init(t.allocator, &value);
    defer it.deinit();
    try t.expectEqualStrings("/a one", it.next().?);
    try t.expectEqualStrings("box:/b'two", it.next().?);
    try t.expect(it.next() == null);
}

test "a lone spec is quoted too, and decodes back to itself" {
    const t = std.testing;
    // What `provider` now writes for ONE row whose name has a space
    // and a newline. A terminal pane pastes this text verbatim, so an
    // unquoted spelling submitted everything past the newline.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(t.allocator);
    try appendAlwaysQuoted(&text, t.allocator, "/tmp/od d\nrm -rf x");
    try text.append(t.allocator, 0);
    try t.expectEqualStrings("'/tmp/od d\nrm -rf x'", text.items[0 .. text.items.len - 1]);

    var value: c.GValue = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&value, c.G_TYPE_STRING);
    defer c.g_value_unset(&value);
    c.g_value_set_string(&value, text.items.ptr);
    var it = ValueIter.init(t.allocator, &value);
    defer it.deinit();
    try t.expectEqualStrings("/tmp/od d\nrm -rf x", it.next().?);
    try t.expect(it.next() == null);
}

test "strv payload preserves every selected spec" {
    const t = std.testing;
    var value: c.GValue = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&value, strvType());
    defer c.g_value_unset(&value);
    const builder = c.g_strv_builder_new() orelse return error.OutOfMemory;
    defer c.g_strv_builder_unref(builder);
    c.g_strv_builder_add(builder, "/a one");
    c.g_strv_builder_add(builder, "box:/b");
    c.g_value_take_boxed(&value, @ptrCast(c.g_strv_builder_end(builder)));
    var it = ValueIter.init(t.allocator, &value);
    defer it.deinit();
    try t.expectEqualStrings("/a one", it.next().?);
    try t.expectEqualStrings("box:/b", it.next().?);
    try t.expect(it.next() == null);
}
