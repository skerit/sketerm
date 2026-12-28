//! The editor face's disk half: daemon-backed loads and saves, the
//! external-change probe and its inline banner, and the per-host pool
//! of file-service connections every editor worker shares.
//!
//! Every daemon call here BLOCKS, so it runs on a detached worker that
//! touches no GTK or document state and hands back through `g_idle_add`
//! (CLAUDE.md's threading rule): a load or a save by the id of its
//! document (`OpenFile`), which outlives the half that asked, a probe
//! fenced by `EditorView.Fence`. The GUI never touches the disk itself.
//!
//! ## One connection per host, reused
//!
//! A remote connection costs an ssh bootstrap, and loads, saves, focus
//! probes, gutter refreshes and project searches used to dial one EACH.
//! `pool` keeps a finished job's connection for the next one on the same
//! host. A connection comes back only when it is still usable, and an
//! idle one is reused only while it is young and its socket is quiet (a
//! readable or hung-up idle request/reply socket is dead or out of
//! sync). Idempotent jobs retry once on a fresh connection when a REUSED
//! one fails in transport; a save never retries, because the first
//! attempt may have landed and a replay would then trip its own conflict
//! guard.
//!
//! ## External changes are a poll, not a watch
//!
//! The daemon's live views are directory-scoped (a full listing of the
//! containing directory per open file), need a connection parked on the
//! GLib loop, and their inotify backend is Linux-only, so a remote
//! macOS/BSD host would behave differently; they also carry no
//! IN_MODIFY. A batched stat probe has none of that: one connection per
//! HOST carries every open document's stat, identical local and remote.
//! It fires when the user comes back to the editor (canvas focus, pane
//! focus, tab switch), which is exactly when a stale buffer starts to
//! matter, and the save path is guarded by the daemon-side mtime check,
//! which is race-free in a way no poll can be.

const std = @import("std");
const c = @import("../c.zig").c;
const cast = @import("../util/cast.zig");
const clock = @import("../util/clock.zig");
const ev = @import("editorview.zig");
const EditorView = ev.EditorView;
const ETab = ev.ETab;
const openfile = @import("editorfile.zig");
const OpenFile = openfile.OpenFile;
const Fence = ev.Fence;
const doc_mod = @import("../editor/document.zig");
const Document = doc_mod.Document;
const textenc = @import("../util/textenc.zig");
const reload = @import("../editor/reload.zig");
const ediff = @import("../editor/diff.zig");
const sel_mod = @import("../editor/selection.zig");
const Selection = sel_mod.Selection;
const fsdrive = @import("../ipc/fsdrive.zig");
const muxclient = @import("../mux/client.zig");
const paths = @import("../filebrowser/paths.zig");
const errorPhrase = @import("../filebrowser/format.zig").errorPhrase;
const confirm = @import("confirm.zig");
const editorproj = @import("editorproj.zig");
const editoroutline = @import("editoroutline.zig");
const editorjournal = @import("editorjournal.zig");
const editorlang = @import("editorlang.zig");
const Config = @import("../config.zig").Config;

/// Open size cap: bigger files are refused with a clear error.
pub const MAX_FILE_BYTES: usize = 64 << 20;

// ======================================================================
// Connection pool
// ======================================================================

/// How long an idle connection stays worth reusing. Long enough to cover
/// the bursts one user action causes (open + probe + gutter + project),
/// short enough that a NAT that dropped a quiet ssh session is rarely
/// the one handed out.
pub const POOL_IDLE_MAX_MS: i64 = 5 * 60 * 1000;
/// Idle connections kept per host; a burst beyond it dials extra ones
/// and lets them go afterwards.
pub const POOL_IDLE_PER_HOST: usize = 2;

/// A keyed pool of exclusive-use connections, generic so the reuse rules
/// are testable without a daemon. Thread-safe: workers acquire and
/// release concurrently.
pub fn KeyedPool(comptime Conn: type, comptime Ops: type) type {
    return struct {
        const Self = @This();

        /// `std.c`'s type because its default value is the platform's static initialiser: the first users are
        /// several workers at once, too late to initialise it.
        mutex: std.c.pthread_mutex_t = .{},
        idle: std.ArrayList(Idle) = .empty,
        alloc: std.mem.Allocator,

        const Idle = struct {
            /// Owned; "" = the local daemon.
            host: []u8,
            conn: Conn,
            since_ms: i64,
        };

        /// One exclusive connection; hand it back with `release`.
        pub const Lease = struct {
            conn: Conn,
            /// It came from the idle list rather than a fresh dial.
            reused: bool,
        };

        fn lock(self: *Self) void {
            _ = std.c.pthread_mutex_lock(&self.mutex);
        }

        fn unlock(self: *Self) void {
            _ = std.c.pthread_mutex_unlock(&self.mutex);
        }

        /// A healthy idle connection for `host`, else a fresh dial.
        pub fn acquire(self: *Self, host: ?[]const u8) !Lease {
            if (self.acquireIdle(host)) |conn| return .{ .conn = conn, .reused = true };
            return .{ .conn = try Ops.dial(host), .reused = false };
        }

        /// A healthy idle connection for `host`, never a dial: for the
        /// main thread, which must not block on an ssh bootstrap.
        pub fn acquireIdle(self: *Self, host: ?[]const u8) ?Conn {
            const key = host orelse "";
            const now = clock.nowMs();
            var stale: std.ArrayList(Conn) = .empty;
            defer {
                for (stale.items) |*s| Ops.deinit(s);
                stale.deinit(self.alloc);
            }
            self.lock();
            var found: ?Conn = null;
            var i: usize = self.idle.items.len;
            while (i > 0) {
                i -= 1;
                const it = self.idle.items[i];
                if (!std.mem.eql(u8, it.host, key)) continue;
                const entry = self.idle.orderedRemove(i);
                self.alloc.free(entry.host);
                var conn = entry.conn;
                if (found == null and now - entry.since_ms <= POOL_IDLE_MAX_MS and Ops.idleHealthy(&conn)) {
                    found = conn;
                } else {
                    stale.append(self.alloc, conn) catch Ops.deinit(&conn);
                }
            }
            self.unlock();
            return found;
        }

        /// Hand a lease back: kept for reuse when it is still usable and
        /// the host has room, closed otherwise.
        pub fn release(self: *Self, host: ?[]const u8, lease: *Lease) void {
            if (!Ops.usable(&lease.conn)) {
                Ops.deinit(&lease.conn);
                return;
            }
            Ops.reset(&lease.conn);
            const key = host orelse "";
            self.lock();
            defer self.unlock();
            var n: usize = 0;
            for (self.idle.items) |it| {
                if (std.mem.eql(u8, it.host, key)) n += 1;
            }
            if (n >= POOL_IDLE_PER_HOST) {
                Ops.deinit(&lease.conn);
                return;
            }
            const owned = self.alloc.dupe(u8, key) catch {
                Ops.deinit(&lease.conn);
                return;
            };
            self.idle.append(self.alloc, .{ .host = owned, .conn = lease.conn, .since_ms = clock.nowMs() }) catch {
                self.alloc.free(owned);
                Ops.deinit(&lease.conn);
            };
        }

        /// Close a lease that failed; it is never pooled.
        pub fn discard(_: *Self, lease: *Lease) void {
            Ops.deinit(&lease.conn);
        }

        /// Idle connections currently held for `host` (tests).
        pub fn idleCount(self: *Self, host: ?[]const u8) usize {
            self.lock();
            defer self.unlock();
            var n: usize = 0;
            for (self.idle.items) |it| {
                if (std.mem.eql(u8, it.host, host orelse "")) n += 1;
            }
            return n;
        }
    };
}

/// The production connection: a hello-probed daemon file-service link.
const FsOps = struct {
    fn dial(host: ?[]const u8) !fsdrive.Fs {
        const allocator = std.heap.c_allocator;
        const conn = if (host) |remote| blk: {
            var config = Config.load(allocator);
            defer config.deinit();
            break :blk try muxclient.Conn.connectRemote(allocator, remote, config.muxConnectOptions());
        } else try muxclient.Conn.connectLocalAutostart(allocator);
        return fsdrive.Fs.initWindow(allocator, conn);
    }

    fn usable(fs: *fsdrive.Fs) bool {
        return fs.usable();
    }

    /// An idle request/reply socket has nothing to say: readable means
    /// EOF or a stray frame, either way it cannot be trusted.
    fn idleHealthy(fs: *fsdrive.Fs) bool {
        var pfd = c.struct_pollfd{ .fd = fs.pollFd(), .events = c.POLLIN, .revents = 0 };
        if (c.poll(&pfd, 1, 0) < 0) return false;
        return (pfd.revents & (c.POLLIN | c.POLLHUP | c.POLLERR | c.POLLNVAL)) == 0;
    }

    /// Drop whatever the last user left stashed, so the next one sees
    /// only its own events.
    fn reset(fs: *fsdrive.Fs) void {
        while (fs.takeJobEvent()) |e0| {
            var e = e0;
            e.deinit();
        }
        while (fs.takeDelta()) |d0| {
            var d = d0;
            d.deinit();
        }
    }

    fn deinit(fs: *fsdrive.Fs) void {
        fs.deinit();
    }
};

pub const FsPool = KeyedPool(fsdrive.Fs, FsOps);

/// The process-wide pool of blocking request/reply connections: every
/// editor worker, the questions of `machinewatch.zig` and the welcome
/// tour's permission probe draw from it. (Main-thread clients that
/// stream, the file manager and the LSP links, share `hostlink.zig`.)
pub var pool: FsPool = .{ .alloc = std.heap.c_allocator };

/// Take the bare mux connection out of a pooled lease, for a client that
/// speaks daemon verbs other than the file service. Hand it back with
/// `returnConn`.
pub fn takeConn(fs: *fsdrive.Fs) muxclient.Conn {
    const conn = fs.conn;
    fs.conn = .{ .allocator = fs.allocator, .fd = -1 };
    fs.pending_ops.deinit(fs.allocator);
    for (fs.deltas.items) |*d| d.deinit();
    fs.deltas.deinit(fs.allocator);
    for (fs.job_events.items) |*e| e.deinit();
    fs.job_events.deinit(fs.allocator);
    return conn;
}

/// Give a connection taken with `takeConn` (or dialed with the C
/// allocator) back to the pool for the next user on `host`.
pub fn returnConn(host: ?[]const u8, conn: muxclient.Conn) void {
    var lease: FsPool.Lease = .{ .conn = fsdrive.Fs.initWindow(std.heap.c_allocator, conn), .reused = false };
    pool.release(host, &lease);
}

/// A daemon answer (the connection is fine) versus a transport failure.
pub fn isTransportError(err: anyerror) bool {
    return err == fsdrive.Error.NotConnected or err == fsdrive.Error.Timeout or err == fsdrive.Error.BadReply;
}

/// Run an IDEMPOTENT daemon operation on a pooled connection for `host`,
/// retrying once on a fresh connection when a reused one fails in
/// transport. `op` is `fn (ctx, *fsdrive.Fs) !void`.
pub fn withFs(host: ?[]const u8, ctx: anytype, comptime op: anytype) !void {
    var lease = try pool.acquire(host);
    op(ctx, &lease.conn) catch |err| {
        if (!lease.reused or !isTransportError(err)) {
            if (isTransportError(err)) pool.discard(&lease) else pool.release(host, &lease);
            return err;
        }
        pool.discard(&lease);
        var fresh = try pool.acquire(host);
        op(ctx, &fresh.conn) catch |err2| {
            if (isTransportError(err2)) pool.discard(&fresh) else pool.release(host, &fresh);
            return err2;
        };
        pool.release(host, &fresh);
        return;
    };
    pool.release(host, &lease);
}

// ======================================================================
// Reads
// ======================================================================

/// `err`, just returned by `fs`, says there is nothing at the path. Every other refusal (permission, a directory,
/// no descriptors left) is about something that IS there, and calling it absent invites a save over it.
fn isMissing(fs: *const fsdrive.Fs, err: anyerror) bool {
    return err == fsdrive.Error.FsOpFailed and std.mem.eql(u8, fs.lastErr(), "NOENT");
}

/// Observe one path's identity, following symlinks (fsdrive.statFollow
/// explains why the follow is mandatory).
///
/// A missing path answers `present = false`; any other failure returns
/// the error, so neither a dead link nor a directory we may not search
/// can be mistaken for a deleted file.
pub fn probePath(fs: *fsdrive.Fs, path: []const u8, out: *reload.DiskState) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const e = fs.statFollow(arena.allocator(), path) catch |err| {
        if (isMissing(fs, err)) {
            out.* = .{ .known = true, .present = false };
            return;
        }
        return err;
    };
    out.* = .{
        .known = true,
        .present = true,
        .mtime_ns = e.mtime_ns,
        .mtime_ms = e.mtime_ms,
        .size = e.size,
        .ino = e.ino,
        .mode = e.mode,
    };
}

/// Read a whole host-side file into `out`, refusing anything over `cap`.
/// The project layer reads files through this too, so a candidate that
/// is too big is refused identically to one the user tries to open.
pub fn readAllCapped(fs: *fsdrive.Fs, path: []const u8, out: *std.ArrayList(u8), cap: usize) !void {
    var info: fsdrive.ReadInfo = .{ .size = 0, .eof = true };
    return readAllInto(fs, path, out, cap, &info);
}

fn readAllInto(fs: *fsdrive.Fs, path: []const u8, out: *std.ArrayList(u8), cap: usize, info_out: *fsdrive.ReadInfo) !void {
    const allocator = std.heap.c_allocator;
    const probe = try fs.read(path, 0, 0, out);
    if (probe.size > cap) return error.SourceTooLarge;
    info_out.* = probe;
    try out.ensureTotalCapacity(allocator, @intCast(probe.size));
    var offset: u64 = 0;
    while (offset < probe.size) {
        const before = out.items.len;
        const remaining = probe.size - offset;
        const requested: u32 = @intCast(@min(remaining, fsdrive.fsserve.MAX_READ));
        const info = try fs.read(path, offset, requested, out);
        const received = out.items.len - before;
        if (received == 0) return error.ShortRead;
        offset += received;
        if (out.items.len > cap) return error.SourceTooLarge;
        if (info.eof) break;
    }
    if (offset != probe.size) return error.ShortRead;
}

// ======================================================================
// Load / save jobs
// ======================================================================

/// One daemon-backed read or atomic write, run on a detached thread.
/// Owned allocations via c_allocator; delivered with g_idle_add.
const IoJob = struct {
    /// `OpenFile.id`.
    file: u64,
    /// Matches OpenFile.io_gen; a mismatch at delivery = orphaned.
    gen: u64,
    kind: enum { load, save },
    spec: []u8,
    save_bytes: []u8 = &.{},
    /// Normalized UTF-8 for servers requesting didSave.includeText.
    lsp_text: ?[]u8 = null,
    expected_mtime: ?i64 = null,
    /// Document revision and history state the save snapshot was taken
    /// at: what is on disk once it lands.
    revision: u64 = 0,
    state: u64 = 0,

    ok: bool = false,
    conflict: bool = false,
    /// Once the atomic write starts, a lost reply does not prove the rename failed.
    install_uncertain: bool = false,
    /// Load of a path that does not exist (yet): a new empty file.
    not_found: bool = false,
    binary: bool = false,
    err_buf: [96]u8 = undefined,
    err_len: usize = 0,
    bytes: []u8 = &.{},
    /// Post-op identity of the file: the new conflict baseline after a
    /// load/save, and the OTHER file's identity after a conflict.
    disk: reload.DiskState = .{},
    /// Reload that must land on the current cursor/scroll, not at the
    /// top of the document.
    keep_position: bool = false,
    /// `.editorconfig` properties for the loaded path.
    ec: @import("../editor/editorconfig.zig").Props = .{},
    /// On-disk encoding of the loaded file; `bytes` is already UTF-8.
    encoding: textenc.Detected = .{},

    fn setErr(self: *IoJob, text: []const u8) void {
        self.err_len = @min(text.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], text[0..self.err_len]);
    }

    /// Why nothing could be asked at all, in words.
    fn setConnErr(self: *IoJob, host: ?[]const u8, err: anyerror) void {
        var buf: [96]u8 = undefined;
        const who = host orelse "the session daemon";
        self.setErr(switch (err) {
            error.HostUnreachable => std.fmt.bufPrint(&buf, "{s} does not answer", .{who}) catch "the computer does not answer",
            error.LoginRefused => std.fmt.bufPrint(&buf, "{s} refused the login", .{who}) catch "the computer refused the login",
            error.Timeout => std.fmt.bufPrint(&buf, "{s} took too long to answer", .{who}) catch "no answer in time",
            else => @errorName(err),
        });
    }

    fn errText(self: *const IoJob) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    fn destroy(self: *IoJob) void {
        const a = std.heap.c_allocator;
        a.free(self.spec);
        if (self.save_bytes.len > 0) a.free(self.save_bytes);
        if (self.lsp_text) |text| a.free(text);
        if (self.bytes.len > 0) a.free(self.bytes);
        a.destroy(self);
    }

    /// The load body; resets its outputs so a retry starts clean.
    fn load(self: *IoJob, fs: *fsdrive.Fs) !void {
        const allocator = std.heap.c_allocator;
        const loc = paths.parseSpec(self.spec);
        self.ec = editorlang.readEditorconfig(fs, loc.path);
        var out: std.ArrayList(u8) = .empty;
        var info: fsdrive.ReadInfo = .{ .size = 0, .eof = true };
        readAllInto(fs, loc.path, &out, MAX_FILE_BYTES, &info) catch |err| {
            out.deinit(allocator);
            if (isTransportError(err)) return err;
            if (isMissing(fs, err)) {
                self.not_found = true;
                self.ok = true;
            } else self.setErr(if (err == fsdrive.Error.FsOpFailed) errorPhrase(fs.lastErr()) else @errorName(err));
            return;
        };
        const text = doc_mod.decodeFile(allocator, out.items) catch |err| {
            out.deinit(allocator);
            switch (err) {
                error.Binary => {
                    self.binary = true;
                    self.setErr("binary file (NUL bytes near the start) \u{2014} refusing to edit");
                },
                error.InvalidUtf16 => self.setErr("malformed UTF-16 (unpaired surrogate or odd length)"),
                error.OutOfMemory => self.setErr("OutOfMemory"),
            }
            return;
        };
        self.encoding = text.encoding;
        if (text.owned) {
            out.deinit(allocator);
            self.bytes = @constCast(text.bytes);
        } else {
            self.bytes = out.toOwnedSlice(allocator) catch {
                out.deinit(allocator);
                self.setErr("OutOfMemory");
                return;
            };
        }
        // Identity from the FD the bytes came through (never a separate
        // stat, which could see a newer file than the one just read) —
        // with the permission bits filled in from a follow-stat, since a
        // read cannot report them.
        self.disk = .{
            .known = true,
            .present = true,
            .mtime_ns = info.mtime_ns,
            .size = info.size,
            .ino = info.ino,
        };
        var st: reload.DiskState = .{};
        probePath(fs, loc.path, &st) catch {};
        if (st.present) {
            self.disk.mode = st.mode;
            if (self.disk.mtime_ns == 0) self.disk.mtime_ns = st.mtime_ns;
            self.disk.mtime_ms = st.mtime_ms;
        }
        self.ok = true;
    }

    fn writeFailed(self: *IoJob, err: fsdrive.Error) void {
        self.conflict = err == error.Conflict;
        self.install_uncertain = isTransportError(err) or err == error.OutOfMemory;
    }

    fn save(self: *IoJob, fs: *fsdrive.Fs) void {
        const loc = paths.parseSpec(self.spec);
        const res = fs.writeFileAtomic(loc.path, self.save_bytes, self.expected_mtime) catch |err| {
            self.writeFailed(err);
            if (self.conflict) {
                if (fs.lastConflict()) |ci| self.disk = .{
                    .known = true,
                    .present = true,
                    .mtime_ns = ci.mtime_ns,
                    .mtime_ms = ci.mtime_ms,
                    .size = ci.size,
                    .ino = ci.ino,
                    .mode = ci.mode,
                };
            } else {
                const detail = fs.lastErr();
                if (detail.len > 0) self.setErr(detail) else self.setErr(@errorName(err));
            }
            return;
        };
        self.disk = .{
            .known = true,
            .present = true,
            .mtime_ns = res.mtime_ns,
            .mtime_ms = res.mtime_ms,
            .size = res.size,
            .ino = res.ino,
            .mode = res.mode,
        };
        self.ok = true;
    }
};

fn ioThread(job: *IoJob) void {
    const host = paths.parseSpec(job.spec).host;
    switch (job.kind) {
        .load => withFs(host, job, IoJob.load) catch |err| job.setConnErr(host, err),
        .save => {
            // Never retried: see the module header.
            if (pool.acquire(host)) |lease_val| {
                var lease = lease_val;
                job.save(&lease.conn);
                pool.release(host, &lease);
            } else |err| job.setConnErr(host, err);
        },
    }
    _ = c.g_idle_add(@ptrCast(&ioIdle), @ptrCast(job));
}

fn ioIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const job = cast.userData(IoJob, user);
    if (openfile.find(job.file)) |file| onIoDone(file, job);
    job.destroy();
    return 0;
}

fn beginLoad(file: *OpenFile, keep_position: bool) void {
    // A first load replaces the document, so typing into it would be lost; a reload notices edits and stands down.
    file.doc.frozen = !keep_position;
    beginIo(file);
    file.loading = true;
}

fn beginIo(file: *OpenFile) void {
    file.io_gen = file.next_io_gen;
    file.next_io_gen += 1;
}

pub fn startLoad(view: *EditorView, tab: *ETab) void {
    startLoadEx(view, tab, false);
}

fn startLoadEx(view: *EditorView, tab: *ETab, keep_position: bool) void {
    const spec = tab.file.spec orelse return;
    const a = std.heap.c_allocator;
    const job = a.create(IoJob) catch return;
    const owned = a.dupe(u8, spec) catch {
        a.destroy(job);
        return;
    };
    tab.file.unread = false;
    beginLoad(tab.file, keep_position);
    job.* = .{
        .file = tab.file.id,
        .gen = tab.file.io_gen,
        .kind = .load,
        .spec = owned,
        .keep_position = keep_position,
        .revision = tab.doc.revision,
    };
    view.updateStatus();
    const thread = std.Thread.spawn(.{}, ioThread, .{job}) catch {
        // Through the idle like any failed load: `newTab` still holds the tab this closes.
        job.setErr("could not start the reader");
        _ = c.g_idle_add(@ptrCast(&ioIdle), @ptrCast(job));
        return;
    };
    thread.detach();
}

pub fn saveTab(view: *EditorView, tab: *ETab) void {
    if (tab.waits()) {
        tab.ahead.push(view.allocator, .{ .command = .save });
        view.setStatusText("It is saved as soon as the file has been read.");
        return;
    }
    if (tab.file.loading or tab.file.unread) {
        view.setStatusText(if (tab.file.unread) "This file was not read, so it cannot be saved." else "Still loading \u{2014} try again in a moment.");
        return;
    }
    if (tab.file.io_gen != 0) {
        tab.file.save_again = true;
        view.setStatusText("It is saved again when this save is done.");
        return;
    }
    if (tab.file.spec == null) {
        view.saveTabAs(tab);
        return;
    }
    editorlang.beforeSave(view, tab);
    // The guarded save IS the before-save disk check: the daemon compares
    // the baseline against the destination inside the install, which no
    // client-side poll can do race-free.
    const guard: ?i64 = if (tab.file.disk.present and tab.file.disk.mtime_ns != 0) tab.file.disk.mtime_ns else null;
    startSave(view, tab, guard);
}

pub fn startSaveAs(view: *EditorView, tab: *ETab, destination: []const u8) void {
    if (tab.file.io_gen != 0 or tab.file.loading or tab.file.unread) {
        view.setStatusText("Wait for the current load or save to finish.");
        return;
    }
    tab.file.save_as_spec = tab.file.alloc.dupe(u8, destination) catch {
        tab.close_after_save = false;
        view.setStatusText("Save failed: out of memory.");
        return;
    };
    startSave(view, tab, null);
}

fn cancelSave(file: *OpenFile) void {
    if (file.save_as_spec) |s| file.alloc.free(s);
    file.save_as_spec = null;
    file.saving_state = null;
    for (file.tabs()) |t| t.close_after_save = false;
}

fn startSave(view: *EditorView, tab: *ETab, expected_mtime: ?i64) void {
    if (tab.file.io_gen != 0 or tab.file.loading or tab.file.unread) return;
    defer if (tab.file.io_gen == 0) cancelSave(tab.file);
    const spec = tab.file.save_as_spec orelse tab.file.spec orelse return;
    const a = std.heap.c_allocator;
    const bytes = tab.doc.materializeFile(a) catch |err| {
        if (err == error.InvalidUtf8) errorDialog(view, "Save failed", "the buffer holds bytes that are not UTF-8, which " ++
            "cannot be written as UTF-16") else view.setStatusText("Save failed: out of memory.");
        return;
    };
    const job = a.create(IoJob) catch {
        a.free(bytes);
        view.setStatusText("Save failed: out of memory.");
        return;
    };
    const owned = a.dupe(u8, spec) catch {
        a.free(bytes);
        a.destroy(job);
        view.setStatusText("Save failed: out of memory.");
        return;
    };
    beginIo(tab.file);
    job.* = .{
        .file = tab.file.id,
        .gen = tab.file.io_gen,
        .kind = .save,
        .spec = owned,
        .save_bytes = bytes,
        .expected_mtime = expected_mtime,
        .revision = tab.doc.revision,
        .state = tab.doc.state(),
    };
    job.lsp_text = @import("editorlsp.zig").saveSnapshot(tab, a);
    tab.file.saving_state = job.state;
    view.setStatusText("Saving\u{2026}");
    if (save_for_test) |take| return take(job);
    const thread = std.Thread.spawn(.{}, ioThread, .{job}) catch {
        tab.file.io_gen = 0;
        job.destroy();
        view.setStatusText("Save failed: could not start the writer.");
        return;
    };
    thread.detach();
}

/// Only a test sets it: takes over the job in place of a worker.
var save_for_test: ?*const fn (*IoJob) void = null;

fn onIoDone(file: *OpenFile, job: *IoJob) void {
    if (file.io_gen != job.gen) return;
    file.io_gen = 0;
    file.disk_epoch += 1;
    const tab = file.front();
    const view = tab.view;
    switch (job.kind) {
        .load => {
            const id = file.id;
            onLoadDone(view, tab, job);
            // It closed when there was nothing to show.
            const f = openfile.find(id) orelse return;
            for (f.tabs()) |t| t.view.doAhead(t, .file);
        },
        .save => {
            const id = file.id;
            onSaveDone(view, tab, job);
            // It may have closed with the save.
            const f = openfile.find(id) orelse return;
            const again = f.save_again and job.ok and !job.conflict;
            f.save_again = false;
            if (again and f.front().isDirty()) return saveTab(f.front().view, f.front());
            // A refused save has just said what is there.
            if (f.look_again and !job.conflict) lookAgain(f);
            f.look_again = false;
        },
    }
}

fn reloadFailure(job: *const IoJob, revision: u64) ?[]const u8 {
    if (!job.keep_position) return null;
    if (job.revision != revision) return "The buffer changed during reload. Your edits were kept.";
    if (job.not_found) return "The file is missing. The buffer was kept.";
    if (job.binary or !job.ok) return job.errText();
    return null;
}

/// The buffer stays as it was. Inline, never a modal: this runs because the canvas got the focus, and closing a
/// dialog gives it back, so one would return for as long as the file cannot be loaded.
fn reloadFailed(view: *EditorView, tab: *ETab, detail: []const u8) void {
    tab.file.keep_active = false;
    if (reload.needsAttention(reload.compare(tab.file.disk, tab.file.seen))) {
        // Not again for this state of the file; the Reload button still retries.
        tab.file.dismissed = tab.file.seen;
        tab.file.alert = .changed;
        tab.file.alert_from_save = false;
        showAlert(tab.file);
    }
    var buf: [256]u8 = undefined;
    view.postStatus(std.fmt.bufPrint(&buf, "Reload of {s} failed: {s}", .{ tab.title(), detail }) catch "Reload failed.");
}

fn onLoadDone(view: *EditorView, tab: *ETab, job: *IoJob) void {
    tab.file.loading = false;
    // A cross-file edit (rename, code action, project replace) parks its
    // hunk for a LOADING tab and the outcome line already told the user
    // it applied. So every exit below must either deliver it or say it
    // was lost — enforced here rather than remembered at four return
    // statements. The delivering paths clear `undelivered`; the
    // tab-closing ones (`closeAll`) report through their own close.
    const file = tab.file;
    var undelivered = true;
    defer if (undelivered) for (file.tabs()) |t| t.view.failDeferredEdits(t.id, "the file could not be loaded");
    if (reloadFailure(job, tab.doc.revision)) |detail| return reloadFailed(view, tab, detail);
    if (tab.file.restored and !job.keep_position and (job.binary or !job.ok or job.not_found)) return restoredMissing(tab, job);
    if (job.binary) {
        errorDialog(view, "Cannot edit binary file", job.errText());
        undelivered = false;
        return closeAll(file);
    }
    if (!job.ok) {
        errorDialog(view, "Could not open file", job.errText());
        undelivered = false;
        return closeAll(file);
    }
    if (job.not_found) {
        // New file: keep the empty document and record NO baseline, so
        // the disk probe stays silent about a file we never read.
        tab.file.disk = .{};
        tab.doc.frozen = false;
        tab.file.keep_active = false;
        for (file.tabs()) |t| {
            t.want_cursor = null;
            t.want_top_line = null;
        }
        clearAlert(tab);
        undelivered = false;
        for (file.tabs()) |t| {
            if (t.asleep) continue;
            t.view.deliverDeferredEdits(t, job.gen);
            // No document-replace rides on this branch, so the (empty, but
            // now FINAL) buffer has to be opened on the server from here —
            // `openDocument` defers while `loading` is set, which it no
            // longer is.
            if (t.view.lsp) |m| m.ensureOpen(t) else t.view.attachLsp(t);
        }
        editorlang.onLoaded(tab, job.ec);
        view.setStatusText("New file.");
        for (file.tabs()) |t| if (!t.asleep) t.view.refresh(t);
        return;
    }
    if (job.keep_position and tab.file.keep_active) {
        finishReloadInPlace(view, tab, job);
        editorlang.onLoaded(tab, job.ec);
        // The document object SURVIVES a reload-in-place, so no replace
        // hook runs and this is the only place the queued edits can be
        // delivered. True even when the diff failed: the buffer is then
        // the text the server described, so the edits still fit.
        undelivered = false;
        for (file.tabs()) |t| t.view.deliverDeferredEdits(t, job.gen);
        return;
    }
    var new_doc = Document.initFromBytes(file.alloc, job.bytes) catch {
        errorDialog(view, "Could not open file", "OutOfMemory");
        undelivered = false;
        return closeAll(file);
    };
    new_doc.encoding = job.encoding;
    view.replaceDocument(tab, new_doc);
    editorlang.onLoaded(tab, job.ec);
    file.disk = job.disk;
    file.seen = job.disk;
    file.keep_active = false;
    clearAlert(tab);
    // A tab nobody saw yet does all this when it is shown (`EditorView.wake`).
    for (file.tabs()) |t| if (!t.asleep) t.view.textIsThere(t);
    // Deferred edits first, so the server is told about the final text
    // in one didChange rather than two.
    undelivered = false;
    for (file.tabs()) |t| if (!t.asleep) t.view.deliverDeferredEdits(t, job.gen);
    // The observer the swap dropped has to be re-installed and the server
    // told the content changed wholesale; a first-time load is where the
    // server is attached.
    view.serveNewText(tab);
    for (file.tabs()) |t| if (!t.asleep) t.view.settleIn(t);
    noteEncoding(view, tab);
}

/// The document cannot be shown at all: every half drops it.
fn closeAll(file: *OpenFile) void {
    while (file.twin(file.views[0])) |t| t.view.closeTabForce(t);
    file.views[0].view.closeTabForce(file.views[0]);
}

/// A session's file that is not there, or that nobody can read now: its tab stays and says so. A dialog per file
/// would meet the user at every start, and a closed tab would be forgotten while a disk or a computer is away.
fn restoredMissing(tab: *ETab, job: *const IoJob) void {
    tab.file.keep_active = false;
    if (job.not_found) {
        // Known to be absent, so the probe loads it when it is back.
        tab.file.disk = .{ .known = true, .present = false };
        tab.file.seen = tab.file.disk;
        tab.doc.frozen = false;
        tab.file.alert = .deleted;
    } else {
        tab.file.unread = true;
        tab.file.alert = .unreadable;
        tab.file.load_error_len = @min(job.err_len, tab.file.load_error.len);
        @memcpy(tab.file.load_error[0..tab.file.load_error_len], job.err_buf[0..tab.file.load_error_len]);
    }
    tab.file.alert_from_save = false;
    showAlert(tab.file);
    for (tab.file.tabs()) |t| t.view.updateStatus();
}

/// Say so when a file is not UTF-8: nothing else in the editor shows it,
/// and the save writes that encoding back.
fn noteEncoding(view: *EditorView, tab: *ETab) void {
    const enc = tab.doc.encoding;
    if (enc.encoding == .utf8) return;
    var buf: [96:0]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s}{s} file: saving keeps that encoding.", .{
        enc.encoding.label(),
        if (enc.bom) " (with BOM)" else "",
    }, 0) catch return;
    view.setStatusText(text.ptr);
}

fn onSaveDone(view: *EditorView, tab: *ETab, job: *IoJob) void {
    tab.file.saving_state = null;
    if (job.conflict or !job.ok) {
        if (job.install_uncertain) {
            // Neither the old saved state nor the attempted one is a
            // known baseline. Do not invent a text edit or desync LSP.
            tab.doc.markStateSaved(Document.NEVER_SAVED, Document.NEVER_SAVED);
            editorjournal.arm(view);
        }
        cancelSave(tab.file);
        editorjournal.onClean(view, tab);
        refreshAll(tab);
    }
    if (job.conflict) {
        // NOT a modal: the same inline banner the probe raises, so a
        // refused save and an observed change can never produce two
        // competing prompts.
        tab.file.seen = job.disk;
        tab.file.dismissed = null;
        tab.file.alert = .changed;
        tab.file.alert_from_save = true;
        showAlert(tab.file);
        view.setStatusText("Save refused: the file changed on disk.");
        return;
    }
    if (!job.ok) {
        if (job.install_uncertain) {
            errorDialog(view, "Save could not be confirmed", "The file may have been written. Your buffer is still marked unsaved. Check the file before retrying.");
        } else errorDialog(view, "Save failed", job.errText());
        view.updateStatus();
        return;
    }
    if (tab.file.save_as_spec) |destination| {
        if (tab.file.spec) |old| tab.file.alloc.free(old);
        tab.file.spec = destination;
        tab.file.save_as_spec = null;
        view.ensureHighlighter(tab);
        view.reattachLsp(tab);
        // Answers for the old path can no longer describe this document.
        for (tab.file.tabs()) |t| {
            t.proj_gen = 0;
            t.git_gen = 0;
            t.git.refreshing = false;
            t.git.clear();
            t.view.projects.release(t.project);
            t.project = null;
            if (!t.asleep) editorproj.resolveProject(t.view, t);
        }
    }
    tab.file.disk = job.disk;
    tab.file.seen = job.disk;
    clearAlert(tab);
    // The history position the write snapshotted is what is on disk,
    // even when the user kept typing while it was in flight.
    tab.doc.markStateSaved(job.state, job.revision);
    editorjournal.onSaved(view, tab);
    if (view.lsp) |m| m.onSaved(tab, job.lsp_text);
    for (tab.file.tabs()) |t| editorproj.refreshGit(t.view, t);
    refreshAll(tab);
    view.setStatusText("Saved.");
    const closes = for (tab.file.tabs()) |t| {
        if (t.close_after_save) break t;
    } else return;
    // What was typed during this save goes with the next one, and the tab after that.
    const dirty = closes.isDirty();
    if (dirty and tab.file.save_again) return;
    closes.close_after_save = false;
    if (!dirty) closes.view.closeTabForce(closes);
}

/// The document changed without an edit (saved, reloaded): every view of it shows so.
fn refreshAll(tab: *ETab) void {
    tab.view.refresh(tab);
    tab.file.tellOthers(tab);
}

/// A reload that KEEPS the document: the arriving bytes are diffed onto
/// the live buffer as ONE transaction (editor/diff.zig), so undo restores
/// the pre-reload text, every edit observer (highlighter,
/// folds/git/outline anchors, LSP didChange, a11y change log) sees
/// ordinary edits, and carets/selections map through instead of
/// clamping.
fn finishReloadInPlace(view: *EditorView, tab: *ETab, job: *IoJob) void {
    tab.file.keep_active = false;
    const changed = ediff.reloadFromBytes(tab.file.alloc, tab.doc, job.bytes, &tab.sels) catch {
        // Out of memory mid-diff: the transaction applied atomically or
        // not at all, so the buffer is intact — just stale.
        view.setStatusText("Reload failed: out of memory.");
        return;
    };
    // The disk baseline moved even if its text already matched the buffer.
    if (tab.lsp) |st| st.talk.clearPendingSave();
    tab.doc.encoding = job.encoding;
    tab.file.disk = job.disk;
    tab.file.seen = job.disk;
    clearAlert(tab);
    editorjournal.onClean(view, tab);
    if (!changed) return refreshAll(tab);
    // A changed line count moves the whole row estimate.
    for (tab.file.tabs()) |t| t.rows_lines = 0;
    // A reload only changes the language via a new shebang. The same
    // language keeps the incrementally-updated tree (the highlighter
    // observer already saw the edits) and just needs the debounced
    // re-parse; a different one swaps grammars.
    if (!std.meta.eql(view.detectLang(tab), tab.file.hl_lang)) {
        view.ensureHighlighter(tab);
    } else {
        view.scheduleParse(tab);
    }
    // The LSP observer captured the diff as ordinary edits, but this path
    // does not go through `afterDocEdit` — the only other caller of
    // `onEdited` — so nothing would arm the didChange debounce.
    if (view.lsp) |m| m.onEdited(tab);
    view.clampAnchor(tab, view.viewportHeightPx());
    for (tab.file.tabs()) |t| editorproj.refreshGit(t.view, t);
    editoroutline.refresh(view, tab, true);
    refreshAll(tab);
    view.setStatusText("Reloaded: the file changed on disk.");
}

fn errorDialog(view: *EditorView, heading: [*:0]const u8, detail: []const u8) void {
    if (view.widgets_dead) return;
    var body: [200:0]u8 = undefined;
    const b = std.fmt.bufPrintSentinel(&body, "{s}", .{detail}, 0) catch "unknown error";
    _ = confirm.present(view.dialogParent(), .{
        .heading = heading,
        .body = b.ptr,
        .responses = &.{
            .{ .id = "ok", .label = "OK", .is_default = true, .is_close = true },
        },
    }, null);
}

// ======================================================================
// External-change detection
// ======================================================================

/// One document's slot in a batched probe.
const ProbeItem = struct {
    tab_id: u64,
    path: []u8,
    disk_epoch: u64,
    state: reload.DiskState = .{},
    /// False when the probe could not be taken (transport failure) —
    /// which must never be reported as "the file is gone".
    ok: bool = false,

    fn current(self: ProbeItem, tab: *const ETab) bool {
        return tab.file.io_gen == 0 and !tab.file.loading and self.disk_epoch == tab.file.disk_epoch;
    }
};

const ProbeJob = struct {
    fence: *Fence,
    /// Owned copy of the host part of the specs ("" = local).
    host: []u8,
    items: []ProbeItem,

    fn destroy(self: *ProbeJob) void {
        const a = std.heap.c_allocator;
        for (self.items) |it| a.free(it.path);
        a.free(self.items);
        a.free(self.host);
        self.fence.unref();
        a.destroy(self);
    }

    fn run(self: *ProbeJob, fs: *fsdrive.Fs) !void {
        for (self.items) |*it| {
            probePath(fs, it.path, &it.state) catch |err| {
                if (isTransportError(err)) return err;
                continue;
            };
            it.ok = true;
        }
    }
};

fn probeThread(job: *ProbeJob) void {
    const host: ?[]const u8 = if (job.host.len == 0) null else job.host;
    withFs(host, job, ProbeJob.run) catch {};
    _ = c.g_idle_add(@ptrCast(&probeIdle), @ptrCast(job));
}

fn probeIdle(user: ?*anyopaque) callconv(.c) c.gboolean {
    const job = cast.userData(ProbeJob, user);
    if (job.fence.viewIfAlive()) |view| onProbeDone(view, job);
    job.destroy();
    return 0;
}

/// Rate limit: focus-in storms (click, alt-tab, tab switch) must not
/// turn into a round trip each.
const PROBE_MIN_INTERVAL_MS: i64 = 400;

/// Probe every open document's file for external changes. Cheap,
/// idempotent and safe to call from any user-facing event. A file that is
/// being saved is looked at when the save ends.
pub fn checkDisk(view: *EditorView) void {
    if (view.widgets_dead) return;
    for (view.tabs.items) |t| {
        if (t.file.saving()) t.file.look_again = true;
    }
    if (view.probes_in_flight > 0) return;
    const now = clock.nowMs();
    if (now - view.last_probe_ms < PROBE_MIN_INTERVAL_MS) return;
    view.last_probe_ms = now;

    const a = std.heap.c_allocator;
    var hosts: std.ArrayList([]const u8) = .empty;
    defer hosts.deinit(a);
    for (view.tabs.items) |t| {
        const spec = t.file.spec orelse continue;
        if (t.file.io_gen != 0 or t.file.loading or t.file.unread) continue;
        const host = paths.parseSpec(spec).host orelse "";
        var seen = false;
        for (hosts.items) |h| {
            if (std.mem.eql(u8, h, host)) seen = true;
        }
        if (!seen) hosts.append(a, host) catch return;
    }
    for (hosts.items) |host| probeHost(view, host, null);
}

/// The look a save put off, at this one file and whatever the rate limit says.
fn lookAgain(file: *OpenFile) void {
    const spec = file.spec orelse return;
    probeHost(file.front().view, paths.parseSpec(spec).host orelse "", file);
}

/// Only a test sets it: takes over the job in place of a worker.
var probe_for_test: ?*const fn (*ProbeJob) void = null;

/// One probe job for every document on `host`, or for `only` — one
/// connection, one thread, N stats.
fn probeHost(view: *EditorView, host: []const u8, only: ?*const OpenFile) void {
    const a = std.heap.c_allocator;
    var items: std.ArrayList(ProbeItem) = .empty;
    defer items.deinit(a);
    for (view.tabs.items) |t| {
        if (only != null and t.file != only.?) continue;
        const spec = t.file.spec orelse continue;
        if (t.file.io_gen != 0 or t.file.loading or t.file.unread) continue;
        const loc = paths.parseSpec(spec);
        if (!std.mem.eql(u8, loc.host orelse "", host)) continue;
        const path = a.dupe(u8, loc.path) catch continue;
        items.append(a, .{ .tab_id = t.id, .path = path, .disk_epoch = t.file.disk_epoch }) catch {
            a.free(path);
            continue;
        };
    }
    if (items.items.len == 0) return;
    const owned_items = items.toOwnedSlice(a) catch return;
    const owned_host = a.dupe(u8, host) catch {
        for (owned_items) |it| a.free(it.path);
        a.free(owned_items);
        return;
    };
    const job = a.create(ProbeJob) catch {
        for (owned_items) |it| a.free(it.path);
        a.free(owned_items);
        a.free(owned_host);
        return;
    };
    view.fence.ref();
    job.* = .{ .fence = view.fence, .host = owned_host, .items = owned_items };
    view.probes_in_flight += 1;
    if (probe_for_test) |take| return take(job);
    const thread = std.Thread.spawn(.{}, probeThread, .{job}) catch {
        view.probes_in_flight -= 1;
        job.destroy();
        return;
    };
    thread.detach();
}

fn onProbeDone(view: *EditorView, job: *ProbeJob) void {
    if (view.probes_in_flight > 0) view.probes_in_flight -= 1;
    if (view.widgets_dead) return;
    for (job.items) |it| {
        // A probe that could not be TAKEN (dead link, unreachable host)
        // says nothing — it must never read as "deleted".
        if (!it.ok) continue;
        const tab = view.findTabById(it.tab_id) orelse continue;
        // A load/save started after the probe owns the baseline.
        if (!it.current(tab)) {
            if (tab.file.saving()) tab.file.look_again = true else if (!tab.file.loading) lookAgain(tab.file);
            continue;
        }
        applyDiskState(view, tab, it.state);
        showAlert(tab.file);
    }
}

/// What one probe result means for a document.
pub const DiskAction = enum {
    /// Nothing changed (a raised banner about a reverted change drops).
    clear,
    /// Only the permission bits moved: re-baseline silently.
    rebaseline_mode,
    /// The file is gone: keep the buffer, raise the "deleted" banner.
    deleted,
    /// Changed under a clean buffer: reload quietly, keeping position.
    reload,
    /// Changed under a dirty buffer: raise the "changed" banner.
    changed,
    /// The user dismissed exactly this state already.
    ignore,
};

/// The whole external-change policy for one document, pure.
pub fn decideDiskAction(
    baseline: reload.DiskState,
    obs: reload.DiskState,
    dismissed: ?reload.DiskState,
    dirty: bool,
) DiskAction {
    return switch (reload.compare(baseline, obs)) {
        .unchanged => .clear,
        .permissions => .rebaseline_mode,
        .deleted => if (dismissed != null and reload.sameState(dismissed.?, obs)) .ignore else .deleted,
        .modified, .replaced, .reappeared => blk: {
            if (dismissed != null and reload.sameState(dismissed.?, obs)) break :blk .ignore;
            break :blk if (dirty) .changed else .reload;
        },
    };
}

/// The whole external-change state machine for one document.
fn applyDiskState(view: *EditorView, tab: *ETab, obs: reload.DiskState) void {
    tab.file.seen = obs;
    switch (decideDiskAction(tab.file.disk, obs, tab.file.dismissed, tab.isDirty())) {
        .ignore => {},
        .clear => {
            // Reverted underneath us: a banner about a change that is no
            // longer there is noise.
            if (tab.file.alert != .none) clearAlert(tab);
            tab.file.dismissed = null;
        },
        .rebaseline_mode => {
            // Content is identical; only the bits moved. Re-baseline so
            // the next save is not refused for it.
            tab.file.disk.mode = obs.mode;
            view.setStatusText("Permissions changed on disk.");
        },
        .deleted => {
            // Keep the content; the buffer is simply no longer backed by
            // a file, and Save recreates it (the absent baseline drops
            // the conflict guard).
            tab.file.disk = obs;
            tab.file.dismissed = null;
            tab.file.alert = .deleted;
            tab.file.alert_from_save = false;
        },
        .reload => {
            tab.file.dismissed = null;
            // Clean buffer: reload quietly, keeping the caret and the
            // scroll position. No prompt — that is what good editors do.
            reloadKeepingPosition(view, tab);
        },
        .changed => {
            tab.file.dismissed = null;
            tab.file.alert = .changed;
            tab.file.alert_from_save = false;
        },
    }
}

fn reloadKeepingPosition(view: *EditorView, tab: *ETab) void {
    if (tab.file.io_gen != 0 or tab.file.loading) {
        view.setStatusText("Wait for the current load or save to finish.");
        return;
    }
    // Nothing was read yet, so there is no text to compare with and no place but the wanted one.
    if (tab.file.unread or tab.want_cursor != null) return startLoad(view, tab);
    tab.file.keep_active = true;
    startLoadEx(view, tab, true);
}

// ======================================================================
// The inline banner
// ======================================================================

/// Full-width inline banner for external file changes. Same Adwaita
/// vocabulary as the find bar ("toolbar" styling), hidden until a
/// document needs it; never a modal, because it fires while the user is
/// typing.
pub fn buildBanner(view: *EditorView) void {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(row, "toolbar");
    c.gtk_widget_add_css_class(row, "warning");
    c.gtk_widget_set_margin_start(row, 6);
    c.gtk_widget_set_margin_end(row, 6);
    c.gtk_widget_set_margin_top(row, 2);
    c.gtk_widget_set_margin_bottom(row, 2);
    c.gtk_widget_set_visible(row, 0);

    const icon = c.gtk_image_new_from_icon_name("dialog-warning-symbolic");
    c.gtk_box_append(@ptrCast(row), icon);

    const label = c.gtk_label_new("");
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_label_set_wrap(@ptrCast(label), 1);
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_box_append(@ptrCast(row), label);
    view.banner_label = @ptrCast(@alignCast(label));

    const reload_btn = c.gtk_button_new_with_label("Reload");
    c.gtk_widget_set_tooltip_text(reload_btn, "Replace the buffer with the version on disk");
    _ = c.g_signal_connect_data(reload_btn, "clicked", @ptrCast(&onBannerReload), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(row), reload_btn);
    view.banner_reload = reload_btn.?;

    const save_btn = c.gtk_button_new_with_label("Save Anyway");
    c.gtk_widget_add_css_class(save_btn, "destructive-action");
    c.gtk_widget_set_tooltip_text(save_btn, "Write this buffer over the version on disk");
    _ = c.g_signal_connect_data(save_btn, "clicked", @ptrCast(&onBannerSave), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(row), save_btn);
    view.banner_save = save_btn.?;

    const dismiss = c.gtk_button_new_from_icon_name("window-close-symbolic");
    c.gtk_button_set_has_frame(@ptrCast(dismiss), 0);
    c.gtk_widget_set_tooltip_text(dismiss, "Dismiss");
    _ = c.g_signal_connect_data(dismiss, "clicked", @ptrCast(&onBannerDismiss), @ptrCast(view), null, c.G_CONNECT_DEFAULT);
    c.gtk_box_append(@ptrCast(row), dismiss);
    view.banner_dismiss = dismiss.?;

    view.banner_box = row.?;
}

pub fn clearAlert(tab: *ETab) void {
    tab.file.alert = .none;
    tab.file.alert_from_save = false;
    tab.file.dismissed = null;
    showAlert(tab.file);
}

/// The alert of `file` changed: every half that has it in front shows it, or takes its banner away.
fn showAlert(file: *OpenFile) void {
    for (file.tabs()) |t| updateBanner(t.view);
}

/// The banner's sentence for one document's alert.
pub fn bannerText(buf: *[320:0]u8, alert: ev.Alert, from_save: bool, title: []const u8, why: []const u8) [:0]const u8 {
    return switch (alert) {
        .none => "",
        .changed => if (from_save)
            std.fmt.bufPrintSentinel(buf, "Save refused: \"{s}\" changed on disk since you opened it.", .{title}, 0) catch "The file changed on disk."
        else
            std.fmt.bufPrintSentinel(buf, "\"{s}\" changed on disk.", .{title}, 0) catch "The file changed on disk.",
        .deleted => std.fmt.bufPrintSentinel(buf, "\"{s}\" no longer exists on disk.", .{title}, 0) catch "The file no longer exists on disk.",
        .unreadable => std.fmt.bufPrintSentinel(buf, "\"{s}\" could not be read: {s}", .{ title, why }, 0) catch "The file could not be read.",
    };
}

/// Render the ACTIVE tab's alert (each document carries its own).
pub fn updateBanner(view: *EditorView) void {
    if (view.widgets_dead) return;
    const tab = view.active orelse {
        c.gtk_widget_set_visible(view.banner_box, 0);
        return;
    };
    if (tab.file.alert == .none) {
        c.gtk_widget_set_visible(view.banner_box, 0);
        return;
    }
    var buf: [320:0]u8 = undefined;
    const text = bannerText(&buf, tab.file.alert, tab.file.alert_from_save, tab.title(), tab.file.load_error[0..tab.file.load_error_len]);
    c.gtk_label_set_text(view.banner_label, text.ptr);
    c.gtk_widget_set_visible(view.banner_reload, @intFromBool(tab.file.alert != .deleted));
    c.gtk_button_set_label(@ptrCast(view.banner_reload), if (tab.file.alert == .unreadable) "Try Again" else "Reload");
    // A file that was gone before it was ever read has nothing to save, and dismissing this banner would leave
    // what looks like an empty document.
    const has_text = !tab.file.unread and (tab.file.alert == .changed or tab.doc.rope.len() > 0);
    c.gtk_widget_set_visible(view.banner_save, @intFromBool(has_text));
    c.gtk_widget_set_visible(view.banner_dismiss, @intFromBool(tab.file.alert != .unreadable));
    c.gtk_button_set_label(
        @ptrCast(view.banner_save),
        if (tab.file.alert == .deleted) "Save" else "Save Anyway",
    );
    c.gtk_widget_set_visible(view.banner_box, 1);
}

fn onBannerReload(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(EditorView, user);
    const tab = view.active orelse return;
    revertTab(view, tab);
}

/// Replace a buffer with the version on disk — the banner's "Reload",
/// reachable for any tab (the tab context menu's "Revert"). A dirty
/// buffer asks first; losing unsaved work stays behind a confirmation.
pub fn revertTab(view: *EditorView, tab: *ETab) void {
    if (tab.isDirty()) {
        confirmReloadDirty(view, tab);
        return;
    }
    clearAlert(tab);
    reloadKeepingPosition(view, tab);
}

fn onBannerSave(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(EditorView, user);
    const tab = view.active orelse return;
    if (tab.file.io_gen != 0 or tab.file.loading) return;
    clearAlert(tab);
    // Deliberate overwrite (or re-create): no conflict guard.
    startSave(view, tab, null);
}

fn onBannerDismiss(_: *c.GtkButton, user: ?*anyopaque) callconv(.c) void {
    const view = cast.userData(EditorView, user);
    const tab = view.active orelse return;
    // Stay quiet for THIS on-disk state only: a further change raises the
    // banner again, and the save baseline is untouched, so Ctrl+S is still
    // refused.
    tab.file.dismissed = tab.file.seen;
    tab.file.alert = .none;
    tab.file.alert_from_save = false;
    showAlert(tab.file);
}

fn confirmReloadDirty(view: *EditorView, tab: *ETab) void {
    const ctx = ev.DlgCtx.create(view, tab) orelse return;
    if (confirm.present(view.dialogParent(), .{
        .heading = "Discard your changes?",
        .body = "Reloading replaces the buffer with the on-disk version; your unsaved edits are lost.",
        .responses = &.{
            .{ .id = "cancel", .label = "Cancel", .is_default = true, .is_close = true },
            .{ .id = "reload", .label = "Discard and Reload", .appearance = .destructive },
        },
    }, .{ .allocator = view.allocator, .cb = &onReloadDirtyResponse, .ctx = @ptrCast(ctx) }) == null) ctx.destroy();
}

fn onReloadDirtyResponse(user: ?*anyopaque, resp: []const u8) void {
    const ctx: *ev.DlgCtx = @ptrCast(@alignCast(user.?));
    defer ctx.destroy();
    const r = ctx.resolve() orelse return;
    if (std.mem.eql(u8, resp, "reload")) {
        clearAlert(r.tab);
        reloadKeepingPosition(r.view, r.tab);
    }
}

// ======================================================================
// Tests
// ======================================================================

const testing = std.testing;

test "editorio: undo during Save As remains protected and failure preserves the original target" {
    const a = testing.allocator;
    var view: EditorView = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
    var held: openfile.TestDoc = undefined;
    try held.init(&view, "old");
    defer held.deinit();
    const tab = &held.tab;
    tab.file.spec = try a.dupe(u8, "/original");
    defer a.free(tab.file.spec.?);
    var tx = @import("../editor/transaction.zig").Transaction.init(tab.doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 3, "!");
    _ = try tab.doc.applyTransaction(&tx);
    tab.file.saving_state = tab.doc.state();
    tab.close_after_save = true;
    tab.file.save_as_spec = try a.dupe(u8, "/new");
    _ = try tab.doc.undo();
    try testing.expect(tab.isDirty());
    tab.file.disk = .{ .known = true, .present = true, .mtime_ns = 42 };
    var job: IoJob = .{ .gen = 1, .file = 0, .kind = .save, .spec = &.{}, .conflict = true };
    onSaveDone(&view, tab, &job);
    try testing.expectEqual(@as(i64, 42), tab.file.disk.mtime_ns);
    try testing.expect(!tab.isDirty() and !tab.close_after_save);
    try testing.expectEqualStrings("/original", tab.file.spec.?);
    try testing.expect(tab.file.save_as_spec == null);
    _ = try tab.doc.redo();
    try testing.expect(tab.isDirty());
}

test "editorio: lost install reply after undo keeps recovery and rejects automatic reload" {
    const a = testing.allocator;
    var view: EditorView = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
    defer editorjournal.stopTimer(&view);
    defer view.tabs.deinit(a);
    var held: openfile.TestDoc = undefined;
    try held.init(&view, "old");
    defer held.deinit();
    const tab = &held.tab;
    tab.file.io_gen = 7;
    tab.close_after_save = true;
    tab.file.disk = .{ .known = true, .present = true, .mtime_ns = 42 };
    try view.tabs.append(a, tab);
    var tx = @import("../editor/transaction.zig").Transaction.init(tab.doc.revision);
    defer tx.deinit(a);
    try tx.addInsert(a, 3, "!");
    _ = try tab.doc.applyTransaction(&tx);
    tab.file.saving_state = tab.doc.state();
    var job: IoJob = .{ .gen = 7, .file = 0, .kind = .save, .spec = &.{}, .state = tab.doc.state(), .revision = tab.doc.revision };
    job.writeFailed(error.FsOpFailed);
    try testing.expect(!job.install_uncertain);
    job.writeFailed(error.Timeout);
    _ = try tab.doc.undo();
    const rev = tab.doc.revision;
    // A snapshot of the undo is already on its worker when the reply is lost.
    var slot: editorjournal.Slot = .{ .handle = undefined, .in_flight = true };
    tab.file.journal = &slot;
    onIoDone(tab.file, &job);
    try testing.expect(tab.isDirty() and !tab.close_after_save and tab.file.saving_state == null);
    try testing.expect(!slot.clear_pending and !slot.abandon.load(.acquire) and view.journal_timer != 0);
    try testing.expect(tab.doc.saved_revision != rev and tab.doc.revision == rev);
    applyDiskState(&view, tab, .{ .known = true, .present = true, .mtime_ns = 43 });
    try testing.expect(tab.file.alert == .changed and tab.file.io_gen == 0);
    _ = try tab.doc.redo();
    try testing.expect(tab.isDirty());
    tab.doc.markSaved();
    try testing.expect(!tab.isDirty());
}

test "editorio: a look at the disk and a save that a save put off come when it ends" {
    const a = testing.allocator;
    var td = @import("../util/pathz.zig").TempDir.make("lookagain") orelse return error.SkipZigTest;
    defer td.remove();
    var env: @import("../util/env.zig").Saved = .{};
    try env.override("XDG_STATE_HOME", td.pathZ());
    defer env.restore();
    var svc: @import("../mux/daemon_fsops.zig").TestService = undefined;
    try svc.start(a);
    defer svc.stop();
    var buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/note", .{td.path()});
    const old = try svc.fs.writeFileAtomic(path, "old", null);

    const Kept = struct {
        var probe: ?*ProbeJob = null;
        fn take(job: *ProbeJob) void {
            testing.expect(probe == null) catch @panic("two looks for one save");
            probe = job;
        }
    };
    probe_for_test = &Kept.take;
    defer probe_for_test = null;

    var view: EditorView = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
    var fence: Fence = .{ .view = &view };
    try testing.expect(c.pthread_mutex_init(&fence.mutex, null) == 0);
    defer _ = c.pthread_mutex_destroy(&fence.mutex);
    view.fence = &fence;
    const file = try OpenFile.create(a, path);
    file.unloaded = false;
    file.loading = false;
    file.doc.frozen = false;
    const tab = try a.create(ETab);
    tab.* = try .init(&view, file);
    tab.asleep = false;
    file.join(tab);
    try view.tabs.append(a, tab);
    defer {
        view.closeTabForce(tab);
        editorjournal.stopTimer(&view);
        view.tabs.deinit(a);
        for (view.closed_docs.items) |d| {
            a.free(d.spec);
            a.free(d.project);
        }
        view.closed_docs.deinit(a);
    }
    tab.doc.markSaved();
    file.disk = .{ .known = true, .present = true, .mtime_ns = old.mtime_ns };

    // Nobody looked during this one, so nothing is owed.
    for ([_]enum { nobody, event, probe }{ .nobody, .event, .probe }) |look| {
        beginIo(file);
        file.saving_state = file.doc.state();
        var job: IoJob = .{ .gen = file.io_gen, .file = file.id, .kind = .save, .spec = @constCast(path), .save_bytes = @constCast("ours"), .state = file.doc.state(), .revision = file.doc.revision };
        const before = file.disk_epoch;
        job.save(&svc.fs);
        try testing.expect(job.ok);
        _ = try svc.fs.writeFileAtomic(path, "their longer version", null);
        switch (look) {
            .nobody => {},
            .event => {
                view.widgets_dead = false;
                checkDisk(&view);
                view.widgets_dead = true;
                try testing.expect(Kept.probe == null);
            },
            // One that was on its way when the save began.
            .probe => {
                var items = [_]ProbeItem{.{ .tab_id = tab.id, .path = &.{}, .disk_epoch = before, .ok = true }};
                var late: ProbeJob = .{ .fence = &fence, .host = &.{}, .items = &items };
                view.widgets_dead = false;
                onProbeDone(&view, &late);
                view.widgets_dead = true;
            },
        }
        // Typed meanwhile: the text is not the saved one, so it is not simply read again.
        try @import("../editor/view_model.zig").insertText(a, &file.doc, &tab.sels, "x");
        onIoDone(file, &job);
        try testing.expectEqual(job.disk.mtime_ns, file.disk.mtime_ns);
        const probe = Kept.probe orelse {
            try testing.expect(look == .nobody);
            continue;
        };
        try testing.expect(look != .nobody);
        Kept.probe = null;
        defer probe.destroy();
        view.probes_in_flight -= 1;
        try probe.run(&svc.fs);
        try testing.expect(probe.items.len == 1 and probe.items[0].ok and probe.items[0].current(tab));
        applyDiskState(&view, tab, probe.items[0].state);
        try testing.expect(file.alert == .changed and !file.look_again);
    }

    // A save that was asked for during another is made after it, with the text of then.
    const Asked = struct {
        var save: ?*IoJob = null;
        fn take(job: *IoJob) void {
            testing.expect(save == null) catch @panic("two saves for one");
            save = job;
        }
    };
    save_for_test = &Asked.take;
    defer save_for_test = null;
    tab.close_after_save = true;
    for ([_]bool{ true, false }) |went| {
        beginIo(file);
        file.saving_state = file.doc.state();
        var job: IoJob = .{ .gen = file.io_gen, .file = file.id, .kind = .save, .spec = @constCast(path), .ok = went, .conflict = !went, .state = file.doc.state(), .revision = file.doc.revision, .disk = file.disk };
        try @import("../editor/view_model.zig").insertText(a, &file.doc, &tab.sels, "y");
        saveTab(&view, tab);
        try testing.expect(Asked.save == null and file.save_again);
        onIoDone(file, &job);
        try testing.expect(!file.save_again and tab.close_after_save == went);
        const next = Asked.save orelse {
            try testing.expect(!went);
            break;
        };
        Asked.save = null;
        defer next.destroy();
        const now = try file.doc.materializeFile(a);
        defer a.free(now);
        try testing.expectEqualStrings(now, next.save_bytes);
        // Done with it, the tab would be closed.
        tab.close_after_save = false;
        next.ok = true;
        onIoDone(file, next);
        try testing.expect(Asked.save == null and !tab.isDirty());
    }
}

test "editorio: only a successful reload supersedes pending didSave, even with no text diff" {
    const a = testing.allocator;
    var view: EditorView = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
    var held: openfile.TestDoc = undefined;
    try held.init(&view, "external");
    defer held.deinit();
    const tab = &held.tab;
    const st = @import("editorlsp.zig").TabState.create(a, tab) orelse return error.OutOfMemory;
    defer st.destroy();
    tab.lsp = st;
    st.talk.pending_save = try a.dupe(u8, "previous");
    var job: IoJob = .{ .gen = 1, .file = 0, .kind = .load, .spec = &.{}, .keep_position = true, .revision = tab.doc.revision };
    job.setErr("ShortRead");
    onLoadDone(&view, tab, &job);
    try testing.expectEqualStrings("previous", st.talk.pending_save.?);
    job.ok = true;
    job.bytes = @constCast("external");
    finishReloadInPlace(&view, tab, &job);
    try testing.expect(st.talk.pending_save == null);
}

test "editorio: a late deleted probe cannot drop the mtime guard after a completed save" {
    var view: EditorView = .{ .allocator = testing.allocator, .pass = undefined, .widgets_dead = true };
    var held: openfile.TestDoc = undefined;
    try held.init(&view, "");
    defer held.deinit();
    const tab = &held.tab;
    tab.file.disk_epoch = 1;
    const probe = ProbeItem{ .disk_epoch = 1, .tab_id = 1, .path = &.{}, .ok = true };
    try testing.expect(probe.current(tab));
    tab.file.io_gen = 2;
    try testing.expect(!probe.current(tab));
    tab.file.io_gen = 0;
    tab.file.disk_epoch += 1;
    try testing.expect(!probe.current(tab));
}

test "editorio: failed or stale reload keeps the live buffer instead of taking the initial-load close path" {
    var job: IoJob = .{ .gen = 1, .file = 0, .kind = .load, .spec = &.{}, .keep_position = true, .revision = 2 };
    job.setErr("ShortRead");
    try testing.expectEqualStrings("ShortRead", reloadFailure(&job, 2).?);
    job.ok = true;
    job.not_found = true;
    try testing.expect(reloadFailure(&job, 2) != null);
    job.not_found = false;
    try testing.expect(reloadFailure(&job, 3) != null);
    try testing.expect(reloadFailure(&job, 2) == null);
}

test "editorio: a reload that cannot land raises the banner once, not a dialog per focus" {
    const a = testing.allocator;
    var view: EditorView = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
    var held: openfile.TestDoc = undefined;
    try held.init(&view, "text");
    defer held.deinit();
    const tab = &held.tab;
    tab.file.spec = @constCast("/var/log/big.log");
    const base: reload.DiskState = .{ .known = true, .present = true, .mtime_ns = 10, .size = 4, .ino = 7 };
    var grown = base;
    grown.mtime_ns = 20;
    grown.size = MAX_FILE_BYTES + 1;
    tab.file.disk = base;
    tab.file.seen = grown;
    beginLoad(tab.file, true);
    tab.file.keep_active = true;
    try testing.expect(!tab.doc.frozen);
    var job: IoJob = .{ .gen = 1, .file = 0, .kind = .load, .spec = &.{}, .keep_position = true, .revision = tab.doc.revision };
    job.setErr("SourceTooLarge");
    onLoadDone(&view, tab, &job);
    try testing.expect(!tab.file.loading and !tab.file.keep_active);
    try testing.expect(tab.file.alert == .changed);
    try testing.expectEqual(DiskAction.ignore, decideDiskAction(tab.file.disk, grown, tab.file.dismissed, tab.isDirty()));
    // Saving stays refused, and a further change is news again.
    try testing.expectEqual(base.mtime_ns, tab.file.disk.mtime_ns);
    grown.mtime_ns = 30;
    try testing.expectEqual(DiskAction.reload, decideDiskAction(tab.file.disk, grown, tab.file.dismissed, tab.isDirty()));

    // A Revert of a file nothing changed has no change to announce.
    tab.file.seen = base;
    tab.file.alert = .none;
    tab.file.dismissed = null;
    onLoadDone(&view, tab, &job);
    try testing.expect(tab.file.alert == .none and tab.file.dismissed == null);
}

test "editorio: only a missing file opens as a new one" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    const a = testing.allocator;
    const pathz = @import("../util/pathz.zig");
    var td = pathz.TempDir.make("openkind") orelse return error.SkipZigTest;
    defer td.remove();
    var z: [4][128:0]u8 = undefined;
    const secret = try std.fmt.bufPrintSentinel(&z[0], "{s}/secret", .{td.path()}, 0);
    const locked = try std.fmt.bufPrintSentinel(&z[1], "{s}/locked", .{td.path()}, 0);
    try @import("../util/atomicwrite.zig").writeFile(secret, "keep me", 0o000);
    try testing.expect(c.mkdir(locked.ptr, 0o000) == 0);
    defer _ = c.chmod(locked.ptr, 0o700);
    var svc: @import("../mux/daemon_fsops.zig").TestService = undefined;
    try svc.start(a);
    defer svc.stop();

    const Case = struct { leaf: []const u8, new: bool, err: []const u8 = "" };
    for ([_]Case{
        .{ .leaf = "absent", .new = true },
        .{ .leaf = "no/such/dir/file", .new = true },
        .{ .leaf = "secret", .new = false, .err = "permission denied" },
        .{ .leaf = "locked/file", .new = false, .err = "permission denied" },
        .{ .leaf = "locked", .new = false, .err = "path is not a regular file" },
        .{ .leaf = "secret/below", .new = false, .err = "not a directory" },
    }) |case| {
        const path = try std.fmt.bufPrint(&z[2], "{s}/{s}", .{ td.path(), case.leaf });
        var job: IoJob = .{ .gen = 1, .file = 0, .kind = .load, .spec = path };
        try job.load(&svc.fs);
        try testing.expectEqual(case.new, job.not_found);
        try testing.expectEqual(case.new, job.ok);
        try testing.expectEqualStrings(case.err, job.errText());
    }
    // The probe holds the same line: "deleted" drops the save guard.
    var seen: reload.DiskState = .{};
    try testing.expectError(error.FsOpFailed, probePath(&svc.fs, try std.fmt.bufPrint(&z[3], "{s}/locked/file", .{td.path()}), &seen));
    try probePath(&svc.fs, try std.fmt.bufPrint(&z[3], "{s}/absent", .{td.path()}), &seen);
    try testing.expect(seen.isMissing());
}

test "editorio: a first load freezes the placeholder it will replace" {
    const a = testing.allocator;
    var view: EditorView = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
    var held: openfile.TestDoc = undefined;
    try held.init(&view, "");
    defer held.deinit();
    const tab = &held.tab;
    beginLoad(tab.file, false);
    try testing.expect(tab.file.loading and tab.doc.frozen);
}

test "editorio: what is typed while the text is being read goes into it, in order" {
    const a = testing.allocator;
    var view: EditorView = .{ .allocator = a, .pass = undefined, .widgets_dead = true };
    var held: openfile.TestDoc = undefined;
    try held.init(&view, "one\ntwo\n");
    defer held.deinit();
    const tab = &held.tab;
    defer tab.ahead.deinit(a);
    view.active = tab;
    beginLoad(tab.file, false);
    try testing.expect(view.ipcInsertText("new "));
    view.runCommand(tab, .duplicate_line_down);
    try testing.expect(view.ipcInsertText("x"));
    try testing.expectEqual(@as(usize, 3), tab.ahead.acts.items.len);
    // The words are nowhere else: a close asks, and a save waits for the text.
    try testing.expect(!tab.isDirty() and tab.waits());
    try view.tabs.append(a, tab);
    defer view.tabs.deinit(a);
    try testing.expectEqual(@as(usize, 1), view.dirtyCount());
    try testing.expectEqual(@as(usize, 1), @import("editorsession.zig").storeAll(&view));
    saveTab(&view, tab);
    try testing.expectEqual(@as(usize, 4), tab.ahead.acts.items.len);
    view.doAhead(tab, .file);
    // Still not there: a file that could not be read takes nothing.
    try testing.expectEqual(@as(usize, 0), tab.ahead.acts.items.len);
    try testing.expect(!tab.isDirty());

    try testing.expect(view.ipcInsertText("new "));
    view.runCommand(tab, .duplicate_line_down);
    try testing.expect(view.ipcInsertText("x"));
    tab.file.loading = false;
    tab.doc.frozen = false;
    view.doAhead(tab, .file);
    const text = try tab.doc.materialize(a);
    defer a.free(text);
    try testing.expectEqualStrings("new one\nnew xone\ntwo\n", text);
    editorjournal.stopTimer(&view);
}

const FakeConn = struct {
    id: u32,
    healthy: bool = true,
    usable_flag: bool = true,
};

var fake_next: u32 = 1;
var fake_live: i32 = 0;

const FakeOps = struct {
    fn dial(_: ?[]const u8) !FakeConn {
        fake_live += 1;
        fake_next += 1;
        return .{ .id = fake_next };
    }
    fn usable(conn: *FakeConn) bool {
        return conn.usable_flag;
    }
    fn idleHealthy(conn: *FakeConn) bool {
        return conn.healthy;
    }
    fn reset(_: *FakeConn) void {}
    fn deinit(_: *FakeConn) void {
        fake_live -= 1;
    }
};

const FakePool = KeyedPool(FakeConn, FakeOps);

fn drainFake(p: *FakePool) void {
    for (p.idle.items) |*it| {
        FakeOps.deinit(&it.conn);
        p.alloc.free(it.host);
    }
    p.idle.deinit(p.alloc);
}

test "editorio pool: a released connection is reused on the same host only" {
    var p = FakePool{ .alloc = testing.allocator };
    defer drainFake(&p);
    fake_live = 0;
    var a = try p.acquire("box");
    try testing.expect(!a.reused);
    const id = a.conn.id;
    p.release("box", &a);
    try testing.expectEqual(@as(usize, 1), p.idleCount("box"));
    // Another host dials its own.
    var other = try p.acquire(null);
    try testing.expect(!other.reused);
    p.release(null, &other);
    var b = try p.acquire("box");
    try testing.expect(b.reused);
    try testing.expectEqual(id, b.conn.id);
    p.release("box", &b);
    try testing.expectEqual(@as(i32, 2), fake_live);
}

test "editorio pool: unusable and unhealthy connections are never handed out" {
    var p = FakePool{ .alloc = testing.allocator };
    defer drainFake(&p);
    fake_live = 0;
    var a = try p.acquire("box");
    a.conn.usable_flag = false;
    p.release("box", &a);
    try testing.expectEqual(@as(usize, 0), p.idleCount("box"));
    try testing.expectEqual(@as(i32, 0), fake_live);

    var b = try p.acquire("box");
    b.conn.healthy = false;
    p.release("box", &b);
    var c2 = try p.acquire("box");
    // The sick idle one was closed, not reused.
    try testing.expect(!c2.reused);
    p.release("box", &c2);
    try testing.expectEqual(@as(i32, 1), fake_live);
}

test "editorio pool: idle connections are capped per host" {
    var p = FakePool{ .alloc = testing.allocator };
    defer drainFake(&p);
    fake_live = 0;
    var leases: [POOL_IDLE_PER_HOST + 2]FakePool.Lease = undefined;
    for (&leases) |*l| l.* = try p.acquire("box");
    for (&leases) |*l| p.release("box", l);
    try testing.expectEqual(POOL_IDLE_PER_HOST, p.idleCount("box"));
    try testing.expectEqual(@as(i32, POOL_IDLE_PER_HOST), fake_live);
}

test "editorio: the external-change policy" {
    const base = reload.DiskState{ .known = true, .present = true, .mtime_ns = 10, .size = 4, .ino = 7, .mode = 0o644 };
    var moved = base;
    moved.mtime_ns = 20;
    moved.size = 5;
    const gone = reload.DiskState{ .known = true, .present = false };
    var chmod = base;
    chmod.mode = 0o600;
    try testing.expectEqual(DiskAction.clear, decideDiskAction(base, base, null, true));
    try testing.expectEqual(DiskAction.reload, decideDiskAction(base, moved, null, false));
    try testing.expectEqual(DiskAction.changed, decideDiskAction(base, moved, null, true));
    try testing.expectEqual(DiskAction.ignore, decideDiskAction(base, moved, moved, true));
    try testing.expectEqual(DiskAction.deleted, decideDiskAction(base, gone, null, false));
    try testing.expectEqual(DiskAction.rebaseline_mode, decideDiskAction(base, chmod, null, true));
}

test "editorio: banner sentences name the document" {
    var buf: [320:0]u8 = undefined;
    try testing.expectEqualStrings("\"a.zig\" changed on disk.", bannerText(&buf, .changed, false, "a.zig", ""));
    try testing.expectEqualStrings(
        "Save refused: \"a.zig\" changed on disk since you opened it.",
        bannerText(&buf, .changed, true, "a.zig", ""),
    );
    try testing.expectEqualStrings("\"a.zig\" no longer exists on disk.", bannerText(&buf, .deleted, false, "a.zig", ""));
    try testing.expectEqualStrings("\"a.zig\" could not be read: no answer", bannerText(&buf, .unreadable, false, "a.zig", "no answer"));
}
