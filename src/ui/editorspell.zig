//! Spell checking in the editor face, for Markdown and plain text. Only
//! the lines on screen are looked at, while a frame is built, and a word
//! is asked for once: after that its verdict is remembered. The
//! dictionaries are the process's, shared by every editor.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const spelling = @import("../util/spelling.zig");
const Words = @import("../editor/prosewords.zig").Words;
const structure = @import("../editor/structure.zig");
const vm = @import("../editor/view_model.zig");
const Selection = @import("../editor/selection.zig").Selection;
const Config = @import("../config.zig").Config;
const menuchrome = @import("menuchrome.zig");
const editormarkdown = @import("editormarkdown.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;

/// What new words may take of one frame; the rest is asked in the next.
const FRAME_US = 4_000;
const MAX_LINE = 16 * 1024;
const SUGGESTIONS = 5;

pub const State = struct {
    on: bool = false,
    /// Switched by hand: the setting no longer decides.
    chosen: bool = false,
    languages: [96]u8 = undefined,
    languages_len: usize = 0,
    /// The wrong words of the frame being built.
    marks: std.ArrayList(structure.Range) = .empty,
    lines: ?std.heap.ArenaAllocator = null,
    again: c_uint = 0,
    /// The wrong word the menu was opened on.
    hit: ?struct { tab: u64, revision: u64, range: structure.Range } = null,

    fn setting(self: *const State) []const u8 {
        return self.languages[0..self.languages_len];
    }
};

var shared: ?spelling.Speller = null;
/// The setting `shared` is for, also when it could not be opened.
var shared_for: State = .{};
var shared_tried = false;

fn speller(view: *EditorView) spelling.Speller.Error!*spelling.Speller {
    const want = view.spell.setting();
    if (shared_tried and std.mem.eql(u8, shared_for.setting(), want))
        return if (shared) |*s| s else error.NoDictionary;
    if (shared) |*s| s.close();
    shared = null;
    shared_tried = true;
    @memcpy(shared_for.languages[0..want.len], want);
    shared_for.languages_len = want.len;
    shared = try open(want);
    return &shared.?;
}

/// Without a setting it is the language of the system, and without a
/// dictionary for that, those there are.
fn open(want: []const u8) spelling.Speller.Error!spelling.Speller {
    const a = std.heap.c_allocator;
    if (want.len > 0) return spelling.Speller.open(a, want);
    const own = for ([_][*:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
        const v = std.mem.span(c.getenv(name) orelse continue);
        if (v.len > 0) break spelling.ofLocale(v);
    } else "";
    return spelling.Speller.open(a, own) catch |err| switch (err) {
        error.NoDictionary => {
            var buf: [256]u8 = undefined;
            return spelling.Speller.open(a, spelling.installed(&buf));
        },
        else => err,
    };
}

pub fn sync(view: *EditorView, cfg: *const Config) void {
    const st = &view.spell;
    const lang = cfg.editor_spell_languages;
    const n = @min(lang.len, st.languages.len);
    const other = !std.mem.eql(u8, st.setting(), lang[0..n]);
    @memcpy(st.languages[0..n], lang[0..n]);
    st.languages_len = n;
    const on = if (st.chosen) st.on else cfg.editor_spell_check;
    if (on == st.on and !(on and other)) return;
    set(view, on);
}

pub fn toggle(view: *EditorView) void {
    const on = !view.spell.on;
    var views: [ev.MAX_PEERS]*EditorView = undefined;
    for (views[0..view.siblings(&views)]) |v| {
        v.spell.chosen = true;
        set(v, on);
    }
}

fn set(view: *EditorView, on: bool) void {
    view.spell.on = on;
    view.queueRender();
    if (!on) return;
    _ = speller(view) catch |err| {
        view.spell.on = false;
        var list: [128]u8 = undefined;
        var buf: [256]u8 = undefined;
        const text = switch (err) {
            error.NoLibrary => "Spell checking needs the enchant library.",
            else => blk: {
                const all = spelling.installed(&list);
                if (all.len == 0) break :blk "There are no dictionaries: install one, such as hunspell-en_us.";
                break :blk std.fmt.bufPrintSentinel(&buf, "There is no dictionary for {s}, only for {s}.", .{ view.spell.setting(), all }, 0) catch return;
            },
        };
        view.setStatusText(text.ptr);
    };
}

pub fn deinit(view: *EditorView) void {
    stop(view);
    view.spell.marks.deinit(view.allocator);
    if (view.spell.lines) |*l| l.deinit();
}

/// Before the widgets go.
pub fn stop(view: *EditorView) void {
    if (view.spell.again != 0) _ = c.g_source_remove(view.spell.again);
    view.spell.again = 0;
}

fn isProse(tab: *const ETab) bool {
    return tab.file.language.lang == null or editormarkdown.isMarkdown(tab);
}

/// One line and what a dictionary may judge of it; null when it cannot be told yet.
fn wordsOf(a: std.mem.Allocator, tab: *ETab, line: usize) ?struct { at: usize, words: Words } {
    const rope = &tab.doc.rope;
    const start = rope.lineToOffset(line);
    const end = if (line + 1 < rope.lineCount()) rope.lineToOffset(line + 1) - 1 else rope.len();
    if (end == start or end - start > MAX_LINE) return null;
    const text = rope.sliceAlloc(a, start, end) catch return null;
    var kinds: ?[]u8 = null;
    if (tab.file.hl) |hl| {
        const k = a.alloc(u8, text.len) catch return null;
        hl.fillKindsFor(tab.layout.seat, tab.doc, start, end, k) catch return null;
        kinds = k;
    }
    return .{ .at = start, .words = .{ .text = text, .kinds = kinds } };
}

/// The wrong words in lines [from, to), valid until the next call. The
/// word being typed is left alone.
pub fn marks(view: *EditorView, tab: *ETab, from: usize, to: usize) []const structure.Range {
    const st = &view.spell;
    st.marks.clearRetainingCapacity();
    if (!st.on or !isProse(tab)) return &.{};
    const sp = speller(view) catch return &.{};
    if (st.lines == null) st.lines = .init(view.allocator);
    const typing: ?usize = if (view.focused and tab.sels.count() == 1 and tab.sels.primary().isCaret()) tab.sels.primary().head else null;
    const until = clock.nowUs() + FRAME_US;
    var late = false;
    for (from..@min(to, tab.doc.rope.lineCount())) |line| {
        _ = st.lines.?.reset(.retain_capacity);
        var l = wordsOf(st.lines.?.allocator(), tab, line) orelse continue;
        while (l.words.next()) |w| {
            const word = l.words.text[w.from..w.to];
            const right = sp.remembered(word) orelse blk: {
                if (!late) late = clock.nowUs() > until;
                break :blk late or sp.isRight(word);
            };
            if (right or typing == l.at + w.to) continue;
            st.marks.append(view.allocator, .{ .start = l.at + w.from, .end = l.at + w.to }) catch return st.marks.items;
        }
    }
    if (late and st.again == 0) st.again = c.g_idle_add(@ptrCast(&onAgain), @ptrCast(view));
    return st.marks.items;
}

fn onAgain(user: ?*anyopaque) callconv(.c) c.gboolean {
    const view = cast.userData(EditorView, user);
    view.spell.again = 0;
    view.queueRender();
    return 0;
}

// ---- the menu on a wrong word ----------------------------------------

/// Remember the wrong word at `offset`, if there is one, for `fillMenu`.
pub fn lookAt(view: *EditorView, tab: *ETab, offset: usize) void {
    const st = &view.spell;
    st.hit = null;
    if (!st.on or !isProse(tab)) return;
    const sp = speller(view) catch return;
    var arena = std.heap.ArenaAllocator.init(view.allocator);
    defer arena.deinit();
    var l = wordsOf(arena.allocator(), tab, tab.doc.rope.newlinesBefore(offset)) orelse return;
    while (l.words.next()) |w| {
        if (offset < l.at + w.from) return;
        if (offset > l.at + w.to or sp.isRight(l.words.text[w.from..w.to])) continue;
        st.hit = .{ .tab = tab.id, .revision = tab.doc.revision, .range = .{ .start = l.at + w.from, .end = l.at + w.to } };
        return;
    }
}

const Choice = struct {
    allocator: std.mem.Allocator,
    view: *EditorView,
    what: union(enum) { word: [:0]u8, add, ignore },

    fn free(user: ?*anyopaque, _: ?*c.GClosure) callconv(.c) void {
        const self = cast.userData(Choice, user);
        if (self.what == .word) self.allocator.free(self.what.word);
        self.allocator.destroy(self);
    }
};

/// Fill `box`, at the top of the context menu, with better words for the
/// one the menu is opened on; empty when there is none.
pub fn fillMenu(view: *EditorView, box: *c.GtkWidget, popover: *c.GtkWidget) void {
    while (c.gtk_widget_get_first_child(box)) |child| c.gtk_box_remove(@ptrCast(box), child);
    const word = hitWord(view) orelse return;
    defer view.allocator.free(word);
    const sp = speller(view) catch return;
    var better: [SUGGESTIONS][:0]u8 = undefined;
    const n = sp.suggest(view.allocator, word, &better);
    for (better[0..n]) |b| addRow(view, box, popover, "tools-check-spelling-symbolic", b, .{ .word = b });
    if (n == 0) {
        const none = menuchrome.makeRow("tools-check-spelling-symbolic", "No Suggestions", false);
        c.gtk_widget_set_sensitive(none, 0);
        c.gtk_box_append(@ptrCast(box), none);
    }
    addRow(view, box, popover, "list-add-symbolic", "Add to Dictionary", .add);
    addRow(view, box, popover, "edit-clear-symbolic", "Ignore This Word", .ignore);
    c.gtk_box_append(@ptrCast(box), c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));
}

/// `what` is this function's from here on.
fn addRow(view: *EditorView, box: *c.GtkWidget, popover: *c.GtkWidget, icon: [*:0]const u8, label: [*:0]const u8, what: @FieldType(Choice, "what")) void {
    const a = view.allocator;
    const ctx = a.create(Choice) catch {
        if (what == .word) a.free(what.word);
        return;
    };
    ctx.* = .{ .allocator = a, .view = view, .what = what };
    const row = menuchrome.makeRow(icon, label, false);
    _ = c.g_signal_connect_data(row, "clicked", @ptrCast(&onChoice), @ptrCast(ctx), @ptrCast(&Choice.free), c.G_CONNECT_DEFAULT);
    _ = c.g_signal_connect_data(row, "clicked", @ptrCast(&menuchrome.onItemClicked), @ptrCast(popover), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(box), row);
}

/// The wrong word, copied, while its document is as it was.
fn hitWord(view: *EditorView) ?[]u8 {
    const hit = view.spell.hit orelse return null;
    const tab = view.active orelse return null;
    if (tab.id != hit.tab or tab.doc.revision != hit.revision) return null;
    return tab.doc.rope.sliceAlloc(view.allocator, hit.range.start, hit.range.end) catch null;
}

fn onChoice(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const ctx = cast.userData(Choice, user);
    const view = ctx.view;
    const word = hitWord(view) orelse return;
    defer view.allocator.free(word);
    const tab = view.active.?;
    const range = view.spell.hit.?.range;
    switch (ctx.what) {
        .add, .ignore => {
            const sp = speller(view) catch return;
            if (ctx.what == .add) sp.add(word) else sp.ignore(word);
            view.queueRender();
        },
        .word => |better| {
            tab.sels.keepPrimaryOnly();
            tab.sels.sels.items[0] = .{ .anchor = range.start, .head = range.end };
            vm.insertText(view.allocator, tab.doc, &tab.sels, better) catch return;
            view.afterExternalEdit(tab);
        },
    }
}
