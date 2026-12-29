//! EditorView — the text-editor face on a Pane (browser-face
//! precedent: attach/detach via Pane's five-pointer contract, key
//! fallback to the pane's binding table, deferred teardown fenced by
//! `widgets_dead`).
//!
//! Structure: a TabHost whose notebook is a STRIP ONLY (pages are
//! empty zero-height boxes) above a GtkGrid holding ONE GtkGLArea
//! (inside a GtkOverlay that carries the find bar) plus a vertical and
//! a horizontal GtkScrollbar. Inactive tabs keep models only. The GL
//! realize/unrealize contract is Pane's exactly: adoptAreaApi +
//! forget-all on realize, releaseGL under a current context on
//! unrealize.
//!
//! ## Scroll position is an ANCHOR, not a pixel
//!
//! Each tab stores `(line, wrapped row, px offset)` plus an estimated
//! `RowIndex` — see render/editor_viewport.zig for the full rationale.
//! Consequences for anyone editing this file:
//! - NEVER reintroduce an absolute `scroll_y`; every jump goes through
//!   `setAnchorRow` / `scrollByPx`, which lay out only what they pass.
//! - Anything that changes the LINE COUNT, the wrap width or the wrap
//!   flag must call `resetRows` (the estimate is per-line).
//! - The vertical scrollbar's adjustment is in ESTIMATED rows; the
//!   `sb_guard` flag stops its value-changed handler from fighting the
//!   value we push into it.
//!
//! ## External changes
//!
//! Every open document's file is stat-probed when the user returns to
//! the editor (focus, tab switch, click); a clean buffer reloads
//! itself, a dirty one raises the inline banner. See the
//! "external-change detection" section below for why this is a poll
//! and not a daemon directory watch, and `editor/reload.zig` for the
//! predicate.
//!
//! Deliberate simplifications (documented, not accidental):
//! - Soft wrap breaks at UAX #14 opportunities (editor/linebreak.zig;
//!   CJK breaks between ideographs, trailing spaces hang) and falls
//!   back to a cluster boundary only for a token wider than the view;
//!   `editor_wrap_words = false` restores the anywhere-wrap.
//! - Find is literal by default; the `.*` toggle switches the bar to
//!   regular expressions (editor/search.zig + editor/regex.zig, which
//!   lists the syntax and what it deliberately leaves out).
//!   Replacements then expand `$1`..`$9` capture references.
//! - An external reload is applied as ONE transaction against the live
//!   document (editor/diff.zig), so undo history survives it and
//!   undoing past a reload restores the pre-reload text; only a FIRST
//!   load builds a fresh document.
//! - The IME preedit is laid out in its own throwaway Document, drawn
//!   OVER the text it will displace behind an opaque backing rect
//!   rather than reflowing the line; with several carets it shows at
//!   the primary caret only and commits to all of them.
//! - Undo/redo restore selections properly: Document hands back the
//!   edits it applied plus the pre-edit selection, so view_model
//!   restores or MAPS rather than clamping.
//! - Ctrl+Shift+S / Ctrl+Shift+Z are claimed by the editor face
//!   (Save As / Redo), shadowing the global save_layout /
//!   restore_closed_tab while the editor has focus.
//!
//! ## Structure (brackets / folding / expand-selection)
//!
//! All three ask the highlighter: the tree-sitter tree it keeps, or the
//! lines of Markdown's own reader — see editor/syntax.zig for the queries
//! and editor/structure.zig for the fold-anchoring rationale. Behaviour
//! that is a DECISION rather than a consequence:
//! - Bracket matching asks the tree first and takes its "no pair"
//!   answer as final; that is what keeps a bracket inside a string or
//!   a comment from matching. The depth-counting scanner runs only
//!   when there is no tree at all (no grammar, or `editor_syntax`
//!   off), and cannot see strings or comments.
//! - Folding never adds an absolute `scroll_y`. A folded line weighs
//!   ZERO rows in the RowIndex, so the anchor, the scrollbar and every
//!   row conversion stay correct with no second code path — which is
//!   also why the index is now allocated when folds exist even with
//!   soft wrap off.
//! - Folding a region containing carets pulls them to the header line;
//!   moving a caret INTO hidden text (Right off the end of a header, a
//!   find match, goto-line) unfolds instead. Up/Down never need that:
//!   `stepVisualRow` steps over folds.
//! - Fold regions are re-derived from the tree after every parse and
//!   NOT while it lags, so a fold keeps its last known lines until the
//!   parse lands rather than snapping to the indentation fallback for one
//!   frame.
//! - Shrink-selection replays a recorded stack, it never re-derives a
//!   smaller node: with several carets those are different sets. Any
//!   non-structural caret move or edit drops the stack.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const facehost = @import("facehost.zig");
const gl_mod = @import("../render/gl.zig");
const atlas_mod = @import("../render/atlas.zig");
const Atlas = atlas_mod.Atlas;
const font_mod = @import("../render/editor_font.zig");
const FontBook = font_mod.FontBook;
const layout_mod = @import("../render/editor_layout.zig");
const Layout = layout_mod.Layout;
const editor_pass = @import("../render/editor_pass.zig");
const EditorPass = editor_pass.EditorPass;
const viewport_mod = @import("../render/editor_viewport.zig");
const Anchor = viewport_mod.Anchor;
const RowIndex = viewport_mod.RowIndex;
const search = @import("../editor/search.zig");
const Document = @import("../editor/document.zig").Document;
const reload = @import("../editor/reload.zig");
const journal = @import("../editor/journal.zig");
const sel_mod = @import("../editor/selection.zig");
const Selection = sel_mod.Selection;
const SelectionSet = sel_mod.SelectionSet;
const vm = @import("../editor/view_model.zig");
const ecmd = @import("../editor/commands.zig");
const editormenu = @import("editormenu.zig");
const toolbtn = @import("toolbtn.zig");
const confirm = @import("confirm.zig");
const dragspecs = @import("dragspecs.zig");
const filedrop = @import("filedrop.zig");
const editor_model = @import("../editor/model.zig");
const syntax = @import("../editor/syntax.zig");
const structure = @import("../editor/structure.zig");
const viewfollow = @import("../editor/viewfollow.zig");
const project_mod = @import("../editor/project.zig");
const gitdiff = @import("../editor/gitdiff.zig");
const outline_mod = @import("../editor/outline.zig");
const psearch = @import("../editor/psearch.zig");
const tr = @import("../editor/transaction.zig");
const ediff = @import("../editor/diff.zig");
const theme_mod = @import("../editor/theme.zig");
const tabhost_mod = @import("tabhost.zig");
const sever_mod = @import("sever.zig");
const editortabs = @import("editortabs.zig");
const tabstrip = @import("tabstrip.zig");
const TabHost = tabhost_mod.TabHost;
const pane_mod = @import("pane.zig");
const Pane = pane_mod.Pane;
const paths = @import("../filebrowser/paths.zig");
const imhost = @import("imhost.zig");
const clipboard = @import("clipboard.zig");
const fsdrive = @import("../ipc/fsdrive.zig");
const muxclient = @import("../mux/client.zig");
const input = @import("input.zig");
const findbar = @import("findbar.zig");
const config_mod = @import("../config.zig");
const Config = config_mod.Config;
const OwnedFontSettings = @import("editorconfig.zig").OwnedFontSettings;
const fpicker = @import("../filebrowser/picker.zig");
const editorlsp = @import("editorlsp.zig");
const lsp_pos = @import("../lsp/position.zig");
const PickerWindow = @import("picker.zig").PickerWindow;
const editorproj = @import("editorproj.zig");
const editoroutline = @import("editoroutline.zig");
const editorlang = @import("editorlang.zig");
const doclang = @import("../editor/doclang.zig");
const indentation = @import("../editor/indentation.zig");
const editorfind = @import("editorfind.zig");
const editorkeys = @import("editorkeys.zig");
const editorio = @import("editorio.zig");
const editorjournal = @import("editorjournal.zig");
const openfile = @import("editorfile.zig");
const OpenFile = openfile.OpenFile;
const editorquick = @import("editorquick.zig");
const editorminimap = @import("editorminimap.zig");
const editormarkdown = @import("editormarkdown.zig");
const editorspell = @import("editorspell.zig");
const editorstatus = @import("editorstatus.zig");
const editorpath = @import("editorpath.zig");
const minimap = @import("../editor/minimap.zig");
const deferred = @import("../editor/deferred.zig");
const typeahead = @import("../editor/typeahead.zig");
const a11y = @import("../a11y/atspi.zig");
const a11ydoc = @import("../a11y/docsource.zig");
const docview = @import("../a11y/docview.zig");
const clock = @import("../util/clock.zig");

/// How long a frame may wait for the parse it is to show; most keys need
/// far less. A longer one goes to another thread (`scheduleParse`).
const PARSE_BUDGET_NS: u64 = 3 * std.time.ns_per_ms;
/// The same for a command that cannot do anything without the tree.
const PARSE_PATIENCE_NS: u64 = 100 * std.time.ns_per_ms;

/// Document tab ids are unique across EVERY editor face of the process:
/// a language server is shared between faces (editorlsp's registry), and
/// its requests are routed back to a tab by id alone.
var next_doc_tab_id: u64 = 1;
/// The last `ETab.last_used` given out, over every view of the process.
var last_use: u64 = 0;

/// The next `ETab.last_used`: higher than every one before it.
pub fn nextUse() u64 {
    last_use += 1;
    return last_use;
}

/// Editor views one window can have.
pub const MAX_PEERS = 8;

/// What the window around a view can do that the view cannot, set by the
/// owner of a split. `list` gives every view of the window; `open_beside`
/// opens a file in the other half, which it makes when there is none.
pub const Peers = struct {
    ctx: *anyopaque,
    list: *const fn (ctx: *anyopaque, out: []*EditorView) usize,
    open_beside: *const fn (ctx: *anyopaque, from: *EditorView, spec: []const u8, place: ?Place) void,
};

/// What a layout or a session remembers of a document.
pub fn fileState(tab: *const ETab, arena: std.mem.Allocator) !editor_model.FileState {
    var root_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const root: []const u8 = if (tab.project) |p| p.rootSpec(&root_buf) else tab.restored_project orelse "";
    return .{
        .spec = try arena.dupe(u8, tab.file.spec orelse ""),
        .cursor = @intCast(tab.restCaret()),
        .top_line = @intCast(tab.restTopLine()),
        .project = try arena.dupe(u8, root),
    };
}

/// Refcounted liveness fence shared by IO worker threads, GLib idle
/// deliveries, clipboard reads and dialog callbacks. The mutex only
/// matters for the worker threads; everything else runs on the main
/// loop.
pub const Fence = struct {
    mutex: c.pthread_mutex_t = undefined,
    refs: u32 = 1,
    alive: bool = true,
    view: *EditorView,

    fn create(view: *EditorView) ?*Fence {
        const self = std.heap.c_allocator.create(Fence) catch return null;
        self.* = .{ .view = view };
        if (c.pthread_mutex_init(&self.mutex, null) != 0) {
            std.heap.c_allocator.destroy(self);
            return null;
        }
        return self;
    }

    pub fn ref(self: *Fence) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.refs += 1;
        _ = c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn unref(self: *Fence) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.refs -= 1;
        const destroy = self.refs == 0;
        _ = c.pthread_mutex_unlock(&self.mutex);
        if (destroy) {
            _ = c.pthread_mutex_destroy(&self.mutex);
            std.heap.c_allocator.destroy(self);
        }
    }

    /// Kill + drop the owning reference (view teardown).
    fn close(self: *Fence) void {
        _ = c.pthread_mutex_lock(&self.mutex);
        self.alive = false;
        _ = c.pthread_mutex_unlock(&self.mutex);
        self.unref();
    }

    pub fn viewIfAlive(self: *Fence) ?*EditorView {
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        return if (self.alive) self.view else null;
    }
};

/// A place in a document, from 0. `enc` says what its `character`
/// counts: null for the units of the document's language server, `.utf8`
/// for bytes.
pub const Place = struct {
    at: lsp_pos.Position,
    enc: ?lsp_pos.Encoding = null,
};

/// One view of an open document: the tab of one half. What there is once
/// of the document is in `file`, which another half may show too. Models
/// only — the shared GLArea renders whichever tab is active.
pub const ETab = struct {
    view: *EditorView,
    id: u64,
    file: *OpenFile,
    /// `file.doc`.
    doc: *Document,
    /// Nobody saw this tab yet (`EditorView.wake`).
    asleep: bool = true,
    /// The lines as the minimap has them; empty while it is not shown.
    mini: minimap.Map = .init(std.heap.c_allocator),
    /// When this document was last in front (`nextUse`); higher is later.
    last_used: u64 = 0,
    /// The revision this view caught up with after an edit in another one.
    followed: u64 = 0,
    /// Empty strip-only notebook page (zero height).
    page: *c.GtkWidget,
    handle: *tabhost_mod.TabLabel,
    sels: SelectionSet,
    layout: Layout,
    /// First visible (line, wrapped row, px into that row).
    anchor: Anchor = .{},
    /// Estimated wrapped-row count per line (scrollbar geometry).
    rows: RowIndex,
    /// Line count / wrap width the `rows` index was built for; a
    /// mismatch means it must be reset before it is trusted.
    rows_lines: usize = 0,
    rows_wrap_width: f32 = 0,
    /// Fold epoch the row index's hidden flags were stamped for.
    rows_folds: u64 = 0,
    /// Horizontal scroll, px (wrap off only).
    scroll_x: f32 = 0,
    /// Widest row seen so far, px — the horizontal scrollbar's range
    /// (grows as the user scrolls, like the vertical estimate).
    max_width: f32 = 0,
    /// Soft wrap for this tab: what `editor_soft_wrap` says for its
    /// language, until somebody chose (`wrap_chosen`).
    wrap: bool = false,
    wrap_chosen: bool = false,
    /// Find-bar state, per tab so switching tabs keeps each one's
    /// matches. Matches are owned.
    matches: []search.Match = &.{},
    current_match: ?usize = null,
    /// Needle the current `matches` were computed for (owned, so a
    /// document edit can recompute without re-reading the entry).
    needle: []u8 = &.{},
    /// `EditorView.shown` when this tab last came to the front.
    shown_at: u64 = 0,
    /// Caret to restore once an async load lands.
    want_cursor: ?usize = null,
    /// This view closes once the save it asked for is through.
    close_after_save: bool = false,
    // ---- structure (brackets / folds / expand-selection) -------------
    //
    // Every cache below is keyed on `(doc.revision, hl.gen)` — the same
    // pair the layout cache and the highlighter's own kind window use —
    // plus whatever else the answer depends on. Nothing here may run a
    // whole-document tree query per frame.

    /// Folded regions, anchored by byte offset (editor/structure.zig
    /// explains why an offset and not a line number).
    folds: structure.FoldState,
    /// Bumped whenever the HIDDEN set actually changes; `ensureRows`
    /// watches it to know when to re-stamp the row index.
    folds_epoch: u64 = 0,
    /// (revision, highlighter gen) `folds` was last re-resolved at.
    folds_rev: u64 = 0,
    folds_gen: u64 = 0,
    folds_valid: bool = false,

    /// Gutter fold affordances for the visible line range.
    fold_markers: std.ArrayList(editor_pass.FoldMarker) = .empty,
    /// Cache key for `fold_markers`: revision, highlighter gen, the
    /// visible line range, and the fold epoch (folding changes which
    /// markers point which way).
    fm_rev: u64 = 0,
    fm_gen: u64 = 0,
    fm_epoch: u64 = 0,
    fm_from: usize = 0,
    fm_to: usize = 0,
    fm_valid: bool = false,

    /// Bracket boxes for the current carets (two ranges per matched
    /// caret).
    brackets: std.ArrayList(structure.Range) = .empty,
    /// Cache key: revision, highlighter gen, and a hash of the caret
    /// heads — a caret move is the only other thing that can change the
    /// answer.
    br_rev: u64 = 0,
    br_gen: u64 = 0,
    br_carets: u64 = 0,
    br_valid: bool = false,

    /// Expand/shrink trail (structure.SelectionStack).
    sel_stack: structure.SelectionStack,
    /// True while an expand/shrink is running, so the trail is not
    /// cleared by its own selection change.
    structural_move: bool = false,

    /// Language-server state: document sync queue, diagnostics store
    /// and the connection this document is attached to. Null until a
    /// server claims the file (no configured server, no installed
    /// binary, an unknown language and a remote spec all leave it
    /// null, silently).
    lsp: ?*editorlsp.TabState = null,
    /// Invalidates remote opens even when no TabState was bound yet.
    lsp_epoch: u64 = 0,
    /// Where the caret goes once the async load lands: a jump that had
    /// to open the file first.
    want_pos: ?Place = null,

    // ---- project layer -----------------------------------------------
    //
    // See editor/project.zig for the model and ui/editorproj.zig for the
    // daemon round trips. Everything here is null/empty for a loose file
    // with no project, which is what keeps single-file editing free.

    /// The project this document belongs to (refcounted in
    /// `EditorView.projects`), resolved asynchronously once the spec is
    /// known. Null = no project.
    project: ?*project_mod.Project = null,
    /// Non-zero while a project resolution is in flight; a mismatch at
    /// delivery means the tab was reused for another file.
    proj_gen: u64 = 0,

    /// Per-line VCS marks for the gutter, anchored by byte offset and
    /// carried through every edit by `observeEdits`.
    git: gitdiff.Marks,
    /// Non-zero while a gutter refresh is in flight.
    git_gen: u64 = 0,

    /// Symbol outline: LSP `documentSymbol` where a server answers, the
    /// Tree-sitter tree otherwise.
    outline: outline_mod.Outline,
    /// Document revision the outline was built at. Whether a request
    /// is outstanding is asked of the session, not tracked here.
    outline_rev: u64 = 0,

    /// Top visible LINE restored from the layout, applied once the
    /// async load lands (the anchor itself is a wrap-dependent quantity
    /// and cannot be persisted).
    want_top_line: ?usize = null,
    /// What was done to it before its text was there.
    ahead: typeahead.Queue = .{},
    /// Project root recorded by the layout, shown until the async
    /// re-derivation lands. Owned; dropped as soon as it does.
    restored_project: ?[]u8 = null,

    /// A view of `file` in `view`, still without a page in its row.
    pub fn init(view: *EditorView, file: *OpenFile) !ETab {
        const a = view.allocator;
        defer next_doc_tab_id += 1;
        return .{
            .view = view,
            .id = next_doc_tab_id,
            .file = file,
            .doc = &file.doc,
            .page = undefined,
            .handle = undefined,
            .sels = try SelectionSet.initSingle(a, Selection.caret(0)),
            .layout = Layout.init(a, &view.book),
            .rows = RowIndex.init(a),
            .folds = structure.FoldState.init(a),
            .sel_stack = structure.SelectionStack.init(a),
            .git = gitdiff.Marks.init(a),
            .outline = outline_mod.Outline.init(a),
        };
    }

    fn destroy(self: *ETab) void {
        const a = self.view.allocator;
        // Project first: the set is owned by the view and outlives us.
        self.view.projects.release(self.project);
        self.project = null;
        self.git.deinit();
        self.outline.deinit();
        if (self.restored_project) |rp| a.free(rp);
        // Normally `Manager.detachTab` has already run (closeTabForce);
        // this is the last-resort free for a tab destroyed on an error
        // path before it was ever listed.
        if (self.lsp) |st| {
            st.destroy();
            self.lsp = null;
        }
        self.folds.deinit();
        self.fold_markers.deinit(a);
        self.brackets.deinit(a);
        self.sel_stack.deinit();
        self.layout.hl = null;
        self.layout.deinit();
        self.rows.deinit();
        self.clearMatches();
        if (self.needle.len > 0) a.free(self.needle);
        self.ahead.deinit(a);
        self.mini.deinit();
        // Closing the last view of a document (or a clean quit, which
        // destroys every tab) is exactly the "no crash happened" case: its
        // record goes with it. A quit nobody confirmed writes it out instead.
        self.file.leave(self);
        self.sels.deinit(a);
        a.destroy(self);
    }

    /// Everything this tab anchors by POSITION maps through every edit
    /// exactly like selections do — and because the hook is on
    /// `applyEdits`, undo and redo carry them all too. An edit made from
    /// another view of the document also carries the carets and the place
    /// on screen, which this one moves itself when it types.
    pub fn observeEdits(self: *ETab, doc: *const Document, edits: []const tr.Edit) void {
        if (doc.by != &self.sels) {
            self.anchor.line = viewfollow.line(doc, edits, self.anchor.line);
            viewfollow.carets(&self.sels, doc, edits);
            self.sel_stack.clear();
            self.sels.forgetGoals();
            // Not shown yet: the place it waits with is a place in this text all the same.
            if (self.want_cursor) |at| self.want_cursor = tr.mapOffset(edits, @min(at, doc.rope.len()), .other);
            if (self.want_top_line) |l| self.want_top_line = viewfollow.line(doc, edits, l);
        }
        self.moveLines(doc, edits);
        self.mini.noteEdits(doc, edits);
        if (!self.folds.isEmpty()) self.folds.mapThrough(edits);
        self.git.mapThrough(edits);
        self.outline.mapThrough(edits);
        self.folds_valid = false;
        self.fm_valid = false;
        self.br_valid = false;
    }

    /// Keep what is known per line (its glyphs, its rows) under the number
    /// the line has after `edits`. Edits in many places start over.
    fn moveLines(self: *ETab, doc: *const Document, edits: []const tr.Edit) void {
        const known = self.rows_lines == doc.rope.lineCount();
        if (edits.len > 32) {
            self.rows_lines = 0;
            return;
        }
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const e = edits[i];
            const line = doc.rope.newlinesBefore(e.offset);
            const gone = doc.rope.newlinesBefore(e.offset + e.deleted_len) - line;
            const come = std.mem.count(u8, e.inserted, "\n");
            self.layout.moveLines(line, gone, come);
            if (!known) continue;
            self.rows.splice(line, gone, come);
            // A long paste is better guessed anew with everything else.
            self.rows_lines = if (come > 64) 0 else self.rows_lines - gone + come;
            if (come > 64) return;
        }
    }

    pub fn clearMatches(self: *ETab) void {
        if (self.matches.len > 0) self.view.allocator.free(self.matches);
        self.matches = &.{};
        self.current_match = null;
    }

    pub fn isDirty(self: *const ETab) bool {
        return self.file.isDirty();
    }

    /// Whether words typed into it wait for its text to be read. They are in no
    /// document and no record yet, so whoever closes it asks first.
    pub fn waits(self: *const ETab) bool {
        return self.file.loading and self.ahead.holdsText();
    }

    /// The one view that counts where every document counts once.
    pub fn speaks(self: *const ETab) bool {
        return self.file.views[0] == self;
    }

    /// Where the caret is, or will be once the file is loaded.
    pub fn restCaret(self: *const ETab) usize {
        return self.want_cursor orelse self.sels.primary().head;
    }

    /// The first visible line, now or once the file is loaded.
    pub fn restTopLine(self: *const ETab) usize {
        return self.want_top_line orelse self.anchor.line;
    }

    pub fn title(self: *const ETab) []const u8 {
        const s = self.file.spec orelse return self.file.note.text();
        const loc = paths.parseSpec(s);
        const base = std.fs.path.basename(loc.path);
        return if (base.len == 0) s else base;
    }
};

/// The inline banner's state for one document.
pub const Alert = enum {
    none,
    /// The file changed on disk under a DIRTY buffer (a clean one is
    /// reloaded silently instead), or a save was refused.
    changed,
    /// The file is not on disk any more.
    deleted,
    /// A restored file could not be read (`OpenFile.load_error`).
    unreadable,
};

pub const DlgCtx = struct {
    fence: *Fence,
    tab_id: u64,

    pub fn create(view: *EditorView, tab: *ETab) ?*DlgCtx {
        const ctx = std.heap.c_allocator.create(DlgCtx) catch return null;
        view.fence.ref();
        ctx.* = .{ .fence = view.fence, .tab_id = tab.id };
        return ctx;
    }

    pub fn destroy(self: *DlgCtx) void {
        self.fence.unref();
        std.heap.c_allocator.destroy(self);
    }

    pub fn resolve(self: *DlgCtx) ?struct { view: *EditorView, tab: *ETab } {
        const view = self.fence.viewIfAlive() orelse return null;
        const tab = view.findTabById(self.tab_id) orelse return null;
        return .{ .view = view, .tab = tab };
    }
};

/// One frame's worth of scrollbar geometry. Vertical values are in
/// ESTIMATED rows, horizontal ones in pixels.
const ScrollGeom = struct {
    v_value: f64,
    v_upper: f64,
    v_page: f64,
    h_value: f64,
    h_upper: f64,
    h_page: f64,
    want_h: bool,
};

/// Closed documents remembered for undo-close (cap of the ring).
pub const MAX_CLOSED_DOCS = 10;

/// One remembered closed document; both strings are owned by the
/// view's allocator ("" project = none).
const ClosedDoc = struct {
    spec: []u8,
    cursor: usize,
    top_line: usize,
    project: []u8,
};

pub const EditorView = struct {
    pub const saveTab = editorio.saveTab;
    pub const revertTab = editorio.revertTab;
    pub const checkDisk = editorio.checkDisk;

    pub const AtlasTextureStats = struct {
        created: u64,
        deleted: u64,
        live: u64,
        realized: bool,
        texture_valid: bool,
        font_size: u16,
        line_height: u16,
        line_pad: i16,
        font_path_set: bool,
        config_syncs: u64,
        layout_rebuilds: u64,
    };

    allocator: std.mem.Allocator,
    pane: ?*Pane = null,
    fence: *Fence = undefined,
    /// Dropped files waiting on their type query (`filedrop.zig`);
    /// null only when it could not be allocated.
    drops: ?*filedrop.Owner = null,

    root_box: *c.GtkWidget = undefined,
    tabhost: TabHost = undefined,
    area: *c.GtkGLArea = undefined,
    /// AT-SPI document source for `area` (role TEXT_BOX). Holds the
    /// byte<->character index; must outlive the GL area, which is why
    /// it is a field rather than a local. Severed with the face.
    a11y_src: a11ydoc.DocSource = .{},
    /// Accessible label last pushed to the canvas, so a status refresh
    /// that did not change the document name costs no GTK call.
    a11y_label: [260]u8 = @as([260]u8, @splat(0)),
    status_label: *c.GtkLabel = undefined,
    /// Shared IM plumbing (compose / dead keys / IME). Severed at the
    /// first sign of teardown, and unconditionally by `deinit` — the
    /// host keeps its client widget alive on its own (ImHost.detach),
    /// so no call site owns an ordering rule.
    im: ?*imhost.ImHost = null,
    widgets_dead: bool = false,

    // Scrollbars (vertical range in ESTIMATED rows, horizontal in px).
    vscroll: *c.GtkWidget = undefined,
    hscroll: *c.GtkWidget = undefined,
    vadj: *c.GtkAdjustment = undefined,
    hadj: *c.GtkAdjustment = undefined,
    /// True while WE are writing an adjustment — its value-changed
    /// handler must not treat that as a user drag.
    sb_guard: bool = false,
    /// Scrollbar geometry queued by the render pass, applied from an
    /// idle (see syncScrollbars). `sb_applied` is the last state
    /// actually pushed into the adjustments, so an unchanged frame
    /// queues nothing.
    sb_pending: ?ScrollGeom = null,
    sb_applied: ?ScrollGeom = null,
    sb_source: c_uint = 0,

    // Find/replace bar.
    find_bar: *c.GtkWidget = undefined,
    find_entry: *c.GtkWidget = undefined,
    replace_row: *c.GtkWidget = undefined,
    replace_entry: *c.GtkWidget = undefined,
    find_count: *c.GtkLabel = undefined,
    find_case: *c.GtkWidget = undefined,
    find_word: *c.GtkWidget = undefined,
    find_regex: *c.GtkWidget = undefined,
    find_open: bool = false,
    /// The needle is regex mode and did not compile; the count label
    /// says so instead of reporting an honest-looking "No results".
    find_bad_pattern: bool = false,
    /// A rescan of a large document waiting for typing to pause.
    find_timer: c_uint = 0,

    // External-change banner (inline, above the canvas — never a
    // modal: it fires while the user is typing).
    banner_box: *c.GtkWidget = undefined,
    banner_label: *c.GtkLabel = undefined,
    banner_reload: *c.GtkWidget = undefined,
    banner_save: *c.GtkWidget = undefined,
    banner_dismiss: *c.GtkWidget = undefined,

    // Crash-recovery offer: the SAME inline vocabulary as the
    // external-change banner, deliberately not a modal — it appears
    // while the user is starting to work, may list several buffers, and
    // declining it must cost one click and lose nothing.
    recover_box: *c.GtkWidget = undefined,
    recover_label: *c.GtkLabel = undefined,
    /// Recoverable records this face is offering. Owned; entries are
    /// consumed by Recover and Discard, and merely dropped (records
    /// left ON DISK) by Dismiss.
    recovery: []journal.Entry = &.{},
    /// Debounced journal writer while any tab is dirty; 0 = disarmed.
    journal_timer: c_uint = 0,
    /// `editor_crash_recovery`, re-read by syncConfig.
    crash_recovery: bool = true,
    /// This is the editor's own window and it keeps unsaved text by itself
    /// (`editor_restore_session`): records say so (`journal.Header.kept`).
    keeps_text: bool = false,
    /// The window is closing and its unsaved text stays on disk.
    closing_keeps: bool = false,

    /// Monotonic ms of the last disk probe (rate limit) and how many
    /// probe jobs are in flight (never stack them).
    last_probe_ms: i64 = 0,
    probes_in_flight: u32 = 0,

    // ---- sticky transient status ------------------------------------
    //
    // `updateStatus` REBUILDS the status label from scratch on every
    // caret move, edit, tab switch, fold change and diagnostic publish.
    // A message written straight into the label is therefore gone
    // within milliseconds of being written — a rename that reported its
    // outcome, a "No VCS information for this file.", a "Formatted."
    // all vanished before they could be read. So a message is not
    // painted, it is POSTED: it lives here and every rebuild re-emits
    // it until it expires. See `postStatus`.
    note: [320]u8 = undefined,
    note_len: usize = 0,
    note_at_ms: i64 = 0,
    /// Fires once at expiry so a note also disappears from an IDLE
    /// face (nothing else would rebuild the label).
    note_timer: c_uint = 0,

    // Caret blink. A g_timeout, never a frame-clock tick: a tick
    // callback on a GtkGLArea leaks on Wayland (same reason Pane uses
    // blink_timer).
    blink_timer: c_uint = 0,
    /// Counts the times a tab came to the front.
    shown: u64 = 0,
    /// Blinks to go before the caret stays lit, see `BLINKS`.
    blinks_left: u32 = 0,
    /// The canvas has the keyboard, and its window is the one in front.
    focused: bool = false,
    caret_on: bool = true,
    /// Suppresses the blink for one interval after each keystroke, so
    /// the caret stays solid while typing.
    typing_hold: bool = false,

    // IME preedit, laid out in its own throwaway document so it shapes
    // exactly like real text.
    preedit_doc: ?Document = null,
    preedit_layout: ?Layout = null,
    preedit_cursor: usize = 0,

    atlas: ?*Atlas = null,
    /// True once the pane's pre-widget-destruction hook removed every
    /// callback whose user-data is this view.
    callbacks_severed: bool = false,
    /// A successful realize has made GL state live in the area's
    /// context; unrealize or sever clears it after releasing it.
    gl_live: bool = false,
    atlas_textures_created: u64 = 0,
    atlas_textures_deleted: u64 = 0,
    atlas_verify_accounting: bool = false,
    atlas_test_fail_after_create: bool = false,
    /// Test hook: make the next GL release behave as if the area's
    /// context had already died (a real, reachable state — a lost
    /// context, a reparent that outran us).
    atlas_test_break_next_release: bool = false,
    config_syncs: u64 = 0,
    layout_rebuilds: u64 = 0,
    /// Valid iff `atlas != null`; address handed to every Layout.
    book: FontBook = undefined,
    pass: EditorPass,
    /// sRGB offscreen detour for the non-native `text_blending` modes
    /// — the editor face owns its own GtkGLArea, so it needs its own.
    linear_target: @import("../render/blend.zig").LinearTarget = .{},
    text_blending: @import("../render/blend.zig").Mode = .native,
    colors: editor_pass.Colors = .{},

    tabs: std.ArrayList(*ETab) = .empty,
    active: ?*ETab = null,
    /// Cross-file changes waiting for one of their documents to load
    /// (editor/deferred.zig): applied by `deliverDeferredEdits` when the
    /// bytes land, reported by `failDeferredEdits` when they cannot.
    deferred: deferred.Queue = .{},

    /// Closed documents remembered for undo-close-tab, the editor's
    /// mirror of the browser's ring (browser/tabs.zig). Only the spec
    /// and cheap view state are kept: a dirty buffer went through the
    /// save/discard dialog first, so the ring reopens the FILE, never
    /// unsaved text; an Untitled tab (no spec) is not recorded.
    /// Session-only on purpose, like the browser's.
    closed_docs: std.ArrayList(ClosedDoc) = .empty,

    // Complete effective ProfileSettings font bundle. Every string is
    // owned because the config arena can be replaced under this view.
    font: OwnedFontSettings = .{},

    /// Editor settings, OWNED copies re-resolved through
    /// `ownerWindow().config` (never slices into the config arena —
    /// applyConfigChange frees it under us).
    /// Null when the user set none.
    tab_width: ?u16 = null,
    insert_spaces: bool = true,
    soft_wrap: config_mod.SoftWrap = .prose,
    /// Soft wrap prefers UAX #14 break opportunities (config
    /// `editor_wrap_words`); false = anywhere-wrap.
    wrap_words: bool = true,
    line_numbers: bool = true,
    highlight_current_line: bool = true,
    syntax_on: bool = true,
    /// Box the bracket pair around the caret (`editor_bracket_match`).
    bracket_match: bool = true,
    /// Code folding: gutter column, chevrons, fold actions
    /// (`editor_folding`).
    folding: bool = true,
    /// Derive fold regions from INDENTATION when the file has no
    /// grammar (`editor_fold_indent_fallback`). Off means files with no
    /// grammar simply have no folds.
    fold_indent_fallback: bool = true,
    /// Colours for text, chrome and every highlight kind. Points at a
    /// comptime constant in `editor/theme.zig`, so it never dangles
    /// across a config-arena swap.
    theme: *const theme_mod.Theme = &theme_mod.dark,
    /// Typing behaviour toggles (`editor_auto_indent`,
    /// `editor_auto_close_pairs`, `editor_smart_backspace`).
    auto_indent: bool = true,
    auto_close: bool = true,
    smart_backspace: bool = true,
    /// `editor_continue_lists`.
    continue_lists: bool = true,
    spell: editorspell.State = .{},
    /// Resolved editor-command bindings: `editor/commands.zig` defaults
    /// overlaid with `editor_keybind.*` config entries. Rebuilt by
    /// syncConfig; owned.
    keys: editorkeys.Table = .{},
    /// Corner of an in-progress Shift+Alt block selection, in
    /// (line, byte column). Null when no block drag is active.
    block_anchor: ?struct { line: usize, col: usize } = null,
    /// Where the mouse was last, and what its pointer shows there.
    mouse_x: f64 = 0,
    mouse_y: f64 = 0,
    pointer: Pointer = .arrow,
    /// The go-to-line dialog's entry while it is up (same lifetime
    /// contract as `rename_entry`).
    goto_entry: ?*c.GtkWidget = null,

    // ---- project layer -------------------------------------------------
    //
    // ui/editorproj.zig owns the daemon round trips and the
    // search-results panel; ui/editoroutline.zig owns the outline panel.
    // The state lives here so a tab and a panel can find each other
    // without a second lifetime to fence.

    /// Every project the open tabs belong to, deduplicated by
    /// (host, root) and refcounted per tab.
    projects: project_mod.Set = undefined,
    /// Project-wide search results + replace plan (one live search per
    /// face; starting another resets it).
    results: psearch.Results = undefined,
    /// Generation of the running project search; a reply stamped with
    /// anything else is from a superseded query.
    search_gen: u64 = 0,
    next_job_gen: u64 = 1,

    /// Bottom panel (project search) and right panel (outline), each
    /// inside its own GtkPaned so the user can size them.
    vpaned: *c.GtkWidget = undefined,
    hpaned: *c.GtkWidget = undefined,
    search_panel: *c.GtkWidget = undefined,
    search_entry: *c.GtkWidget = undefined,
    search_replace_entry: *c.GtkWidget = undefined,
    search_replace_row: *c.GtkWidget = undefined,
    search_status: *c.GtkLabel = undefined,
    search_list: *c.GtkWidget = undefined,
    search_preview_btn: *c.GtkWidget = undefined,
    search_apply_btn: *c.GtkWidget = undefined,
    search_case: *c.GtkWidget = undefined,
    search_word: *c.GtkWidget = undefined,
    search_regex: *c.GtkWidget = undefined,
    search_open: bool = false,
    /// A replace has been planned and is waiting for Apply.
    replace_previewed: bool = false,

    outline_panel: *c.GtkWidget = undefined,
    outline_list: *c.GtkWidget = undefined,
    outline_status: *c.GtkLabel = undefined,
    outline_open: bool = false,
    /// Shape hash the outline rows were built for, and the row the
    /// caret last selected — both guard against rebuilding (which is
    /// what would flicker).
    outline_sig: u64 = 0,
    outline_row: ?usize = null,
    /// True while WE are moving the outline selection, so its
    /// `selected-rows-changed` handler does not navigate.
    outline_guard: bool = false,

    /// `editor_git_gutter`, `editor_outline` and the project marker
    /// list, re-read by syncConfig. The marker list is an OWNED copy
    /// (config arenas are swapped under us).
    git_gutter: bool = true,
    outline_default: bool = false,
    project_markers: ?[]u8 = null,
    search_max_files: u32 = 4000,

    drag_anchor: ?usize = null,

    /// STANDALONE hosting (ui/editorwin.zig): the face has no pane and
    /// no sketerm Window, so `ownerWindow()` never resolves and these
    /// three fields carry what the window would otherwise supply — the
    /// config to read settings from, the toolbar to hide (the window's
    /// header bar carries those buttons instead), and a change hook the
    /// host uses to keep its title in sync. All null/unused for a pane
    /// face, which keeps the pane path exactly as it was.
    /// Language-server client, created lazily the first time a document
    /// with a servable language is opened. Null costs nothing, so an
    /// editor face that only ever shows plain text never builds one.
    lsp: ?*editorlsp.Manager = null,
    /// The rename dialog's entry while it is up (its response callback
    /// has to read the text back out). Owned by the dialog.
    rename_entry: ?*c.GtkWidget = null,

    standalone_config: ?*const Config = null,
    toolbar_box: ?*c.GtkWidget = null,
    /// The toolbar's "leave the editor" button. Its icon and tooltip
    /// follow the pane's recorded previous face, so a pane converted
    /// from the file browser says so instead of promising a shell.
    /// Borrowed: owned by the toolbar box.
    back_button: ?*c.GtkWidget = null,
    on_changed: ?*const fn (ctx: *anyopaque) void = null,
    changed_ctx: ?*anyopaque = null,
    /// The other halves of this window, from whoever owns the split.
    peers: ?*const Peers = null,
    /// The other half of the window has the keyboard, so no caret shows here.
    behind: bool = false,
    /// Ctrl+Tab in progress.
    walk: editortabs.Walk = .{},
    /// The canvas of this editor got the keyboard.
    on_focus: ?*const fn (ctx: *anyopaque, view: *EditorView) void = null,
    /// Runs a command about the halves of the window; null in a pane, which has none.
    on_half: ?*const fn (ctx: *anyopaque, view: *EditorView, cmd: ecmd.Command) void = null,
    /// The host's hook for a moved viewport, which `on_changed` does not see.
    on_scrolled: ?*const fn (ctx: *anyopaque) void = null,
    /// The quick file picker's last listing (ui/editorquick.zig).
    quick: editorquick.State = .{},
    mini: editorminimap.State = .{},
    status: editorstatus.State = .{},
    /// Everything the status line says, as one text: what `editor-lang`
    /// answers with, and what a screen reader reads.
    status_text: [900:0]u8 = undefined,
    status_text_len: usize = 0,
    path: editorpath.State = .{},

    // ---- attach / teardown ------------------------------------------

    /// Create an editor face on `pane` (browser precedent). A pane
    /// already wearing one gains a document tab instead.
    pub fn attach(allocator: std.mem.Allocator, pane: *Pane, spec: ?[]const u8) !*EditorView {
        if (fromPane(pane)) |existing| {
            if (spec) |s| existing.openSpec(s, null);
            pane.setEditorVisible(true);
            return existing;
        }
        const self = try allocator.create(EditorView);
        self.* = .{ .allocator = allocator, .pass = EditorPass.init(allocator) };
        errdefer allocator.destroy(self);
        self.projects = project_mod.Set.init(allocator);
        self.results = psearch.Results.init(allocator);
        self.fence = Fence.create(self) orelse return error.OutOfMemory;
        self.drops = filedrop.Owner.create(allocator, @ptrCast(self), onDroppedFile, .all) catch null;
        self.pane = pane;
        self.font.font_size = pane.surface.font_size;
        self.font.line_pad = pane.surface.line_pad_px;
        if (pane.surface.font_path) |fp| self.font.font_path = allocator.dupe(u8, fp) catch null;
        if (pane.surface.font_family) |ff| self.font.font_family = allocator.dupe(u8, ff) catch null;

        self.buildUi();
        pane.attachEditor(self.root_box, @ptrCast(self), prepareDestroyCb, destroyCb, focusCb);
        pane.faces.editor.zoom = zoomCb;
        pane.faces.editor.search = searchCb;
        pane.setFaceComputer(.editor, computerCb);
        // The face is in the widget tree now, so ownerWindow() (and
        // therefore the config) resolves.
        self.syncConfig();
        if (spec) |s| self.openSpec(s, null) else _ = self.newTab(null);
        editorjournal.offerRecovery(self);
        return self;
    }

    /// Re-read every editor setting from the window config into our
    /// OWNED copies. Safe to call at any time (and required after
    /// applyConfigChange, which frees the arena those slices lived in
    /// — Window.applyConfigChange calls it for every editor face).
    pub fn syncConfig(self: *EditorView) void {
        const cfg: *const Config = if (self.ownerWindow()) |win|
            &win.config
        else
            self.standalone_config orelse return;
        self.config_syncs += 1;
        const profile_name = if (self.pane) |pane| pane.active_profile else null;
        const font_changed = self.font.sync(self.allocator, cfg, profile_name) catch return;
        self.tab_width = if (cfg.editor_tab_width == 0) null else cfg.editor_tab_width;
        self.insert_spaces = cfg.editor_insert_spaces;
        self.soft_wrap = cfg.editor_soft_wrap;
        if (self.wrap_words != cfg.editor_wrap_words) {
            self.wrap_words = cfg.editor_wrap_words;
            // Break positions move: every cached layout and row
            // estimate is stale (same contract as a wrap-width change).
            for (self.tabs.items) |t| {
                t.layout.wrap_words = self.wrap_words;
                t.layout.invalidateAll();
                t.rows_lines = 0;
            }
            if (self.tabs.items.len > 0) self.queueRender();
        }
        self.line_numbers = cfg.editor_line_numbers;
        self.highlight_current_line = cfg.editor_highlight_current_line;
        self.syntax_on = cfg.editor_syntax;
        self.bracket_match = cfg.editor_bracket_match;
        self.folding = cfg.editor_folding;
        self.fold_indent_fallback = cfg.editor_fold_indent_fallback;
        self.crash_recovery = cfg.editor_crash_recovery;
        self.setKeepsText(self.pane == null and cfg.editor_crash_recovery and cfg.editor_restore_session);
        self.auto_indent = cfg.editor_auto_indent;
        self.auto_close = cfg.editor_auto_close_pairs;
        self.smart_backspace = cfg.editor_smart_backspace;
        self.continue_lists = cfg.editor_continue_lists;
        editorspell.sync(self, cfg);
        self.keys.rebuild(self.allocator, cfg.editor_keybinds.items);
        self.text_blending = switch (cfg.text_blending) {
            .native => .native,
            .linear => .linear,
            .linear_corrected => .linear_corrected,
        };
        self.git_gutter = cfg.editor_git_gutter;
        if (!self.path.chosen) editorpath.setOn(self, cfg.editor_path_bar);
        if (!self.mini.chosen) editorminimap.setOn(self, switch (cfg.editor_minimap) {
            .window => self.pane == null,
            .always => true,
            .never => false,
        });
        self.outline_default = cfg.editor_outline;
        self.search_max_files = @max(1, cfg.editor_project_search_max_files);
        // OWNED: the config arena this slice lives in is freed under us
        // by applyConfigChange, and project.Set borrows the list.
        if (self.project_markers) |old| self.allocator.free(old);
        self.project_markers = if (cfg.editor_project_markers.len > 0)
            self.allocator.dupe(u8, cfg.editor_project_markers) catch null
        else
            null;
        self.projects.markers = self.project_markers orelse "";
        self.theme = theme_mod.byName(cfg.editor_theme);
        self.applyThemeColors();

        if (font_changed) self.rebuildAtlas();

        for (self.tabs.items) |t| {
            t.file.language.setConfig(self.insert_spaces, self.tab_width);
            t.layout.tab_cols = t.file.language.indent.tab_width;
            t.layout.theme = self.theme;
            if (t.file.unloaded) continue;
            // Language/on-off may have changed with the config; this
            // also re-invalidates the layout cache.
            self.ensureHighlighter(t);
            t.layout.invalidateAll();
            self.applyWrapWidth(t);
        }
        // LSP: switching it off tears every server down; switching it
        // on (or changing a [lsp.*] section) re-attaches every tab, so
        // a config change lands without restarting the editor.
        if (!cfg.editor_lsp) {
            if (self.lsp) |m| {
                // `destroy` detaches every tab first: each TabState owns
                // GLib timers and a document observer that must not
                // outlive the Manager.
                m.destroy();
                self.lsp = null;
            }
        } else {
            for (self.tabs.items) |t| self.attachLsp(t);
        }
        if (self.outline_default and !self.outline_open) editoroutline.setOpen(self, true);
        if (!self.git_gutter) {
            for (self.tabs.items) |t| t.git.clear();
        } else if (self.active) |t| editorproj.refreshGit(self, t);
        self.updateStatus();
        self.queueRender();
    }

    fn setKeepsText(self: *EditorView, on: bool) void {
        if (self.keeps_text == on) return;
        self.keeps_text = on;
        editorjournal.rewriteAll(self);
    }

    /// Project the theme onto the pass's chrome colours. The per-glyph
    /// foreground comes from the theme directly (Frame.theme); these
    /// are the things the pass paints AROUND the text.
    fn applyThemeColors(self: *EditorView) void {
        const t = self.theme;
        self.colors = .{
            .text = t.fg,
            .selection = t.selection,
            .caret = t.caret,
            .gutter_bg = t.gutter_bg,
            .gutter_fg = t.gutter_fg,
            .current_line = t.current_line,
            .match = t.match,
            .match_current = t.match_current,
            .preedit_bg = t.preedit_bg,
        };
    }

    // ---- syntax highlighting -------------------------------------------

    /// Grammar to highlight `tab` with. Re-detects the document's
    /// language (name, extension, head) as a side effect, which is
    /// tracked whether or not highlighting is on: comments, brackets,
    /// folds and indentation need it regardless. Null = no highlighting.
    pub fn detectLang(self: *EditorView, tab: *ETab) ?syntax.Lang {
        if (tab.file.language.detectLanguage(tab.file.spec, tab.doc)) editorlang.syncIndent(tab);
        for (tab.file.tabs()) |t| t.view.syncWrap(t);
        if (!self.syntax_on) return null;
        return tab.file.language.grammarLang();
    }

    fn dropHighlighter(tab: *ETab) void {
        const file = tab.file;
        for (file.tabs()) |t| t.layout.hl = null;
        if (file.hl) |hl| {
            file.doc.removeObserver(@ptrCast(hl));
            hl.deinit();
            file.alloc.destroy(hl);
        }
        file.hl = null;
        file.hl_lang = null;
    }

    /// Bring `tab`'s highlighter in line with its spec, its content and
    /// the config. Call after anything that changes the language, the
    /// document IDENTITY (a load replaces `tab.doc` wholesale, which
    /// drops the observer with it) or the `editor_syntax` setting.
    pub fn ensureHighlighter(self: *EditorView, tab: *ETab) void {
        const file = tab.file;
        const want = self.detectLang(tab);
        if (want == null) {
            if (file.hl != null) {
                dropHighlighter(tab);
                for (file.tabs()) |t| t.layout.invalidateAll();
            }
            return;
        }
        if (file.hl == null or file.hl_lang.? != want.?) {
            dropHighlighter(tab);
            const hl = file.alloc.create(syntax.Highlighter) catch return;
            hl.* = syntax.Highlighter.init(file.alloc, want.?) catch {
                file.alloc.destroy(hl);
                return;
            };
            file.hl = hl;
            file.hl_lang = want;
        } else {
            // Same language, new (or reloaded) text: no incremental
            // relationship to the old tree.
            file.hl.?.reset();
        }
        file.hl.?.attach(&file.doc);
        for (file.tabs()) |t| {
            t.layout.hl = file.hl;
            t.layout.theme = t.view.theme;
            t.layout.invalidateAll();
            t.view.scheduleParse(t);
        }
    }

    /// Somebody said what language the document of `tab` is in.
    pub fn languageChanged(self: *EditorView, tab: *ETab) void {
        self.ensureHighlighter(tab);
        self.reattachLsp(tab);
        self.refresh(tab);
        tab.file.tellOthers(tab);
    }

    /// The document of `tab` is another one to its language server now: another language, another path.
    pub fn reattachLsp(self: *EditorView, tab: *ETab) void {
        _ = self;
        for (tab.file.tabs()) |t| if (t.view.lsp) |m| m.detachTab(t);
        for (tab.file.tabs()) |t| if (!t.asleep) t.view.attachLsp(t);
    }

    /// Bring the colours and the structure of the visible tab up to date:
    /// at once when a few milliseconds do, else on another thread, which
    /// gets its own copy of the text. Until that lands the text on screen
    /// keeps the colours it had.
    pub fn scheduleParse(self: *EditorView, tab: *ETab) void {
        // Nobody sees the colours of a tab that is behind another; `activate`
        // comes back here.
        if (tab != self.active) return;
        const hl = tab.file.hl orelse return;
        if (hl.job != null or !hl.isStale(tab.doc)) return;
        if (hl.parseFor(tab.doc, PARSE_BUDGET_NS) catch return) return;
        const ctx = std.heap.c_allocator.create(ParseCtx) catch return;
        ctx.file = tab.file.id;
        ctx.job = hl.startJob(tab.doc) orelse {
            std.heap.c_allocator.destroy(ctx);
            return;
        };
        const thread = std.Thread.spawn(.{}, parseThread, .{ctx}) catch {
            // Handed back unrun: the tree stays as it was.
            _ = c.g_idle_add(@ptrCast(&parseIdle), @ptrCast(ctx));
            return;
        };
        thread.detach();
    }

    const ParseCtx = struct { file: u64, job: *syntax.ParseJob };

    fn parseThread(ctx: *ParseCtx) void {
        ctx.job.run();
        _ = c.g_idle_add(@ptrCast(&parseIdle), @ptrCast(ctx));
    }

    fn parseIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
        const ctx = cast.userData(ParseCtx, user);
        defer {
            ctx.job.destroy();
            std.heap.c_allocator.destroy(ctx);
        }
        const file = openfile.find(ctx.file) orelse return 0;
        const hl = file.hl orelse return 0;
        const ran = ctx.job.new != null;
        const current = hl.finish(ctx.job, &file.doc);
        for (file.tabs()) |t| {
            if (t != t.view.active) continue;
            if (!current and ran) t.view.scheduleParse(t);
            t.view.syncFolds(t);
            editoroutline.refresh(t.view, t, false);
            t.view.queueRender();
        }
        return 0; // G_SOURCE_REMOVE
    }

    // ---- structure: brackets, folds, expand-selection -----------------
    //
    // Everything here is derived from the SAME tree-sitter trees the
    // highlighting uses (editor/syntax.zig grew the queries; there is
    // no second parser). The documented fallbacks in
    // editor/structure.zig — a depth-counting bracket scanner and
    // indentation-derived fold regions — are consulted ONLY when there
    // is no usable tree, i.e. no grammar for the file type or
    // `editor_syntax = false`. A tree that merely LAGS the document is
    // not a fallback trigger for folds (the last known regions stand
    // until the parse lands) but IS one for brackets, where a wrong box
    // for one frame is cheaper than none.

    /// Carets past this many stop getting bracket boxes. A thousand
    /// carets times two tree descents per frame is not worth it, and
    /// nobody can read that many highlights anyway.
    const MAX_BRACKET_CARETS: usize = 64;

    /// Hash of every selection's endpoints — the third key (after
    /// revision and highlighter generation) the bracket cache needs,
    /// because moving a caret changes the answer without touching
    /// either of the other two.
    fn caretHash(sels: *const SelectionSet) u64 {
        var h = std.hash.Wyhash.init(0);
        for (sels.sels.items) |s| {
            h.update(std.mem.asBytes(&s.anchor));
            h.update(std.mem.asBytes(&s.head));
        }
        return h.final();
    }

    fn hlGen(tab: *ETab) u64 {
        return if (tab.file.hl) |h| h.gen else 0;
    }

    /// Gutter width for this tab, with the SAME flags the render pass
    /// uses. Hit testing and the wrap width both go through here so
    /// they cannot drift from what was drawn.
    fn gutterWidthOf(self: *EditorView, tab: *ETab) f32 {
        const atlas = self.atlas orelse return 0;
        return EditorPass.gutterWidth(
            atlas,
            tab.doc.rope.lineCount(),
            self.line_numbers,
            self.folding,
        ) catch 0;
    }

    /// Width of the line-number field alone (the fold column sits to
    /// its right).
    fn numberFieldWidth(self: *EditorView, tab: *ETab) f32 {
        const w = self.gutterWidthOf(tab);
        return if (self.folding) @max(0, w - EditorPass.FOLD_COL_W) else w;
    }

    // ---- folds ---------------------------------------------------------

    /// The foldable region headed by `line`: from the tree when one is
    /// current, from indentation otherwise.
    fn foldRegionAtLine(self: *EditorView, tab: *ETab, line: usize) ?structure.FoldRegion {
        if (tab.file.hl) |hl| {
            if (!hl.isStale(tab.doc)) return hl.foldRegionAtLine(tab.doc, line) catch null;
            return null;
        }
        if (!self.fold_indent_fallback) return null;
        return tab.file.language.foldRegionAtLine(tab.doc, line);
    }

    /// The innermost region CONTAINING `offset` whose header is another
    /// line — "fold the block I am inside".
    fn foldRegionEnclosing(self: *EditorView, tab: *ETab, offset: usize) ?structure.FoldRegion {
        if (tab.file.hl) |hl| {
            if (!hl.isStale(tab.doc)) return hl.foldRegionEnclosing(tab.doc, offset) catch null;
            return null;
        }
        if (!self.fold_indent_fallback) return null;
        return tab.file.language.foldRegionEnclosing(tab.doc, offset);
    }

    const FoldCtx = struct {
        view: *EditorView,
        tab: *ETab,

        fn atLine(ctx: ?*anyopaque, line: usize) ?structure.FoldRegion {
            const self = cast.userData(FoldCtx, ctx);
            return self.view.foldRegionAtLine(self.tab, line);
        }
    };

    /// Re-derive every fold's region from its (already mapped) anchor.
    ///
    /// Deliberately SKIPPED while a highlighted document's tree lags:
    /// resolving against the indentation fallback there would quietly
    /// replace tree-derived regions with indentation ones. The last
    /// known regions stand until the re-parse lands, mostly in the same
    /// turn of the main loop.
    fn syncFolds(self: *EditorView, tab: *ETab) void {
        if (tab.folds.isEmpty()) return;
        var gen: u64 = 0;
        if (tab.file.hl) |hl| {
            if (hl.isStale(tab.doc)) return;
            gen = hl.gen;
        }
        if (tab.folds_valid and tab.folds_rev == tab.doc.revision and tab.folds_gen == gen) return;
        const before = self.foldSignature(tab);
        var ctx = FoldCtx{ .view = self, .tab = tab };
        tab.folds.resolve(tab.doc, .{ .ctx = &ctx, .at_line = FoldCtx.atLine }) catch {};
        tab.folds_rev = tab.doc.revision;
        tab.folds_gen = gen;
        tab.folds_valid = true;
        if (self.foldSignature(tab) != before) {
            tab.folds_epoch += 1;
            tab.fm_valid = false;
            self.ensureRows(tab);
        }
    }

    /// Cheap identity of the HIDDEN set — only a real change may bump
    /// the epoch, or every parse would rebuild the row index.
    fn foldSignature(self: *EditorView, tab: *ETab) u64 {
        _ = self;
        var h = std.hash.Wyhash.init(0xF01D);
        for (tab.folds.hidden.items) |sp| {
            h.update(std.mem.asBytes(&sp.start_line));
            h.update(std.mem.asBytes(&sp.end_line));
        }
        return h.final();
    }

    /// First and last line the next frame will draw, folds accounted
    /// for. O(viewport).
    fn visibleLineSpan(self: *EditorView, tab: *ETab) struct { from: usize, to: usize } {
        const n = tab.doc.rope.lineCount();
        if (n == 0) return .{ .from = 0, .to = 0 };
        var li = tab.folds.nextVisible(@min(tab.anchor.line, n - 1));
        if (li >= n) li = tab.folds.prevVisible(n - 1);
        const from = li;
        var rows_left: isize = @intCast(self.viewportRows() + 1);
        while (li + 1 < n and rows_left > 0) {
            // Measured, as they are about to be drawn: a line guessed too
            // tall would leave the last ones without their fold arrows.
            rows_left -= @max(1, @as(isize, self.rowsOfLine(tab, li)));
            const next = tab.folds.nextVisible(li + 1);
            if (next >= n) break;
            li = next;
        }
        return .{ .from = from, .to = @min(li, n - 1) };
    }

    /// Gutter fold affordances for [from, to]. Cached on (revision,
    /// highlighter gen, fold epoch, line range) so scrolling one row
    /// recomputes and sitting still does not.
    fn ensureFoldMarkers(self: *EditorView, tab: *ETab, from: usize, to: usize) void {
        if (!self.folding) {
            tab.fold_markers.clearRetainingCapacity();
            return;
        }
        const gen = hlGen(tab);
        if (tab.fm_valid and tab.fm_rev == tab.doc.revision and tab.fm_gen == gen and
            tab.fm_epoch == tab.folds_epoch and tab.fm_from == from and tab.fm_to == to) return;
        tab.fm_rev = tab.doc.revision;
        tab.fm_gen = gen;
        tab.fm_epoch = tab.folds_epoch;
        tab.fm_from = from;
        tab.fm_to = to;
        tab.fm_valid = true;
        tab.fold_markers.clearRetainingCapacity();

        const n = tab.doc.rope.lineCount();
        if (n == 0) return;
        const b0 = tab.doc.rope.lineToOffset(from);
        const b1 = if (to + 1 < n) tab.doc.rope.lineToOffset(to + 1) else tab.doc.rope.len();

        var regions: []structure.FoldRegion = &.{};
        var owned = false;
        if (tab.file.hl) |hl| {
            if (!hl.isStale(tab.doc)) {
                if (hl.foldRegionsIn(self.allocator, tab.doc, b0, b1)) |r| {
                    regions = r;
                    owned = true;
                } else |_| {}
            }
        } else if (self.fold_indent_fallback) {
            if (tab.file.language.foldRegions(self.allocator, tab.doc, from, to)) |r| {
                regions = r;
                owned = true;
            } else |_| {}
        }
        defer if (owned) self.allocator.free(regions);

        for (regions) |r| {
            if (r.start_line < from or r.start_line > to) continue;
            tab.fold_markers.append(self.allocator, .{
                .line = r.start_line,
                .folded = tab.folds.entryAtLine(r.start_line) != null,
            }) catch return;
        }
    }

    /// Bookkeeping every fold mutation shares: bump the epoch (which is
    /// what makes `ensureRows` re-stamp the row index), pull the anchor
    /// off a line that just became hidden, repaint.
    fn noteFoldChange(self: *EditorView, tab: *ETab) void {
        tab.folds_epoch += 1;
        tab.fm_valid = false;
        tab.folds_valid = false;
        self.ensureRows(tab);
        if (tab.folds.isHidden(tab.anchor.line)) {
            tab.anchor = .{ .line = tab.folds.prevVisible(tab.anchor.line), .row = 0, .offset = 0 };
        }
        self.clampAnchor(tab, self.viewportHeightPx());
        self.updateStatus();
        self.queueRender();
    }

    /// Move any caret that just went behind a fold to the end of the
    /// header line — a caret you cannot see is worse than a caret that
    /// moved.
    fn pullCaretsOutOfFolds(self: *EditorView, tab: *ETab) void {
        _ = self;
        if (tab.folds.isEmpty()) return;
        for (tab.sels.sels.items) |*s| {
            const lh = tab.doc.rope.offsetToLineCol(s.head).line;
            if (tab.folds.isHidden(lh)) {
                const header = tab.folds.prevVisible(lh);
                s.head = vm.lineBoundsAt(tab.doc, tab.doc.rope.lineToOffset(header)).end;
            }
            const la = tab.doc.rope.offsetToLineCol(s.anchor).line;
            if (tab.folds.isHidden(la)) {
                const header = tab.folds.prevVisible(la);
                s.anchor = vm.lineBoundsAt(tab.doc, tab.doc.rope.lineToOffset(header)).end;
            }
        }
        tab.sels.normalize();
    }

    /// Unfold whatever hides a caret. Called after every ordinary move,
    /// so walking Right off the end of a folded header opens it rather
    /// than teleporting the caret into invisible text. (Up/Down never
    /// need it: `stepVisualRow` steps over folds.)
    pub fn revealCaretLines(self: *EditorView, tab: *ETab) void {
        if (tab.folds.isEmpty()) return;
        var changed = false;
        for (tab.sels.sels.items) |s| {
            const l = tab.doc.rope.offsetToLineCol(s.head).line;
            if (!tab.folds.isHidden(l)) continue;
            changed = (tab.folds.revealLine(l) catch false) or changed;
        }
        if (changed) self.noteFoldChange(tab);
    }

    fn applyFold(self: *EditorView, tab: *ETab, region: structure.FoldRegion) void {
        const anchor = structure.firstNonBlankOffset(tab.doc, region.start_line);
        tab.folds.fold(anchor, region) catch return;
        tab.folds_valid = true;
        tab.folds_rev = tab.doc.revision;
        tab.folds_gen = hlGen(tab);
        self.pullCaretsOutOfFolds(tab);
        self.noteFoldChange(tab);
    }

    /// Fold the region headed by the caret's line, or the innermost one
    /// containing it.
    pub fn foldAtCaret(self: *EditorView, tab: *ETab) void {
        if (!self.folding) return;
        self.syncFolds(tab);
        const head = tab.sels.primary().head;
        const line = tab.doc.rope.offsetToLineCol(head).line;
        const region = self.foldRegionAtLine(tab, line) orelse
            self.foldRegionEnclosing(tab, head) orelse return;
        self.applyFold(tab, region);
    }

    /// Unfold the region headed by the caret's line, else whichever one
    /// hides it.
    pub fn unfoldAtCaret(self: *EditorView, tab: *ETab) void {
        if (!self.folding) return;
        const head = tab.sels.primary().head;
        const line = tab.doc.rope.offsetToLineCol(head).line;
        var changed = tab.folds.unfoldAtLine(line) catch false;
        if (!changed) changed = (tab.folds.unfoldCovering(line) catch null) != null;
        if (!changed) return;
        self.noteFoldChange(tab);
    }

    /// Toggle the fold headed by `line` (the gutter chevron's action).
    pub fn toggleFoldLine(self: *EditorView, tab: *ETab, line: usize) void {
        if (!self.folding) return;
        self.syncFolds(tab);
        if (tab.folds.entryAtLine(line) != null) {
            _ = tab.folds.unfoldAtLine(line) catch {};
            self.noteFoldChange(tab);
            return;
        }
        const region = self.foldRegionAtLine(tab, line) orelse return;
        self.applyFold(tab, region);
    }

    pub fn foldAll(self: *EditorView, tab: *ETab) void {
        if (!self.folding) return;
        const n = tab.doc.rope.lineCount();
        if (n == 0) return;
        var regions: []structure.FoldRegion = &.{};
        var owned = false;
        if (tab.file.hl) |hl| {
            if (!(hl.parseFor(tab.doc, PARSE_PATIENCE_NS) catch false)) return self.setStatusText("Still reading the file.");
            if (hl.foldRegionsIn(self.allocator, tab.doc, 0, tab.doc.rope.len())) |r| {
                regions = r;
                owned = true;
            } else |_| {}
        } else if (self.fold_indent_fallback) {
            if (tab.file.language.foldRegions(self.allocator, tab.doc, 0, n - 1)) |r| {
                regions = r;
                owned = true;
            } else |_| {}
        }
        defer if (owned) self.allocator.free(regions);
        if (regions.len == 0) return;
        for (regions) |r| {
            tab.folds.fold(structure.firstNonBlankOffset(tab.doc, r.start_line), r) catch break;
        }
        tab.folds_valid = true;
        tab.folds_rev = tab.doc.revision;
        tab.folds_gen = hlGen(tab);
        self.pullCaretsOutOfFolds(tab);
        self.noteFoldChange(tab);
    }

    pub fn unfoldAll(self: *EditorView, tab: *ETab) void {
        if (tab.folds.isEmpty()) return;
        tab.folds.clear();
        self.noteFoldChange(tab);
    }

    // ---- brackets ------------------------------------------------------

    /// The pair around/adjacent to `offset`. The TREE is the primary
    /// source and its "no pair" answer is final — that is what keeps a
    /// bracket inside a string or a comment from matching. Without a
    /// current tree the language's lexical rules skip strings and
    /// comments instead (editor/lexical.zig).
    pub fn bracketPairAt(self: *EditorView, tab: *ETab, offset: usize) ?structure.BracketPair {
        _ = self;
        if (tab.file.hl) |hl| {
            if (!hl.isStale(tab.doc)) return hl.bracketAt(tab.doc, offset) catch null;
        }
        return tab.file.language.matchBracket(tab.doc, offset);
    }

    fn ensureBrackets(self: *EditorView, tab: *ETab) void {
        if (!self.bracket_match) {
            tab.brackets.clearRetainingCapacity();
            return;
        }
        const gen = hlGen(tab);
        const carets = caretHash(&tab.sels);
        if (tab.br_valid and tab.br_rev == tab.doc.revision and
            tab.br_gen == gen and tab.br_carets == carets) return;
        tab.br_rev = tab.doc.revision;
        tab.br_gen = gen;
        tab.br_carets = carets;
        tab.br_valid = true;
        tab.brackets.clearRetainingCapacity();
        for (tab.sels.sels.items, 0..) |sel, i| {
            if (i >= MAX_BRACKET_CARETS) break;
            const pair = self.bracketPairAt(tab, sel.head) orelse continue;
            tab.brackets.append(self.allocator, pair.open) catch return;
            tab.brackets.append(self.allocator, pair.close) catch return;
        }
    }

    /// Jump every caret to the other half of its bracket pair.
    pub fn gotoMatchingBracket(self: *EditorView, tab: *ETab, extend: bool) void {
        var moved = false;
        for (tab.sels.sels.items) |*s| {
            const pair = self.bracketPairAt(tab, s.head) orelse continue;
            const at_open = s.head <= pair.open.end;
            const target = if (at_open) pair.close.start else pair.open.start;
            s.head = target;
            if (!extend) s.anchor = target;
            moved = true;
        }
        if (!moved) {
            self.setStatus("No matching bracket.");
            return;
        }
        tab.sels.normalize();
        tab.sels.forgetGoals();
        self.afterMove(tab);
    }

    // ---- structural selection ------------------------------------------

    /// Grow every selection to its smallest strictly-enclosing syntax
    /// node, remembering the previous set so `shrinkSelection` retraces
    /// it exactly.
    pub fn expandSelection(self: *EditorView, tab: *ETab) void {
        const hl = tab.file.hl orelse {
            self.setStatus("No syntax tree for this file.");
            return;
        };
        if (!(hl.parseFor(tab.doc, PARSE_PATIENCE_NS) catch return)) return;
        tab.sel_stack.syncRevision(tab.doc.revision);
        tab.sel_stack.push(&tab.sels) catch return;
        var any = false;
        for (tab.sels.sels.items) |*s| {
            const r = (hl.expandRange(tab.doc, s.start(), s.end()) catch null) orelse continue;
            const reversed = s.anchor > s.head;
            s.anchor = if (reversed) r.end else r.start;
            s.head = if (reversed) r.start else r.end;
            any = true;
        }
        if (!any) {
            tab.sel_stack.dropTop();
            return;
        }
        tab.sels.normalize();
        tab.structural_move = true;
        defer tab.structural_move = false;
        self.afterMove(tab);
    }

    /// Undo one expand step. Nothing to do when the trail is empty —
    /// shrink never GUESSES a smaller node, because with several carets
    /// re-derivation and the recorded set are not the same thing.
    pub fn shrinkSelection(self: *EditorView, tab: *ETab) void {
        tab.sel_stack.syncRevision(tab.doc.revision);
        const ok = tab.sel_stack.pop(&tab.sels) catch false;
        if (!ok) return;
        tab.structural_move = true;
        defer tab.structural_move = false;
        self.afterMove(tab);
    }

    /// Rebuild the atlas against the current font inputs under the
    /// GLArea's context (same discipline as onRealize).
    fn rebuildAtlas(self: *EditorView) void {
        if (self.widgets_dead) return;
        if (c.gtk_widget_get_realized(@ptrCast(self.area)) == 0) return;
        c.gtk_gl_area_make_current(self.area);
        if (c.gtk_gl_area_get_error(self.area) != null) return;

        // Construct CPU state first: a font/allocation failure must leave
        // the active atlas and its texture untouched.
        const replacement = self.createAtlas() orelse return;
        if (self.atlas_test_fail_after_create) {
            self.atlas_test_fail_after_create = false;
            replacement.deinit();
            return;
        }
        if (self.atlas) |old| {
            self.releaseAtlasGL(old);
            old.deinit();
            self.atlas = null;
        }
        self.atlas = replacement;
        self.realizeAtlas(replacement);
        self.book = FontBook.init(replacement);
        for (self.tabs.items) |t| {
            t.layout.invalidateAll();
            t.rows_lines = 0; // row heights changed: re-estimate
        }
        self.layout_rebuilds += 1;
    }

    fn realizeAtlas(self: *EditorView, atlas: *Atlas) void {
        const had_texture = atlas.realized and atlas.gl_tex != 0;
        atlas.realize();
        if (!had_texture and atlas.realized and atlas.gl_tex != 0)
            self.atlas_textures_created += 1;
    }

    fn releaseAtlasGL(self: *EditorView, atlas: *Atlas) void {
        const had_texture = atlas.realized and atlas.gl_tex != 0;
        atlas.releaseGL();
        if (had_texture) self.atlas_textures_deleted += 1;
    }

    /// The context that owned this texture is gone — broken, or
    /// replaced by a re-realize, or destroyed with the widget. The name
    /// died with it, so account for it WITHOUT a glDelete that would
    /// land on whatever context happens to be current.
    fn dropAtlasGL(self: *EditorView, atlas: *Atlas) void {
        if (atlas.realized and atlas.gl_tex != 0) self.atlas_textures_deleted += 1;
        atlas.gl_tex = 0;
        atlas.realized = false;
    }

    /// Return editor-local GL texture accounting for the GUI smoke rig.
    pub fn atlasTextureStats(self: *EditorView) AtlasTextureStats {
        self.atlas_verify_accounting = true;
        var texture_valid = false;
        if (!self.widgets_dead and c.gtk_widget_get_realized(@ptrCast(self.area)) != 0) {
            c.gtk_gl_area_make_current(self.area);
            if (c.gtk_gl_area_get_error(self.area) == null) {
                if (self.atlas) |atlas| {
                    if (atlas.realized and atlas.gl_tex != 0)
                        texture_valid = c.glIsTexture(atlas.gl_tex) != 0;
                }
            }
        }
        return .{
            .created = self.atlas_textures_created,
            .deleted = self.atlas_textures_deleted,
            .live = self.atlas_textures_created -| self.atlas_textures_deleted,
            .realized = if (self.atlas) |atlas| atlas.realized else false,
            .texture_valid = texture_valid,
            .font_size = self.font.font_size,
            .line_height = if (self.atlas) |atlas| atlas.cell_h else 0,
            .line_pad = self.font.line_pad,
            .font_path_set = self.font.font_path != null,
            .config_syncs = self.config_syncs,
            .layout_rebuilds = self.layout_rebuilds,
        };
    }

    /// Inject one post-construction rebuild failure for the GUI smoke rig.
    pub fn failNextAtlasRebuildForTest(self: *EditorView) void {
        self.atlas_verify_accounting = true;
        self.atlas_test_fail_after_create = true;
    }

    /// Make the next GL release find a dead context, for the GUI smoke
    /// rig. The texture is gone with that context, so the accounting
    /// has to record it — silently forgetting it is what left the
    /// balance one short and the teardown assertion lying.
    pub fn breakNextAtlasReleaseForTest(self: *EditorView) void {
        self.atlas_verify_accounting = true;
        self.atlas_test_break_next_release = true;
    }

    /// Apply a new font size through the same machinery syncConfig
    /// uses for a prefs font change: atlas rebuild (which invalidates
    /// every layout + row estimate), wrap re-measure, redraw.
    pub fn setFontSize(self: *EditorView, size: u16) void {
        const clamped: u16 = @intCast(std.math.clamp(@as(i32, size), 6, 72));
        if (clamped == self.font.font_size) return;
        self.font.font_size = clamped;
        self.rebuildAtlas();
        for (self.tabs.items) |t| self.applyWrapWidth(t);
        if (self.active) |t| self.ensureCaretVisible(t);
        self.queueRender();
    }

    /// The prefs-resolved font size (same resolution syncConfig uses:
    /// the editor key wins, else the profile's terminal size). This is
    /// what font_reset returns to.
    fn configuredFontSize(self: *EditorView) u16 {
        const cfg: *const Config = if (self.ownerWindow()) |win|
            &win.config
        else
            self.standalone_config orelse return self.font.font_size;
        const prof = if (self.pane) |p| p.active_profile orelse "" else "";
        const s = cfg.profileSettings(prof);
        return if (s.editor_font_size > 0) s.editor_font_size else s.font_size;
    }

    /// The terminal face reads this off the pane (synced from config
    /// by Window); a paneless standalone editor reads the config
    /// directly.
    fn mousewheelZoomDisabled(self: *EditorView) bool {
        if (self.pane) |p| return p.mouse.disable_mousewheel_zoom;
        const cfg = self.standalone_config orelse return false;
        return cfg.disable_mousewheel_zoom;
    }

    /// `paneface.Slot.search`.
    fn searchCb(ctx: *anyopaque) void {
        editorfind.open(@ptrCast(@alignCast(ctx)), false);
    }

    /// `paneface.Slot.computer`: that of the document in front.
    fn computerCb(ctx: *anyopaque) ?[]const u8 {
        const self: *EditorView = @ptrCast(@alignCast(ctx));
        const tab = self.active orelse return null;
        return paths.parseSpec(tab.file.spec orelse return null).host;
    }

    /// `paneface.Slot.zoom`, in points.
    fn zoomCb(ctx: *anyopaque, delta: i32, reset: bool) void {
        const self: *EditorView = @ptrCast(@alignCast(ctx));
        if (reset) {
            self.setFontSize(self.configuredFontSize());
            return;
        }
        const new = std.math.clamp(@as(i32, @intCast(self.font.font_size)) + delta, 6, 72);
        self.setFontSize(@intCast(new));
    }

    /// Restore an editor face from persisted layout state.
    pub fn attachState(allocator: std.mem.Allocator, pane: *Pane, state: editor_model.PaneState) !*EditorView {
        const self = try attach(allocator, pane, null);
        // attach() opened a fresh Untitled tab; replace it with the
        // saved set when there is one.
        if (state.files.len > 0) {
            const placeholder = self.active;
            const idx = @min(state.active, state.files.len - 1);
            var front: ?*ETab = null;
            for (state.files, 0..) |f, i| {
                const taken = @import("editorsession.zig").takeText(self, f);
                if (taken == null and f.spec.len == 0) continue;
                const tab = taken orelse self.openSpecRestored(
                    f.spec,
                    @intCast(f.cursor),
                    if (f.top_line > 0) @intCast(f.top_line) else null,
                    f.project,
                );
                if (i == idx or front == null) front = tab orelse front;
            }
            // Before the placeholder goes: GTK would show its neighbour, and
            // so load it.
            if (front) |tab| self.showTab(tab);
            if (placeholder) |ph| {
                if (!ph.isDirty() and ph.file.spec == null and self.tabs.items.len > 1)
                    self.closeTabForce(ph);
            }
        }
        return self;
    }

    /// A PANELESS editor face for the standalone Sketerm Editor window
    /// (ui/editorwin.zig), the same shape BrowserView.attachForPicker
    /// has: identical widgets and IO, no pane coupling. `cfg` must
    /// outlive the view (the host window owns it); the caller parents
    /// `root_box`, and owns teardown — destroy the widget tree, then
    /// deinit() once the destroy has unwound.
    pub fn attachStandalone(allocator: std.mem.Allocator, cfg: *const Config) !*EditorView {
        const self = try allocator.create(EditorView);
        self.* = .{ .allocator = allocator, .pass = EditorPass.init(allocator) };
        errdefer allocator.destroy(self);
        self.projects = project_mod.Set.init(allocator);
        self.results = psearch.Results.init(allocator);
        self.fence = Fence.create(self) orelse return error.OutOfMemory;
        self.drops = filedrop.Owner.create(allocator, @ptrCast(self), onDroppedFile, .all) catch null;
        self.standalone_config = cfg;
        self.buildUi();
        // The window's header bar carries Open / Save / Save As, and
        // "show this pane's shell" means nothing with no pane.
        if (self.toolbar_box) |bar| c.gtk_widget_set_visible(bar, 0);
        self.syncConfig();
        editorjournal.offerRecovery(self);
        return self;
    }

    /// Move the caret to 1-based `line` / `col` (BYTE column, clamped
    /// to the line) and reveal it. The standalone `--line N[:col]`
    /// entry point; the host applies it once the async load has landed.
    pub fn gotoLineCol(self: *EditorView, tab: *ETab, line: usize, col: usize) void {
        const lines = tab.doc.rope.lineCount();
        const target_line = @min(line -| 1, lines -| 1);
        const start = tab.doc.rope.lineToOffset(target_line);
        const line_end = if (target_line + 1 < lines)
            tab.doc.rope.lineToOffset(target_line + 1) -| 1
        else
            tab.doc.rope.len();
        const off = @min(start + (col -| 1), line_end);
        tab.sels.keepPrimaryOnly();
        if (tab.sels.sels.items.len == 0) {
            tab.sels.sels.append(self.allocator, Selection.caret(off)) catch return;
        } else tab.sels.sels.items[0] = Selection.caret(off);
        tab.sels.forgetGoals();
        // Jumping to a line inside a folded region opens it — a goto
        // that leaves the caret invisible is a bug, not a feature.
        self.revealCaretLines(tab);
        self.refresh(tab);
    }

    /// The EditorView riding `pane`, if any.
    pub fn fromPane(pane: *Pane) ?*EditorView {
        const ctx = pane.faces.editor.ctx orelse return null;
        return @ptrCast(@alignCast(ctx));
    }

    fn destroyCb(ctx: *anyopaque) void {
        const self: *EditorView = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    /// Phase 1 of the pane's two-phase teardown (`Pane.severFaces`).
    ///
    /// `widgets_dead` is the pane telling us whether our widget subtree
    /// is still up. It is TRUE only on the last-resort sever from the
    /// deferred `Pane.deinit`; the ordinary paths sever while the tree
    /// is alive, which is the only time the AdwTabView shortcut restore
    /// below can (or may) run — `ownerWindow()` walks `root_box`.
    fn prepareDestroyCb(ctx: *anyopaque, widgets_dead: bool) void {
        const self: *EditorView = @ptrCast(@alignCast(ctx));
        // Before anything else: drop the AT-SPI bridge's back-pointer
        // into this face and cancel its coalescing timer, while the
        // GL area is still a live widget. Idempotent, and the area's
        // own ::destroy severs again on the paths that skip this one.
        const gone = self.widgets_dead or widgets_dead;
        if (!gone) a11y.sever(@ptrCast(self.area));
        // Then the canvas's own signals, while the area is still a live
        // widget: they carry a raw *EditorView and this storage is
        // freed before GTK disposes the tree.
        self.sever(gone);
        self.widgets_dead = gone;
        // No-ops itself (through ownerWindow) once widgets_dead is set,
        // which is why the pane's verdict has to be folded in first and
        // our own unconditional `= true` comes after.
        self.suppressTabViewEdgeKeys(false);
        self.widgets_dead = true;
        self.stopBlink();
        self.stopScrollbarSync();
        editorminimap.sever(self);
        editorjournal.stopTimer(self);
        editorfind.stopTimer(self);
        self.detachIm();
        // LSP popovers are parented to the GLArea with
        // gtk_widget_set_parent and MUST be unparented before it
        // finalizes (menu.zig documents the same rule).
        if (self.lsp) |m| m.unparentPopups();
        // The window can have its focus on the canvas until the next pane
        // takes it, which this view does not live to hear.
        if (!gone) {
            sever_mod.tree(self.root_box, &.{ self, &self.tabhost });
            if (self.tabhost.strip) |*strip| sever_mod.tree(strip.root, &.{strip});
        }
    }

    /// This half of a window goes and the window stays: nothing of its widgets calls here any more. The caller then
    /// takes `root_box` out of the window and calls `deinit`.
    pub fn retire(self: *EditorView) void {
        prepareDestroyCb(@ptrCast(self), false);
        self.stopNoteExpiry();
    }

    /// The standalone window is being destroyed. Its widgets are gone but for the canvas, when anybody still
    /// holds it: the input method does, and so does GTK while it handles the key that closed the window, and then
    /// lets go of it after this view was freed.
    pub fn windowGone(self: *EditorView) void {
        const area_alive = !self.widgets_dead;
        self.sever(!area_alive);
        self.widgets_dead = true;
        self.stopBlink();
        self.stopScrollbarSync();
        editorjournal.stopTimer(self);
        editorfind.stopTimer(self);
        self.stopNoteExpiry();
        if (area_alive) if (self.lsp) |m| m.unparentPopups();
        self.detachIm();
    }

    /// The GLArea can die without detachEditor running (whole-window
    /// teardown). Nothing here has to beat the widget's finalize any
    /// more — ImHost owns a reference to its client widget, so a
    /// detach from `deinit` is just as safe — but severing at the
    /// first sign of teardown still keeps the IM from delivering
    /// commits into a face that is on its way out.
    fn onAreaDestroy(_: *c.GtkWidget, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        self.widgets_dead = true;
        self.stopBlink();
        self.stopScrollbarSync();
        editorminimap.sever(self);
        editorjournal.stopTimer(self);
        editorfind.stopTimer(self);
        self.stopNoteExpiry();
        self.detachIm();
    }

    /// Dropped local files open as document tabs, one per file, in drop
    /// order; an already-open file is focused rather than opened twice
    /// (`openSpec`). A file list's folders are only known after an async
    /// type query (`filedrop.zig`); non-local URIs (sftp://, trash://)
    /// have no path and are skipped.
    fn onFileDrop(_: *c.GtkDropTarget, value: [*c]const c.GValue, _: f64, _: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorView, user);
        if (self.widgets_dead) return 0;
        if (dragspecs.holds(value)) {
            var opened_specs: usize = 0;
            var it = dragspecs.Iter.init(value);
            while (it.next()) |rec| {
                if (rec.kind == .dir) continue;
                var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
                // A bare path is local; anything else is already `host:/path`.
                self.openSpec(if (rec.spec.len > 0 and rec.spec[0] == '/') paths.formatSpec(&buf, null, rec.spec) else rec.spec, null);
                opened_specs += 1;
            }
            if (opened_specs == 0) return 0;
            self.focusFace();
            return 1;
        }
        if (c.g_type_check_value_holds(value, c.gdk_file_list_get_type()) == 0) return 0;
        const drops = self.drops orelse return 0;
        return @intFromBool(filedrop.start(drops, @ptrCast(c.g_value_get_boxed(value))));
    }

    fn onDroppedFile(ctx: *anyopaque, path: [:0]const u8, nth: usize) void {
        const self = cast.userData(EditorView, ctx);
        if (self.widgets_dead) return;
        var buf: [paths.SPEC_BUF_LEN]u8 = undefined;
        self.openSpec(paths.formatSpec(&buf, null, path), null);
        if (nth == 0) self.focusFace();
    }

    fn focusCb(ctx: *anyopaque) void {
        const self: *EditorView = @ptrCast(@alignCast(ctx));
        self.focusFace();
    }

    /// Focus the document canvas (pane focus, IPC `focus`). Probes the
    /// disk directly rather than waiting for the GTK focus signal,
    /// which a headless/unfocused toplevel may never deliver.
    pub fn focusFace(self: *EditorView) void {
        if (self.widgets_dead) return;
        // Raising the face re-asserts its title on the pane titlebar
        // (the flip cleared whatever the previous face had put there).
        self.applyPaneFaceTitle();
        self.syncBackButton();
        _ = c.gtk_widget_grab_focus(@ptrCast(self.area));
        self.checkDisk();
    }

    /// Name the back button after where it actually goes. The pane
    /// calls our focus callback every time it raises this face, which
    /// is exactly when the recorded previous face can have changed.
    fn syncBackButton(self: *EditorView) void {
        const btn = self.back_button orelse return;
        const pane = self.pane orelse return;
        if (pane.editorReturnsToBrowser()) {
            toolbtn.setIcon(btn, btn, "folder-symbolic", "Files");
            c.gtk_widget_set_tooltip_text(btn, "Back to the file browser");
        } else {
            toolbtn.setIcon(btn, btn, "sketerm-terminal-symbolic", "Shell");
            c.gtk_widget_set_tooltip_text(btn, "Show this pane's shell");
        }
    }

    /// Fence every callback carrying this raw pointer while the host
    /// still owns the storage — the same contract `TerminalSurface`
    /// has, reached from `Pane.severFaces` through `prepareDestroyCb`.
    ///
    /// `widgets_dead` means GTK already finalized the subtree: its
    /// signals went with it, and the unrealize it emitted then ran
    /// while this storage was alive, so there is nothing left to do
    /// but record it. Idempotent.
    pub fn sever(self: *EditorView, widgets_dead: bool) void {
        if (self.callbacks_severed) return;
        if (widgets_dead) {
            self.callbacks_severed = true;
            return;
        }
        self.a11y_src.sever();
        const area_widget: *c.GtkWidget = @ptrCast(self.area);
        const disconnected = c.g_signal_handlers_disconnect_matched(
            @ptrCast(self.area),
            c.G_SIGNAL_MATCH_DATA,
            0,
            0,
            null,
            null,
            @ptrCast(self),
        );
        // And those of its controllers.
        sever_mod.tree(area_widget, &.{self});
        // The later widget destruction can no longer deliver
        // unrealize, so release the context-owned objects now, while
        // the context is still valid.
        if (c.gtk_widget_get_realized(area_widget) != 0) self.releaseAreaGL();
        self.callbacks_severed = true;

        // ReleaseFast drops asserts; the smoke's explicit mode keeps a
        // missing registration or teardown path observable.
        // realize/unrealize/render/resize/destroy = 5.
        if (c.getenv("SKETERM_VERIFY_EDITOR_TEARDOWN") != null and
            (disconnected != 5 or self.gl_live))
        {
            std.debug.print(
                "sketerm: EditorView sever mismatch (signals={d}, gl_live={})\n",
                .{ disconnected, self.gl_live },
            );
            c.abort();
        }
    }

    pub fn deinit(self: *EditorView) void {
        if (c.getenv("SKETERM_VERIFY_EDITOR_TEARDOWN") != null and
            (!self.callbacks_severed or self.gl_live))
        {
            std.debug.print(
                "sketerm: EditorView deinit before callback/GL teardown (severed={}, gl_live={})\n",
                .{ self.callbacks_severed, self.gl_live },
            );
            c.abort();
        }
        self.fence.close();
        filedrop.Owner.sever(&self.drops);
        // Last resort — every ordinary path severed already (either
        // `prepareDestroyCb` or the area's ::destroy). Only safe while
        // the widget is alive; once it is finalized its own destroy
        // handler has run and `self.area` dangles.
        if (!self.widgets_dead) a11y.sever(@ptrCast(self.area));
        self.a11y_src.deinit();
        self.stopBlink();
        self.stopScrollbarSync();
        editorminimap.sever(self);
        editorjournal.stopTimer(self);
        editorfind.stopTimer(self);
        self.stopNoteExpiry();
        editorjournal.dropRecovery(self);
        self.clearPreedit();
        self.detachIm();
        // Before the tabs: the manager owns each tab's TabState and
        // tells every server its documents are closing.
        if (self.lsp) |m| {
            m.destroy();
            self.lsp = null;
        }
        for (self.tabs.items) |t| t.destroy();
        self.tabs.deinit(self.allocator);
        for (self.closed_docs.items) |cd| {
            self.allocator.free(cd.spec);
            self.allocator.free(cd.project);
        }
        self.closed_docs.deinit(self.allocator);
        self.walk.deinit(self.allocator);
        self.tabhost.deinit();
        self.deferred.deinit(self.allocator);
        // After the tabs: each one releases its project reference.
        self.projects.deinit();
        self.results.deinit();
        self.quick.deinit();
        self.path.deinit();
        if (self.project_markers) |m| self.allocator.free(m);
        if (self.atlas) |a| {
            // Reaching here with GL still live means no unrealize and
            // no sever ran: the context died with the widget, so the
            // texture is gone whether or not anyone deleted it.
            if (self.gl_live) self.dropAtlasGL(a);
            a.deinit();
            self.atlas = null;
        }
        if (self.atlas_verify_accounting and self.atlas_textures_created != self.atlas_textures_deleted) {
            std.debug.panic(
                "editor atlas texture imbalance at teardown: created={d} deleted={d}",
                .{ self.atlas_textures_created, self.atlas_textures_deleted },
            );
        }
        editorspell.deinit(self);
        self.keys.deinit(self.allocator);
        self.pass.deinit();
        self.font.deinit(self.allocator);
        @import("../util/gpa.zig").destroy(self.allocator, self);
    }

    /// Same reasoning as Pane.detachIm: the IM context is not owned
    /// by the widget tree, so it must be severed before/at teardown.
    fn detachIm(self: *EditorView) void {
        const im = self.im orelse return;
        self.im = null;
        im.deinit();
    }

    /// The Window whose widget tree hosts this face.
    pub fn ownerWindow(self: *EditorView) ?*@import("window.zig").Window {
        if (self.widgets_dead) return null;
        return facehost.windowOf(self.root_box);
    }

    /// Unsaved tabs (window-close veto + reporting).
    pub fn dirtyCount(self: *EditorView) usize {
        var n: usize = 0;
        for (self.tabs.items) |t| {
            if ((t.isDirty() and t.speaks()) or t.waits()) n += 1;
        }
        return n;
    }

    // ---- UI construction --------------------------------------------

    fn buildUi(self: *EditorView) void {
        const vbox = facehost.newRootBox();

        // Toolbar: open/save/save-as on the left; on the right a second
        // editor, the way back to the shell, and the main menu END-MOST.
        // Flat icon buttons, browser-toolbar style.
        const bar = toolbtn.newBar();
        toolbtn.installCss(bar);
        _ = self.barButton(bar, "document-open-symbolic", "Open", "Open a file (Ctrl+O)", &onOpenClicked);
        _ = self.barButton(bar, "document-save-symbolic", "Save", "Save (Ctrl+S)", &onSaveClicked);
        _ = self.barButton(bar, "document-save-as-symbolic", "Save As", "Save As (Ctrl+Shift+S)", &onSaveAsClicked);
        const spacer = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
        c.gtk_widget_set_hexpand(spacer, 1);
        c.gtk_box_append(@ptrCast(bar), spacer);
        _ = self.barButton(bar, "view-dual-symbolic", "Split", "Split into a second editor pane", &onSplitClicked);
        self.back_button = self.barButton(bar, "sketerm-terminal-symbolic", "Shell", "Show this pane's shell", &onTerminalClicked);
        _ = self.barButton(bar, "open-menu-symbolic", "Menu", "Main Menu", &onMenuClicked);
        c.gtk_box_append(@ptrCast(vbox), bar);
        self.toolbar_box = bar;

        // Document tabs: the shared strip mechanics, pages are empty
        // placeholders (one GLArea below renders the active tab).
        self.tabhost = TabHost.initStrip(self.allocator);
        self.tabhost.ctx = @ptrCast(self);
        self.tabhost.on_close = &hostCloseCb;
        self.tabhost.on_new = &hostNewCb;
        self.tabhost.on_strip_menu = &hostStripMenuCb;
        self.tabhost.on_reordered = &hostReorderedCb;
        self.tabhost.on_switch = &hostSwitchCb;
        self.tabhost.on_chosen = &hostChosenCb;
        self.tabhost.on_list = &editortabs.onList;
        self.tabhost.name_of = &editortabs.nameOf;
        self.tabhost.on_dropped = &hostDroppedCb;
        self.tabhost.tab_menu = editormenu.tabMenuSpec();
        const nb = self.tabhost.widget();
        c.gtk_widget_set_vexpand(nb, 0);
        c.gtk_box_append(@ptrCast(vbox), nb);
        self.tabhost.installStripGestures();

        // The document canvas, inside an overlay that carries the find
        // bar, in a grid that carries the two scrollbars.
        // A SketermEditArea (GtkGLArea subclass) rather than a bare GL
        // area, so the document's text, caret and selections reach a
        // screen reader through GtkAccessibleText — the same bridge
        // the terminal canvas uses, over the rope instead of the grid.
        self.a11y_src = a11ydoc.DocSource.init(self.allocator, @ptrCast(self), &a11yTarget);
        const area_widget = a11ydoc.newArea(&self.a11y_src, "Editor");
        gl_mod.requestArea(@ptrCast(area_widget));
        c.gtk_gl_area_set_auto_render(@ptrCast(area_widget), 0);
        c.gtk_widget_set_vexpand(area_widget, 1);
        c.gtk_widget_set_hexpand(area_widget, 1);
        c.gtk_widget_set_focusable(area_widget, 1);
        self.area = @ptrCast(area_widget);
        _ = c.g_signal_connect_data(area_widget, "realize", @ptrCast(&onRealize), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(area_widget, "unrealize", @ptrCast(&onUnrealize), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(area_widget, "render", @ptrCast(&onRender), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(area_widget, "resize", @ptrCast(&onAreaResize), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(area_widget, "destroy", @ptrCast(&onAreaDestroy), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        // File drag & drop onto the canvas -> one document tab per
        // dropped file. On the canvas rather than the root box so a
        // hidden editor face (another face showing in the pane) never
        // sees the drop: an unmapped widget's controller does not fire.
        // A sketerm browser drag opens its specs natively (remote ones
        // as remote documents, never as a fetched copy).
        const drop = c.gtk_drop_target_new(c.G_TYPE_INVALID, @intCast(c.GDK_ACTION_COPY));
        var drop_types = [_]c.GType{ dragspecs.gtype(), c.gdk_file_list_get_type() };
        c.gtk_drop_target_set_gtypes(drop, &drop_types, drop_types.len);
        _ = c.g_signal_connect_data(drop, "drop", @ptrCast(&onFileDrop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(drop));

        const tab_drop = c.gtk_drop_target_new(tabstrip.dragType(), c.GDK_ACTION_MOVE);
        _ = c.g_signal_connect_data(tab_drop, "drop", @ptrCast(&onTabDrop), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(tab_drop));

        const overlay = c.gtk_overlay_new();
        c.gtk_widget_set_hexpand(overlay, 1);
        c.gtk_widget_set_vexpand(overlay, 1);
        c.gtk_overlay_set_child(@ptrCast(overlay), area_widget);
        editorfind.build(self);
        c.gtk_overlay_add_overlay(@ptrCast(overlay), self.find_bar);

        // The external-change banner sits between the tab strip and
        // the canvas (a real child, not an overlay: it must not cover
        // the find bar, and it must not steal a click from the text).
        editorio.buildBanner(self);
        editorjournal.buildBanner(self);
        // Above the change banner: it is about work that predates this
        // session, so it reads first.
        c.gtk_box_append(@ptrCast(vbox), editorpath.build(self));
        c.gtk_box_append(@ptrCast(vbox), self.recover_box);
        c.gtk_box_append(@ptrCast(vbox), self.banner_box);

        const grid = c.gtk_grid_new();
        c.gtk_widget_set_hexpand(grid, 1);
        c.gtk_widget_set_vexpand(grid, 1);
        c.gtk_grid_attach(@ptrCast(grid), overlay, 0, 0, 1, 1);

        // Vertical range is in ESTIMATED rows (see the module header),
        // horizontal in pixels.
        self.vadj = @ptrCast(@alignCast(c.gtk_adjustment_new(0, 0, 1, 1, 10, 1)));
        self.hadj = @ptrCast(@alignCast(c.gtk_adjustment_new(0, 0, 1, 20, 200, 1)));
        const vsb = c.gtk_scrollbar_new(c.GTK_ORIENTATION_VERTICAL, self.vadj);
        const hsb = c.gtk_scrollbar_new(c.GTK_ORIENTATION_HORIZONTAL, self.hadj);
        self.vscroll = vsb.?;
        self.hscroll = hsb.?;
        // Until a line is known to be too long (`applyScrollbars`).
        c.gtk_widget_set_visible(self.hscroll, 0);
        c.gtk_grid_attach(@ptrCast(grid), vsb, 1, 0, 1, 1);
        c.gtk_grid_attach(@ptrCast(grid), hsb, 0, 1, 1, 1);
        c.gtk_grid_attach(@ptrCast(grid), editorminimap.build(self), 2, 0, 1, 1);
        _ = c.g_signal_connect_data(self.vadj, "value-changed", @ptrCast(&onVAdjChanged), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(self.hadj, "value-changed", @ptrCast(&onHAdjChanged), @ptrCast(self), null, c.G_CONNECT_DEFAULT);

        // Panels. The canvas keeps its grid; the outline sits beside it
        // and the project-search results below both, each behind a
        // GtkPaned so the split is the user's. Both start hidden, so a
        // face that never opens one is the widget tree it always was
        // plus two panes with an invisible child.
        const hp = c.gtk_paned_new(c.GTK_ORIENTATION_HORIZONTAL);
        c.gtk_paned_set_start_child(@ptrCast(hp), grid);
        c.gtk_paned_set_resize_start_child(@ptrCast(hp), 1);
        c.gtk_paned_set_shrink_start_child(@ptrCast(hp), 0);
        self.hpaned = hp.?;
        editoroutline.buildPanel(self);
        c.gtk_paned_set_end_child(@ptrCast(hp), self.outline_panel);
        c.gtk_paned_set_resize_end_child(@ptrCast(hp), 0);
        c.gtk_paned_set_shrink_end_child(@ptrCast(hp), 0);

        const vp = c.gtk_paned_new(c.GTK_ORIENTATION_VERTICAL);
        c.gtk_paned_set_start_child(@ptrCast(vp), hp);
        c.gtk_paned_set_resize_start_child(@ptrCast(vp), 1);
        c.gtk_paned_set_shrink_start_child(@ptrCast(vp), 0);
        self.vpaned = vp.?;
        editorproj.buildPanel(self);
        c.gtk_paned_set_end_child(@ptrCast(vp), self.search_panel);
        c.gtk_paned_set_resize_end_child(@ptrCast(vp), 0);
        c.gtk_paned_set_shrink_end_child(@ptrCast(vp), 0);
        c.gtk_widget_set_vexpand(vp, 1);
        c.gtk_box_append(@ptrCast(vbox), vp);

        // Status line.
        c.gtk_box_append(@ptrCast(vbox), editorstatus.build(self));

        // Keyboard: IM context first (dead keys / compose), our chord
        // handler for what the IM leaves, pane bindings as fallback.
        const keys = c.gtk_event_controller_key_new();
        // imhost.zig owns the IM plumbing (shared with the terminal
        // pane and the forwarded-app host). Under `input_method =
        // auto` this face resolves to GtkIMContextSimple unless the
        // session declares a real input method — it used to be an
        // unconditional multicontext, which silently dropped every
        // dead key on Wayland.
        self.im = imhost.ImHost.attach(
            self.allocator,
            area_widget,
            @ptrCast(keys),
            .editor,
            .{
                .ctx = @ptrCast(self),
                .on_commit = onImCommit,
                .on_preedit = onPreedit,
                .on_preedit_end = onPreeditEndCb,
            },
        ) catch null;
        _ = c.g_signal_connect_data(keys, "key-pressed", @ptrCast(&onKeyPressed), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(keys, "key-released", @ptrCast(&onKeyReleased), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(keys));

        // GtkEventControllerKey does NOT drive focus_in/out on the IM
        // context (GtkText does it from its own focus handler) — and
        // without focus_in, Wayland text-input-v3 never enables, so no
        // IME ever produces a preedit here. Same reasoning as Pane.
        const focus = c.gtk_event_controller_focus_new();
        _ = c.g_signal_connect_data(focus, "enter", @ptrCast(&onFocusEnter), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(focus, "leave", @ptrCast(&onFocusLeave), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(focus));

        // Mouse: caret placement, drag select, double/triple click.
        const click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(click), c.GDK_BUTTON_PRIMARY);
        _ = c.g_signal_connect_data(click, "pressed", @ptrCast(&onClickPressed), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        _ = c.g_signal_connect_data(click, "released", @ptrCast(&onClickReleased), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(click));
        const motion = c.gtk_event_controller_motion_new();
        _ = c.g_signal_connect_data(motion, "motion", @ptrCast(&onMotion), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(motion));

        // Right-click context menu on the canvas.
        editormenu.attach(self, area_widget, self.allocator) catch {};

        // Wheel scrolling.
        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        _ = c.g_signal_connect_data(scroll, "scroll", @ptrCast(&onScroll), @ptrCast(self), null, c.G_CONNECT_DEFAULT);
        c.gtk_widget_add_controller(area_widget, @ptrCast(scroll));

        self.root_box = vbox;
    }

    /// One toolbar button, with THIS view as its user data. The shape
    /// (flat, labelled when the icon name does not resolve) is the
    /// shared one every face toolbar uses.
    fn barButton(self: *EditorView, box: *c.GtkWidget, icon: [*:0]const u8, text: [*:0]const u8, tooltip: [*:0]const u8, cb: *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void) *c.GtkWidget {
        return toolbtn.barButton(box, icon, text, tooltip, cb, @ptrCast(self));
    }

    // ---- tabs ---------------------------------------------------------

    fn findTabByPage(self: *EditorView, page: *c.GtkWidget) ?*ETab {
        for (self.tabs.items) |t| {
            if (t.page == page) return t;
        }
        return null;
    }

    pub fn findTabById(self: *EditorView, id: u64) ?*ETab {
        for (self.tabs.items) |t| {
            if (t.id == id) return t;
        }
        return null;
    }

    /// New tab, shown at once; with a spec, its load starts immediately.
    pub fn newTab(self: *EditorView, spec: ?[]const u8) ?*ETab {
        const tab = self.addTab(spec) orelse return null;
        self.showTab(tab);
        return tab;
    }

    /// A tab in the strip and nothing more: ninety of them cost as much as
    /// their labels. The caller shows one tab afterwards.
    pub fn addTab(self: *EditorView, spec: ?[]const u8) ?*ETab {
        const file = OpenFile.create(self.allocator, spec) catch return null;
        file.language.setConfig(self.insert_spaces, self.tab_width);
        return self.addViewOf(file);
    }

    /// Another view of `file`, not shown yet, for a half that has none; null when there is room for no more.
    pub fn openView(self: *EditorView, file: *OpenFile, cursor: ?usize, top_line: ?usize) ?*ETab {
        if (file.n == openfile.MAX_VIEWS) return null;
        const tab = self.addViewOf(file) orelse return null;
        tab.want_cursor = cursor;
        tab.want_top_line = top_line;
        return tab;
    }

    /// `addTab` for a document that exists: a new one, or one another half shows.
    fn addViewOf(self: *EditorView, file: *OpenFile) ?*ETab {
        const tab = self.allocator.create(ETab) catch return file.abandon();
        tab.* = ETab.init(self, file) catch {
            self.allocator.destroy(tab);
            return file.abandon();
        };
        file.join(tab);
        tab.layout.tab_cols = file.language.indent.tab_width;
        tab.layout.wrap_words = self.wrap_words;
        tab.page = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        tab.handle = self.tabhost.addPage(tab.page, tab.title()) orelse {
            tab.destroy();
            return null;
        };
        editortabs.addTip(tab.handle);
        self.tabs.append(self.allocator, tab) catch {
            self.tabhost.removePage(tab.page);
            tab.destroy();
            return null;
        };
        tab.handle.setDirty(tab.isDirty());
        return tab;
    }

    /// Bring `tab` to the front, loading it when this is the first time.
    pub fn showTab(self: *EditorView, tab: *ETab) void {
        self.tabhost.setCurrentPage(tab.page);
        // GTK selects the first page by itself, before `tabs` holds it.
        if (self.active != tab) self.activate(tab);
    }

    /// Start what a tab that was only listed put off: its load, its
    /// language server and its project. Does nothing the second time.
    pub fn wake(self: *EditorView, tab: *ETab) void {
        if (!tab.asleep) return;
        tab.asleep = false;
        const file = tab.file;
        self.applyWrapWidth(tab);
        tab.layout.theme = self.theme;
        if (file.unloaded) {
            file.unloaded = false;
            file.loading = false;
            file.doc.frozen = false;
            self.ensureHighlighter(tab);
            if (file.spec != null) editorio.startLoad(self, tab);
        } else {
            tab.layout.hl = file.hl;
            self.syncWrap(tab);
        }
        self.attachLsp(tab);
        // The rest comes with the text.
        if (file.loading) {
            editorproj.resolveProject(self, tab);
            return self.refresh(tab);
        }
        self.textIsThere(tab);
        self.settleIn(tab);
    }

    /// The text of `tab` is a new one: lay it out from the start, with the caret where it was wanted.
    pub fn textIsThere(self: *EditorView, tab: *ETab) void {
        tab.layout.invalidateAll();
        tab.rows_lines = 0;
        tab.anchor = .{};
        tab.scroll_x = 0;
        tab.max_width = 0;
        self.applyWrapWidth(tab);
        const caret = @min(tab.want_cursor orelse 0, tab.doc.rope.len());
        tab.want_cursor = null;
        tab.sels.keepPrimaryOnly();
        tab.sels.sels.items[0] = Selection.caret(caret);
    }

    /// `textIsThere`, continued once the language server has the text too: the place it was opened for, and all
    /// that is worked out from the text.
    pub fn settleIn(self: *EditorView, tab: *ETab) void {
        var top_line = tab.want_top_line;
        tab.want_top_line = null;
        if (tab.want_pos) |p| {
            tab.want_pos = null;
            top_line = null;
            self.applyWantPos(tab, p);
        }
        // The document is new: its project may be too, and the gutter marks
        // anchored into the old byte space are gone.
        tab.git.clear();
        tab.outline.clear();
        tab.outline_rev = 0;
        editorproj.resolveProject(self, tab);
        editorproj.refreshGit(self, tab);
        editoroutline.refresh(self, tab, true);
        self.refresh(tab);
        if (top_line) |top| {
            // Restored scroll: a LINE, so it survives a different pane width
            // and wrap setting. Applied only when nothing else claimed the
            // viewport, and after `refresh`, which moves it to the caret.
            const lines = tab.doc.rope.lineCount();
            tab.anchor = .{ .line = @min(top, lines -| 1), .row = 0, .offset = 0 };
        }
    }

    /// Open (or focus) `spec`; `cursor` restores after the load.
    pub fn openSpec(self: *EditorView, spec: []const u8, cursor: ?usize) void {
        if (self.openTabOf(spec)) |tab| return self.goTo(tab);
        const before = self.active;
        const tab = self.openSpecRestored(spec, cursor, null, "") orelse return;
        self.showTab(tab);
        self.dropBlank(before);
    }

    /// Open many files with the last one in front, as one `openSpec` after
    /// another would; the others are not read until they are shown.
    pub fn openSpecs(self: *EditorView, specs: []const []const u8) void {
        var last: ?*ETab = null;
        const before = self.active;
        for (specs) |spec| last = self.openTabOf(spec) orelse self.openSpecRestored(spec, null, null, "") orelse last;
        const tab = last orelse return;
        self.goTo(tab);
        if (tab.view == self) self.dropBlank(before);
    }

    /// The tab of `spec`, added UNLOADED (see `OpenFile.unloaded`) when there is
    /// none, with the session state a layout restore carries. An ALREADY
    /// OPEN spec is answered, never opened twice, which is what keeps a
    /// crash-recovered buffer (opened first, from `attach`) and the restored
    /// session from producing two tabs for one file. Shows nothing: after
    /// the last one, the caller calls `showTab`.
    pub fn openSpecRestored(
        self: *EditorView,
        spec: []const u8,
        cursor: ?usize,
        top_line: ?usize,
        project_root: []const u8,
    ) ?*ETab {
        if (self.tabForSpec(spec)) |t| return t;
        // Open in another half: another view of it, never another copy.
        const tab = if (self.openTabOf(spec)) |t|
            self.openView(t.file, cursor, top_line) orelse return null
        else
            self.addTab(spec) orelse return null;
        tab.want_cursor = cursor;
        tab.want_top_line = top_line;
        if (project_root.len > 0)
            tab.restored_project = self.allocator.dupe(u8, project_root) catch null;
        return tab;
    }

    /// `openSpecRestored` for a session: the tab, which keeps its place whatever becomes of the file.
    pub fn openRestored(self: *EditorView, spec: []const u8, cursor: usize, top_line: usize, project_root: []const u8) ?*ETab {
        const tab = self.openSpecRestored(spec, cursor, if (top_line > 0) top_line else null, project_root) orelse return null;
        tab.file.restored = true;
        return tab;
    }

    /// Look at the files on disk now, whenever that was last done.
    pub fn probeNow(self: *EditorView) void {
        self.last_probe_ms = 0;
        self.checkDisk();
    }

    fn hostCloseCb(ctx: ?*anyopaque, page: *c.GtkWidget) void {
        const self = cast.userData(EditorView, ctx);
        const tab = self.findTabByPage(page) orelse return;
        self.requestCloseTab(tab);
    }

    fn hostNewCb(ctx: ?*anyopaque) void {
        const self = cast.userData(EditorView, ctx);
        _ = self.newTab(null);
        _ = c.gtk_widget_grab_focus(@ptrCast(self.area));
    }

    fn hostStripMenuCb(ctx: ?*anyopaque, x: f64, y: f64) void {
        const self = cast.userData(EditorView, ctx);
        editormenu.showStripMenu(self, x, y);
    }

    /// TabHost page drag-reorder: move the tab inside `tabs` so the
    /// model matches the notebook again — paneState persists files in
    /// list order and derives `active` from a list walk, so a stale
    /// order would restore the session with the wrong tab order.
    fn hostReorderedCb(ctx: ?*anyopaque, page: *c.GtkWidget, new_index: usize) void {
        const self: *EditorView = @ptrCast(@alignCast(ctx.?));
        facehost.reorderTabs(*ETab, self.allocator, &self.tabs, page, new_index);
    }

    /// A click on a tab, also on the one in front: the keyboard goes to the text.
    fn hostChosenCb(ctx: ?*anyopaque, _: *c.GtkWidget) void {
        const self = cast.userData(EditorView, ctx);
        editortabs.endWalk(self);
        _ = c.gtk_widget_grab_focus(@ptrCast(self.area));
    }

    /// This editor and the other halves of its window.
    pub fn siblings(self: *EditorView, out: []*EditorView) usize {
        if (self.peers) |p| return p.list(p.ctx, out);
        out[0] = self;
        return 1;
    }

    fn hostSwitchCb(ctx: ?*anyopaque, page: *c.GtkWidget) void {
        const self = cast.userData(EditorView, ctx);
        if (self.widgets_dead) return;
        self.activate(self.findTabByPage(page));
    }

    /// `tab` is the one in front now: load it if nobody saw it before, and
    /// catch up on what was put off while it was behind another.
    fn activate(self: *EditorView, tab_or_null: ?*ETab) void {
        if (self.active) |old| if (old != tab_or_null) {
            // Shaping a screen again is quicker than anybody can switch.
            old.layout.invalidateAll();
        };
        self.active = tab_or_null;
        if (tab_or_null) |tab| {
            self.shown += 1;
            tab.shown_at = self.shown;
            self.restTrees();
            self.wake(tab);
            // The view may have been resized meanwhile.
            self.applyWrapWidth(tab);
            self.scheduleParse(tab);
        }
        editorio.updateBanner(self);
        self.applyPaneFaceTitle();
        if (self.active) |tab| {
            if (!self.walk.on()) tab.last_used = nextUse();
            editorproj.onTabActivated(self, tab);
            editoroutline.refresh(self, tab, true);
        }
        self.updateStatus();
        self.queueRender();
        self.checkDisk();
    }

    /// Syntax trees kept for tabs one switches between; one takes about
    /// fifty times the room of its text.
    const KEEP_TREES = 6;

    /// Let the tree of the tab seen longest ago go once there are many.
    fn restTrees(self: *EditorView) void {
        var n: usize = 0;
        var oldest: ?*ETab = null;
        for (self.tabs.items) |t| {
            const hl = t.file.hl orelse continue;
            if (!hl.hasTree()) continue;
            n += 1;
            if (t.file.onScreen()) continue;
            if (oldest == null or t.shown_at < oldest.?.shown_at) oldest = t;
        }
        if (n > KEEP_TREES) if (oldest) |t| t.file.hl.?.rest();
    }

    /// Close with the dirty confirmation. Nothing is lost while another half still shows the document.
    pub fn requestCloseTab(self: *EditorView, tab: *ETab) void {
        if (!tab.waits() and (!tab.isDirty() or tab.file.isShared())) {
            self.closeTabForce(tab);
            return;
        }
        const ctx = DlgCtx.create(self, tab) orelse return;
        var body: [300:0]u8 = undefined;
        const b = if (tab.waits())
            std.fmt.bufPrintSentinel(&body, "\"{s}\" is still being read, and what you typed is not in it yet.", .{tab.title()}, 0) catch "This file is still being read."
        else
            std.fmt.bufPrintSentinel(&body, "\"{s}\" has unsaved changes.", .{tab.title()}, 0) catch "This file has unsaved changes.";
        if (confirm.present(self.dialogParent(), .{
            .heading = "Save changes?",
            .body = b.ptr,
            .responses = &.{
                .{ .id = "cancel", .label = "Cancel", .is_close = true },
                .{ .id = "discard", .label = "Discard", .appearance = .destructive },
                .{ .id = "save", .label = "Save", .appearance = .suggested, .is_default = true },
            },
        }, .{ .allocator = self.allocator, .cb = &onCloseDirtyResponse, .ctx = @ptrCast(ctx) }) == null) ctx.destroy();
    }

    pub fn dialogParent(self: *EditorView) ?*c.GtkWidget {
        if (self.widgets_dead) return null;
        const root = c.gtk_widget_get_root(self.root_box) orelse return null;
        return @ptrCast(@alignCast(root));
    }

    fn onCloseDirtyResponse(user: ?*anyopaque, resp: []const u8) void {
        const ctx: *DlgCtx = @ptrCast(@alignCast(user.?));
        defer ctx.destroy();
        const r = ctx.resolve() orelse return;
        if (std.mem.eql(u8, resp, "discard")) {
            r.view.closeTabForce(r.tab);
        } else if (std.mem.eql(u8, resp, "save")) {
            r.tab.close_after_save = true;
            r.view.saveTab(r.tab);
        }
    }

    /// Remember a closing tab in the closed-document ring. Runs while
    /// the tab is still intact; skips Untitled buffers (no spec).
    fn stashClosedDoc(self: *EditorView, tab: *ETab) void {
        const spec = tab.file.spec orelse return;
        const spec_copy = self.allocator.dupe(u8, spec) catch return;
        var root_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
        const root: []const u8 = if (tab.project) |p|
            p.rootSpec(&root_buf)
        else
            tab.restored_project orelse "";
        const root_copy = self.allocator.dupe(u8, root) catch {
            self.allocator.free(spec_copy);
            return;
        };
        self.closed_docs.append(self.allocator, .{
            .spec = spec_copy,
            .cursor = @intCast(tab.restCaret()),
            .top_line = tab.restTopLine(),
            .project = root_copy,
        }) catch {
            self.allocator.free(spec_copy);
            self.allocator.free(root_copy);
            return;
        };
        while (self.closed_docs.items.len > MAX_CLOSED_DOCS) {
            const oldest = self.closed_docs.orderedRemove(0);
            self.allocator.free(oldest.spec);
            self.allocator.free(oldest.project);
        }
    }

    /// Reopen the most recently closed document at its old caret and
    /// scroll position. An already-open spec is focused instead
    /// (openSpecRestored's rule), and the ring entry is spent either
    /// way, mirroring the browser's reopenClosedTab.
    pub fn reopenClosedDoc(self: *EditorView) void {
        const entry = self.closed_docs.pop() orelse {
            self.postStatus("no recently closed tab");
            return;
        };
        defer {
            self.allocator.free(entry.spec);
            self.allocator.free(entry.project);
        }
        if (self.openTabOf(entry.spec) orelse self.openSpecRestored(entry.spec, entry.cursor, entry.top_line, entry.project)) |tab| self.goTo(tab);
    }

    // ---- two halves ---------------------------------------------------
    //
    // A window opens a document once (`OpenFile`). Opening it again goes to
    // a view of it that is there; `showBeside` is how another half gets one.

    /// Show the document of `of`, a tab of another half, in this one too, at the same place.
    pub fn showBeside(self: *EditorView, of: *ETab) ?*ETab {
        const before = self.active;
        const tab = of.file.tabIn(self) orelse blk: {
            const t = self.openView(of.file, of.restCaret(), of.restTopLine()) orelse return null;
            t.wrap = of.wrap;
            t.wrap_chosen = of.wrap_chosen;
            break :blk t;
        };
        self.showTab(tab);
        self.dropBlank(before);
        return tab;
    }

    /// The tab of `spec` in this window, in whichever half.
    pub fn openTabOf(self: *EditorView, spec: []const u8) ?*ETab {
        if (self.tabForSpec(spec)) |t| return t;
        var views: [8]*EditorView = undefined;
        for (views[0..self.siblings(&views)]) |v| {
            if (v.tabForSpec(spec)) |t| return t;
        }
        return null;
    }

    /// Show `tab`; when it is in the other half the keyboard goes there.
    pub fn goTo(self: *EditorView, tab: *ETab) void {
        tab.view.showTab(tab);
        if (tab.view != self) _ = c.gtk_widget_grab_focus(@ptrCast(tab.view.area));
    }

    /// The empty note a window or a half starts with makes room for the first document opened from it.
    fn dropBlank(self: *EditorView, tab_or_null: ?*ETab) void {
        const tab = tab_or_null orelse return;
        if (tab.file.spec != null or tab.isDirty() or tab.doc.rope.len() > 0 or tab == self.active) return;
        self.closeTabForce(tab);
    }

    /// Take `tab` off this editor as it is, for `takeIn` of another one. A load or a save under way goes on. The
    /// document leaves this window as a whole: another half loses its view of it. Shows no other tab in its place
    /// (`showLast`).
    pub fn letGo(self: *EditorView, tab: *ETab) void {
        if (tab.file.twin(tab)) |t| t.view.close(t, true);
        self.failDeferredEdits(tab.id, "the document moved to the other half");
        if (self.lsp) |m| m.detachTab(tab);
        for (self.tabs.items, 0..) |t, i| if (t == tab) {
            _ = self.tabs.orderedRemove(i);
            break;
        };
        // Everything below names this editor: its font, its projects.
        dropHighlighter(tab);
        tab.clearMatches();
        var root_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
        if (tab.project) |p| if (tab.restored_project == null) {
            tab.restored_project = self.allocator.dupe(u8, p.rootSpec(&root_buf)) catch null;
        };
        self.projects.release(tab.project);
        tab.project = null;
        tab.proj_gen = 0;
        tab.git_gen = 0;
        tab.git.refreshing = false;
        if (self.active == tab) self.active = null;
        self.tabhost.removePage(tab.page);
        self.updateStatus();
        self.queueRender();
    }

    /// With nothing in front, the document used last comes there.
    pub fn showLast(self: *EditorView) void {
        if (self.active == null) if (editortabs.lastUsed(self, null)) |t| self.showTab(t);
    }

    /// Put a tab another editor let go of at `index` of this row. Its text, undo steps, carets and unsaved state
    /// are untouched. Shows nothing. On failure the tab is closed, its unsaved text kept in the journal.
    pub fn takeIn(self: *EditorView, tab: *ETab, index: usize) bool {
        tab.view = self;
        const page = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        const added = blk: {
            self.tabs.ensureUnusedCapacity(self.allocator, 1) catch break :blk null;
            break :blk self.tabhost.addPage(page, tab.title());
        };
        const handle = added orelse {
            self.closing_keeps = true;
            defer self.closing_keeps = false;
            tab.destroy();
            return false;
        };
        tab.page = page;
        tab.handle = handle;
        editortabs.addTip(handle);
        handle.setDirty(tab.isDirty());
        self.tabs.appendAssumeCapacity(tab);
        if (self.tabhost.strip) |*strip| strip.move(page, index);

        tab.layout.deinit();
        tab.layout = Layout.init(self.allocator, &self.book);
        tab.mini.restart();
        tab.layout.tab_cols = tab.file.language.indent.tab_width;
        tab.layout.wrap_words = self.wrap_words;
        tab.layout.theme = self.theme;
        tab.rows_lines = 0;
        tab.max_width = 0;
        tab.folds_valid = false;
        tab.fm_valid = false;
        tab.br_valid = false;
        tab.outline_rev = 0;
        if (!tab.asleep) {
            self.applyWrapWidth(tab);
            self.ensureHighlighter(tab);
            self.attachLsp(tab);
        }
        editorjournal.onMoved(tab);
        return true;
    }

    /// A tab of another row was dropped on this one.
    fn hostDroppedCb(ctx: ?*anyopaque, from: *TabHost, page: *c.GtkWidget, index: usize) void {
        const self = cast.userData(EditorView, ctx);
        self.takeDropped(from, page, index);
    }

    fn takeDropped(self: *EditorView, from: *TabHost, page: *c.GtkWidget, index: usize) void {
        const other = cast.userData(EditorView, from.ctx);
        const tab = other.findTabByPage(page) orelse return;
        if (!moveTab(other, tab, self, index)) return;
        _ = c.gtk_widget_grab_focus(@ptrCast(self.area));
    }

    /// Move a document between two editors of this program and show it there. When it is there already, the view
    /// of it here goes.
    pub fn moveTab(from: *EditorView, tab: *ETab, to: *EditorView, index: usize) bool {
        if (tab.file.tabIn(to)) |t| {
            to.showTab(t);
            from.closeTabForce(tab);
            return true;
        }
        from.letGo(tab);
        from.showLast();
        if (!to.takeIn(tab, index)) return false;
        to.showTab(tab);
        // A pane without documents goes back to what it showed before.
        if (from.tabs.items.len == 0) if (from.pane) |p| p.setEditorVisible(false);
        return true;
    }

    /// A tab dropped on the text itself goes behind the one in front.
    fn onTabDrop(_: *c.GtkDropTarget, _: [*c]const c.GValue, _: f64, _: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorView, user);
        const d = tabstrip.takeDragged() orelse return 0;
        if (d.host == &self.tabhost) return 0;
        const at = if (self.active) |t| (self.tabhost.pageIndex(t.page) orelse 0) + 1 else 0;
        self.takeDropped(d.host, d.page, at);
        return 1;
    }

    /// Close `tab` without a question. The document closes with the last view of it.
    pub fn closeTabForce(self: *EditorView, tab: *ETab) void {
        self.close(tab, true);
    }

    /// `show_next`: when it was in front, the one used last before it comes there.
    pub fn close(self: *EditorView, tab: *ETab, show_next: bool) void {
        // Undo-close needs the spec + caret before anything is freed.
        if (!tab.file.isShared()) self.stashClosedDoc(tab);
        // Edits parked for a load that will now never land are reported,
        // never silently dropped.
        self.failDeferredEdits(tab.id, "the document closed");
        // didClose + drop this tab's pending requests, while the
        // document (and its URI) still exist.
        if (self.lsp) |m| m.detachTab(tab);
        for (self.tabs.items, 0..) |t, i| {
            if (t == tab) {
                _ = self.tabs.orderedRemove(i);
                break;
            }
        }
        if (self.active == tab) {
            self.active = null;
            // Back to where the user came from, before the row loses this one.
            if (!self.widgets_dead and show_next) if (editortabs.lastUsed(self, tab)) |t| self.showTab(t);
        }
        if (!self.widgets_dead) self.tabhost.removePage(tab.page);
        tab.destroy();
        if (!self.widgets_dead) {
            if (self.tabhost.currentPage()) |page| {
                self.active = self.findTabByPage(page);
            }
            // No documents left: hand the pane back to whichever face
            // the editor displaced (its shell, or the file browser).
            if (self.tabs.items.len == 0) {
                if (self.pane) |p| p.setEditorVisible(false);
            }
            self.applyPaneFaceTitle();
            self.updateStatus();
            self.queueRender();
        }
    }

    // ---- language server ----------------------------------------------
    //
    // The LSP client lives in editorlsp.zig; everything here is the
    // narrow surface it needs back from the view. Keeping it to named
    // methods (rather than reaching into fields from the other module)
    // is what lets the pane face and the standalone window share it
    // without either knowing about the other.

    /// Give `tab` a language server if one is configured and installed.
    /// Creates the manager on first use; silent when nothing claims the
    /// document's language.
    pub fn attachLsp(self: *EditorView, tab: *ETab) void {
        const conf: *const Config = if (self.ownerWindow()) |win|
            &win.config
        else
            self.standalone_config orelse return;
        if (!conf.editor_lsp) return;
        if (self.lsp == null) self.lsp = editorlsp.Manager.create(self);
        const m = self.lsp orelse return;
        m.attachTab(tab);
    }

    /// Swap in a new text (a first load, a recovered buffer), in every
    /// view of the document. Everything anchored into the old byte space
    /// dies with it; the language server is told by the caller, which
    /// knows why.
    pub fn replaceDocument(self: *EditorView, tab: *ETab, new_doc: Document) void {
        const file = tab.file;
        file.doc.deinit();
        file.doc = new_doc;
        file.observe();
        for (file.tabs()) |t| {
            t.folds.clear();
            t.folds_epoch += 1;
            t.folds_valid = false;
            t.fm_valid = false;
            t.br_valid = false;
            t.sel_stack.clear();
            t.mini.restart();
        }
        // A new text: re-detect the language (a shebang may only be
        // visible now) and re-attach the highlighter's observer.
        self.ensureHighlighter(tab);
    }

    /// The language server hears that the text of `tab` is another one now, or is looked for.
    pub fn serveNewText(self: *EditorView, tab: *ETab) void {
        if (self.lsp) |m| m.onDocumentReplaced(tab) else self.attachLsp(tab);
        for (tab.file.tabs()) |t| if (!t.asleep and t.lsp == null) t.view.attachLsp(t);
    }

    /// Park a cross-file change for `tab`, which must be LOADING: it is
    /// applied when that load lands or reported when it cannot.
    pub fn deferEdit(self: *EditorView, tab: *ETab, kind: deferred.Kind, payload: []const u8) !void {
        self.wake(tab);
        try self.deferred.push(self.allocator, kind, tab.file.spec orelse "", payload, tab.id, tab.file.io_gen);
    }

    /// A load settled: apply what was waiting for it. EVERY path that
    /// clears `OpenFile.loading` reaches this or `failDeferredEdits`.
    pub fn deliverDeferredEdits(self: *EditorView, tab: *ETab, load_gen: u64) void {
        var taken = self.deferred.take(self.allocator, tab.id, load_gen);
        defer taken.deinit(self.allocator);
        var lsp_applied: usize = 0;
        var replaced: usize = 0;
        var lost: usize = taken.stale;
        for (taken.ready.items) |e| {
            switch (e.kind) {
                .lsp_text_edits => {
                    const m = self.lsp orelse {
                        lost += 1;
                        continue;
                    };
                    if (m.applyDeferred(tab, e.payload)) lsp_applied += 1 else lost += 1;
                },
                .project_replace => {
                    if (editorproj.applyDeferredReplace(self, tab, e.payload)) replaced += 1 else lost += 1;
                },
            }
        }
        if (lsp_applied > 0) {
            if (self.lsp) |m| m.reportDeferredEdits(lsp_applied);
        }
        if (replaced > 0) editorproj.reportDeferredReplace(self, replaced);
        if (lost > 0) {
            var buf: [160:0]u8 = undefined;
            const msg = std.fmt.bufPrintSentinel(
                &buf,
                "{d} deferred edit(s) could not be applied: the document changed before it loaded.",
                .{lost},
                0,
            ) catch "A deferred edit could not be applied.";
            self.setStatusText(msg);
        }
    }

    /// The tab can never receive its parked changes (it is closing, or
    /// its load failed). Say so: an outcome line already promised them.
    /// Takes an id: the tab is often already gone.
    pub fn failDeferredEdits(self: *EditorView, tab_id: u64, why: [*:0]const u8) void {
        const lost = self.deferred.drop(self.allocator, tab_id);
        if (lost == 0) return;
        var buf: [200:0]u8 = undefined;
        const msg = std.fmt.bufPrintSentinel(
            &buf,
            "{d} edit(s) from a cross-file change were NOT applied: {s}.",
            .{ lost, why },
            0,
        ) catch "A cross-file edit was not applied.";
        self.setStatusText(msg);
    }

    pub fn activeTab(self: *EditorView) ?*ETab {
        return self.active;
    }

    /// The open tab holding `spec`, if any — how a project-wide replace
    /// tells "rewrite the file" from "edit the buffer".
    pub fn tabForSpec(self: *EditorView, spec: []const u8) ?*ETab {
        for (self.tabs.items) |t| {
            const ts = t.file.spec orelse continue;
            if (specEql(ts, spec)) return t;
        }
        return null;
    }

    /// Two specs name the same document when their (host, path) agree.
    /// A raw string compare is not enough: `paths.formatSpec` writes a
    /// local path as `local:/x` while the picker and the CLI hand over
    /// a bare `/x`, and both must resolve to ONE tab.
    fn specEql(a: []const u8, b: []const u8) bool {
        if (std.mem.eql(u8, a, b)) return true;
        const la = paths.parseSpec(a);
        const lb = paths.parseSpec(b);
        if (!std.mem.eql(u8, la.host orelse "", lb.host orelse "")) return false;
        return std.mem.eql(u8, la.path, lb.path);
    }

    /// Post a transient message to the status line. It survives the
    /// rebuilds `updateStatus` does on every caret move / edit / tab
    /// switch, for `STATUS_NOTE_MS`, then disappears on its own.
    pub fn setStatusText(self: *EditorView, text: [*:0]const u8) void {
        self.postStatus(std.mem.span(text));
    }

    /// Post-edit bookkeeping for an edit the LSP client applied
    /// (completion accept, rename, formatting) — the same path a typed
    /// edit takes, so highlighting, folds, find results and the server
    /// itself all follow.
    pub fn afterExternalEdit(self: *EditorView, tab: *ETab) void {
        tab.sels.forgetGoals();
        self.afterDocEdit(tab);
    }

    pub fn afterExternalMove(self: *EditorView, tab: *ETab) void {
        tab.sels.forgetGoals();
        self.afterMove(tab);
    }

    /// Open `spec` with the caret at `place`. Goes through the ordinary
    /// tab machinery: an already-open file is focused rather than opened
    /// twice, and a not-yet-loaded one gets its caret once the async
    /// load lands.
    pub fn openSpecAt(self: *EditorView, spec: []const u8, place: Place) void {
        for (self.tabs.items) |t| {
            const ts = t.file.spec orelse continue;
            // specEql, not an exact compare: `local:/x` and `/x` name
            // one document, and answering a mismatch here would open a
            // SECOND tab for it — two Documents and two DocSyncs issuing
            // didOpen/didChange for one URI, which desyncs the server.
            if (!specEql(ts, spec)) continue;
            self.showTab(t);
            if (t.file.loading) t.want_pos = place else self.applyWantPos(t, place);
            return;
        }
        if (self.openTabOf(spec)) |t| {
            self.goTo(t);
            return t.view.openSpecAt(spec, place);
        }
        const before = self.active;
        const tab = self.newTab(spec) orelse return;
        tab.want_pos = place;
        self.dropBlank(before);
    }

    /// Put the caret at `place`.
    pub fn applyWantPos(self: *EditorView, tab: *ETab, place: Place) void {
        const enc: lsp_pos.Encoding = place.enc orelse blk: {
            const st = tab.lsp orelse break :blk .utf16;
            const cn = st.conn orelse break :blk .utf16;
            break :blk cn.sess.caps.encoding;
        };
        const off = lsp_pos.positionToOffset(&tab.doc.rope, place.at, enc);
        tab.sels.keepPrimaryOnly();
        if (tab.sels.sels.items.len == 0) {
            tab.sels.sels.append(self.allocator, Selection.caret(off)) catch return;
        } else tab.sels.sels.items[0] = Selection.caret(off);
        tab.sels.forgetGoals();
        self.revealCaretLines(tab);
        self.refresh(tab);
    }

    /// The caret's rectangle in WIDGET coordinates — what a popover
    /// points at. Deliberately the same geometry `setImCursorLocation`
    /// ships to the input method, so a completion list and an IME
    /// candidate window never disagree about where the caret is.
    /// Visible logical line range — what an inlay-hint range request
    /// asks for.
    pub fn visibleLineSpanPublic(self: *EditorView, tab: *ETab) struct { from: usize, to: usize } {
        const span = self.visibleLineSpan(tab);
        return .{ .from = span.from, .to = span.to };
    }

    /// Byte offset under a WIDGET-coordinate point, or null when the
    /// point is over the gutter (where a dwell means nothing).
    pub fn offsetAtPointPublic(self: *EditorView, tab: *ETab, lx: f64, ly: f64) ?usize {
        if (self.widgets_dead or self.atlas == null) return null;
        const scale: f32 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        if (@as(f32, @floatCast(lx)) * scale < self.gutterWidthOf(tab)) return null;
        return self.hitTest(tab, lx, ly);
    }

    /// A one-cell rectangle at a WIDGET-coordinate point — what a
    /// pointer-anchored popover points at.
    pub fn pointRectPx(self: *EditorView, lx: f64, ly: f64) ?c.GdkRectangle {
        if (self.widgets_dead) return null;
        const scale: f32 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        if (scale <= 0) return null;
        return .{
            .x = @intFromFloat(lx),
            .y = @intFromFloat(ly),
            .width = 1,
            .height = @intFromFloat(self.lineHeight() / scale),
        };
    }

    pub fn caretRectPx(self: *EditorView) ?c.GdkRectangle {
        if (self.widgets_dead) return null;
        const tab = self.active orelse return null;
        if (self.atlas == null) return null;
        const scale: f32 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        if (scale <= 0) return null;
        self.ensureRows(tab);
        const cv = self.caretVisual(tab, tab.sels.primary().head);
        const line_h = self.lineHeight();
        const rel_row: f32 = @floatFromInt(
            (tab.rows.rowsBefore(cv.line) + cv.row) -| viewport_mod.anchorRow(&tab.rows, tab.anchor),
        );
        return .{
            .x = @intFromFloat((self.pass.text_origin_x + cv.x) / scale),
            .y = @intFromFloat((rel_row * line_h - tab.anchor.offset) / scale),
            .width = 1,
            .height = @intFromFloat(line_h / scale),
        };
    }

    /// Ask for a new symbol name, then hand it to the LSP client.
    pub fn promptRename(self: *EditorView, current: []const u8) void {
        if (self.widgets_dead) return;
        const tab = self.active orelse return;
        const ctx = DlgCtx.create(self, tab) orelse return;
        const entry = c.gtk_entry_new();
        const z = self.allocator.dupeSentinel(u8, current, 0) catch {
            ctx.destroy();
            return;
        };
        defer self.allocator.free(z);
        c.gtk_editable_set_text(@ptrCast(entry), z.ptr);
        c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
        c.gtk_entry_set_activates_default(@ptrCast(entry), 1);
        // The entry lives on the dialog, so it is alive for as long as
        // the response callback can fire.
        self.rename_entry = entry;
        if (confirm.present(self.dialogParent(), .{
            .heading = "Rename symbol",
            .responses = &.{
                .{ .id = "cancel", .label = "Cancel", .is_close = true },
                .{ .id = "rename", .label = "Rename", .appearance = .suggested, .is_default = true },
            },
            .extra_child = entry,
            .focus = entry,
        }, .{ .allocator = self.allocator, .cb = &onRenameResponse, .ctx = @ptrCast(ctx) }) == null) {
            self.rename_entry = null;
            // Nothing adopted the floating entry.
            _ = c.g_object_ref_sink(@ptrCast(entry));
            c.g_object_unref(@ptrCast(entry));
            ctx.destroy();
        }
    }

    fn onRenameResponse(user: ?*anyopaque, resp: []const u8) void {
        const ctx: *DlgCtx = @ptrCast(@alignCast(user.?));
        defer ctx.destroy();
        const r = ctx.resolve() orelse return;
        const entry = r.view.rename_entry;
        r.view.rename_entry = null;
        if (!std.mem.eql(u8, resp, "rename")) return;
        const e = entry orelse return;
        const raw = c.gtk_editable_get_text(@ptrCast(e));
        if (raw == null) return;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        const m = r.view.lsp orelse return;
        m.submitRename(name);
    }

    // ---- GL lifecycle -------------------------------------------------

    fn physicalFontSize(self: *EditorView) u16 {
        const scale: f64 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        const dpi: f64 = 96.0 * scale;
        const px: f64 = @as(f64, @floatFromInt(self.font.font_size)) * dpi / 72.0;
        return @intFromFloat(@max(1.0, @round(px)));
    }

    /// Pane.createAtlasInner's resolution order over the attach-time
    /// copies: explicit path → family (fontconfig) → $SKETERM_FONT →
    /// built-in candidates.
    fn createAtlas(self: *EditorView) ?*Atlas {
        const size = self.physicalFontSize();
        if (self.font.font_path) |fp| {
            if (self.tryAtlasPath(fp, size)) |a| return a;
        }
        if (self.font.font_family) |fam| {
            if (atlas_mod.resolveFamilyPath(self.allocator, fam)) |path| {
                defer self.allocator.free(path);
                if (Atlas.initOpts(self.allocator, path.ptr, size, self.font.line_pad)) |a| return a else |_| {}
            }
        }
        if (@import("../util/profile.zig").getenv("SKETERM_FONT")) |env_path| {
            if (self.tryAtlasPath(env_path, size)) |a| return a;
        }
        for (pane_mod.FONT_CANDIDATES) |path| {
            if (Atlas.initOpts(self.allocator, path, size, self.font.line_pad)) |a| return a else |_| continue;
        }
        return null;
    }

    fn tryAtlasPath(self: *EditorView, fp: []const u8, size: u16) ?*Atlas {
        const z = self.allocator.allocSentinel(u8, fp.len, 0) catch return null;
        defer self.allocator.free(z);
        @memcpy(z, fp);
        return Atlas.initOpts(self.allocator, z.ptr, size, self.font.line_pad) catch null;
    }

    fn onRealize(area: *c.GtkGLArea, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        c.gtk_gl_area_make_current(area);
        gl_mod.adoptAreaApi(area);
        if (c.gtk_gl_area_get_error(area) != null) {
            const err = c.gtk_gl_area_get_error(area);
            const msg: [*:0]const u8 = if (err != null) err.*.message else "<no message>";
            std.debug.print("sketerm: editor realize GL error: {s}\n", .{msg});
            return;
        }
        // Every realize is potentially a re-realize (reparent killed
        // the old context): drop stale handles first. The old texture's
        // name died with that context — count it, never glDelete it
        // here.
        if (self.atlas) |old| {
            self.dropAtlasGL(old);
            old.deinit();
            self.atlas = null;
        }
        self.pass.forgetGL();
        self.linear_target.forgetGL();
        self.atlas = self.createAtlas();
        if (self.atlas == null) {
            std.debug.print("sketerm: editor realize found no usable font\n", .{});
            return;
        }
        self.realizeAtlas(self.atlas.?);
        self.gl_live = true;
        self.book = FontBook.init(self.atlas.?);
        for (self.tabs.items) |t| t.layout.invalidateAll();
        self.pass.realize() catch {
            std.debug.print("sketerm: editor pass realize failed\n", .{});
            return;
        };
    }

    fn onUnrealize(_: *c.GtkGLArea, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        self.releaseAreaGL();
    }

    /// Release everything the area's GL context owns, under that
    /// context. Unrealize and an explicit `sever` both come here.
    fn releaseAreaGL(self: *EditorView) void {
        const area = self.area;
        c.gtk_gl_area_make_current(area);
        const broken = if (self.atlas_test_break_next_release) blk: {
            self.atlas_test_break_next_release = false;
            break :blk true;
        } else c.gtk_gl_area_get_error(area) != null;
        if (broken) {
            // The context is already broken: nothing to delete against,
            // and the texture name went with it. Forgetting it without
            // accounting is what left the balance one short.
            self.pass.forgetGL();
            self.linear_target.forgetGL();
            if (self.atlas) |a| self.dropAtlasGL(a);
            self.gl_live = false;
            return;
        }
        self.pass.releaseGL();
        self.linear_target.releaseGL();
        if (self.atlas) |a| self.releaseAtlasGL(a);
        self.gl_live = false;
    }

    fn onRender(area: *c.GtkGLArea, _: ?*c.GdkGLContext, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorView, user);
        const w = c.gtk_widget_get_width(@ptrCast(area));
        const h = c.gtk_widget_get_height(@ptrCast(area));
        const scale = c.gtk_widget_get_scale_factor(@ptrCast(area));
        const pw: c_int = w * scale;
        const ph: c_int = h * scale;
        const linear_on = self.linear_target.begin(self.text_blending, pw, ph);
        const eff_mode = if (linear_on) self.text_blending else .native;
        self.pass.blend_mode = eff_mode;
        c.glViewport(0, 0, pw, ph);
        const bg = self.theme.bg;
        self.pass.default_bg = bg;
        // glClear writes through the target's sRGB encode too.
        const clear = @import("../render/blend.zig").clearColor(eff_mode, bg);
        c.glClearColor(clear[0], clear[1], clear[2], clear[3]);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        defer if (linear_on) self.linear_target.finish(pw, ph);
        const atlas = self.atlas orelse return 1;
        const tab = self.active orelse return 1;
        tab.layout.frame();
        self.syncFolds(tab);
        self.ensureRows(tab);
        self.clampAnchor(tab, @floatFromInt(ph));
        const span = self.visibleLineSpan(tab);
        self.ensureFoldMarkers(tab, span.from, span.to);
        self.ensureBrackets(tab);
        // Language-server decorations are BORROWED by the layout for
        // exactly this frame; a stale set is unbound here rather than
        // filtered later (editorlsp.applyDecorations).
        if (self.lsp) |m| {
            m.applyDecorations(tab);
            m.onViewportMoved();
        } else {
            tab.layout.sem = &.{};
            tab.layout.sem_gen = 0;
            tab.layout.hints = &.{};
            tab.layout.hints_gen = 0;
        }
        const view = editor_pass.View{
            .width_px = @floatFromInt(pw),
            .height_px = @floatFromInt(ph),
            .anchor = tab.anchor,
            .scroll_x = tab.scroll_x,
            .show_line_numbers = self.line_numbers,
            .show_fold_column = self.folding,
            .highlight_current_line = self.highlight_current_line,
            .caret_on = !self.behind and (self.caret_on or self.typing_hold),
        };
        var frame = editor_pass.Frame{
            .layout = &tab.layout,
            .doc = tab.doc,
            .sels = &tab.sels,
            .colors = self.colors,
            .view = view,
            .rows = &tab.rows,
            .matches = tab.matches,
            .current_match = tab.current_match,
            .folds = &tab.folds,
            .fold_markers = tab.fold_markers.items,
            .brackets = tab.brackets.items,
            .diagnostics = if (self.lsp) |m| m.diagnosticsFor(tab) else &.{},
            .misspelled = editorspell.marks(self, tab, span.from, span.to),
            .git_marks = if (self.git_gutter) tab.git.list.items else &.{},
            // Only when this tab is actually highlighted: with no
            // highlighter every glyph's kind is `.none`, and paying the
            // theme lookup to arrive back at `colors.text` is noise.
            .theme = if (tab.file.hl != null) self.theme else null,
        };
        if (self.preeditLine()) |pl| {
            frame.preedit = .{
                .line = pl,
                .at = tab.sels.primary().head,
                .cursor = self.preedit_cursor,
            };
        }
        self.pass.buildFrame(frame) catch return 1;
        self.pass.draw(atlas, pw, ph);
        tab.max_width = @max(tab.max_width, self.pass.max_row_width);
        self.syncScrollbars(tab, @floatFromInt(pw), @floatFromInt(ph));
        editorminimap.afterFrame(self, tab);
        return 1;
    }

    fn onAreaResize(_: *c.GtkGLArea, _: c_int, _: c_int, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        const tab = self.active orelse return;
        self.applyWrapWidth(tab);
    }

    pub fn queueRender(self: *EditorView) void {
        if (self.widgets_dead) return;
        c.gtk_gl_area_queue_render(self.area);
    }

    // ---- geometry -----------------------------------------------------

    fn lineHeight(self: *EditorView) f32 {
        const atlas = self.atlas orelse return 16;
        return @floatFromInt(atlas.cell_h);
    }

    pub fn viewportHeightPx(self: *EditorView) f32 {
        const h = c.gtk_widget_get_height(@ptrCast(self.area));
        const scale = c.gtk_widget_get_scale_factor(@ptrCast(self.area));
        return @floatFromInt(h * scale);
    }

    fn viewportWidthPx(self: *EditorView) f32 {
        const w = c.gtk_widget_get_width(@ptrCast(self.area));
        const scale = c.gtk_widget_get_scale_factor(@ptrCast(self.area));
        return @floatFromInt(w * scale);
    }

    /// Room for text beside the gutter. Not from `pass.text_origin_x`: that is
    /// the last frame's, and holds the scroll position of that frame.
    fn textWidthPx(self: *EditorView, tab: *ETab, view_w: f32) f32 {
        return @max(50.0, view_w - self.gutterWidthOf(tab) - editor_pass.MARGIN_X);
    }

    fn viewportRows(self: *EditorView) usize {
        const line_h = self.lineHeight();
        const vh = self.viewportHeightPx();
        if (line_h <= 0 or vh <= 0) return 1;
        return @max(1, @as(usize, @intFromFloat(@floor(vh / line_h))));
    }

    // ---- wrap ---------------------------------------------------------

    /// Push the tab's wrap setting into its Layout. Any change to the
    /// wrap width invalidates the layout cache AND the row estimate,
    /// since both are keyed on it.
    pub fn applyWrapWidth(self: *EditorView, tab: *ETab) void {
        const want: ?f32 = if (!tab.wrap) null else blk: {
            const atlas = self.atlas orelse break :blk null;
            const total = self.viewportWidthPx();
            if (total <= 0) break :blk null;
            _ = atlas;
            const gutter = self.gutterWidthOf(tab);
            // The right margin keeps the last glyph off the scrollbar.
            break :blk @max(40.0, total - gutter - 8 - 8);
        };
        const same = if (want) |w|
            tab.layout.wrap_width != null and @abs(tab.layout.wrap_width.? - w) < 0.5
        else
            tab.layout.wrap_width == null;
        if (same) return;
        // The rows are cut anew: stay with the words at the top, not with
        // the number of their row.
        const top: ?usize = if (self.atlas == null or tab.anchor.row == 0) null else blk: {
            const ll = tab.layout.line(tab.doc, @min(tab.anchor.line, tab.doc.rope.lineCount() - 1)) catch break :blk null;
            break :blk Layout.xToByte(ll, tab.anchor.row, 0);
        };
        tab.layout.setWrapWidth(want);
        tab.rows_lines = 0;
        if (tab.wrap) tab.scroll_x = 0;
        if (top) |byte| {
            if (tab.layout.line(tab.doc, tab.anchor.line)) |ll| {
                tab.anchor.row = Layout.caretPos(ll, byte).row;
            } else |_| {}
        }
        self.queueRender();
    }

    /// Wrap `tab` or not by the setting and its language, unless somebody
    /// chose for it.
    fn syncWrap(self: *EditorView, tab: *ETab) void {
        if (tab.wrap_chosen) return;
        const want = switch (self.soft_wrap) {
            .prose => syntax.Lang.isProse(tab.file.language.lang),
            .always => true,
            .never => false,
        };
        if (want == tab.wrap) return;
        tab.wrap = want;
        self.applyWrapWidth(tab);
    }

    /// Toggle soft wrap for the active tab, keeping the caret in view.
    pub fn toggleWrap(self: *EditorView, tab: *ETab) void {
        tab.wrap = !tab.wrap;
        tab.wrap_chosen = true;
        if (!tab.wrap) tab.rows_lines = 0;
        self.applyWrapWidth(tab);
        self.ensureCaretVisible(tab);
        self.updateStatus();
        self.queueRender();
    }

    // ---- anchored scrolling -------------------------------------------

    /// Documents above this size start with one row per line instead of a
    /// guess from their length, which has to read them.
    const GUESS_ROWS_MAX: usize = 32 * 1024 * 1024;

    /// Rebuild the row estimate when the document or the wrap width
    /// moved under it. O(n), and nothing at all with wrap off; an edit goes
    /// through `ETab.moveLines` instead.
    fn ensureRows(self: *EditorView, tab: *ETab) void {
        const n = tab.doc.rope.lineCount();
        const ww = tab.layout.wrap_width orelse 0;
        // Folds need the index even with wrap off: a hidden line weighs
        // zero rows, which is how the scrollbar and every row<->anchor
        // conversion stay fold-correct (render/editor_viewport.zig).
        const want_enabled = tab.layout.wrap_width != null or !tab.folds.isEmpty();
        const fits = tab.rows_lines == n and tab.rows.enabled == want_enabled and
            @abs(tab.rows_wrap_width - ww) < 0.5;
        if (fits and tab.rows_folds == tab.folds_epoch) return;
        if (!fits) {
            tab.rows.reset(want_enabled, n);
            tab.rows_lines = n;
            tab.rows_wrap_width = ww;
            if (ww > 0 and tab.doc.rope.len() <= GUESS_ROWS_MAX) {
                if (tab.layout.pxPerByte() orelse self.digitWidth()) |px| {
                    // Wrapping at words leaves half a word free on a row.
                    tab.rows.estimate(&tab.doc.rope, @max(8, ww / @max(px, 0.5) - 3));
                }
            }
        }
        tab.rows_folds = tab.folds_epoch;
        if (!fits or tab.rows.hidden_lines > 0 or !tab.folds.isEmpty()) tab.rows.hide(tab.folds.hidden.items);
    }

    fn digitWidth(self: *EditorView) ?f32 {
        const atlas = self.atlas orelse return null;
        const g = atlas.lookupOrLoad('0', false, false) catch return null;
        return g.advance;
    }

    /// Wrapped rows of `line`, laying it out only when wrap is on.
    fn rowsOfLine(self: *EditorView, tab: *ETab, line: usize) u32 {
        if (tab.layout.wrap_width == null or self.atlas == null) return 1;
        const ll = tab.layout.line(tab.doc, line) catch return tab.rows.rowsOf(line);
        const n: u32 = @intCast(ll.rows.len);
        tab.rows.note(line, n);
        return n;
    }

    /// Move the anchor by `dy` pixels, laying out ONLY the lines
    /// stepped over (wheel scrolling covers a handful; big jumps go
    /// through setAnchorRow instead).
    fn scrollByPx(self: *EditorView, tab: *ETab, dy: f32) void {
        self.ensureRows(tab);
        const line_h = self.lineHeight();
        if (line_h <= 0) return;
        const n_lines = tab.doc.rope.lineCount();
        var acc = tab.anchor.offset + dy;
        var line = tab.folds.nextVisible(@min(tab.anchor.line, n_lines -| 1));
        if (line >= n_lines) line = tab.folds.prevVisible(n_lines -| 1);
        var row: i64 = tab.anchor.row;
        while (acc >= line_h) {
            const rows = self.rowsOfLine(tab, line);
            if (row + 1 < rows) {
                row += 1;
            } else {
                const next = tab.folds.nextVisible(line + 1);
                if (next >= n_lines) break;
                line = next;
                row = 0;
            }
            acc -= line_h;
        }
        while (acc < 0) {
            if (row > 0) {
                row -= 1;
            } else if (line > 0) {
                const prev = tab.folds.prevVisible(line - 1);
                if (prev == line) {
                    acc = 0;
                    break;
                }
                line = prev;
                row = @as(i64, self.rowsOfLine(tab, line)) - 1;
            } else {
                acc = 0;
                break;
            }
            acc += line_h;
        }
        tab.anchor = .{ .line = line, .row = @intCast(@max(0, row)), .offset = @max(0, acc) };
        self.clampAnchor(tab, self.viewportHeightPx());
    }

    /// Jump to an ESTIMATED global row (scrollbar drag, Ctrl+End).
    fn setAnchorRow(self: *EditorView, tab: *ETab, row: usize) void {
        self.ensureRows(tab);
        tab.anchor = tab.rows.anchorAtRow(tab.doc.rope.lineCount(), row);
        self.clampAnchor(tab, self.viewportHeightPx());
    }

    /// Scroll so that `line` is the first one, part of a line included.
    pub fn showLineAtTop(self: *EditorView, line: f64) void {
        const tab = self.active orelse return;
        const last = tab.doc.rope.lineCount() -| 1;
        const at = std.math.clamp(line, 0, @as(f64, @floatFromInt(last)));
        const whole: usize = @intFromFloat(@floor(at));
        const rows = self.rowsOfLine(tab, whole);
        const row: u32 = @intFromFloat((at - @floor(at)) * @as(f64, @floatFromInt(rows)));
        tab.anchor = .{ .line = whole, .row = @min(row, rows -| 1) };
        self.clampAnchor(tab, self.viewportHeightPx());
        self.queueRender();
    }

    /// Never scroll past the last row (keeping one screen minus a row
    /// of content visible), nor above the top.
    pub fn clampAnchor(self: *EditorView, tab: *ETab, view_h: f32) void {
        self.ensureRows(tab);
        const n_lines = tab.doc.rope.lineCount();
        if (n_lines == 0) {
            tab.anchor = .{};
            return;
        }
        if (tab.anchor.line >= n_lines) tab.anchor = .{ .line = n_lines - 1, .row = 0 };
        // The rows below are measured, not guessed, so only look when few
        // enough lines are left to be laid out.
        const line_h = self.lineHeight();
        const vis: usize = if (line_h > 0 and view_h > 0)
            @max(1, @as(usize, @intFromFloat(@floor(view_h / line_h))))
        else
            1;
        const last = tab.folds.prevVisible(n_lines - 1);
        var left = vis;
        var at = tab.anchor.line;
        while (at < last and left > 0) : (left -= 1) at = tab.folds.nextVisible(at + 1);
        if (at >= last) {
            const end = VisualPos{ .line = last, .row = self.rowsOfLine(tab, last) - 1 };
            const lowest = self.stepVisualRow(tab, end, -@as(isize, @intCast(@max(1, vis -| 1) - 1))) orelse VisualPos{ .line = 0, .row = 0 };
            if (lowest.before(.{ .line = tab.anchor.line, .row = tab.anchor.row }))
                tab.anchor = .{ .line = lowest.line, .row = lowest.row };
        }
        const max_x = @max(0.0, tab.max_width - self.textWidthPx(tab, self.viewportWidthPx()));
        tab.scroll_x = std.math.clamp(tab.scroll_x, 0, if (tab.wrap) 0 else max_x);
    }

    /// Widget-space (logical) coordinates → document byte offset. Walks
    /// forward from the anchor, so it costs O(viewport) like the frame.
    fn hitTest(self: *EditorView, tab: *ETab, lx: f64, ly: f64) usize {
        const atlas = self.atlas orelse return 0;
        const scale: f32 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        const x: f32 = @as(f32, @floatCast(lx)) * scale;
        const y: f32 = @as(f32, @floatCast(ly)) * scale;
        const line_h = self.lineHeight();
        const n_lines = tab.doc.rope.lineCount();
        if (n_lines == 0) return 0;
        _ = atlas;
        _ = line_h;
        const gutter = self.gutterWidthOf(tab);
        const text_x0 = gutter + 8 - tab.scroll_x;
        const hit = self.locateY(tab, y) orelse return 0;
        const ll = tab.layout.line(tab.doc, hit.line) catch
            return tab.doc.rope.lineToOffset(hit.line);
        return ll.byte_start + Layout.xToByte(ll, hit.row, x - text_x0);
    }

    /// Device-pixel y -> (visible line, wrapped row within it). Walks
    /// forward from the anchor, SKIPPING folded lines exactly the way
    /// the render pass does, so a click lands on what was drawn.
    fn locateY(self: *EditorView, tab: *ETab, y: f32) ?struct { line: usize, row: u32 } {
        const n_lines = tab.doc.rope.lineCount();
        if (n_lines == 0) return null;
        const line_h = self.lineHeight();
        if (line_h <= 0) return null;
        var li = tab.folds.nextVisible(@min(tab.anchor.line, n_lines - 1));
        if (li >= n_lines) li = tab.folds.prevVisible(n_lines - 1);
        var top: f32 = -tab.anchor.offset - @as(f32, @floatFromInt(tab.anchor.row)) * line_h;
        while (true) {
            const ll = tab.layout.line(tab.doc, li) catch return .{ .line = li, .row = 0 };
            const bottom = top + @as(f32, @floatFromInt(ll.rows.len)) * line_h;
            const next = tab.folds.nextVisible(li + 1);
            if (y < bottom or next >= n_lines) {
                var row: u32 = 0;
                if (y > top) {
                    const r: usize = @intFromFloat(@floor((y - top) / line_h));
                    row = @intCast(@min(r, ll.rows.len - 1));
                }
                return .{ .line = li, .row = row };
            }
            top = bottom;
            li = next;
        }
    }

    /// Visual row of the primary caret within its line, plus its x.
    fn caretVisual(self: *EditorView, tab: *ETab, offset: usize) struct { line: usize, row: u32, x: f32 } {
        const lb = vm.lineBoundsAt(tab.doc, offset);
        if (self.atlas != null) {
            if (tab.layout.line(tab.doc, lb.line)) |ll| {
                tab.rows.note(lb.line, @intCast(ll.rows.len));
                const cp = Layout.caretPos(ll, offset - lb.start);
                return .{ .line = lb.line, .row = cp.row, .x = cp.x };
            } else |_| {}
        }
        return .{ .line = lb.line, .row = 0, .x = 0 };
    }

    /// Scroll so the primary caret is on screen, vertically AND
    /// horizontally. Called after every cursor change.
    pub fn ensureCaretVisible(self: *EditorView, tab: *ETab) void {
        if (self.widgets_dead) return;
        const view_h = self.viewportHeightPx();
        if (view_h <= 0) return;
        self.ensureRows(tab);
        const cv = self.caretVisual(tab, tab.sels.primary().head);
        // Counted in rows really laid out: a guess that is off by a few
        // leaves the caret below the edge.
        const caret = VisualPos{ .line = cv.line, .row = cv.row };
        const top = VisualPos{ .line = tab.anchor.line, .row = tab.anchor.row };
        if (caret.before(top) or (std.meta.eql(caret, top) and tab.anchor.offset > 0)) {
            tab.anchor = .{ .line = caret.line, .row = caret.row };
        } else {
            const up: isize = @intCast(self.viewportRows() - 1);
            const lowest = self.stepVisualRow(tab, caret, -up) orelse VisualPos{ .line = 0, .row = 0 };
            if (top.before(lowest)) tab.anchor = .{ .line = lowest.line, .row = lowest.row };
        }
        // Horizontal (wrap off only — wrapped text never overflows).
        if (!tab.wrap) {
            const text_w = self.textWidthPx(tab, self.viewportWidthPx());
            if (cv.x < tab.scroll_x) tab.scroll_x = @max(0, cv.x - 24);
            if (cv.x > tab.scroll_x + text_w - 8) tab.scroll_x = cv.x - text_w + 24;
            tab.max_width = @max(tab.max_width, cv.x + 40);
            if (tab.scroll_x < 0) tab.scroll_x = 0;
        } else {
            tab.scroll_x = 0;
        }
        self.setImCursorLocation(tab, cv);
    }

    /// Where the IME should put its candidate window.
    fn setImCursorLocation(self: *EditorView, tab: *ETab, cv: anytype) void {
        const im = self.im orelse return;
        if (self.atlas == null) return;
        const scale: f32 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        if (scale <= 0) return;
        self.ensureRows(tab);
        const line_h = self.lineHeight();
        const rel_row: f32 = @floatFromInt(
            (tab.rows.rowsBefore(cv.line) + cv.row) -| viewport_mod.anchorRow(&tab.rows, tab.anchor),
        );
        // Debounced inside ImHost against the last rectangle sent —
        // this runs from every caret move, and the call can be a D-Bus
        // round trip to ibus/fcitx.
        im.setCursorLocation(.{
            .x = @intFromFloat((self.pass.text_origin_x + cv.x) / scale),
            .y = @intFromFloat((rel_row * line_h - tab.anchor.offset) / scale),
            .width = 1,
            .height = @intFromFloat(line_h / scale),
        });
    }

    // ---- scrollbars ---------------------------------------------------

    /// Compute the scrollbar geometry for the frame being rendered and
    /// queue it for application OUTSIDE the frame.
    ///
    /// The caller is the GtkGLArea ::render handler, i.e. we are inside
    /// GTK's snapshot pass. Touching the adjustments there is illegal:
    /// `gtk_adjustment_configure` makes GtkRange invalidate its slider's
    /// allocation, and the same snapshot then walks into a slider gizmo
    /// that has no allocation any more ("Trying to snapshot GtkGizmo
    /// without a current allocation" — and a frame of missing
    /// scrollbar). Same reason the horizontal scrollbar's `set_visible`
    /// was already change-guarded; the adjustments need the same care,
    /// which they can only get by moving off the render pass entirely.
    fn syncScrollbars(self: *EditorView, tab: *ETab, view_w: f32, view_h: f32) void {
        if (self.widgets_dead) return;
        const line_h = self.lineHeight();
        if (line_h <= 0) return;
        const n_lines = tab.doc.rope.lineCount();
        const total: f64 = @floatFromInt(tab.rows.totalRows(n_lines));
        const page: f64 = @max(1.0, @as(f64, view_h / line_h));
        const value: f64 = @floatFromInt(viewport_mod.anchorRow(&tab.rows, tab.anchor));
        // Horizontal: only meaningful with wrap off.
        const text_w: f64 = self.textWidthPx(tab, view_w);
        const hupper: f64 = @max(@as(f64, tab.max_width + 40), text_w);
        const geom: ScrollGeom = .{
            .v_value = value,
            .v_upper = @max(total, page),
            .v_page = page,
            .h_value = tab.scroll_x,
            .h_upper = hupper,
            .h_page = text_w,
            .want_h = !tab.wrap and hupper > text_w + 1,
        };
        if (self.sb_applied) |old| {
            if (std.meta.eql(old, geom)) return;
        }
        self.sb_pending = geom;
        if (self.sb_source == 0)
            self.sb_source = c.g_idle_add(@ptrCast(&applyScrollbars), @ptrCast(self));
    }

    fn applyScrollbars(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorView, user);
        self.sb_source = 0;
        const geom = self.sb_pending orelse return 0;
        self.sb_pending = null;
        if (self.widgets_dead) return 0;
        self.sb_guard = true;
        c.gtk_adjustment_configure(self.vadj, geom.v_value, 0, geom.v_upper, 1, @max(1.0, geom.v_page - 1), geom.v_page);
        c.gtk_adjustment_configure(self.hadj, geom.h_value, 0, geom.h_upper, 20, geom.h_page * 0.9, geom.h_page);
        self.sb_guard = false;
        if ((c.gtk_widget_get_visible(self.hscroll) != 0) != geom.want_h)
            c.gtk_widget_set_visible(self.hscroll, if (geom.want_h) 1 else 0);
        self.sb_applied = geom;
        if (self.on_scrolled) |cb| cb(self.changed_ctx orelse undefined);
        return 0;
    }

    /// Drop the queued scrollbar update, and the queued look at more
    /// words: both carry a raw *EditorView.
    fn stopScrollbarSync(self: *EditorView) void {
        editorspell.stop(self);
        if (self.sb_source != 0) {
            _ = c.g_source_remove(self.sb_source);
            self.sb_source = 0;
        }
        self.sb_pending = null;
    }

    fn onVAdjChanged(adj: *c.GtkAdjustment, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        if (self.sb_guard or self.widgets_dead) return;
        const tab = self.active orelse return;
        const v = c.gtk_adjustment_get_value(adj);
        const row: usize = if (v <= 0) 0 else @intFromFloat(v);
        self.setAnchorRow(tab, row);
        self.queueRender();
    }

    fn onHAdjChanged(adj: *c.GtkAdjustment, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        if (self.sb_guard or self.widgets_dead) return;
        const tab = self.active orelse return;
        if (tab.wrap) return;
        tab.scroll_x = @floatCast(@max(0.0, c.gtk_adjustment_get_value(adj)));
        self.queueRender();
    }

    // ---- caret blink ---------------------------------------------------

    /// The caret blinks this often after the last thing the user did and
    /// then stays lit, as in GTK's own text fields: a window left alone
    /// repaints nothing.
    const BLINKS: u32 = 18;

    /// g_timeout, NOT a frame-clock tick: a tick callback on a
    /// GtkGLArea leaks under Wayland (TerminalSurface.blink_timer, same reason).
    fn startBlink(self: *EditorView) void {
        self.blinks_left = BLINKS;
        if (self.blink_timer != 0 or !self.focused) return;
        self.blink_timer = c.g_timeout_add(530, @ptrCast(&onBlinkTimer), @ptrCast(self));
    }

    fn stopBlink(self: *EditorView) void {
        if (self.blink_timer == 0) return;
        _ = c.g_source_remove(self.blink_timer);
        self.blink_timer = 0;
    }

    fn onBlinkTimer(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorView, user);
        if (self.widgets_dead) {
            self.blink_timer = 0;
            return 0;
        }
        // One interval of solid caret after each keystroke, then blink
        // resumes — the "stop while typing" behaviour.
        if (self.typing_hold) {
            self.typing_hold = false;
            self.caret_on = true;
        } else {
            self.caret_on = !self.caret_on;
            self.blinks_left -|= 1;
            if (self.blinks_left == 0 and self.caret_on) {
                self.blink_timer = 0;
                self.queueRender();
                return 0;
            }
        }
        self.queueRender();
        return 1;
    }

    /// Called from every edit/movement: hold the caret solid.
    fn noteActivity(self: *EditorView) void {
        self.typing_hold = true;
        self.caret_on = true;
        self.startBlink();
    }

    // ---- IME preedit ----------------------------------------------------

    fn clearPreedit(self: *EditorView) void {
        if (self.preedit_layout) |*l| {
            l.deinit();
            self.preedit_layout = null;
        }
        if (self.preedit_doc) |*d| {
            d.deinit();
            self.preedit_doc = null;
        }
        self.preedit_cursor = 0;
    }

    fn preeditLine(self: *EditorView) ?*const layout_mod.LaidLine {
        if (self.atlas == null) return null;
        const doc = &(self.preedit_doc orelse return null);
        if (doc.rope.len() == 0) return null;
        const l = &(self.preedit_layout orelse return null);
        return l.line(doc, 0) catch null;
    }

    /// Rebuild the throwaway preedit document from the IM text.
    /// `cursor_chars` is GTK's character offset; the pass wants bytes.
    fn setPreedit(self: *EditorView, span: []const u8, cursor_chars: usize) void {
        self.clearPreedit();
        // Speech-only channel: the composing string is ANNOUNCED, never
        // routed into the document. The accessible text stays
        // byte-for-byte the committed rope, so no accessible offset
        // ever covers uncommitted composition; the commit announces
        // itself through the ordinary text-changed events.
        self.a11y_src.setPreedit(span);
        if (span.len == 0) return;
        var doc = Document.initFromBytes(self.allocator, span) catch return;
        self.preedit_doc = doc;
        doc = undefined;
        self.preedit_layout = Layout.init(self.allocator, &self.book);
        self.preedit_layout.?.tab_cols = if (self.active) |t| t.file.language.indent.tab_width else self.tab_width orelse indentation.DEFAULT_WIDTH;
        var byte: usize = 0;
        var seen: usize = 0;
        while (byte < span.len and seen < cursor_chars) : (seen += 1) {
            byte += std.unicode.utf8ByteSequenceLength(span[byte]) catch 1;
        }
        self.preedit_cursor = @min(byte, span.len);
        self.noteActivity();
    }

    fn onPreedit(user: ?*anyopaque, text: []const u8, cursor_chars: usize) void {
        const self = cast.userData(EditorView, user);
        self.setPreedit(text, cursor_chars);
        if (self.active) |tab| self.ensureCaretVisible(tab);
        self.queueRender();
    }

    fn onPreeditEndCb(user: ?*anyopaque) void {
        const self = cast.userData(EditorView, user);
        // Composition ended (committed or cancelled): drop a pending
        // announcement so a composition the user abandoned is not read
        // out after the fact.
        self.a11y_src.clearPreedit();
        self.clearPreedit();
        self.queueRender();
    }

    /// AdwTabView's Ctrl+Home / Ctrl+End shortcuts are MANAGED scope,
    /// i.e. handled by the window in the capture phase — they beat any
    /// controller on the focused widget, so without this the editor's
    /// document-edge keys silently switched window tabs instead. Lift
    /// them only while the canvas has focus; the terminal and browser
    /// keep them untouched.
    fn suppressTabViewEdgeKeys(self: *EditorView, suppress: bool) void {
        const win = self.ownerWindow() orelse return;
        const edge: c.AdwTabViewShortcuts = @intCast(
            c.ADW_TAB_VIEW_SHORTCUT_CONTROL_HOME | c.ADW_TAB_VIEW_SHORTCUT_CONTROL_END,
        );
        const cur = c.adw_tab_view_get_shortcuts(win.tab_view);
        const next: c.AdwTabViewShortcuts = if (suppress) cur & ~edge else cur | edge;
        if (next != cur) c.adw_tab_view_set_shortcuts(win.tab_view, next);
    }

    fn onFocusEnter(_: *c.GtkEventControllerFocus, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        if (self.im) |im| im.focusIn();
        self.suppressTabViewEdgeKeys(true);
        self.focused = true;
        if (self.active) |tab| tab.last_used = nextUse();
        // Coming back to the editor is exactly when a stale buffer
        // starts to matter (this also covers the toplevel regaining
        // activation: GTK drops widget focus while the window is not
        // active).
        self.checkDisk();
        if (self.on_focus) |cb| cb(self.changed_ctx orelse undefined, self);
        if (self.active) |tab| if (!self.walk.on()) {
            tab.last_used = nextUse();
        };
        self.noteActivity();
        self.queueRender();
    }

    fn onFocusLeave(_: *c.GtkEventControllerFocus, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        if (self.im) |im| im.focusOut();
        self.suppressTabViewEdgeKeys(false);
        self.clearPreedit();
        self.focused = false;
        self.stopBlink();
        self.caret_on = true;
        self.queueRender();
    }

    /// Post-edit bookkeeping shared by every path that mutates the
    /// document: the layout cache and the row estimate are both keyed
    /// on the document, and open find results go stale.
    /// (The Layout cache and the row estimate self-heal: the former is
    /// keyed on `doc.revision`, the latter on the line count plus the
    /// per-line `note` the renderer makes.)
    pub fn afterDocEdit(self: *EditorView, tab: *ETab) void {
        // The edit already replayed onto the syntax trees through the
        // document's observer (Document.EditObserver); this only picks
        // the moment to re-parse.
        self.scheduleParse(tab);
        // The fold anchors already mapped through the edit (ETab's
        // second document observer); this re-derives their regions from
        // the fresh tree.
        tab.sel_stack.clear();
        self.syncFolds(tab);
        if (self.find_open) editorfind.onEdited(self, tab);
        // The edit was already captured by the LSP document observer
        // (Document slot 2); this only arms the debounce that flushes
        // it, and lets an open completion list follow the caret.
        if (self.lsp) |m| {
            m.onEdited(tab);
            m.onCaretMoved();
        }
        // Crash recovery: the first edit that dirties a buffer opens its
        // journal slot on the next tick (editor/journal.zig).
        editorjournal.arm(self);
        editoroutline.onDocumentChanged(self, tab);
        self.refresh(tab);
        tab.file.tellOthers(tab);
    }

    /// Another half changed what `tab` shows too: the text, its name, whether it is saved. The carets and the place
    /// on screen went along already (`ETab.observeEdits`), and nothing here moves them.
    pub fn follow(self: *EditorView, tab: *ETab) void {
        if (self.widgets_dead) return;
        const front = tab == self.active;
        if (tab.followed != tab.doc.revision) {
            tab.followed = tab.doc.revision;
            self.scheduleParse(tab);
            self.syncFolds(tab);
            if (front and self.find_open) editorfind.onEdited(self, tab) else editorfind.forget(self, tab);
            if (self.lsp) |m| m.onEdited(tab);
            editorjournal.arm(self);
        }
        self.showName(tab);
        if (!front) return;
        editoroutline.onDocumentChanged(self, tab);
        self.clampAnchor(tab, self.viewportHeightPx());
        editorio.updateBanner(self);
        self.updateStatus();
        self.queueRender();
    }

    fn showName(self: *EditorView, tab: *ETab) void {
        if (tab.file.spec == null) tab.file.note.follow(tab);
        tab.handle.setTitle(tab.title());
        tab.handle.setDirty(tab.isDirty());
        if (tab == self.active) self.applyPaneFaceTitle();
    }

    // ---- shared post-edit refresh ------------------------------------

    /// Feed the pane's inner titlebar the active document's name
    /// (with a dirty marker) while the editor face is the one showing.
    fn applyPaneFaceTitle(self: *EditorView) void {
        const pane = self.pane orelse return;
        if (!pane.editorFaceVisible()) return;
        const tab = self.active orelse return;
        const name = tab.title();
        var buf: [300]u8 = undefined;
        const txt = if (tab.isDirty())
            std.fmt.bufPrint(&buf, "{s} *", .{name}) catch name
        else
            name;
        pane.setFaceTitle(txt);
    }

    pub fn refresh(self: *EditorView, tab: *ETab) void {
        if (self.widgets_dead) return;
        self.showName(tab);
        self.noteActivity();
        self.ensureCaretVisible(tab);
        self.updateStatus();
        self.queueRender();
    }

    /// `docview.Target` resolver for the AT-SPI document source: the
    /// ACTIVE tab's rope + selections. Null while a tab is still
    /// loading — its `doc` is an empty placeholder that would be
    /// announced as a wiped document.
    fn a11yTarget(ctx: *anyopaque) ?docview.Target {
        const self: *EditorView = @ptrCast(@alignCast(ctx));
        if (self.widgets_dead) return null;
        const tab = self.active orelse return null;
        if (tab.file.loading) return null;
        return .{ .doc = tab.doc, .sels = &tab.sels };
    }

    /// Keep the canvas's accessible label on the active document's file
    /// name (the reader announces "main.zig" on focus, not "Editor"),
    /// and tell the bridge the text/caret/selection may have moved.
    /// Coalesced and gated on an attached AT inside the bridge.
    fn a11yRefresh(self: *EditorView) void {
        if (self.widgets_dead) return;
        const name: []const u8 = if (self.active) |t| t.title() else "Editor";
        const n = @min(name.len, self.a11y_label.len - 1);
        if (!std.mem.eql(u8, self.a11y_label[0..n], name[0..n]) or self.a11y_label[n] != 0) {
            @memcpy(self.a11y_label[0..n], name[0..n]);
            self.a11y_label[n] = 0;
            a11y.setLabel(@ptrCast(self.area), @ptrCast(&self.a11y_label));
        }
        a11y.notifyChanged(@ptrCast(self.area));
    }

    pub fn updateStatus(self: *EditorView) void {
        if (self.widgets_dead) return;
        // Every caret move, edit, tab switch and dirty-flag change
        // funnels through here, so this is also where the screen
        // reader's view of the canvas is refreshed.
        self.a11yRefresh();
        // Every path that changes the caret, the active tab, the tab
        // set or a dirty flag funnels through here, so this is the one
        // place a standalone host has to watch to keep its window title
        // honest.
        if (self.on_changed) |cb| cb(self.changed_ctx orelse undefined);
        editorpath.update(self);
        const note = self.statusNote() orelse "";
        const shown = if (self.active) |t| (if (t.file.loading) null else t) else null;
        editorstatus.update(self, shown);
        const tab = self.active orelse return self.paintStatus("", "", note);
        var buf: [520:0]u8 = undefined;
        if (tab.file.loading) return self.paintStatus("Loading…", "Loading…", note);
        const lc = tab.doc.rope.offsetToLineCol(tab.sels.primary().head);
        const carets = tab.sels.count();
        const wrap_note: []const u8 = if (tab.wrap) "  —  Wrap" else "";
        // The diagnostic under the caret (or the document's error /
        // warning counts) rides the same line — the editor has no
        // second status surface to put it on.
        var lsp_buf: [480]u8 = undefined;
        const lsp_note: []const u8 = if (self.lsp) |m| m.statusSummary(tab, &lsp_buf) else "";
        // Project + gutter summary. Empty string for a loose file, so a
        // document with no project reads exactly as it always did.
        var proj_buf: [160]u8 = undefined;
        const proj_note = editorproj.statusFragment(self, tab, &proj_buf);
        var lang_buf: [96]u8 = undefined;
        const lang_note = editorlang.statusFragment(tab, &lang_buf);
        const txt = if (carets > 1)
            std.fmt.bufPrint(&buf, "Ln {d}, Col {d}  —  {d} carets{s}{s}{s}{s}", .{ lc.line + 1, editorstatus.columnOf(tab, lc.line), carets, lang_note, wrap_note, lsp_note, proj_note }) catch return
        else
            std.fmt.bufPrint(&buf, "Ln {d}, Col {d}{s}{s}{s}{s}", .{ lc.line + 1, editorstatus.columnOf(tab, lc.line), lang_note, wrap_note, lsp_note, proj_note }) catch return;
        var going_buf: [640]u8 = undefined;
        const going = std.fmt.bufPrint(&going_buf, "{s}{s}", .{ lsp_note, proj_note }) catch "";
        self.paintStatus(txt, std.mem.trimStart(u8, going, " \u{2014}"), note);
    }

    /// `all` is the whole line as text; the buttons say most of it, and
    /// the label shows `going` and the message that is still live. The
    /// message comes first: it is what was just asked for.
    fn paintStatus(self: *EditorView, all: []const u8, going: []const u8, note: []const u8) void {
        const sep: []const u8 = if (all.len > 0 and note.len > 0) "  —  " else "";
        const text = std.fmt.bufPrintSentinel(&self.status_text, "{s}{s}{s}", .{ all, sep, note }, 0) catch "";
        self.status_text_len = text.len;
        var out: [1000:0]u8 = undefined;
        const between: []const u8 = if (going.len > 0 and note.len > 0) "  —  " else "";
        const shown = std.fmt.bufPrintSentinel(&out, "{s}{s}{s}", .{ note, between, going }, 0) catch return;
        c.gtk_label_set_text(self.status_label, shown.ptr);
        // After the text, which a label gives as its name by itself.
        a11y.setLabel(@ptrCast(@alignCast(self.status_label)), text.ptr);
    }

    /// Post a NUL-terminated message (the in-module spelling; the
    /// exported one is `setStatusText`).
    fn setStatus(self: *EditorView, text: [*:0]const u8) void {
        self.postStatus(std.mem.span(text));
    }

    // ---- sticky transient status --------------------------------------

    /// How long a posted message keeps re-appearing on the status line.
    ///
    /// Long enough to survive the burst of `updateStatus` calls that
    /// the action which produced it causes (a cross-file rename fires
    /// several within a few hundred ms) and to actually be read; short
    /// enough that it is not still sitting there next time the user
    /// looks at the line for the caret position.
    ///
    /// ONE duration for every message, errors included. The editor has
    /// no error/info channel distinction at any call site (they are all
    /// `setStatusText`), and inventing one would mean reclassifying
    /// forty LSP call sites on a guess about which sentences are
    /// "errors" — several of them ("Already formatted.", "No results.")
    /// are neither. A message that must not be missed does not belong
    /// on a dim one-line label at all; that is what the inline banners
    /// are for.
    pub const STATUS_NOTE_MS: i64 = 8_000;

    /// Post `text` to the status line for `STATUS_NOTE_MS`.
    ///
    /// A newer message REPLACES an older one unconditionally: each is
    /// the answer to the most recent thing the user asked for, and
    /// holding the previous answer on screen would be answering the
    /// wrong question.
    pub fn postStatus(self: *EditorView, text: []const u8) void {
        if (self.widgets_dead) return;
        const n = @min(text.len, self.note.len);
        @memcpy(self.note[0..n], text[0..n]);
        self.note_len = n;
        self.note_at_ms = clock.nowMs();
        self.armNoteExpiry();
        self.updateStatus();
    }

    /// Drop the posted message now. Escape on the canvas does this
    /// (without consuming the key).
    pub fn clearStatusNote(self: *EditorView) void {
        if (self.note_len == 0) return;
        self.note_len = 0;
        self.stopNoteExpiry();
        self.updateStatus();
    }

    /// The live message, or null once it has expired.
    fn statusNote(self: *EditorView) ?[]const u8 {
        if (self.note_len == 0) return null;
        if (clock.nowMs() -| self.note_at_ms > STATUS_NOTE_MS) {
            self.note_len = 0;
            return null;
        }
        return self.note[0..self.note_len];
    }

    fn armNoteExpiry(self: *EditorView) void {
        self.stopNoteExpiry();
        self.note_timer = c.g_timeout_add(
            @intCast(STATUS_NOTE_MS + 50),
            @ptrCast(&onNoteExpiry),
            @ptrCast(self),
        );
    }

    fn stopNoteExpiry(self: *EditorView) void {
        if (self.note_timer == 0) return;
        _ = c.g_source_remove(self.note_timer);
        self.note_timer = 0;
    }

    fn onNoteExpiry(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorView, user);
        self.note_timer = 0;
        if (self.widgets_dead) return 0;
        // statusNote() re-checks the clock, so a note re-posted since
        // this timer was armed simply keeps its own (later) deadline —
        // armNoteExpiry cancelled this source in that case anyway.
        self.updateStatus();
        return 0; // G_SOURCE_REMOVE
    }

    // ---- Save As / Open pickers ---------------------------------------

    pub fn saveTabAs(self: *EditorView, tab: *ETab) void {
        self.wake(tab);
        if (tab.file.io_gen != 0 or tab.file.loading) {
            self.setStatus("Wait for the current load or save to finish.");
            return;
        }
        const ctx = DlgCtx.create(self, tab) orelse {
            tab.close_after_save = false;
            return;
        };
        var name_buf: [256]u8 = undefined;
        const suggested: []const u8 = blk: {
            const t = tab.title();
            if (std.mem.eql(u8, t, "Untitled")) break :blk "untitled.txt";
            const n = @min(t.len, name_buf.len);
            @memcpy(name_buf[0..n], t[0..n]);
            break :blk name_buf[0..n];
        };
        const win: ?*c.GtkWindow = if (self.ownerWindow()) |w| @ptrCast(w.app_window) else null;
        _ = PickerWindow.open(self.allocator, win, .{
            .mode = .save_file,
            .title = "Save As",
            .suggested_name = suggested,
        }, &onSaveAsPicked, @ptrCast(ctx)) catch {
            ctx.destroy();
            tab.close_after_save = false;
            self.setStatus("Could not open the save dialog.");
        };
    }

    fn onSaveAsPicked(user: ?*anyopaque, result: ?fpicker.Result) void {
        const ctx = cast.userData(DlgCtx, user);
        defer ctx.destroy();
        const r = ctx.resolve() orelse return;
        const res = result orelse {
            r.tab.close_after_save = false;
            return;
        };
        if (res.specs.len == 0) {
            r.tab.close_after_save = false;
            return;
        }
        editorio.startSaveAs(r.view, r.tab, res.specs[0]);
    }

    const OpenCtx = struct {
        fence: *Fence,
    };

    pub fn openPicker(self: *EditorView) void {
        const ctx = std.heap.c_allocator.create(OpenCtx) catch return;
        self.fence.ref();
        ctx.* = .{ .fence = self.fence };
        const win: ?*c.GtkWindow = if (self.ownerWindow()) |w| @ptrCast(w.app_window) else null;
        _ = PickerWindow.open(self.allocator, win, .{
            .mode = .open_files,
            .title = "Open Files",
        }, &onOpenPicked, @ptrCast(ctx)) catch {
            ctx.fence.unref();
            std.heap.c_allocator.destroy(ctx);
            self.setStatus("Could not open the file dialog.");
        };
    }

    fn onOpenPicked(user: ?*anyopaque, result: ?fpicker.Result) void {
        const ctx = cast.userData(OpenCtx, user);
        defer {
            ctx.fence.unref();
            std.heap.c_allocator.destroy(ctx);
        }
        const view = ctx.fence.viewIfAlive() orelse return;
        const res = result orelse return;
        view.openSpecs(res.specs);
    }

    // ---- toolbar ------------------------------------------------------

    fn onOpenClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        self.openPicker();
    }

    fn onSaveClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        if (self.active) |tab| self.saveTab(tab);
    }

    fn onSaveAsClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        if (self.active) |tab| self.saveTabAs(tab);
    }

    /// Split into a second editor pane. The pane binding table owns
    /// what a split IS (it can differ per profile), so this forwards
    /// the action rather than reimplementing it.
    fn onSplitClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        const pane = self.pane orelse return;
        const ictx = pane.input_ctx orelse return;
        // splitFocused acts on the WINDOW's focused pane; a toolbar
        // click does not focus anything (the buttons are out of the
        // focus chain), so focus is pointed here first or the action
        // silently hits whichever pane last had it.
        _ = c.gtk_widget_grab_focus(@ptrCast(self.area));
        _ = input.runAction(ictx, .new_editor_split);
    }

    fn onTerminalClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        const pane = self.pane orelse return;
        pane.setEditorVisible(false);
    }

    fn onMenuClicked(btn: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        const win = self.ownerWindow() orelse return;
        editormenu.showMain(self, @ptrCast(@alignCast(btn)), @ptrCast(@alignCast(win.app_window)), .{
            .bindings = win.bindings.items,
            .open = &onPreferences,
            .ctx = user,
        });
    }

    fn onPreferences(_: ?*anyopaque, user: ?*anyopaque) callconv(.c) void {
        if (cast.userData(EditorView, user).ownerWindow()) |win| win.openPrefsAt(.editor);
    }

    // ---- editing entry points ----------------------------------------

    /// Keep `act` for `doAhead` while the text of `tab` is still being read. False: it can be done now.
    fn hold(self: *EditorView, tab: *ETab, act: typeahead.Act) bool {
        if (!tab.file.loading or !tab.doc.frozen) return false;
        tab.ahead.push(self.allocator, act);
        return true;
    }

    /// The text of `tab` is there, or never will be: do what was done to it meanwhile. `on` a recovered copy nothing
    /// is saved: nobody has seen yet what would go over the file.
    pub fn doAhead(self: *EditorView, tab: *ETab, on: enum { file, recovered }) void {
        var held = tab.ahead.take();
        defer held.deinit(self.allocator);
        if (tab.doc.frozen) return;
        for (held.acts.items) |act| switch (act) {
            .key => |k| _ = self.handleEditKey(tab, k.val, k.ctrl, k.shift),
            .typed => |text| self.typeText(tab, text),
            .pasted => |text| self.insertText(tab, text),
            .command => |cmd| if (on == .file or cmd != .save) self.runCommand(tab, cmd),
        };
    }

    fn insertText(self: *EditorView, tab: *ETab, text: []const u8) void {
        if (self.hold(tab, .{ .pasted = text })) return;
        vm.insertText(self.allocator, tab.doc, &tab.sels, text) catch return;
        tab.sels.forgetGoals();
        self.afterDocEdit(tab);
    }

    fn onImCommit(user: ?*anyopaque, text: []const u8) void {
        const self = cast.userData(EditorView, user);
        const tab = self.active orelse return;
        if (text.len == 0) return;
        // A symbol/results popup filters on typed characters instead of
        // inserting them; a completion popup lets them through so the
        // document keeps up with the prefix.
        if (self.lsp) |m| {
            if (m.handleText(text)) return;
        }
        self.typeText(tab, text);
    }

    fn typeText(self: *EditorView, tab: *ETab, text: []const u8) void {
        if (self.hold(tab, .{ .typed = text })) return;
        // Auto-close intercepts single typed brackets/quotes ONLY on
        // the IM commit path — paste, IPC inserts and multi-byte
        // commits go straight through.
        if (self.auto_close and text.len == 1) {
            const gate: ecmd.Gate = .{ .ctx = @ptrCast(tab), .is_code = &gateIsCode, .around = if (editormarkdown.isMarkdown(tab)) "*_" else "" };
            switch (ecmd.autoClose(self.allocator, tab.doc, &tab.sels, text[0], gate) catch .not_handled) {
                .not_handled => {},
                .typed_over => {
                    tab.sels.forgetGoals();
                    self.afterMove(tab);
                    return;
                },
                .inserted_pair, .surrounded => {
                    tab.sels.forgetGoals();
                    self.afterDocEdit(tab);
                    if (self.lsp) |m| m.maybeTrigger(text);
                    return;
                },
            }
        }
        self.insertText(tab, text);
        if (self.lsp) |m| m.maybeTrigger(text);
    }

    fn copySelection(self: *EditorView, tab: *ETab) void {
        const text = vm.selectedText(self.allocator, tab.doc, &tab.sels) catch return;
        defer self.allocator.free(text);
        if (text.len == 0) return;
        clipboard.copyText(self.allocator, @ptrCast(self.area), text);
    }

    fn cutSelection(self: *EditorView, tab: *ETab) void {
        var any = false;
        for (tab.sels.sels.items) |s| {
            if (!s.isCaret()) any = true;
        }
        if (!any) return;
        self.copySelection(tab);
        vm.insertText(self.allocator, tab.doc, &tab.sels, "") catch return;
        self.afterDocEdit(tab);
    }

    fn pasteClipboard(self: *EditorView) void {
        // The Fence ref is the liveness guard: taken here, dropped in
        // onPasteRead (which always runs, text or not).
        self.fence.ref();
        if (!clipboard.readText(self.allocator, @ptrCast(self.area), onPasteRead, @ptrCast(self.fence)))
            self.fence.unref();
    }

    fn onPasteRead(ctx: ?*anyopaque, text: ?[]const u8) void {
        const fence: *Fence = @ptrCast(@alignCast(ctx.?));
        defer fence.unref();
        const pasted = text orelse return;
        const view = fence.viewIfAlive() orelse return;
        const tab = view.active orelse return;
        view.insertText(tab, pasted);
    }

    const VisualPos = struct {
        line: usize,
        row: u32,

        fn before(a: VisualPos, b: VisualPos) bool {
            return a.line < b.line or (a.line == b.line and a.row < b.row);
        }
    };

    /// Step `delta` VISUAL rows from (line, row), crossing line
    /// boundaries. Null = fell off an end of the document.
    fn stepVisualRow(self: *EditorView, tab: *ETab, start: VisualPos, delta: isize) ?VisualPos {
        const n_lines = tab.doc.rope.lineCount();
        if (n_lines == 0) return null;
        var line = start.line;
        var row: i64 = start.row;
        var left = delta;
        // Folded lines are stepped OVER, never into: Down at the last
        // visible row of a folded header lands on the line after the
        // region, which is what makes arrow keys sane across a fold.
        while (left > 0) : (left -= 1) {
            const rows = self.rowsOfLine(tab, line);
            if (row + 1 < rows) {
                row += 1;
            } else {
                const next = tab.folds.nextVisible(line + 1);
                if (next >= n_lines) return null;
                line = next;
                row = 0;
            }
        }
        while (left < 0) : (left += 1) {
            if (row > 0) {
                row -= 1;
            } else if (line > 0) {
                const prev = tab.folds.prevVisible(line - 1);
                if (prev == line) return null;
                line = prev;
                row = @as(i64, self.rowsOfLine(tab, line)) - 1;
            } else return null;
        }
        return .{ .line = line, .row = @intCast(@max(0, row)) };
    }

    /// The screen rows of a tab, for `vm.moveVertical` and `vm.addCaretVertical`.
    const TabRows = struct {
        view: *EditorView,
        tab: *ETab,

        pub fn xOf(self: TabRows, offset: usize) f32 {
            return self.view.caretVisual(self.tab, offset).x;
        }

        pub fn step(self: TabRows, offset: usize, delta: isize, x: f32) ?usize {
            const from = self.view.caretVisual(self.tab, offset);
            const to = self.view.stepVisualRow(self.tab, .{ .line = from.line, .row = from.row }, delta) orelse return null;
            const ll = self.tab.layout.line(self.tab.doc, to.line) catch return self.tab.doc.rope.lineToOffset(to.line);
            return ll.byte_start + Layout.xToByte(ll, to.row, x);
        }
    };

    fn moveVertical(self: *EditorView, tab: *ETab, delta: isize, extend: bool) void {
        vm.moveVertical(tab.doc, &tab.sels, TabRows{ .view = self, .tab = tab }, delta, extend);
        self.noteActivity();
        self.ensureCaretVisible(tab);
        self.updateStatus();
        self.queueRender();
    }

    /// Home/End at the edges of the screen row, then of the line
    /// (`vm.edgeTarget`).
    fn moveRowEdge(self: *EditorView, tab: *ETab, to_end: bool, extend: bool) void {
        if (tab.layout.wrap_width == null or self.atlas == null) {
            vm.moveLineEdge(tab.doc, &tab.sels, to_end, extend);
            return;
        }
        for (tab.sels.sels.items) |*s| {
            const cv = self.caretVisual(tab, s.head);
            const ll = tab.layout.line(tab.doc, cv.line) catch continue;
            const span = Layout.rowSpan(ll, cv.row);
            const head = vm.edgeTarget(tab.doc, s.head, .{ .start = ll.byte_start + span.start, .end = ll.byte_start + span.end }, to_end);
            s.head = head;
            if (!extend) s.anchor = head;
        }
        tab.sels.normalize();
    }

    fn pageRows(self: *EditorView) isize {
        const line_h = self.lineHeight();
        const vh = self.viewportHeightPx();
        if (line_h <= 0 or vh <= 0) return 20;
        const rows: isize = @intFromFloat(@floor(vh / line_h));
        return @max(1, rows - 1);
    }

    fn onKeyPressed(
        _: *c.GtkEventControllerKey,
        keyval: c_uint,
        _: c_uint,
        state: c.GdkModifierType,
        user: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self: *EditorView = @ptrCast(@alignCast(user.?));
        const mods = state & input.SIGNIFICANT_MODS;
        const ctrl = (mods & c.GDK_CONTROL_MASK) != 0;
        const shift = (mods & c.GDK_SHIFT_MASK) != 0;
        const alt = (mods & c.GDK_ALT_MASK) != 0;
        if (isCtrlKey(keyval)) self.showPointer(true);

        // An open LSP popup owns the navigation keys first: Up/Down
        // move its selection, Enter/Tab accept, Escape dismisses.
        if (self.lsp) |m| {
            if (m.handleKey(keyval, ctrl)) return 1;
        }
        if (self.active) |tab| {
            // Every chord is a command (editor/commands.zig): defaults
            // overlaid with `editor_keybind.*`, resolved in syncConfig.
            if (self.matchEdBinding(keyval, c.gdk_keyval_to_lower(keyval), mods)) |cmd| {
                // In a terminal window Ctrl+Tab stays the window's own.
                if (self.pane == null or !(ecmd.isWindowKey(cmd) or ecmd.needsOwnWindow(cmd))) {
                    self.runCommand(tab, cmd);
                    return 1;
                }
            }
            if (!alt and self.handleEditKey(tab, keyval, ctrl, shift)) return 1;
            if (keyval == c.GDK_KEY_Menu or (keyval == c.GDK_KEY_F10 and mods == c.GDK_SHIFT_MASK)) {
                editormenu.showAtCaret(self);
                return 1;
            }
        }

        // Unclaimed chords fall back to the pane's binding table so
        // window-level actions keep working (browser template).
        const pane = self.pane orelse return 0;
        const ictx = pane.input_ctx orelse return 0;
        if (input.fallbackToPaneBindings(ictx, keyval, state)) |handled| return handled;
        return 0;
    }

    fn onKeyReleased(_: *c.GtkEventControllerKey, keyval: c_uint, _: c_uint, _: c.GdkModifierType, user: ?*anyopaque) callconv(.c) void {
        if (isCtrlKey(keyval)) cast.userData(EditorView, user).showPointer(false);
    }

    pub fn isCtrlKey(keyval: c_uint) bool {
        return keyval == c.GDK_KEY_Control_L or keyval == c.GDK_KEY_Control_R;
    }

    const Pointer = enum { arrow, text, pointer };

    /// A beam over the text, a hand over a link that a click would follow.
    fn showPointer(self: *EditorView, ctrl: bool) void {
        const tab = self.active orelse return;
        const scale: f64 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        const want: Pointer = if (self.atlas == null or self.mouse_x * scale < self.gutterWidthOf(tab))
            .arrow
        else if (ctrl and editormarkdown.hasLink(tab, self.hitTest(tab, self.mouse_x, self.mouse_y)))
            .pointer
        else
            .text;
        if (want == self.pointer) return;
        self.pointer = want;
        c.gtk_widget_set_cursor_from_name(@ptrCast(self.area), if (want == .arrow) null else @tagName(want).ptr);
    }

    /// The language-server commands. A command whose feature has no
    /// server behind it reports on the status line and is still
    /// CONSUMED: falling through to the pane's binding table would make
    /// F12 do something unrelated depending on whether zls happens to
    /// be installed.
    fn runLspCommand(self: *EditorView, cmd: ecmd.Command) void {
        const conf: *const Config = if (self.ownerWindow()) |win|
            &win.config
        else
            self.standalone_config orelse return;
        if (!conf.editor_lsp) {
            self.setStatus("Language servers are switched off (editor_lsp = false).");
            return;
        }
        if (self.lsp == null) {
            // Nothing has ever claimed a document here; create the
            // manager so the "no language server" report is honest
            // about the CURRENT tab rather than silently doing nothing.
            if (self.active) |tab| self.attachLsp(tab);
        }
        const m = self.lsp orelse {
            self.setStatus("No language server for this file.");
            return;
        };
        switch (cmd) {
            .trigger_completion => m.requestCompletion(.invoked),
            .signature_help => m.requestSignatureHelp(true, 1, 0),
            .show_hover => m.requestHover(),
            .code_actions => m.requestCodeActions(),
            .format_document => m.requestFormatting(),
            .rename_symbol => m.startRename(),
            .goto_definition => m.requestDefinition(.definition),
            .goto_declaration => m.requestDefinition(.declaration),
            .goto_type_definition => m.requestDefinition(.type_definition),
            .find_references => m.requestDefinition(.references),
            .workspace_symbols => m.requestWorkspaceSymbols(),
            .next_diagnostic => m.stepDiagnostic(true),
            .prev_diagnostic => m.stepDiagnostic(false),
            .diagnostic_related => m.showRelated(),
            else => unreachable,
        }
    }

    /// Movement + structural edit keys. @return true when consumed.
    /// The keys `handleEditKey` always takes, and that move or edit.
    fn isEditKey(keyval: c_uint, ctrl: bool) bool {
        return switch (keyval) {
            c.GDK_KEY_Left, c.GDK_KEY_KP_Left, c.GDK_KEY_Right, c.GDK_KEY_KP_Right => true,
            c.GDK_KEY_Home, c.GDK_KEY_KP_Home, c.GDK_KEY_End, c.GDK_KEY_KP_End => true,
            c.GDK_KEY_Page_Up, c.GDK_KEY_KP_Page_Up, c.GDK_KEY_Page_Down, c.GDK_KEY_KP_Page_Down => true,
            c.GDK_KEY_BackSpace, c.GDK_KEY_Delete, c.GDK_KEY_KP_Delete, c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => true,
            c.GDK_KEY_Up, c.GDK_KEY_KP_Up, c.GDK_KEY_Down, c.GDK_KEY_KP_Down, c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab => !ctrl,
            else => false,
        };
    }

    fn handleEditKey(self: *EditorView, tab: *ETab, keyval: c_uint, ctrl: bool, shift: bool) bool {
        if (isEditKey(keyval, ctrl) and self.hold(tab, .{ .key = .{ .val = keyval, .ctrl = ctrl, .shift = shift } })) return true;
        const a = self.allocator;
        switch (keyval) {
            c.GDK_KEY_Left, c.GDK_KEY_KP_Left => {
                vm.moveHorizontal(a, tab.doc, &tab.sels, -1, shift, ctrl);
                tab.sels.forgetGoals();
                self.afterMove(tab);
                return true;
            },
            c.GDK_KEY_Right, c.GDK_KEY_KP_Right => {
                vm.moveHorizontal(a, tab.doc, &tab.sels, 1, shift, ctrl);
                tab.sels.forgetGoals();
                self.afterMove(tab);
                return true;
            },
            c.GDK_KEY_Up, c.GDK_KEY_KP_Up => {
                if (ctrl) return false;
                self.moveVertical(tab, -1, shift);
                return true;
            },
            c.GDK_KEY_Down, c.GDK_KEY_KP_Down => {
                if (ctrl) return false;
                self.moveVertical(tab, 1, shift);
                return true;
            },
            c.GDK_KEY_Home, c.GDK_KEY_KP_Home => {
                if (ctrl) vm.moveDocEdge(tab.doc, &tab.sels, false, shift) else self.moveRowEdge(tab, false, shift);
                tab.sels.forgetGoals();
                self.afterMove(tab);
                return true;
            },
            c.GDK_KEY_End, c.GDK_KEY_KP_End => {
                if (ctrl) vm.moveDocEdge(tab.doc, &tab.sels, true, shift) else self.moveRowEdge(tab, true, shift);
                tab.sels.forgetGoals();
                self.afterMove(tab);
                return true;
            },
            c.GDK_KEY_Page_Up, c.GDK_KEY_KP_Page_Up => {
                self.moveVertical(tab, -self.pageRows(), shift);
                return true;
            },
            c.GDK_KEY_Page_Down, c.GDK_KEY_KP_Page_Down => {
                self.moveVertical(tab, self.pageRows(), shift);
                return true;
            },
            c.GDK_KEY_BackSpace => {
                if (!ctrl) {
                    // Pair delete, then indent-stop retreat; both are
                    // one transaction and decline cleanly.
                    if (self.auto_close and (ecmd.backspacePair(a, tab.doc, &tab.sels) catch false)) {
                        tab.sels.forgetGoals();
                        self.afterDocEdit(tab);
                        return true;
                    }
                    if (self.smart_backspace and
                        (ecmd.smartBackspace(a, tab.doc, &tab.sels, tab.file.language.indent.size) catch false))
                    {
                        tab.sels.forgetGoals();
                        self.afterDocEdit(tab);
                        return true;
                    }
                }
                vm.deleteBackward(a, tab.doc, &tab.sels, ctrl) catch {};
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
                return true;
            },
            c.GDK_KEY_Delete, c.GDK_KEY_KP_Delete => {
                vm.deleteForward(a, tab.doc, &tab.sels, ctrl) catch {};
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
                return true;
            },
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => {
                if (editormarkdown.enter(self, tab, shift)) return true;
                if (self.auto_indent) {
                    ecmd.newlineAutoIndent(a, tab.doc, &tab.sels, .{
                        .width = tab.file.language.indent.size,
                        .spaces = tab.file.language.indent.useSpaces(),
                        .auto_indent = true,
                    }) catch {};
                } else {
                    vm.insertNewlineIndent(a, tab.doc, &tab.sels) catch {};
                }
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
                return true;
            },
            c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab => {
                if (ctrl) return false;
                const back = shift or keyval == c.GDK_KEY_ISO_Left_Tab;
                if (editormarkdown.nest(self, tab, !back)) return true;
                if (back) {
                    ecmd.dedentLines(a, tab.doc, &tab.sels, editormarkdown.levelWidth(self, tab, false)) catch {};
                    self.afterDocEdit(tab);
                    return true;
                }
                // Tab with any real selection indents the covered
                // lines (the universal editor rule); a bare caret
                // inserts a tab stop.
                var any_range = false;
                for (tab.sels.sels.items) |s| {
                    if (!s.isCaret()) any_range = true;
                }
                if (any_range) {
                    ecmd.indentLines(a, tab.doc, &tab.sels, editormarkdown.levelWidth(self, tab, true), tab.file.language.indent.useSpaces()) catch {};
                } else {
                    vm.insertTabStop(a, tab.doc, &tab.sels, tab.file.language.indent.size, tab.file.language.indent.useSpaces()) catch {};
                }
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
                return true;
            },
            c.GDK_KEY_Escape => {
                if (self.find_open) {
                    editorfind.close(self);
                    return true;
                }
                // A posted status message is dismissible: Escape is
                // already "put this away" everywhere else in the face.
                // It does NOT consume the key — collapsing extra carets
                // is the more visible meaning and must still happen.
                self.clearStatusNote();
                if (tab.sels.count() <= 1) return false;
                vm.collapseToPrimary(&tab.sels);
                self.refresh(tab);
                return true;
            },
            else => return false,
        }
    }

    fn afterMove(self: *EditorView, tab: *ETab) void {
        if (self.lsp) |m| m.onCaretMoved();
        // A caret that walked into hidden text opens the fold; a caret
        // move that is not an expand/shrink drops the structural trail
        // (otherwise Shrink would replay a selection you have left).
        self.revealCaretLines(tab);
        if (!tab.structural_move) tab.sel_stack.clear();
        self.ensureCaretVisible(tab);
        editoroutline.onCaretMoved(self, tab);
        self.updateStatus();
        self.queueRender();
    }

    // ---- editor commands (editor/commands.zig) ------------------------

    /// The command a key event is bound to, if any (the find bar asks
    /// too, so its chords follow the same table).
    pub fn matchEdBinding(self: *EditorView, keyval: c_uint, lower: c_uint, mods: c_uint) ?ecmd.Command {
        return self.keys.match(keyval, lower, mods, if (self.active) |tab| editormarkdown.isMarkdown(tab) else false);
    }

    /// Dispatch one editor command (keybinding, palette or context
    /// menu). Every mutation is one transaction = one undo step.
    pub fn runCommand(self: *EditorView, tab: *ETab, cmd: ecmd.Command) void {
        if (ecmd.waitsForText(cmd) and self.hold(tab, .{ .command = cmd })) return;
        const a = self.allocator;
        switch (cmd) {
            .duplicate_line_up, .duplicate_line_down => {
                ecmd.duplicate(a, tab.doc, &tab.sels, cmd == .duplicate_line_down) catch return;
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
            },
            .move_line_up, .move_line_down => {
                ecmd.moveLines(a, tab.doc, &tab.sels, cmd == .move_line_down) catch return;
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
            },
            .join_lines => {
                ecmd.joinLines(a, tab.doc, &tab.sels) catch return;
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
            },
            .sort_lines => {
                var any = false;
                for (tab.sels.sels.items) |s| {
                    if (!s.isCaret()) any = true;
                }
                if (!any) {
                    self.setStatus("Select the lines to sort.");
                    return;
                }
                ecmd.sortLines(a, tab.doc, &tab.sels) catch return;
                self.afterDocEdit(tab);
            },
            .toggle_comment => {
                const tokens = switch (editorlang.commentTokens(tab)) {
                    .tokens => |t| t,
                    .none => |why| {
                        self.setStatus(why);
                        return;
                    },
                };
                _ = ecmd.toggleComment(a, tab.doc, &tab.sels, tokens) catch return;
                tab.sels.forgetGoals();
                self.afterDocEdit(tab);
            },
            .indent => {
                ecmd.indentLines(a, tab.doc, &tab.sels, editormarkdown.levelWidth(self, tab, true), tab.file.language.indent.useSpaces()) catch return;
                self.afterDocEdit(tab);
            },
            .dedent => {
                ecmd.dedentLines(a, tab.doc, &tab.sels, editormarkdown.levelWidth(self, tab, false)) catch return;
                self.afterDocEdit(tab);
            },
            .trim_trailing_ws => {
                ecmd.trimTrailingWhitespace(a, tab.doc, &tab.sels) catch return;
                self.afterDocEdit(tab);
            },
            .upper_case, .lower_case, .title_case => {
                const mode: ecmd.CaseMode = switch (cmd) {
                    .upper_case => .upper,
                    .lower_case => .lower,
                    else => .title,
                };
                ecmd.changeCase(a, tab.doc, &tab.sels, mode) catch return;
                self.afterDocEdit(tab);
            },
            .bold => editormarkdown.toggleMark(self, tab, .strong),
            .italic => editormarkdown.toggleMark(self, tab, .emphasis),
            .open_link => if (!editormarkdown.openLink(self, tab, tab.sels.primary().head)) self.setStatus("There is no link at the caret."),
            .goto_line => self.promptGotoLine(),
            .select_next_occurrence => {
                const found = ecmd.selectNextOccurrence(a, tab.doc, &tab.sels) catch false;
                self.afterMove(tab);
                if (!found) self.setStatus("No further occurrence.");
            },
            .skip_occurrence => {
                const found = ecmd.skipOccurrence(a, tab.doc, &tab.sels) catch false;
                self.afterMove(tab);
                if (!found) self.setStatus("No further occurrence.");
            },
            .select_all_occurrences => {
                const n = ecmd.selectAllOccurrences(a, tab.doc, &tab.sels) catch 0;
                self.afterMove(tab);
                if (n > 0) {
                    var buf: [48]u8 = undefined;
                    if (std.fmt.bufPrintSentinel(&buf, "{d} occurrence(s) selected.", .{n}, 0)) |z| {
                        self.setStatus(z.ptr);
                    } else |_| {}
                }
            },
            .add_caret_above, .add_caret_below => {
                vm.addCaretVertical(a, &tab.sels, TabRows{ .view = self, .tab = tab }, cmd == .add_caret_below) catch return;
                self.afterMove(tab);
            },
            .split_selection_lines => {
                ecmd.splitSelectionIntoLines(a, tab.doc, &tab.sels) catch return;
                self.afterMove(tab);
            },
            .select_all => {
                // Without a jump to the end, where the caret is now.
                vm.selectAll(tab.doc, &tab.sels);
                tab.sels.forgetGoals();
                self.updateStatus();
                self.queueRender();
            },
            .expand_selection => self.expandSelection(tab),
            .shrink_selection => self.shrinkSelection(tab),
            .goto_matching_bracket => self.gotoMatchingBracket(tab, false),
            .select_to_matching_bracket => self.gotoMatchingBracket(tab, true),
            .copy => self.copySelection(tab),
            .cut => self.cutSelection(tab),
            .paste => self.pasteClipboard(),
            .undo => {
                vm.undo(a, tab.doc, &tab.sels) catch {};
                self.afterDocEdit(tab);
            },
            .redo => {
                vm.redo(a, tab.doc, &tab.sels) catch {};
                self.afterDocEdit(tab);
            },
            .find => editorfind.open(self, false),
            .replace => editorfind.open(self, true),
            .project_search => editorproj.openSearch(self, false),
            .project_replace => editorproj.openSearch(self, true),
            .save => self.saveTab(tab),
            .save_as => self.saveTabAs(tab),
            .save_all => self.saveAll(),
            .open_file => self.openPicker(),
            .close_tab => self.requestCloseTab(tab),
            .split_right, .split_down, .move_to_other_half, .show_in_both_halves, .other_half, .close_half => {
                if (self.on_half) |cb| return cb(self.changed_ctx orelse return, self, cmd);
                if (cmd == .split_right) if (self.pane) |p| if (p.input_ctx) |ictx| {
                    _ = input.runAction(ictx, .new_editor_split);
                };
            },
            .last_used_tab, .last_used_tab_back, .next_tab, .prev_tab, .move_tab_left, .move_tab_right, .list_tabs, .reopen_tab => _ = editortabs.run(self, cmd),
            .fold => self.foldAtCaret(tab),
            .unfold => self.unfoldAtCaret(tab),
            .fold_all => self.foldAll(tab),
            .unfold_all => self.unfoldAll(tab),
            .toggle_wrap => self.toggleWrap(tab),
            .toggle_outline => editoroutline.toggle(self),
            .toggle_minimap => editorminimap.toggle(self),
            .toggle_spelling => editorspell.toggle(self),
            .toggle_path_bar => editorpath.toggle(self),
            .set_language, .encoding_utf8, .encoding_utf16le, .encoding_utf16be, .line_ends_lf, .line_ends_crlf => editorstatus.run(self, tab, cmd),
            .quick_open => editorquick.open(self),
            .next_hunk => editorproj.stepHunk(self, true),
            .prev_hunk => editorproj.stepHunk(self, false),
            .trigger_completion,
            .signature_help,
            .show_hover,
            .code_actions,
            .format_document,
            .rename_symbol,
            .goto_definition,
            .goto_declaration,
            .goto_type_definition,
            .find_references,
            .workspace_symbols,
            .next_diagnostic,
            .prev_diagnostic,
            .diagnostic_related,
            => self.runLspCommand(cmd),
            .indent_use_tabs, .indent_use_spaces, .indent_width_2, .indent_width_4, .indent_width_8, .indent_auto => editorlang.runIndentCommand(self, tab, cmd),
        }
    }

    /// Save every modified document that has a file; an Untitled one
    /// needs a name first and is only counted.
    pub fn saveAll(self: *EditorView) void {
        var saved: usize = 0;
        var untitled: usize = 0;
        for (self.tabs.items) |t| {
            if (!t.isDirty() and !t.waits()) continue;
            if (t.file.spec == null) {
                untitled += 1;
                continue;
            }
            self.saveTab(t);
            saved += 1;
        }
        var buf: [96:0]u8 = undefined;
        const msg = if (untitled > 0)
            std.fmt.bufPrintSentinel(&buf, "Saving {d} document(s); {d} untitled need Save As.", .{ saved, untitled }, 0) catch "Saving."
        else
            std.fmt.bufPrintSentinel(&buf, "Saving {d} document(s).", .{saved}, 0) catch "Saving.";
        self.setStatus(msg.ptr);
    }

    /// Syntax gate for quote auto-close: an offset whose token is a
    /// string or comment is content, not code. Without a current tree
    /// the language's lexical rules answer (plain text gates nothing).
    fn gateIsCode(ctx: ?*anyopaque, offset: usize) bool {
        const tab = cast.userData(ETab, ctx);
        const hl = tab.file.hl orelse return tab.file.language.isCodeAt(tab.doc, offset);
        if (hl.isStale(tab.doc)) return tab.file.language.isCodeAt(tab.doc, offset);
        const kind = hl.kindAt(tab.doc, offset) catch return true;
        return switch (kind) {
            .string, .comment, .escape => false,
            else => true,
        };
    }

    fn promptGotoLine(self: *EditorView) void {
        if (self.widgets_dead) return;
        const tab = self.active orelse return;
        const ctx = DlgCtx.create(self, tab) orelse return;
        const entry = c.gtk_entry_new();
        // AdwAlertDialog does not run Enter through the default-widget
        // machinery, so the entry's own activate is the Enter path;
        // the "Go" button is the response path. Both share
        // applyGotoText; the fenced ctx carries its own free.
        const ectx = DlgCtx.create(self, tab) orelse {
            ctx.destroy();
            return;
        };
        _ = c.g_signal_connect_data(entry, "activate", @ptrCast(&onGotoLineActivate), @ptrCast(ectx), @ptrCast(&freeDlgCtx), c.G_CONNECT_DEFAULT);
        self.goto_entry = entry;
        if (confirm.present(self.dialogParent(), .{
            .heading = "Go to line",
            .body = "Line, or line:column",
            .responses = &.{
                .{ .id = "cancel", .label = "Cancel", .is_close = true },
                .{ .id = "go", .label = "Go", .appearance = .suggested, .is_default = true },
            },
            .extra_child = entry,
            // Without this the dialog maps with nothing focused and
            // typed digits vanish into the modal barrier.
            .focus = entry,
        }, .{ .allocator = self.allocator, .cb = &onGotoLineResponse, .ctx = @ptrCast(ctx) }) == null) {
            self.goto_entry = null;
            // Nothing adopted the floating entry (which owns `ectx`).
            _ = c.g_object_ref_sink(@ptrCast(entry));
            c.g_object_unref(@ptrCast(entry));
            ctx.destroy();
        }
    }

    fn freeDlgCtx(user: ?*anyopaque) callconv(.c) void {
        if (user) |u| {
            const ctx: *DlgCtx = @ptrCast(@alignCast(u));
            ctx.destroy();
        }
    }

    /// Parse "line" or "line:col" (1-based) and jump.
    fn applyGotoText(view: *EditorView, tab: *ETab, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t");
        if (trimmed.len == 0) return;
        var line_part = trimmed;
        var col: usize = 1;
        if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
            line_part = trimmed[0..colon];
            col = std.fmt.parseInt(usize, trimmed[colon + 1 ..], 10) catch 1;
        }
        const line = std.fmt.parseInt(usize, line_part, 10) catch return;
        // Typed as the status line counts: in characters.
        const rope = &tab.doc.rope;
        const start = rope.lineToOffset(@min(line -| 1, rope.lineCount() - 1));
        const at = rope.charToOffset(rope.charsBefore(start) +| (col -| 1));
        view.gotoLineCol(tab, @max(1, line), at - start + 1);
        _ = c.gtk_widget_grab_focus(@ptrCast(view.area));
    }

    fn onGotoLineActivate(entry: *c.GtkEntry, user: ?*anyopaque) callconv(.c) void {
        const ctx = cast.userData(DlgCtx, user);
        const r = ctx.resolve() orelse return;
        const raw = c.gtk_editable_get_text(@ptrCast(entry));
        if (raw != null) {
            applyGotoText(r.view, r.tab, std.mem.span(@as([*:0]const u8, @ptrCast(raw))));
        }
        r.view.goto_entry = null;
        if (c.gtk_widget_get_ancestor(@ptrCast(entry), c.adw_dialog_get_type())) |dlg| {
            c.adw_dialog_force_close(@ptrCast(@alignCast(dlg)));
        }
    }

    fn onGotoLineResponse(user: ?*anyopaque, resp: []const u8) void {
        const ctx: *DlgCtx = @ptrCast(@alignCast(user.?));
        defer ctx.destroy();
        const r = ctx.resolve() orelse return;
        const entry = r.view.goto_entry;
        r.view.goto_entry = null;
        if (!std.mem.eql(u8, resp, "go")) return;
        const e = entry orelse return;
        const raw = c.gtk_editable_get_text(@ptrCast(e));
        if (raw == null) return;
        applyGotoText(r.view, r.tab, std.mem.span(@as([*:0]const u8, @ptrCast(raw))));
    }

    // ---- context menu (ui/editormenu.zig) -----------------------------

    /// Per-popup state for the context menu: place the caret when the
    /// click lands outside every selection, then enable/disable rows
    /// that cannot act. Returning false suppresses the menu. `click` is
    /// null for a menu asked for by key, which is about the caret.
    pub fn menuPrePopup(self: *EditorView, group: *c.GSimpleActionGroup, click: ?[2]f64) bool {
        if (self.widgets_dead) return false;
        const tab = self.active orelse return false;
        _ = c.gtk_widget_grab_focus(@ptrCast(self.area));
        const pos = if (click) |at| self.hitTest(tab, at[0], at[1]) else tab.sels.primary().head;
        var inside = click == null;
        for (tab.sels.sels.items) |s| {
            if (!s.isCaret() and pos >= s.start() and pos <= s.end()) inside = true;
        }
        if (!inside) {
            tab.sels.keepPrimaryOnly();
            tab.sels.sels.items[0] = Selection.caret(pos);
            tab.sels.forgetGoals();
            self.afterMove(tab);
        }
        var has_selection = false;
        for (tab.sels.sels.items) |s| {
            if (!s.isCaret()) has_selection = true;
        }
        const lsp_on = tab.lsp != null and self.lsp != null;
        const has_comment = tab.file.language.commentTokens() != null;
        setActionEnabled(group, "cut", has_selection);
        setActionEnabled(group, "copy", has_selection);
        setActionEnabled(group, "sort", has_selection);
        setActionEnabled(group, "toggle-comment", has_comment);
        setActionEnabled(group, "open-link", editormarkdown.hasLink(tab, pos));
        editorspell.lookAt(self, tab, pos);
        for ([_][*:0]const u8{ "bold", "italic" }) |n| setActionEnabled(group, n, editormarkdown.isMarkdown(tab));
        setActionEnabled(group, "fold", self.folding);
        setActionEnabled(group, "unfold", self.folding);
        setActionEnabled(group, "fold-all", self.folding);
        setActionEnabled(group, "unfold-all", self.folding);
        for ([_][*:0]const u8{ "goto-def", "references", "rename", "format", "code-actions" }) |n| {
            setActionEnabled(group, n, lsp_on);
        }
        return true;
    }

    fn setActionEnabled(group: *c.GSimpleActionGroup, name: [*:0]const u8, on: bool) void {
        if (c.g_action_map_lookup_action(@ptrCast(group), name)) |act| {
            c.g_simple_action_set_enabled(@ptrCast(@alignCast(act)), @intFromBool(on));
        }
    }

    /// Menu dispatch (canvas and status line): every row is a command,
    /// run through the same path as its keybinding.
    pub fn menuAction(self: *EditorView, cmd: ecmd.Command) void {
        if (self.widgets_dead) return;
        const tab = self.active orelse return;
        self.runCommand(tab, cmd);
    }

    // ---- gutter and status-line menus ----------------------------------
    //
    // The gutter is part of the SAME GtkGLArea as the text, so its
    // right-click arrives on the canvas gesture and is routed here by
    // x-coordinate. It gets its own menu because a click there is
    // line-oriented: the line under the pointer, not the caret and not
    // the selection.

    /// The document line under (x, y) when the point is inside the
    /// gutter, null when it is over the text (or there is no gutter).
    /// Widget coordinates, exactly what the click gesture reports.
    pub fn gutterLineAt(self: *EditorView, x: f64, y: f64) ?usize {
        if (self.widgets_dead) return null;
        const tab = self.active orelse return null;
        if (tab.file.loading) return null;
        const gw = self.gutterWidthOf(tab);
        if (gw <= 0) return null;
        const scale: f32 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
        if (@as(f32, @floatCast(x)) * scale >= gw) return null;
        const hit = self.locateY(tab, @as(f32, @floatCast(y)) * scale) orelse return null;
        return hit.line;
    }

    /// What the gutter menu's rows may do on `line`, resolved at popup
    /// time — never cached (menus reflect state when they open).
    pub const GutterState = struct {
        /// `editor_folding` is on at all.
        folding: bool,
        /// A fold is currently collapsed AT this line.
        folded: bool,
        /// A foldable region is headed by this line.
        foldable: bool,
        /// Any fold is collapsed anywhere in the document.
        any_folded: bool,
        /// The git gutter is on and this document has change marks.
        has_hunks: bool,
        /// 1-based line number, for the labels.
        line_no: usize,
    };

    pub fn gutterState(self: *EditorView, line: usize) ?GutterState {
        if (self.widgets_dead) return null;
        const tab = self.active orelse return null;
        const folded = self.folding and tab.folds.entryAtLine(line) != null;
        return .{
            .folding = self.folding,
            .folded = folded,
            .foldable = self.folding and !folded and self.foldRegionAtLine(tab, line) != null,
            .any_folded = self.folding and !tab.folds.isEmpty(),
            .has_hunks = self.git_gutter and !tab.git.isEmpty(),
            .line_no = line + 1,
        };
    }

    /// Gutter-menu dispatch. `line` is the 0-based line the menu was
    /// opened on, carried from popup time (the caret may have moved,
    /// and these verbs are about the clicked line either way).
    pub fn gutterAction(self: *EditorView, act: editormenu.GutterAction, line: usize) void {
        if (self.widgets_dead) return;
        const tab = self.active orelse return;
        const verb = switch (act) {
            .command => |cmd| return self.runCommand(tab, cmd),
            .line => |v| v,
        };
        switch (verb) {
            .toggle_fold => self.toggleFoldLine(tab, line),
            .copy_line_number => {
                var buf: [24:0]u8 = undefined;
                const z = std.fmt.bufPrintSentinel(&buf, "{d}", .{line + 1}, 0) catch return;
                clipboard.copyText(self.allocator, @ptrCast(self.area), z);
                var msg: [48:0]u8 = undefined;
                const m = std.fmt.bufPrintSentinel(&msg, "Copied line number {d}.", .{line + 1}, 0) catch return;
                self.setStatus(m.ptr);
            },
            .select_line => {
                const at = tab.doc.rope.lineToOffset(@min(line, tab.doc.rope.lineCount() -| 1));
                tab.sels.keepPrimaryOnly();
                tab.sels.sels.items[0] = vm.lineRangeAt(tab.doc, at);
                tab.sels.forgetGoals();
                self.afterMove(tab);
            },
        }
    }

    /// What the status-line menu's rows may do, resolved at popup time.
    pub const StatusState = struct {
        wrap: bool,
        has_hunks: bool,
        /// A language server is attached to the active document, so
        /// the diagnostics this line reports can be stepped through.
        lsp: bool,
    };

    pub fn statusState(self: *EditorView) ?StatusState {
        if (self.widgets_dead) return null;
        const tab = self.active orelse return null;
        return .{
            .wrap = tab.wrap,
            .has_hunks = self.git_gutter and !tab.git.isEmpty(),
            .lsp = tab.lsp != null and self.lsp != null,
        };
    }

    // ---- mouse --------------------------------------------------------

    fn onClickPressed(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        const tab = self.active orelse return;
        _ = c.gtk_widget_grab_focus(@ptrCast(self.area));
        if (self.lsp) |m| m.cancelDwell();
        // Clicking into an ALREADY focused canvas raises no focus
        // event, and is just as much a "I am back at this document"
        // signal (rate-limited like every other trigger).
        self.checkDisk();
        const state = c.gtk_event_controller_get_current_event_state(@ptrCast(gesture));
        const mods = state & input.SIGNIFICANT_MODS;
        const ctrl = (mods & c.GDK_CONTROL_MASK) != 0;
        const shift = (mods & c.GDK_SHIFT_MASK) != 0;
        // Fold column: a click there toggles, never moves the caret.
        if (self.folding and n_press == 1) {
            const scale: f32 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(self.area)));
            const dx: f32 = @as(f32, @floatCast(x)) * scale;
            const num_w = self.numberFieldWidth(tab);
            if (dx >= num_w and dx < num_w + EditorPass.FOLD_COL_W) {
                if (self.locateY(tab, @as(f32, @floatCast(y)) * scale)) |hit| {
                    self.toggleFoldLine(tab, hit.line);
                }
                self.drag_anchor = null;
                return;
            }
        }
        const pos = self.hitTest(tab, x, y);
        tab.sels.forgetGoals();
        const alt = (mods & c.GDK_ALT_MASK) != 0;
        // Shift+Alt+drag: block (column) selection — one range per
        // line between the press corner and the pointer.
        if (alt and shift and n_press == 1) {
            const lc = tab.doc.rope.offsetToLineCol(pos);
            self.block_anchor = .{ .line = lc.line, .col = pos - tab.doc.rope.lineToOffset(lc.line) };
            self.drag_anchor = null;
            tab.sels.keepPrimaryOnly();
            tab.sels.sels.items[0] = Selection.caret(pos);
            self.updateStatus();
            self.queueRender();
            return;
        }
        self.block_anchor = null;
        if (n_press >= 3) {
            const sel = vm.lineRangeAt(tab.doc, pos);
            tab.sels.keepPrimaryOnly();
            tab.sels.sels.items[0] = sel;
            self.drag_anchor = sel.anchor;
        } else if (n_press == 2) {
            const sel = vm.wordRangeAt(self.allocator, tab.doc, pos);
            tab.sels.keepPrimaryOnly();
            tab.sels.sels.items[0] = sel;
            self.drag_anchor = sel.anchor;
        } else if (ctrl) {
            // On a link it is followed; anywhere else it is a further caret.
            if (!shift and !alt and editormarkdown.openLink(self, tab, pos)) {
                self.drag_anchor = null;
                return;
            }
            tab.sels.add(self.allocator, Selection.caret(pos)) catch {};
            self.drag_anchor = null;
        } else if (shift) {
            const p = tab.sels.primary_index;
            tab.sels.sels.items[p].head = pos;
            tab.sels.normalize();
            self.drag_anchor = tab.sels.primary().anchor;
        } else {
            tab.sels.keepPrimaryOnly();
            tab.sels.sels.items[0] = Selection.caret(pos);
            self.drag_anchor = pos;
        }
        self.updateStatus();
        self.queueRender();
    }

    fn onClickReleased(_: *c.GtkGestureClick, _: c_int, _: f64, _: f64, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        self.drag_anchor = null;
        self.block_anchor = null;
    }

    fn onMotion(ctl: *c.GtkEventControllerMotion, x: f64, y: f64, user: ?*anyopaque) callconv(.c) void {
        const self = cast.userData(EditorView, user);
        self.mouse_x = x;
        self.mouse_y = y;
        self.showPointer((c.gtk_event_controller_get_current_event_state(@ptrCast(ctl)) & c.GDK_CONTROL_MASK) != 0);
        // Dwell hover: this only RESTARTS a timer, it never issues a
        // request (editorlsp.onPointerMoved).
        if (self.lsp) |m| m.onPointerMoved(x, y);
        if (self.block_anchor) |ba| {
            const btab = self.active orelse return;
            const pos = self.hitTest(btab, x, y);
            const lc = btab.doc.rope.offsetToLineCol(pos);
            const col = pos - btab.doc.rope.lineToOffset(lc.line);
            ecmd.blockSelection(self.allocator, btab.doc, &btab.sels, ba.line, ba.col, lc.line, col) catch return;
            self.updateStatus();
            self.queueRender();
            return;
        }
        const anchor = self.drag_anchor orelse return;
        const tab = self.active orelse return;
        const pos = self.hitTest(tab, x, y);
        const p = tab.sels.primary_index;
        tab.sels.sels.items[p] = .{ .anchor = anchor, .head = pos };
        tab.sels.normalize();
        self.updateStatus();
        self.queueRender();
    }

    /// Wheel: vertical by 3 rows; horizontal (or Shift+wheel) pans when
    /// wrap is off.
    pub fn onScroll(ctl: *c.GtkEventControllerScroll, dx: f64, dy: f64, user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(EditorView, user);
        const tab = self.active orelse return 0;
        if (self.lsp) |m| m.cancelDwell();
        const state = c.gtk_event_controller_get_current_event_state(@ptrCast(ctl));
        // Ctrl+wheel = font-size zoom, same convention (and disable
        // flag) as the terminal face in pane.zig onScroll.
        if ((state & c.GDK_CONTROL_MASK) != 0 and !self.mousewheelZoomDisabled()) {
            if (dy < 0) {
                zoomCb(@ptrCast(self), 1, false);
            } else if (dy > 0) {
                zoomCb(@ptrCast(self), -1, false);
            }
            return 1;
        }
        const shift = (state & input.SIGNIFICANT_MODS & c.GDK_SHIFT_MASK) != 0;
        const line_h = self.lineHeight();
        var handled = false;
        if (shift and dy != 0 and !tab.wrap) {
            tab.scroll_x += @as(f32, @floatCast(dy)) * line_h * 3.0;
            handled = true;
        } else if (dy != 0) {
            self.scrollByPx(tab, @as(f32, @floatCast(dy)) * line_h * 3.0);
            handled = true;
        }
        if (dx != 0 and !tab.wrap) {
            tab.scroll_x += @as(f32, @floatCast(dx)) * line_h * 3.0;
            handled = true;
        }
        if (!handled) return 0;
        self.clampAnchor(tab, self.viewportHeightPx());
        self.queueRender();
        return 1;
    }

    // ---- persistence + IPC helpers ------------------------------------

    /// GTK-free projection for layout persistence. Untitled/dirty
    /// buffers are not persisted (documented in editor/model.zig).
    pub fn paneState(self: *EditorView, arena: std.mem.Allocator) !editor_model.PaneState {
        var files: std.ArrayList(editor_model.FileState) = .empty;
        var active_idx: u64 = 0;
        var i: u64 = 0;
        for (self.tabs.items) |t| {
            if (t.file.spec == null) continue;
            if (t == self.active) active_idx = i;
            try files.append(arena, try fileState(t, arena));
            i += 1;
        }
        return .{ .files = files.items, .active = active_idx };
    }

    /// IPC get-text on an editor-visible pane: the active document's
    /// text, in its on-disk line-ending style. Caller frees.
    pub fn ipcGetText(self: *EditorView, alloc: std.mem.Allocator) ?[]u8 {
        const tab = self.active orelse return null;
        return tab.doc.materialize(alloc) catch null;
    }

    /// IPC send-text routed at an editor-visible pane: insert at all
    /// carets of the active tab.
    pub fn ipcInsertText(self: *EditorView, text: []const u8) bool {
        const tab = self.active orelse return false;
        self.insertText(tab, text);
        return true;
    }

    /// IPC send-keys for an editor-visible pane. A deliberately small
    /// chord set (scripting/smoke): enter, tab, backspace, delete,
    /// escape, ctrl+s, ctrl+z, ctrl+y.
    pub fn ipcSendKeys(self: *EditorView, chords: []const u8) bool {
        const tab = self.active orelse return false;
        var it = std.mem.tokenizeScalar(u8, chords, ' ');
        while (it.next()) |chord| {
            if (std.mem.eql(u8, chord, "enter")) {
                vm.insertNewlineIndent(self.allocator, tab.doc, &tab.sels) catch return false;
                self.afterDocEdit(tab);
            } else if (std.mem.eql(u8, chord, "tab")) {
                vm.insertTabStop(self.allocator, tab.doc, &tab.sels, tab.file.language.indent.size, tab.file.language.indent.useSpaces()) catch return false;
                self.afterDocEdit(tab);
            } else if (std.mem.eql(u8, chord, "backspace")) {
                vm.deleteBackward(self.allocator, tab.doc, &tab.sels, false) catch return false;
                self.afterDocEdit(tab);
            } else if (std.mem.eql(u8, chord, "delete")) {
                vm.deleteForward(self.allocator, tab.doc, &tab.sels, false) catch return false;
                self.afterDocEdit(tab);
            } else if (std.mem.eql(u8, chord, "escape")) {
                vm.collapseToPrimary(&tab.sels);
                self.refresh(tab);
            } else if (std.mem.eql(u8, chord, "ctrl+s")) {
                self.saveTab(tab);
            } else if (std.mem.eql(u8, chord, "ctrl+z")) {
                vm.undo(self.allocator, tab.doc, &tab.sels) catch {};
                self.afterDocEdit(tab);
            } else if (std.mem.eql(u8, chord, "ctrl+y")) {
                vm.redo(self.allocator, tab.doc, &tab.sels) catch {};
                self.afterDocEdit(tab);
            } else if (std.mem.eql(u8, chord, "alt+z")) {
                self.toggleWrap(tab);
            } else if (std.mem.eql(u8, chord, "ctrl+home")) {
                vm.moveDocEdge(tab.doc, &tab.sels, false, false);
                self.afterMove(tab);
            } else if (std.mem.eql(u8, chord, "ctrl+end")) {
                vm.moveDocEdge(tab.doc, &tab.sels, true, false);
                self.afterMove(tab);
            } else {
                return false;
            }
        }
        return true;
    }
};
