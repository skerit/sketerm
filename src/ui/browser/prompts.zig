//! The browser's small popover prompts: the one-entry name dialog
//! (New Folder / New File / Rename), the Tags entry and the Batch
//! Rename find/replace pair.
//!
//! Only the widgets live here. What a prompt DOES when submitted is an
//! operation in ops.zig (`createEntry`, `commitRename`, `setTags`,
//! `batchRenameSelected`), so the same verb can be driven from a
//! chord, a menu row or a test without a popover in the way.

const std = @import("std");
const batchrename = @import("../../filebrowser/batchrename.zig");
const c = @import("../../c.zig").c;

const BTab = @import("types.zig").BTab;
const BrowserView = @import("view.zig").BrowserView;
const MenuCtx = @import("menu.zig").MenuCtx;
const connectPopoverAutoUnparent = @import("menu.zig").connectPopoverAutoUnparent;
const menuDone = @import("menu.zig").menuDone;
const ops = @import("ops.zig");
const cast = @import("../../util/cast.zig");

/// The prompt's context is a `MenuCtx` owned by the popover: freed
/// with it through the qdata notify, so a prompt abandoned by a click
/// elsewhere cleans up like one that was submitted.
fn popup(self: *BrowserView, tab: *BTab, popover: *c.GtkWidget, ctx: *MenuCtx, child: *c.GtkWidget, focus: ?*c.GtkWidget) void {
    _ = self;
    c.g_object_set_data_full(@ptrCast(popover), "sketerm-menu", @ptrCast(ctx), @ptrCast(&MenuCtx.free));
    c.gtk_popover_set_child(@ptrCast(popover), child);
    c.gtk_widget_set_parent(popover, tab.page);
    connectPopoverAutoUnparent(popover);
    c.gtk_popover_popup(@ptrCast(popover));
    if (focus) |w| _ = c.gtk_widget_grab_focus(w);
}

/// Preset an entry's text from a bounded slice.
fn presetEntry(entry: *c.GtkWidget, text: []const u8, select_all: bool) void {
    var z: [512:0]u8 = undefined;
    const n = @min(text.len, z.len - 1);
    @memcpy(z[0..n], text[0..n]);
    z[n] = 0;
    c.gtk_editable_set_text(@ptrCast(entry), &z);
    if (select_all) c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
}

fn entryText(entry: *c.GtkEntry) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(c.gtk_editable_get_text(@ptrCast(entry)))));
}

/// One-entry popover shared by Rename (`target` = old full path) and New
/// Folder / New File (`target` = the folder to put it in, null for the one shown).
pub fn entryDialog(self: *BrowserView, tab: *BTab, mode: @TypeOf(@as(MenuCtx, undefined).mode), target: ?[]const u8) void {
    const popover = c.gtk_popover_new();
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(entry), switch (mode) {
        .mkdir => "folder name",
        .newfile => "file name",
        else => "new name",
    });
    if (mode == .rename) if (target) |rp| presetEntry(entry, std.fs.path.basename(rp), true);
    const ctx = self.allocator.create(MenuCtx) catch return;
    ctx.* = .{
        .allocator = self.allocator,
        .view = self,
        .tab = tab,
        .path = if (target) |rp| (self.allocator.dupe(u8, rp) catch null) else null,
        .name = null,
        .is_dir = false,
        .popover = popover,
        .mode = mode,
        .entry = entry,
    };
    _ = c.g_signal_connect_data(entry, "activate", @ptrCast(&onEntryDialogActivate), @ptrCast(ctx), null, c.G_CONNECT_DEFAULT);
    popup(self, tab, popover, ctx, entry, entry);
}

pub fn onEntryDialogActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const name = entryText(entry);
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) {
        self.setStatus("invalid name");
        return menuDone(ctx);
    }
    switch (ctx.mode) {
        .mkdir => ops.createEntry(self, ctx.tab, ctx.path orelse ctx.tab.root.path, .directory, name),
        .newfile => ops.createEntry(self, ctx.tab, ctx.path orelse ctx.tab.root.path, .file, name),
        .rename => if (ctx.path) |old| ops.commitRename(self, ctx.tab, old, name),
        .none, .tags => {},
    }
    menuDone(ctx);
}

pub fn onMenuTags(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const self = ctx.view;
    const path = ctx.path orelse return menuDone(ctx);
    if (ctx.bar)
        @import("props.zig").askFolder(self, ctx.tab, path, .tags)
    else
        tagsDialog(self, ctx.tab, path, ops.findEntryTags(ctx.tab, path));
    menuDone(ctx);
}

/// Ask for the tags of `path`, which has `cur` now.
pub fn tagsDialog(self: *BrowserView, tab: *BTab, path: []const u8, cur: []const u8) void {
    const popover = c.gtk_popover_new();
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(entry), "comma,separated,tags (empty clears)");
    if (cur.len > 0) presetEntry(entry, cur, false);
    // What is already in use on this host (its daemon's tag index),
    // and how to find it: `#tag` in the search bar.
    ops.refreshKnownTags(self, tab.hc);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    c.gtk_box_append(@ptrCast(box), entry);
    var kb: [600:0]u8 = undefined;
    const known_list: []const u8 = if (tab.hc.known_tags) |k| (if (k.len > 0) k[0..@min(k.len, 500)] else "none yet") else "none yet";
    const known = std.fmt.bufPrintSentinel(&kb, "In use: {s}\nSearch with #tag", .{known_list}, 0) catch "Search with #tag";
    const hint = c.gtk_label_new(known.ptr);
    c.gtk_label_set_xalign(@ptrCast(hint), 0);
    c.gtk_label_set_wrap(@ptrCast(hint), 1);
    c.gtk_label_set_max_width_chars(@ptrCast(hint), 48);
    c.gtk_widget_add_css_class(hint, "dim-label");
    c.gtk_box_append(@ptrCast(box), hint);
    const tctx = self.allocator.create(MenuCtx) catch return;
    tctx.* = .{
        .allocator = self.allocator,
        .view = self,
        .tab = tab,
        .path = self.allocator.dupe(u8, path) catch null,
        .name = null,
        .is_dir = false,
        .popover = popover,
        .mode = .tags,
        .entry = entry,
    };
    _ = c.g_signal_connect_data(entry, "activate", @ptrCast(&onTagsActivate), @ptrCast(tctx), null, c.G_CONNECT_DEFAULT);
    popup(self, tab, popover, tctx, box, entry);
}

pub fn onTagsActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const path = ctx.path orelse return menuDone(ctx);
    ops.setTags(ctx.view, ctx.tab.hc, path, entryText(entry));
    menuDone(ctx);
}

pub fn onMenuBatchRename(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    openBatchRename(ctx.view, ctx.tab);
    menuDone(ctx);
}

/// The Batch Rename prompt over `tab`'s selection: find/replace
/// entries, a live preview of the plan, Apply armed only for a plan
/// that can run. Reached from the entry menu and from F2 on a
/// multi-row selection.
pub fn openBatchRename(self: *BrowserView, tab: *BTab) void {
    const popover = c.gtk_popover_new();
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    const find_e = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(find_e), "find (substring)");
    const repl_e = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(@ptrCast(repl_e), "replace with");
    // The plan, spelled out before anything is sent: how many change,
    // the first change, and what refuses it (a collision, a slash).
    const preview = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(preview), 0);
    c.gtk_label_set_wrap(@ptrCast(preview), 1);
    c.gtk_label_set_max_width_chars(@ptrCast(preview), 48);
    c.gtk_widget_add_css_class(preview, "dim-label");
    const apply = c.gtk_button_new_with_label("Rename selected");
    c.gtk_box_append(@ptrCast(box), find_e);
    c.gtk_box_append(@ptrCast(box), repl_e);
    c.gtk_box_append(@ptrCast(box), preview);
    c.gtk_box_append(@ptrCast(box), apply);
    const bctx = self.allocator.create(MenuCtx) catch {
        _ = c.g_object_ref_sink(popover);
        c.g_object_unref(popover);
        return;
    };
    bctx.* = .{
        .allocator = self.allocator,
        .view = self,
        .tab = tab,
        .path = null,
        .name = null,
        .is_dir = false,
        .popover = popover,
        .entry = find_e,
        .entry2 = repl_e,
        .preview = preview,
        .apply = apply,
    };
    _ = c.g_signal_connect_data(apply, "clicked", @ptrCast(&onBatchRenameApply), @ptrCast(bctx), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(find_e, "changed", @ptrCast(&onBatchRenameChanged), @ptrCast(bctx), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(repl_e, "changed", @ptrCast(&onBatchRenameChanged), @ptrCast(bctx), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(find_e, "activate", @ptrCast(&onBatchRenameEnter), @ptrCast(bctx), null, c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(repl_e, "activate", @ptrCast(&onBatchRenameEnter), @ptrCast(bctx), null, c.G_CONNECT_DEFAULT);
    refreshBatchPreview(bctx);
    popup(self, tab, popover, bctx, box, find_e);
}

/// Re-plan on every keystroke; Apply is sensitive only for a plan
/// that renames something and collides with nothing.
fn refreshBatchPreview(ctx: *MenuCtx) void {
    const find_txt = entryText(@ptrCast(ctx.entry.?));
    const repl_txt = entryText(@ptrCast(ctx.entry2.?));
    var plan = batchrename.plan(ctx.allocator, ctx.tab.selected.items, find_txt, repl_txt) catch return;
    defer plan.deinit(ctx.allocator);
    var buf: [512]u8 = undefined;
    var z: [520:0]u8 = undefined;
    const line = batchrename.describe(&plan, &buf);
    const zl = std.fmt.bufPrintSentinel(&z, "{s}", .{line}, 0) catch return;
    c.gtk_label_set_text(@ptrCast(ctx.preview.?), zl.ptr);
    c.gtk_widget_set_sensitive(ctx.apply.?, if (plan.ok()) 1 else 0);
}

fn onBatchRenameChanged(_: *c.GtkEditable, user: ?*anyopaque) callconv(.c) void {
    refreshBatchPreview(cast.userData(MenuCtx, user));
}

fn onBatchRenameEnter(_: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    if (c.gtk_widget_get_sensitive(ctx.apply.?) == 0) return;
    onBatchRenameApply(@ptrCast(ctx.apply.?), user);
}

pub fn onBatchRenameApply(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(MenuCtx, user);
    const find_txt = entryText(@ptrCast(ctx.entry.?));
    const repl_txt = entryText(@ptrCast(ctx.entry2.?));
    ops.batchRenameSelected(ctx.view, ctx.tab, find_txt, repl_txt);
    menuDone(ctx);
}
