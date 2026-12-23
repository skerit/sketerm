//! Layout persistence and tab-tree building — collect/save/load of
//! window layouts, closed-tab capture/restore, tree-model verification,
//! and the paned-ratio plumbing — split out of window.zig. Functions
//! keep the owning *Window receiver and are aliased back into Window.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const pathZ = @import("../util/pathz.zig").pathZ;
const readfile = @import("../util/readfile.zig");
const logActionError = winmod.logActionError;
const layout_mod = @import("../layout.zig");
const Pane = @import("pane.zig").Pane;
const winmod = @import("window.zig");
const Window = winmod.Window;
const PaneTree = winmod.PaneTree;
const tab_effects = @import("tab_effects.zig");
const muxtabs = @import("muxtabs.zig");
const picker = @import("picker.zig");
const fpicker = @import("../filebrowser/picker.zig");
const splitratio = @import("splitratio.zig");

/// Per-GtkPaned divider state. Owned by the paned's qdata (`SPLIT_KEY`,
/// freed at finalize) and borrowed, notify-free, by its notify and map
/// handlers. The fraction in `tracker` is the split's source of truth:
/// see `splitratio.zig` for why GtkPaned's own integer position cannot be.
pub const PanedRatioCtx = struct {
    allocator: std.mem.Allocator,
    tracker: splitratio.Tracker,
};

const SPLIT_KEY = "sketerm-split-ratio";

/// A GtkPaned for a pane split that holds `ratio` of its space for the
/// start child across resizes, clamps and remaps.
pub fn newSplitPaned(allocator: std.mem.Allocator, orientation: c_uint, ratio: f32) !*c.GtkWidget {
    const ctx = try allocator.create(PanedRatioCtx);
    ctx.* = .{ .allocator = allocator, .tracker = splitratio.Tracker.init(ratio) };
    const paned = c.gtk_paned_new(orientation);
    c.g_object_set_data_full(@ptrCast(paned), SPLIT_KEY, ctx, @ptrCast(cast.destroyCtx(PanedRatioCtx)));
    c.gtk_paned_set_resize_start_child(@ptrCast(paned), 1);
    c.gtk_paned_set_resize_end_child(@ptrCast(paned), 1);
    c.gtk_paned_set_shrink_start_child(@ptrCast(paned), 0);
    c.gtk_paned_set_shrink_end_child(@ptrCast(paned), 0);
    // Wide handle so GtkPaned honours CSS min-width on the separator
    // (gives us the gutter around the line).
    c.gtk_paned_set_wide_handle(@ptrCast(paned), 1);
    // Stretch to fill the container: a paned in a Box wrapper otherwise
    // takes its natural size only.
    c.gtk_widget_set_hexpand(@ptrCast(paned), 1);
    c.gtk_widget_set_vexpand(@ptrCast(paned), 1);
    // GtkPaned notifies all three from one freeze/thaw inside its
    // size_allocate, before it lays the children out, so a position set
    // here takes effect in that same allocation. min/max-position are
    // watched too because a resize or a child's minimum changing can
    // leave the position itself untouched.
    for ([_][*:0]const u8{ "notify::position", "notify::min-position", "notify::max-position" }) |sig| {
        _ = c.g_signal_connect_data(paned, sig, @ptrCast(&onPanedNotify), ctx, null, c.G_CONNECT_DEFAULT);
    }
    _ = c.g_signal_connect_data(paned, "map", @ptrCast(&onPanedMap), ctx, null, c.G_CONNECT_DEFAULT);
    return paned;
}

/// The fraction a split paned holds, or null for a paned not made by
/// `newSplitPaned`.
pub fn splitRatioOf(paned: *c.GtkWidget) ?f32 {
    const raw = c.g_object_get_data(@ptrCast(paned), SPLIT_KEY) orelse return null;
    const ctx = cast.userData(PanedRatioCtx, raw);
    return @floatCast(ctx.tracker.ratio);
}

/// One split's live geometry, as the `split-geometry` verification
/// command reports it.
pub const SplitGeometry = struct {
    vertical: bool,
    ratio: f32,
    position: c_int,
    /// Allocated extents of the start and end children along the split.
    start: c_int,
    end: c_int,
    /// Centre of the handle in the window surface's coordinates (what a
    /// pointer on that surface reports), for driving a drag.
    handle_x: f64,
    handle_y: f64,
    /// Label and menu centres in surface coordinates for each visible leaf titlebar.
    titles: [2]?TitleGeometry,

    const TitleGeometry = struct { id: u32, x: f64, y: f64, menu_x: f64, menu_y: f64 };

    fn title(node: PaneTree.Node) ?TitleGeometry {
        const pane = switch (node) {
            .leaf => |p| p,
            .split => return null,
        };
        const bar = pane.titlebar.box orelse return null;
        if (c.gtk_widget_get_mapped(bar) == 0) return null;
        const label = surfaceCenter(@ptrCast(@alignCast(pane.titlebar.label orelse return null))) orelse return null;
        // Pane builds the hamburger as the first child of the titlebar.
        const menu = surfaceCenter(c.gtk_widget_get_first_child(bar) orelse return null) orelse return null;
        return .{ .id = pane.id, .x = label.x, .y = label.y, .menu_x = menu.x, .menu_y = menu.y };
    }
};

/// A widget's box in its surface's coordinates (what a pointer on that
/// surface reports).
pub fn surfaceBox(widget: *c.GtkWidget) ?c.graphene_rect_t {
    const native = c.gtk_widget_get_native(widget) orelse return null;
    var box: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(widget, @ptrCast(@alignCast(native)), &box) == 0) return null;
    var sx: f64 = 0;
    var sy: f64 = 0;
    c.gtk_native_get_surface_transform(native, &sx, &sy);
    box.origin.x += @floatCast(sx);
    box.origin.y += @floatCast(sy);
    return box;
}

/// The centre of `surfaceBox`.
pub fn surfaceCenter(widget: *c.GtkWidget) ?c.graphene_point_t {
    const box = surfaceBox(widget) orelse return null;
    return .{ .x = box.origin.x + box.size.width / 2, .y = box.origin.y + box.size.height / 2 };
}

/// The splits of `pane`'s tab, depth-first, into `out`. @return how many.
pub fn splitGeometry(self: *Window, pane: *Pane, out: []SplitGeometry) usize {
    const page = winmod.tabPageForPane(self, pane) orelse return 0;
    const tree = Window.tabTreeOf(page) orelse return 0;
    const Collect = struct {
        out: []SplitGeometry,
        n: usize = 0,
        fn visit(ctx: *@This(), sp: *PaneTree.Split) void {
            if (ctx.n == ctx.out.len) return;
            const v = sp.view orelse return;
            const paned: *c.GtkWidget = @ptrCast(@alignCast(v));
            const vertical = sp.orientation == .vertical;
            const pos = c.gtk_paned_get_position(@ptrCast(paned));
            const w: f32 = @floatFromInt(c.gtk_widget_get_width(paned));
            const h: f32 = @floatFromInt(c.gtk_widget_get_height(paned));
            const local: c.graphene_point_t = if (vertical)
                .{ .x = w / 2, .y = @floatFromInt(pos) }
            else
                .{ .x = @floatFromInt(pos), .y = h / 2 };
            var at: c.graphene_point_t = local;
            var sx: f64 = 0;
            var sy: f64 = 0;
            if (c.gtk_widget_get_native(paned)) |native| {
                _ = c.gtk_widget_compute_point(paned, @ptrCast(@alignCast(native)), &local, &at);
                c.gtk_native_get_surface_transform(native, &sx, &sy);
            }
            // The handle starts where the start child ends; a few pixels
            // in lands on it whatever its width.
            const nudge: f64 = 2;
            ctx.out[ctx.n] = .{
                .vertical = vertical,
                .ratio = splitRatioOf(paned) orelse sp.ratio,
                .position = pos,
                .start = extentOf(c.gtk_paned_get_start_child(@ptrCast(paned)), vertical),
                .end = extentOf(c.gtk_paned_get_end_child(@ptrCast(paned)), vertical),
                .handle_x = sx + at.x + (if (vertical) 0 else nudge),
                .handle_y = sy + at.y + (if (vertical) nudge else 0),
                .titles = .{ SplitGeometry.title(sp.children[0]), SplitGeometry.title(sp.children[1]) },
            };
            ctx.n += 1;
        }
        fn extentOf(w: ?*c.GtkWidget, vertical: bool) c_int {
            const x = w orelse return 0;
            return if (vertical) c.gtk_widget_get_height(x) else c.gtk_widget_get_width(x);
        }
    };
    var col: Collect = .{ .out = out };
    tree.forEachSplit(&col, Collect.visit);
    return col.n;
}

/// Spawn a new tab from a layout TabSpec (used on --restore). `at_end`
/// forces an append so a multi-tab restore keeps its saved order.
pub fn newTabFromSpec(self: *Window, spec: @import("../layout.zig").TabSpec, at_end: bool) !void {
    try validateTree(spec.tree);
    const title_z = try self.allocator.dupeSentinel(u8, spec.title, 0);
    defer self.allocator.free(title_z);
    var model_root: PaneTree.Node = undefined;
    const root_widget = try buildTreeWidget(self, spec.tree, &model_root);
    const wrapper = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_vexpand(wrapper, 1);
    c.gtk_widget_set_hexpand(wrapper, 1);
    c.gtk_box_append(@ptrCast(wrapper), root_widget);

    const page = self.appendOrInsertTab(wrapper, model_root, at_end);
    c.adw_tab_page_set_title(page, title_z.ptr);
    c.adw_tab_page_set_tooltip(page, title_z.ptr);
    // Re-arm the user-rename lock so OSC titles can't stomp a
    // deliberately named tab.
    if (restoresTitleLocked(spec.title_locked)) {
        c.g_object_set_data(@ptrCast(@alignCast(page)), "sketerm-title-locked", @ptrCast(page));
        // Its sessions are new after a reboot: the title is how their
        // peers find their aliases (and waiting mail) again.
        winmod.syncSessionTitles(self, page);
    }
    if (spec.pinned) c.adw_tab_view_set_page_pinned(self.tab_view, page, 1);
    if (spec.color) |col_str| {
        if (Window.parseHexRGB(col_str)) |col| self.setTabColor(page, col);
    }
    tab_effects.setTabSettings(page, .{
        .show_activity = spec.show_activity,
        .warn_inactive = spec.warn_inactive,
    });
    // A restored/duplicated warn-tab starts clean: the warning is edge-
    // triggered on activity→silence, so it stays quiet until the tab
    // actually produces output and then falls silent. Nothing to anchor.
}

/// Re-apply a PaneSpec's saved shader state: preset by name
/// first, then the explicit path pick, then a sticky clear.
pub fn restorePaneShader(self: *Window, pane: *Pane, p: @import("../layout.zig").PaneSpec) void {
    if (p.shader_preset.len > 0) {
        if (self.applyShaderPresetByName(pane, p.shader_preset)) return;
    }
    if (p.custom_shader.len > 0)
        _ = pane.setCustomShader(p.custom_shader, self.config.custom_shader_animation, true)
    else if (p.shader_cleared)
        pane.clearShader();
}

/// Build the widget subtree for a layout spec, producing the
/// matching model node in `node_out` (valid only on success).
pub fn buildTreeWidget(self: *Window, tree: @import("../layout.zig").Tree, node_out: *PaneTree.Node) !*c.GtkWidget {
    switch (tree) {
        .pane => |p| {
            // Durable LOCAL mux pane: reattach (or recreate under
            // the same name) instead of spawning a local PTY. A
            // failed daemon falls through to the plain spawn below
            // so startup never wedges on a layout. REMOTE mux panes
            // never connect here — ssh/udp to a dead host would
            // freeze the whole GUI (this runs on the main loop);
            // they spawn the local placeholder below and reattach
            // asynchronously (startMuxRestoreJob).
            if (p.mux_session.len > 0 and p.mux_host.len == 0) {
                if (muxtabs.restoreMuxPane(self, p)) |pane| {
                    restorePaneShader(self, pane, p);
                    return finishPaneRestore(self, pane, p, node_out);
                } else |err| {
                    std.debug.print(
                        "sketerm: mux restore '{s}' failed ({s}) — spawning local shell\n",
                        .{ p.mux_session, @errorName(err) },
                    );
                }
            }

            if (p.command.len == 0) return error.EmptyCommand;

            // Resolve profile (if any) so we can honour profile.shell
            // override before constructing argv.
            const profile: ?*const @import("../config.zig").Profile = if (p.profile.len > 0)
                self.findProfile(p.profile)
            else
                null;
            const profile_shell: ?[]const u8 = if (profile) |pr| pr.settings.shell else null;

            var argv_buf = try self.allocator.alloc([*:0]const u8, p.command.len);
            defer self.allocator.free(argv_buf);
            var arg_owners: std.ArrayList([:0]u8) = .empty;
            defer {
                for (arg_owners.items) |s| self.allocator.free(s);
                arg_owners.deinit(self.allocator);
            }
            try arg_owners.ensureTotalCapacity(self.allocator, p.command.len);
            for (p.command, 0..) |cmd, i| {
                const eff_cmd = restoredArg(i, cmd, profile_shell);
                const z = try self.allocator.allocSentinel(u8, eff_cmd.len, 0);
                arg_owners.appendAssumeCapacity(z);
                @memcpy(z, eff_cmd);
                argv_buf[i] = z.ptr;
            }

            // Convert argv to slices for the wire spawn. The restored
            // local pane becomes a daemon-backed session (the unified
            // model) — the factory tracks it in panes/terminals.
            var argv_slices: std.ArrayList([]const u8) = .empty;
            defer argv_slices.deinit(self.allocator);
            for (argv_buf) |a| try argv_slices.append(self.allocator, std.mem.span(a));

            const settings = self.config.profileSettings(p.profile);
            const pane = try self.daemonSpawnPane(.{
                .argv = argv_slices.items,
                .cwd = p.cwd,
                .term = settings.term_env,
                .color_term = settings.color_term_env,
                .login_shell = settings.login_shell,
                .si = self.shellIntegrationFor(argv_buf[0]),
                .profile = profile,
            });
            pane.setSpawnArgv(argv_buf);
            pane.setUnrestoredMux(p.mux_session, p.mux_host, p.cwd);
            // Restore extras the base factory doesn't cover: per-pane
            // font-size override + explicit shader preset/clear.
            if (p.font_size != null)
                self.applyPaneConfig(pane, .{ .profile = profile, .font_size_override = p.font_size });
            restorePaneShader(self, pane, p);

            // Remote durable pane: the local shell above is a live
            // placeholder; the reattach runs off the main loop and
            // swaps in when (if) the host answers.
            if (p.mux_session.len > 0 and p.mux_host.len > 0)
                muxtabs.startMuxRestoreJob(self, pane, p);
            return finishPaneRestore(self, pane, p, node_out);
        },
        .split => |s| {
            if (s.children.len != 2) return error.InvalidLayout;
            const orientation: c_uint = if (s.orientation == .horizontal)
                @intCast(c.GTK_ORIENTATION_HORIZONTAL)
            else
                @intCast(c.GTK_ORIENTATION_VERTICAL);
            const split_node = try self.allocator.create(PaneTree.Split);
            errdefer self.allocator.destroy(split_node);
            const paned = try newSplitPaned(self.allocator, orientation, splitRatio(s.ratio));
            errdefer discardFloatingWidget(paned);
            var first_node: PaneTree.Node = undefined;
            var second_node: PaneTree.Node = undefined;
            const first = try buildTreeWidget(self, s.children[0], &first_node);
            c.gtk_paned_set_start_child(@ptrCast(paned), first);
            errdefer discardUnplacedTree(self, first_node);
            const second = try buildTreeWidget(self, s.children[1], &second_node);
            c.gtk_paned_set_end_child(@ptrCast(paned), second);
            split_node.* = .{
                .orientation = if (s.orientation == .horizontal) .horizontal else .vertical,
                .ratio = splitRatio(s.ratio),
                .children = .{ first_node, second_node },
                .view = paned,
            };
            node_out.* = .{ .split = split_node };
            return paned;
        },
    }
}

fn discardFloatingWidget(widget: *c.GtkWidget) void {
    _ = c.g_object_ref_sink(widget);
    c.g_object_unref(widget);
}

/// Unlist a completed sibling before its unattached GtkPaned is destroyed.
fn discardUnplacedTree(self: *Window, node: PaneTree.Node) void {
    switch (node) {
        .leaf => |pane| {
            if (muxtabs.muxRestoreJobFor(self, pane.id)) |job| {
                job.canceled = true;
                muxtabs.removeMuxRestoreJob(self, job);
            }
            self.unlistPane(pane);
        },
        .split => |sp| {
            for (sp.children) |child| discardUnplacedTree(self, child);
            self.allocator.destroy(sp);
        },
    }
}

fn finishPaneRestore(self: *Window, pane: *Pane, p: layout_mod.PaneSpec, node_out: *PaneTree.Node) *c.GtkWidget {
    // Browser face: reattach with the saved internal tabs.
    if (p.browser != null or p.browser_tabs.len > 0) {
        const browser_mod = @import("browser.zig");
        const restored = if (p.browser) |state|
            browser_mod.BrowserView.attachState(self.allocator, pane, state)
        else
            browser_mod.BrowserView.attach(self.allocator, pane, p.browser_tabs[0]);
        if (restored) |bv| {
            self.installBrowserHooks(bv);
            if (p.browser == null) {
                for (p.browser_tabs[1..]) |tp| _ = bv.newTabSpec(tp);
            }
        } else |err| {
            std.debug.print("sketerm: browser restore failed: {s}\n", .{@errorName(err)});
        }
    }

    // Web face: reopen the saved address. A blank tab (no url)
    // still gets the face back, with its address bar focused.
    if (p.web) |wstate| {
        const webface = @import("webface.zig");
        // A browser can hold several pages; page 0 is attached
        // the ordinary way and the group rebuilds the rest with
        // their nesting.
        const first = firstWebPage(wstate);
        if (webface.WebFace.attachContainer(self.allocator, pane, first.url, first.container)) |wf| {
            wf.applyRestoredZoom(first.zoom_level_x100);
            if (first.scroll) |s| wf.applyRestoredScroll(s.x, s.y);
            if (@import("webgroup.zig").Group.fromPane(pane)) |g|
                g.restorePages(wstate);
        } else |err| {
            std.debug.print("sketerm: web restore failed: {s}\n", .{@errorName(err)});
        }
    }

    // Editor face: reopen the saved files (async loads).
    if (p.editor) |estate| {
        if (estate.files.len > 0) {
            _ = @import("editorview.zig").EditorView.attachState(self.allocator, pane, estate) catch |err| {
                std.debug.print("sketerm: editor restore failed: {s}\n", .{@errorName(err)});
            };
        }
    }

    node_out.* = .{ .leaf = pane };
    return pane.widget();
}

/// Each snapshot owns its strings until eviction or the end of a restore attempt.
pub const ClosedTabs = struct {
    const Snapshot = struct {
        tab: winmod.ClosedTab,
        arena: std.heap.ArenaAllocator,
    };

    ring: std.ArrayList(Snapshot) = .empty,

    fn push(self: *ClosedTabs, gpa: std.mem.Allocator, tab: winmod.ClosedTab) void {
        var storage = std.heap.ArenaAllocator.init(gpa);
        const arena = storage.allocator();
        const copy: winmod.ClosedTab = .{
            .title = arena.dupe(u8, tab.title) catch "Tab",
            .cwd = if (tab.cwd) |cwd| arena.dupe(u8, cwd) catch null else null,
            .profile_name = if (tab.profile_name) |name| arena.dupe(u8, name) catch null else null,
        };
        if (self.ring.items.len == MAX_CLOSED_TABS) self.ring.orderedRemove(0).arena.deinit();
        self.ring.append(gpa, .{ .tab = copy, .arena = storage }) catch storage.deinit();
    }

    pub fn deinit(self: *ClosedTabs, gpa: std.mem.Allocator) void {
        for (self.ring.items) |entry| entry.arena.deinit();
        self.ring.deinit(gpa);
        self.* = .{};
    }
};

/// Snapshot a tab into the recently-closed ring before its panes
/// are torn down. Stores title + first-pane cwd + active profile.
/// Splits aren't preserved — the restore spawns a single shell.
pub fn captureClosedTab(self: *Window, page: *c.AdwTabPage, root: *c.GtkWidget) void {
    const title = c.adw_tab_page_get_title(page);
    var entry: winmod.ClosedTab = .{
        .title = if (title == null) "Tab" else std.mem.span(@as([*:0]const u8, @ptrCast(title))),
    };
    for (self.panes.items) |p| {
        if (winmod.widgetIsAncestor(root, p.widget())) {
            entry.cwd = p.terminal.cwd;
            entry.profile_name = p.active_profile;
            break;
        }
    }
    self.closed.push(self.allocator, entry);
}

/// How many closed tabs the restore ring remembers.
pub const MAX_CLOSED_TABS: usize = 16;

/// Pop the most-recently-closed tab and respawn it with its
/// captured title / cwd / profile. No-op when the ring is empty.
pub fn restoreLastClosed(self: *Window) void {
    const snapshot = self.closed.ring.pop() orelse return;
    defer snapshot.arena.deinit();
    const entry = snapshot.tab;
    var title_buf: [256:0]u8 = undefined;
    const n = @min(entry.title.len, title_buf.len);
    @memcpy(title_buf[0..n], entry.title[0..n]);
    title_buf[n] = 0;
    const title_z: ?[*:0]const u8 = if (entry.title.len > 0) @ptrCast(&title_buf) else null;
    const pane = self.spawnShellPaneOpts(entry.cwd, entry.profile_name) catch |err| {
        std.debug.print("sketerm: restore-closed-tab spawn failed: {s}\n", .{@errorName(err)});
        return;
    };
    // Wrap pane.widget() in a Box so layout reparenting works the
    // same as addTabWithProfile does.
    const wrapper = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_hexpand(wrapper, 1);
    c.gtk_widget_set_vexpand(wrapper, 1);
    c.gtk_box_append(@ptrCast(wrapper), pane.widget());
    const adw_page = self.appendOrInsertTab(wrapper, .{ .leaf = pane }, false);
    const title_for_page: [*:0]const u8 = title_z orelse "Tab";
    c.adw_tab_page_set_title(adw_page, title_for_page);
    c.adw_tab_page_set_tooltip(adw_page, title_for_page);
    _ = c.gtk_widget_grab_focus(@ptrCast(pane.surface.area));
}

/// Load the default last.json and rebuild tabs from it.
pub fn loadLayoutDefault(self: *Window) !bool {
    const path = try layout_mod.defaultSavePath(self.allocator);
    defer self.allocator.free(path);
    return restoreLastFile(self, path, winmod.showToast);
}

fn restoreLastFile(self: *Window, path: []const u8, comptime notify: fn (*Window, []const u8) void) !bool {
    var incomplete = false;
    defer if (incomplete) {
        self.save_on_close = false;
        notify(self, "Restore incomplete. Autosave is off to protect last.json. Use Save Layout to keep changes.");
    };

    var parsed = layout_mod.load(self.allocator, path) catch |err| {
        std.debug.print("sketerm: cannot load layout from {s}: {s}\n", .{ path, @errorName(err) });
        var buf: [4096]u8 = undefined;
        const z = try pathZ(&buf, path);
        const rc = c.access(z, c.F_OK);
        incomplete = rc == 0 or std.posix.errno(rc) != .NOENT;
        return false;
    };
    defer parsed.deinit();

    const count = restoreTabsWithTree(self, parsed.value) catch |err| {
        incomplete = true;
        return err;
    };
    // Never replace a recoverable last.json with only the surviving tabs.
    if (count < parsed.value.tabs.len) {
        incomplete = true;
        std.debug.print("sketerm: restored {d}/{d} tabs; preserving {s} on exit\n", .{ count, parsed.value.tabs.len, path });
    }
    return count != 0;
}

pub fn loadLayoutFromPath(self: *Window, path: []const u8) !bool {
    if (std.mem.endsWith(u8, path, ".layout")) {
        return loadLayoutSimple(self, path);
    }
    var parsed = layout_mod.load(self.allocator, path) catch |err| {
        std.debug.print("sketerm: cannot load layout from {s}: {s}\n", .{ path, @errorName(err) });
        return false;
    };
    defer parsed.deinit();
    return try restoreTabsWithTree(self, parsed.value) != 0;
}

/// Spawn every TabSpec, then re-apply the saved tab-tree nesting +
/// collapse state (tree-style tabs). Nesting is applied AFTER all
/// tabs exist so a parent index can point anywhere in the batch;
/// indexes are batch-relative, which also keeps `--layout` appends
/// (load into a window that already has tabs) correct.
fn restoreTabsWithTree(self: *Window, layout: layout_mod.Layout) !usize {
    const specs = layout.tabs;
    const pages = try self.allocator.alloc(?*c.AdwTabPage, specs.len);
    defer self.allocator.free(pages);
    for (specs, pages) |tab, *page| {
        self.last_created_page = null;
        self.newTabFromSpec(tab, true) catch |err| {
            std.debug.print("sketerm: load tab '{s}' failed: {s}\n", .{ tab.title, @errorName(err) });
        };
        page.* = self.last_created_page;
    }
    if (applySavedNesting(&self.tab_forest, specs, pages)) self.forestChanged();
    const result = restoredPages(pages, layout.selected_tab);
    if (result.selected) |page| c.adw_tab_view_set_selected_page(self.tab_view, page);
    return result.count;
}

fn restoredPages(pages: []const ?*c.AdwTabPage, selected: ?u32) struct { count: usize, selected: ?*c.AdwTabPage } {
    var count: usize = 0;
    for (pages) |page| {
        if (page != null) count += 1;
    }
    return .{
        .count = count,
        .selected = if (selected) |idx| (if (idx < pages.len) pages[idx] else null) else null,
    };
}

/// Re-apply a restored batch's saved nesting and collapse state;
/// `pages[i]` is tab i's page, or null when it failed to spawn. A
/// parent index that is out of range, names a failed tab or would
/// close a cycle leaves that tab a root. @return whether the forest
/// changed.
pub fn applySavedNesting(forest: anytype, specs: []const layout_mod.TabSpec, pages: anytype) bool {
    var changed = false;
    for (specs, 0..) |tab, i| {
        if (i >= pages.len) break;
        const page = pages[i] orelse continue;
        if (tab.tree_parent) |pi| {
            if (pi < pages.len) {
                if (pages[pi]) |parent| {
                    forest.reparent(page, parent, .last) catch {};
                    changed = true;
                }
            }
        }
        if (tab.collapsed) {
            forest.setCollapsed(page, true);
            changed = true;
        }
    }
    return changed;
}

pub fn loadLayoutSimple(self: *Window, path: []const u8) !bool {
    const layout_simple = @import("../layout_simple.zig");
    const bytes = (try readfile.sized(self.allocator, path, layout_simple.MAX_FILE_BYTES)) orelse {
        std.debug.print("sketerm: cannot read {s} (missing, empty or over {d} bytes)\n", .{ path, layout_simple.MAX_FILE_BYTES });
        return false;
    };
    defer self.allocator.free(bytes);
    var parsed = layout_simple.parse(self.allocator, bytes) catch |err| {
        std.debug.print("sketerm: parse {s}: {s}\n", .{ path, @errorName(err) });
        return false;
    };
    defer parsed.deinit();
    return try restoreTabsWithTree(self, parsed.value) != 0;
}

/// Build a Layout snapshot of the current window state.
/// Caller must arena-free or otherwise track strings.
pub fn collectLayout(self: *Window, arena: std.mem.Allocator) !layout_mod.Layout {
    var tabs: std.ArrayList(layout_mod.TabSpec) = .empty;
    // Pages in the order they were SERIALIZED, which is what
    // `tree_parent` indexes — the loop below skips tabs (no root
    // widget, or a tab whose every pane is transient), so a view
    // position is NOT a saved-array index. Writing one where the other
    // is read nested restored children under the wrong parent.
    var kept: std.ArrayList(*c.AdwTabPage) = .empty;
    defer kept.deinit(arena);
    const selected = c.adw_tab_view_get_selected_page(self.tab_view);
    var selected_tab: ?u32 = null;
    const n_pages = c.adw_tab_view_get_n_pages(self.tab_view);
    var i: c_int = 0;
    while (i < n_pages) : (i += 1) {
        const page = c.adw_tab_view_get_nth_page(self.tab_view, i);
        const wrapper = c.adw_tab_page_get_child(page);
        const root = c.gtk_widget_get_first_child(@ptrCast(wrapper));
        if (root == null) return error.MissingChild;

        const title_cstr = c.adw_tab_page_get_title(page);
        const title = if (title_cstr != null) std.mem.span(@as([*:0]const u8, @ptrCast(title_cstr))) else "";

        verifyTreeModel(self, page.?, root.?);
        // Model-based serialization (correct even while zoomed);
        // widget walk only as fallback for a missing model.
        // Only a wholly transient tab may be omitted. An error must
        // abort the snapshot before the atomic replacement.
        const tree = if (Window.tabTreeOf(page.?)) |t|
            (try modelTreeToLayout(self, arena, t.root)) orelse continue
        else
            (try collectTree(self, arena, root.?)) orelse continue;
        if (page == selected) selected_tab = @intCast(tabs.items.len);
        try tabs.append(arena, .{
            .title = try arena.dupe(u8, title),
            .tree = tree,
            .pinned = c.adw_tab_page_get_pinned(page) != 0,
            .color = if (Window.tabColorOf(page.?)) |col| try tabColorHex(arena, col) else null,
            .title_locked = c.g_object_get_data(@ptrCast(@alignCast(page)), "sketerm-title-locked") != null,
            .show_activity = tab_effects.tabSettings(page.?).show_activity,
            .warn_inactive = tab_effects.tabSettings(page.?).warn_inactive,
            // Tree-style tabs: `tree_parent` is patched in below, once
            // every kept tab has an index; a parent can sit AFTER its
            // child in view order, so it cannot be resolved here.
            .tree_parent = null,
            .collapsed = self.tab_forest.isCollapsed(page.?),
        });
        try kept.append(arena, page.?);
    }
    // Second pass: parent pointers become indices into `tabs` (see
    // Forest.parentIndices for why a view position will not do).
    const parents = try arena.alloc(?u32, kept.items.len);
    self.tab_forest.parentIndices(kept.items, parents);
    for (parents, 0..) |p, idx| tabs.items[idx].tree_parent = p;
    return .{ .version = 2, .tabs = try tabs.toOwnedSlice(arena), .selected_tab = selected_tab };
}

/// A pane that PRESENTS a view it did not create — today only a
/// DevTools inspector, minted by the helper's `devtools_show` — has no
/// restorable state at all: `WebFace.paneState` would answer with an
/// empty address (the face has no url of its own), so the pane would
/// come back as a blank web pane. The inspector's own page is already
/// serialized by the pane that owns it, and a next-launch helper knows
/// nothing about the old view id, so the honest snapshot omits the
/// pane entirely and lets its split collapse onto the sibling.
fn isTransientFace(p: *Pane) bool {
    const group = @import("webgroup.zig").Group.fromPane(p) orelse return false;
    return onlyInspectors(group.pages.items);
}

fn onlyInspectors(pages: anytype) bool {
    for (pages) |page| if (!page.face.attached) return false;
    return pages.len != 0;
}

/// Null when the subtree holds nothing worth restoring (see
/// `isTransientFace`); a split with one surviving child collapses to
/// that child.
pub fn collectTree(self: *Window, arena: std.mem.Allocator, w: *c.GtkWidget) !?layout_mod.Tree {
    const is_paned = c.g_type_check_instance_is_a(
        @ptrCast(@alignCast(w)),
        c.gtk_paned_get_type(),
    ) != 0;
    if (is_paned) {
        const start = c.gtk_paned_get_start_child(@ptrCast(w)) orelse return error.MissingChild;
        const end = c.gtk_paned_get_end_child(@ptrCast(w)) orelse return error.MissingChild;
        const orientation = c.gtk_orientable_get_orientation(@ptrCast(@alignCast(w)));
        const ratio = splitRatioOf(w) orelse 0.5;
        const first = try collectTree(self, arena, start);
        const second = try collectTree(self, arena, end);
        return joinSplit(
            arena,
            if (orientation == c.GTK_ORIENTATION_HORIZONTAL) .horizontal else .vertical,
            ratio,
            first,
            second,
        );
    }

    // Leaf — find the Pane that owns this widget.
    for (self.panes.items) |p| {
        if (@intFromPtr(p.widget()) == @intFromPtr(w)) {
            if (isTransientFace(p)) return null;
            return .{ .pane = try paneSpec(self, arena, p) };
        }
    }
    return error.PaneNotFound;
}

/// Serialize one pane's restore state (cwd, command, profile,
/// shader, mux session) — shared by the model- and widget-based
/// layout walkers.
pub fn paneSpec(self: *Window, arena: std.mem.Allocator, p: *Pane) !layout_mod.PaneSpec {
    {
        {
            // OSC 7 cwd if the shell reported it, else "/". (The shell
            // runs under the mux daemon now — there's no local pid to
            // resolve /proc against; the daemon-side cwd rides `list`.)
            var cwd: []const u8 = if (p.terminal.cwd) |reported|
                try arena.dupe(u8, reported)
            else
                try arena.dupe(u8, "/");
            // Serialize the command the pane was actually spawned
            // with; fall back to $SHELL for panes without a record.
            const cmd: [][]const u8 = if (p.spawn_argv) |av| blk: {
                const out = try arena.alloc([]const u8, av.len);
                for (av, 0..) |a, i| out[i] = try arena.dupe(u8, a);
                break :blk out;
            } else blk: {
                const out = try arena.alloc([]const u8, 1);
                out[0] = try arena.dupe(u8, @import("../util/profile.zig").getenv("SHELL") orelse "/bin/bash");
                break :blk out;
            };
            // Save font_size only if it diverges from the pane's
            // profile settings — keeps layout files terse.
            const base_fs = self.config.profileSettings(p.active_profile orelse "").font_size;
            const fs: ?u16 = if (p.surface.font_size != base_fs) p.surface.font_size else null;
            // Carry profile name so split-tree restore / duplicate
            // can reapply per-pane profile overrides.
            const prof: []const u8 = if (p.active_profile) |pn|
                try arena.dupe(u8, pn)
            else
                "";
            // Explicit shader pick travels with the layout;
            // profile/global shaders re-resolve on restore.
            const shader: []const u8 = if (p.surface.custom_shader_user)
                (if (p.surface.custom_shader_path) |sp| try arena.dupe(u8, sp) else "")
            else
                "";
            const preset: []const u8 = if (p.surface.preset_name) |pn|
                try arena.dupe(u8, pn)
            else
                "";
            // Durable mux panes: session + transport so restore can
            // reattach (or recreate under the same name). Skip EPHEMERAL
            // (GUI-owned local) sessions — they're killed on quit, so
            // saving their name would make restore recreate a non-ephemeral
            // session (leaking it + losing env parity). They restore as a
            // plain command/cwd local pane instead, re-routed through
            // daemonSpawnPane (which re-marks them ephemeral).
            var mux_session: []const u8 = "";
            var mux_host: []const u8 = "";
            if (p.terminal.remote) |r| {
                if (!r.ephemeral) {
                    mux_session = try arena.dupe(u8, r.session);
                    if (r.host) |h| mux_host = try arena.dupe(u8, h);
                }
            }
            // The stand-in for a session whose reattach is in flight or
            // failed: keep the saved identity, never demote the pane to
            // a plain shell.
            if (mux_session.len == 0) {
                if (p.unrestored_mux) |saved| {
                    mux_session = try arena.dupe(u8, saved.session);
                    mux_host = try arena.dupe(u8, saved.host);
                    // The folder it was in, not the stand-in's.
                    if (saved.cwd.len > 0) cwd = try arena.dupe(u8, saved.cwd);
                }
            }
            // Browser face: persist the internal tab paths so a
            // restore reopens the same locations.
            const browser_tabs: []const []const u8 = blk: {
                const bv = @import("browser.zig").BrowserView.fromPane(p) orelse
                    break :blk &[_][]const u8{};
                break :blk try bv.tabPaths(arena);
            };
            const browser_state = blk: {
                const bv = @import("browser.zig").BrowserView.fromPane(p) orelse break :blk null;
                break :blk try bv.paneState(arena);
            };
            // Editor face: open file specs + cursors (dirty buffers
            // are not persisted).
            // Web face: address + zoom (no scroll offset — the helper
            // protocol reports none).
            const web_state = blk: {
                const g = @import("webgroup.zig").Group.fromPane(p) orelse break :blk null;
                const st = try g.paneState(arena);
                // Every page was transient (a lone DevTools inspector):
                // nothing to restore, same as having no web face.
                if (st.pages.len == 0) break :blk null;
                break :blk st;
            };
            const editor_state = blk: {
                const ev = @import("editorview.zig").EditorView.fromPane(p) orelse break :blk null;
                const state = try ev.paneState(arena);
                if (state.files.len == 0) break :blk null;
                break :blk state;
            };
            return .{
                .cwd = cwd,
                .command = cmd,
                .font_size = fs,
                .profile = prof,
                .custom_shader = shader,
                .shader_preset = preset,
                .shader_cleared = p.surface.shader_cleared,
                .mux_session = mux_session,
                .mux_host = mux_host,
                .browser_tabs = browser_tabs,
                .browser = browser_state,
                .editor = editor_state,
                .web = web_state,
            };
        }
    }
}

/// Serialize a model node to a layout tree. Split ratios are
/// read live from the view handle (the GtkPaned) at save time. Null
/// when the subtree holds nothing worth restoring — see
/// `isTransientFace`.
pub fn modelTreeToLayout(self: *Window, arena: std.mem.Allocator, node: PaneTree.Node) !?layout_mod.Tree {
    switch (node) {
        .leaf => |p| {
            if (isTransientFace(p)) return null;
            return .{ .pane = try paneSpec(self, arena, p) };
        },
        .split => |sp| {
            const ratio: f32 = if (sp.view) |v|
                splitRatioOf(@ptrCast(@alignCast(v))) orelse splitRatio(sp.ratio)
            else
                splitRatio(sp.ratio);
            const first = try modelTreeToLayout(self, arena, sp.children[0]);
            const second = try modelTreeToLayout(self, arena, sp.children[1]);
            return joinSplit(
                arena,
                if (sp.orientation == .horizontal) .horizontal else .vertical,
                ratio,
                first,
                second,
            );
        },
    }
}

/// SKETERM_VERIFY_TREE=1: structural cross-check of the tree
/// model against the live widget tree. Skipped while a pane is
/// zoomed (zoom reparents widgets; the model is authoritative).
pub fn verifyTreeModel(self: *Window, page: *c.AdwTabPage, root_widget: *c.GtkWidget) void {
    const S = struct {
        var enabled: ?bool = null;
    };
    if (S.enabled == null) S.enabled = c.getenv("SKETERM_VERIFY_TREE") != null;
    if (!S.enabled.?) return;
    if (self.zoom.pane != null) return;
    const t = Window.tabTreeOf(page) orelse {
        std.debug.print("sketerm: VERIFY: page has no tree model\n", .{});
        return;
    };
    if (!widgetMatchesNode(self, root_widget, t.root)) {
        std.debug.print("sketerm: VERIFY FAILED: tree model diverges from widget tree\n", .{});
        // Test-only env var: die loudly so the e2e harness fails.
        c.abort();
    }
}

/// Verify every tab's model (SKETERM_VERIFY_TREE only; no-op
/// otherwise). Called after each tree mutation.
pub fn verifyAllTabs(self: *Window) void {
    if (c.getenv("SKETERM_VERIFY_TREE") == null) return;
    const n = c.adw_tab_view_get_n_pages(self.tab_view);
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        const page = c.adw_tab_view_get_nth_page(self.tab_view, i) orelse continue;
        const wrapper = c.adw_tab_page_get_child(page) orelse continue;
        const root = c.gtk_widget_get_first_child(@ptrCast(wrapper)) orelse continue;
        verifyTreeModel(self, page, root);
    }
    verifyTabForest(self);
}

/// SKETERM_VERIFY_TREE=1: cross-check the tab FOREST (tree-style
/// tabs) against the AdwTabView page set — every live page has
/// exactly one node, no orphan nodes, links consistent/acyclic.
/// Aborts on divergence, like verifyTreeModel.
pub fn verifyTabForest(self: *Window) void {
    if (c.getenv("SKETERM_VERIFY_TREE") == null) return;
    if (self.destroying) return;
    const n = c.adw_tab_view_get_n_pages(self.tab_view);
    var fail: ?[]const u8 = null;
    if (!self.tab_forest.validate()) {
        fail = "forest links inconsistent";
    } else if (self.tab_forest.count() != @as(usize, @intCast(n))) {
        fail = "forest node count != page count";
    } else {
        var i: c_int = 0;
        while (i < n) : (i += 1) {
            const page = c.adw_tab_view_get_nth_page(self.tab_view, i) orelse continue;
            if (self.tab_forest.find(page) == null) {
                fail = "page missing from forest";
                break;
            }
        }
    }
    if (fail) |msg| {
        std.debug.print("sketerm: VERIFY FAILED: tab forest diverges: {s}\n", .{msg});
        c.abort();
    }
}

pub fn widgetMatchesNode(self: *Window, w: *c.GtkWidget, node: PaneTree.Node) bool {
    const is_paned = c.g_type_check_instance_is_a(
        @ptrCast(@alignCast(w)),
        c.gtk_paned_get_type(),
    ) != 0;
    switch (node) {
        .leaf => |p| return !is_paned and @intFromPtr(p.widget()) == @intFromPtr(w),
        .split => |sp| {
            if (!is_paned) return false;
            const orientation = c.gtk_orientable_get_orientation(@ptrCast(@alignCast(w)));
            const want_horiz = sp.orientation == .horizontal;
            if ((orientation == c.GTK_ORIENTATION_HORIZONTAL) != want_horiz) return false;
            const start = c.gtk_paned_get_start_child(@ptrCast(w)) orelse return false;
            const end = c.gtk_paned_get_end_child(@ptrCast(w)) orelse return false;
            return widgetMatchesNode(self, start, sp.children[0]) and
                widgetMatchesNode(self, end, sp.children[1]);
        },
    }
}

/// Sketerm's own picker for save-as; user picks a path, we serialize
/// the current layout to it. Defaults to .json (the authoritative
/// format) — pick `.layout` if you want the simple DSL but only JSON
/// is implemented for save right now.
pub fn saveLayoutAs(self: *Window) void {
    _ = picker.PickerWindow.open(
        self.allocator,
        @ptrCast(self.app_window),
        .{
            .mode = .save_file,
            .title = "Save Layout",
            .suggested_name = "layout.json",
            .filters = &.{.{ .label = "Layouts", .patterns = &.{"*.json"} }},
        },
        &onSaveLayoutAsDone,
        @ptrCast(self),
    ) catch |err| {
        reportLayoutSaveError(self, err);
        return;
    };
}

/// Pick a saved layout (.json/.layout) and append its tabs to the
/// current window — same semantics as the `--layout` CLI flag
/// (existing tabs are kept).
pub fn loadLayoutAs(self: *Window) void {
    _ = picker.PickerWindow.open(
        self.allocator,
        @ptrCast(self.app_window),
        .{
            .mode = .open_file,
            .title = "Load Layout",
            .filters = &.{.{ .label = "Layouts", .patterns = &.{ "*.json", "*.layout" } }},
        },
        &onLoadLayoutDone,
        @ptrCast(self),
    ) catch return;
}

/// Save current state to the default path.
pub fn saveLayoutToDefault(self: *Window) !void {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try layout_mod.defaultSavePath(arena);
    const layout = try self.collectLayout(arena);
    try layout_mod.save(self.allocator, layout, path);
}

/// Save current state to the default path. Non-fatal: a failure is
/// logged, never raised. Runs at shutdown too, where a toast could
/// not be seen and a dialog would block teardown - so stderr (the
/// GUI's log channel) is the only report.
pub fn saveLayoutQuietly(self: *Window) void {
    saveLayoutToDefault(self) catch |err| logActionError("save_layout", err);
}

/// Duplicate the focused tab — spawn a new tab inheriting the
/// focused pane's cwd and profile. Splits in the source tab are
/// NOT replicated (the new tab gets one shell pane); cloning a
/// full split tree would duplicate the layout snapshot/restore
/// path, which is a bigger feature. Most user value is "open
/// another shell here in this dir as this profile."
pub fn duplicateCurrentTab(self: *Window) void {
    const pane = self.focusedPane() orelse return;

    // Detect single-pane vs split-tree by inspecting the tab page's
    // root widget. Single-pane case wins by preserving the profile
    // (which TabSpec doesn't carry today). Split-tree case loses
    // profile-per-pane but keeps the layout — picked over the
    // alternative of flattening to one pane and dropping the
    // splits the user spent time arranging.
    const sel = c.adw_tab_view_get_selected_page(self.tab_view) orelse {
        self.newShellTabWithProfile(null, pane.active_profile) catch |err| logActionError("duplicate_tab", err);
        return;
    };
    const wrapper = c.adw_tab_page_get_child(sel);
    const root = if (wrapper != null) c.gtk_widget_get_first_child(@ptrCast(wrapper)) else null;
    const is_paned = root != null and c.g_type_check_instance_is_a(
        @ptrCast(@alignCast(root.?)),
        c.gtk_paned_get_type(),
    ) != 0;

    if (!is_paned) {
        // Single pane — use the profile-aware fast path.
        self.newShellTabWithProfile(null, pane.active_profile) catch |err| {
            std.debug.print("sketerm: duplicate tab failed: {s}\n", .{@errorName(err)});
        };
        return;
    }

    // Split tree — round-trip via the tree model → newTabFromSpec
    // (widget walk only as fallback for a missing model).
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tree_opt = (if (Window.tabTreeOf(sel)) |t|
        modelTreeToLayout(self, arena, t.root)
    else
        collectTree(self, arena, root.?)) catch |err| {
        std.debug.print("sketerm: duplicate split tree failed: {s}\n", .{@errorName(err)});
        return;
    };
    // Everything in the tab was transient (a lone DevTools pane): fall
    // back to a plain shell tab rather than duplicating nothing.
    const tree = tree_opt orelse {
        self.newShellTabWithProfile(null, pane.active_profile) catch |err| {
            std.debug.print("sketerm: duplicate tab failed: {s}\n", .{@errorName(err)});
        };
        return;
    };

    const title_cstr = c.adw_tab_page_get_title(sel);
    const title = if (title_cstr != null)
        std.mem.span(@as([*:0]const u8, @ptrCast(title_cstr)))
    else
        "shell";

    const spec = layout_mod.TabSpec{
        .title = arena.dupe(u8, title) catch return,
        .tree = tree,
        .pinned = false, // duplicates start unpinned
    };
    self.newTabFromSpec(spec, false) catch |err| {
        std.debug.print("sketerm: duplicate split tree failed: {s}\n", .{@errorName(err)});
    };
}

/// Save current state as the "default" layout that's auto-loaded
/// on subsequent cold starts (no --layout / --restore needed).
/// Best-effort; user gets stderr feedback on failure.
pub fn saveDefaultLayout(self: *Window) void {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = layout_mod.defaultLayoutPath(arena) catch |err| {
        std.debug.print("sketerm: default layout path failed: {s}\n", .{@errorName(err)});
        reportLayoutSaveError(self, err);
        return;
    };
    const layout = self.collectLayout(arena) catch |err| {
        std.debug.print("sketerm: collect layout failed: {s}\n", .{@errorName(err)});
        reportLayoutSaveError(self, err);
        return;
    };
    layout_mod.save(self.allocator, layout, path) catch |err| {
        std.debug.print("sketerm: save default layout to {s} failed: {s}\n", .{ path, @errorName(err) });
        reportLayoutSaveError(self, err);
        return;
    };
    std.debug.print("sketerm: saved default layout to {s}\n", .{path});
    winmod.showToast(self, "Default layout saved");
}

/// Load $XDG_STATE_HOME/sketerm/default.json if it exists. Returns
/// false silently when the file isn't there (the common case on a
/// fresh install). Distinct from loadLayoutDefault, which targets
/// last.json under --restore.
pub fn loadDefaultLayoutIfPresent(self: *Window) !bool {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try layout_mod.defaultLayoutPath(arena);
    // Existence check via libc. F_OK = 0 in POSIX; Aro translates
    // the F_OK macro fine but it's only accessible inside `c.`.
    var path_z: [4096]u8 = undefined;
    const p = pathZ(&path_z, path) catch return false;
    if (c.access(p, c.F_OK) != 0) return false;

    var parsed = layout_mod.load(self.allocator, path) catch |err| {
        std.debug.print("sketerm: cannot load default layout {s}: {s}\n", .{ path, @errorName(err) });
        return false;
    };
    defer parsed.deinit();

    return try restoreTabsWithTree(self, parsed.value) != 0;
}

/// A null result (cancel, or the parent window tearing the picker
/// down) must not touch `self` — the Window may already be gone.
pub fn onSaveLayoutAsDone(user: ?*anyopaque, result: ?fpicker.Result) void {
    const res = result orelse return;
    if (res.specs.len == 0) return;
    const self = cast.userData(Window, user);
    // layout_mod.save writes with local libc; a remote pick cannot be
    // honoured, and silence would read as a broken dialog.
    const path = picker.localPathOrRefuse(@ptrCast(self.app_window), res.specs[0], "Sketerm writes layout files with local file access — pick a location on this machine.") orelse return;

    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const layout = self.collectLayout(arena) catch |err| {
        reportLayoutSaveError(self, err);
        return;
    };
    layout_mod.save(self.allocator, layout, path) catch |err| {
        std.debug.print("sketerm: save layout to {s} failed: {s}\n", .{ path, @errorName(err) });
        reportLayoutSaveError(self, err);
        return;
    };
    winmod.showToast(self, "Layout saved");
}

fn reportLayoutSaveError(self: *Window, err: anyerror) void {
    logActionError("save_layout", err);
    var msg: [192]u8 = undefined;
    winmod.showToast(
        self,
        std.fmt.bufPrint(&msg, "Could not save layout: {s}", .{@errorName(err)}) catch "Could not save layout",
    );
}

pub fn onLoadLayoutDone(user: ?*anyopaque, result: ?fpicker.Result) void {
    const res = result orelse return;
    if (res.specs.len == 0) return;
    const self = cast.userData(Window, user);
    // layout_mod.load reads with local libc — remote picks are refused.
    const path = picker.localPathOrRefuse(@ptrCast(self.app_window), res.specs[0], "Sketerm reads layout files with local file access — pick a file on this machine.") orelse return;
    // Load into a fresh window so the current window's tabs are left intact
    // (and the restored tabs keep their saved order). Fall back to this
    // window if spawning one fails.
    const target = self.spawnSecondaryWindow() orelse self;
    const ok = target.loadLayoutFromPath(path) catch |err| blk: {
        std.debug.print("sketerm: load layout failed: {s}\n", .{@errorName(err)});
        break :blk false;
    };
    // Nothing loaded into the brand-new window — don't leave it empty.
    if (!ok and target != self) c.gtk_window_close(@ptrCast(target.app_window));
}

/// What a split paned's notification shows right now.
fn observePaned(paned: *c.GtkWidget) splitratio.Tracker.Observed {
    const orientation = c.gtk_orientable_get_orientation(@ptrCast(@alignCast(paned)));
    const size: c_int = if (orientation == c.GTK_ORIENTATION_HORIZONTAL)
        c.gtk_widget_get_width(paned)
    else
        c.gtk_widget_get_height(paned);
    var min: c_int = 0;
    var max: c_int = 0;
    c.g_object_get(@as(?*anyopaque, @ptrCast(paned)), "min-position", &min, "max-position", &max, @as(?*anyopaque, null));
    return .{
        .avail = size - handleSize(paned, orientation),
        .min = min,
        .max = max,
        .pos = c.gtk_paned_get_position(@ptrCast(paned)),
        .grid = winmod.alignmentForScale(winmod.widgetSurfaceScale(paned)),
    };
}

/// The handle's extent along the split, measured as GtkPaned measures it
/// before dividing the rest between the children.
fn handleSize(paned: *c.GtkWidget, orientation: c_uint) c_int {
    const start = c.gtk_paned_get_start_child(@ptrCast(paned));
    const end = c.gtk_paned_get_end_child(@ptrCast(paned));
    var ch = c.gtk_widget_get_first_child(paned);
    while (ch) |w| : (ch = c.gtk_widget_get_next_sibling(w)) {
        if (w == start or w == end) continue;
        var min: c_int = 0;
        c.gtk_widget_measure(w, orientation, -1, &min, null, null, null);
        return min;
    }
    return 0;
}

fn setPanedPosition(paned: *c.GtkWidget, pos: ?i32) void {
    // Our own set_position notifies again; the tracker already holds
    // `pos`, so that echo is a no-op rather than a feedback loop.
    if (pos) |p| c.gtk_paned_set_position(@ptrCast(paned), p);
}

fn onPanedNotify(paned: *c.GObject, _: *c.GParamSpec, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(PanedRatioCtx, user);
    const w: *c.GtkWidget = @ptrCast(paned);
    setPanedPosition(w, ctx.tracker.observe(observePaned(w)));
}

/// Tab switches unmap and remap the page's subtree; re-derive the
/// position from the fraction rather than trust what the paned kept.
fn onPanedMap(paned: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(PanedRatioCtx, user);
    setPanedPosition(paned, ctx.tracker.reapply(observePaned(paned)));
}

// -- layout <-> tree decisions, free of widgets ---------------------------

const web_model = @import("../web/model.zig");

/// Refuse a spec that `buildTreeWidget` would reject halfway, before
/// any of it is built: by then the panes it had spawned for earlier
/// subtrees were left running with no tab. A split needs two children;
/// a pane needs a command unless it reattaches a local durable session.
pub fn validateTree(tree: layout_mod.Tree) error{ InvalidLayout, EmptyCommand }!void {
    switch (tree) {
        .pane => |p| {
            const local_reattach = p.mux_session.len > 0 and p.mux_host.len == 0;
            if (p.command.len == 0 and !local_reattach) return error.EmptyCommand;
        },
        .split => |s| {
            if (s.children.len != 2) return error.InvalidLayout;
            try validateTree(s.children[0]);
            try validateTree(s.children[1]);
        },
    }
}

/// Whether a restored tab's title stays locked against OSC updates; a
/// file written before the flag existed counts as renamed, because
/// restored titles never followed OSC then.
pub fn restoresTitleLocked(saved: ?bool) bool {
    return saved orelse true;
}

/// A saved split ratio, or an even split when it is missing or would
/// hide one side (anything outside the open interval 0..1, NaN too).
pub fn splitRatio(r: f32) f32 {
    return if (r > 0 and r < 1) r else 0.5;
}

/// A saved split, collapsed onto the surviving child when the other
/// serialized to nothing; null when neither did.
pub fn joinSplit(
    arena: std.mem.Allocator,
    orientation: layout_mod.Orient,
    ratio: f32,
    first: ?layout_mod.Tree,
    second: ?layout_mod.Tree,
) !?layout_mod.Tree {
    const a = first orelse return second;
    const b = second orelse return a;
    const children = try arena.alloc(layout_mod.Tree, 2);
    children[0] = a;
    children[1] = b;
    return .{ .split = .{ .orientation = orientation, .ratio = ratio, .children = children } };
}

/// Argument `i` a restored pane spawns with: the profile's shell
/// replaces command[0], so duplicating an "ssh" profile keeps using
/// ssh even after a layout round-trip captured the current $SHELL.
pub fn restoredArg(i: usize, cmd: []const u8, profile_shell: ?[]const u8) []const u8 {
    if (i == 0) {
        if (profile_shell) |sh| return sh;
    }
    return cmd;
}

/// A tab colour as the "#rrggbb" a layout stores.
pub fn tabColorHex(arena: std.mem.Allocator, col: [3]u8) ![]u8 {
    return std.fmt.allocPrint(arena, "#{x:0>2}{x:0>2}{x:0>2}", .{ col[0], col[1], col[2] });
}

/// What page 0 of a saved web face restores as.
pub const FirstWebPage = struct {
    /// Null for a blank page, which comes back with its address bar
    /// focused.
    url: ?[]const u8,
    /// The saved identity container. A plain attach would put the page
    /// in the default jar, so a "Work" tab came back looking right
    /// (the tab colour is restored separately) while browsing as nobody.
    container: u32,
    zoom_level_x100: i16,
    /// Null for a layout written before pages existed, which saved no
    /// scroll position.
    scroll: ?struct { x: i32, y: i32 },
};

/// Page 0, not the active page: the group rebuilds the others with
/// their nesting and re-selects the active one. A layout from before
/// pages existed has an empty list and falls back to its single
/// address.
pub fn firstWebPage(w: web_model.PaneState) FirstWebPage {
    if (w.pages.len > 0) {
        const p = w.pages[0];
        return .{
            .url = if (p.url.len > 0) p.url else null,
            .container = p.container,
            .zoom_level_x100 = p.zoom_level_x100,
            .scroll = .{ .x = p.scroll_x, .y = p.scroll_y },
        };
    }
    return .{
        .url = if (w.url.len > 0) w.url else null,
        .container = w.container,
        .zoom_level_x100 = w.zoom_level_x100,
        .scroll = null,
    };
}

// -- tests --------------------------------------------------------------

const testing = std.testing;

test "a split ratio that would hide a side restores as an even split" {
    try testing.expectEqual(@as(f32, 0.3), splitRatio(0.3));
    try testing.expectEqual(@as(f32, 0.5), splitRatio(0));
    try testing.expectEqual(@as(f32, 0.5), splitRatio(1));
    try testing.expectEqual(@as(f32, 0.5), splitRatio(-0.2));
    try testing.expectEqual(@as(f32, 0.5), splitRatio(7.5));
    try testing.expectEqual(@as(f32, 0.5), splitRatio(std.math.nan(f32)));
}

test "a split whose child saved nothing collapses onto the survivor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const left: layout_mod.Tree = .{ .pane = .{ .cwd = "/left", .command = &.{"sh"} } };
    const right: layout_mod.Tree = .{ .pane = .{ .cwd = "/right", .command = &.{"sh"} } };

    const both = (try joinSplit(a, .vertical, 0.25, left, right)).?;
    try testing.expectEqual(layout_mod.Orient.vertical, both.split.orientation);
    try testing.expectEqual(@as(f32, 0.25), both.split.ratio);
    try testing.expectEqual(@as(usize, 2), both.split.children.len);
    try testing.expectEqualStrings("/left", both.split.children[0].pane.cwd);
    try testing.expectEqualStrings("/right", both.split.children[1].pane.cwd);

    try testing.expectEqualStrings("/right", (try joinSplit(a, .horizontal, 0.5, null, right)).?.pane.cwd);
    try testing.expectEqualStrings("/left", (try joinSplit(a, .horizontal, 0.5, left, null)).?.pane.cwd);
    try testing.expect((try joinSplit(a, .horizontal, 0.5, null, null)) == null);
}

test "a profile's shell replaces only the first saved argument" {
    try testing.expectEqualStrings("ssh", restoredArg(0, "/bin/zsh", "ssh"));
    try testing.expectEqualStrings("-l", restoredArg(1, "-l", "ssh"));
    try testing.expectEqualStrings("/bin/zsh", restoredArg(0, "/bin/zsh", null));
}

test "a title restores locked unless the file says it was not renamed" {
    try testing.expect(restoresTitleLocked(null));
    try testing.expect(restoresTitleLocked(true));
    try testing.expect(!restoresTitleLocked(false));
}

test "a saved tab colour parses back to the same colour" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parse = @import("tabchrome.zig").parseHexRGB;
    for ([_][3]u8{ .{ 0x0a, 0x0b, 0xff }, .{ 0, 0, 0 }, .{ 255, 128, 1 } }) |col| {
        const hex = try tabColorHex(arena.allocator(), col);
        try testing.expectEqual(@as(usize, 7), hex.len);
        try testing.expectEqual(col, parse(hex).?);
    }
    try testing.expectEqualStrings("#0a0bff", try tabColorHex(arena.allocator(), .{ 0x0a, 0x0b, 0xff }));
}

test "a web face restores page 0 of its pages, or the single address of an old file" {
    const pages = [_]web_model.PageState{
        .{ .url = "", .container = 7, .zoom_level_x100 = -100, .scroll_x = 4, .scroll_y = 90 },
        .{ .url = "https://b.example", .container = 2, .parent = 0 },
    };
    // `url`/`container` at the top describe the ACTIVE page (page 1
    // here); restore still starts from page 0.
    const multi = firstWebPage(.{ .url = "https://b.example", .container = 2, .pages = &pages, .active_page = 1 });
    try testing.expectEqual(@as(?[]const u8, null), multi.url);
    try testing.expectEqual(@as(u32, 7), multi.container);
    try testing.expectEqual(@as(i16, -100), multi.zoom_level_x100);
    try testing.expectEqual(@as(i32, 4), multi.scroll.?.x);
    try testing.expectEqual(@as(i32, 90), multi.scroll.?.y);

    const old = firstWebPage(.{ .url = "https://a.example", .zoom_level_x100 = 200, .container = 3 });
    try testing.expectEqualStrings("https://a.example", old.url.?);
    try testing.expectEqual(@as(u32, 3), old.container);
    try testing.expectEqual(@as(i16, 200), old.zoom_level_x100);
    try testing.expect(old.scroll == null);

    try testing.expect(firstWebPage(.{}).url == null);
}

test "closed-tab storage plateaus after eviction and restores newest first" {
    var meter = testing.FailingAllocator.init(@import("../util/testalloc.zig").no_resize, .{});
    const gpa = meter.allocator();
    var closed: ClosedTabs = .{};
    defer closed.deinit(gpa);
    var full_bytes: usize = 0;
    var buf: [16]u8 = undefined;
    for (0..256) |i| {
        const title = try std.fmt.bufPrint(&buf, "tab-{d:0>3}", .{i});
        closed.push(gpa, .{ .title = title, .cwd = "/project", .profile_name = "work" });
        const live = meter.allocated_bytes - meter.freed_bytes;
        if (i + 1 == MAX_CLOSED_TABS) full_bytes = live;
        if (i + 1 > MAX_CLOSED_TABS) try testing.expectEqual(full_bytes, live);
    }
    try testing.expectEqual(MAX_CLOSED_TABS, closed.ring.items.len);
    var expected: [16]u8 = undefined;
    for (0..MAX_CLOSED_TABS) |i| {
        const snapshot = closed.ring.pop().?;
        defer snapshot.arena.deinit();
        try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "tab-{d:0>3}", .{255 - i}), snapshot.tab.title);
        try testing.expectEqualStrings("/project", snapshot.tab.cwd.?);
        try testing.expectEqualStrings("work", snapshot.tab.profile_name.?);
    }
    try testing.expectEqual(closed.ring.capacity * @sizeOf(ClosedTabs.Snapshot), meter.allocated_bytes - meter.freed_bytes);
}

test "closed-tab capture falls back on string failure and releases failed appends" {
    const backing = @import("../util/testalloc.zig").no_resize;
    var closed: ClosedTabs = .{};
    defer closed.deinit(backing);
    var fail_append = testing.FailingAllocator.init(backing, .{ .fail_index = 1 });
    closed.push(fail_append.allocator(), .{ .title = "first" });
    try testing.expectEqual(@as(usize, 0), closed.ring.items.len);
    try testing.expectEqual(fail_append.allocated_bytes, fail_append.freed_bytes);

    try closed.ring.ensureTotalCapacity(backing, 1);
    var fail_strings = testing.FailingAllocator.init(backing, .{ .fail_index = 0 });
    closed.push(fail_strings.allocator(), .{ .title = "second", .cwd = "/project", .profile_name = "work" });
    const tab = closed.ring.items[0].tab;
    try testing.expectEqualStrings("Tab", tab.title);
    try testing.expect(tab.cwd == null and tab.profile_name == null);
}

const TF = @import("tabforest.zig").Forest(u32);

fn nestedSpec(parent: ?u32, collapsed: bool) layout_mod.TabSpec {
    return .{
        .title = "",
        .tree = .{ .pane = .{ .cwd = "/", .command = &.{"sh"} } },
        .tree_parent = parent,
        .collapsed = collapsed,
    };
}

fn flatForest(refs: []const u32) !TF {
    var f = TF.init(testing.allocator);
    errdefer f.deinit();
    for (refs) |r| _ = try f.add(r);
    return f;
}

test "saved nesting restores even when a parent comes after its child" {
    var f = try flatForest(&.{ 1, 2, 3, 4 });
    defer f.deinit();
    const specs = [_]layout_mod.TabSpec{
        nestedSpec(null, false),
        nestedSpec(0, false),
        // Points FORWARD: nesting is applied once every tab exists.
        nestedSpec(3, false),
        nestedSpec(0, true),
    };
    const pages = [_]?u32{ 1, 2, 3, 4 };
    try testing.expect(applySavedNesting(&f, &specs, &pages));
    try testing.expectEqual(@as(?u32, 1), f.parentOf(2));
    try testing.expectEqual(@as(?u32, 4), f.parentOf(3));
    try testing.expectEqual(@as(?u32, 1), f.parentOf(4));
    try testing.expect(f.isCollapsed(4));
    try testing.expect(f.isHidden(3));
    try testing.expect(f.validate());
}

test "nesting that cannot attach leaves the tab a root" {
    var f = try flatForest(&.{ 10, 30, 40, 50 });
    defer f.deinit();
    const specs = [_]layout_mod.TabSpec{
        nestedSpec(null, false),
        // Its own page failed to spawn: nothing to nest.
        nestedSpec(0, true),
        // Parent is the failed tab.
        nestedSpec(1, false),
        // Parent index past the end of the batch.
        nestedSpec(9, false),
        // Its own index: a cycle.
        nestedSpec(4, false),
    };
    const pages = [_]?u32{ 10, null, 30, 40, 50 };
    _ = applySavedNesting(&f, &specs, &pages);
    for ([_]u32{ 10, 30, 40, 50 }) |r| try testing.expectEqual(@as(?u32, null), f.parentOf(r));
    try testing.expect(f.validate());

    // Two tabs naming each other: the second link would close a cycle
    // and is refused, the first stands.
    var g = try flatForest(&.{ 1, 2 });
    defer g.deinit();
    const loop = [_]layout_mod.TabSpec{ nestedSpec(1, false), nestedSpec(0, false) };
    const both = [_]?u32{ 1, 2 };
    _ = applySavedNesting(&g, &loop, &both);
    try testing.expectEqual(@as(?u32, 2), g.parentOf(1));
    try testing.expectEqual(@as(?u32, null), g.parentOf(2));
    try testing.expect(g.validate());
}

test "a layout without nesting restores flat and reports no change" {
    var f = try flatForest(&.{ 1, 2 });
    defer f.deinit();
    const specs = [_]layout_mod.TabSpec{ nestedSpec(null, false), nestedSpec(null, false) };
    const pages = [_]?u32{ 1, 2 };
    try testing.expect(!applySavedNesting(&f, &specs, &pages));
    try testing.expectEqual(@as(?u32, null), f.parentOf(2));
}

test "nesting saved by index restores the same tree" {
    // The live tree: 1 > (2 > 3), 4 > 5, with 4 collapsed.
    var live = try flatForest(&.{ 1, 4 });
    defer live.deinit();
    _ = try live.addChild(2, 1, .last);
    _ = try live.addChild(3, 2, .last);
    _ = try live.addChild(5, 4, .last);
    live.setCollapsed(4, true);

    // Saved in strip order, as collectLayout does.
    const kept = [_]u32{ 1, 2, 3, 4, 5 };
    var parents: [kept.len]?u32 = undefined;
    live.parentIndices(&kept, &parents);
    var specs: [kept.len]layout_mod.TabSpec = undefined;
    for (kept, 0..) |ref, i| specs[i] = nestedSpec(parents[i], live.isCollapsed(ref));

    // Restored into a fresh, flat forest under new identities.
    var restored = try flatForest(&.{ 101, 102, 103, 104, 105 });
    defer restored.deinit();
    const pages = [_]?u32{ 101, 102, 103, 104, 105 };
    try testing.expect(applySavedNesting(&restored, &specs, &pages));
    for (kept, 0..) |ref, i| {
        const want: ?u32 = if (live.parentOf(ref)) |p| p + 100 else null;
        try testing.expectEqual(want, restored.parentOf(pages[i].?));
        try testing.expectEqual(live.isCollapsed(ref), restored.isCollapsed(pages[i].?));
    }
}

test "a malformed tree is refused whole, before any pane of it is built" {
    const ok_pane: layout_mod.Tree = .{ .pane = .{ .cwd = "/", .command = &.{"sh"} } };
    try validateTree(ok_pane);
    try testing.expectError(error.InvalidLayout, validateTree(.{ .split = .{
        .orientation = .horizontal,
        .ratio = 0.5,
        .children = &.{ ok_pane, ok_pane, ok_pane },
    } }));
    // A local durable session reattaches by name and needs no command...
    try validateTree(.{ .pane = .{ .cwd = "/", .command = &.{}, .mux_session = "work" } });
    // ...a remote one first spawns a local placeholder shell, which does.
    try testing.expectError(error.EmptyCommand, validateTree(.{ .pane = .{
        .cwd = "/",
        .command = &.{},
        .mux_session = "work",
        .mux_host = "ssh:box",
    } }));
    try testing.expectError(error.EmptyCommand, validateTree(.{ .pane = .{ .cwd = "/", .command = &.{} } }));

    // The fault sits in the SECOND child, after a valid first one that
    // building would already have spawned.
    const lonely = [_]layout_mod.Tree{ok_pane};
    const inner: layout_mod.Tree = .{ .split = .{ .orientation = .horizontal, .ratio = 0.5, .children = &lonely } };
    const outer_kids = [_]layout_mod.Tree{ ok_pane, inner };
    try testing.expectError(error.InvalidLayout, validateTree(.{ .split = .{
        .orientation = .vertical,
        .ratio = 0.5,
        .children = &outer_kids,
    } }));
    const bad_pane_kids = [_]layout_mod.Tree{ ok_pane, .{ .pane = .{ .cwd = "/", .command = &.{} } } };
    try testing.expectError(error.EmptyCommand, validateTree(.{ .split = .{
        .orientation = .vertical,
        .ratio = 0.5,
        .children = &bad_pane_kids,
    } }));
}

test "a hand-edited layout file with a one-child split is refused" {
    const json =
        \\{"version":2,"tabs":[{"title":"x","tree":{"split":{"orientation":"horizontal","ratio":0.5,
        \\"children":[{"pane":{"cwd":"/","command":["sh"]}}]}}}]}
    ;
    const parsed = try std.json.parseFromSlice(layout_mod.Layout, testing.allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    try testing.expectError(error.InvalidLayout, validateTree(parsed.value.tabs[0].tree));
}

test "an inspector cannot suppress the regular pages in its group" {
    const Page = struct { face: struct { attached: bool } };
    const pages = [_]Page{ .{ .face = .{ .attached = true } }, .{ .face = .{ .attached = false } } };
    try testing.expect(onlyInspectors(pages[0..1]));
    try testing.expect(!onlyInspectors(pages[0..]));
}

test "failed restores leave holes in saved selection and count only opened tabs" {
    var token: u64 = 0;
    const page: *c.AdwTabPage = @ptrCast(&token);
    const pages = [_]?*c.AdwTabPage{ null, page };
    try testing.expectEqual(@as(usize, 0), restoredPages(&.{}, null).count);
    try testing.expectEqual(@as(usize, 0), restoredPages(pages[0..1], 0).count);
    try testing.expectEqual(@as(usize, 1), restoredPages(&pages, 1).count);
    try testing.expect(restoredPages(&pages, 1).selected == page);
    try testing.expect(restoredPages(&pages, 0).selected == null);
    try testing.expect(restoredPages(&pages, 2).selected == null);
}

test "a missing last.json allows autosave, an unrestorable tab protects the existing file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/sketerm/last.json", .{&tmp.sub_path});
    defer testing.allocator.free(path);

    // Both paths must stop before a GTK widget or daemon is needed.
    var win: Window = undefined;
    win.allocator = testing.allocator;
    win.tab_forest = winmod.TabForest.init(testing.allocator);
    defer win.tab_forest.deinit();
    win.save_on_close = true;
    const Notice = struct {
        var count: usize = 0;
        var message: []const u8 = "";

        fn record(_: *Window, text: []const u8) void {
            count += 1;
            message = text;
        }
    };
    try testing.expect(!try restoreLastFile(&win, path, Notice.record));
    try testing.expectEqual(@as(usize, 0), Notice.count);
    try testing.expect(win.save_on_close);

    var tab = nestedSpec(null, false);
    tab.tree.pane.command = &.{};
    try layout_mod.save(testing.allocator, .{ .tabs = &.{tab}, .selected_tab = 0 }, path);
    try testing.expect(!try restoreLastFile(&win, path, Notice.record));
    try testing.expectEqual(@as(usize, 1), Notice.count);
    try testing.expect(std.mem.indexOf(u8, Notice.message, "last.json") != null);
    try testing.expect(std.mem.indexOf(u8, Notice.message, "Save Layout") != null);
    try testing.expect(!win.save_on_close);
}
