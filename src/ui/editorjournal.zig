//! Crash recovery for the editor face: the debounced journal writer and
//! the once-per-process recovery offer. editor/journal.zig owns the
//! record format and the flock-based crash predicate.
//!
//! ## The write never runs on the main thread
//!
//! A dirty buffer is snapshotted every `DEBOUNCE_MS`, and a snapshot is
//! up to 64 MiB of hashing, JSON framing and an fsync'd atomic replace.
//! The main thread only takes the owned copy (`Handle.snapshot`); a
//! detached worker writes it and hands back through `g_idle_add`. The
//! worker touches nothing but its `Snapshot` and the slot's `abandon`
//! flag. Unchanged content is skipped cheaply: a tick compares the
//! document's history STATE with the last one written, so an idle
//! buffer, or one undone and redone back to the same text, costs nothing.
//!
//! ## A slot outlives its document while a write is in flight
//!
//! Closing a tab (or saving it clean) while its snapshot is on a worker
//! must not race the worker's rename: the record would be recreated
//! after the discard and offered as unsaved work next launch. So the
//! slot is heap memory the in-flight job co-owns: `release` and `onClean`
//! only MARK it, set `abandon` (the worker then unlinks what it just
//! wrote), and the handback finishes the discard or the clear. A quit
//! nobody confirmed (`keep_unsaved`) is the exception: no handback will
//! run, so `keep` waits for the worker and writes the newest text itself.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;
const openfile = @import("editorfile.zig");
const Document = @import("../editor/document.zig").Document;
const journal = @import("../editor/journal.zig");
const sel_mod = @import("../editor/selection.zig");
const Selection = sel_mod.Selection;
const paths = @import("../filebrowser/paths.zig");
const confirm = @import("confirm.zig");
const env = @import("../util/env.zig");
const pathz = @import("../util/pathz.zig");

/// Debounce between snapshots of a dirty buffer. Long enough that typing
/// never pays for it, short enough that a crash costs a second.
const DEBOUNCE_MS = 1500;
pub const DEBOUNCE_ENV = "SKETERM_EDITOR_JOURNAL_MS";
/// Records nobody claimed within a week of being offered are dropped.
const MAX_AGE_MS: i64 = 7 * 24 * 60 * 60 * 1000;

/// The recovery offer is per PROCESS, not per face: several editor faces
/// must not each open the same records.
var recovery_offered: bool = false;
/// On while a restart opens its windows, each with the texts it had: what none of them took is offered after.
pub var hold_offer: bool = false;

/// Set by main around the teardown of windows nobody agreed to close (a signal, a logout): what their dirty tabs
/// hold is then kept for the next launch, as after a crash.
pub var keep_unsaved: bool = false;
/// How long such a quit waits for a snapshot already on its way to disk.
const QUIT_WAIT_MS: i64 = 5000;

/// One document's journal record, co-owned by an in-flight write.
pub const Slot = struct {
    handle: journal.Handle,
    /// A write is on a worker; the handback finishes what is pending.
    in_flight: bool = false,
    /// The worker has not finished with the record file. Clears before `in_flight`, which needs the main loop.
    writing: std.atomic.Value(bool) = .init(false),
    /// `keep` took the handle; the handback only frees the slot.
    kept: bool = false,
    /// The tab went away (or recovery was switched off) mid-write.
    discard_pending: bool = false,
    /// The buffer went clean mid-write.
    clear_pending: bool = false,
    /// The save changed the disk baseline while this snapshot was out.
    outdated: bool = false,
    /// Read by the worker after its rename: the snapshot it wrote is no
    /// longer wanted, so it unlinks it itself.
    abandon: std.atomic.Value(bool) = .init(false),

    fn destroy(self: *Slot) void {
        std.heap.c_allocator.destroy(self);
    }
};

const WriteJob = struct {
    slot: *Slot,
    snap: journal.Snapshot,
    /// History state the snapshot holds.
    state: u64,
    ok: bool = false,

    fn destroy(self: *WriteJob) void {
        self.snap.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

fn writeThread(job: *WriteJob) void {
    if (job.snap.write()) |_| {
        job.ok = true;
        if (job.slot.abandon.load(.acquire)) pathz.unlinkPath(job.snap.rec_path);
    } else |_| {}
    job.slot.writing.store(false, .release);
    _ = c.g_idle_add(@ptrCast(&writeIdle), @ptrCast(job));
}

/// Main thread: finish whatever was marked while the write was out.
fn writeIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const job = cast.userData(WriteJob, user);
    defer job.destroy();
    const slot = job.slot;
    slot.in_flight = false;
    if (slot.kept) {
        slot.destroy();
        return 0;
    }
    if (slot.discard_pending) {
        slot.handle.discard();
        slot.destroy();
        return 0;
    }
    if (slot.clear_pending) {
        slot.clear_pending = false;
        slot.abandon.store(false, .release);
        slot.handle.clear();
        return 0;
    }
    if (job.ok and !slot.outdated) slot.handle.noteWritten(job.state);
    slot.outdated = false;
    return 0;
}

/// Arm the debounce after any edit. No-op when it is already running or
/// the feature is off.
pub fn arm(view: *EditorView) void {
    if (!view.crash_recovery or view.journal_timer != 0) return;
    view.journal_timer = c.g_timeout_add(@intCast(env.millis(DEBOUNCE_ENV, DEBOUNCE_MS)), @ptrCast(&onTimer), @ptrCast(view));
}

pub fn stopTimer(view: *EditorView) void {
    if (view.journal_timer != 0) {
        _ = c.g_source_remove(view.journal_timer);
        view.journal_timer = 0;
    }
}

fn onTimer(user: ?*anyopaque) callconv(.c) c.gboolean {
    const view = cast.userData(EditorView, user);
    var any = false;
    for (view.tabs.items) |t| {
        if (tick(view, t)) any = true;
    }
    if (!any) {
        view.journal_timer = 0;
        return 0;
    }
    return 1;
}

/// One tab's snapshot decision. True while the tab still wants the timer
/// running.
pub fn tick(view: *EditorView, tab: *ETab) bool {
    if (!view.crash_recovery) {
        release(tab);
        return false;
    }
    if (!tab.isDirty()) {
        onClean(view, tab);
        return false;
    }
    // Given up on (too large): nothing more to do for this tab, so it
    // must not keep the timer spinning either.
    if (tab.file.journal_off) return false;
    if (tab.file.loading) return true;
    const slot = slotOf(tab) catch |err| {
        if (err == error.OutOfMemory) return true;
        tab.file.journal_off = true;
        return false;
    };
    // One write at a time per slot; the next tick takes the newest state.
    if (slot.in_flight) return true;
    const state = tab.doc.state();
    if (!slot.handle.shouldWrite(state)) return true;

    const snap = snapshotOf(slot, tab) catch |e| {
        if (e == journal.Error.BufferTooLarge) {
            tab.file.journal_off = true;
            view.setStatusText("Buffer too large for crash recovery \u{2014} save often.");
            return false;
        }
        return true;
    };
    const job = std.heap.c_allocator.create(WriteJob) catch {
        var s = snap;
        s.deinit();
        return true;
    };
    job.* = .{ .slot = slot, .snap = snap, .state = state };
    slot.outdated = false;
    slot.in_flight = true;
    slot.writing.store(true, .release);
    const thread = std.Thread.spawn(.{}, writeThread, .{job}) catch {
        slot.in_flight = false;
        slot.writing.store(false, .release);
        job.destroy();
        return true;
    };
    thread.detach();
    return true;
}

/// The tab's slot, opened on first use.
fn slotOf(tab: *ETab) !*Slot {
    if (tab.file.journal) |slot| return slot;
    const slot = try std.heap.c_allocator.create(Slot);
    errdefer slot.destroy();
    slot.* = .{ .handle = try journal.open(tab.file.alloc, tab.file.spec orelse "") };
    tab.file.journal = slot;
    return slot;
}

fn snapshotOf(slot: *Slot, tab: *ETab) !journal.Snapshot {
    var hdr = journal.Header{
        .spec = tab.file.spec orelse "",
        .remote = if (tab.file.spec) |s| paths.parseSpec(s).host != null else false,
        .cursor = @intCast(tab.sels.primary().head),
        .kept = tab.view.keeps_text,
    };
    hdr.setBaseline(tab.file.disk);
    return slot.handle.snapshot(std.heap.c_allocator, tab.doc, hdr);
}

/// The name of the record that holds, or will hold, this dirty tab's text; null when it has none.
pub fn keyOf(tab: *ETab) ?[]const u8 {
    if (!tab.view.crash_recovery or tab.file.journal_off) return null;
    return (slotOf(tab) catch return null).handle.key;
}

/// The tab of `view`'s window whose text is kept in the record `key`.
pub fn tabOfRecord(view: *EditorView, key: []const u8) ?*ETab {
    var views: [ev.MAX_PEERS]*EditorView = undefined;
    for (views[0..view.siblings(&views)]) |v| for (v.tabs.items) |t| {
        const slot = t.file.journal orelse continue;
        if (std.mem.eql(u8, slot.handle.key, key)) return t;
    };
    return null;
}

/// Write the tab's newest text now and wait for it, so that a caller can still ask when that fails.
pub fn store(tab: *ETab) !void {
    if (!tab.view.crash_recovery) return error.RecoveryOff;
    const slot = try slotOf(tab);
    const deadline = clock.nowMs() + QUIT_WAIT_MS;
    while (slot.writing.load(.acquire)) {
        // Its snapshot is at most a tick old, and writing beside it could leave either.
        if (clock.nowMs() >= deadline) return error.DiskBusy;
        _ = c.usleep(1000);
    }
    if (!isStored(tab)) {
        var snap = try snapshotOf(slot, tab);
        defer snap.deinit();
        try snap.write();
    }
    slot.handle.noteWritten(tab.doc.state());
    // The handback of a write that has ended must not take the older state for the one on disk.
    slot.outdated = slot.in_flight;
}

/// Whether the record holds exactly what the tab shows.
pub fn isStored(tab: *ETab) bool {
    const slot = tab.file.journal orelse return false;
    return !slot.in_flight and !slot.handle.shouldWrite(tab.doc.state());
}

/// The tab is in another editor now, which may say something else in its records.
pub fn onMoved(tab: *ETab) void {
    if (tab.file.journal) |slot| {
        slot.handle.written_state = null;
        slot.outdated = slot.in_flight;
    }
    if (tab.isDirty()) arm(tab.view);
}

/// Every record is written again: what they say beside the text (`Header.kept`) changed.
pub fn rewriteAll(view: *EditorView) void {
    for (view.tabs.items) |t| {
        const slot = t.file.journal orelse continue;
        slot.handle.written_state = null;
        slot.outdated = slot.in_flight;
    }
    arm(view);
}

/// A racing edit may already be journaled against the previous path or disk baseline.
pub fn onSaved(view: *EditorView, tab: *ETab) void {
    if (!tab.isDirty()) return onClean(view, tab);
    if (tab.file.journal) |slot| {
        slot.handle.written_state = null;
        slot.outdated = slot.in_flight;
    }
    arm(view);
}

/// The buffer is clean (saved, reloaded, undone back to the saved text):
/// the record goes, the lock stays so the slot is still ours when the
/// buffer goes dirty again.
pub fn onClean(view: *EditorView, tab: *ETab) void {
    _ = view;
    if (tab.isDirty()) return;
    const slot = tab.file.journal orelse return;
    if (slot.in_flight) {
        slot.clear_pending = true;
        slot.abandon.store(true, .release);
        return;
    }
    slot.handle.clear();
}

/// The document is going away (its last tab closes, a clean quit, recovery switched off):
/// the record and the lock go. Closing is exactly the "no crash
/// happened" case, unless nobody was asked (`keep_unsaved`) or the
/// editor's own window keeps its text (`closing_keeps`).
pub fn release(tab: *ETab) void {
    if ((keep_unsaved or tab.view.closing_keeps) and tab.view.crash_recovery and tab.isDirty()) return keep(tab);
    const slot = tab.file.journal orelse return;
    tab.file.journal = null;
    if (slot.in_flight) {
        slot.discard_pending = true;
        slot.abandon.store(true, .release);
        return;
    }
    slot.handle.discard();
    slot.destroy();
}

/// Leave the tab's newest text on disk, unlocked, for the next launch. Synchronous: the process may be
/// about to exit and no handback will run.
fn keep(tab: *ETab) void {
    store(tab) catch |err|
        std.debug.print("sketerm: unsaved text of {s} not kept: {s}\n", .{ tab.title(), @errorName(err) });
    const slot = tab.file.journal orelse return;
    tab.file.journal = null;
    slot.handle.release();
    if (slot.in_flight) slot.kept = true else slot.destroy();
}

// ======================================================================
// The startup offer
// ======================================================================

/// The crash-recovery offer. Same shape as the external-change banner
/// (inline, dismissible, never modal) because it is the same kind of
/// news: something happened to your files while you were not looking,
/// and only you can decide what to do about it.
pub fn buildBanner(view: *EditorView) void {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(row, "toolbar");
    c.gtk_widget_add_css_class(row, "accent");
    c.gtk_widget_set_margin_start(row, 6);
    c.gtk_widget_set_margin_end(row, 6);
    c.gtk_widget_set_margin_top(row, 2);
    c.gtk_widget_set_margin_bottom(row, 2);
    c.gtk_widget_set_visible(row, 0);

    const icon = c.gtk_image_new_from_icon_name("document-revert-symbolic");
    c.gtk_box_append(@ptrCast(row), icon);

    const label = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_box_append(@ptrCast(row), label);
    view.recover_label = @ptrCast(@alignCast(label));

    const recover_btn = c.gtk_button_new_with_label("Recover");
    c.gtk_widget_add_css_class(recover_btn, "suggested-action");
    c.gtk_widget_set_tooltip_text(recover_btn, "Open each unsaved buffer in a tab, still unsaved");
    _ = c.g_signal_connect_data(recover_btn, "clicked", @ptrCast(&onRecoverClicked), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(row), recover_btn);

    const discard_btn = c.gtk_button_new_with_label("Discard");
    c.gtk_widget_add_css_class(discard_btn, "destructive-action");
    c.gtk_widget_set_tooltip_text(discard_btn, "Delete these snapshots for good");
    _ = c.g_signal_connect_data(discard_btn, "clicked", @ptrCast(&onDiscardClicked), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(row), discard_btn);

    const later = c.gtk_button_new_from_icon_name("window-close-symbolic");
    c.gtk_button_set_has_frame(@ptrCast(later), 0);
    c.gtk_widget_set_tooltip_text(later, "Not now \u{2014} the snapshots are kept");
    _ = c.g_signal_connect_data(later, "clicked", @ptrCast(&onLaterClicked), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(row), later);

    view.recover_box = row.?;
}

/// Prune stale records and offer whatever a previous run left behind.
/// Runs ONCE per process, from the first editor face.
pub fn offerRecovery(view: *EditorView) void {
    if (recovery_offered or hold_offer or !view.crash_recovery) return;
    recovery_offered = true;
    _ = journal.prune(view.allocator, MAX_AGE_MS) catch {};
    // Text of the editor's own window comes back by itself, in that window. Only with its session switched off
    // is it offered, there, and even then it never counts as offered: that would let it age out.
    const kept_too = view.pane == null and !view.keeps_text;
    const entries = listOnly(view.allocator, if (kept_too) .all else .others) catch return;
    if (entries.len == 0) {
        journal.freeEntries(view.allocator, entries);
        return;
    }
    for (entries) |e| if (!e.header.kept) journal.noteOffered(view.allocator, e.key);
    view.recovery = entries;
    updateBanner(view);
}

const Which = enum { all, kept, others };

fn listOnly(alloc: std.mem.Allocator, which: Which) ![]journal.Entry {
    const entries = try journal.list(alloc);
    if (which == .all) return entries;
    defer alloc.free(entries);
    var out: std.ArrayList(journal.Entry) = .empty;
    errdefer out.deinit(alloc);
    // Reserved first, so that no entry is lost half way.
    try out.ensureTotalCapacityPrecise(alloc, entries.len);
    for (entries) |*e| {
        if (e.header.kept == (which == .kept)) out.appendAssumeCapacity(e.*) else e.deinit(alloc);
    }
    return out.toOwnedSlice(alloc);
}

/// Open every unsaved text of the editor's own windows that no window has, oldest first. Answers the last tab,
/// null when there was none; the caller shows one.
pub fn claimKept(view: *EditorView) ?*ETab {
    if (!view.keeps_text or hold_offer) return null;
    const entries = listOnly(view.allocator, .kept) catch return null;
    defer journal.freeEntries(view.allocator, entries);
    var last: ?*ETab = null;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const tab = takeBack(view, entries[i].key) orelse continue;
        tab.file.restored = true;
        last = tab;
    }
    if (last != null) view.probeNow();
    return last;
}

pub fn dropRecovery(view: *EditorView) void {
    if (view.recovery.len == 0) return;
    journal.freeEntries(view.allocator, view.recovery);
    view.recovery = &.{};
}

/// The offer's sentence: how many buffers, how long ago, and which.
pub fn bannerText(buf: *[320:0]u8, entries: []const journal.Entry, now_ms: i64) [:0]const u8 {
    var names: [180]u8 = undefined;
    var n: usize = 0;
    for (entries, 0..) |e, i| {
        const name = recoveryName(e.header.spec);
        const sep: []const u8 = if (i == 0) "" else ", ";
        if (n + sep.len + name.len + 4 > names.len) {
            const more = std.fmt.bufPrint(names[n..], ", ...", .{}) catch break;
            n += more.len;
            break;
        }
        @memcpy(names[n .. n + sep.len], sep);
        n += sep.len;
        @memcpy(names[n .. n + name.len], name);
        n += name.len;
    }
    return std.fmt.bufPrintSentinel(
        buf,
        "{d} unsaved buffer(s) from a previous session ({s}), last changed {s}: {s}",
        .{
            entries.len,
            if (entries.len == 1) "one editor" else "earlier editors",
            agoText(now_ms, if (entries.len > 0) entries[0].header.updated_ms else now_ms),
            names[0..n],
        },
        0,
    ) catch "Unsaved buffers from a previous session are recoverable.";
}

fn updateBanner(view: *EditorView) void {
    if (view.widgets_dead) return;
    if (view.recovery.len == 0) {
        c.gtk_widget_set_visible(view.recover_box, 0);
        return;
    }
    var buf: [320:0]u8 = undefined;
    const text = bannerText(&buf, view.recovery, clock.wallMs());
    c.gtk_label_set_text(view.recover_label, text.ptr);
    c.gtk_widget_set_visible(view.recover_box, 1);
}

fn recoveryName(spec: []const u8) []const u8 {
    if (spec.len == 0) return "Untitled";
    const loc = paths.parseSpec(spec);
    const base = std.fs.path.basename(loc.path);
    return if (base.len == 0) spec else base;
}

/// "in the last hour" for the banner. Wall clock, because that is what
/// the record carries and what the user recognises.
fn agoText(now_ms: i64, updated_ms: i64) []const u8 {
    const delta = @max(0, now_ms - updated_ms);
    const mins = @divTrunc(delta, 60_000);
    if (mins < 1) return "moments ago";
    if (mins < 60) return "in the last hour";
    const hours = @divTrunc(mins, 60);
    if (hours < 24) return "earlier today";
    return "over a day ago";
}

fn onRecoverClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    recoverAll(cast.userData(EditorView, user));
}

/// Take the offer: open every offered buffer, still unsaved.
pub fn recoverAll(view: *EditorView) void {
    const entries = view.recovery;
    view.recovery = &.{};
    defer journal.freeEntries(view.allocator, entries);
    var opened: usize = 0;
    var last: ?*ETab = null;
    for (entries) |e| {
        if (takeBack(view, e.key)) |tab| {
            opened += 1;
            last = tab;
        }
        // A record we FAILED to open stays on disk: the failure may be a
        // transient one (fd exhaustion, a permission blip) and deleting
        // it would throw the work away for good. `prune` ages genuinely
        // abandoned records out.
    }
    if (last) |tab| view.goTo(tab);
    updateBanner(view);
    var buf: [80:0]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, "Recovered {d} unsaved buffer(s).", .{opened}, 0) catch "Recovered.";
    view.setStatusText(msg.ptr);
    // Show whether each file moved on since the crash, rather than
    // writing anything back: the ordinary probe compares the recovered
    // baseline and raises the ordinary banner.
    view.probeNow();
}

/// Build one tab from the record `key`: the snapshot's bytes, its caret,
/// its line-ending style, still DIRTY, and the disk identity it was taken
/// against as the buffer's baseline. Shows nothing. Null when another
/// program has it or it cannot be read; the record then stays as it is.
/// A document that is open already may be in another half than `asked`.
pub fn takeBack(asked: *EditorView, key: []const u8) ?*ETab {
    var view = asked;
    const slot = std.heap.c_allocator.create(Slot) catch return null;
    var adopted = false;
    defer if (!adopted) slot.destroy();
    slot.* = .{ .handle = journal.reclaim(view.allocator, key) catch return null };
    defer if (!adopted) slot.handle.release();
    var rec = journal.read(view.allocator, key) catch return null;
    defer rec.deinit(view.allocator);

    // A layout placeholder can be adopted. A live edit, a save or a second
    // snapshot for the same path must survive separately as well.
    const spec = rec.header.spec;
    const existing = if (spec.len > 0) view.openTabOf(spec) else null;
    const separate = if (existing) |t| needsSeparateBuffer(t.isDirty(), t.file.loading, t.file.io_gen) else false;
    // The snapshot is in-memory text and the header already carries its
    // style: sniffing it again would classify an LF buffer that holds
    // pasted CRLF lines as CRLF and strip every one of those CRs out of
    // the work being recovered.
    var new_doc = Document.initVerbatim(
        view.allocator,
        rec.content,
        if (rec.header.crlf) .crlf else .lf,
    ) catch return null;
    new_doc.encoding = rec.header.textEncoding();
    new_doc.markUnsaved();
    const target = if (separate) null else existing;
    const tab = target orelse view.addTab(if (separate or spec.len == 0) null else spec) orelse {
        new_doc.deinit();
        return null;
    };
    view = tab.view;
    const file = tab.file;
    file.unread = false;
    if (file.loading) {
        file.io_gen = 0;
        file.loading = false;
        file.unloaded = false;
        file.keep_active = false;
        for (file.tabs()) |t| t.view.failDeferredEdits(t.id, "the document was replaced by a recovered buffer");
    }
    release(tab);
    tab.file.journal = slot;
    tab.file.journal_off = false;
    adopted = true;
    view.replaceDocument(tab, new_doc);
    tab.asleep = false;
    tab.layout.theme = view.theme;
    view.serveNewText(tab);
    for (file.tabs()) |t| if (!t.asleep) t.view.textIsThere(t);
    tab.file.disk_epoch += 1;
    tab.file.disk = if (separate) .{} else rec.header.baseline();
    tab.file.seen = tab.file.disk;
    const caret = @min(@as(usize, @intCast(rec.header.cursor)), tab.doc.rope.len());
    tab.sels.keepPrimaryOnly();
    tab.sels.sels.items[0] = Selection.caret(caret);
    view.refresh(tab);
    file.tellOthers(tab);
    view.ensureCaretVisible(tab);
    // The existing snapshot is already durable. A detached copy needs
    // a new header so its next recovery also opens as Untitled.
    // Neither does one that still says it belongs to nobody's session.
    if (!separate and rec.header.kept == view.keeps_text) slot.handle.noteWritten(tab.doc.state());
    arm(view);
    for (file.tabs()) |t| t.view.doAhead(t, .recovered);
    return tab;
}

fn onLaterClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(EditorView, user);
    // Only the offer goes away. The records stay on disk and are offered
    // again next launch — declining must never destroy work.
    dropRecovery(view);
    updateBanner(view);
}

fn onDiscardClicked(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(EditorView, user);
    if (view.recovery.len == 0) return;
    var body: [160:0]u8 = undefined;
    const b = std.fmt.bufPrintSentinel(
        &body,
        "{d} unsaved buffer(s) from a previous session will be deleted. This cannot be undone.",
        .{view.recovery.len},
        0,
    ) catch "These unsaved buffers will be deleted.";
    const ctx = std.heap.c_allocator.create(ev.DlgCtx) catch return;
    view.fence.ref();
    ctx.* = .{ .fence = view.fence, .tab_id = 0 };
    if (confirm.present(view.dialogParent(), .{
        .heading = "Discard recovered work?",
        .body = b.ptr,
        .responses = &.{
            .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
            .{ .id = "discard", .label = "Discard", .appearance = .destructive },
        },
    }, .{ .allocator = view.allocator, .cb = &onDiscardResponse, .ctx = @ptrCast(ctx) }) == null) ctx.destroy();
}

fn onDiscardResponse(user: ?*anyopaque, resp: []const u8) void {
    const ctx: *ev.DlgCtx = @ptrCast(@alignCast(user.?));
    defer ctx.destroy();
    // tab_id 0 never resolves to a tab, so this one uses the fence
    // directly: the records are the view's, not a tab's.
    const view = ctx.fence.viewIfAlive() orelse return;
    if (!std.mem.eql(u8, resp, "discard")) return;
    for (view.recovery) |e| journal.remove(view.allocator, e.key) catch {};
    dropRecovery(view);
    updateBanner(view);
    view.setStatusText("Discarded the recovered snapshots.");
}

// ======================================================================
// Tests
// ======================================================================

fn needsSeparateBuffer(dirty: bool, loading: bool, io_gen: u64) bool {
    return dirty or (!loading and io_gen != 0);
}

test "editorjournal: layout loads yield to recovery but unsaved and saving tabs survive" {
    try std.testing.expect(!needsSeparateBuffer(false, true, 1));
    try std.testing.expect(needsSeparateBuffer(true, false, 0));
    try std.testing.expect(needsSeparateBuffer(true, true, 2));
    try std.testing.expect(needsSeparateBuffer(false, false, 3));
}

test "editorjournal: the offer names buffers and says roughly when" {
    const t = std.testing;
    try t.expectEqualStrings("moments ago", agoText(100_000, 90_000));
    try t.expectEqualStrings("in the last hour", agoText(10 * 60_000, 0));
    try t.expectEqualStrings("earlier today", agoText(5 * 3_600_000, 0));
    try t.expectEqualStrings("over a day ago", agoText(30 * 3_600_000, 0));
    try t.expectEqualStrings("Untitled", recoveryName(""));
    try t.expectEqualStrings("main.zig", recoveryName("box:/src/main.zig"));
}

const QuitFixture = struct {
    view: EditorView,
    held: openfile.TestDoc,
    tab: *ETab,
    td: pathz.TempDir,
    env: @import("../util/env.zig").Saved = .{},

    fn init(self: *QuitFixture) !void {
        const a = std.testing.allocator;
        self.env = .{};
        self.td = pathz.TempDir.make("quit") orelse return error.SkipZigTest;
        try self.env.override("XDG_STATE_HOME", self.td.pathZ());
        self.view = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
        self.view.crash_recovery = true;
        try self.held.init(&self.view, "old");
        self.tab = &self.held.tab;
        self.tab.file.spec = @constCast("/tmp/quit.txt");
    }

    fn deinit(self: *QuitFixture) void {
        keep_unsaved = false;
        self.held.deinit();
        self.env.restore();
        self.td.remove();
    }

    fn edit(self: *QuitFixture, text: []const u8) !void {
        const a = std.testing.allocator;
        var tx = @import("../editor/transaction.zig").Transaction.init(self.tab.doc.revision);
        defer tx.deinit(a);
        try tx.addInsert(a, self.tab.doc.rope.len(), text);
        _ = try self.tab.doc.applyTransaction(&tx);
    }

    /// The text the next launch would offer, "" when it would offer nothing.
    fn expectOffered(want: []const u8) !void {
        const a = std.testing.allocator;
        const entries = try journal.list(a);
        defer journal.freeEntries(a, entries);
        if (want.len == 0) return std.testing.expectEqual(@as(usize, 0), entries.len);
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        var rec = try journal.read(a, entries[0].key);
        defer rec.deinit(a);
        try std.testing.expectEqualStrings(want, rec.content);
    }

    /// `writeThread` on a slow disk, without the handback.
    fn slowWrite(job: *WriteJob) void {
        _ = c.usleep(50_000);
        job.snap.write() catch {};
        job.slot.writing.store(false, .release);
    }
};

test "editorjournal: a quit nobody confirmed keeps the newest text" {
    var fx: QuitFixture = undefined;
    try fx.init();
    defer fx.deinit();
    keep_unsaved = true;
    // Typed so recently that no tick has opened a slot yet.
    try fx.edit(" new");
    release(fx.tab);
    try std.testing.expect(fx.tab.file.journal == null);
    try QuitFixture.expectOffered("old new");
}

test "editorjournal: an unconfirmed quit outlasts the snapshot already being written" {
    const a = std.testing.allocator;
    var fx: QuitFixture = undefined;
    try fx.init();
    defer fx.deinit();
    keep_unsaved = true;
    try fx.edit(" new");
    const slot = try std.heap.c_allocator.create(Slot);
    slot.* = .{ .handle = try journal.open(a, "/tmp/quit.txt"), .in_flight = true, .writing = .init(true) };
    fx.tab.file.journal = slot;
    const job = try std.heap.c_allocator.create(WriteJob);
    job.* = .{
        .slot = slot,
        .snap = try slot.handle.snapshot(std.heap.c_allocator, fx.tab.doc, .{ .spec = "/tmp/quit.txt" }),
        .state = fx.tab.doc.state(),
    };
    const worker = try std.Thread.spawn(.{}, QuitFixture.slowWrite, .{job});
    try fx.edit("er");
    release(fx.tab);
    worker.join();
    try QuitFixture.expectOffered("old newer");
    // The handback, should the main loop still run it, only frees the slot.
    _ = writeIdle(@ptrCast(job));
    try QuitFixture.expectOffered("old newer");
}

test "editorjournal: a confirmed close and a clean buffer leave no record behind" {
    var fx: QuitFixture = undefined;
    try fx.init();
    defer fx.deinit();
    for ([_]bool{ false, true }) |clean| {
        if (clean) fx.tab.doc.markSaved() else try fx.edit("x");
        keep_unsaved = clean;
        const slot = try std.heap.c_allocator.create(Slot);
        slot.* = .{ .handle = try journal.open(std.testing.allocator, "/tmp/quit.txt") };
        try slot.handle.write(.{ .spec = "/tmp/quit.txt", .revision = 9 }, "discarded");
        fx.tab.file.journal = slot;
        release(fx.tab);
        try QuitFixture.expectOffered("");
    }
}

test "editorjournal: what was typed while the file loaded goes into the recovered text, and saves nothing" {
    const a = std.testing.allocator;
    var fx: QuitFixture = undefined;
    try fx.init();
    defer fx.deinit();
    keep_unsaved = true;
    try fx.edit(" new");
    release(fx.tab);
    const entries = try journal.list(a);
    defer journal.freeEntries(a, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);

    try fx.view.tabs.append(a, fx.tab);
    defer fx.view.tabs.deinit(a);
    fx.tab.doc.markSaved();
    fx.tab.file.loading = true;
    fx.tab.doc.frozen = true;
    fx.tab.ahead.push(a, .{ .typed = "typed " });
    fx.tab.ahead.push(a, .{ .command = .save });
    defer fx.tab.ahead.deinit(a);
    try std.testing.expect(takeBack(&fx.view, entries[0].key) == fx.tab);
    const text = try fx.tab.doc.materialize(a);
    defer a.free(text);
    try std.testing.expectEqualStrings("typed old new", text);
    try std.testing.expect(!fx.tab.waits() and fx.tab.ahead.acts.items.len == 0);
    try std.testing.expect(fx.tab.isDirty() and fx.tab.file.saving_state == null and fx.tab.file.io_gen == 0);
    stopTimer(&fx.view);
    release(fx.tab);
}

test "editorjournal: a closing window keeps its text for itself, and nobody else is offered it" {
    const a = std.testing.allocator;
    var fx: QuitFixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.view.keeps_text = true;
    fx.view.closing_keeps = true;
    try fx.edit(" new");
    try store(fx.tab);
    try std.testing.expect(isStored(fx.tab));
    try fx.edit("er");
    try std.testing.expect(!isStored(fx.tab));
    release(fx.tab);
    try QuitFixture.expectOffered("old newer");
    const others = try listOnly(a, .others);
    defer journal.freeEntries(a, others);
    try std.testing.expectEqual(@as(usize, 0), others.len);
    const own = try listOnly(a, .kept);
    defer journal.freeEntries(a, own);
    try std.testing.expectEqual(@as(usize, 1), own.len);
}
