//! fsdrive: mux file-service client (fs_op / fs_write frames).
//!
//! The client half of the file service (src/ui/browser/CLAUDE.md):
//! rich listings, live directory views with pushed deltas, ranged
//! read/write, and the small mutation verbs —
//! all over one mux connection (local socket, SSH, or UDP; the
//! transport is Conn's business). GTK-free and libc-only so it serves
//! the GUI browser pane, MCP tools, and headless smokes alike.
//!
//! No-hang invariant: every send and wait is deadline-bounded; replies
//! are matched by the `req` nonce in the fs_reply HEADER, never by
//! arrival order, and fs_delta pushes arriving mid-wait are stashed.

const std = @import("std");
const reflect = @import("../util/reflect.zig");
const rawname = @import("../util/rawname.zig");
const c = @import("../c.zig").c;
const client = @import("../mux/client.zig");
const wire = @import("../mux/wire.zig");
pub const fsserve = @import("../mux/fsserve.zig");
/// The gutter's model, shared with the daemon that fills it: the
/// `git_diff` job parses on the host and ships `gitdiff.Run`s, so
/// producer and consumer cannot drift.
pub const gitdiff = @import("../editor/gitdiff.zig");

const nowMs = @import("../util/clock.zig").nowMs;
const pathz = @import("../util/pathz.zig");
const platform = @import("../util/platform.zig");

pub const Entry = fsserve.Entry;

/// Inactivity bound on any single fs round trip: the wait dies only
/// after this long with NO bytes arriving. A slow link that is still
/// moving data is alive, not timed out (the old flat completion
/// deadline tore down healthy connections mid-chunk).
pub const OP_TIMEOUT_MS: i64 = 10_000;
/// Hard cap on one op wait however slowly bytes trickle in — keeps
/// the no-hang invariant under the 150s MCP watchdog.
pub const OP_CAP_MS: i64 = 120_000;
/// Assumed worst-case honest uplink for sizing write waits: a bulk
/// fs_write's ack cannot arrive before the payload has left, so the
/// wait budget grows with the payload (flat 10s misread a working
/// slow uplink as a dead link).
const WRITE_MIN_RATE: u64 = 32 * 1024; // bytes/sec

/// Idle-wait budget covering `bytes` of not-yet-acknowledged uploads
/// at the worst-case honest uplink (see WRITE_MIN_RATE). Pipelined
/// writers add this to OP_TIMEOUT_MS when awaiting a write ack.
pub fn uploadBudgetMs(bytes: u64) i64 {
    return @intCast(@min(@as(u64, @intCast(OP_CAP_MS - OP_TIMEOUT_MS)), bytes / (WRITE_MIN_RATE / 1000)));
}

/// Bytes per staged fs_write in writeFileAtomic — the same 1 MiB
/// fstransfer moves, comfortably inside wire.MAX_FRAME.
pub const SAVE_CHUNK: usize = 1 << 20;

pub const Error = error{
    NotConnected,
    Timeout,
    /// Daemon answered ok:false — message in `lastErr()`.
    FsOpFailed,
    BadReply,
    /// Caller-side argument the client library refuses to send.
    BadRequest,
    /// install: the destination changed underneath the caller. The
    /// destination's fresh identity is in `lastConflict()`.
    Conflict,
    OutOfMemory,
};

/// A collected listing (open_view or one-shot list). Entry strings
/// live in the listing's own arena.
pub const Listing = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8 = "",
    entries: []Entry = &.{},
    truncated: bool = false,
    /// Entries left out because their name is not UTF-8.
    skipped_names: u32 = 0,
    /// The daemon could not register a filesystem watch for this
    /// view (kqueue descriptors / inotify slots exhausted): the
    /// entries are real, but no delta will ever update them. A fresh
    /// listing is the only way to re-read.
    watch_limit: bool = false,
    /// Device id of the listed directory: what decides whether a hard
    /// link INTO it could work, without a per-entry cost.
    dev: u64 = 0,

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
    }
};

/// The `fs_delta` frame as the daemon writes it: THE declaring home of
/// that shape, parsed by every client (the browser included).
pub const DeltaWire = struct {
    view: u32 = 0,
    gone: bool = false,
    resync: bool = false,
    changes: []Delta.Change = &.{},
};

/// One pushed view delta. Owned by its arena; free via deinit.
pub const Delta = struct {
    arena: std.heap.ArenaAllocator,
    view: u32 = 0,
    gone: bool = false,
    resync: bool = false,
    changes: []Change = &.{},

    pub const Change = struct {
        op: []const u8 = "",
        name: []const u8 = "",
        entry: ?Entry = null,
    };

    pub fn deinit(self: *Delta) void {
        self.arena.deinit();
    }
};

pub const WriteFlags = struct {
    create: bool = false,
    truncate: bool = false,
    append: bool = false,
    exclusive: bool = false,
    /// The permissions of a file this creates, the umask taken off. Needs `caps.fs_create_mode`, as `held` does.
    mode: ?u32 = null,
    /// The program opened the file before it became read-only.
    held: bool = false,
    /// The daemon keeps the file open until it is asked to `fsync` it, and does that through what wrote it: to anybody
    /// else Linux may not tell that a write failed. An older daemon opens it once more.
    keep: bool = false,

    fn byte(self: WriteFlags) u8 {
        var b: u8 = 0;
        if (self.create) b |= 1;
        if (self.truncate) b |= 2;
        if (self.append) b |= 4;
        if (self.exclusive) b |= 8;
        if (self.mode != null) b |= 16;
        if (self.held) b |= 32;
        if (self.keep) b |= 64;
        return b;
    }
};

/// Result of a ranged read. `mtime_ns`/`ino` come from the fd the
/// bytes were read through, so they are a race-free baseline for a
/// later conflict-checked save (0 from a daemon that predates them).
pub const ReadInfo = struct {
    size: u64,
    eof: bool,
    mtime_ns: i64 = 0,
    ino: u64 = 0,
};

/// The destination's stat identity after an install — the caller's
/// next conflict baseline, and what a refused install reports about
/// the file that changed. Scalars only: no arena to outlive the call.
pub const InstallResult = struct {
    mtime_ns: i64 = 0,
    mtime_ms: i64 = 0,
    size: u64 = 0,
    mode: u32 = 0,
    ino: u64 = 0,

    fn of(e: Entry) InstallResult {
        return .{
            .mtime_ns = e.mtime_ns,
            .mtime_ms = e.mtime_ms,
            .size = e.size,
            .mode = e.mode,
            .ino = e.ino,
        };
    }
};

pub const StatFs = struct {
    bsize: u64 = 0,
    frsize: u64 = 0,
    blocks: u64 = 0,
    bfree: u64 = 0,
    bavail: u64 = 0,
    files: u64 = 0,
    ffree: u64 = 0,
    namemax: u64 = 255,
};

/// One row of a job_list reply.
pub const JobRow = struct {
    job: u64 = 0,
    op: []const u8 = "",
    state: []const u8 = "",
    done: u64 = 0,
    total: u64 = 0,
    src: []const u8 = "",
    dst: []const u8 = "",
    src_host: []const u8 = "",
    dst_host: []const u8 = "",
    client_token: []const u8 = "",
    message: []const u8 = "",
};

/// One attribute of an `attr_list` reply.
pub const WireAttr = fsserve.Attr;

/// Superset JSON shape of every fs_reply; absent fields keep their
/// defaults, unknown (future) fields are ignored.
/// One host-side application (the `apps` op).
/// One `tag_list` row (mux/tagindex.zig `TagCount`).
pub const WireTag = struct {
    name: []const u8 = "",
    count: u32 = 0,
};

pub const WireApp = struct {
    name: []const u8 = "",
    exec: []const u8 = "",
    mimes: []const u8 = "",
};

/// One freedesktop user directory the host reports (`homedir`).
pub const WireUserDir = struct {
    label: []const u8 = "",
    path: []const u8 = "",
};

/// The `fs_reply` frame: THE declaring home of every field any client
/// reads from it. Every op answers with a subset; the rest keep their
/// defaults, so one struct serves listings, stats, job starts, host
/// identities and statfs alike.
pub const Reply = struct {
    req: u32 = 0,
    ok: bool = false,
    @"error": []const u8 = "",
    /// Failure class of a refusal: only "transport"/"unreachable" earn
    /// automatic retries.
    kind: []const u8 = "",
    path: []const u8 = "",
    entries: []Entry = &.{},
    more: bool = false,
    truncated: bool = false,
    /// Entries of the listing left out because their name is not UTF-8.
    skipped_names: u32 = 0,
    /// This live view holds NO filesystem watch, because the host ran
    /// out of watch capacity (kqueue descriptors, inotify slots). The
    /// rows are real; nothing will update them.
    watch_limit: bool = false,
    /// `attr_list`: the entry's `user.` attributes; "(binary)" stands for a
    /// value that is no text, or too long to be sent.
    attrs: []WireAttr = &.{},
    /// `attr_list`: more users than the owner and the group have rights.
    acl: bool = false,
    /// `stat` answers with ONE entry rather than a listing.
    entry: ?Entry = null,
    size: u64 = 0,
    eof: bool = false,
    written: u64 = 0,
    /// rename, mkdir: it is done, but the disk refused the sync of the folder.
    unsynced: bool = false,
    job: u64 = 0,
    /// A job start echoes the job's current progress (a restarted job
    /// is already under way).
    state: []const u8 = "",
    done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    file: []const u8 = "",
    files_done: u64 = 0,
    files_total: u64 = 0,
    jobs: []JobRow = &.{},
    apps: []WireApp = &.{},
    /// `tag_list`: every tag in use on the host with its entry count.
    tags: []WireTag = &.{},
    bsize: u64 = 0,
    frsize: u64 = 0,
    blocks: u64 = 0,
    bfree: u64 = 0,
    /// statfs: free space = bavail * frsize.
    bavail: u64 = 0,
    files: u64 = 0,
    ffree: u64 = 0,
    namemax: u64 = 255,
    /// hold_disk: the name to ask a sync by, 0 when that disk cannot be synced as a whole; `dev` is its number.
    disk: u32 = 0,
    /// hold_disk: whether that disk has a journal (`platform.Disk`).
    journaled: bool = false,
    home: []const u8 = "",
    cache: []const u8 = "",
    /// The HOST's freedesktop template directory (XDG_TEMPLATES_DIR),
    /// resolved by the daemon that owns the files.
    templates: []const u8 = "",
    /// The HOST's home trash `files` directory (same reply); empty
    /// from a daemon too old to report it.
    trash: []const u8 = "",
    /// The HOST's existing freedesktop user directories (Downloads,
    /// Pictures, ...) for the sidebar; same `homedir` reply.
    dirs: []WireUserDir = &.{},
    /// Device id of a listed directory: the hard-link pre-check.
    dev: u64 = 0,
    mtime_ns: i64 = 0,
    ino: u64 = 0,
};

/// The host's own directory identities. Resolved by the daemon that
/// owns the files, so a remote host answers with ITS paths.
pub const HostDirs = struct {
    home: []const u8 = "",
    cache: []const u8 = "",
    templates: []const u8 = "",
    /// Home trash `files` directory; "" from a daemon that predates it.
    trash: []const u8 = "",
};

// ── batched media metadata ──────────────────────────────────────
//
// One request names many files; the daemon answers with one match
// event per name, each carrying a flat key/value list (the namespace
// is documented in src/mux/mediameta.zig). Extraction and caching
// happen on the host that owns the files: no per-row round trip and
// no file bytes on the wire.

/// Separator inside a media_meta name list. ASCII US survives JSON
/// transport and is not something real filenames usefully carry.
pub const MEDIA_SEP: u8 = 0x1F;
/// Names per request; the daemon rejects a larger batch outright, so
/// callers must chunk (the browser asks for the VISIBLE rows).
pub const MEDIA_BATCH_MAX: usize = 128;

pub const MediaField = struct { k: []const u8 = "", v: []const u8 = "" };

/// One file's metadata. `note` is set instead of `fields` when the
/// daemon skipped the file (not a regular file, unreadable, empty).
pub const MediaResult = struct {
    path: []const u8 = "",
    kind: []const u8 = "",
    cached: bool = false,
    note: []const u8 = "",
    fields: []const MediaField = &.{},

    pub fn get(self: MediaResult, key: []const u8) ?[]const u8 {
        for (self.fields) |f| {
            if (std.mem.eql(u8, f.k, key)) return f.v;
        }
        return null;
    }
};

/// The `fs_job` frame as the daemon writes it: THE declaring home of
/// a job event's shape. `JobEvent` is this plus an owning arena, and a
/// comptime check below keeps the two field sets identical.
pub const JobEventWire = struct {
    job: u64 = 0,
    ev: []const u8 = "",
    state: []const u8 = "",
    done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    hash: []const u8 = "",
    message: []const u8 = "",
    path: []const u8 = "",
    line: u64 = 0,
    text: []const u8 = "",
    kind: []const u8 = "",
    size: u64 = 0,
    allocated: u64 = 0,
    items: u64 = 0,
    errors: u64 = 0,
    skipped: u64 = 0,
    mtime_ms: i64 = 0,
    mode: u32 = 0,
    matches: u64 = 0,
    truncated: bool = false,
    watches: u64 = 0,
    watch_limit: bool = false,
    rejected: u64 = 0,
    exit_status: i64 = 0,
    duration_ms: u64 = 0,
    encoder: []const u8 = "",
    file: []const u8 = "",
    files_done: u64 = 0,
    files_total: u64 = 0,
    meta: []const MediaField = &.{},
    cached: bool = false,
    keep: bool = false,
    xy: []const u8 = "",
    orig: []const u8 = "",
    repo: bool = false,
    tracked: bool = false,
    branch: []const u8 = "",
    upstream: []const u8 = "",
    ahead: i64 = 0,
    behind: i64 = 0,
    have_ab: bool = false,
    detached: bool = false,
    initial: bool = false,
    root: bool = false,

    /// True for the events that end a job.
    pub fn terminal(self: *const JobEventWire) bool {
        return std.mem.eql(u8, self.ev, "done") or std.mem.eql(u8, self.ev, "error") or
            std.mem.eql(u8, self.ev, "canceled");
    }
};

comptime {
    for (reflect.fields(JobEventWire)) |f| {
        if (!@hasField(JobEvent, f.name)) @compileError("JobEvent lacks wire field " ++ f.name);
        if (@FieldType(JobEvent, f.name) != f.type) @compileError("JobEvent field type drifted from the wire: " ++ f.name);
    }
    if (reflect.fields(JobEvent).len != reflect.fields(JobEventWire).len + 1)
        @compileError("JobEvent carries a field the wire shape does not declare");
}

/// One pushed fs_job event, arena-owned.
pub const JobEvent = struct {
    arena: std.heap.ArenaAllocator,
    job: u64 = 0,
    ev: []const u8 = "",
    state: []const u8 = "",
    done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    hash: []const u8 = "",
    message: []const u8 = "",
    /// find/grep match payload (ev == "match").
    path: []const u8 = "",
    line: u64 = 0,
    text: []const u8 = "",
    kind: []const u8 = "",
    size: u64 = 0,
    allocated: u64 = 0,
    items: u64 = 0,
    errors: u64 = 0,
    skipped: u64 = 0,
    mtime_ms: i64 = 0,
    /// Permission bits of a find/live/panelize match.
    mode: u32 = 0,
    matches: u64 = 0,
    truncated: bool = false,
    /// Live-query status detail (ev == "ready"): how many directories
    /// the query watches, and whether the watch cap stopped it.
    watches: u64 = 0,
    watch_limit: bool = false,
    /// panelize: output lines that named nothing on disk, plus the
    /// command's exit status (both on the done event).
    rejected: u64 = 0,
    exit_status: i64 = 0,
    /// preview_stream: the source's total duration (0 = unknown) and
    /// the encoder the host settled on ("x264" / "vaapi").
    duration_ms: u64 = 0,
    encoder: []const u8 = "",
    /// Progress detail: the entry in flight (sticky daemon-side, so
    /// present on every event once the job has named one) plus the
    /// entry counters of a tree operation.
    file: []const u8 = "",
    files_done: u64 = 0,
    files_total: u64 = 0,
    /// media_meta match payload: extracted fields plus whether the
    /// daemon served them from its cache.
    meta: []const MediaField = &.{},
    cached: bool = false,
    /// done: `path` is a persistent host-side cache file.
    keep: bool = false,
    /// git_status match detail: the two porcelain-v2 columns (`M.`,
    /// `.M`, `??`, `UU`, …) and a rename/copy source path.
    xy: []const u8 = "",
    orig: []const u8 = "",
    /// git_status `repo` event: the branch header of the browsed
    /// root, and whether it is a repository at all.
    /// git_diff sends the same event for its own three states, of
    /// which only `repo`, `tracked`, `initial` and `truncated` mean
    /// anything.
    repo: bool = false,
    /// git_diff `repo` event: git tracks the file.
    tracked: bool = false,
    branch: []const u8 = "",
    upstream: []const u8 = "",
    ahead: i64 = 0,
    behind: i64 = 0,
    have_ab: bool = false,
    detached: bool = false,
    initial: bool = false,
    root: bool = false,

    pub fn deinit(self: *JobEvent) void {
        self.arena.deinit();
    }

    pub fn terminal(self: *const JobEvent) bool {
        return std.mem.eql(u8, self.ev, "done") or std.mem.eql(u8, self.ev, "error") or
            std.mem.eql(u8, self.ev, "canceled");
    }
};

/// Final outcome of a job wait — fixed buffers, no ownership.
pub const JobEnd = struct {
    ok: bool = false,
    canceled: bool = false,
    bytes_done: u64 = 0,
    total: u64 = 0,
    resumed_from: u64 = 0,
    hash: [64]u8 = undefined,
    has_hash: bool = false,
    message: [@import("../mux/fsjob.zig").MESSAGE_MAX]u8 = undefined,
    message_len: usize = 0,

    pub fn messageText(self: *const JobEnd) []const u8 {
        return self.message[0..self.message_len];
    }
};

/// One pipelined op in flight (see Fs.readSubmit, Fs.ask). Owned by
/// the Fs until awaitSubmitted hands it (and its buffer) to the caller.
pub const PendingOp = struct {
    req: u32,
    kind: enum { read, write, job, ask },
    done: bool = false,
    failed: bool = false,
    /// read: collected fs_data payload bytes. ask: the reply as it came.
    data: std.ArrayList(u8) = .empty,
    info: ReadInfo = .{ .size = 0, .eof = false },
    written: u64 = 0,
    /// job: the id the daemon minted (0 = the reply named none).
    job: u64 = 0,
};

pub const Fs = struct {
    allocator: std.mem.Allocator,
    conn: client.Conn,
    next_req: u32 = 1,
    /// Pipelined reads/writes awaiting their reply. Bounded by the
    /// caller's window; every receive loop routes frames here so a
    /// blocking op in between cannot drop pipelined read data.
    pending_ops: std.ArrayList(PendingOp) = .empty,
    /// fs_delta frames that arrived while awaiting a reply; consumed
    /// via takeDelta(). Bounded by consumption — a caller that opens
    /// views must drain deltas.
    deltas: std.ArrayList(Delta) = .empty,
    /// fs_job frames stashed the same way; consumed via takeJobEvent
    /// / waitJobEnd.
    job_events: std.ArrayList(JobEvent) = .empty,
    last_err: [192]u8 = undefined,
    last_err_len: usize = 0,
    /// Set by the last install refused as `conflict`.
    conflict: ?InstallResult = null,
    /// Distinguishes concurrent atomic saves from one connection.
    save_seq: u32 = 0,
    /// A deadline/error after partial frame delivery makes the stream
    /// framing unsafe to reuse; the owner must reconnect it.
    send_broken: bool = false,
    /// The caller is a window, whose names are text: they are converted on
    /// the way in and out (`util/rawname.zig`).
    text_names: bool = false,
    /// `rename`, `mkdir` and `deletePath` do not wait for the disk. For a caller that got a `holdDisk` for
    /// everything it changes, and counts on nothing before `startSettle` ended well.
    lazy: bool = false,
    /// Whether a `rename` or `mkdir` was `unsynced`.
    unsynced: bool = false,

    /// Adopt an already hello-probed connection (ownership moves).
    pub fn initConn(allocator: std.mem.Allocator, conn: client.Conn) Fs {
        return .{ .allocator = allocator, .conn = conn };
    }

    /// `initConn` for a window.
    pub fn initWindow(allocator: std.mem.Allocator, conn: client.Conn) Fs {
        return .{ .allocator = allocator, .conn = conn, .text_names = true };
    }

    /// A frame's JSON, every string in it a copy: the frame goes first.
    fn parse(self: *const Fs, comptime T: type, arena: std.mem.Allocator, payload: []const u8) !T {
        if (self.text_names) return rawname.readOwned(T, arena, payload);
        return std.json.parseFromSliceLeaky(T, arena, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    /// Connect to a daemon socket and complete the hello probe.
    pub fn connect(allocator: std.mem.Allocator, sock_path: []const u8) !Fs {
        const conn = try client.Conn.connectProbed(allocator, sock_path);
        return .{ .allocator = allocator, .conn = conn };
    }

    pub fn deinit(self: *Fs) void {
        self.cancelSubmitted();
        self.pending_ops.deinit(self.allocator);
        for (self.deltas.items) |*d| d.deinit();
        self.deltas.deinit(self.allocator);
        for (self.job_events.items) |*e| e.deinit();
        self.job_events.deinit(self.allocator);
        self.conn.deinit();
    }

    pub fn lastErr(self: *const Fs) []const u8 {
        return self.last_err[0..self.last_err_len];
    }

    /// The destination identity reported by the last Error.Conflict.
    pub fn lastConflict(self: *const Fs) ?InstallResult {
        return self.conflict;
    }

    /// Exposes the transport for integration into an external poll loop.
    pub fn pollFd(self: *const Fs) c_int {
        return self.conn.fd;
    }

    pub fn usable(self: *const Fs) bool {
        return !self.send_broken;
    }

    pub fn setErr(self: *Fs, msg: []const u8) void {
        const n = @min(msg.len, self.last_err.len);
        @memcpy(self.last_err[0..n], msg[0..n]);
        self.last_err_len = n;
    }

    fn nextReq(self: *Fs) u32 {
        const r = self.next_req;
        self.next_req +%= 1;
        if (self.next_req == 0) self.next_req = 1;
        return r;
    }

    fn stashDelta(self: *Fs, payload: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        const a = arena.allocator();
        // alloc_always: the frame payload dies with the caller's scope —
        // parsed strings must never alias it.
        const parsed = self.parse(DeltaWire, a, payload) catch {
            arena.deinit();
            return;
        };
        self.deltas.append(self.allocator, .{
            .arena = arena,
            .view = parsed.view,
            .gone = parsed.gone,
            .resync = parsed.resync,
            .changes = parsed.changes,
        }) catch arena.deinit();
    }

    fn stashJobEvent(self: *Fs, payload: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        const parsed = self.parse(JobEventWire, arena.allocator(), payload) catch {
            arena.deinit();
            return;
        };
        var ev: JobEvent = .{ .arena = arena };
        inline for (reflect.fields(JobEventWire)) |f| @field(ev, f.name) = @field(parsed, f.name);
        self.job_events.append(self.allocator, ev) catch arena.deinit();
    }

    /// Route any pushed frame to its stash, and a pipelined op's reply or
    /// data to its pending entry, so a receive loop never drops either.
    fn stashPush(self: *Fs, ftype: wire.FrameType, payload: []const u8) void {
        switch (ftype) {
            .fs_delta => self.stashDelta(payload),
            .fs_job => self.stashJobEvent(payload),
            // A pipelined op's reply can land while a job is awaited;
            // dropping it here would leave that op waiting forever.
            .fs_data => self.routePendingData(payload),
            .fs_reply => self.routePendingReply(payload),
            else => {},
        }
    }

    fn routePendingReply(self: *Fs, payload: []const u8) void {
        if (self.pending_ops.items.len == 0) return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rep = self.parse(Reply, scratch.allocator(), payload) catch return;
        _ = self.completePending(&rep, payload);
    }

    /// Pop the oldest pending delta (caller deinits), draining any
    /// bytes already on the socket first — never blocks.
    pub fn takeDelta(self: *Fs) ?Delta {
        _ = self.conn.fillAvailable();
        while (self.conn.takeFrame() catch null) |f| {
            defer f.deinit(self.allocator);
            self.stashPush(f.ftype, f.payload);
        }
        if (self.deltas.items.len == 0) return null;
        return self.deltas.orderedRemove(0);
    }

    /// Pop the oldest pending job event (caller deinits); non-blocking.
    pub fn takeJobEvent(self: *Fs) ?JobEvent {
        _ = self.conn.fillAvailable();
        while (self.conn.takeFrame() catch null) |f| {
            defer f.deinit(self.allocator);
            self.stashPush(f.ftype, f.payload);
        }
        if (self.job_events.items.len == 0) return null;
        return self.job_events.orderedRemove(0);
    }

    /// Wait for one job's NEXT event of any kind (progress included),
    /// preserving events for other jobs. Null on timeout.
    pub fn waitJobEvent(self: *Fs, job: u64, timeout_ms: i64) Error!?JobEvent {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            var i: usize = 0;
            while (i < self.job_events.items.len) : (i += 1) {
                if (self.job_events.items[i].job == job) return self.job_events.orderedRemove(i);
            }
            const remain = deadline - nowMs();
            if (remain <= 0) return null;
            const frame = self.conn.recvFrameFor(remain) catch |err| switch (err) {
                error.Timeout => return null,
                else => return Error.NotConnected,
            };
            defer frame.deinit(self.allocator);
            self.stashPush(frame.ftype, frame.payload);
        }
    }

    /// Wait for one job's terminal event while preserving events for other jobs.
    pub fn waitJobTerminal(self: *Fs, job: u64, timeout_ms: i64) Error!JobEvent {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            var i: usize = 0;
            while (i < self.job_events.items.len) {
                const event = &self.job_events.items[i];
                if (event.job != job or !event.terminal()) {
                    i += 1;
                    continue;
                }
                return self.job_events.orderedRemove(i);
            }
            const remain = deadline - nowMs();
            if (remain <= 0) return Error.Timeout;
            const frame = self.conn.recvFrameFor(remain) catch |err| switch (err) {
                error.Timeout => return Error.Timeout,
                else => return Error.NotConnected,
            };
            defer frame.deinit(self.allocator);
            self.stashPush(frame.ftype, frame.payload);
        }
    }

    /// Block (bounded) until at least one delta is pending or the
    /// timeout passes. Returns the number of pending deltas.
    pub fn waitDelta(self: *Fs, timeout_ms: i64) usize {
        const deadline = nowMs() + timeout_ms;
        while (self.deltas.items.len == 0) {
            const remain = deadline - nowMs();
            if (remain <= 0) break;
            const f = self.conn.recvFrameFor(remain) catch break;
            defer f.deinit(self.allocator);
            self.stashPush(f.ftype, f.payload);
        }
        return self.deltas.items.len;
    }

    /// Await the fs_reply matching `req`, stashing deltas and dropping
    /// stale replies meanwhile. On success the parsed Reply is arena-
    /// allocated into `arena`.
    fn awaitReply(self: *Fs, arena: std.mem.Allocator, req: u32, timeout_ms: i64) Error!Reply {
        const rep = try self.awaitReplyRaw(arena, req, timeout_ms);
        if (!rep.ok) {
            self.setErr(rep.@"error");
            return Error.FsOpFailed;
        }
        return rep;
    }

    /// awaitReply without the ok check: for verbs whose FAILURE reply
    /// carries payload the caller needs (install's conflict entry).
    fn awaitReplyRaw(self: *Fs, arena: std.mem.Allocator, req: u32, timeout_ms: i64) Error!Reply {
        const cap_deadline = nowMs() + @max(timeout_ms, OP_CAP_MS);
        while (true) {
            const cap_remain = cap_deadline - nowMs();
            if (cap_remain <= 0) return Error.Timeout;
            const f = self.conn.recvFrameProgressive(timeout_ms, cap_remain) catch |err| switch (err) {
                error.Timeout => return Error.Timeout,
                else => return Error.NotConnected,
            };
            defer f.deinit(self.allocator);
            switch (f.ftype) {
                .fs_delta, .fs_job => self.stashPush(f.ftype, f.payload),
                .fs_data => self.routePendingData(f.payload),
                .fs_reply => {
                    // alloc_always: f.payload is freed on return; the
                    // reply must own its strings (use-after-free bug
                    // class — flaky SEGV in the smoke, once).
                    const rep = self.parse(Reply, arena, f.payload) catch return Error.BadReply;
                    if (rep.req != req) {
                        // A pipelined op's reply, or a stale reply for
                        // an abandoned request.
                        _ = self.completePending(&rep, f.payload);
                        continue;
                    }
                    return rep;
                },
                .err => {
                    self.setErr(f.payload);
                    return Error.FsOpFailed;
                },
                else => {},
            }
        }
    }

    fn sendJsonFor(self: *Fs, ftype: wire.FrameType, value: anytype, timeout_ms: i64) Error!void {
        if (self.send_broken) return Error.NotConnected;
        self.conn.sendJsonUntil(ftype, value, nowMs() + timeout_ms) catch |err| switch (err) {
            error.OutOfMemory => return Error.OutOfMemory,
            error.Timeout => {
                self.send_broken = true;
                return Error.Timeout;
            },
            else => {
                self.send_broken = true;
                return Error.NotConnected;
            },
        };
    }

    fn sendFrameFor(self: *Fs, ftype: wire.FrameType, payload: []const u8, timeout_ms: i64) Error!void {
        if (self.send_broken) return Error.NotConnected;
        self.conn.sendFrameUntil(ftype, payload, nowMs() + timeout_ms) catch |err| switch (err) {
            error.OutOfMemory => return Error.OutOfMemory,
            error.Timeout => {
                self.send_broken = true;
                return Error.Timeout;
            },
            else => {
                self.send_broken = true;
                return Error.NotConnected;
            },
        };
    }

    fn sendOpFor(self: *Fs, op: []const u8, req: u32, args: anytype, timeout_ms: i64) Error!void {
        const Base = struct {
            req: u32,
            op: []const u8,
            path: []const u8 = "",
            to: []const u8 = "",
            view: u32 = 0,
            off: u64 = 0,
            len: u32 = 0,
            @"resume": bool = false,
            no_replace: bool = false,
            conflict: []const u8 = "",
            dir_mode: []const u8 = "",
            keep_partial: bool = false,
            job: u64 = 0,
            pattern: []const u8 = "",
            /// find/live_find: only entries modified inside this
            /// window (0 = all), and a raised match cap.
            within_ms: u64 = 0,
            start_ms: u64 = 0,
            max_matches: u64 = 0,
            mode: u32 = 0,
            create_mode: ?u32 = null,
            held: bool = false,
            lazy: bool = false,
            disk: u32 = 0,
            verify: bool = false,
            uid: ?u32 = null,
            gid: ?u32 = null,
            size: u64 = 0,
            atime_ms: ?i64 = null,
            mtime_ms: ?i64 = null,
            src_host: []const u8 = "",
            dst_host: []const u8 = "",
            client_token: []const u8 = "",
            /// Stable logical-transfer identity kept across retry
            /// attempts (client_token rotates per attempt). A daemon
            /// that knows it restarts the failed job that owns the
            /// staged data; old daemons ignore the field.
            transfer_token: []const u8 = "",
            /// cross_copy move + dial cap (see CrossOpts).
            delete_src: bool = false,
            dial_tries: u32 = 0,
            exact: bool = false,
            attrs: []const u8 = "",
            raw_names: bool = false,
            only: ?[]const []const u8 = null,
            image_codecs: []const u8 = "",
            bound: u32 = 0,
            /// install: the destination mtime the caller last saw.
            expected_mtime_ns: ?i64 = null,
        };
        var b: Base = .{ .req = req, .op = op, .lazy = self.lazy };
        inline for (reflect.fields(@TypeOf(args))) |fld| {
            @field(b, fld.name) = @field(args, fld.name);
        }
        if (!self.text_names) return self.sendJsonFor(.fs_op, b, timeout_ms);
        b.raw_names = true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        try self.sendJsonFor(.fs_op, try rawname.bytesIn(arena.allocator(), b), timeout_ms);
    }

    fn sendOp(self: *Fs, op: []const u8, req: u32, args: anytype) Error!void {
        try self.sendOpFor(op, req, args, OP_TIMEOUT_MS);
    }

    /// Collect a chunked listing reply run into one Listing.
    fn collectListing(self: *Fs, req: u32) Error!Listing {
        var out: Listing = .{ .arena = std.heap.ArenaAllocator.init(self.allocator) };
        errdefer out.deinit();
        const a = out.arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;

        while (true) {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const rep = try self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS);
            if (out.path.len == 0 and rep.path.len > 0)
                out.path = a.dupe(u8, rep.path) catch return Error.OutOfMemory;
            if (rep.dev != 0) out.dev = rep.dev;
            if (rep.truncated) out.truncated = true;
            out.skipped_names = @max(out.skipped_names, rep.skipped_names);
            if (rep.watch_limit) out.watch_limit = true;
            for (rep.entries) |e| {
                entries.append(a, dupeEntry(a, e) catch return Error.OutOfMemory) catch
                    return Error.OutOfMemory;
            }
            if (!rep.more) break;
        }
        out.entries = entries.items;
        return out;
    }

    fn dupeMediaResult(a: std.mem.Allocator, ev: *const JobEvent) !MediaResult {
        const fields = try a.alloc(MediaField, ev.meta.len);
        for (ev.meta, 0..) |f, i|
            fields[i] = .{ .k = try a.dupe(u8, f.k), .v = try a.dupe(u8, f.v) };
        return .{
            .path = try a.dupe(u8, ev.path),
            .kind = try a.dupe(u8, ev.kind),
            .cached = ev.cached,
            .note = try a.dupe(u8, ev.text),
            .fields = fields,
        };
    }

    fn dupeEntry(a: std.mem.Allocator, e: Entry) !Entry {
        var d = e;
        d.name = try a.dupe(u8, e.name);
        d.kind = try a.dupe(u8, e.kind);
        if (e.target) |t| d.target = try a.dupe(u8, t);
        d.tags = try a.dupe(u8, e.tags);
        if (e.attrs.len > 0) {
            const values = try a.alloc([]const u8, e.attrs.len);
            for (e.attrs, 0..) |v, i| values[i] = try a.dupe(u8, v);
            d.attrs = values;
        }
        return d;
    }

    /// Open a live directory view: full listing now, fs_delta pushes
    /// until closeView. `view_id` is caller-chosen and client-scoped.
    pub fn openView(self: *Fs, view_id: u32, path: []const u8) Error!Listing {
        const req = self.nextReq();
        try self.sendOp("open_view", req, .{ .path = path, .view = view_id });
        return self.collectListing(req);
    }

    /// One-shot listing whose entries also carry the values of
    /// `attrs` (comma-separated user.* names), in request order.
    pub fn listAttrs(self: *Fs, path: []const u8, attrs: []const u8) Error!Listing {
        const req = self.nextReq();
        try self.sendOp("list", req, .{ .path = path, .attrs = attrs });
        return self.collectListing(req);
    }

    /// Every `user.` attribute of one entry (`attrs`), and `acl`; the rows
    /// live in `arena`.
    pub fn attrList(self: *Fs, arena: std.mem.Allocator, path: []const u8) Error!Reply {
        const req = self.nextReq();
        try self.sendOp("attr_list", req, .{ .path = path });
        return self.awaitReply(arena, req, OP_TIMEOUT_MS);
    }

    /// Set (or remove, with an empty value) one extended attribute.
    pub fn attrSet(self: *Fs, path: []const u8, name: []const u8, value: []const u8) Error!void {
        try self.simpleOp("attr_set", .{ .path = path, .pattern = name, .to = value });
    }

    /// Replace an entry's tags (comma-separated; "" clears). The daemon
    /// also records them in its tag index.
    pub fn tagSet(self: *Fs, path: []const u8, tags: []const u8) Error!void {
        try self.simpleOp("tag_set", .{ .path = path, .to = tags });
    }

    /// Every tag in use on the host (the daemon's verified tag index).
    /// Rows live in `arena`.
    pub fn tagList(self: *Fs, arena: std.mem.Allocator) Error![]WireTag {
        const req = self.nextReq();
        // Every fs_op names an absolute path; the index is host-wide.
        try self.sendOp("tag_list", req, .{ .path = "/" });
        const rep = try self.awaitReply(arena, req, OP_TIMEOUT_MS);
        return rep.tags;
    }

    /// Recursive search under `root` for entries carrying `tag`;
    /// "match" job events like `startFind`.
    pub fn startTagFind(self: *Fs, root: []const u8, tag: []const u8) Error!u64 {
        return self.startJob("tag_find", .{ .path = root, .pattern = tag });
    }

    /// Refresh an open view: the file browser's reload shape, which
    /// keeps the subscription and its snapshot boundary.
    pub fn listView(self: *Fs, view_id: u32, path: []const u8) Error!Listing {
        const req = self.nextReq();
        try self.sendOp("list", req, .{ .path = path, .view = view_id });
        return self.collectListing(req);
    }

    /// One-shot listing, no subscription.
    pub fn list(self: *Fs, path: []const u8) Error!Listing {
        const req = self.nextReq();
        try self.sendOp("list", req, .{ .path = path });
        return self.collectListing(req);
    }

    /// `list` for copying: every entry, whatever bytes its name holds.
    pub fn listRaw(self: *Fs, path: []const u8) Error!Listing {
        const req = self.nextReq();
        try self.sendOp("list", req, .{ .path = path, .raw_names = true });
        return self.collectListing(req);
    }

    /// What `path` has of `names`, as `fsserve.looseName` tells them apart: the entries say nothing but their names. Of
    /// more than 4096, or from a daemon that does not know `only`, all that is there comes back.
    pub fn listNames(self: *Fs, path: []const u8, names: []const []const u8) Error!Listing {
        const req = self.nextReq();
        try self.sendOp("list", req, .{ .path = path, .raw_names = true, .only = if (names.len <= 4096) names else &.{} });
        return self.collectListing(req);
    }

    pub fn closeView(self: *Fs, view_id: u32) Error!void {
        const req = self.nextReq();
        try self.sendOp("close_view", req, .{ .view = view_id });
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        _ = try self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS);
    }

    /// Stat one path. Returned entry strings live in `arena` (caller-
    /// provided so the result can outlive the call).
    pub fn statPath(self: *Fs, arena: std.mem.Allocator, path: []const u8) Error!Entry {
        const req = self.nextReq();
        try self.sendOp("stat", req, .{ .path = path });
        const rep = try self.awaitReply(arena, req, OP_TIMEOUT_MS);
        return rep.entry orelse Error.BadReply;
    }

    /// Where a path leads once its symlinks are followed, and what is there (null: nothing that can be stat'ed).
    pub const Followed = struct { path: []const u8, entry: ?Entry };

    /// Follow the links in `path`'s last component, one lstat per hop, so it works against any daemon.
    /// The result borrows `buf` and `arena`.
    pub fn followLinks(self: *Fs, arena: std.mem.Allocator, buf: *[4096]u8, path: []const u8) Error!Followed {
        if (path.len == 0) return Error.BadRequest;
        var cur = std.fmt.bufPrint(buf, "{s}", .{path}) catch return Error.BadRequest;
        for (0..pathz.MAX_LINK_HOPS + 1) |_| {
            const e = self.statPath(arena, cur) catch |err| {
                if (err == Error.FsOpFailed) return .{ .path = cur, .entry = null };
                return err;
            };
            if (!std.mem.eql(u8, e.kind, "link")) return .{ .path = cur, .entry = e };
            const target = e.target orelse "";
            if (target.len == 0) {
                self.setErr("unreadable symbolic link");
                return Error.FsOpFailed;
            }
            var next_buf: [4096]u8 = undefined;
            const next = pathz.linkTarget(&next_buf, cur, target) orelse return Error.BadRequest;
            cur = std.fmt.bufPrint(buf, "{s}", .{next}) catch return Error.BadRequest;
        }
        self.setErr("LOOP");
        return Error.FsOpFailed;
    }

    /// statPath, following symlinks to the file a read/write would
    /// actually land on. The daemon's `stat` is an LSTAT, so a
    /// symlinked document otherwise reports the LINK's identity —
    /// which never moves when the target is rewritten, and is exactly
    /// what an external-modification check must not compare against.
    pub fn statFollow(self: *Fs, arena: std.mem.Allocator, path: []const u8) Error!Entry {
        var buf: [4096]u8 = undefined;
        return (try self.followLinks(arena, &buf, path)).entry orelse Error.FsOpFailed;
    }

    pub fn mkdir(self: *Fs, path: []const u8) Error!void {
        try self.simpleOp("mkdir", .{ .path = path });
    }

    /// @param mode the permissions, the umask taken off. @throws BadRequest without `caps.fs_create_mode`.
    pub fn mkdirMode(self: *Fs, path: []const u8, mode: u32) Error!void {
        if (!self.conn.caps.fs_create_mode) return Error.BadRequest;
        try self.simpleOp("mkdir", .{ .path = path, .create_mode = mode });
    }

    /// Make a folder that nobody else can enter, until `chmod` says who may.
    pub fn mkdirPrivate(self: *Fs, path: []const u8) Error!void {
        if (self.conn.caps.fs_create_mode) return self.mkdirMode(path, 0o700);
        try self.mkdir(path);
        self.chmod(path, 0o700) catch {};
    }

    pub fn rename(self: *Fs, from: []const u8, to: []const u8) Error!void {
        try self.simpleOp("rename", .{ .path = from, .to = to });
    }

    pub fn renameNoReplace(self: *Fs, from: []const u8, to: []const u8) Error!void {
        if (!self.conn.caps.copy_no_replace) return Error.BadRequest;
        try self.simpleOp("rename", .{ .path = from, .to = to, .no_replace = true });
    }

    /// Delete ONE entry (file/link/empty dir) — recursive delete is a
    /// phase-2 job.
    pub fn deletePath(self: *Fs, path: []const u8) Error!void {
        try self.simpleOp("delete", .{ .path = path });
    }

    pub fn unlink(self: *Fs, path: []const u8) Error!void {
        try self.simpleOp("unlink", .{ .path = path });
    }

    pub fn rmdir(self: *Fs, path: []const u8) Error!void {
        try self.simpleOp("rmdir", .{ .path = path });
    }

    /// Create a symlink at `path` pointing to `target`.
    pub fn symlink(self: *Fs, target: []const u8, path: []const u8) Error!void {
        try self.simpleOp("symlink", .{ .path = path, .to = target });
    }

    /// Create a hard link at `path` for the existing file `target`.
    /// Fails with a described error across filesystems or on a
    /// directory — both are impossible, not merely unusual.
    pub fn hardlink(self: *Fs, target: []const u8, path: []const u8) Error!void {
        try self.simpleOp("hardlink", .{ .path = path, .to = target });
    }

    /// This host's home / cache / template directories, arena-owned.
    pub fn hostDirs(self: *Fs, arena: std.mem.Allocator) Error!HostDirs {
        const req = self.nextReq();
        try self.sendOp("homedir", req, .{ .path = "/" });
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rep = try self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS);
        return .{
            .home = arena.dupe(u8, rep.home) catch return Error.OutOfMemory,
            .cache = arena.dupe(u8, rep.cache) catch return Error.OutOfMemory,
            .templates = arena.dupe(u8, rep.templates) catch return Error.OutOfMemory,
            .trash = arena.dupe(u8, rep.trash) catch return Error.OutOfMemory,
        };
    }

    pub fn chmod(self: *Fs, path: []const u8, mode: u32) Error!void {
        try self.simpleOp("chmod", .{ .path = path, .mode = mode });
    }

    /// `chmod` for what this client made: also takes away what the folder it was
    /// made in gave to others by an access list. An older daemon leaves that.
    pub fn chmodExact(self: *Fs, path: []const u8, mode: u32) Error!void {
        try self.simpleOp("chmod", .{ .path = path, .mode = mode, .exact = true });
    }

    pub fn chown(self: *Fs, path: []const u8, uid: ?u32, gid: ?u32) Error!void {
        try self.simpleOp("chown", .{ .path = path, .uid = uid, .gid = gid });
    }

    pub fn truncate(self: *Fs, path: []const u8, size: u64) Error!void {
        try self.simpleOp("truncate", .{ .path = path, .size = size });
    }

    /// For a program that opened the file before it became read-only. @throws BadRequest without `caps.fs_create_mode`.
    pub fn truncateHeld(self: *Fs, path: []const u8, size: u64) Error!void {
        if (!self.conn.caps.fs_create_mode) return Error.BadRequest;
        try self.simpleOp("truncate", .{ .path = path, .size = size, .held = true });
    }

    pub fn utimens(self: *Fs, path: []const u8, atime_ms: ?i64, mtime_ms: ?i64) Error!void {
        try self.simpleOp("utimens", .{ .path = path, .atime_ms = atime_ms, .mtime_ms = mtime_ms });
    }

    pub fn access(self: *Fs, path: []const u8, mode: u32) Error!void {
        try self.simpleOp("access", .{ .path = path, .mode = mode });
    }

    pub fn fsync(self: *Fs, path: []const u8) Error!void {
        try self.simpleOp("fsync", .{ .path = path });
    }

    pub fn statFs(self: *Fs, path: []const u8) Error!StatFs {
        const req = self.nextReq();
        try self.sendOp("statfs", req, .{ .path = path });
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rep = try self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS);
        return .{
            .bsize = rep.bsize,
            .frsize = rep.frsize,
            .blocks = rep.blocks,
            .bfree = rep.bfree,
            .bavail = rep.bavail,
            .files = rep.files,
            .ffree = rep.ffree,
            .namemax = rep.namemax,
        };
    }

    /// A disk that the daemon has open for this connection, and for no other.
    pub const Held = struct { id: u32, dev: u64, kind: platform.Disk.Kind };

    /// Let changes below the folder `path` wait for one `startSettle` (`lazy`). Asked before the first of them,
    /// since Linux tells only those who had the disk open already that a write failed. Null when it must not be.
    pub fn holdDisk(self: *Fs, path: []const u8) Error!?Held {
        if (!self.conn.caps.fs_settle) return null;
        const req = self.nextReq();
        try self.sendOp("hold_disk", req, .{ .path = path });
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const got = self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS) catch |err|
            return if (err == Error.FsOpFailed) null else err;
        return if (got.disk == 0) null else .{ .id = got.disk, .dev = got.dev, .kind = if (got.journaled) .journaled else .bare };
    }

    fn simpleOp(self: *Fs, op: []const u8, args: anytype) Error!void {
        const req = self.nextReq();
        try self.sendOp(op, req, args);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        if ((try self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS)).unsynced) self.unsynced = true;
    }

    /// Wait on for the newest blocking op after it timed out. On a link that only fell silent this
    /// reply is the one thing that says whether a change was made.
    pub fn awaitLast(self: *Fs, idle_ms: i64) Error!void {
        const last = if (self.next_req == 1) std.math.maxInt(u32) else self.next_req - 1;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        _ = try self.awaitReply(scratch.allocator(), last, idle_ms);
    }

    // ── pipelined reads/writes ──────────────────────────────────
    //
    // Replies are matched by req nonce, never arrival order, so a
    // caller may keep several reads and writes outstanding and the
    // wire stays full instead of paying one round trip per chunk
    // (the stop-and-wait shape that halved cross-host throughput).
    // The daemon serves one connection's requests strictly in
    // submission order, which is what makes a pipelined truncating
    // first write safe.

    fn pendingIndex(self: *Fs, req: u32) ?usize {
        for (self.pending_ops.items, 0..) |*p, i| {
            if (p.req == req) return i;
        }
        return null;
    }

    /// Route one fs_data frame to its pending read, if any.
    fn routePendingData(self: *Fs, payload: []const u8) void {
        if (payload.len < 12) return;
        const req = std.mem.readInt(u32, payload[0..4], .little);
        const i = self.pendingIndex(req) orelse return;
        const p = &self.pending_ops.items[i];
        if (p.kind != .read or p.done) return;
        p.data.appendSlice(self.allocator, payload[12..]) catch {
            p.done = true;
            p.failed = true;
            self.setErr("out of memory collecting read data");
        };
    }

    /// Complete a pending op from an fs_reply and its text. Returns true
    /// when the reply belonged to one.
    fn completePending(self: *Fs, rep: *const Reply, payload: []const u8) bool {
        const i = self.pendingIndex(rep.req) orelse return false;
        const p = &self.pending_ops.items[i];
        if (p.done) return true;
        p.done = true;
        if (p.kind == .ask) {
            p.data.appendSlice(self.allocator, payload) catch {
                p.failed = true;
                self.setErr("out of memory collecting a reply");
            };
            return true;
        }
        if (!rep.ok) {
            p.failed = true;
            self.setErr(rep.@"error");
            return true;
        }
        p.info = .{ .size = rep.size, .eof = rep.eof, .mtime_ns = rep.mtime_ns, .ino = rep.ino };
        p.written = rep.written;
        p.job = rep.job;
        return true;
    }

    /// Submit a ranged read without waiting; pair with awaitSubmitted.
    pub fn readSubmit(self: *Fs, path: []const u8, off: u64, len: u32) Error!u32 {
        const req = self.nextReq();
        self.pending_ops.append(self.allocator, .{ .req = req, .kind = .read }) catch
            return Error.OutOfMemory;
        self.sendOp("read", req, .{ .path = path, .off = off, .len = len }) catch |err| {
            _ = self.pending_ops.pop();
            return err;
        };
        return req;
    }

    /// Submit an offset write without waiting; pair with awaitSubmitted.
    /// `data` is fully copied onto the wire before this returns.
    pub fn writeSubmit(self: *Fs, path: []const u8, off: u64, data: []const u8, flags: WriteFlags) Error!u32 {
        if (path.len > std.math.maxInt(u16)) return Error.BadRequest;
        const req = self.nextReq();
        self.pending_ops.append(self.allocator, .{ .req = req, .kind = .write }) catch
            return Error.OutOfMemory;
        self.sendWriteFor(req, path, off, data, flags, OP_TIMEOUT_MS + uploadBudgetMs(data.len)) catch |err| {
            const i = self.pendingIndex(req).?;
            _ = self.pending_ops.orderedRemove(i);
            return err;
        };
        return req;
    }

    /// Send any op without waiting; `answer` gives its reply. A caller with many small things to do puts them on the
    /// wire together: over a network each round trip takes longer than the thing itself.
    pub fn ask(self: *Fs, op: []const u8, args: anytype) Error!u32 {
        const req = self.nextReq();
        self.pending_ops.append(self.allocator, .{ .req = req, .kind = .ask }) catch
            return Error.OutOfMemory;
        self.sendOp(op, req, args) catch |err| {
            self.forget(req);
            return err;
        };
        return req;
    }

    /// `write` as an `ask`.
    pub fn askWrite(self: *Fs, path: []const u8, off: u64, data: []const u8, flags: WriteFlags) Error!u32 {
        if (path.len > std.math.maxInt(u16)) return Error.BadRequest;
        const req = self.nextReq();
        self.pending_ops.append(self.allocator, .{ .req = req, .kind = .ask }) catch
            return Error.OutOfMemory;
        self.sendWriteFor(req, path, off, data, flags, OP_TIMEOUT_MS + uploadBudgetMs(data.len)) catch |err| {
            self.forget(req);
            return err;
        };
        return req;
    }

    /// The reply to an `ask`, with `arena` for its strings. A refusal is `FsOpFailed`, with the words in `lastErr`
    /// whatever else was refused meanwhile.
    pub fn answer(self: *Fs, arena: std.mem.Allocator, req: u32, idle_ms: i64) Error!Reply {
        var p = try self.awaitSubmitted(req, idle_ms);
        defer p.data.deinit(self.allocator);
        const rep = self.parse(Reply, arena, p.data.items) catch return Error.BadReply;
        if (!rep.ok) {
            self.setErr(rep.@"error");
            return Error.FsOpFailed;
        }
        if (rep.unsynced) self.unsynced = true;
        return rep;
    }

    /// Whether the reply to `req` is here already.
    pub fn answered(self: *Fs, req: u32) bool {
        return if (self.pendingIndex(req)) |i| self.pending_ops.items[i].done else false;
    }

    /// Send an op whose reply nobody reads. What is sent after it finds it done, unless the connection is lost.
    pub fn tell(self: *Fs, op: []const u8, args: anytype) Error!void {
        try self.sendOp(op, self.nextReq(), args);
    }

    /// Nobody waits for the reply to `req` any more.
    pub fn forget(self: *Fs, req: u32) void {
        const i = self.pendingIndex(req) orelse return;
        var p = self.pending_ops.orderedRemove(i);
        p.data.deinit(self.allocator);
    }

    /// Start a job without waiting for its id; pair with `awaitJob`. Lets
    /// a caller put several job starts (and reads) on the wire at once
    /// instead of paying a round trip for each.
    pub fn jobSubmit(self: *Fs, op: []const u8, args: anytype) Error!u32 {
        const req = self.nextReq();
        self.pending_ops.append(self.allocator, .{ .req = req, .kind = .job }) catch
            return Error.OutOfMemory;
        self.sendOp(op, req, args) catch |err| {
            _ = self.pending_ops.pop();
            return err;
        };
        return req;
    }

    /// The job id a `jobSubmit` was answered with.
    pub fn awaitJob(self: *Fs, req: u32) Error!u64 {
        const p = try self.awaitSubmitted(req, OP_TIMEOUT_MS);
        if (p.job == 0) return Error.BadReply;
        return p.job;
    }

    /// `startPreviewSized` (bound 0: `startPreviewCodecs`) as a `jobSubmit`.
    pub fn previewSubmit(self: *Fs, path: []const u8, image_codecs: []const u8, bound: u32) Error!u32 {
        return self.jobSubmit("preview", .{ .path = path, .image_codecs = image_codecs, .bound = bound });
    }

    /// Unlink without waiting for the reply, which any later receive
    /// loop drops by its nonce; for best-effort cleanup off the critical path.
    pub fn unlinkNoWait(self: *Fs, path: []const u8) Error!void {
        try self.tell("unlink", .{ .path = path });
    }

    /// Wait for one submitted op, routing every other frame to its
    /// stash or pending entry meanwhile. `idle_ms` is the inactivity
    /// bound (raise it via uploadBudgetMs when unacked uploads are
    /// queued ahead of this reply). The returned op's `data` is owned
    /// by the caller.
    pub fn awaitSubmitted(self: *Fs, req: u32, idle_ms: i64) Error!PendingOp {
        const cap_deadline = nowMs() + @max(idle_ms, OP_CAP_MS);
        while (true) {
            if (self.pendingIndex(req)) |i| {
                if (self.pending_ops.items[i].done) {
                    var p = self.pending_ops.orderedRemove(i);
                    if (p.failed) {
                        p.data.deinit(self.allocator);
                        return Error.FsOpFailed;
                    }
                    return p;
                }
            } else return Error.BadRequest;
            const cap_remain = cap_deadline - nowMs();
            if (cap_remain <= 0) return Error.Timeout;
            const f = self.conn.recvFrameProgressive(idle_ms, cap_remain) catch |err| switch (err) {
                error.Timeout => return Error.Timeout,
                else => return Error.NotConnected,
            };
            defer f.deinit(self.allocator);
            switch (f.ftype) {
                .fs_delta, .fs_job => self.stashPush(f.ftype, f.payload),
                .fs_data => self.routePendingData(f.payload),
                .fs_reply => {
                    var scratch = std.heap.ArenaAllocator.init(self.allocator);
                    defer scratch.deinit();
                    const rep = self.parse(Reply, scratch.allocator(), f.payload) catch continue;
                    _ = self.completePending(&rep, f.payload);
                },
                .err => {
                    self.setErr(f.payload);
                    return Error.FsOpFailed;
                },
                else => {},
            }
        }
    }

    /// Drop every submitted-but-unclaimed op (reconnect discard). Late
    /// replies on the old connection die with it; on a live connection
    /// they are ignored by the nonce match.
    pub fn cancelSubmitted(self: *Fs) void {
        for (self.pending_ops.items) |*p| p.data.deinit(self.allocator);
        self.pending_ops.clearRetainingCapacity();
    }

    /// Ranged read appended to `out`. One call fetches at most
    /// fsserve.MAX_READ bytes; loop while !eof for more.
    /// @param out grows with this Fs's allocator, so its owner frees it with that allocator.
    pub fn read(self: *Fs, path: []const u8, off: u64, len: u32, out: *std.ArrayList(u8)) Error!ReadInfo {
        const req = self.nextReq();
        try self.sendOp("read", req, .{ .path = path, .off = off, .len = len });
        const cap_deadline = nowMs() + OP_CAP_MS;
        while (true) {
            const cap_remain = cap_deadline - nowMs();
            if (cap_remain <= 0) return Error.Timeout;
            const f = self.conn.recvFrameProgressive(OP_TIMEOUT_MS, cap_remain) catch |err| switch (err) {
                error.Timeout => return Error.Timeout,
                else => return Error.NotConnected,
            };
            defer f.deinit(self.allocator);
            switch (f.ftype) {
                .fs_delta, .fs_job => self.stashPush(f.ftype, f.payload),
                .fs_data => {
                    if (f.payload.len < 12) continue;
                    if (std.mem.readInt(u32, f.payload[0..4], .little) != req) {
                        self.routePendingData(f.payload);
                        continue;
                    }
                    out.appendSlice(self.allocator, f.payload[12..]) catch
                        return Error.OutOfMemory;
                },
                .fs_reply => {
                    var scratch = std.heap.ArenaAllocator.init(self.allocator);
                    defer scratch.deinit();
                    const rep = self.parse(Reply, scratch.allocator(), f.payload) catch return Error.BadReply;
                    if (rep.req != req) {
                        _ = self.completePending(&rep, f.payload);
                        continue;
                    }
                    if (!rep.ok) {
                        self.setErr(rep.@"error");
                        return Error.FsOpFailed;
                    }
                    return .{
                        .size = rep.size,
                        .eof = rep.eof,
                        .mtime_ns = rep.mtime_ns,
                        .ino = rep.ino,
                    };
                },
                .err => {
                    self.setErr(f.payload);
                    return Error.FsOpFailed;
                },
                else => {},
            }
        }
    }

    /// Write `data` at `off` (or append). Returns bytes written.
    pub fn write(self: *Fs, path: []const u8, off: u64, data: []const u8, flags: WriteFlags) Error!u64 {
        if (path.len > std.math.maxInt(u16)) return Error.BadReply;
        const req = self.nextReq();
        const upload_ms = uploadBudgetMs(data.len);
        try self.sendWriteFor(req, path, off, data, flags, OP_TIMEOUT_MS + upload_ms);

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        // The ack cannot beat the payload up a slow link: budget the
        // wait for the upload itself, not just the round trip.
        const rep = try self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS + upload_ms);
        return rep.written;
    }

    fn sendWriteFor(self: *Fs, req: u32, path_: []const u8, off: u64, data: []const u8, flags: WriteFlags, timeout_ms: i64) Error!void {
        if ((flags.mode != null or flags.held) and !self.conn.caps.fs_create_mode) return Error.BadRequest;
        const bytes: ?[]u8 = if (self.text_names and rawname.isMarked(path_)) try rawname.toBytes(self.allocator, path_) else null;
        defer if (bytes) |b| self.allocator.free(b);
        const path = bytes orelse path_;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.allocator);
        var hdr: [15]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], req, .little);
        std.mem.writeInt(u64, hdr[4..12], off, .little);
        hdr[12] = flags.byte();
        std.mem.writeInt(u16, hdr[13..15], @intCast(path.len), .little);
        payload.appendSlice(self.allocator, &hdr) catch return Error.OutOfMemory;
        payload.appendSlice(self.allocator, path) catch return Error.OutOfMemory;
        if (flags.mode) |mode| {
            var bits: [4]u8 = undefined;
            std.mem.writeInt(u32, &bits, mode, .little);
            payload.appendSlice(self.allocator, &bits) catch return Error.OutOfMemory;
        }
        payload.appendSlice(self.allocator, data) catch return Error.OutOfMemory;
        try self.sendFrameFor(.fs_write, payload.items, timeout_ms);
    }

    /// What to write a new file with so that nobody else can read it while it
    /// fills. An older daemon cannot make it so: there it is made empty first.
    pub fn privateFlags(self: *Fs, path: []const u8, flags: WriteFlags) Error!WriteFlags {
        var private = flags;
        if (self.conn.caps.fs_create_mode) {
            private.mode = 0o600;
            return private;
        }
        _ = try self.write(path, 0, "", flags);
        self.chmod(path, 0o600) catch {};
        private.exclusive = false;
        return private;
    }

    // ── atomic save ─────────────────────────────────────────────

    /// Install errors an older daemon reports AFTER its rename landed, on a filesystem that refuses a directory
    /// fsync (FUSE, NFS, CIFS). Taking them at their word made the next save conflict with this one.
    const INSTALLED_ANYWAY = [_][]const u8{
        "cannot open destination parent",
        "cannot fsync destination parent",
        "installed but stat failed",
    };

    /// Install the staged file `path_tmp` over `dest`: the daemon
    /// inherits the destination's mode/owner, fsyncs, renames, and
    /// fsyncs the destination's parent.
    ///
    /// @return the destination's post-install identity — the caller's
    /// next `expected_mtime_ns` without a second round trip.
    /// @throws Conflict when the destination's mtime_ns no longer
    /// matches `expected_mtime_ns` (see lastConflict); the temp is
    /// left in place for the caller to clean up.
    pub fn install(self: *Fs, path_tmp: []const u8, dest: []const u8, expected_mtime_ns: ?i64) Error!InstallResult {
        const req = self.nextReq();
        try self.sendOp("install", req, .{
            .path = path_tmp,
            .to = dest,
            .expected_mtime_ns = expected_mtime_ns,
        });
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rep = try self.awaitReplyRaw(scratch.allocator(), req, OP_TIMEOUT_MS);
        if (!rep.ok) {
            self.setErr(rep.@"error");
            if (std.mem.eql(u8, rep.@"error", "conflict")) {
                self.conflict = if (rep.entry) |e| InstallResult.of(e) else .{};
                return Error.Conflict;
            }
            for (INSTALLED_ANYWAY) |text| {
                if (!std.mem.eql(u8, rep.@"error", text)) continue;
                self.conflict = null;
                return InstallResult.of(self.statPath(scratch.allocator(), dest) catch return Error.BadReply);
            }
            return Error.FsOpFailed;
        }
        const e = rep.entry orelse return Error.BadReply;
        self.conflict = null;
        return InstallResult.of(e);
    }

    /// Write `bytes` to `path` atomically: stage into a hidden
    /// sibling temp, chunk it up, then install. The file is never
    /// observed half-written, and a failed save never truncates it.
    ///
    /// The temp is a SIBLING so the install is a same-filesystem
    /// rename; it is removed on every failure path, including a
    /// refused (conflicting) install.
    ///
    /// A symlink is followed first: renaming over `path` itself would
    /// swap the link for a regular file and leave the file it names
    /// unsaved. Done here rather than by the daemon so the temp lands on
    /// the target's filesystem, and so an older daemon saves right too.
    pub fn writeFileAtomic(self: *Fs, path: []const u8, bytes: []const u8, expected_mtime_ns: ?i64) Error!InstallResult {
        if (path.len == 0 or path[0] != '/') return Error.BadRequest;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var dest_buf: [4096]u8 = undefined;
        const found = try self.followLinks(scratch.allocator(), &dest_buf, path);
        const dest = found.path;
        const base = std.fs.path.basename(dest);
        if (base.len == 0) return Error.BadRequest;
        const dir = std.fs.path.dirname(dest) orelse "/";

        var tmp_buf: [4096]u8 = undefined;
        self.save_seq +%= 1;
        const tmp = std.fmt.bufPrint(&tmp_buf, "{s}/.{s}.sketerm-save.{x}{x}", .{
            if (std.mem.eql(u8, dir, "/")) "" else dir,
            base,
            @as(u32, @bitCast(c.getpid())),
            self.save_seq,
        }) catch return Error.BadRequest;

        // Every failure below owns the temp: a save that dies halfway
        // must not leave staged litter next to the user's file.
        errdefer self.unlink(tmp) catch {};

        // `install` gives it the permissions of what it replaces; a new file has
        // those of any new file.
        const new = WriteFlags{ .create = true, .exclusive = true };
        const create = if (found.entry != null) try self.privateFlags(tmp, new) else new;
        var off: usize = 0;
        var first = true;
        while (first or off < bytes.len) {
            first = false;
            const end = @min(bytes.len, off + SAVE_CHUNK);
            const n = try self.write(tmp, off, bytes[off..end], if (off == 0) create else .{});
            if (n == 0 and end > off) return Error.BadReply;
            off += @intCast(n);
        }

        return self.install(tmp, dest, expected_mtime_ns);
    }

    // ── jobs (subprocess verbs) ─────────────────────────────────

    fn startJob(self: *Fs, op: []const u8, args: anytype) Error!u64 {
        const req = self.nextReq();
        try self.sendOp(op, req, args);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rep = try self.awaitReply(scratch.allocator(), req, OP_TIMEOUT_MS);
        if (rep.job == 0) return Error.BadReply;
        return rep.job;
    }

    /// Everything a same-host copy job can be asked for. `dir_mode`
    /// applies to the top-level directory only; `conflict` governs
    /// every entry inside the tree; `resumable` continues a previous
    /// interrupted copy's hash-verified partial; reusing
    /// `client_token` claims the original job instead of starting a
    /// duplicate.
    pub const CopyOpts = struct {
        resumable: bool = false,
        client_token: []const u8 = "",
        conflict: []const u8 = "",
        dir_mode: []const u8 = "",
        no_replace: bool = false,
        /// Leave a failed attempt's partial for a later `resumable` copy.
        keep_partial: bool = false,
    };

    /// Start a copy job (file or tree). `no_replace` is refused
    /// client-side against a daemon that did not announce it, because
    /// such a daemon would silently run the weaker semantics.
    pub fn startCopy(self: *Fs, src: []const u8, dst: []const u8, opts: CopyOpts) Error!u64 {
        if (opts.no_replace and !self.conn.caps.copy_no_replace) return Error.BadRequest;
        return self.startJob("copy", .{
            .path = src,
            .to = dst,
            .@"resume" = opts.resumable,
            .client_token = opts.client_token,
            .conflict = opts.conflict,
            .dir_mode = opts.dir_mode,
            .no_replace = opts.no_replace,
            .keep_partial = opts.keep_partial,
        });
    }

    pub fn startDeleteTree(self: *Fs, path: []const u8) Error!u64 {
        return self.startJob("delete_tree", .{ .path = path });
    }

    pub fn startHash(self: *Fs, path: []const u8) Error!u64 {
        return self.startJob("hash", .{ .path = path });
    }

    /// The same for a caller that waits for the end: the daemon keeps no record of it, which takes
    /// longer than a small file. `from_disk` does not believe what is only in memory there.
    pub fn startHashOnce(self: *Fs, path: []const u8, from_disk: bool) Error!u64 {
        return self.startJob("hash", .{ .path = path, .lazy = true, .verify = from_disk });
    }

    /// Put everything on the disk that was written to it. `disk` is from `holdDisk` for the folder `path`, on
    /// this very connection: any other answer would be about writes since then only.
    pub fn startSettle(self: *Fs, path: []const u8, disk: u32) Error!u64 {
        return self.startJob("settle", .{ .path = path, .disk = disk });
    }

    /// `git status` overlay for `root`; one "match" event per record
    /// (`text` = the collapsed single-letter status, `xy` = the two
    /// porcelain-v2 columns, `orig` = a rename source), then one
    /// "repo" event with the branch header. A non-repo (or a host
    /// without git) completes with zero matches, not an error.
    pub fn startGitStatus(self: *Fs, root: []const u8) Error!u64 {
        return self.startJob("git_status", .{ .path = root });
    }

    /// Unified diff of two host-side files; one "line" event per line.
    pub fn startDiff(self: *Fs, a: []const u8, b: []const u8) Error!u64 {
        return self.startJob("diff", .{ .path = a, .to = b });
    }

    /// Per-line change marks for ONE file against HEAD, computed on
    /// the file's own host. One "line" event per RUN of consecutive
    /// same-kind lines (`line` = 0-based start, `size` = count,
    /// `kind` = added/modified/deleted), then a "repo" event carrying
    /// repo / tracked / initial. `gitDiff` below is the collected
    /// form; this is for a caller that wants the stream.
    pub fn startGitDiff(self: *Fs, path: []const u8) Error!u64 {
        return self.startJob("git_diff", .{ .path = path });
    }

    /// The files somebody works on below `root` (`mux/jobs/treefiles.zig`):
    /// "files" events whose `text` holds paths below it, one per line.
    /// `done` says whether the list was cut (`truncated`). A daemon from
    /// before this verb answers "unknown fs job op".
    pub fn startTreeFiles(self: *Fs, root: []const u8) Error!u64 {
        return self.startJob("tree_files", .{ .path = root });
    }

    /// Everything a gutter needs about one file. `repo == false` means
    /// UNKNOWN (no repository, or no git on that host) — not "clean".
    pub const GitDiffResult = struct {
        /// The file lives inside a git repository.
        repo: bool = false,
        /// git tracks the file. An untracked file inside a repo has
        /// no diff at all; every one of its lines is new.
        tracked: bool = false,
        /// The repository has no HEAD commit yet, so nothing is
        /// committed to compare against.
        initial: bool = false,
        /// The diff (or the run list) hit a cap; what came back is a
        /// prefix, not the whole answer.
        truncated: bool = false,
        /// Caller-allocated; free with the same allocator.
        runs: []gitdiff.Run = &.{},
    };

    /// Run one `git_diff` to completion (bounded) and collect it.
    /// Runs are allocated from `alloc`; nothing else is owned.
    pub fn gitDiff(self: *Fs, alloc: std.mem.Allocator, path: []const u8, timeout_ms: i64) Error!GitDiffResult {
        const job = try self.startGitDiff(path);
        var out = GitDiffResult{};
        var runs: std.ArrayList(gitdiff.Run) = .empty;
        errdefer runs.deinit(alloc);
        const deadline = nowMs() + timeout_ms;
        while (true) {
            var i: usize = 0;
            var terminal: ?[]const u8 = null;
            while (i < self.job_events.items.len) {
                const e = &self.job_events.items[i];
                if (e.job != job) {
                    i += 1;
                    continue;
                }
                var ev = self.job_events.orderedRemove(i);
                defer ev.deinit();
                if (std.mem.eql(u8, ev.ev, "line")) {
                    const kind = gitdiff.kindFromName(ev.kind) orelse continue;
                    if (ev.size == 0) continue;
                    runs.append(alloc, .{
                        .line = std.math.cast(u32, ev.line) orelse continue,
                        .count = std.math.cast(u32, ev.size) orelse continue,
                        .kind = kind,
                    }) catch return Error.OutOfMemory;
                    continue;
                }
                if (std.mem.eql(u8, ev.ev, "repo")) {
                    out.repo = ev.repo;
                    out.tracked = ev.tracked;
                    out.initial = ev.initial;
                    if (ev.truncated) out.truncated = true;
                    continue;
                }
                if (ev.terminal()) {
                    terminal = if (std.mem.eql(u8, ev.ev, "done")) "done" else "";
                    break;
                }
            }
            if (terminal) |t| {
                if (t.len == 0) {
                    runs.deinit(alloc);
                    return Error.FsOpFailed;
                }
                out.runs = runs.toOwnedSlice(alloc) catch return Error.OutOfMemory;
                return out;
            }
            const remain = deadline - nowMs();
            if (remain <= 0) {
                runs.deinit(alloc);
                return Error.Timeout;
            }
            const f = self.conn.recvFrameFor(remain) catch |err| switch (err) {
                error.Timeout => {
                    runs.deinit(alloc);
                    return Error.Timeout;
                },
                else => {
                    runs.deinit(alloc);
                    return Error.NotConnected;
                },
            };
            defer f.deinit(self.allocator);
            self.stashPush(f.ftype, f.payload);
        }
    }

    /// Split `path` into `<path>.001`, `.002`, … of `part_size` each
    /// ("10M"/"512k"/plain bytes). Existing parts refuse the job.
    pub fn startSplit(self: *Fs, path: []const u8, part_size: []const u8) Error!u64 {
        return self.startJob("split", .{ .path = path, .pattern = part_size });
    }

    /// Rebuild the base file from a `.NNN` part series (any part path).
    pub fn startCombine(self: *Fs, part_path: []const u8) Error!u64 {
        return self.startJob("combine", .{ .path = part_path });
    }

    /// Best-effort shred: one random overwrite pass, then unlink.
    pub fn startSecureDelete(self: *Fs, path: []const u8) Error!u64 {
        return self.startJob("secure_delete", .{ .path = path });
    }

    /// Recursive name search under `root` (ci substring, or glob when
    /// the pattern has wildcards). Matches arrive as job events with
    /// ev == "match".
    pub fn startFind(self: *Fs, root: []const u8, pattern: []const u8) Error!u64 {
        return self.startJob("find", .{ .path = root, .pattern = pattern });
    }

    /// Extra predicates a name query can carry. `within_ms` stays LIVE
    /// in a live_find: the helper drops a row when its mtime ages past
    /// the window, without the caller re-running anything.
    pub const FindOpts = struct {
        within_ms: u64 = 0,
        /// 0 = the daemon default cap.
        max_matches: u64 = 0,
    };

    pub fn startLiveFind(self: *Fs, root: []const u8, pattern: []const u8) Error!u64 {
        return self.startLiveFindOpts(root, pattern, .{});
    }

    pub fn startLiveFindOpts(self: *Fs, root: []const u8, pattern: []const u8, opts: FindOpts) Error!u64 {
        return self.startJob("live_find", .{
            .path = root,
            .pattern = pattern,
            .within_ms = opts.within_ms,
            .max_matches = opts.max_matches,
        });
    }

    /// Recursive ci content search; matches carry path + line + text.
    pub fn startGrep(self: *Fs, root: []const u8, pattern: []const u8) Error!u64 {
        return self.startJob("grep", .{ .path = root, .pattern = pattern });
    }

    /// Start a batched media-metadata extraction: `names` are resolved
    /// against `dir` (absolute names are taken as-is). Results arrive
    /// as job events with ev == "match", one per name, so a caller can
    /// render rows as they land; the terminal event ends the batch.
    pub fn startMediaMeta(self: *Fs, dir: []const u8, names: []const []const u8) Error!u64 {
        return self.awaitJob(try self.mediaMetaSubmit(dir, names));
    }

    /// `startMediaMeta` as a `jobSubmit`.
    pub fn mediaMetaSubmit(self: *Fs, dir: []const u8, names: []const []const u8) Error!u32 {
        if (names.len == 0 or names.len > MEDIA_BATCH_MAX) return Error.BadRequest;
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(self.allocator);
        for (names, 0..) |name, i| {
            if (i > 0) joined.append(self.allocator, MEDIA_SEP) catch return Error.OutOfMemory;
            joined.appendSlice(self.allocator, name) catch return Error.OutOfMemory;
        }
        return self.jobSubmit("media_meta", .{ .path = dir, .pattern = joined.items });
    }

    /// Run one media_meta batch to completion (bounded) and collect the
    /// results into `arena`. The streaming form above is what a live
    /// view wants; this is the one-call form for tools and tests.
    pub fn mediaMeta(
        self: *Fs,
        arena: std.mem.Allocator,
        dir: []const u8,
        names: []const []const u8,
        timeout_ms: i64,
    ) Error![]MediaResult {
        return self.mediaMetaResults(arena, try self.startMediaMeta(dir, names), timeout_ms);
    }

    /// Collect a started media_meta job's results into `arena` (bounded).
    pub fn mediaMetaResults(self: *Fs, arena: std.mem.Allocator, job: u64, timeout_ms: i64) Error![]MediaResult {
        var out: std.ArrayList(MediaResult) = .empty;
        const deadline = nowMs() + timeout_ms;
        while (true) {
            var i: usize = 0;
            var terminal = false;
            while (i < self.job_events.items.len) {
                if (self.job_events.items[i].job != job) {
                    i += 1;
                    continue;
                }
                var ev = self.job_events.orderedRemove(i);
                defer ev.deinit();
                if (std.mem.eql(u8, ev.ev, "match")) {
                    out.append(arena, dupeMediaResult(arena, &ev) catch return Error.OutOfMemory) catch
                        return Error.OutOfMemory;
                } else if (ev.terminal()) {
                    if (!std.mem.eql(u8, ev.ev, "done")) {
                        self.setErr(ev.message);
                        return Error.FsOpFailed;
                    }
                    terminal = true;
                }
            }
            if (terminal) return out.items;
            const remain = deadline - nowMs();
            if (remain <= 0) return Error.Timeout;
            const f = self.conn.recvFrameFor(remain) catch |err| switch (err) {
                error.Timeout => return Error.Timeout,
                else => return Error.NotConnected,
            };
            defer f.deinit(self.allocator);
            self.stashPush(f.ftype, f.payload);
        }
    }

    pub fn startPreview(self: *Fs, path: []const u8) Error!u64 {
        return self.startJob("preview", .{ .path = path });
    }

    /// Image preview with an explicit transport-codec advertisement
    /// ("png" | "jxl,webp" | ...); the done event's path is the
    /// bounded sidecar the receiver reads and then unlinks.
    pub fn startPreviewCodecs(self: *Fs, path: []const u8, image_codecs: []const u8) Error!u64 {
        return self.startJob("preview", .{ .path = path, .image_codecs = image_codecs });
    }

    /// Image preview rendered at `bound` px (longest side) by a daemon
    /// advertising `preview_bound`; older daemons ignore the bound.
    pub fn startPreviewSized(self: *Fs, path: []const u8, image_codecs: []const u8, bound: u32) Error!u64 {
        return self.startJob("preview", .{ .path = path, .image_codecs = image_codecs, .bound = bound });
    }

    /// Transcode a video into a growing low-bitrate spool for playback;
    /// the first progress event names the spool, `done` closes it.
    pub fn startPreviewStream(self: *Fs, path: []const u8, start_ms: u64) Error!u64 {
        return self.startJob("preview_stream", .{ .path = path, .start_ms = start_ms });
    }

    /// Recursive size; the done event carries bytes in `done` and the
    /// entry count in `total`.
    pub fn startDirSize(self: *Fs, path: []const u8) Error!u64 {
        return self.startJob("dir_size", .{ .path = path });
    }

    /// Iterative host-side usage scan; set `all_filesystems` to cross
    /// device boundaries instead of emitting skipped mount records.
    pub fn startDiskUsage(self: *Fs, path: []const u8, all_filesystems: bool) Error!u64 {
        return self.startJob("disk_usage", .{
            .path = path,
            .pattern = if (all_filesystems) "all-filesystems" else "",
        });
    }

    /// Recursive chmod/chown. mode 0 keeps modes; null uid/gid keep
    /// the current owner/group.
    pub fn startPermTree(self: *Fs, path: []const u8, mode: u32, uid: ?u32, gid: ?u32) Error!u64 {
        return self.startJob("perm_tree", .{ .path = path, .mode = mode, .uid = uid, .gid = gid });
    }

    pub fn startPanelize(self: *Fs, root: []const u8, command: []const u8) Error!u64 {
        return self.startJob("panelize", .{ .path = root, .pattern = command });
    }

    pub fn startExtract(self: *Fs, archive: []const u8, destination: []const u8) Error!u64 {
        return self.startJob("extract", .{ .path = archive, .to = destination });
    }

    /// List an archive's members on its host (bsdtar). Members arrive
    /// as job events with ev == "match" (`path`, `kind` "dir"|"file");
    /// the done event carries `truncated` past the daemon's cap.
    pub fn startArchiveList(self: *Fs, archive: []const u8) Error!u64 {
        return self.startJob("archive_list", .{ .path = archive });
    }

    pub fn startArchiveCreate(self: *Fs, source: []const u8, archive: []const u8) Error!u64 {
        return self.startJob("archive_create", .{ .path = source, .to = archive });
    }

    pub fn startTrash(self: *Fs, path: []const u8) Error!u64 {
        return self.startJob("trash", .{ .path = path });
    }

    pub fn startTrashRestore(self: *Fs, trashed: []const u8, original: []const u8, info_path: []const u8) Error!u64 {
        return self.startJob("trash_restore", .{ .path = trashed, .to = original, .pattern = info_path });
    }

    /// Everything a cross-host copy job can be asked for. Reusing
    /// `client_token` claims the original job instead of starting a
    /// duplicate; `transfer_token` is the stable per-transfer identity
    /// that survives attempt boundaries (see sendOp.transfer_token).
    pub const CrossOpts = struct {
        resumable: bool = false,
        client_token: []const u8 = "",
        /// Delete the verified source afterwards — a move.
        delete_src: bool = false,
        no_replace: bool = false,
        /// Cap the initial dial attempts per side (0 = full budget).
        dial_tries: u32 = 0,
        transfer_token: []const u8 = "",
        /// A `filebrowser/transfer.zig` `OnlyIf`, or nothing.
        conflict: []const u8 = "",
    };

    /// Start a cross-host copy job on this daemon as the coordinator.
    /// Host strings are coordinator-relative ("" = its own disk).
    pub fn startCrossCopy(
        self: *Fs,
        src_host: []const u8,
        src: []const u8,
        dst_host: []const u8,
        dst: []const u8,
        opts: CrossOpts,
    ) Error!u64 {
        if (opts.no_replace and !self.conn.caps.copy_no_replace) return Error.BadRequest;
        return self.startJob("cross_copy", .{
            .path = src,
            .to = dst,
            .src_host = src_host,
            .dst_host = dst_host,
            .@"resume" = opts.resumable,
            .client_token = opts.client_token,
            .transfer_token = opts.transfer_token,
            .delete_src = opts.delete_src,
            .no_replace = opts.no_replace,
            .dial_tries = opts.dial_tries,
            .conflict = opts.conflict,
        });
    }

    pub fn jobCancel(self: *Fs, job: u64) Error!void {
        try self.simpleOp("job_cancel", .{ .job = job });
    }

    pub fn jobPause(self: *Fs, job: u64) Error!void {
        try self.simpleOp("job_pause", .{ .job = job });
    }

    pub fn jobResume(self: *Fs, job: u64) Error!void {
        try self.simpleOp("job_resume", .{ .job = job });
    }

    /// All jobs the daemon knows (running + retained finished), into
    /// caller's arena.
    pub fn jobList(self: *Fs, arena: std.mem.Allocator) Error![]JobRow {
        const req = self.nextReq();
        try self.sendOp("job_list", req, .{});
        const rep = try self.awaitReply(arena, req, OP_TIMEOUT_MS);
        return rep.jobs;
    }

    /// Wait (bounded) for the job's terminal event, consuming its
    /// progress events along the way. Progress events for OTHER jobs
    /// stay stashed.
    pub fn waitJobEnd(self: *Fs, job: u64, timeout_ms: i64) Error!JobEnd {
        return self.waitJob(job, timeout_ms, false);
    }

    /// The same for a job of unknown length: gives up only `quiet_ms` after the last word from it.
    pub fn waitJobAlive(self: *Fs, job: u64, quiet_ms: i64) Error!JobEnd {
        return self.waitJob(job, quiet_ms, true);
    }

    fn waitJob(self: *Fs, job: u64, timeout_ms: i64, extend: bool) Error!JobEnd {
        var deadline = nowMs() + timeout_ms;
        while (true) {
            // Scan the stash for this job; keep other jobs' events.
            var i: usize = 0;
            while (i < self.job_events.items.len) {
                const e = &self.job_events.items[i];
                if (e.job != job) {
                    i += 1;
                    continue;
                }
                var ev = self.job_events.orderedRemove(i);
                defer ev.deinit();
                if (!ev.terminal()) { // progress: consumed
                    if (extend) deadline = nowMs() + timeout_ms;
                    continue;
                }
                var end = JobEnd{
                    .ok = std.mem.eql(u8, ev.ev, "done"),
                    .canceled = std.mem.eql(u8, ev.ev, "canceled"),
                    .bytes_done = ev.done,
                    .total = ev.total,
                    .resumed_from = ev.resumed_from,
                };
                if (ev.hash.len == 64) {
                    @memcpy(&end.hash, ev.hash[0..64]);
                    end.has_hash = true;
                }
                const n = @min(ev.message.len, end.message.len);
                @memcpy(end.message[0..n], ev.message[0..n]);
                end.message_len = n;
                return end;
            }
            const remain = deadline - nowMs();
            if (remain <= 0) return Error.Timeout;
            const f = self.conn.recvFrameFor(remain) catch |err| switch (err) {
                error.Timeout => return Error.Timeout,
                else => return Error.NotConnected,
            };
            defer f.deinit(self.allocator);
            self.stashPush(f.ftype, f.payload);
        }
    }
};

test "a listing reply's watch-limit answer survives the reply parse" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    // The daemon says the entries are real but the view holds no
    // watch. A client that ignored the field would present a frozen
    // listing as a live one.
    const limited = try std.json.parseFromSliceLeaky(Reply, arena.allocator(),
        \\{"req":3,"ok":true,"path":"/x","more":false,"watch_limit":true}
    , .{ .ignore_unknown_fields = true });
    try t.expect(limited.watch_limit);
    // Absent means live: an older daemon never sends the field.
    const live = try std.json.parseFromSliceLeaky(Reply, arena.allocator(),
        \\{"req":3,"ok":true,"path":"/x","more":false}
    , .{ .ignore_unknown_fields = true });
    try t.expect(!live.watch_limit);
}

test "disk usage job fields survive the fsdrive event mirror" {
    const t = std.testing;
    var fs = Fs{ .allocator = t.allocator, .conn = undefined };
    defer {
        for (fs.job_events.items) |*event| event.deinit();
        fs.job_events.deinit(t.allocator);
    }
    fs.stashJobEvent(
        \\{"job":7,"ev":"usage","path":"/root/file","kind":"file","size":99,"allocated":512,"items":1,"errors":2,"skipped":3,"mtime_ms":456}
    );
    try t.expectEqual(@as(usize, 1), fs.job_events.items.len);
    const event = &fs.job_events.items[0];
    try t.expectEqual(@as(u64, 7), event.job);
    try t.expectEqualStrings("usage", event.ev);
    try t.expectEqualStrings("/root/file", event.path);
    try t.expectEqualStrings("file", event.kind);
    try t.expectEqual(@as(u64, 99), event.size);
    try t.expectEqual(@as(u64, 512), event.allocated);
    try t.expectEqual(@as(u64, 1), event.items);
    try t.expectEqual(@as(u64, 2), event.errors);
    try t.expectEqual(@as(u64, 3), event.skipped);
    try t.expectEqual(@as(i64, 456), event.mtime_ms);
}

const StallAfterHello = struct {
    fd: c_int,

    fn run(self: StallAfterHello) void {
        var peer = client.Conn{ .allocator = std.heap.c_allocator, .fd = self.fd };
        defer peer.deinit();
        const hello = peer.recvExpect(&.{.hello}) catch return;
        hello.deinit(peer.allocator);
        peer.sendFrame(.welcome, "{\"proto\":6,\"server_proto\":6,\"negotiation\":1}") catch return;
        // Keep the socket open but consume no fs request bytes.
        _ = c.usleep(250_000);
    }
};

test "fs write send deadline survives a daemon that stops reading after hello" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    var sndbuf: c_int = 4096;
    try t.expectEqual(@as(c_int, 0), c.setsockopt(pair[0], c.SOL_SOCKET, c.SO_SNDBUF, &sndbuf, @sizeOf(c_int)));
    const server = try std.Thread.spawn(.{}, StallAfterHello.run, .{StallAfterHello{ .fd = pair[1] }});
    defer server.join();

    var conn = client.Conn{ .allocator = t.allocator, .fd = pair[0] };
    var conn_owned = true;
    defer if (conn_owned) conn.deinit();
    try conn.sendJson(.hello, .{ .proto = wire.PROTO_VERSION });
    const welcome = try conn.recvExpectFor(&.{.welcome}, 1_000);
    welcome.deinit(t.allocator);
    try conn.setNonBlockingChecked();
    const flags = c.fcntl(conn.fd, c.F_GETFL);
    try t.expect(flags >= 0 and flags & c.O_NONBLOCK != 0);

    var fs = Fs.initConn(t.allocator, conn);
    conn_owned = false;
    defer fs.deinit();
    const data = try t.allocator.alloc(u8, 4 << 20);
    defer t.allocator.free(data);
    @memset(data, 'x');
    const start = nowMs();
    try t.expectError(
        Error.Timeout,
        fs.sendWriteFor(fs.nextReq(), "/tmp/stalled", 0, data, .{}, 75),
    );
    try t.expect(nowMs() - start < 500);
    try t.expect(!fs.usable());
}

test "fs reply wait returns its documented timeout when the daemon stops replying" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    var fs = Fs.initConn(t.allocator, .{ .allocator = t.allocator, .fd = pair[0] });
    defer fs.deinit();
    try fs.conn.setNonBlockingChecked();
    const req = fs.nextReq();
    try fs.sendOpFor("stat", req, .{ .path = "/tmp/no-reply" }, 100);

    var peer = client.Conn{ .allocator = t.allocator, .fd = pair[1] };
    defer peer.deinit();
    const request = try peer.recvExpectFor(&.{.fs_op}, 1_000);
    request.deinit(t.allocator);
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const start = nowMs();
    try t.expectError(Error.Timeout, fs.awaitReply(scratch.allocator(), req, 75));
    try t.expect(nowMs() - start < 500);
    try t.expect(fs.usable());
}

test "install trusts the rename an older daemon made before its directory sync failed" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    var fs = Fs.initConn(t.allocator, .{ .allocator = t.allocator, .fd = pair[0] });
    defer fs.deinit();
    var peer = client.Conn{ .allocator = t.allocator, .fd = pair[1] };
    defer peer.deinit();
    // Queued ahead of the requests, whose nonces count up from `next_req`.
    try peer.sendJson(.fs_reply, .{ .req = fs.next_req, .ok = false, .@"error" = "cannot fsync destination parent" });
    try peer.sendJson(.fs_reply, .{ .req = fs.next_req + 1, .ok = true, .entry = .{ .name = "f", .kind = "file", .mtime_ns = 77 } });
    try t.expectEqual(@as(i64, 77), (try fs.install("/d/.f.tmp", "/d/f", null)).mtime_ns);
    // A failure before the rename is still a failure.
    try peer.sendJson(.fs_reply, .{ .req = fs.next_req, .ok = false, .@"error" = "cannot fsync staged file" });
    try t.expectError(Error.FsOpFailed, fs.install("/d/.f.tmp", "/d/f", null));
}

test "answers are told apart when many ops are on the wire, each with its own words" {
    const t = std.testing;
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    var fs = Fs.initConn(t.allocator, .{ .allocator = t.allocator, .fd = pair[0] });
    defer fs.deinit();
    var peer = client.Conn{ .allocator = t.allocator, .fd = pair[1] };
    defer peer.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const write = try fs.askWrite("/d/f", 0, "text", .{ .create = true });
    try fs.tell("chmod", .{ .path = "/d/f", .mode = @as(u32, 0o600) });
    const name = try fs.ask("rename", .{ .path = "/d/f", .to = "/d/g" });
    const look = try fs.ask("stat", .{ .path = "/d/g" });
    const dropped = try fs.ask("stat", .{ .path = "/d/h" });
    fs.forget(dropped);
    try peer.sendJson(.fs_reply, .{ .req = write, .ok = false, .@"error" = "NOSPC" });
    try peer.sendJson(.fs_reply, .{ .req = write + 1, .ok = false, .@"error" = "PERM" });
    try peer.sendJson(.fs_reply, .{ .req = name, .ok = true, .unsynced = true });
    try peer.sendJson(.fs_reply, .{ .req = dropped, .ok = false, .@"error" = "NOENT" });
    try peer.sendJson(.fs_reply, .{ .req = look, .ok = true, .entry = .{ .name = "g", .kind = "file", .size = 4 } });
    // A blocking op in between routes the others to where they are waited for.
    try peer.sendJson(.fs_reply, .{ .req = fs.next_req, .ok = true });
    try fs.mkdir("/d/sub");
    try t.expect(!fs.unsynced);
    try t.expect(fs.answered(look) and !fs.answered(dropped));
    try t.expectEqual(@as(u64, 4), (try fs.answer(arena.allocator(), look, 1_000)).entry.?.size);
    try t.expectError(Error.FsOpFailed, fs.answer(arena.allocator(), write, 1_000));
    try t.expectEqualStrings("NOSPC", fs.lastErr());
    _ = try fs.answer(arena.allocator(), name, 1_000);
    try t.expect(fs.unsynced);
    try t.expectEqual(@as(usize, 0), fs.pending_ops.items.len);
}
