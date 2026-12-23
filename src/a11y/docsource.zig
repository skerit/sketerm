//! Editor-document `atspi.Source`: the rope through `docview.zig`.
//!
//! Resolves the ACTIVE document through a callback, so this file never
//! imports the editor (which imports the pane, which imports the
//! bridge). Byte<->character conversion is the rope's own O(log n)
//! aggregate descent (docview.byteToChar / charToByte), so no
//! conversion state lives here.
//!
//! Everything here reads `Document.rope`. Inlay hints, diagnostics
//! decorations, the caret's own glyph and every other display-only
//! overlay live in the layout/LSP layers and append no bytes to the
//! rope, so they are absent from the accessible text and shift no
//! accessible offset by construction — the accessible text is the
//! document, not the rendering.

const std = @import("std");
const c = @import("../c.zig").c;
const atspi = @import("atspi.zig");
const docview = @import("docview.zig");
const docmod = @import("../editor/document.zig");
const Document = docmod.Document;
const tr = @import("../editor/transaction.zig");

/// Per-canvas document source. Lives as a field of the editor face
/// (it must outlive the GL area) and is severed with it.
/// The zero value is inert (`get == null` answers every query with
/// "no document") and safe to `deinit`, so a face that dies before it
/// builds its widgets needs no separate guard.
pub const DocSource = struct {
    ctx: ?*anyopaque = null,
    /// Resolve the active document + selections; null when there is
    /// none (no tab open, or one still loading asynchronously).
    get: ?*const fn (ctx: *anyopaque) ?docview.Target = null,
    /// Exact edit ranges captured via Document observer slot 3 — what
    /// lets a change OUTSIDE the caret's diff region (reload,
    /// replace-all, format-on-save) still be announced precisely.
    /// Attach `editObserver()` to every document this canvas shows.
    log: docview.ChangeLog = .{},
    /// The canvas this source feeds; set by `newArea`, needed so the
    /// preedit relay below can reach the bridge's per-widget state.
    /// NOT owned; nulled by the widget's own destroy signal (DocSource
    /// outlives the GL area by contract), so a late relay call cannot
    /// touch a dead widget.
    area: ?*c.GtkWidget = null,
    allocator: std.mem.Allocator = std.heap.page_allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        ctx: *anyopaque,
        get: *const fn (ctx: *anyopaque) ?docview.Target,
    ) DocSource {
        return .{
            .ctx = ctx,
            .get = get,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *DocSource) void {
        _ = self;
    }

    /// The Document edit-observer hook feeding `log` (slot 3; see
    /// document.zig). Keyed on `ctx == self`, so re-attaching after a
    /// document swap replaces rather than double-registers.
    pub fn editObserver(self: *DocSource) docmod.EditObserver {
        return .{ .ctx = @ptrCast(self), .before_apply = onDocEdits };
    }

    /// Relay the IME's uncommitted composition to a screen reader (an
    /// AT-SPI announcement; see `atspi.announcePreedit`). Call from the
    /// face's preedit-changed hook with the current preedit string.
    pub fn setPreedit(self: *DocSource, text: []const u8) void {
        atspi.announcePreedit(self.area orelse return, text);
    }

    /// Composition ended (committed or cancelled): cancel any pending
    /// announcement. Committed text announces itself through the
    /// document's own change events.
    pub fn clearPreedit(self: *DocSource) void {
        atspi.announcePreedit(self.area orelse return, "");
    }

    pub fn source(self: *DocSource) atspi.Source {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }

    /// The owner is going away while the canvas may live on (GTK keeps a widget whose event is being handled).
    pub fn sever(self: *DocSource) void {
        const area = self.area orelse return;
        self.area = null;
        atspi.sever(area);
        _ = c.g_signal_handlers_disconnect_matched(@ptrCast(area), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, @ptrCast(self));
    }
};

/// Create an editor canvas: a SketermEditArea (role TEXT_BOX, editable,
/// multi-line) bound to `ds`.
pub fn newArea(ds: *DocSource, label: [*:0]const u8) *c.GtkWidget {
    const w = atspi.newArea(.text_box, ds.source(), label, ds.allocator);
    ds.area = w;
    _ = c.g_signal_connect_data(w, "destroy", @ptrCast(&onAreaDestroy), @ptrCast(ds), null, c.G_CONNECT_DEFAULT);
    return w;
}

fn onAreaDestroy(_: ?*c.GtkWidget, user: c.gpointer) callconv(.c) void {
    const ds: *DocSource = @ptrCast(@alignCast(user.?));
    ds.area = null;
}

const vtable: atspi.VTable = .{
    .contents = contents,
    .contentsAt = contentsAt,
    .caret = caret,
    .selections = selections,
    .region = region,
    .changes = changes,
};

fn onDocEdits(ctx: *anyopaque, doc: *const Document, edits: []const tr.Edit) void {
    const ds: *DocSource = @ptrCast(@alignCast(ctx));
    ds.log.observe(doc, edits);
}

fn resolve(ctx: *anyopaque) ?struct { ds: *DocSource, t: docview.Target } {
    const ds: *DocSource = @ptrCast(@alignCast(ctx));
    const get = ds.get orelse return null;
    const t = get(ds.ctx orelse return null) orelse return null;
    return .{ .ds = ds, .t = t };
}

fn contents(ctx: *anyopaque, alloc: std.mem.Allocator, c0: u32, c1: u32) ?[]u8 {
    const r = resolve(ctx) orelse return null;
    return docview.contents(r.t, alloc, c0, c1) catch null;
}

fn contentsAt(ctx: *anyopaque, alloc: std.mem.Allocator, off: u32, gran: atspi.Gran) ?atspi.Chunk {
    const r = resolve(ctx) orelse return null;
    const range = switch (gran) {
        .character => docview.charRange(r.t, off),
        .word => docview.wordRange(r.t, alloc, off),
        .line => docview.lineRange(r.t, off),
    };
    const text = docview.contents(r.t, alloc, range.start, range.end) catch return null;
    return .{ .text = text, .start = range.start, .end = range.end };
}

fn caret(ctx: *anyopaque) u32 {
    const r = resolve(ctx) orelse return 0;
    return docview.caret(r.t);
}

fn selections(ctx: *anyopaque, alloc: std.mem.Allocator) []atspi.Range {
    const r = resolve(ctx) orelse return &.{};
    const ranges = docview.selections(r.t, alloc) catch return &.{};
    // docview.Range and atspi.Range are the same two u32 fields; the
    // duplication is the price of docview staying GTK-free.
    if (ranges.len == 0) return &.{};
    const out = alloc.alloc(atspi.Range, ranges.len) catch {
        alloc.free(ranges);
        return &.{};
    };
    for (ranges, 0..) |x, i| out[i] = .{ .start = x.start, .end = x.end };
    alloc.free(ranges);
    return out;
}

/// Null also when several edits came since the last take: the log cannot
/// compose them, and a range must never be made up.
fn changes(ctx: *anyopaque, out: *[atspi.MAX_CHANGES]atspi.Change) ?[]const atspi.Change {
    comptime std.debug.assert(atspi.MAX_CHANGES >= docview.ChangeLog.MAX_ENTRIES);
    const r = resolve(ctx) orelse return null;
    var buf: [docview.ChangeLog.MAX_ENTRIES]docview.CharChange = undefined;
    const taken = r.ds.log.take(r.t.doc, &buf) orelse return null;
    for (taken, out[0..taken.len]) |x, *o| o.* = .{ .start = x.start, .removed = x.removed, .inserted = x.inserted };
    return out[0..taken.len];
}

fn region(ctx: *anyopaque, alloc: std.mem.Allocator) ?atspi.Region {
    const r = resolve(ctx) orelse return null;
    const reg = (docview.region(r.t, alloc) catch return null) orelse return null;
    return .{ .text = reg.text, .char0 = reg.char0, .key = reg.key };
}
