//! Subprocess file-job runner (`sketerm-mux --job`).
//!
//! Heavy fs verbs (copy, delete_tree, hash) run here — one process
//! per OPERATION, spawned by the daemon: kill = cancel, SIGSTOP/SIGCONT = pause/resume, a crash
//! costs one job and never a session. Spec arrives as one JSON line
//! on stdin; progress leaves as JSON lines on stdout; the exit code
//! is redundant with the final done/error line (the daemon trusts
//! the line, and maps a lineless death to "helper died").
//!
//! This file is the runtime only: the spec, progress and journal
//! handling, the durable terminal buffering and the dispatch. Each
//! operation family lives in `jobs/` and reaches the runtime through
//! the `Job` it is handed; `cross_copy` is `crosscopy.zig`.
//!
//! Same-host retries recover the job's private sibling via jobs/copy_stage.zig.
//! Legacy .skpart files are read-only seeds. Both require a verified prefix.
//! Move recovery additionally journals copy-complete/source-deleted boundaries.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const fsserve = @import("fsserve.zig");
const fsjournal = @import("fsjournal.zig");
const crosscopy = @import("crosscopy.zig");
const platform = @import("../util/platform.zig");
const strz = @import("../util/strz.zig");
const archive = @import("jobs/archive.zig");
const copy = @import("jobs/copy.zig");
const filetools = @import("jobs/filetools.zig");
const git = @import("jobs/git.zig");
const hash = @import("jobs/hash.zig");
const media = @import("jobs/media.zig");
const preview = @import("jobs/preview.zig");
const search = @import("jobs/search.zig");
const trash = @import("jobs/trash.zig");
const tree = @import("jobs/tree.zig");
const treefiles = @import("jobs/treefiles.zig");
const settle = @import("jobs/settle.zig");

const nowMs = @import("../util/clock.zig").nowMs;

const runtime = @This();

/// Every verb the `--job` helper runs. The wire verb IS the tag name
/// (`daemon_fsjobs.jobOpFor` is a `stringToEnum`), `serve` dispatches
/// on it and `filebrowser/jobop.zig` classifies it -- one enum, so a
/// verb added here fails to compile until every consumer says what to
/// do with it. Append-only: the names are on the wire.
pub const Op = enum {
    copy,
    delete_tree,
    hash,
    find,
    grep,
    extract,
    archive_create,
    archive_list,
    archive_extract,
    trash,
    trash_restore,
    cross_copy,
    panelize,
    live_find,
    thumbnail,
    preview,
    dir_size,
    perm_tree,
    media_meta,
    preview_transport,
    preview_stream,
    git_status,
    diff,
    split,
    combine,
    secure_delete,
    git_diff,
    disk_usage,
    /// Recursive search for entries carrying a tag (`pattern`), read
    /// from each entry's tags xattr -- so tags set by another client or
    /// carried over by a copy are found too, not just indexed ones.
    tag_find,
    /// The names of the files below a folder that somebody works on.
    tree_files,
    /// Put everything that was written to the disk of a folder on it.
    settle,
};

/// The staged partial a copy writes beside its destination, and the
/// scoped temp name a symlink install goes through (a `-<job>` or
/// `-<pid>` scope is appended; the unscoped form is the legacy name
/// older helpers left behind and current ones still clean up).
pub const PART_SUFFIX = ".skpart";
pub const LINK_PART_SUFFIX = ".skpart-link";

pub const CHUNK: usize = 256 * 1024;
/// Distinguishes a helper's own durable-journal failure from transport
/// interruption when no terminal event can safely be emitted.
pub const JOURNAL_EXIT_CODE: u8 = 74;
/// The same, of a cut whose record has to say `refused` and does not.
pub const REFUSED_EXIT_CODE: u8 = 75;
/// Emit a progress line at least every this many bytes.
// 1 MiB: at typical WAN rates the panel gets a sample every second
// or two — 4 MiB made sub-4-MB/s transfers read as stalled between
// samples and turned the rate display into a sawtooth.
const PROGRESS_BYTES: u64 = 1 << 20;
/// ...and, when the entry in flight changes, no more often than this.
/// A tree of small files never crosses the byte threshold, so without
/// a second trigger the reported file would sit on the first one
/// forever; without the throttle, a 100k-entry tree would put 100k
/// path-carrying lines through the daemon. How often a human can read
/// a changing filename is the honest bound, so it is a TIME one.
const PROGRESS_FILE_MS: i64 = 150;
/// Tail of the in-flight path carried on a progress line. The tail is
/// the identifying part; the head is the job's own root anyway.
const CURRENT_FILE_MAX: usize = 512;

/// The `pattern` of an extract that ends as one new folder in `dst`, whatever
/// is in the archive, and replaces nothing. It is in the job's record, so a
/// job that starts again does the same.
pub const ONE_FOLDER = "one_folder";

pub const Spec = struct {
    op: []const u8 = "",
    src: []const u8 = "",
    dst: []const u8 = "",
    pattern: []const u8 = "",
    src_host: []const u8 = "",
    dst_host: []const u8 = "",
    @"resume": bool = false,
    no_replace: bool = false,
    /// copy: what to do about an entry INSIDE the tree whose name
    /// already exists at the destination ("" = overwrite, the
    /// historical behavior; also "skip" and "keep_both"). The
    /// top-level destination name is always the caller's — it owns
    /// the undo record that names it.
    conflict: []const u8 = "",
    /// copy of a directory onto an existing directory: "" / "merge"
    /// recurses and keeps destination-only entries (Finder merge),
    /// "replace" swaps the finished copy in and removes the old tree.
    dir_mode: []const u8 = "",
    /// copy: a failed attempt keeps its stage for a later job to continue.
    keep_partial: bool = false,
    /// copy: the failed job whose stages this one takes over (0 = none).
    inherit_job: u64 = 0,
    job_id: u64 = 0,
    journal_dir: []const u8 = "",
    /// settle: the disk, inherited open from the daemon.
    disk_fd: c_int = -1,
    /// find: only entries modified within this window (0 = all).
    within_ms: u64 = 0,
    /// preview_stream: encode from this offset.
    start_ms: u64 = 0,
    /// find: raise the match cap (0 = default; clamped to 200k).
    max_matches: u64 = 0,
    client_token: []const u8 = "",
    /// Stable logical-transfer identity (see fsjournal.Record).
    transfer_token: []const u8 = "",
    /// perm_tree: mode to apply (0o7777 mask).
    mode: u32 = 0,
    /// perm_tree: -1 leaves the current owner/group untouched.
    uid: i64 = -1,
    gid: i64 = -1,
    /// Receiver-supported preview transport codecs, preference order.
    image_codecs: []const u8 = "",
    /// preview: longest side to render at (0 = the legacy 512 px tier).
    bound: u32 = 0,
    /// The preview transport helper owns and removes its source scratch.
    delete_source: bool = false,
    /// thumbnail: cache the transport codec bytes themselves (JXL/
    /// WebP) in this host's private wire cache and serve that file,
    /// instead of installing a freedesktop PNG and re-encoding per
    /// fetch. Remote-serving hosts only — a desktop host's PNG cache
    /// is shared with its other file managers.
    wire_cache: bool = false,
    /// cross_copy: delete the source after verified installation — a
    /// cross-host MOVE as one daemon-owned job. A failed deletion
    /// fails the job with the copy intact; the retry re-verifies by
    /// hash (cheap) and redoes only the delete.
    delete_src: bool = false,
    /// cross_copy: cap the initial dial attempts per side (0 = the
    /// full reconnect budget). A DIRECT remote-to-remote attempt sets
    /// a small cap so an unreachable peer fails in seconds and the
    /// caller falls back to relaying, instead of a minute of backoff.
    dial_tries: u32 = 0,
    /// copy: hash-compare every staged file against its source before
    /// the rename installs it (files_verify_copy).
    verify: bool = false,
    /// Durable cross_copy move boundary restored from the daemon's
    /// journal ("copied", "quarantined", or "source_deleted").
    phase: []const u8 = "",
    source_quarantine: []const u8 = "",
    destination_stage: []const u8 = "",
    source_fingerprint: []const u8 = "",
    source_kind: []const u8 = "",
    source_dev: u64 = 0,
    source_ino: u64 = 0,
    recovery_attempts: u32 = 0,
    done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    files_done: u64 = 0,
    files_total: u64 = 0,
};

// ── progress emission ───────────────────────────────────────────

fn emitRaw(line: []const u8) void {
    // fd 1 is the job protocol, but under `zig build test --listen=-`
    // it is the build runner's own IPC pipe: a stray progress line
    // corrupts that protocol and hangs the whole test run. Tests that
    // want the emission checked should call the encoder directly.
    if (builtin.is_test) return;
    var off: usize = 0;
    while (off < line.len) {
        const n = c.write(1, line.ptr + off, line.len - off);
        if (n <= 0) {
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            // Daemon gone: the job has no one to report to. Keep
            // running (durability) — copies finish even reporterless.
            return;
        }
        off += @intCast(n);
    }
}

pub fn encodeEvent(buf: []u8, value: anytype) ?[]const u8 {
    var w = std.Io.Writer.fixed(buf);
    std.json.Stringify.value(value, .{}, &w) catch return null;
    w.writeByte('\n') catch return null;
    return w.buffered();
}

/// Truncating owned copy of a caller's transient slice.
fn Str(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = undefined,
        len: usize = 0,

        pub fn set(self: *@This(), text: []const u8) void {
            self.len = @min(text.len, self.buf.len);
            @memcpy(self.buf[0..self.len], text[0..self.len]);
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

/// Whether permissions `got` let the group or others do what `asked` did not.
/// A disk that knows no permissions shows everything as executable, which says
/// nothing about who may read it.
pub fn opensMore(asked: u32, got: u32) bool {
    return got & ~asked & 0o066 != 0;
}

const DurableProgress = struct {
    done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    files_done: u64 = 0,
    files_total: u64 = 0,
    phase: Str(24) = .{},
};

pub const CrossDurable = struct {
    quarantine: []const u8 = "",
    destination_stage: []const u8 = "",
    fingerprint: []const u8 = "",
    source_kind: []const u8 = "",
    source_dev: u64 = 0,
    source_ino: u64 = 0,
};

/// Durable-outcome state of the ONE job this helper process runs,
/// shared by emit/journal code that has no CrossCopy at hand.
/// Threadlocal so parallel test threads cannot share it; serve()
/// resets it wholesale.
const DurableState = struct {
    progress: DurableProgress = .{},
    retryable_cleanup: bool = false,
    cancel_requested: bool = false,
    cancel_complete: bool = false,
    delete_started: bool = false,
    error_kind: Str(64) = .{},
    message: Str(MESSAGE_MAX) = .{},
    text: Str(LOST_MAX) = .{},
    began: ?Began = null,
    /// See `fsjournal.Refused`.
    refused: bool = false,
    defer_terminal: bool = false,
    terminal_event: Str(32 * 1024) = .{},
};

/// `fsjournal.Began`, in memory that lasts as long as the job.
pub const Began = struct {
    disk: Str(1024) = .{},
    size: u64 = 0,
    mtime_ns: i64 = 0,
    copying: bool = false,
    moved: u64 = 0,

    fn of(record: ?fsjournal.Began) ?Began {
        const saved = record orelse return null;
        var out = Began{ .size = saved.size, .mtime_ns = saved.mtime_ns, .copying = saved.copying, .moved = saved.moved };
        out.setDisk(saved.disk);
        return out;
    }

    /// A path that is too long is as good as none: half of one would be another place.
    pub fn setDisk(self: *Began, path: []const u8) void {
        self.disk.set(if (path.len <= self.disk.buf.len) path else "");
    }
};

fn beganRecord() ?fsjournal.Began {
    const now = if (durable_state.began) |*b| b else return null;
    return .{ .disk = now.disk.slice(), .size = now.size, .mtime_ns = now.mtime_ns, .copying = now.copying, .moved = now.moved };
}

pub threadlocal var durable_state: DurableState = .{};

fn captureDurableProgress(value: anytype) void {
    const T = @TypeOf(value);
    if (@hasField(T, "done")) durable_state.progress.done = @intCast(value.done);
    if (@hasField(T, "total")) durable_state.progress.total = @intCast(value.total);
    if (@hasField(T, "resumed_from")) durable_state.progress.resumed_from = @intCast(value.resumed_from);
    if (@hasField(T, "files_done")) durable_state.progress.files_done = @intCast(value.files_done);
    if (@hasField(T, "files_total")) durable_state.progress.files_total = @intCast(value.files_total);
    if (@hasField(T, "phase")) durable_state.progress.phase.set(value.phase);
}

pub fn emit(value: anytype) void {
    captureDurableProgress(value);
    // A 4 KiB text preview can expand sixfold under JSON escaping.
    var buf: [32 * 1024]u8 = undefined;
    const encoded = encodeEvent(&buf, value) orelse return;
    const T = @TypeOf(value);
    if (durable_state.defer_terminal and @hasField(T, "ev")) {
        const ev: []const u8 = value.ev;
        if (std.mem.eql(u8, ev, "done") or std.mem.eql(u8, ev, "error") or std.mem.eql(u8, ev, "canceled")) {
            durable_state.terminal_event.set(encoded);
            return;
        }
    }
    emitRaw(encoded);
}

/// The longest message a job reports; it may quote a file name.
pub const MESSAGE_MAX = 512;
const NOTE_MAX = 512;
/// The longest `Progress.lostText`.
const LOST_MAX = 3 * (NOTE_MAX + 32);

/// `{f}` writes the name of what is at `path`, and of a very long one its beginning and its end, so that what is said
/// about it has room too.
pub const Name = struct {
    path: []const u8,

    pub fn format(self: Name, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const name = std.fs.path.basename(self.path);
        if (name.len <= 90) return w.writeAll(name);
        var head: usize = 50;
        while (head > 40 and name[head] & 0xc0 == 0x80) head -= 1;
        var tail = name.len - 30;
        while (tail < name.len - 20 and name[tail] & 0xc0 == 0x80) tail += 1;
        try w.print("{s}\u{2026}{s}", .{ name[0..head], name[tail..] });
    }
};

pub fn emitError(raw: []const u8) u8 {
    var buf: [MESSAGE_MAX]u8 = undefined;
    const msg = strz.displayText(&buf, raw);
    durable_state.message.set(msg);
    emit(.{ .ev = "error", .message = msg });
    return 1;
}

/// Error kind of a preview job whose generator (pdftoppm, ffmpeg,
/// rsvg-convert) is not installed on the host. A client may render the
/// file elsewhere instead (filebrowser/pdflocal.zig does for PDFs).
pub const NO_GENERATOR_KIND = "no_generator";

/// Error whose CAUSE the caller may act on structurally.
/// "unreachable" = a cross_copy side never answered the dial — the
/// browser retries the same job through a different coordinator
/// instead of burning resume attempts.
pub fn emitErrorKind(kind: []const u8, raw: []const u8) u8 {
    var buf: [MESSAGE_MAX]u8 = undefined;
    const msg = strz.displayText(&buf, raw);
    durable_state.error_kind.set(kind);
    durable_state.message.set(msg);
    emit(.{ .ev = "error", .message = msg, .kind = kind });
    return 1;
}

pub fn emitCanceled(msg: []const u8) u8 {
    durable_state.cancel_complete = true;
    durable_state.message.set(msg);
    emit(.{ .ev = "canceled", .message = msg });
    return 1;
}

/// What an operation family gets from the runtime: its spec, an
/// allocator and the event output.
///
/// Families emit only through this, so the durable terminal buffering
/// in `emit` sees every event. There is no cancel probe: those jobs
/// are canceled by killing their process, and only `cross_copy`
/// (which has its own) polls for it.
pub const Job = struct {
    allocator: std.mem.Allocator,
    spec: Spec,

    pub fn emit(_: *const Job, value: anytype) void {
        runtime.emit(value);
    }

    pub fn emitError(_: *const Job, msg: []const u8) u8 {
        return runtime.emitError(msg);
    }

    pub fn emitErrorKind(_: *const Job, kind: []const u8, msg: []const u8) u8 {
        return runtime.emitErrorKind(kind, msg);
    }

    /// An error naming `what` and the errno the failed call left behind.
    pub fn emitErrno(_: *const Job, what: []const u8) u8 {
        var buf: [128]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print("{s}: {s}", .{ what, fsserve.errnoName(@as(c_int, -1)) }) catch return runtime.emitError(what);
        return runtime.emitError(w.buffered());
    }

    pub fn emitCopyDone(_: *const Job, progress: *const Progress) void {
        runtime.emitCopyDone(progress);
    }
};

/// Byte and entry counters plus the identity of the entry in flight.
/// One instance per job; every progress line the job emits comes from
/// here, so the shape of a progress event is defined in one place.
pub const Progress = struct {
    done: u64 = 0,
    total: u64 = 0,
    since_emit: u64 = 0,
    /// Bytes a verified staged partial (or an already-identical
    /// destination file) contributed, cumulative across a tree.
    resumed: u64 = 0,
    /// Entries finished / expected. A zero total means "not a
    /// countable tree" and the client hides the counter.
    entries_done: u64 = 0,
    entries_total: u64 = 0,
    last_emit_ms: i64 = 0,
    emitted: bool = false,
    /// A sub-phase that shares the job's output stream but counts in
    /// different units (replace's pre-delete counts ENTRIES while the
    /// copy that follows counts BYTES). Reporting both would make the
    /// panel's byte counter jump and then reset.
    quiet: bool = false,
    /// The entry being processed right now, OWNED: a borrowed slice
    /// would dangle, since callers build paths in per-iteration
    /// stack buffers.
    file: [CURRENT_FILE_MAX]u8 = undefined,
    file_len: usize = 0,
    /// The path goes on the wire only when it CHANGED. Progress lines
    /// stream at high frequency, and a 4 KiB path on every one of them
    /// would cost more than the transfer it describes.
    file_dirty: bool = false,
    /// What the user has to know although the job succeeds: what it did besides, what stays in the source of a move,
    /// and what did not come along.
    told: Note = .{},
    stayed: Note = .{},
    lost: Note = .{},
    reason_buf: [600]u8 = undefined,

    /// Words for a failure that have to outlive the one who finds them.
    pub fn reason(self: *Progress, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&self.reason_buf, fmt, args) catch fmt;
    }

    /// How often something happened, and the first time in words.
    const Note = struct {
        count: u32 = 0,
        buf: [NOTE_MAX]u8 = undefined,
        len: usize = 0,

        fn add(self: *Note, comptime fmt: []const u8, args: anytype) void {
            self.count +|= 1;
            if (self.count > 1) return;
            var raw: [NOTE_MAX]u8 = undefined;
            var w = std.Io.Writer.fixed(&raw);
            w.print(fmt, args) catch {};
            self.len = strz.displayText(&self.buf, w.buffered()).len;
        }
    };

    pub fn lose(self: *Progress, comptime fmt: []const u8, args: anytype) void {
        self.lost.add(fmt, args);
    }

    pub fn stay(self: *Progress, path: []const u8, why: []const u8) void {
        self.stayed.add("{f} was not moved: {s}", .{ Name{ .path = path }, why });
    }

    pub fn tell(self: *Progress, comptime fmt: []const u8, args: anytype) void {
        self.told.add(fmt, args);
    }

    fn lostText(self: *const Progress, buf: *[LOST_MAX]u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        for ([_]*const Note{ &self.told, &self.stayed, &self.lost }) |note| {
            if (note.count == 0) continue;
            w.print("{s}{s}", .{ if (w.end > 0) "; " else "", note.buf[0..note.len] }) catch {};
            if (note.count > 1) w.print(", and {d} more like it", .{note.count - 1}) catch {};
        }
        return w.buffered();
    }

    pub fn setFile(self: *Progress, path: []const u8) void {
        var shown: [CURRENT_FILE_MAX]u8 = undefined;
        const tail = strz.displayText(&shown, if (path.len <= CURRENT_FILE_MAX) path else path[path.len - CURRENT_FILE_MAX ..]);
        if (std.mem.eql(u8, self.file[0..self.file_len], tail)) return;
        @memcpy(self.file[0..tail.len], tail);
        self.file_len = tail.len;
        self.file_dirty = true;
        if (!self.emitted or nowMs() - self.last_emit_ms >= PROGRESS_FILE_MS) self.emitNow();
    }

    pub fn entryDone(self: *Progress) bool {
        self.entries_done = std.math.add(u64, self.entries_done, 1) catch return false;
        return true;
    }

    pub fn add(self: *Progress, n: u64) bool {
        self.done = std.math.add(u64, self.done, n) catch return false;
        self.since_emit +|= n;
        if (self.since_emit >= PROGRESS_BYTES) self.emitNow();
        return true;
    }

    pub fn emitNow(self: *Progress) void {
        self.since_emit = 0;
        self.last_emit_ms = nowMs();
        self.emitted = true;
        if (self.quiet) return;
        emit(.{
            .ev = "progress",
            .done = self.done,
            .total = self.total,
            .resumed_from = self.resumed,
            .file = if (self.file_dirty) self.file[0..self.file_len] else "",
            .files_done = self.entries_done,
            .files_total = self.entries_total,
        });
        self.file_dirty = false;
    }
};

/// Interruptible sleep: SIGSTOP/SIGCONT (the daemon's pause control)
/// lands as EINTR here, and the remaining time is what the loop waits.
pub fn sleepMs(ms: u32) void {
    var ts = c.struct_timespec{
        .tv_sec = @intCast(ms / 1000),
        .tv_nsec = @intCast((ms % 1000) * 1_000_000),
    };
    while (true) {
        const r = c.nanosleep(&ts, &ts);
        if (r == 0) return;
        if (std.posix.errno(r) != .INTR) return;
    }
}

/// The one cancellation probe of a durable job: sticky once seen and
/// never true past the deletion boundary (crosscopy owns the rule).
pub fn cancelRequested(spec: Spec) bool {
    return crosscopy.durableCancelRequested(spec.journal_dir, spec.job_id);
}

// ── entry point (`--job`) ───────────────────────────────────────

/// Read the one-line JSON spec from stdin and run the job. The
/// process exists for exactly this operation.
pub fn serve(allocator: std.mem.Allocator) u8 {
    durable_state = .{};
    // A daemon restart closes the progress pipe. The operation must
    // continue rather than dying from SIGPIPE while reporting progress.
    platform.ignoreSigpipe();
    // Roomy enough for a media_meta batch: one line carries a base
    // directory plus a name list the daemon caps at 16 KiB, and every
    // separator costs six bytes once JSON-escaped.
    var spec_buf: [128 * 1024]u8 = undefined;
    var len: usize = 0;
    while (len < spec_buf.len) {
        const n = c.read(0, spec_buf[len..].ptr, spec_buf.len - len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        len += @intCast(n);
        if (std.mem.indexOfScalar(u8, spec_buf[0..len], '\n') != null) break;
    }
    const line_end = std.mem.indexOfScalar(u8, spec_buf[0..len], '\n') orelse len;
    const parsed = std.json.parseFromSlice(Spec, allocator, spec_buf[0..line_end], .{
        .ignore_unknown_fields = true,
    }) catch return emitError("bad job spec");
    defer parsed.deinit();
    var spec = parsed.value;
    // A durable job publishes its terminal event only after the same
    // outcome is in the journal. Otherwise a client can observe and
    // acknowledge "failed" immediately before cancellation recovery
    // commits the record back to "running".
    durable_state.defer_terminal = spec.job_id != 0 and spec.journal_dir.len != 0;
    durable_state.progress.done = spec.done;
    durable_state.progress.total = spec.total;
    durable_state.progress.resumed_from = spec.resumed_from;
    durable_state.progress.files_done = spec.files_done;
    durable_state.progress.files_total = spec.files_total;
    const record = loadRecord(allocator, spec);
    defer if (record) |r| r.deinit();
    if (record) |r| {
        durable_state.began = Began.of(r.value.began);
        durable_state.refused = r.value.refused != null and std.mem.eql(u8, r.value.src, spec.src) and std.mem.eql(u8, r.value.dst, spec.dst);
        if (durable_state.refused) {
            spec.phase = r.value.phase;
            spec.source_kind = r.value.source_kind;
            spec.source_dev = r.value.source_dev;
            spec.source_ino = r.value.source_ino;
        }
    }
    durable_state.progress.phase.set(spec.phase);

    const job = Job{ .allocator = allocator, .spec = spec };
    @import("../util/crashlog.zig").identify("sketerm-mux file job {d} ({s})", .{ spec.job_id, spec.op });
    const rc: u8 = if (std.meta.stringToEnum(Op, spec.op)) |op| switch (op) {
        .copy => copy.runCopy(&job),
        .delete_tree => tree.runDeleteTree(&job),
        .hash => hash.runHash(&job),
        .find => search.runSearch(&job, false),
        .grep => search.runSearch(&job, true),
        .tag_find => search.runTagFind(&job),
        .extract => archive.runExtract(&job),
        .archive_create => archive.runArchiveCreate(&job),
        .archive_list => archive.runArchiveList(&job),
        .archive_extract => archive.runArchiveExtractMember(&job),
        .trash => trash.runTrash(&job),
        .trash_restore => trash.runTrashRestore(&job),
        .cross_copy => crosscopy.run(allocator, spec),
        .panelize => search.runPanelize(&job),
        .live_find => search.runLiveFind(&job),
        .dir_size => tree.runDirSize(&job),
        .disk_usage => tree.runDiskUsage(&job),
        .perm_tree => tree.runPermTree(&job),
        .thumbnail => preview.runPreview(&job, true),
        .preview => preview.runPreview(&job, false),
        .preview_transport => preview.runPreviewTransport(&job),
        .preview_stream => preview.runPreviewStream(&job),
        .media_meta => media.runMediaMeta(&job),
        .git_status => git.runGitStatus(&job),
        .git_diff => git.runGitDiff(&job),
        .tree_files => treefiles.run(&job),
        .settle => settle.run(&job),
        .diff => filetools.runDiff(&job),
        .split => filetools.runSplit(&job),
        .combine => filetools.runCombine(&job),
        .secure_delete => filetools.runSecureDelete(&job),
    } else emitError("unknown job op");
    const terminal_state = if (rc == 0)
        "done"
    else if (durable_state.cancel_complete)
        "canceled"
    else if (durable_state.retryable_cleanup)
        "running"
    else
        "failed";
    // On journal failure publish nothing. The daemon observes helper
    // exit, persists its own terminal reconciliation, and only then
    // emits an error; emitting here would recreate the exact
    // terminal-before-journal race this buffer prevents.
    const saved_state = saveHelperJournal(allocator, spec, terminal_state) catch return if (durable_state.refused) REFUSED_EXIT_CODE else JOURNAL_EXIT_CODE;
    durable_state.defer_terminal = false;
    if (!std.mem.eql(u8, saved_state, terminal_state)) {
        if (std.mem.eql(u8, saved_state, "canceled")) {
            emit(.{ .ev = "canceled", .message = "transfer canceled; source left in place" });
        } else if (std.mem.eql(u8, saved_state, "running")) {
            emit(.{
                .ev = "error",
                .message = "cancel requested; resolving the durable source state",
                .kind = "retryable_cleanup",
            });
        }
    } else if (durable_state.terminal_event.len > 0) {
        emitRaw(durable_state.terminal_event.slice());
    }
    // Without a record there is no such file, and its name would be in "/".
    if (spec.journal_dir.len > 0 and (std.mem.eql(u8, saved_state, "done") or std.mem.eql(u8, saved_state, "canceled")))
        _ = fsjournal.clearCancel(spec.journal_dir, spec.job_id);
    return rc;
}

/// The record of this job as it is on the disk now.
fn loadRecord(allocator: std.mem.Allocator, spec: Spec) ?std.json.Parsed(fsjournal.Record) {
    if (spec.job_id == 0 or spec.journal_dir.len == 0) return null;
    var buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{d}.json", .{ spec.journal_dir, spec.job_id }) catch return null;
    return fsjournal.load(allocator, path) catch null;
}

fn saveHelperJournal(allocator: std.mem.Allocator, spec: Spec, state: []const u8) ![]const u8 {
    if (spec.job_id == 0 or spec.journal_dir.len == 0) return state;
    var control: ?fsjournal.ControlLock = null;
    if ((spec.delete_src or spec.no_replace) and std.mem.eql(u8, spec.op, "cross_copy"))
        control = try fsjournal.lockControl(spec.journal_dir, spec.job_id);
    defer if (control) |guard| guard.release();
    var acknowledged = false;
    var old_done = spec.done;
    var old_total = spec.total;
    var old_resumed = spec.resumed_from;
    var old_files_done = spec.files_done;
    var old_files_total = spec.files_total;
    var old_phase = spec.phase;
    var old_quarantine = spec.source_quarantine;
    var old_destination_stage = spec.destination_stage;
    var old_fingerprint = spec.source_fingerprint;
    var old_source_kind = spec.source_kind;
    var old_source_dev = spec.source_dev;
    var old_source_ino = spec.source_ino;
    var parsed_old = loadRecord(allocator, spec);
    defer if (parsed_old) |*p| p.deinit();
    {
        if (parsed_old) |*p| {
            acknowledged = p.value.acknowledged;
            old_done = p.value.done;
            old_total = p.value.total;
            old_resumed = p.value.resumed_from;
            old_files_done = p.value.files_done;
            old_files_total = p.value.files_total;
            if (fsjournal.phaseRank(p.value.phase) > fsjournal.phaseRank(old_phase)) old_phase = p.value.phase;
            // The spec came from an older version of this record.
            old_quarantine = p.value.source_quarantine;
            old_destination_stage = p.value.destination_stage;
            old_fingerprint = p.value.source_fingerprint;
            old_source_kind = p.value.source_kind;
            old_source_dev = p.value.source_dev;
            old_source_ino = p.value.source_ino;
        }
    }
    const reported_phase = durable_state.progress.phase.slice();
    const phase = if (fsjournal.phaseRank(reported_phase) > fsjournal.phaseRank(old_phase)) reported_phase else old_phase;
    var saved_state: []const u8 = state;
    var message: []const u8 = durable_state.message.slice();
    var error_kind: []const u8 = durable_state.error_kind.slice();
    if (std.mem.eql(u8, state, "failed") and !durable_state.cancel_requested and
        fsjournal.cancelRequested(spec.journal_dir, spec.job_id))
    {
        // The failure raced cancellation. Source placement is not proven
        // here, even before copied (an atomic rename may be between
        // durable phases), so leave it to a recovery resolver.
        saved_state = "running";
        message = "cancel requested; resolving the durable source state";
        error_kind = "retryable_cleanup";
    }
    try fsjournal.save(spec.journal_dir, .{
        .id = spec.job_id,
        .op = spec.op,
        .state = saved_state,
        .src = spec.src,
        .dst = spec.dst,
        .pattern = spec.pattern,
        .src_host = spec.src_host,
        .dst_host = spec.dst_host,
        .@"resume" = spec.@"resume",
        .conflict = spec.conflict,
        .no_replace = spec.no_replace,
        .delete_src = spec.delete_src,
        .verify = spec.verify,
        .phase = phase,
        .source_quarantine = old_quarantine,
        .destination_stage = old_destination_stage,
        .source_fingerprint = old_fingerprint,
        .source_kind = old_source_kind,
        .source_dev = old_source_dev,
        .source_ino = old_source_ino,
        .began = beganRecord(),
        .refused = if (durable_state.refused) .{} else null,
        .recovery_attempts = spec.recovery_attempts,
        .pid = c.getpid(),
        .done = @max(old_done, durable_state.progress.done),
        .total = @max(old_total, durable_state.progress.total),
        .resumed_from = @max(old_resumed, durable_state.progress.resumed_from),
        .files_done = @max(old_files_done, durable_state.progress.files_done),
        .files_total = @max(old_files_total, durable_state.progress.files_total),
        .message = message,
        .text = if (std.mem.eql(u8, saved_state, "done")) durable_state.text.slice() else "",
        .error_kind = error_kind,
        .client_token = spec.client_token,
        .transfer_token = spec.transfer_token,
        .acknowledged = acknowledged,
    });
    return saved_state;
}

pub fn saveCrossPhase(spec: Spec, phase: []const u8, progress: *const Progress, durable: CrossDurable) bool {
    durable_state.progress.done = progress.done;
    durable_state.progress.total = progress.total;
    durable_state.progress.resumed_from = progress.resumed;
    durable_state.progress.files_done = progress.entries_done;
    durable_state.progress.files_total = progress.entries_total;
    if (spec.job_id == 0 or spec.journal_dir.len == 0) {
        durable_state.progress.phase.set(phase);
        return true;
    }
    var lost: [LOST_MAX]u8 = undefined;
    fsjournal.save(spec.journal_dir, .{
        .id = spec.job_id,
        .op = spec.op,
        .state = "running",
        .src = spec.src,
        .dst = spec.dst,
        .pattern = spec.pattern,
        .src_host = spec.src_host,
        .dst_host = spec.dst_host,
        .@"resume" = spec.@"resume",
        .conflict = spec.conflict,
        .no_replace = spec.no_replace,
        .delete_src = spec.delete_src,
        .verify = spec.verify,
        .phase = phase,
        .source_quarantine = durable.quarantine,
        .destination_stage = durable.destination_stage,
        .source_fingerprint = durable.fingerprint,
        .source_kind = durable.source_kind,
        .source_dev = durable.source_dev,
        .source_ino = durable.source_ino,
        .began = beganRecord(),
        .refused = if (durable_state.refused) .{} else null,
        .recovery_attempts = spec.recovery_attempts,
        .pid = c.getpid(),
        .done = progress.done,
        .total = progress.total,
        .resumed_from = progress.resumed,
        .files_done = progress.entries_done,
        .files_total = progress.entries_total,
        // Nothing follows that would say it once more.
        .text = if (std.mem.eql(u8, phase, "source_deleted")) progress.lostText(&lost) else "",
        .error_kind = "",
        .client_token = spec.client_token,
        .transfer_token = spec.transfer_token,
    }) catch return false;
    durable_state.progress.phase.set(phase);
    return true;
}

/// Write `fsjournal.Refused` down before anybody hears why. If that fails, the last record has it, or the exit code.
pub fn saveRefused(allocator: std.mem.Allocator, journal_dir: []const u8, job_id: u64) void {
    if (durable_state.refused) return;
    durable_state.refused = true;
    var saved = loadRecord(allocator, .{ .journal_dir = journal_dir, .job_id = job_id }) orelse return;
    defer saved.deinit();
    saved.value.refused = .{};
    saved.value.began = beganRecord();
    fsjournal.save(journal_dir, saved.value) catch {};
}

pub fn emitCrossPhase(phase: []const u8, progress: *const Progress) void {
    emit(.{
        .ev = "progress",
        .done = progress.done,
        .total = progress.total,
        .resumed_from = progress.resumed,
        .files_done = progress.entries_done,
        .files_total = progress.entries_total,
        .phase = phase,
    });
}

pub fn persistCrossPhase(spec: Spec, phase: []const u8, progress: *const Progress, durable: CrossDurable) bool {
    if (!saveCrossPhase(spec, phase, progress, durable)) return false;
    emitCrossPhase(phase, progress);
    return true;
}

/// Terminal event of a copy job. Its shape is shared by the file and
/// the tree path so the two can never drift.
pub fn emitCopyDone(progress: *const Progress) void {
    var lost: [LOST_MAX]u8 = undefined;
    const text = progress.lostText(&lost);
    // Also for the record: nobody hears the event when the daemon is gone.
    durable_state.text.set(text);
    emit(.{
        .ev = "done",
        .done = progress.done,
        .total = progress.total,
        .resumed_from = progress.resumed,
        .files_done = progress.entries_done,
        .files_total = progress.entries_total,
        .text = text,
    });
}

/// The end of a move whose helper died after its last step, with what that wrote down.
pub fn emitMoveDone(allocator: std.mem.Allocator, spec: Spec) void {
    const record = loadRecord(allocator, spec);
    defer if (record) |r| r.deinit();
    durable_state.text.set(if (record) |r| r.value.text else "");
    emit(.{
        .ev = "done",
        .done = spec.done,
        .total = spec.total,
        .resumed_from = spec.resumed_from,
        .files_done = spec.files_done,
        .files_total = spec.files_total,
        .phase = "source_deleted",
        .text = durable_state.text.slice(),
    });
}

// ── tests ───────────────────────────────────────────────────────

test "a note counts what stays apart from what got lost, and a long name leaves room for the reason" {
    var progress = Progress{};
    const long = "/d/" ++ "\u{e9}" ++ @as([200]u8, @splat('n')) ++ "\u{e9}.txt";
    progress.lose("the tags of {f} were not kept", .{Name{ .path = "/s/a" }});
    progress.stay(long, "it was changed meanwhile");
    progress.stay("/s/b", "never told");
    progress.stay("/s/c", "never told");
    var buf: [LOST_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("\u{e9}" ++ @as([48]u8, @splat('n')) ++ "\u{2026}" ++ @as([24]u8, @splat('n')) ++
        "\u{e9}.txt was not moved: it was changed meanwhile, and 2 more like it; the tags of a were not kept", progress.lostText(&buf));
}

test "preview event carries a fully escaped 4 KiB text head" {
    var text: [4096]u8 = undefined;
    @memset(&text, 1);
    var encoded: [32 * 1024]u8 = undefined;
    const line = encodeEvent(&encoded, .{ .ev = "done", .text = &text }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(line.len > text.len);
    try std.testing.expectEqual(@as(u8, '\n'), line[line.len - 1]);
}

test "durable terminal events stay buffered until journal commit" {
    durable_state.defer_terminal = true;
    durable_state.terminal_event.len = 0;
    defer {
        durable_state.defer_terminal = false;
        durable_state.terminal_event.len = 0;
    }

    emit(.{ .ev = "error", .message = "deferred", .kind = "transport" });
    try std.testing.expect(durable_state.terminal_event.len > 0);
    const buffered = durable_state.terminal_event.slice();
    try std.testing.expect(std.mem.indexOf(u8, buffered, "\"ev\":\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buffered, "\"message\":\"deferred\"") != null);

    durable_state.defer_terminal = false;
    durable_state.terminal_event.len = 0;
    emit(.{ .ev = "progress", .done = @as(u64, 1) });
    try std.testing.expectEqual(@as(usize, 0), durable_state.terminal_event.len);
}

test "helper journals retain progress and explicit move phase" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const dir = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/jobs", .{&tmp.sub_path});
    const spec = Spec{
        .op = "cross_copy",
        .src = "/source",
        .dst = "/destination",
        .src_host = "src",
        .dst_host = "dst",
        .@"resume" = true,
        .delete_src = true,
        .no_replace = true,
        .job_id = 73,
        .journal_dir = dir,
        .client_token = "move-73",
    };
    const progress = Progress{
        .done = 99,
        .total = 123,
        .resumed = 11,
        .entries_done = 7,
        .entries_total = 9,
        .quiet = true,
    };
    durable_state.progress = .{};
    durable_state.cancel_requested = false;
    durable_state.error_kind.set("permanent");
    durable_state.message.set("copy failed permanently");
    try t.expect(persistCrossPhase(spec, "copied", &progress, .{
        .quarantine = "/.sketerm-move-73-deadbeef",
        .fingerprint = "0123456789abcdef",
        .source_kind = "file",
        .source_dev = 4,
        .source_ino = 5,
    }));
    // A terminal error carries no counters. Its final helper write must
    // preserve the durable copy boundary and progress rather than zero it.
    durable_state.progress.done = 0;
    durable_state.progress.total = 0;
    durable_state.progress.resumed_from = 0;
    durable_state.progress.files_done = 0;
    durable_state.progress.files_total = 0;
    durable_state.progress.phase.len = 0;
    _ = try saveHelperJournal(t.allocator, spec, "failed");
    const path = try std.fmt.allocPrint(arena.allocator(), "{s}/73.json", .{dir});
    const parsed = try fsjournal.load(arena.allocator(), path);
    defer parsed.deinit();
    try t.expectEqualStrings("failed", parsed.value.state);
    try t.expectEqualStrings("copied", parsed.value.phase);
    try t.expectEqual(@as(u64, 99), parsed.value.done);
    try t.expectEqual(@as(u64, 123), parsed.value.total);
    try t.expectEqual(@as(u64, 11), parsed.value.resumed_from);
    try t.expectEqual(@as(u64, 7), parsed.value.files_done);
    try t.expectEqual(@as(u64, 9), parsed.value.files_total);
    try t.expect(parsed.value.no_replace);
    try t.expectEqualStrings("/.sketerm-move-73-deadbeef", parsed.value.source_quarantine);
    try t.expectEqualStrings("0123456789abcdef", parsed.value.source_fingerprint);
    try t.expectEqualStrings("file", parsed.value.source_kind);
    try t.expectEqual(@as(u64, 4), parsed.value.source_dev);
    try t.expectEqual(@as(u64, 5), parsed.value.source_ino);
    try t.expectEqualStrings("copy failed permanently", parsed.value.message);
    try t.expectEqualStrings("permanent", parsed.value.error_kind);
}
