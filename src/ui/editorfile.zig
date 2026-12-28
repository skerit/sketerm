//! What there is ONCE of an open document, however many halves of the window show it: the text with its undo steps,
//! the file on disk with its loads and saves, the crash record, the colours. An `ETab` is one view of it and owns
//! only what each view has for itself: carets, scroll place, folds, wrapping, layout.
//!
//! The first view makes it (`EditorView.addTab`), another joins (`EditorView.addViewOf`), and it goes with the last
//! one that leaves, whichever that is. All views of one document are in one window.
//!
//! Work that ends later (a load, a save, a parse on another thread) names it by `id` and looks it up with `find`: it
//! reaches the document as long as ANY view of it is left. Main thread only.

const std = @import("std");
const Document = @import("../editor/document.zig").Document;
const tr = @import("../editor/transaction.zig");
const reload = @import("../editor/reload.zig");
const syntax = @import("../editor/syntax.zig");
const doclang = @import("../editor/doclang.zig");
const editorjournal = @import("editorjournal.zig");
const editorlsp = @import("editorlsp.zig");
const editortabs = @import("editortabs.zig");
const ev = @import("editorview.zig");
const ETab = ev.ETab;

/// Halves that can show one document.
pub const MAX_VIEWS = syntax.SEATS;

var next_id: u64 = 1;
var first: ?*OpenFile = null;

/// The open document `id`, null when its last view closed.
pub fn find(id: u64) ?*OpenFile {
    var at = first;
    while (at) |file| : (at = file.next) if (file.id == id) return file;
    return null;
}

pub const OpenFile = struct {
    alloc: std.mem.Allocator,
    id: u64 = 0,
    /// The list `find` walks.
    next: ?*OpenFile = null,
    /// Its views, in the order they came.
    views: [MAX_VIEWS]*ETab = undefined,
    n: usize = 0,

    doc: Document,
    /// Host-qualified spec; null = a note that was never saved.
    spec: ?[]u8 = null,
    /// The name of a document without a file.
    note: editortabs.NoteName = .{},
    /// The document's language, indentation and grammar-less structure
    /// fallbacks (editor/doclang.zig; wired by ui/editorlang.zig).
    language: doclang.DocLang,
    /// Syntax highlighter, null for plain text (unknown language or
    /// `editor_syntax = false`). Owned.
    hl: ?*syntax.Highlighter = null,
    hl_lang: ?syntax.Lang = null,
    /// What the language server knows of it, held by the views' `TabState`s.
    talk: ?*editorlsp.Talk = null,

    // ---- the file on disk ---------------------------------------------

    /// Identity of the file as of the last load/save: the save
    /// conflict baseline AND the reference every disk probe compares
    /// against.
    disk: reload.DiskState = .{},
    /// The most recent probe result, whatever the verdict.
    seen: reload.DiskState = .{},
    /// Probe result the user dismissed the banner for; the banner stays
    /// down until the file moves on from it.
    dismissed: ?reload.DiskState = null,
    /// Which inline banner this document wants, in every half that has it
    /// in front.
    alert: ev.Alert = .none,
    /// The banner was raised by a REFUSED SAVE rather than by a probe —
    /// same state, different wording.
    alert_from_save: bool = false,
    /// The in-flight load is a history-preserving reload: the arriving
    /// bytes are DIFFED onto the live document as one transaction
    /// (editor/diff.zig) instead of replacing it, so carets/scroll map
    /// through and undo walks back through the reload.
    keep_active: bool = false,
    loading: bool = false,
    /// Never shown yet, so nothing was read, laid out, parsed or asked of
    /// a server: the file is loaded by `EditorView.wake`. `loading` is
    /// true and `doc` is frozen all the while, so every path that waits
    /// for a load already leaves the document alone.
    unloaded: bool = false,
    /// Generation for in-flight IO; 0 = idle. One load or save at a time.
    io_gen: u64 = 0,
    next_io_gen: u64 = 1,
    /// Invalidates probes even when a load or save finished before they returned.
    disk_epoch: u64 = 0,
    /// A look at the file on disk came to nothing because of a save; it is
    /// taken when that ends.
    look_again: bool = false,
    /// A save was asked for during a save, which has the text of its start.
    save_again: bool = false,
    /// Undoing to the old disk state while a different write is pending still needs protection.
    saving_state: ?u64 = null,
    save_as_spec: ?[]u8 = null,
    /// A session opened it: the tab stays when its file is gone or cannot
    /// be read, and says so, for the file may be back tomorrow.
    restored: bool = false,
    /// Its file could not be read (`load_error`): the empty text is a
    /// frozen stand-in and must never be saved over it.
    unread: bool = false,
    /// Why not, for the banner.
    load_error: [96]u8 = undefined,
    load_error_len: usize = 0,

    /// Crash-recovery slot (ui/editorjournal.zig): opened on the first
    /// tick that finds this buffer dirty and held, lock included, for the
    /// document's lifetime, so no other process offers OUR record while we
    /// are alive.
    journal: ?*editorjournal.Slot = null,
    /// Journaling gave up on this buffer (over `journal.MAX_CONTENT`).
    /// Reported once; never retried.
    journal_off: bool = false,

    /// One that nobody can `find`, with nothing loading.
    pub fn init(alloc: std.mem.Allocator, doc: Document) OpenFile {
        return .{ .alloc = alloc, .doc = doc, .language = .init(alloc) };
    }

    /// An empty document of `spec`, still to be loaded. It lives until the last view leaves.
    pub fn create(alloc: std.mem.Allocator, spec: ?[]const u8) !*OpenFile {
        const self = try alloc.create(OpenFile);
        errdefer alloc.destroy(self);
        self.* = .init(alloc, Document.initEmpty(alloc));
        if (spec) |s| self.spec = try alloc.dupe(u8, s);
        self.unloaded = true;
        self.loading = true;
        self.doc.frozen = true;
        self.id = next_id;
        next_id += 1;
        self.next = first;
        first = self;
        self.observe();
        return self;
    }

    fn destroy(self: *OpenFile) void {
        var at = &first;
        while (at.*) |file| : (at = &file.next) if (file == self) {
            at.* = self.next;
            break;
        };
        // A parse still running elsewhere is told to stop; its answer finds
        // no document of this id.
        if (self.hl) |hl| {
            hl.deinit();
            self.alloc.destroy(hl);
        }
        self.doc.clearObservers();
        self.language.deinit();
        self.doc.deinit();
        if (self.spec) |s| self.alloc.free(s);
        if (self.save_as_spec) |s| self.alloc.free(s);
        self.alloc.destroy(self);
    }

    /// No view could be made of it.
    pub fn abandon(self: *OpenFile) ?*ETab {
        if (self.n == 0) self.destroy();
        return null;
    }

    // ---- views --------------------------------------------------------

    pub fn tabs(self: *const OpenFile) []const *ETab {
        return self.views[0..self.n];
    }

    pub fn saving(self: *const OpenFile) bool {
        return self.io_gen != 0 and !self.loading;
    }

    pub fn join(self: *OpenFile, tab: *ETab) void {
        self.views[self.n] = tab;
        self.n += 1;
        self.seat();
    }

    /// `tab` closes. The document goes too when it was the last one, and its crash record with it.
    pub fn leave(self: *OpenFile, tab: *ETab) void {
        if (self.n == 1) {
            editorjournal.release(tab);
            return self.destroy();
        }
        const at = std.mem.indexOfScalar(*ETab, self.tabs(), tab) orelse return;
        for (at..self.n - 1) |i| self.views[i] = self.views[i + 1];
        self.n -= 1;
        self.seat();
        // Its view may have been the one that kept the record up to date.
        if (tab.isDirty()) editorjournal.arm(self.views[0].view);
    }

    fn seat(self: *OpenFile) void {
        for (self.tabs(), 0..) |t, i| t.layout.seat = i;
    }

    pub fn isShared(self: *const OpenFile) bool {
        return self.n > 1;
    }

    /// The view of this document that `view` has.
    pub fn tabIn(self: *const OpenFile, view: *const ev.EditorView) ?*ETab {
        for (self.tabs()) |t| if (t.view == view) return t;
        return null;
    }

    /// A view beside `tab`.
    pub fn twin(self: *const OpenFile, tab: *const ETab) ?*ETab {
        for (self.tabs()) |t| if (t != tab) return t;
        return null;
    }

    /// The view used last of those that were ever shown: who is told what became of a load or a save.
    pub fn front(self: *const OpenFile) *ETab {
        var best = self.views[0];
        for (self.tabs()[1..]) |t| if (best.asleep or (!t.asleep and t.last_used > best.last_used)) {
            best = t;
        };
        return best;
    }

    /// Whether some half shows it now.
    pub fn onScreen(self: *const OpenFile) bool {
        for (self.tabs()) |t| if (t.view.active == t) return true;
        return false;
    }

    pub fn isDirty(self: *const OpenFile) bool {
        return self.doc.isDirty() or (self.saving_state != null and self.saving_state.? != self.doc.state());
    }

    // ---- edits --------------------------------------------------------

    /// Listen to the document, which a load or a recovery REPLACES and its observers with it.
    pub fn observe(self: *OpenFile) void {
        self.doc.addObserver(.{ .ctx = self, .before_apply = observeEdits });
    }

    /// Every view carries what it keeps by position through every edit, undo and redo included.
    fn observeEdits(ctx: *anyopaque, doc: *const Document, edits: []const tr.Edit) void {
        const self: *OpenFile = @ptrCast(@alignCast(ctx));
        for (self.tabs()) |t| {
            t.observeEdits(doc, edits);
            const heard = t.view.a11y_src.editObserver();
            heard.before_apply(heard.ctx, doc, edits);
        }
    }

    /// What every half shows changed (the text, the name, saved or not): the views beside `tab` follow.
    pub fn tellOthers(self: *const OpenFile, tab: *const ETab) void {
        for (self.tabs()) |t| if (t != tab) t.view.follow(t);
    }
};

// ======================================================================
// Tests
// ======================================================================

/// For tests: a document nobody can `find`, with one view of it in `view`, which has no widgets.
pub const TestDoc = struct {
    file: OpenFile,
    tab: ETab,

    pub fn init(self: *TestDoc, view: *ev.EditorView, text: []const u8) !void {
        const a = view.allocator;
        self.file = .init(a, try Document.initFromBytes(a, text));
        errdefer self.file.doc.deinit();
        self.tab = try .init(view, &self.file);
        self.tab.asleep = false;
        self.file.join(&self.tab);
    }

    /// Frees no spec: a test names its file with what it likes.
    pub fn deinit(self: *TestDoc) void {
        self.tab.sels.deinit(self.file.alloc);
        self.file.language.deinit();
        self.file.doc.deinit();
    }
};

/// Two halves of a window without widgets, both showing one document, with the crash journal in a folder of its own.
const Halves = struct {
    views: [2]ev.EditorView,
    list: ev.Peers,
    /// The view of the document in each half.
    at: [2]*ETab,
    id: u64,
    dir: pathz.TempDir,
    env: @import("../util/env.zig").Saved,

    fn init(self: *Halves, text: []const u8) !void {
        const a = std.testing.allocator;
        self.env = .{};
        self.dir = pathz.TempDir.make("halves") orelse return error.SkipZigTest;
        try self.env.override("XDG_STATE_HOME", self.dir.pathZ());
        self.list = .{ .ctx = @ptrCast(self), .list = &peers, .open_beside = undefined };
        const file = try OpenFile.create(a, "/tmp/halves.txt");
        file.unloaded = false;
        file.loading = false;
        file.doc.frozen = false;
        for (&self.views, &self.at) |*view, *at| {
            view.* = .{ .allocator = a, .pass = undefined, .widgets_dead = true, .peers = &self.list };
            at.* = try a.create(ETab);
            at.*.* = try .init(view, file);
            at.*.asleep = false;
            file.join(at.*);
            try view.tabs.append(a, at.*);
            view.active = at.*;
        }
        self.id = file.id;
        try vm.insertText(a, &file.doc, &self.at[0].sels, text);
        file.doc.markSaved();
    }

    fn deinit(self: *Halves) void {
        for (&self.views) |*view| {
            while (view.tabs.items.len > 0) view.closeTabForce(view.tabs.items[0]);
            editorjournal.stopTimer(view);
            view.tabs.deinit(view.allocator);
            for (view.closed_docs.items) |d| {
                view.allocator.free(d.spec);
                view.allocator.free(d.project);
            }
            view.closed_docs.deinit(view.allocator);
        }
        self.env.restore();
        self.dir.remove();
    }

    fn peers(ctx: *anyopaque, out: []*ev.EditorView) usize {
        const self: *Halves = @ptrCast(@alignCast(ctx));
        for (&self.views, 0..) |*v, i| out[i] = v;
        return 2;
    }

    fn dirty(self: *Halves) usize {
        return self.views[0].dirtyCount() + self.views[1].dirtyCount();
    }
};

const pathz = @import("../util/pathz.zig");
const vm = @import("../editor/view_model.zig");
const journal = @import("../editor/journal.zig");
const t_ = std.testing;

test "editorfile: closing either view leaves the document to the other, saved or not" {
    for ([_]usize{ 0, 1 }) |goes| for ([_]bool{ false, true }) |unsaved| {
        const a = t_.allocator;
        var two: Halves = undefined;
        try two.init("one\ntwo\nthree\n");
        defer two.deinit();
        const file = find(two.id).?;
        const stays = 1 - goes;
        try t_.expect(file.isShared() and file.twin(two.at[goes]) == two.at[stays]);
        two.at[stays].sels.sels.items[0] = .caret(8);
        if (unsaved) {
            // Typed in the one that goes, on record like any unsaved text.
            two.at[goes].sels.sels.items[0] = .caret(0);
            try vm.insertText(a, &file.doc, &two.at[goes].sels, "zero\n");
            try editorjournal.store(two.at[goes]);
        }
        try t_.expectEqual(@as(usize, @intFromBool(unsaved)), two.dirty());

        // Nobody is asked: `requestCloseTab` would need a window for that.
        two.views[goes].requestCloseTab(two.at[goes]);
        try t_.expectEqual(@as(usize, 0), two.views[goes].tabs.items.len);
        try t_.expectEqual(@as(usize, 0), two.views[goes].closed_docs.items.len);
        try t_.expect(find(two.id) == file and !file.isShared());
        try t_.expect(two.at[stays].speaks() and two.at[stays].layout.seat == 0);
        try t_.expectEqual(@as(usize, @intFromBool(unsaved)), two.dirty());
        try t_.expectEqual(@as(usize, if (unsaved) 13 else 8), two.at[stays].sels.primary().head);
        try t_.expectEqual(unsaved, editorjournal.isStored(two.at[stays]));
        // The record is still written by somebody.
        try t_.expectEqual(unsaved, two.views[stays].journal_timer != 0);

        // One history: what the other view typed is undone here.
        if (unsaved) {
            try vm.undo(a, &file.doc, &two.at[stays].sels);
            try t_.expect(!file.isDirty());
            try vm.redo(a, &file.doc, &two.at[stays].sels);
        }
        two.views[stays].closeTabForce(two.at[stays]);
        try t_.expect(find(two.id) == null);
        try t_.expectEqual(@as(usize, 1), two.views[stays].closed_docs.items.len);
        const left = try journal.list(a);
        defer journal.freeEntries(a, left);
        try t_.expectEqual(@as(usize, 0), left.len);
    };
}

test "editorfile: a window that keeps its text writes one record for both views" {
    const a = t_.allocator;
    var two: Halves = undefined;
    try two.init("old");
    defer two.deinit();
    const file = find(two.id).?;
    try vm.insertText(a, &file.doc, &two.at[1].sels, "new ");
    for (&two.views) |*v| v.closing_keeps = true;
    for (&two.views) |*v| v.closeTabForce(v.tabs.items[0]);
    try t_.expect(find(two.id) == null);
    const left = try journal.list(a);
    defer journal.freeEntries(a, left);
    try t_.expectEqual(@as(usize, 1), left.len);
    var rec = try journal.read(a, left[0].key);
    defer rec.deinit(a);
    try t_.expectEqualStrings("new old", rec.content);
}

test "editorfile: an edit in one view carries caret, selection, place and folds of the other" {
    const a = t_.allocator;
    var two: Halves = undefined;
    try two.init("a\nb {\n  c\n}\nd\ne\nf\n");
    defer two.deinit();
    const file = find(two.id).?;
    const here = two.at[0];
    const there = two.at[1];
    here.sels.sels.items[0] = .caret(0);
    there.sels.sels.items[0] = .{ .anchor = 12, .head = 13 };
    there.anchor = .{ .line = 4 };
    try there.folds.fold(2, .{ .start_line = 1, .end_line = 3 });
    try vm.insertText(a, &file.doc, &here.sels, "x\ny\n");
    try t_.expectEqual(@as(usize, 4), here.sels.primary().head);
    try t_.expectEqual(@as(usize, 0), here.anchor.line);
    try t_.expectEqual(@TypeOf(there.sels.primary()){ .anchor = 16, .head = 17 }, there.sels.primary());
    try t_.expectEqual(@as(usize, 6), there.anchor.line);
    // One nobody looked at yet waits with its place, which moves along just the same.
    there.want_cursor = 12;
    there.want_top_line = 6;
    try t_.expect(here.folds.isEmpty() and !there.folds.isEmpty());
    // Undone in the other one: it goes to the change, this one's caret stays with its text.
    here.sels.sels.items[0] = .caret(17);
    here.anchor = .{ .line = 6 };
    try vm.undo(a, &file.doc, &there.sels);
    try t_.expectEqual(@as(usize, 13), here.sels.primary().head);
    try t_.expectEqual(@as(usize, 4), here.anchor.line);
    try vm.insertText(a, &file.doc, &here.sels, "z");
    try t_.expectEqual(@as(?usize, 12), there.want_cursor);
    here.sels.sels.items[0] = .caret(0);
    try vm.insertText(a, &file.doc, &here.sels, "z\n");
    try t_.expectEqual(@as(?usize, 14), there.want_cursor);
}
