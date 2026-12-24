//! Document: rope + revision counter + line-ending style + undo history.
//!
//! CRLF handling: `initFromBytes` detects the dominant line-ending
//! style; a CRLF document is normalized to LF in memory and
//! `materialize` re-applies CRLF on the way out. An LF document is
//! loaded byte for byte — stray \r bytes are NOT stripped, because
//! materialize would not put them back and saving would silently
//! rewrite the file. All offsets in the public API are LF-normalized
//! bytes for a CRLF document and raw file bytes for an LF one.
//!
//! Encoding: the rope is always UTF-8. A UTF-16 file is transcoded on
//! the way in (`decodeFile`) and `materializeFile` re-encodes it, BOM
//! included, on the way out; `encoding` records which.
//!
//! Undo grouping: consecutive single-codepoint pure insertions typed at
//! the end of the previous one coalesce into one undo unit; the group
//! breaks when a whitespace character follows a non-whitespace one, on
//! `breakUndoGroup`, and on any non-typing transaction or undo/redo.
//!
//! Dirtiness is a POSITION in the undo history, not a revision: every
//! history entry carries the content state its forward change produced,
//! `markSaved` records the current one, and undoing (or redoing) back to
//! it reads clean again. `revision` still only grows; it keys caches.

const std = @import("std");
const Allocator = std.mem.Allocator;
const rope_mod = @import("rope.zig");
const Rope = rope_mod.Rope;
const tr = @import("transaction.zig");
const sel_mod = @import("selection.zig");
const Selection = sel_mod.Selection;
const textenc = @import("../util/textenc.zig");

pub const LineEnding = enum { lf, crlf };

pub const Error = tr.Error || Allocator.Error || error{ NothingToUndo, Frozen };

/// One stored history change: edits in the coordinates of the revision
/// they apply to, with owned inserted-text buffers.
const OwnedEdit = struct {
    offset: usize,
    deleted_len: usize,
    inserted: []u8,
};

/// The selection state a transaction was applied FROM, recorded so undo
/// can put the carets back where the user had them (what every editor
/// does) instead of guessing from the reverse edits.
pub const SelSnapshot = struct {
    sels: []const Selection,
    primary: usize = 0,
    /// The live set this was taken from: whoever edits moves it himself (`Document.by`).
    by: ?*const sel_mod.SelectionSet = null,
};

const HistEntry = struct {
    edits: std.ArrayList(OwnedEdit),
    /// Content state the FORWARD change of this entry produced; it rides
    /// the entry between the undo and redo stacks so a redo lands on the
    /// same state it left.
    state: u64 = 0,
    /// Owned copy of the pre-transaction selection, when the caller
    /// supplied one.
    before: ?[]Selection = null,
    before_primary: usize = 0,

    fn deinitFree(self: *HistEntry, alloc: Allocator) void {
        for (self.edits.items) |e| alloc.free(e.inserted);
        self.edits.deinit(alloc);
        if (self.before) |b| alloc.free(b);
        self.before = null;
    }
};

/// What an undo/redo actually did, so the caller can move its own
/// state (selections, scroll) through the same change.
///
/// `edits` are in the coordinates of the document as it was BEFORE this
/// undo/redo (sorted, non-overlapping) — exactly what
/// SelectionSet.mapThrough consumes. Both slices are owned by the
/// document and stay valid until the next mutation.
pub const Change = struct {
    revision: u64,
    edits: []const tr.Edit,
    /// The selection recorded before the transaction this undo just
    /// reversed. Null for a redo, and for transactions applied without
    /// a snapshot.
    restore: ?SelSnapshot = null,
};

const Typing = struct {
    /// Byte offset just past the last typed character.
    end: usize,
    /// The last typed codepoint (for the whitespace word-break rule).
    last_cp: u21,
};

/// Notified just BEFORE any edit list touches the rope, in
/// pre-transaction coordinates and with the old text still intact.
///
/// It exists for the incremental syntax highlighter, which cannot
/// compute Tree-sitter's `old_end_point` after the fact (the deleted
/// bytes are gone). Hooking `applyEdits` rather than
/// `applyTransaction` means undo and redo feed the observer too, so an
/// undo is as incremental as the edit it reverses.
pub const EditObserver = struct {
    ctx: *anyopaque,
    before_apply: *const fn (ctx: *anyopaque, doc: *const Document, edits: []const tr.Edit) void,
};

/// How far into a file the binary check looks, git's own rule: a NUL
/// within the first 8000 bytes makes a file binary, a NUL past that
/// does not. A text log with one embedded environment dump deep inside
/// was refused as binary under a whole-file scan.
pub const BINARY_PROBE_BYTES: usize = textenc.PROBE_BYTES;

/// Is this content something the editor should refuse to open? UTF-16
/// text holds NULs but is not binary; `decodeFile` reads it.
pub fn looksBinary(bytes: []const u8) bool {
    if (textenc.detect(bytes, true).encoding != .utf8) return false;
    const probe = bytes[0..@min(bytes.len, BINARY_PROBE_BYTES)];
    return std.mem.indexOfScalar(u8, probe, 0) != null;
}

/// A file's content as document text, transcoded when it is not UTF-8.
pub const FileText = struct {
    /// UTF-8; the caller's raw bytes when no transcoding was needed.
    bytes: []const u8,
    owned: bool,
    encoding: textenc.Detected,

    pub fn deinit(self: FileText, alloc: Allocator) void {
        if (self.owned) alloc.free(self.bytes);
    }
};

/// The one predicate shared by the open path and the project search:
/// `raw` as editable text, or why it is not.
/// @return `error.Binary` for binary content, `error.InvalidUtf16` for a
/// file that sniffs as UTF-16 but is malformed past the probe window.
pub fn decodeFile(alloc: Allocator, raw: []const u8) (textenc.DecodeError || error{Binary})!FileText {
    const enc = textenc.detect(raw, true);
    if (enc.encoding == .utf8) {
        if (looksBinary(raw)) return error.Binary;
        return .{ .bytes = raw, .owned = false, .encoding = enc };
    }
    const text = try textenc.decodeAlloc(alloc, raw, enc.encoding, false);
    return .{ .bytes = text, .owned = true, .encoding = enc };
}

test "decodeFile: UTF-8 borrows, UTF-16 transcodes, binary refuses" {
    const alloc = std.testing.allocator;
    const plain = try decodeFile(alloc, "abc\n");
    defer plain.deinit(alloc);
    try std.testing.expect(!plain.owned);
    try std.testing.expectEqualStrings("abc\n", plain.bytes);
    const wide = try decodeFile(alloc, "a\x00\xA7\x00\n\x00");
    defer wide.deinit(alloc);
    try std.testing.expectEqual(textenc.Encoding.utf16le, wide.encoding.encoding);
    try std.testing.expectEqualStrings("a\u{A7}\n", wide.bytes);
    try std.testing.expectError(error.Binary, decodeFile(alloc, "ab\x00\x01cd"));
    try std.testing.expect(!looksBinary("a\x00b\x00"));
}

test "looksBinary: NUL in the probe window is binary, past it is text" {
    try std.testing.expect(!looksBinary("plain text\n"));
    try std.testing.expect(looksBinary("ab\x00cd"));
    const alloc = std.testing.allocator;
    const late = try alloc.alloc(u8, BINARY_PROBE_BYTES + 10);
    defer alloc.free(late);
    @memset(late, 'x');
    late[BINARY_PROBE_BYTES + 5] = 0;
    try std.testing.expect(!looksBinary(late));
    late[BINARY_PROBE_BYTES - 1] = 0;
    try std.testing.expect(looksBinary(late));
}

pub const Document = struct {
    alloc: Allocator,
    rope: Rope,
    revision: u64,
    /// Revision at the last `markSaved`. Informational (the crash
    /// journal records it); dirtiness is `saved_state`'s business.
    saved_revision: u64,
    /// Content state with an EMPTY undo stack.
    base_state: u64 = 0,
    /// Next fresh content state; never reused.
    next_state: u64 = 1,
    /// Content state that is on disk, or `NEVER_SAVED`.
    saved_state: u64 = 0,
    line_ending: LineEnding,
    /// On-disk encoding, applied by `materializeFile`.
    encoding: textenc.Detected = .{},
    /// A stand-in for content still on its way, which will replace this document: edits are refused, not lost.
    frozen: bool = false,
    undo_stack: std.ArrayList(HistEntry),
    redo_stack: std.ArrayList(HistEntry),
    typing: ?Typing,
    /// Pre-edit hooks; see `EditObserver`. Not owned.
    ///
    /// A fixed array rather than a list: the subscriber set is static
    /// and this fires on every keystroke, so an allocation here would
    /// be a hot-path cost for no flexibility anyone needs. Four slots,
    /// one per subscriber that genuinely needs PRE-edit coordinates:
    ///
    ///   0. the incremental syntax highlighter (Tree-sitter's
    ///      `old_end_point` is unrecoverable after the fact),
    ///   1. the editor's fold anchors,
    ///   2. the LSP client, which needs the `didChange` range in the
    ///      coordinates the server still holds, and carries the
    ///      diagnostics' anchors through the same edit.
    ///   3. the accessibility bridge's exact-change capture (the
    ///      deleted text's character count is unrecoverable after the
    ///      fact — a11y/docview.zig `ChangeLog`).
    ///
    /// Growing this is the supported way to add a subscriber; a
    /// fifth one bumps the array, it does not fork the mechanism.
    observers: [4]?EditObserver = .{ null, null, null, null },
    /// The history entry the last undo/redo consumed, kept alive only
    /// so the `Change` handed back can point at its buffers. Freed at
    /// the next mutation.
    consumed: ?HistEntry = null,
    /// Borrowed views of `consumed`'s edits, in the coordinates the
    /// undo/redo was applied in.
    consumed_view: std.ArrayList(tr.Edit) = .empty,
    /// While observers run: the selections the change is made from. Their owner maps them once the change is
    /// through, an observer maps those of every other view of this document. Null when nobody said.
    by: ?*const sel_mod.SelectionSet = null,

    pub fn initEmpty(alloc: Allocator) Document {
        return .{
            .alloc = alloc,
            .rope = Rope.init(alloc),
            .revision = 0,
            .saved_revision = 0,
            .line_ending = .lf,
            .undo_stack = .empty,
            .redo_stack = .empty,
            .typing = null,
        };
    }

    /// Dominant line-ending style of raw file bytes.
    pub fn detectStyle(bytes: []const u8) LineEnding {
        var crlf: usize = 0;
        var lone_lf: usize = 0;
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == '\n') {
                if (i > 0 and bytes[i - 1] == '\r') crlf += 1 else lone_lf += 1;
            }
        }
        return if (crlf > 0 and crlf >= lone_lf) .crlf else .lf;
    }

    /// In-memory form of raw file bytes for `style`: an LF-normalized
    /// copy for `.crlf`, a plain copy for `.lf`. Caller frees.
    ///
    /// Only a CRLF document is normalized. Stripping \r out of a file
    /// whose style is LF would be silent data loss: `materialize`
    /// re-applies CR only for the .crlf style, so a mostly-LF file
    /// with a few CRLF lines (or binary content that happens to hold
    /// \r\n pairs) would come back from a save with those bytes gone.
    pub fn normalizeBytes(alloc: Allocator, bytes: []const u8, style: LineEnding) ![]u8 {
        if (style == .lf) return try alloc.dupe(u8, bytes);
        var crlf: usize = 0;
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == '\n' and i > 0 and bytes[i - 1] == '\r') crlf += 1;
        }
        const norm = try alloc.alloc(u8, bytes.len - crlf);
        errdefer alloc.free(norm);
        var w: usize = 0;
        i = 0;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
            norm[w] = bytes[i];
            w += 1;
        }
        std.debug.assert(w == norm.len);
        return norm;
    }

    /// Detects the line-ending style; a CRLF document is loaded as an
    /// LF-normalized copy, an LF one byte for byte (see the file
    /// header). Lone \r bytes are always left untouched.
    pub fn initFromBytes(alloc: Allocator, bytes: []const u8) !Document {
        const style = detectStyle(bytes);
        var doc = initEmpty(alloc);
        errdefer doc.deinit();
        doc.line_ending = style;
        if (style == .lf) {
            doc.rope = try Rope.initFromBytes(alloc, bytes);
        } else {
            const norm = try normalizeBytes(alloc, bytes, style);
            defer alloc.free(norm);
            doc.rope = try Rope.initFromBytes(alloc, norm);
        }
        return doc;
    }

    /// Document over bytes that are ALREADY in in-memory form, with the
    /// style supplied rather than sniffed.
    ///
    /// For the crash journal, which stores the live buffer verbatim and
    /// its style in the record header. Re-sniffing such a snapshot is
    /// silent data loss: an LF buffer holding a few pasted CRLF lines
    /// classifies as `.crlf`, every one of those CRs is stripped, and
    /// `materialize` never puts them back — the recovery deletes part
    /// of the work it exists to restore.
    pub fn initVerbatim(alloc: Allocator, bytes: []const u8, style: LineEnding) !Document {
        var doc = initEmpty(alloc);
        errdefer doc.deinit();
        doc.line_ending = style;
        doc.rope = try Rope.initFromBytes(alloc, bytes);
        return doc;
    }

    pub fn deinit(self: *Document) void {
        self.rope.deinit();
        for (self.undo_stack.items) |*e| e.deinitFree(self.alloc);
        self.undo_stack.deinit(self.alloc);
        for (self.redo_stack.items) |*e| e.deinitFree(self.alloc);
        self.redo_stack.deinit(self.alloc);
        self.dropConsumed();
        self.consumed_view.deinit(self.alloc);
    }

    /// Release the history entry the previous undo/redo handed out.
    fn dropConsumed(self: *Document) void {
        if (self.consumed) |*e| e.deinitFree(self.alloc);
        self.consumed = null;
        self.consumed_view.clearRetainingCapacity();
    }

    /// Install (or replace, matching on `ctx`) a pre-edit hook. Silent
    /// no-op when both slots are taken by other contexts — that would
    /// be a programming error, and losing highlighting is preferable
    /// to aborting the editor.
    pub fn addObserver(self: *Document, ob: EditObserver) void {
        // Replace BEFORE filling: a slot freed by an earlier
        // `removeObserver` sits before a still-registered `ctx`, and a
        // single pass would take that free slot and leave the context
        // installed twice — every edit then reaches it twice, which for
        // the LSP capture means a doubled `didChange` and a desynced
        // server for the rest of the session.
        for (&self.observers) |*slot| {
            if (slot.*) |cur| {
                if (cur.ctx == ob.ctx) {
                    slot.* = ob;
                    return;
                }
            }
        }
        for (&self.observers) |*slot| {
            if (slot.* == null) {
                slot.* = ob;
                return;
            }
        }
    }

    pub fn removeObserver(self: *Document, ctx: *anyopaque) void {
        for (&self.observers) |*slot| {
            if (slot.*) |cur| {
                if (cur.ctx == ctx) slot.* = null;
            }
        }
    }

    pub fn clearObservers(self: *Document) void {
        self.observers = .{ null, null, null, null };
    }

    /// `saved_state` of a buffer no history position matches.
    pub const NEVER_SAVED: u64 = std.math.maxInt(u64);

    /// The content state the document is in: the top undo entry's, or
    /// the base state with an empty history.
    pub fn state(self: *const Document) u64 {
        const n = self.undo_stack.items.len;
        return if (n == 0) self.base_state else self.undo_stack.items[n - 1].state;
    }

    pub fn isDirty(self: *const Document) bool {
        return self.state() != self.saved_state;
    }

    pub fn markSaved(self: *Document) void {
        self.markStateSaved(self.state(), self.revision);
    }

    /// Record that history state `st`, snapshotted at `revision` when a
    /// save started, is what is on disk now, even if the buffer moved on
    /// while the write was in flight.
    pub fn markStateSaved(self: *Document, st: u64, revision: u64) void {
        self.saved_revision = revision;
        self.saved_state = st;
    }

    /// Declare the content different from disk without an edit having
    /// produced it — a buffer restored from the crash journal, whose
    /// bytes ARE unsaved work but whose undo history was not recovered.
    /// The revision moves so every revision-keyed cache re-derives.
    pub fn markUnsaved(self: *Document) void {
        self.saved_revision = self.revision;
        self.saved_state = NEVER_SAVED;
        self.revision += 1;
        self.typing = null;
    }

    fn freshState(self: *Document) u64 {
        const s = self.next_state;
        self.next_state += 1;
        return s;
    }

    /// Caller-owned bytes in the document's on-disk line-ending style.
    /// Still UTF-8; `materializeFile` is what a save writes.
    pub fn materialize(self: *const Document, alloc: Allocator) ![]u8 {
        const n = self.rope.len();
        switch (self.line_ending) {
            .lf => return try self.rope.sliceAlloc(alloc, 0, n),
            .crlf => {
                const out = try alloc.alloc(u8, n + self.rope.newlineCount());
                errdefer alloc.free(out);
                var w: usize = 0;
                var it = self.rope.iterateRange(0, n);
                while (it.next()) |chunk| w += writeInStyle(out[w..], chunk, .crlf);
                std.debug.assert(w == out.len);
                return out;
            },
        }
    }

    /// Caller-owned bytes exactly as a save writes them: on-disk line
    /// endings in the on-disk encoding.
    /// @throws error.InvalidUtf8 when a UTF-16 document holds bytes that
    /// are not UTF-8 and so have no UTF-16 form.
    pub fn materializeFile(self: *const Document, alloc: Allocator) textenc.EncodeError![]u8 {
        const text = try self.materialize(alloc);
        if (self.encoding.encoding == .utf8) return text;
        defer alloc.free(text);
        return textenc.encodeAlloc(alloc, text, self.encoding.encoding, self.encoding.bom);
    }

    /// Write `bytes` (document form, so LF) into `dest` in `style`,
    /// returning the byte count; `dest` must hold `bytes.len` plus one
    /// byte per newline. The one home for that conversion, so a writer
    /// that splices into raw file bytes (`editor/psearch.zig`) cannot
    /// drift from what saving the buffer would have produced.
    pub fn writeInStyle(dest: []u8, bytes: []const u8, style: LineEnding) usize {
        if (style == .lf) {
            @memcpy(dest[0..bytes.len], bytes);
            return bytes.len;
        }
        var w: usize = 0;
        for (bytes) |b| {
            if (b == '\n') {
                dest[w] = '\r';
                w += 1;
            }
            dest[w] = b;
            w += 1;
        }
        return w;
    }

    /// Convenience: whole LF-normalized text, caller-owned.
    pub fn textAlloc(self: *const Document, alloc: Allocator) ![]u8 {
        return try self.rope.sliceAlloc(alloc, 0, self.rope.len());
    }

    // ---- transactions -------------------------------------------------

    /// Applies `tx` atomically and returns the new revision. Edits are
    /// pre-transaction coordinates, applied back-to-front internally.
    pub fn applyTransaction(self: *Document, tx: *const tr.Transaction) Error!u64 {
        return self.applyTransactionSel(tx, null);
    }

    /// applyTransaction, recording the selection the edit was made
    /// from so a later undo can restore it. A coalesced keystroke does
    /// NOT overwrite the group's snapshot: undoing a typed word puts
    /// the caret where the word STARTED.
    pub fn applyTransactionSel(self: *Document, tx: *const tr.Transaction, before: ?SelSnapshot) Error!u64 {
        if (self.frozen) return Error.Frozen;
        if (tx.base_revision != self.revision) return Error.RevisionMismatch;
        try tx.validate(self.rope.len());
        self.dropConsumed();

        const typing_cp = self.typingCandidate(tx);
        if (typing_cp == null) self.typing = null;

        self.by = if (before) |b| b.by else null;
        defer self.by = null;
        var inverse = try self.applyEdits(tx.edits.items);
        errdefer freeEntryList(self.alloc, &inverse);

        self.clearRedo();
        self.revision += 1;

        var next_typing: ?Typing = null;
        if (typing_cp) |cp| {
            const edit = tx.edits.items[0];
            const new_end = edit.offset + edit.inserted.len;
            if (self.typing) |t| {
                const breaks = isSpaceCp(cp) and !isSpaceCp(t.last_cp);
                if (!breaks and t.end == edit.offset and self.undo_stack.items.len > 0) {
                    // Coalesce: extend the top entry's inverse delete.
                    const top = &self.undo_stack.items[self.undo_stack.items.len - 1];
                    std.debug.assert(top.edits.items.len == 1);
                    top.edits.items[0].deleted_len += edit.inserted.len;
                    // The group's content moved on: a save taken mid-word
                    // must not read clean once the word grows.
                    top.state = self.freshState();
                    self.typing = .{ .end = new_end, .last_cp = cp };
                    freeEntryList(self.alloc, &inverse);
                    return self.revision;
                }
            }
            next_typing = .{ .end = new_end, .last_cp = cp };
        }

        const kept: ?[]Selection = if (before) |b|
            self.alloc.dupe(Selection, b.sels) catch null
        else
            null;
        errdefer if (kept) |k| self.alloc.free(k);
        // A typing group names the entry on TOP of the undo stack, so it
        // may only be published once that entry is actually there: an
        // append that fails would otherwise leave `typing` pointing at
        // the previous, unrelated group and the next keystroke would
        // extend ITS inverse delete.
        errdefer self.typing = null;
        try self.undo_stack.append(self.alloc, .{
            .edits = inverse,
            .state = self.freshState(),
            .before = kept,
            .before_primary = if (before) |b| b.primary else 0,
        });
        self.typing = next_typing;
        return self.revision;
    }

    /// Undoes the top history entry; error.NothingToUndo when empty.
    /// The returned `Change` borrows document-owned memory that the
    /// next mutation frees.
    pub fn undo(self: *Document) Error!Change {
        return self.undoBy(null);
    }

    /// `undo` asked for by the view with the selections `by`.
    pub fn undoBy(self: *Document, by: ?*const sel_mod.SelectionSet) Error!Change {
        if (self.undo_stack.items.len == 0) return Error.NothingToUndo;
        self.by = by;
        defer self.by = null;
        self.typing = null;
        self.dropConsumed();
        var entry = self.undo_stack.pop().?;
        var redo_entry = self.applyOwned(entry.edits.items) catch |err| {
            entry.deinitFree(self.alloc);
            return err;
        };
        errdefer freeEntryList(self.alloc, &redo_entry);
        // The snapshot rides along so a redo→undo round trip still
        // restores it; the consumed entry keeps its own copy.
        try self.redo_stack.append(self.alloc, .{
            .edits = redo_entry,
            .state = entry.state,
            .before = self.dupeSels(entry.before),
            .before_primary = entry.before_primary,
        });
        self.revision += 1;
        return self.keepConsumed(entry, true);
    }

    pub fn redo(self: *Document) Error!Change {
        return self.redoBy(null);
    }

    pub fn redoBy(self: *Document, by: ?*const sel_mod.SelectionSet) Error!Change {
        if (self.redo_stack.items.len == 0) return Error.NothingToUndo;
        self.by = by;
        defer self.by = null;
        self.typing = null;
        self.dropConsumed();
        var entry = self.redo_stack.pop().?;
        var undo_entry = self.applyOwned(entry.edits.items) catch |err| {
            entry.deinitFree(self.alloc);
            return err;
        };
        errdefer freeEntryList(self.alloc, &undo_entry);
        try self.undo_stack.append(self.alloc, .{
            .edits = undo_entry,
            .state = entry.state,
            .before = self.dupeSels(entry.before),
            .before_primary = entry.before_primary,
        });
        self.revision += 1;
        return self.keepConsumed(entry, false);
    }

    fn dupeSels(self: *Document, sels: ?[]Selection) ?[]Selection {
        const s = sels orelse return null;
        return self.alloc.dupe(Selection, s) catch null;
    }

    /// Park the just-applied history entry so the returned Change can
    /// borrow its edit buffers, and build the borrowed edit view.
    fn keepConsumed(self: *Document, entry: HistEntry, with_restore: bool) Error!Change {
        self.consumed = entry;
        const held = &self.consumed.?;
        self.consumed_view.clearRetainingCapacity();
        for (held.edits.items) |e| {
            try self.consumed_view.append(self.alloc, .{
                .offset = e.offset,
                .deleted_len = e.deleted_len,
                .inserted = e.inserted,
            });
        }
        return .{
            .revision = self.revision,
            .edits = self.consumed_view.items,
            .restore = if (with_restore and held.before != null)
                .{ .sels = held.before.?, .primary = held.before_primary }
            else
                null,
        };
    }

    pub fn canUndo(self: *const Document) bool {
        return self.undo_stack.items.len > 0;
    }

    pub fn canRedo(self: *const Document) bool {
        return self.redo_stack.items.len > 0;
    }

    /// Ends the current typing coalescing group.
    pub fn breakUndoGroup(self: *Document) void {
        self.typing = null;
    }

    // ---- internals ----------------------------------------------------

    /// Non-null iff `tx` is a lone single-codepoint pure insertion.
    fn typingCandidate(self: *const Document, tx: *const tr.Transaction) ?u21 {
        _ = self;
        if (tx.edits.items.len != 1) return null;
        const e = tx.edits.items[0];
        if (e.deleted_len != 0 or e.inserted.len == 0) return null;
        const seq_len = std.unicode.utf8ByteSequenceLength(e.inserted[0]) catch return null;
        if (seq_len != e.inserted.len) return null;
        return std.unicode.utf8Decode(e.inserted) catch null;
    }

    fn clearRedo(self: *Document) void {
        for (self.redo_stack.items) |*e| e.deinitFree(self.alloc);
        self.redo_stack.clearRetainingCapacity();
    }

    fn freeEntryList(alloc: Allocator, list: *std.ArrayList(OwnedEdit)) void {
        for (list.items) |e| alloc.free(e.inserted);
        list.deinit(alloc);
    }

    fn applyOwned(self: *Document, edits: []const OwnedEdit) Allocator.Error!std.ArrayList(OwnedEdit) {
        var view: std.ArrayList(tr.Edit) = .empty;
        defer view.deinit(self.alloc);
        for (edits) |e| {
            try view.append(self.alloc, .{
                .offset = e.offset,
                .deleted_len = e.deleted_len,
                .inserted = e.inserted,
            });
        }
        return try self.applyEdits(view.items);
    }

    /// Applies sorted non-overlapping edits back-to-front and returns
    /// the inverse edit list in post-apply coordinates.
    fn applyEdits(self: *Document, edits: []const tr.Edit) Allocator.Error!std.ArrayList(OwnedEdit) {
        // Before ANY mutation, while the old text and its line
        // structure are still readable.
        for (self.observers) |maybe| {
            if (maybe) |ob| ob.before_apply(ob.ctx, self, edits);
        }

        var inverse: std.ArrayList(OwnedEdit) = .empty;
        errdefer freeEntryList(self.alloc, &inverse);

        // Build inverse entries in ascending order first (they need the
        // pre-apply text for the deleted bytes and the cumulative delta
        // of EARLIER edits for post-apply offsets).
        var delta: isize = 0;
        for (edits) |e| {
            const deleted = try self.rope.sliceAlloc(self.alloc, e.offset, e.offset + e.deleted_len);
            errdefer self.alloc.free(deleted);
            const post_off: usize = @intCast(@as(isize, @intCast(e.offset)) + delta);
            try inverse.append(self.alloc, .{
                .offset = post_off,
                .deleted_len = e.inserted.len,
                .inserted = deleted,
            });
            delta += @as(isize, @intCast(e.inserted.len)) - @as(isize, @intCast(e.deleted_len));
        }

        // Apply back-to-front so pre-transaction offsets stay valid.
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const e = edits[i];
            try self.rope.delete(e.offset, e.offset + e.deleted_len);
            try self.rope.insert(e.offset, e.inserted);
        }
        return inverse;
    }
};

fn isSpaceCp(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0B, 0x0C, 0xA0 => true,
        else => false,
    };
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

fn expectText(doc: *const Document, expected: []const u8) !void {
    const got = try doc.textAlloc(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "document CRLF detect, normalize, and round-trip" {
    var doc = try Document.initFromBytes(testing.allocator, "one\r\ntwo\r\nthree");
    defer doc.deinit();
    try testing.expectEqual(LineEnding.crlf, doc.line_ending);
    try expectText(&doc, "one\ntwo\nthree");

    const out = try doc.materialize(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("one\r\ntwo\r\nthree", out);
}

test "document LF input stays LF" {
    var doc = try Document.initFromBytes(testing.allocator, "a\nb\n");
    defer doc.deinit();
    try testing.expectEqual(LineEnding.lf, doc.line_ending);
    const out = try doc.materialize(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\nb\n", out);
}

test "document LF-majority file keeps its stray CRLF bytes" {
    // Two LF lines against one CRLF line: the style is LF, so the file
    // must survive a load/save round trip unchanged.
    const src = "a\nb\r\nc\nd\n";
    var doc = try Document.initFromBytes(testing.allocator, src);
    defer doc.deinit();
    try testing.expectEqual(LineEnding.lf, doc.line_ending);
    try expectText(&doc, src);
    const out = try doc.materialize(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "document mixed endings pick the majority, lone CR preserved" {
    var doc = try Document.initFromBytes(testing.allocator, "a\r\nb\r\nc\nd\rx");
    defer doc.deinit();
    try testing.expectEqual(LineEnding.crlf, doc.line_ending);
    try expectText(&doc, "a\nb\nc\nd\rx");
    const out = try doc.materialize(testing.allocator);
    defer testing.allocator.free(out);
    // Materialize normalizes every logical newline to the style.
    try testing.expectEqualStrings("a\r\nb\r\nc\r\nd\rx", out);
}

test "document CRLF edits round-trip through materialize" {
    var doc = try Document.initFromBytes(testing.allocator, "x\r\ny");
    defer doc.deinit();
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(testing.allocator);
    try tx.addInsert(testing.allocator, 2, "mid\n");
    _ = try doc.applyTransaction(&tx);
    const out = try doc.materialize(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("x\r\nmid\r\ny", out);
}

test "document multi-edit transaction is atomic and pre-offset based" {
    var doc = try Document.initFromBytes(testing.allocator, "0123456789");
    defer doc.deinit();
    var tx = tr.Transaction.init(0);
    defer tx.deinit(testing.allocator);
    try tx.addReplace(testing.allocator, 1, 2, "AB"); // "12" -> "AB"
    try tx.addInsert(testing.allocator, 5, "X");
    try tx.addDelete(testing.allocator, 8, 1); // deletes "8"
    const rev = try doc.applyTransaction(&tx);
    try testing.expectEqual(@as(u64, 1), rev);
    try expectText(&doc, "0AB34X5679");
    try testing.expect(doc.isDirty());
}

test "document a frozen placeholder refuses every edit" {
    const alloc = testing.allocator;
    var doc = Document.initEmpty(alloc);
    defer doc.deinit();
    doc.frozen = true;
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(alloc);
    try tx.addInsert(alloc, 0, "typed");
    try testing.expectError(error.Frozen, doc.applyTransaction(&tx));
    try expectText(&doc, "");
    try testing.expect(!doc.isDirty());
    doc.frozen = false;
    _ = try doc.applyTransaction(&tx);
    try expectText(&doc, "typed");
}

test "document revision mismatch is rejected" {
    var doc = try Document.initFromBytes(testing.allocator, "abc");
    defer doc.deinit();
    var tx = tr.Transaction.init(7);
    defer tx.deinit(testing.allocator);
    try tx.addInsert(testing.allocator, 0, "x");
    try testing.expectError(Error.RevisionMismatch, doc.applyTransaction(&tx));
}

test "document undo and redo restore exact text" {
    var doc = try Document.initFromBytes(testing.allocator, "hello world");
    defer doc.deinit();
    var tx = tr.Transaction.init(0);
    defer tx.deinit(testing.allocator);
    try tx.addReplace(testing.allocator, 0, 5, "goodbye");
    try tx.addDelete(testing.allocator, 5, 1); // the space
    _ = try doc.applyTransaction(&tx);
    try expectText(&doc, "goodbyeworld");

    _ = try doc.undo();
    try expectText(&doc, "hello world");
    try testing.expect(!doc.canUndo());
    _ = try doc.redo();
    try expectText(&doc, "goodbyeworld");
    _ = try doc.undo();
    try expectText(&doc, "hello world");
    try testing.expectError(Error.NothingToUndo, doc.undo());
}

fn typeChar(doc: *Document, offset: usize, ch: []const u8) !void {
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(testing.allocator);
    try tx.addInsert(testing.allocator, offset, ch);
    _ = try doc.applyTransaction(&tx);
}

test "document typing coalesces into one undo unit" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    for ("hello", 0..) |_, i| try typeChar(&doc, i, "hello"[i .. i + 1]);
    try expectText(&doc, "hello");
    try testing.expectEqual(@as(usize, 1), doc.undo_stack.items.len);
    _ = try doc.undo();
    try expectText(&doc, "");
    _ = try doc.redo();
    try expectText(&doc, "hello");
}

test "document whitespace after word breaks the undo group" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    const input = "hi there";
    for (input, 0..) |_, i| try typeChar(&doc, i, input[i .. i + 1]);
    // Groups: "hi", " there" (space after non-space starts a new group).
    try testing.expectEqual(@as(usize, 2), doc.undo_stack.items.len);
    _ = try doc.undo();
    try expectText(&doc, "hi");
    _ = try doc.undo();
    try expectText(&doc, "");
}

test "document breakUndoGroup splits typing" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    try typeChar(&doc, 0, "a");
    try typeChar(&doc, 1, "b");
    doc.breakUndoGroup();
    try typeChar(&doc, 2, "c");
    try testing.expectEqual(@as(usize, 2), doc.undo_stack.items.len);
    _ = try doc.undo();
    try expectText(&doc, "ab");
}

test "document non-contiguous typing does not coalesce" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    try typeChar(&doc, 0, "a");
    try typeChar(&doc, 1, "b");
    try typeChar(&doc, 0, "z"); // typed elsewhere
    try testing.expectEqual(@as(usize, 2), doc.undo_stack.items.len);
    _ = try doc.undo();
    try expectText(&doc, "ab");
}

test "document multibyte typed codepoints coalesce" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    try typeChar(&doc, 0, "\u{e9}"); // é (2 bytes)
    try typeChar(&doc, 2, "\u{e8}"); // è
    try testing.expectEqual(@as(usize, 1), doc.undo_stack.items.len);
    _ = try doc.undo();
    try expectText(&doc, "");
}

test "document applyTransaction clears redo and typing continues correctly after undo" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    try typeChar(&doc, 0, "a");
    _ = try doc.undo();
    try testing.expect(doc.canRedo());
    try typeChar(&doc, 0, "b");
    try testing.expect(!doc.canRedo());
    try expectText(&doc, "b");
    // The pre-undo group must not have been extended.
    _ = try doc.undo();
    try expectText(&doc, "");
}

test "document undo hands back the edits it applied" {
    var doc = try Document.initFromBytes(testing.allocator, "hello world");
    defer doc.deinit();
    var tx = tr.Transaction.init(0);
    defer tx.deinit(testing.allocator);
    try tx.addReplace(testing.allocator, 0, 5, "goodbye");
    _ = try doc.applyTransaction(&tx);
    try expectText(&doc, "goodbye world");

    const change = try doc.undo();
    try testing.expectEqual(@as(usize, 1), change.edits.len);
    // Inverse of "replace [0,5) with 7 bytes" is "replace [0,7) with
    // hello", in the coordinates the undo was applied in.
    try testing.expectEqual(@as(usize, 0), change.edits[0].offset);
    try testing.expectEqual(@as(usize, 7), change.edits[0].deleted_len);
    try testing.expectEqualStrings("hello", change.edits[0].inserted);
    // A position after the edit maps back correctly.
    try testing.expectEqual(@as(usize, 10), tr.mapOffset(change.edits, 12, .other));

    const rechange = try doc.redo();
    try testing.expectEqual(@as(usize, 5), rechange.edits[0].deleted_len);
    try testing.expectEqualStrings("goodbye", rechange.edits[0].inserted);
    try testing.expect(rechange.restore == null);
}

test "document undo restores the recorded pre-edit selection" {
    var doc = try Document.initFromBytes(testing.allocator, "abcdef");
    defer doc.deinit();
    var tx = tr.Transaction.init(0);
    defer tx.deinit(testing.allocator);
    try tx.addReplace(testing.allocator, 1, 3, "X");
    const before = [_]Selection{.{ .anchor = 1, .head = 4 }};
    _ = try doc.applyTransactionSel(&tx, .{ .sels = &before, .primary = 0 });
    try expectText(&doc, "aXef");

    const change = try doc.undo();
    const restore = change.restore orelse return error.TestExpectedRestore;
    try testing.expectEqual(@as(usize, 1), restore.sels.len);
    try testing.expectEqual(@as(usize, 1), restore.sels[0].anchor);
    try testing.expectEqual(@as(usize, 4), restore.sels[0].head);

    // The snapshot survives a redo → undo round trip.
    _ = try doc.redo();
    const again = try doc.undo();
    const restore2 = again.restore orelse return error.TestExpectedRestore;
    try testing.expectEqual(@as(usize, 4), restore2.sels[0].head);
}

test "document coalesced typing keeps the group's FIRST selection" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    for ("abc", 0..) |_, i| {
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(testing.allocator);
        try tx.addInsert(testing.allocator, i, "abc"[i .. i + 1]);
        const before = [_]Selection{Selection.caret(i)};
        _ = try doc.applyTransactionSel(&tx, .{ .sels = &before, .primary = 0 });
    }
    try testing.expectEqual(@as(usize, 1), doc.undo_stack.items.len);
    const change = try doc.undo();
    const restore = change.restore orelse return error.TestExpectedRestore;
    try testing.expectEqual(@as(usize, 0), restore.sels[0].head);
}

test "document markSaved clears dirty" {
    var doc = try Document.initFromBytes(testing.allocator, "x");
    defer doc.deinit();
    try testing.expect(!doc.isDirty());
    try typeChar(&doc, 1, "y");
    try testing.expect(doc.isDirty());
    doc.markSaved();
    try testing.expect(!doc.isDirty());
}

test "document undoing back to the saved text reads clean" {
    var doc = try Document.initFromBytes(testing.allocator, "base");
    defer doc.deinit();
    var tx = tr.Transaction.init(doc.revision);
    defer tx.deinit(testing.allocator);
    try tx.addReplace(testing.allocator, 0, 4, "saved");
    _ = try doc.applyTransaction(&tx);
    doc.markSaved();
    try testing.expect(!doc.isDirty());

    var tx2 = tr.Transaction.init(doc.revision);
    defer tx2.deinit(testing.allocator);
    try tx2.addInsert(testing.allocator, 5, " later");
    _ = try doc.applyTransaction(&tx2);
    try testing.expect(doc.isDirty());
    _ = try doc.undo();
    // Revisions only grow, but the history position is the saved one.
    try testing.expect(!doc.isDirty());
    _ = try doc.undo();
    try testing.expect(doc.isDirty());
    _ = try doc.redo();
    try testing.expect(!doc.isDirty());
    _ = try doc.redo();
    try testing.expect(doc.isDirty());
}

test "document a save in the middle of a typed word stays exact" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    try typeChar(&doc, 0, "a");
    doc.markSaved();
    // Coalesces into the SAME undo entry, yet the content moved on.
    try typeChar(&doc, 1, "b");
    try testing.expectEqual(@as(usize, 1), doc.undo_stack.items.len);
    try testing.expect(doc.isDirty());
    // Undo drops the whole group: "" is not what was saved either.
    _ = try doc.undo();
    try testing.expect(doc.isDirty());
}

test "document a new edit after undo never matches the saved state again" {
    var doc = Document.initEmpty(testing.allocator);
    defer doc.deinit();
    try typeChar(&doc, 0, "x");
    doc.markSaved();
    _ = try doc.undo();
    try testing.expect(doc.isDirty());
    // Same TEXT as the save, but a different history branch: dirty is
    // conservative there, never optimistic.
    try typeChar(&doc, 0, "x");
    try testing.expect(doc.isDirty());
    doc.markSaved();
    try testing.expect(!doc.isDirty());
}

test "document a save that raced an edit marks the snapshotted state" {
    var doc = try Document.initFromBytes(testing.allocator, "v1");
    defer doc.deinit();
    try typeChar(&doc, 2, "!");
    const st = doc.state();
    const rev = doc.revision;
    // The user keeps typing while the write is in flight.
    doc.breakUndoGroup();
    try typeChar(&doc, 3, "?");
    doc.markStateSaved(st, rev);
    try testing.expect(doc.isDirty());
    try testing.expect(doc.revision != doc.saved_revision);
    _ = try doc.undo();
    try testing.expect(!doc.isDirty());
}

test "document a recovered buffer cannot be undone into a clean state" {
    var doc = try Document.initFromBytes(testing.allocator, "recovered");
    defer doc.deinit();
    doc.markUnsaved();
    try testing.expect(doc.isDirty());
    try typeChar(&doc, 0, "!");
    _ = try doc.undo();
    try testing.expect(doc.isDirty());
}

test "document initVerbatim keeps every byte of a crash snapshot" {
    // An LF buffer into which CRLF text was pasted: detectStyle counts
    // 3 CRLF against 2 lone LF and answers .crlf, so initFromBytes
    // strips those CRs — recovery silently deleting unsaved work.
    const snapshot = "a\nb\nx\r\ny\r\nz\r\n";
    var sniffed = try Document.initFromBytes(testing.allocator, snapshot);
    defer sniffed.deinit();
    const lost = try sniffed.textAlloc(testing.allocator);
    defer testing.allocator.free(lost);
    try testing.expectEqualStrings("a\nb\nx\ny\nz\n", lost);

    var kept = try Document.initVerbatim(testing.allocator, snapshot, .lf);
    defer kept.deinit();
    const text = try kept.textAlloc(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(snapshot, text);
    try testing.expectEqual(LineEnding.lf, kept.line_ending);

    // The style comes from the caller; a CRLF document's snapshot is
    // already LF-normalized and materializes back to CRLF.
    var crlf = try Document.initVerbatim(testing.allocator, "p\nq\n", .crlf);
    defer crlf.deinit();
    const out = try crlf.materialize(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("p\r\nq\r\n", out);
}

test "document a history append that fails frees the kept selection and drops the typing group" {
    // The pre-edit selection is duped BEFORE the undo entry is pushed,
    // and a typing group names the entry on top of the stack: a failed
    // push must not leak the one or leave the other aimed at a
    // previous, unrelated group.
    var idx: usize = 0;
    while (idx < 60) : (idx += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = idx });
        const a = failing.allocator();
        var doc = Document.initFromBytes(a, "ab") catch continue;
        defer doc.deinit();
        const sels = [_]Selection{.{ .anchor = 2, .head = 2 }};
        var tx = tr.Transaction.init(doc.revision);
        defer tx.deinit(a);
        tx.addInsert(a, 2, "c") catch continue;
        _ = doc.applyTransactionSel(&tx, .{ .sels = &sels, .primary = 0 }) catch {
            try testing.expect(doc.typing == null);
            continue;
        };
    }
}

const CountingObserver = struct {
    calls: usize = 0,

    fn onEdits(ctx: *anyopaque, _: *const Document, _: []const tr.Edit) void {
        const self: *CountingObserver = @ptrCast(@alignCast(ctx));
        self.calls += 1;
    }

    fn observer(self: *CountingObserver) EditObserver {
        return .{ .ctx = @ptrCast(self), .before_apply = onEdits };
    }
};

test "document re-registering an observer replaces it instead of duplicating" {
    // A slot freed by removeObserver sits BEFORE a still-registered
    // context; taking it on re-registration would leave that context in
    // two slots and deliver every edit to it twice.
    var doc = try Document.initFromBytes(testing.allocator, "abc");
    defer doc.deinit();
    var first = CountingObserver{};
    var second = CountingObserver{};
    doc.addObserver(first.observer());
    doc.addObserver(second.observer());
    doc.removeObserver(@ptrCast(&first));
    doc.addObserver(second.observer());

    var occupied: usize = 0;
    for (doc.observers) |slot| {
        if (slot != null) occupied += 1;
    }
    try testing.expectEqual(@as(usize, 1), occupied);

    try typeChar(&doc, doc.revision, "z");
    try testing.expectEqual(@as(usize, 1), second.calls);
}

test "document markUnsaved makes a freshly built buffer dirty" {
    var doc = try Document.initFromBytes(testing.allocator, "recovered text");
    defer doc.deinit();
    try testing.expect(!doc.isDirty());
    doc.markUnsaved();
    try testing.expect(doc.isDirty());
    // Still editable, and a save afterwards clears it again.
    try typeChar(&doc, doc.revision, "!");
    try testing.expect(doc.isDirty());
    doc.markSaved();
    try testing.expect(!doc.isDirty());
}
