//! Markdown in the editor face: the keys that write it (the work is in
//! `editor/mdwrite.zig`), and links, which are followed in any document:
//! with Ctrl and a click, from the menu, or at the caret.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const paths = @import("../filebrowser/paths.zig");
const markdown = @import("../editor/markdown.zig");
const mdwrite = @import("../editor/mdwrite.zig");
const links = @import("../editor/links.zig");
const Kind = @import("../editor/kind.zig").Kind;
const vm = @import("../editor/view_model.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;

pub fn isMarkdown(tab: *const ETab) bool {
    return if (tab.file.hl) |hl| hl.md != null else false;
}

/// The lines of a Markdown document, up to date with its text.
fn blocks(tab: *ETab) ?*markdown.Blocks {
    const hl = tab.file.hl orelse return null;
    const md = if (hl.md) |*m| m else return null;
    md.sync(&tab.doc.rope) catch return null;
    return md;
}

// ---- writing --------------------------------------------------------

/// Enter in a list or a quotation. @return false when it is any other Enter.
pub fn enter(view: *EditorView, tab: *ETab, shift: bool) bool {
    if (!view.continue_lists) return false;
    const md = blocks(tab) orelse return false;
    const how: mdwrite.Enter = if (shift) .line else .item;
    if (!(mdwrite.newline(view.allocator, tab.doc, &tab.sels, md, how) catch false)) return false;
    view.afterExternalEdit(tab);
    return true;
}

/// Tab or Shift+Tab on a list item. @return false when it is any other Tab.
pub fn nest(view: *EditorView, tab: *ETab, deeper: bool) bool {
    if (!view.continue_lists) return false;
    const md = blocks(tab) orelse return false;
    if (!(mdwrite.nest(view.allocator, tab.doc, &tab.sels, md, deeper, tab.file.language.indent.size) catch false)) return false;
    view.afterExternalEdit(tab);
    return true;
}

/// Columns the selected lines move to be a level deeper, or one out.
pub fn levelWidth(view: *EditorView, tab: *ETab, deeper: bool) usize {
    const size: usize = tab.file.language.indent.size;
    if (!view.continue_lists) return size;
    const md = blocks(tab) orelse return size;
    const n = (mdwrite.level(view.allocator, tab.doc, &tab.sels, md, deeper) catch null) orelse return size;
    return if (deeper) @max(size, n) else n;
}

pub fn toggleMark(view: *EditorView, tab: *ETab, kind: Kind) void {
    const md = blocks(tab) orelse return view.setStatusText("Bold and italic are for Markdown documents.");
    const before = tab.doc.revision;
    if (!(mdwrite.toggleMark(view.allocator, tab.doc, &tab.sels, md, kind) catch false))
        return view.setStatusText("There are no words to mark here.");
    // Stepping out of marked words changes nothing in the text.
    if (tab.doc.revision == before) view.afterExternalMove(tab) else view.afterExternalEdit(tab);
}

// ---- links ----------------------------------------------------------

const Address = struct {
    text: []const u8,
    /// It stands in the text as it is, not in a Markdown link.
    written: bool,
};

/// Longer lines have no link worth looking for at every move of the mouse.
const MAX_LINE = 64 * 1024;

fn addressAt(a: std.mem.Allocator, tab: *ETab, offset: usize) ?Address {
    const lb = vm.lineBoundsAt(tab.doc, offset);
    if (lb.end - lb.start > MAX_LINE) return null;
    if (blocks(tab)) |md| {
        if (md.linkAt(&tab.doc.rope, offset) catch null) |l| {
            const target = a.dupe(u8, l.target) catch return null;
            if (!l.named) return .{ .text = target, .written = false };
            if (md.addressOf(a, &tab.doc.rope, target) catch null) |t| return .{ .text = t, .written = false };
        }
    }
    const line = tab.doc.rope.sliceAlloc(a, lb.start, lb.end) catch return null;
    const f = links.inLine(line, offset - lb.start) orelse return null;
    return .{ .text = line[f.from..f.to], .written = true };
}

pub fn hasLink(tab: *ETab, offset: usize) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    return addressAt(arena.allocator(), tab, offset) != null;
}

/// Follow the link at `offset`. @return false when there is none.
pub fn openLink(view: *EditorView, tab: *ETab, offset: usize) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const address = addressAt(a, tab, offset) orelse return false;
    view.clearStatusNote();
    var buf: [4096]u8 = undefined;
    switch (links.read(address.text, address.written, &buf)) {
        .other => say(view, "Nothing here opens {s}", address.text),
        .uri => |uri| {
            const z = a.dupeSentinel(u8, uri, 0) catch return true;
            if (!launch(z)) say(view, "No program opened {s}", uri);
        },
        .heading => |name| {
            const line = (if (blocks(tab)) |md| md.headingOf(&tab.doc.rope, name) catch null else null) orelse {
                say(view, "There is no heading #{s} here", name);
                return true;
            };
            view.applyWantPos(tab, .{ .at = .{ .line = std.math.cast(u32, line) orelse 0, .character = 0 }, .enc = .utf8 });
        },
        .file => |file| openFile(view, tab, a, file),
    }
    return true;
}

fn openFile(view: *EditorView, tab: *ETab, a: std.mem.Allocator, file: links.File) void {
    const loc: paths.Loc = if (tab.file.spec) |s| paths.parseSpec(s) else .{ .host = null, .current_host = true, .path = "" };
    const relative = file.path[0] != '/' and !std.mem.startsWith(u8, file.path, "~/");
    if (relative and tab.file.spec == null)
        return view.setStatusText("This link starts from the document's folder: save the document first.");
    const home: ?[]const u8 = if (loc.host == null) (if (c.getenv("HOME")) |h| std.mem.span(h) else null) else null;
    const path = links.resolve(a, std.fs.path.dirname(loc.path) orelse "/", home, file.path) catch |err| switch (err) {
        error.NoHome => return say(view, "{s} is not followed on another computer", file.path),
        error.OutOfMemory => return,
    };
    const place: ?ev.Place = if (file.line) |l| .{
        .at = .{ .line = std.math.cast(u32, l -| 1) orelse 0, .character = std.math.cast(u32, file.col -| 1) orelse 0 },
        .enc = .utf8,
    } else null;
    const spec = paths.formatSpecAlloc(a, loc.host, path) catch return;
    if (loc.host != null) return openHere(view, spec, place);
    // A folder or a picture is for another program: look what it is.
    const ask = Ask.create(view, spec, place) orelse return;
    const z = a.dupeSentinel(u8, path, 0) catch return ask.destroy();
    const gfile = c.g_file_new_for_path(z.ptr);
    // The query holds its own reference to the file.
    defer c.g_object_unref(gfile);
    c.g_file_query_info_async(gfile, "standard::type,standard::content-type", c.G_FILE_QUERY_INFO_NONE, c.G_PRIORITY_DEFAULT, null, @ptrCast(&onAsked), ask);
}

fn openHere(view: *EditorView, spec: []const u8, place: ?ev.Place) void {
    if (place) |p| view.openSpecAt(spec, p) else view.openSpec(spec, null);
    view.focusFace();
}

/// What a file is, asked before it is opened.
const Ask = struct {
    fence: *ev.Fence,
    spec: []u8,
    place: ?ev.Place,

    const wa = std.heap.c_allocator;

    fn create(view: *EditorView, spec: []const u8, place: ?ev.Place) ?*Ask {
        const self = wa.create(Ask) catch return null;
        const copy = wa.dupe(u8, spec) catch {
            wa.destroy(self);
            return null;
        };
        view.fence.ref();
        self.* = .{ .fence = view.fence, .spec = copy, .place = place };
        return self;
    }

    fn destroy(self: *Ask) void {
        self.fence.unref();
        wa.free(self.spec);
        wa.destroy(self);
    }
};

fn onAsked(source: ?*c.GObject, result: ?*c.GAsyncResult, user: ?*anyopaque) callconv(.c) void {
    const ask = cast.userData(Ask, user);
    defer ask.destroy();
    var err: ?*c.GError = null;
    const info = c.g_file_query_info_finish(@ptrCast(source), result, @ptrCast(&err));
    defer if (err) |e| c.g_error_free(e);
    defer if (info) |i| c.g_object_unref(i);
    const view = ask.fence.viewIfAlive() orelse return;
    const path = paths.parseSpec(ask.spec).path;
    const i = info orelse {
        const e = err orelse return;
        if (c.g_error_matches(e, c.g_io_error_quark(), c.G_IO_ERROR_NOT_FOUND) != 0) return say(view, "There is no {s}", path);
        return say(view, "{s}", std.mem.span(e.message));
    };
    if (isForOthers(i)) {
        const uri = c.g_file_get_uri(@ptrCast(source));
        defer c.g_free(uri);
        if (launch(uri)) return;
        if (c.g_file_info_get_file_type(i) == c.G_FILE_TYPE_DIRECTORY) return say(view, "No program opened {s}", path);
    }
    openHere(view, ask.spec, ask.place);
}

/// A folder, or a file that is known and is not text.
fn isForOthers(info: *c.GFileInfo) bool {
    if (c.g_file_info_get_file_type(info) == c.G_FILE_TYPE_DIRECTORY) return true;
    const kind = c.g_file_info_get_content_type(info) orelse return false;
    if (c.g_content_type_is_unknown(kind) != 0) return false;
    for ([_][*:0]const u8{ "text/plain", "application/x-zerosize", "application/json", "application/xml" }) |text| {
        const t = c.g_content_type_from_mime_type(text) orelse continue;
        defer c.g_free(t);
        if (c.g_content_type_is_a(kind, t) != 0) return false;
    }
    return true;
}

fn launch(uri: [*c]const u8) bool {
    var err: ?*c.GError = null;
    defer if (err) |e| c.g_error_free(e);
    return c.g_app_info_launch_default_for_uri(uri, null, @ptrCast(&err)) != 0;
}

fn say(view: *EditorView, comptime fmt: []const u8, what: []const u8) void {
    var buf: [512]u8 = undefined;
    var n = @min(what.len, 300);
    while (n < what.len and n > 0 and (what[n] & 0xC0) == 0x80) n -= 1;
    view.setStatusText((std.fmt.bufPrintSentinel(&buf, fmt ++ ".", .{what[0..n]}, 0) catch return).ptr);
}
