//! The session of the editor's own window: what was open is written while it is open and comes back at the next
//! start (`editor/session.zig` has the format and the rule that one window owns it).
//!
//! Unsaved text is the crash journal's (`editorjournal.zig`); this file only makes sure it is on disk BEFORE the
//! window goes, while there is still somebody to ask when it cannot be written. Every window of the editor keeps
//! its text this way, but only the owner's tabs are remembered. Text of another window goes to the owner when
//! that window closes, or waits for the next owner.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const session = @import("../editor/session.zig");
const model = @import("../editor/model.zig");
const editorview = @import("editorview.zig");
const EditorView = editorview.EditorView;
const ETab = editorview.ETab;
const editorjournal = @import("editorjournal.zig");
const env = @import("../util/env.zig");
const EditorWindow = @import("editorwin.zig").EditorWindow;

/// How long after a change the session is written: what a crash can cost.
const SAVE_DELAY_MS = 2000;
pub const SAVE_DELAY_ENV = "SKETERM_EDITOR_SESSION_MS";
/// How long a closing window waits for a write that is still running.
const QUIT_WAIT_MS: i64 = 5000;

/// The window that owns the session, in this program.
var owner: ?*EditorWindow = null;

/// One write at a time, on a worker: it syncs the disk. Global because the worker may outlive the window.
var writing: std.atomic.Value(bool) = .init(false);
var write_failed: std.atomic.Value(bool) = .init(false);

const Job = struct {
    path: []u8,
    bytes: []u8,

    fn run(self: *Job) void {
        const a = std.heap.c_allocator;
        session.write(self.path, self.bytes) catch |err| {
            std.debug.print("sketerm: editor session not saved: {s}\n", .{@errorName(err)});
            write_failed.store(true, .release);
        };
        a.free(self.path);
        a.free(self.bytes);
        a.destroy(self);
        writing.store(false, .release);
    }
};

pub const Keeper = struct {
    win: *EditorWindow,
    /// Set while this window owns the session.
    lock: ?session.Lock = null,
    timer: c_uint = 0,
    /// Hash of the last session written, so that moving a caret back and forth writes nothing.
    written: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    maximized: bool = false,

    /// Bring back what was open, if no other window has it. False when there is nothing to show.
    pub fn restore(self: *Keeper) bool {
        const a = self.win.allocator;
        self.lock = session.Lock.take(a) orelse return false;
        owner = self.win;
        var opened: usize = 0;
        if (session.load(a)) |loaded| {
            if (loaded) |parsed| {
                defer parsed.deinit();
                self.applySize(parsed.value);
                opened = self.win.openHalves(parsed.value);
            }
        } else |err| switch (err) {
            // Set aside; the text is in the journal and comes back below.
            session.Error.Damaged => {},
            else => {
                // Not ours to replace: this window goes on without a session.
                self.disown();
                self.win.view.setStatusText(if (err == session.Error.Newer)
                    "The last session was written by a newer version of sketerm. It is left alone."
                else
                    "The last session could not be read. It is left alone.");
                return false;
            },
        }
        if (editorjournal.claimKept(self.win.view)) |tab| {
            if (opened == 0) self.win.view.goTo(tab);
            opened += 1;
        }
        self.arm();
        return opened > 0;
    }

    pub fn applySize(self: *Keeper, was: session.State) void {
        const window: *c.GtkWindow = @ptrCast(@alignCast(self.win.window));
        if (was.width >= 200 and was.height >= 150)
            c.gtk_window_set_default_size(window, @intCast(@min(was.width, 16384)), @intCast(@min(was.height, 16384)));
        if (was.maximized) c.gtk_window_maximize(window);
    }

    /// Something changed: write the session soon.
    pub fn arm(self: *Keeper) void {
        if (self.lock == null or self.timer != 0) return;
        self.timer = c.g_timeout_add(@intCast(env.millis(SAVE_DELAY_ENV, SAVE_DELAY_MS)), @ptrCast(&onTimer), @ptrCast(self));
    }

    fn onTimer(user: ?*anyopaque) callconv(.c) c.gboolean {
        const self = cast.userData(Keeper, user);
        // Still writing the last one: look again in a moment.
        if (writing.load(.acquire)) return 1;
        self.timer = 0;
        if (write_failed.swap(false, .acq_rel)) self.written = 0;
        self.noteSize();
        const bytes = self.encoded() orelse return 0;
        const job = std.heap.c_allocator.create(Job) catch {
            std.heap.c_allocator.free(bytes);
            return 0;
        };
        job.* = .{ .bytes = bytes, .path = session.filePath(std.heap.c_allocator) catch {
            std.heap.c_allocator.free(bytes);
            std.heap.c_allocator.destroy(job);
            return 0;
        } };
        writing.store(true, .release);
        const thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
            job.run();
            return 0;
        };
        thread.detach();
        return 0;
    }

    pub fn noteSize(self: *Keeper) void {
        const window: *c.GtkWindow = @ptrCast(@alignCast(self.win.window));
        var w: c_int = 0;
        var h: c_int = 0;
        c.gtk_window_get_default_size(window, &w, &h);
        if (w > 0 and h > 0) {
            self.width = @intCast(w);
            self.height = @intCast(h);
        }
        self.maximized = c.gtk_window_is_maximized(window) != 0;
    }

    /// The documents, with the size of the last `noteSize`.
    pub fn state(self: *Keeper, arena: std.mem.Allocator) !session.State {
        var now = try self.win.halvesState(arena);
        now.width = self.width;
        now.height = self.height;
        now.maximized = self.maximized;
        return now;
    }

    /// The session as JSON (c_allocator), null when it is what was written last.
    fn encoded(self: *Keeper) ?[]u8 {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const bytes = session.encode(std.heap.c_allocator, self.state(arena.allocator()) catch return null) catch return null;
        const hash = std.hash.Wyhash.hash(0, bytes);
        if (hash == self.written) {
            std.heap.c_allocator.free(bytes);
            return null;
        }
        self.written = hash;
        return bytes;
    }

    /// Write the session before the window goes. Its size is taken while the window still has one.
    pub fn saveNow(self: *Keeper) !void {
        if (self.lock == null) return;
        const deadline = clock.nowMs() + QUIT_WAIT_MS;
        while (writing.load(.acquire) and clock.nowMs() < deadline) _ = c.usleep(1000);
        if (write_failed.swap(false, .acq_rel)) self.written = 0;
        const bytes = self.encoded() orelse return;
        defer std.heap.c_allocator.free(bytes);
        errdefer self.written = 0;
        const path = try session.filePath(std.heap.c_allocator);
        defer std.heap.c_allocator.free(path);
        try session.write(path, bytes);
    }

    /// The setting changed. Off forgets the session; on makes this window's documents the session.
    pub fn sync(self: *Keeper, on: bool) void {
        if (!on) {
            if (self.lock != null) session.forget(self.win.allocator);
            return self.disown();
        }
        if (self.lock != null or self.win.separate) return;
        self.lock = session.Lock.take(self.win.allocator) orelse return;
        owner = self.win;
        self.arm();
    }

    /// The window is being destroyed, by its user or by a quit. Its tabs still exist.
    pub fn windowGone(self: *Keeper) void {
        self.saveNow() catch |err|
            std.debug.print("sketerm: editor session not saved: {s}\n", .{@errorName(err)});
        if (self.timer != 0) _ = c.g_source_remove(self.timer);
        self.timer = 0;
        if (owner == self.win) owner = null;
    }

    fn disown(self: *Keeper) void {
        if (self.timer != 0) _ = c.g_source_remove(self.timer);
        self.timer = 0;
        if (owner == self.win) owner = null;
        if (self.lock) |lock| lock.release();
        self.lock = null;
    }

    /// After the tabs: their records are free again, so whoever takes the session next finds them.
    pub fn deinit(self: *Keeper) void {
        self.disown();
        // A quit destroys the owner too; what it would take now, the next start takes.
        if (owner != null and !editorjournal.keep_unsaved) _ = c.g_idle_add(@ptrCast(&onOtherClosed), null);
    }

    /// A window beside the owner closed: its unsaved text goes on in the owner.
    fn onOtherClosed(_: ?*anyopaque) callconv(.c) c.gboolean {
        claimStrays("Unsaved text of the window that closed is here now.");
        return 0;
    }
};

/// Unsaved text that no window has goes on in the owner, which says `why`.
pub fn claimStrays(why: [:0]const u8) void {
    const win = owner orelse return;
    const tab = editorjournal.claimKept(win.view) orelse return;
    win.view.goTo(tab);
    win.view.setStatusText(why);
}

/// Every unsaved document of `view` is written to the journal. The number that could not be.
pub fn storeAll(view: *EditorView) usize {
    var failed: usize = 0;
    for (view.tabs.items) |t| {
        // Words that wait for their text have no document to be stored with.
        if (t.waits()) failed += 1;
        if (!t.isDirty() or !t.speaks()) continue;
        editorjournal.store(t) catch |err| {
            std.debug.print("sketerm: unsaved text of {s} not kept: {s}\n", .{ t.title(), @errorName(err) });
            failed += 1;
        };
    }
    return failed;
}

/// What the session remembers of `view`: every document, notes without a file by their text. A note without
/// text is left out. A document both halves show is in both, by the same name.
pub fn halfState(view: *EditorView, arena: std.mem.Allocator) !model.PaneState {
    var files: std.ArrayList(model.FileState) = .empty;
    var active: u64 = 0;
    for (view.tabs.items) |t| {
        const key: []const u8 = if (t.isDirty()) editorjournal.keyOf(t) orelse "" else "";
        if (t.file.spec == null and key.len == 0) continue;
        if (t == view.active) active = files.items.len;
        var file = try editorview.fileState(t, arena);
        file.text = try arena.dupe(u8, key);
        file.used = t.last_used;
        try files.append(arena, file);
    }
    return .{ .files = files.items, .active = active };
}

/// Open the documents of half `nth` in `view`. Every tab is added to `opened` with the order it was last used in.
pub fn openHalf(view: *EditorView, halves: []const model.PaneState, nth: usize, opened: *std.ArrayList(Used)) void {
    const half = halves[nth];
    var current: ?*ETab = null;
    for (half.files, 0..) |f, i| {
        const tab = openFile(view, f, session.inOtherHalf(halves, nth, f)) orelse continue;
        opened.append(view.allocator, .{ .tab = tab, .used = f.used }) catch {};
        if (i == half.active) current = tab;
    }
    const tab = current orelse if (view.tabs.items.len > 0) view.tabs.items[0] else return;
    view.showTab(tab);
}

/// `twice`: the other half shows it as well.
fn openFile(view: *EditorView, f: model.FileState, twice: bool) ?*ETab {
    const top: ?usize = if (f.top_line > 0) @intCast(f.top_line) else null;
    if (f.text.len > 0) {
        // The other half has its text already.
        if (twice) if (editorjournal.tabOfRecord(view, f.text)) |tab| return view.openView(tab.file, @intCast(f.cursor), top);
        if (takeText(view, f)) |tab| {
            // The record has one caret, and it may be the other half's.
            if (twice) tab.sels.sels.items[0] = .caret(charStart(tab, @intCast(f.cursor)));
            return tab;
        }
        // Not written before the crash, or its file could not be read.
        if (f.spec.len == 0) return null;
    }
    if (f.spec.len == 0) return null;
    return view.openRestored(f.spec, @intCast(f.cursor), @intCast(f.top_line), f.project);
}

/// The unsaved text the session names for `f`, in a tab that shows the line it showed.
pub fn takeText(view: *EditorView, f: model.FileState) ?*ETab {
    if (f.text.len == 0) return null;
    const tab = editorjournal.takeBack(view, f.text) orelse return null;
    tab.file.restored = true;
    tab.anchor = .{ .line = @min(@as(usize, @intCast(f.top_line)), tab.doc.rope.lineCount() -| 1) };
    return tab;
}

/// `at`, or the start of the character it is in: the text may be newer than the session.
fn charStart(tab: *const ETab, at: usize) usize {
    var out = @min(at, tab.doc.rope.len());
    while (out > 0 and out < tab.doc.rope.len()) : (out -= 1) {
        var it = tab.doc.rope.iterateRange(out, out + 1);
        const byte = it.next() orelse break;
        if (byte[0] & 0xC0 != 0x80) break;
    }
    return out;
}

pub const Used = struct {
    tab: *ETab,
    used: u64,

    /// Stamp the tabs again in the order they had, so that "last used" goes on where it was.
    pub fn stamp(list: []Used) void {
        std.mem.sort(Used, list, {}, struct {
            fn older(_: void, x: Used, y: Used) bool {
                return x.used < y.used;
            }
        }.older);
        for (list) |u| u.tab.last_used = editorview.nextUse();
    }
};
