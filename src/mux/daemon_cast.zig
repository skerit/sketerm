//! Cast-playback sessions: a daemon session whose "child" is an
//! asciicast v2/v3 file (`SpawnReq.cast_path`) replayed on the poll
//! loop's monotonic clock instead of a PTY. No child process, no
//! keeper, no Wayland/audio hubs; output bytes flow through the SAME
//! parser/broadcast path PTY bytes use (`Daemon.ingestBegin/Finish`),
//! so the wire stays parsed-events-only. A cast is UNTRUSTED input:
//! the shared ingest path drops kitty file/tempfile/shm APCs before
//! they can touch the daemon host's filesystem, and every Screen
//! response is discarded (there is no PTY to answer).

const std = @import("std");
const c = @import("../c.zig").c;
const log = @import("log.zig");
const cast_play = @import("cast_play.zig");
const logring = @import("logring.zig");
const wire = @import("wire.zig");
const dmod = @import("daemon.zig");
const Daemon = dmod.Daemon;
const Client = dmod.Client;
const Session = dmod.Session;
const SpawnReq = dmod.SpawnReq;
const nowMs = @import("../util/clock.zig").nowMs;
const pathz = @import("../util/pathz.zig");
const pathZ = pathz.pathZ;
const Pool = @import("../grid/style_pool.zig").Pool;
const Screen = @import("../grid/screen.zig").Screen;
const Parser = @import("../parser/vt.zig").Parser;

/// Output bytes fed to the parser per catch-up batch before an
/// immediate re-tick is scheduled instead (never dropped).
const OUT_BATCH: usize = 256 * 1024;
/// Events dispatched per catch-up batch.
const EV_BATCH: u32 = 500;
/// File bytes read into the reader per playback service.
const READ_BATCH: usize = 512 * 1024;
/// File bytes replayed per seek tick — a 1 GB cast seeks across many
/// ticks instead of blocking the poll loop.
const SEEK_BATCH: usize = 1024 * 1024;
/// File bytes the background duration scan reads per tick: a seek
/// replay's budget, so a scan tick costs the worker's poll loop what a
/// seek tick does.
const SCAN_BATCH: usize = SEEK_BATCH;
/// With `skip_silence` on, any longer pause is cut down to this.
const SILENCE_MS: u64 = 500;
/// Minimum gap between throttled play_state pushes while playing.
const STATE_PUSH_MS: i64 = 500;
/// Markers carried in a play_state payload (newest kept).
const MAX_STATE_MARKERS: usize = 256;

/// A cast file and the incremental parser reading it. Playback, seek
/// replay, the duration scan and the spawn-time header probe all read
/// through one of these.
const Reader = struct {
    file: *c.FILE,
    player: cast_play.Player,

    fn init(allocator: std.mem.Allocator, file: *c.FILE) Reader {
        return .{ .file = file, .player = cast_play.Player.init(allocator) };
    }

    fn deinit(self: *Reader) void {
        _ = c.fclose(self.file);
        self.player.deinit();
    }

    /// Feed at most one chunk (and at most `budget` bytes) to the parser.
    /// @return false when the budget is already spent.
    fn fill(self: *Reader, budget: *usize) cast_play.Error!bool {
        if (budget.* == 0) return false;
        var chunk: [32768]u8 = undefined;
        const n = c.fread(&chunk, 1, @min(chunk.len, budget.*), self.file);
        budget.* -= n;
        if (n == 0) self.player.feedEof() else try self.player.feed(chunk[0..n]);
        return true;
    }

    const Pull = union(enum) {
        /// Borrows the parser's scratch until the next pull.
        event: cast_play.TimedEvent,
        /// Read budget spent; pull again next tick.
        again,
        /// End of the recording, or (non-null) the error that ends a
        /// corrupt tail. Every reader of one file stops at the same place.
        end: ?cast_play.Error,
    };

    fn pull(self: *Reader, budget: *usize) Pull {
        while (true) {
            const got = self.player.next() catch |err| return .{ .end = err };
            if (got) |ev| return .{ .event = ev };
            if (self.player.finished) return .{ .end = null };
            const more = self.fill(budget) catch |err| return .{ .end = err };
            if (!more) return .again;
        }
    }
};

/// Per-session playback state, heap-owned by `Session.source.cast`.
pub const CastPlayback = struct {
    allocator: std.mem.Allocator,
    /// Owned daemon-host path, re-opened on every seek.
    path: []u8,
    reader: Reader,
    header_cols: u16,
    header_rows: u16,
    state: State = .paused,
    /// Cast-time position in ms; advances only while playing.
    position_ms: u64 = 0,
    /// Fractional-ms carry so speed-scaled advances never drift.
    frac_ms: f64 = 0,
    /// Monotonic stamp of the last clock advance while playing.
    last_wall_ms: i64 = 0,
    speed: f64 = 1.0,
    /// Next event, already decoded but not yet due (owned copy).
    pending: ?PendingEvent = null,
    /// Highest event time seen so far — becomes duration_ms at EOF.
    max_time_ms: u64 = 0,
    /// Known from the background scan before playback reaches EOF;
    /// playback's own EOF overrides it (the file may have changed).
    duration_ms: ?u64 = null,
    /// Background duration pre-scan; null once done or abandoned.
    scan: ?Scan = null,
    exit_code: ?i32 = null,
    markers: std.ArrayList(Mark) = .empty,
    ever_attached: bool = false,
    seek: ?SeekState = null,
    /// Screen-changing events applied since the recording's start: the
    /// frame that step_forward/step_back move from.
    frame: u64 = 0,
    /// Pending forward step: apply events regardless of their time
    /// until `frame` reaches this.
    step_to: ?u64 = null,
    skip_silence: bool = false,
    last_push_ms: i64 = 0,
    /// A bounded batch stopped early; the next tick must not sleep.
    want_immediate: bool = false,

    pub const State = enum { paused, playing, finished };
    pub const Mark = struct { ms: u64, label: []u8 };
    pub const SeekState = struct {
        target: SeekTarget,
        resume_play: bool,
        /// Time of the last event the replay applied.
        last_ms: u64 = 0,
        /// Frame steps pressed during a time seek, whose frame is
        /// unknown until it lands; applied from where it lands.
        then_step: i64 = 0,
    };
    /// Replay up to a cast time, or up to (not past) the n-th frame.
    pub const SeekTarget = union(enum) { ms: u64, frame: u64 };

    /// A second reader over the same file that only tracks event times.
    pub const Scan = struct {
        reader: Reader,
        max_ms: u64 = 0,
    };

    pub const PendingEvent = struct {
        time_ms: u64,
        data: union(enum) {
            output: []u8,
            resize: struct { cols: u16, rows: u16 },
            marker: []u8,
            exit: i32,
            input,
        },

        fn copy(allocator: std.mem.Allocator, ev: cast_play.TimedEvent) !PendingEvent {
            return .{
                .time_ms = ev.time_ms,
                .data = switch (ev.event) {
                    .output => |b| .{ .output = try allocator.dupe(u8, b) },
                    .resize => |r| .{ .resize = .{ .cols = r.cols, .rows = r.rows } },
                    .marker => |b| .{ .marker = try allocator.dupe(u8, b) },
                    .exit => |code| .{ .exit = code },
                    .input => .input,
                },
            };
        }

        fn deinit(self: *PendingEvent, allocator: std.mem.Allocator) void {
            switch (self.data) {
                .output => |b| allocator.free(b),
                .marker => |b| allocator.free(b),
                else => {},
            }
        }

        /// Borrowed view, valid while this PendingEvent lives.
        fn view(self: *const PendingEvent) cast_play.TimedEvent {
            return .{
                .time_ms = self.time_ms,
                .event = switch (self.data) {
                    .output => |b| .{ .output = b },
                    .resize => |r| .{ .resize = .{ .cols = r.cols, .rows = r.rows } },
                    .marker => |b| .{ .marker = b },
                    .exit => |code| .{ .exit = code },
                    .input => .input,
                },
            };
        }
    };

    fn noteTime(self: *CastPlayback, t: u64) void {
        if (t > self.max_time_ms) self.max_time_ms = t;
    }

    /// Reading reached the true end: that length is authoritative, and
    /// a still-running scan has nothing left to add.
    fn noteEof(self: *CastPlayback) void {
        self.duration_ms = self.max_time_ms;
        self.dropScan();
    }

    fn dropScan(self: *CastPlayback) void {
        if (self.scan) |*sc| sc.reader.deinit();
        self.scan = null;
    }

    fn kind(self: *const CastPlayback) wire.PlayKind {
        if (self.seek != null) return .seeking;
        return switch (self.state) {
            .paused => .paused,
            .playing => .playing,
            .finished => .finished,
        };
    }

    pub fn destroy(self: *CastPlayback) void {
        const allocator = self.allocator;
        self.dropScan();
        self.reader.deinit();
        if (self.pending) |*p| p.deinit(allocator);
        for (self.markers.items) |m| allocator.free(m.label);
        self.markers.deinit(allocator);
        allocator.free(self.path);
        allocator.destroy(self);
    }
};

/// "~/..." expanded against $HOME; anything else must be absolute.
fn resolveCastPath(buf: []u8, path: []const u8) ![]const u8 {
    if (path.len > 0 and path[0] == '/') return path;
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = std.c.getenv("HOME") orelse return error.CastPathNotAbsolute;
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ std.mem.span(home), path[2..] }) catch
            return error.CastPathTooLong;
    }
    return error.CastPathNotAbsolute;
}

/// Spawn a cast-playback session: validate the header EAGERLY (a bad
/// file is a spawn error back to the client, never a dead session),
/// size the Screen from the recorded dims, start PAUSED at 0.
pub fn spawnCastSessionWithOrigin(self: *Daemon, req: SpawnReq, origin_id: dmod.SessionOriginId) !*Session {
    const allocator = self.allocator;
    if (req.display) return error.CastSessionCannotBeDisplay;

    var path_buf: [4096]u8 = undefined;
    const path = try resolveCastPath(&path_buf, req.cast_path);
    var z_buf: [4096]u8 = undefined;
    const zpath = try pathZ(&z_buf, path);
    const file = c.fopen(zpath, "rb") orelse return error.CastFileUnreadable;
    var reader = Reader.init(allocator, file);
    var reader_owned = true;
    errdefer if (reader_owned) reader.deinit();

    // Header probe: stops as soon as the header parsed, so a huge first
    // event is not read here. `next` may hand that event back; keep it.
    var first: ?CastPlayback.PendingEvent = null;
    errdefer if (first) |*p| p.deinit(allocator);
    while (reader.player.header == null) {
        if (try reader.player.next()) |ev| {
            first = try CastPlayback.PendingEvent.copy(allocator, ev);
            break;
        }
        if (reader.player.header != null) break;
        if (reader.player.eof) return error.BadCastFile;
        var unbounded: usize = std.math.maxInt(usize);
        _ = try reader.fill(&unbounded);
    }
    const h = reader.player.header orelse return error.BadCastFile;

    const cp = try allocator.create(CastPlayback);
    errdefer allocator.destroy(cp);
    const path_owned = try allocator.dupe(u8, path);
    errdefer allocator.free(path_owned);
    cp.* = .{
        .allocator = allocator,
        .path = path_owned,
        .reader = reader,
        .header_cols = h.cols,
        .header_rows = h.rows,
        .pending = first,
    };
    if (first) |p| cp.noteTime(p.time_ms);
    // Ownership of reader/first/path moved into cp; from here a failure
    // tears down through cp.destroy via the session errdefers.
    reader_owned = false;
    first = null;
    var cp_owned: ?*CastPlayback = cp;
    errdefer if (cp_owned) |p| p.destroy();
    startScan(cp, zpath);

    const pool = try allocator.create(Pool);
    errdefer allocator.destroy(pool);
    pool.* = try Pool.init(allocator);
    errdefer pool.deinit();
    const screen = try Screen.init(allocator, pool, h.cols, h.rows);
    errdefer screen.deinit();
    @import("daemon_sessions.zig").configureImageRetention(screen);
    screen.defer_gui_queries = true;
    // Title from the cast filename (the recording's own OSC titles
    // may overwrite it during playback, exactly like a live app).
    screen.last_title = allocator.dupe(u8, pathz.baseName(path)) catch null;

    const s = try allocator.create(Session);
    errdefer allocator.destroy(s);
    const session_name = try allocator.dupe(u8, req.name);
    errdefer allocator.free(session_name);
    const origin_name = try allocator.dupe(u8, req.name);
    errdefer allocator.free(origin_name);
    s.* = .{
        .allocator = allocator,
        .name = session_name,
        .origin_name = origin_name,
        .origin_id = origin_id,
        .source = .{ .cast = cp },
        .parser = Parser.init(allocator),
        .pool = pool,
        .screen = screen,
        .ttl_ms = @as(i64, req.ttl_secs) * 1000,
        .no_viewer_since_ms = nowMs(),
        .last_activity_ms = nowMs(),
        .started_ms = @import("../util/clock.zig").wallMs(),
        .log = logring.LogRing.init(allocator),
    };
    cp_owned = null; // session deinit owns it now
    s.installScreenSink();
    log.info("session '{s}' spawned kind=cast {d}x{d} file={s}", .{
        req.name, h.cols, h.rows, path,
    });
    return s;
}

/// Open the scan's own handle; without one the duration simply stays
/// unknown until playback or a seek reaches EOF.
fn startScan(cp: *CastPlayback, zpath: [*:0]const u8) void {
    const file = c.fopen(zpath, "rb") orelse {
        log.warn("cast '{s}': cannot open a second handle for the duration scan", .{cp.path});
        return;
    };
    cp.scan = .{ .reader = Reader.init(cp.allocator, file) };
}

/// One bounded chunk of the duration scan.
/// @return true while more work remains.
fn scanStep(self: *Daemon, s: *Session, cp: *CastPlayback, now: i64) bool {
    const sc = if (cp.scan) |*sc| sc else return false;
    var read_budget: usize = SCAN_BATCH;
    while (true) switch (sc.reader.pull(&read_budget)) {
        .event => |ev| sc.max_ms = @max(sc.max_ms, ev.time_ms),
        .again => return true,
        // A corrupt tail ends the scan where it ends playback too.
        .end => break,
    };
    const d = sc.max_ms;
    cp.dropScan();
    cp.duration_ms = d;
    broadcastPlayState(self, s, cp, now);
    return false;
}

// ── playback engine ─────────────────────────────────────────────

/// Poll-timeout clamp + due-work service, the pulseTick shape.
pub fn castTick(self: *Daemon, timeout_ms: i32) i32 {
    var to = timeout_ms;
    const now = nowMs();
    if (castServiceAll(self, now)) |d| {
        const rel: i32 = @intCast(std.math.clamp(d - now, 0, 1000));
        if (to < 0 or rel < to) to = rel;
    }
    return to;
}

/// Service every cast session; returns the nearest absolute deadline.
pub fn castServiceAll(self: *Daemon, now: i64) ?i64 {
    var deadline: ?i64 = null;
    for (self.sessions.items) |s| {
        if (castService(self, s, now)) |d| {
            if (deadline == null or d < deadline.?) deadline = d;
        }
    }
    return deadline;
}

fn advanceClock(cp: *CastPlayback, now: i64) void {
    const dw = now - cp.last_wall_ms;
    cp.last_wall_ms = now;
    if (dw <= 0) return;
    const adv = @as(f64, @floatFromInt(dw)) * cp.speed + cp.frac_ms;
    const whole = @floor(adv);
    cp.position_ms += @intFromFloat(whole);
    cp.frac_ms = adv - whole;
}

/// Wall-ms until a cast-time gap elapses at the current speed.
fn relMs(gap_ms: u64, speed: f64) i64 {
    const w = @ceil(@as(f64, @floatFromInt(gap_ms)) / speed);
    if (w < 1) return 1;
    if (w > 1.0e12) return 1_000_000_000_000;
    return @intFromFloat(w);
}

fn finishPlayback(self: *Daemon, s: *Session, cp: *CastPlayback, now: i64) void {
    cp.noteEof();
    cp.position_ms = cp.max_time_ms;
    cp.state = .finished;
    cp.step_to = null;
    broadcastPlayState(self, s, cp, now);
}

/// Apply one event to the session. Returns the output bytes it fed.
fn applyEvent(self: *Daemon, s: *Session, cp: *CastPlayback, col: *dmod.EventCollector, ev: cast_play.TimedEvent, now: i64) usize {
    if (ev.event.changesScreen()) cp.frame += 1;
    switch (ev.event) {
        .output => |b| {
            dmod.ingestBytes(s, col, b);
            return b.len;
        },
        .resize => |r| applyResize(self, s, col, r.cols, r.rows),
        .marker => |b| addMarker(self, s, cp, ev.time_ms, b, now),
        .exit => |code| cp.exit_code = code,
        .input => {},
    }
    return 0;
}

const Fetched = union(enum) {
    /// Either the stashed `pending` event or a view of the reader's
    /// scratch, which the next pull invalidates.
    event: cast_play.TimedEvent,
    /// Read budget spent; retry next tick.
    again,
    /// End of the recording, or a corrupt tail (what played is kept).
    eof,
};

/// The next event to apply; call `dropPending` once it has been applied.
fn fetchEvent(s: *Session, cp: *CastPlayback, read_budget: *usize) Fetched {
    if (cp.pending) |*p| return .{ .event = p.view() };
    return switch (cp.reader.pull(read_budget)) {
        .event => |ev| blk: {
            cp.noteTime(ev.time_ms);
            break :blk .{ .event = ev };
        },
        .again => .again,
        .end => |err| blk: {
            if (err) |e| log.warn("cast '{s}': {s}; ending playback", .{ s.name, @errorName(e) });
            break :blk .eof;
        },
    };
}

/// Keep a fetched-but-unapplied event for a later tick. No-op when it
/// already is the stashed one.
fn stash(cp: *CastPlayback, ev: cast_play.TimedEvent) !void {
    if (cp.pending != null) return;
    cp.pending = try CastPlayback.PendingEvent.copy(cp.allocator, ev);
}

fn dropPending(cp: *CastPlayback) void {
    if (cp.pending) |*p| p.deinit(cp.allocator);
    cp.pending = null;
}

/// Cut a pause longer than SILENCE_MS down to SILENCE_MS by moving the
/// clock forward. The recording's own timeline (and so the duration)
/// is untouched; only where playback stands on it jumps.
fn skipSilence(cp: *CastPlayback, due_ms: u64) bool {
    if (!cp.skip_silence) return false;
    if (due_ms <= cp.position_ms + SILENCE_MS) return false;
    cp.position_ms = due_ms - SILENCE_MS;
    cp.frac_ms = 0;
    return true;
}

/// One session's playback service. Returns the absolute wake deadline
/// (null = nothing scheduled).
pub fn castService(self: *Daemon, s: *Session, now: i64) ?i64 {
    const cp = s.castPtr() orelse return null;
    if (s.exited) return null;
    const scanning = scanStep(self, s, cp, now);
    const deadline = if (cp.seek != null) seekStep(self, s, cp, now) else playStep(self, s, cp, now);
    if (scanning) return now;
    return deadline;
}

fn playStep(self: *Daemon, s: *Session, cp: *CastPlayback, now: i64) ?i64 {
    if (cp.state != .playing and cp.step_to == null) return null;
    // A step places the clock itself; it restarts when the step ends.
    if (cp.state == .playing and cp.step_to == null) advanceClock(cp, now);

    var deadline: ?i64 = null;
    var out_budget: usize = OUT_BATCH;
    var ev_budget: u32 = EV_BATCH;
    var read_budget: usize = READ_BATCH;
    // Deferred so the "finished" play_state is queued AFTER the last
    // EVENTS frame — clients see the final output before the state.
    var finish = false;
    var announce = false;
    var col = self.ingestBegin(s);

    while (true) {
        if (ev_budget == 0 or out_budget == 0) {
            cp.want_immediate = true;
            break;
        }
        const ev = switch (fetchEvent(s, cp, &read_budget)) {
            .event => |e| e,
            .again => {
                cp.want_immediate = true;
                break;
            },
            .eof => {
                finish = true;
                break;
            },
        };
        if (cp.step_to) |target| {
            if (cp.frame >= target) {
                // Step done: stop BEFORE whatever follows that frame.
                stash(cp, ev) catch {
                    finish = true;
                    break;
                };
                cp.step_to = null;
                cp.frac_ms = 0;
                cp.last_wall_ms = now;
                announce = true;
                if (cp.state == .playing) continue;
                break;
            }
        } else if (ev.time_ms > cp.position_ms) {
            // Not due yet: stash an owned copy (the reader scratch is
            // invalidated by the next pull).
            stash(cp, ev) catch {
                finish = true;
                break;
            };
            if (skipSilence(cp, ev.time_ms)) announce = true;
            deadline = now + relMs(ev.time_ms - cp.position_ms, cp.speed);
            break;
        }
        ev_budget -= 1;
        out_budget -|= applyEvent(self, s, cp, &col, ev, now);
        if (cp.step_to != null) cp.position_ms = @max(cp.position_ms, ev.time_ms);
        dropPending(cp);
    }
    self.ingestFinish(s, &col, true);
    if (finish) {
        finishPlayback(self, s, cp, now);
    } else if (announce) {
        broadcastPlayState(self, s, cp, now);
    }

    if (cp.state == .playing) {
        if (now - cp.last_push_ms >= STATE_PUSH_MS) broadcastPlayState(self, s, cp, now);
        const push_at = cp.last_push_ms + STATE_PUSH_MS;
        if (deadline == null or push_at < deadline.?) deadline = push_at;
    }
    if (cp.want_immediate) {
        cp.want_immediate = false;
        deadline = now;
    }
    return deadline;
}

/// Recorded resize: flush pending output events first (an event
/// stream assumes a fixed grid), resize, snapshot every client, then
/// continue collecting into a fresh batch. No PTY to setSize.
fn applyResize(self: *Daemon, s: *Session, col: *dmod.EventCollector, cols: u16, rows: u16) void {
    const silent = col.ring == null; // seek replay: no broadcasts
    self.ingestFinish(s, col, !silent);
    s.screen.resize(cols, rows) catch {};
    if (!silent) self.broadcastSnapshot(s);
    col.* = self.ingestBegin(s);
    if (silent) col.ring = null;
}

fn addMarker(self: *Daemon, s: *Session, cp: *CastPlayback, t: u64, label: []const u8, now: i64) void {
    const copy = cp.allocator.dupe(u8, label) catch return;
    cp.markers.append(cp.allocator, .{ .ms = t, .label = copy }) catch {
        cp.allocator.free(copy);
        return;
    };
    // Only live playback announces; seek replay ends in one push.
    if (cp.seek == null) broadcastPlayState(self, s, cp, now);
}

// ── seek ────────────────────────────────────────────────────────

/// Terminal state is cumulative: reset parser + Screen + reader and
/// replay from the start, bounded per tick, silent until the final
/// SNAPSHOT. Fails soft — an unopenable file aborts the seek and
/// leaves current playback state untouched.
fn startSeek(self: *Daemon, s: *Session, cp: *CastPlayback, target: CastPlayback.SeekTarget, resume_play: bool, now: i64) void {
    const allocator = self.allocator;
    var z_buf: [4096]u8 = undefined;
    const zpath = pathZ(&z_buf, cp.path) catch return;
    const file = c.fopen(zpath, "rb") orelse {
        log.warn("cast '{s}': reopen for seek failed", .{s.name});
        return;
    };
    // Fresh Screen (style pool and images reset with it) + parser.
    const pool = allocator.create(Pool) catch {
        _ = c.fclose(file);
        return;
    };
    pool.* = Pool.init(allocator) catch {
        allocator.destroy(pool);
        _ = c.fclose(file);
        return;
    };
    const screen = Screen.init(allocator, pool, cp.header_cols, cp.header_rows) catch {
        pool.deinit();
        allocator.destroy(pool);
        _ = c.fclose(file);
        return;
    };
    @import("daemon_sessions.zig").configureImageRetention(screen);
    screen.defer_gui_queries = true;
    if (s.screen.last_title) |t| screen.last_title = allocator.dupe(u8, t) catch null;
    s.screen.deinit();
    s.pool.deinit();
    allocator.destroy(s.pool);
    s.screen = screen;
    s.pool = pool;
    s.installScreenSink();
    s.parser.deinit();
    s.parser = Parser.init(allocator);

    cp.reader.deinit();
    cp.reader = Reader.init(allocator, file);
    dropPending(cp);
    for (cp.markers.items) |m| allocator.free(m.label);
    cp.markers.clearRetainingCapacity();
    cp.exit_code = null;
    cp.frac_ms = 0;
    cp.frame = 0;
    cp.step_to = null;
    // A frame target's time is only known once the replay reaches it.
    if (target == .ms) cp.position_ms = target.ms;
    cp.seek = .{ .target = target, .resume_play = resume_play };
    broadcastPlayState(self, s, cp, now);
}

/// Bounded seek-replay work; completes with one SNAPSHOT broadcast.
fn seekStep(self: *Daemon, s: *Session, cp: *CastPlayback, now: i64) ?i64 {
    const sk = &cp.seek.?;
    var read_budget: usize = SEEK_BATCH;
    var col = self.ingestBegin(s);
    col.ring = null; // silent: don't re-feed the log ring
    var hit_eof = false;
    while (true) {
        const ev = switch (fetchEvent(s, cp, &read_budget)) {
            .event => |e| e,
            .again => {
                // More work next tick; keep the "seeking" state.
                self.ingestFinish(s, &col, false);
                return now;
            },
            .eof => {
                hit_eof = true;
                break;
            },
        };
        const stop = switch (sk.target) {
            .ms => |t| ev.time_ms > t,
            .frame => |n| cp.frame >= n,
        };
        if (stop) {
            stash(cp, ev) catch {};
            break;
        }
        _ = applyEvent(self, s, cp, &col, ev, now);
        sk.last_ms = ev.time_ms;
        dropPending(cp);
    }
    self.ingestFinish(s, &col, false);
    const done = sk.*;
    cp.seek = null;
    cp.frac_ms = 0;
    cp.last_wall_ms = now;
    if (hit_eof) {
        // Target at/past the end of the recording.
        cp.noteEof();
        cp.position_ms = cp.max_time_ms;
        cp.state = .finished;
    } else {
        cp.position_ms = switch (done.target) {
            .ms => |t| t,
            .frame => done.last_ms,
        };
        cp.state = if (done.resume_play) .playing else .paused;
    }
    self.broadcastSnapshot(s);
    broadcastPlayState(self, s, cp, now);
    if (done.then_step != 0) stepFrames(self, s, cp, done.then_step, now);
    return if (cp.state == .playing or cp.seek != null or cp.step_to != null) now else null;
}

// ── controls / state ────────────────────────────────────────────

/// First-attach hook: playback auto-starts once someone is watching.
pub fn castOnAttach(self: *Daemon, s: *Session, now: i64) void {
    const cp = s.castPtr() orelse return;
    if (cp.ever_attached) return;
    cp.ever_attached = true;
    if (cp.state == .paused and cp.seek == null) {
        cp.state = .playing;
        cp.last_wall_ms = now;
        broadcastPlayState(self, s, cp, now);
    }
}

pub fn handlePlayControl(self: *Daemon, cl: *Client, payload: []const u8) void {
    playControl(self, cl, payload, nowMs());
}

/// `play_control` dispatch. PTY sessions ignore the frame silently.
pub fn playControl(self: *Daemon, cl: *Client, payload: []const u8, now: i64) void {
    const s = cl.attached orelse {
        cl.queueErr("not attached");
        return;
    };
    const cp = s.castPtr() orelse return;
    if (!cl.actsOnSession()) return cl.queueErr(dmod.VIEW_ONLY_REFUSAL);
    // An op this build does not know is ignored: ops are append-only.
    const cmd = (wire.PlayCommand.decode(self.allocator, payload) catch {
        cl.queueErr("bad play_control request");
        return;
    }) orelse return;
    switch (cmd) {
        .play => {
            if (cp.seek) |*sk| {
                sk.resume_play = true;
            } else if (cp.state == .paused) {
                cp.state = .playing;
                cp.last_wall_ms = now;
            }
            broadcastPlayState(self, s, cp, now);
        },
        .pause => {
            if (cp.seek) |*sk| {
                sk.resume_play = false;
            } else if (cp.state == .playing) {
                settleClock(cp, now);
                cp.state = .paused;
            }
            broadcastPlayState(self, s, cp, now);
        },
        .restart => startSeek(self, s, cp, .{ .ms = 0 }, true, now),
        .seek => |ms| {
            const target = if (cp.duration_ms) |d| @min(ms, d) else ms;
            startSeek(self, s, cp, .{ .ms = target }, resumeAfterSeek(cp), now);
        },
        .speed => |x| {
            settleClock(cp, now);
            cp.speed = std.math.clamp(x, 0.1, 10.0);
            broadcastPlayState(self, s, cp, now);
        },
        .step_forward => stepFrames(self, s, cp, 1, now),
        .step_back => stepFrames(self, s, cp, -1, now),
        .skip_silence => |on| {
            cp.skip_silence = on;
            broadcastPlayState(self, s, cp, now);
        },
    }
}

/// Bring the clock up to `now` before changing how it runs. A step in
/// flight places the clock itself, so it is left alone then.
fn settleClock(cp: *CastPlayback, now: i64) void {
    if (cp.state == .playing and cp.step_to == null) advanceClock(cp, now);
}

/// A new seek inherits the play/pause intent of one still in flight.
fn resumeAfterSeek(cp: *const CastPlayback) bool {
    if (cp.seek) |sk| return sk.resume_play;
    return cp.state == .playing;
}

/// Move `delta` frames (screen-changing events) forward or back.
/// Counted from where a step or seek in flight is headed, so rapid
/// presses accumulate instead of being lost. Forward applies the next
/// events at once; back replays from the start (terminal state cannot
/// be undone) and lands right after the earlier frame.
fn stepFrames(self: *Daemon, s: *Session, cp: *CastPlayback, delta: i64, now: i64) void {
    if (delta == 0) return;
    if (cp.seek) |*sk| switch (sk.target) {
        // The frame a time seek lands on is unknown until it lands.
        .ms => {
            sk.then_step += delta;
            return;
        },
        .frame => |n| if (delta > 0) {
            // The replay has not passed `n` yet, so extending is safe.
            sk.target = .{ .frame = n + @abs(delta) };
            return;
        },
    };
    const base: u64 = if (cp.seek) |sk| sk.target.frame else cp.step_to orelse cp.frame;
    if (delta < 0) {
        if (base == 0) return;
        startSeek(self, s, cp, .{ .frame = base -| @abs(delta) }, resumeAfterSeek(cp), now);
        return;
    }
    if (cp.state == .finished) return;
    settleClock(cp, now);
    cp.step_to = base + @abs(delta);
}

fn markerTuples(cp: *const CastPlayback, buf: []wire.PlayState.Marker) []const wire.PlayState.Marker {
    const items = cp.markers.items;
    const n = @min(items.len, buf.len);
    const start = items.len - n;
    for (items[start..], 0..) |m, i| buf[i] = .{ m.ms, m.label };
    return buf[0..n];
}

/// One client's play_state (attach path; does not reset the throttle).
pub fn queuePlayState(cl: *Client, cp: *const CastPlayback) void {
    var tuples: [MAX_STATE_MARKERS]wire.PlayState.Marker = undefined;
    cl.queueJson(.play_state, wire.PlayState{
        .state = cp.kind(),
        .position_ms = cp.position_ms,
        .duration_ms = cp.duration_ms,
        .speed = cp.speed,
        .skip_silence = cp.skip_silence,
        .frame = cp.frame,
        .markers = markerTuples(cp, &tuples),
    });
}

pub fn broadcastPlayState(self: *Daemon, s: *Session, cp: *CastPlayback, now: i64) void {
    cp.last_push_ms = now;
    for (self.clients.items) |cl| {
        if (Daemon.terminalViewer(cl, s)) queuePlayState(cl, cp);
    }
}

// ---------------------------------------------------------------------------
// Tests (GTK-free; drive the engine on a synthetic clock)
// ---------------------------------------------------------------------------

const testing = std.testing;
const daemon_serve = @import("daemon_serve.zig");
const testdaemon = @import("testdaemon.zig");

/// One client that watches a recording, on a clock the test moves: every
/// time is in ms from the attach.
const Viewing = struct {
    const T0: i64 = 10_000;
    const Frame = struct { ftype: wire.FrameType, payload: []const u8 };

    dir: pathz.TempDir,
    /// Whatever a test reads out lives in here.
    arena: std.heap.ArenaAllocator,
    d: *Daemon,
    s: *Session = undefined,
    cp: *CastPlayback = undefined,
    cl: *Client = undefined,

    fn init(cast: []const u8) !Viewing {
        const dir = pathz.TempDir.make("castplay") orelse return error.SkipZigTest;
        var self = Viewing{ .dir = dir, .arena = .init(testing.allocator), .d = try testdaemon.bare(.worker) };
        errdefer self.deinit();
        try self.open(try self.file("a.cast", cast));
        return self;
    }

    fn deinit(self: *Viewing) void {
        self.d.deinit();
        self.arena.deinit();
        self.dir.remove();
    }

    fn file(self: *Viewing, name: []const u8, text: []const u8) ![]const u8 {
        const path = try std.fmt.allocPrintSentinel(self.arena.allocator(), "{s}/{s}", .{ self.dir.path(), name }, 0);
        const f = c.fopen(path.ptr, "w") orelse return error.TempFailed;
        defer _ = c.fclose(f);
        if (c.fwrite(text.ptr, 1, text.len, f) != text.len) return error.TempFailed;
        return path;
    }

    /// Goes on with the recording at `path`, paused at 0, and a new client.
    fn open(self: *Viewing, path: []const u8) !void {
        self.s = try testdaemon.spawn(self.d, .{ .name = "c1", .cast_path = path });
        self.cp = self.s.castPtr().?;
        self.cl = try testdaemon.client(self.d, 1);
        self.cl.attached = self.s;
    }

    /// The first attach plays; what that sent is dropped.
    fn play(self: *Viewing) void {
        castOnAttach(self.d, self.s, T0);
        self.cl.wbuf.clearRetainingCapacity();
    }

    /// Sends one play_control through the encoder every client uses.
    fn control(self: *Viewing, cmd: wire.PlayCommand, ms: i64) void {
        var buf: [96]u8 = undefined;
        playControl(self.d, self.cl, cmd.encode(&buf).?, T0 + ms);
    }

    /// One tick of the daemon at `ms`.
    fn tick(self: *Viewing, ms: i64) void {
        _ = castServiceAll(self.d, T0 + ms);
    }

    /// Ticks at one moment until a pending seek is through.
    fn settle(self: *Viewing) !void {
        for (0..10_000) |_| {
            if (self.cp.seek == null) return;
            self.tick(0);
        }
        return error.SeekNeverEnds;
    }

    fn playToEnd(self: *Viewing, from: i64) !void {
        var ms = from;
        while (ms < from + 10_000_000) : (ms += 1000) {
            if (self.cp.state == .finished) return;
            self.tick(ms);
        }
        return error.NeverFinished;
    }

    fn expectAt(self: *Viewing, state: CastPlayback.State, frame: u64, position_ms: u64) !void {
        const At = struct { state: CastPlayback.State, frame: u64, position_ms: u64 };
        try testing.expectEqual(
            At{ .state = state, .frame = frame, .position_ms = position_ms },
            At{ .state = self.cp.state, .frame = self.cp.frame, .position_ms = self.cp.position_ms },
        );
    }

    fn expectSize(self: *Viewing, cols: u16, rows: u16) !void {
        try testing.expectEqual([2]u16{ cols, rows }, [2]u16{ self.s.screen.cols, self.s.screen.rows });
    }

    fn grid(self: *Viewing) ![]const u8 {
        return self.s.screen.extractScrollback(self.arena.allocator());
    }

    /// The grid of the same recording after plain playback up to `ms`.
    fn gridPlayedTo(self: *Viewing, ms: i64) ![]const u8 {
        const s = try testdaemon.spawn(self.d, .{ .name = "linear", .cast_path = self.cp.path });
        const cp = s.castPtr().?;
        cp.state = .playing;
        cp.last_wall_ms = T0;
        self.tick(ms);
        try testing.expectEqual(@as(u64, @intCast(ms)), cp.position_ms);
        return s.screen.extractScrollback(self.arena.allocator());
    }

    /// What a client was sent since the last look.
    fn frames(self: *Viewing, cl: *Client) ![]const Frame {
        const a = self.arena.allocator();
        var out: std.ArrayList(Frame) = .empty;
        var pos: usize = 0;
        while (try wire.peelFrame(cl.wbuf.items[pos..])) |p| : (pos += p.consumed) {
            try out.append(a, .{ .ftype = p.frame.ftype, .payload = try a.dupe(u8, p.frame.payload) });
        }
        cl.wbuf.clearRetainingCapacity();
        return out.items;
    }

    /// The same for the watching client, whose events have to print `text`.
    fn expectText(self: *Viewing, text: []const u8) ![]const Frame {
        const got = try self.frames(self.cl);
        const shown = try eventsText(self.arena.allocator(), got);
        try testing.expectEqualStrings(text, shown.text);
        return got;
    }
};

/// What the EVENTS among `frames` print, and how many APCs they hold.
fn eventsText(a: std.mem.Allocator, frames: []const Viewing.Frame) !struct { text: []const u8, apcs: usize } {
    var text: std.ArrayList(u8) = .empty;
    var apcs: usize = 0;
    for (frames) |f| {
        if (f.ftype != .events) continue;
        var r = wire.Reader.init(f.payload[12..]);
        while (!r.atEnd()) switch (try r.getEvent(a)) {
            .print => |cp| {
                var buf: [4]u8 = undefined;
                try text.appendSlice(a, buf[0..try std.unicode.utf8Encode(@intCast(cp), &buf)]);
            },
            .print_byte => |b| try text.append(a, b),
            .print_run => |run| try text.appendSlice(a, run.bytes[0..run.len]),
            .apc => apcs += 1,
            else => {},
        };
    }
    return .{ .text = text.items, .apcs = apcs };
}

fn countFrames(frames: []const Viewing.Frame, ftype: wire.FrameType) usize {
    var n: usize = 0;
    for (frames) |f| n += @intFromBool(f.ftype == ftype);
    return n;
}

const simple_cast =
    \\{"version": 2, "width": 20, "height": 5}
    \\[0.1, "o", "hello"]
    \\[0.3, "o", " world"]
    \\
;

const rich_cast =
    \\{"version": 2, "width": 20, "height": 5}
    \\[0.1, "o", "one "]
    \\[0.5, "r", "30x8"]
    \\[1.0, "o", "two"]
    \\[1.5, "m", "half"]
    \\[2.0, "o", " three"]
    \\
;

test "cast spawn: header validated eagerly, screen sized from it, paused at 0" {
    var v = try Viewing.init(simple_cast);
    defer v.deinit();
    try v.expectSize(20, 5);
    try v.expectAt(.paused, 0, 0);
    try testing.expectEqual(@as(c_int, -1), v.s.masterFd());
    try testing.expectEqual(@as(c.pid_t, -1), v.s.childPid());
    try testing.expect(v.s.screen.last_title != null);
    // Its screen is the recording's: Reset Terminal leaves it alone.
    v.s.screen.mouse_mode = 1000;
    v.d.resetTerminal(v.s);
    try testing.expectEqual(1000, v.s.screen.mouse_mode);

    // Bad files are SPAWN errors, not dead sessions.
    for ([_]struct { []const u8, anyerror }{
        .{ try v.file("bad.cast", "not a cast at all\n"), error.BadHeader },
        .{ "/nonexistent/sketerm.cast", error.CastFileUnreadable },
        .{ "relative.cast", error.CastPathNotAbsolute },
    }) |case| {
        try testing.expectError(case[1], v.d.spawnSession(.{ .name = "b", .cast_path = case[0] }));
    }
}

test "cast creation and seek reset bound Kitty source retention" {
    var v = try Viewing.init(simple_cast);
    defer v.deinit();
    for ([_]?wire.PlayCommand{ null, .{ .seek = 100 }, .restart }) |reset| {
        if (reset) |cmd| {
            v.control(cmd, 0);
            try v.settle();
        }
        const mgr = &v.s.screen.kitty_images;
        try testing.expectEqual(@as(usize, 320 * 1024 * 1024), mgr.budget_bytes);
        try testing.expectEqual(@as(usize, 0), mgr.store_bytes);
        try testing.expect(v.s.screen.retain_images);
        // Exercise the real daemon ingestion path at a small budget rather
        // than allocating hundreds of MiB in a regression test.
        mgr.budget_bytes = 4;
        var col = v.d.ingestBegin(v.s);
        dmod.ingestBytes(v.s, &col, "\x1b_Ga=t,f=32,s=1,v=1,i=1;AAAAAA==\x1b\\" ++
            "\x1b_Ga=t,f=32,s=1,v=1,i=2;AAAAAA==\x1b\\");
        v.d.ingestFinish(v.s, &col, false);
        try testing.expect(mgr.get(1) == null);
        try testing.expect(mgr.get(2) != null);
        try testing.expectEqual(@as(usize, 4), mgr.store_bytes);
    }
}

test "a cast cannot buy a grid no other entry point could ask for" {
    // A recorded resize is bounded. Like any other corrupt line it ends
    // playback and retains what already played.
    var v = try Viewing.init(
        \\{"version": 2, "width": 20, "height": 5}
        \\[0.1, "o", "before"]
        \\[0.2, "r", "4096x4096"]
        \\[0.3, "o", "after"]
        \\
    );
    defer v.deinit();
    v.play();
    v.tick(5000);
    try v.expectSize(20, 5);
    _ = try v.expectText("before");

    // 4096x4096 clears every per-axis bound and is ~134 MB of active grid.
    // Cast playback is the one entry point that sizes a Screen from file
    // contents, so it must pass the same gate as a spawn or a resize.
    const huge = try v.file("huge.cast",
        \\{"version": 2, "width": 4096, "height": 4096}
        \\[0.1, "o", "hi"]
        \\
    );
    try testing.expectError(error.BadDimensions, v.d.spawnSession(.{ .name = "huge", .cast_path = huge }));
}

test "identity-first attach is capability-gated and preserves legacy snapshot order" {
    var v = try Viewing.init(simple_cast);
    defer v.deinit();
    for ([_]struct { []const u8, []const wire.FrameType }{
        .{ "{\"name\":\"c1\",\"kind\":\"gui\",\"panel_rpc\":2}", &.{.snapshot} },
        .{ "{\"name\":\"c1\",\"kind\":\"gui\",\"panel_rpc\":2,\"identity_first\":true}", &.{ .session_meta, .snapshot } },
    }) |case| {
        const cl = try testdaemon.client(v.d, 2);
        cl.panel_rpc_support = wire.PANEL_RPC_VERSION;
        daemon_serve.handleFrame(v.d, cl, .{ .ftype = .attach, .payload = case[0] });
        const got = try v.frames(cl);
        for (case[1], got[0..case[1].len]) |want, f| {
            try testing.expectEqual(want, f.ftype);
            if (want == .session_meta) try testdaemon.expectWords("\"origin_id\"", f.payload);
        }
    }
}

test "playback: timed events reach a subscribed client in order; EOF retains screen" {
    var v = try Viewing.init(simple_cast);
    defer v.deinit();

    // Attach through the real path: auto-play on first attach.
    v.cl.attached = null;
    daemon_serve.handleFrame(v.d, v.cl, .{ .ftype = .attach, .payload = "{\"name\":\"c1\",\"kind\":\"cli\"}" });
    try testing.expectEqual(CastPlayback.State.playing, v.cp.state);
    var got = try v.expectText("");
    try testing.expectEqual(@as(usize, 1), countFrames(got, .snapshot));
    try testing.expect(countFrames(got, .play_state) >= 1);
    // Re-pin the clock so the test is deterministic.
    v.cp.last_wall_ms = Viewing.T0;
    v.cp.last_push_ms = Viewing.T0;
    // The first tick finishes the duration scan and announces it.
    v.tick(0);
    try testing.expectEqual(@as(?u64, 300), v.cp.duration_ms);
    v.cl.wbuf.clearRetainingCapacity();

    // Before the first event is due: nothing but a scheduled wake.
    try testing.expectEqual(@as(?i64, Viewing.T0 + 100), castServiceAll(v.d, Viewing.T0 + 50));
    try testing.expectEqual(@as(usize, 0), v.cl.wbuf.items.len);

    v.tick(150);
    _ = try v.expectText("hello");

    // Rest of the cast + EOF.
    v.tick(1000);
    got = try v.expectText(" world");
    try testing.expect(countFrames(got, .play_state) >= 1);
    try testing.expectEqual(CastPlayback.State.finished, v.cp.state);
    try testing.expectEqual(@as(?u64, 300), v.cp.duration_ms);
    try testing.expect(!v.s.exited);
    try testdaemon.expectWords("hello world", try v.grid());
}

test "recorded resize flushes output, resizes the grid and snapshots clients" {
    var v = try Viewing.init(
        \\{"version": 2, "width": 20, "height": 5}
        \\[0.1, "o", "before"]
        \\[0.2, "r", "30x10"]
        \\[0.3, "o", "after"]
        \\
    );
    defer v.deinit();
    v.play();
    v.tick(5000);
    try v.expectSize(30, 10);
    const got = try v.expectText("beforeafter");
    // Events around the resize stay ordered across the snapshot.
    const snap = for (got, 0..) |f, i| {
        if (f.ftype == .snapshot) break i;
    } else return error.NoSnapshot;
    try testing.expectEqualStrings("before", (try eventsText(v.arena.allocator(), got[0..snap])).text);
}

test "client input and resize frames are rejected on cast sessions" {
    var v = try Viewing.init(simple_cast);
    defer v.deinit();

    // Input: silently dropped (no crash, no error frame).
    daemon_serve.handleFrame(v.d, v.cl, .{ .ftype = .input, .payload = "rm -rf /\n" });
    // Resize: recorded dimensions win; the request is ignored.
    var rz: [4]u8 = undefined;
    std.mem.writeInt(u16, rz[0..2], 40, .little);
    std.mem.writeInt(u16, rz[2..4], 90, .little);
    daemon_serve.handleFrame(v.d, v.cl, .{ .ftype = .resize, .payload = &rz });
    try v.expectSize(20, 5);
    try testing.expectEqual(@as(usize, 0), v.cl.wbuf.items.len);

    // Recording a playback is refused.
    daemon_serve.handleFrame(v.d, v.cl, .{ .ftype = .rec_start, .payload = "{\"path\":\"/tmp/x.cast\"}" });
    _ = try testdaemon.answer(v.cl, .err);
}

test "kitty file/tempfile/shm APCs are neutralized; direct passes" {
    var v = try Viewing.init(simple_cast);
    defer v.deinit();
    // A real file the hostile cast points at (t=t would DELETE it).
    const victim = try v.file("victim", "SECRET");
    try v.open(try v.file("hostile.cast", try std.fmt.allocPrint(v.arena.allocator(),
        \\{{"version": 2, "width": 20, "height": 5}}
        \\[0.1, "o", "\u001b_Gf=100,t=t,a=T;{[victim]b64}\u001b\\"]
        \\[0.15, "o", "\u001b_Gf=100,t=f,a=T;{[victim]b64}\u001b\\"]
        \\[0.2, "o", "\u001b_Gf=100,t=d,a=T;QUJD\u001b\\"]
        \\
    , .{ .victim = victim })));
    v.play();
    try v.playToEnd(5000);

    // Only the t=d APC came through, and the file was not deleted.
    try testing.expectEqual(@as(usize, 1), (try eventsText(v.arena.allocator(), try v.frames(v.cl))).apcs);
    var z: [4096]u8 = undefined;
    try testing.expect(c.access(try pathZ(&z, victim), c.F_OK) == 0);
}

test "play_control: pause/play/speed clamp on a synthetic clock" {
    var v = try Viewing.init(
        \\{"version": 2, "width": 20, "height": 5}
        \\[1.0, "o", "A"]
        \\[2.0, "o", "B"]
        \\
    );
    defer v.deinit();
    v.play();
    try v.expectAt(.playing, 0, 0);

    // Pause at +500: the clock stops there.
    v.control(.pause, 500);
    try v.expectAt(.paused, 0, 500);
    v.tick(60_000);
    try v.expectAt(.paused, 0, 500);

    // Resume much later: no cast time was lost while paused.
    v.control(.play, 100_000);
    v.tick(100_600); // position 1100: "A" due, "B" not
    _ = try v.expectText("A");

    // 4x speed: 250 wall ms covers the remaining 900 cast ms.
    v.control(.{ .speed = 4.0 }, 100_600);
    v.tick(100_850);
    _ = try v.expectText("B");

    // Speed clamps to [0.1, 10].
    v.control(.{ .speed = 100 }, 100_900);
    try testing.expectEqual(@as(f64, 10.0), v.cp.speed);
    v.control(.{ .speed = 0.001 }, 100_900);
    try testing.expectEqual(@as(f64, 0.1), v.cp.speed);
}

test "seek replays deterministically: same grid as linear play" {
    var v = try Viewing.init(rich_cast);
    defer v.deinit();

    v.control(.{ .seek = 1200 }, 0);
    try v.settle();
    try v.expectAt(.paused, 3, 1200);
    try v.expectSize(30, 8);
    try testing.expectEqualStrings(try v.gridPlayedTo(1200), try v.grid());
    // The marker at 1500ms is beyond the target: not seen yet.
    try testing.expectEqual(@as(usize, 0), v.cp.markers.items.len);

    // A seek past the end is the end.
    v.control(.{ .seek = 99999 }, 0);
    try v.settle();
    try v.expectAt(.finished, 4, 2000);
    try testing.expectEqualStrings(try v.gridPlayedTo(2000), try v.grid());
    try testing.expectEqual(@as(?u64, 2000), v.cp.duration_ms);
    try testing.expectEqual(@as(usize, 1), v.cp.markers.items.len);
    try testing.expectEqual(@as(u64, 1500), v.cp.markers.items[0].ms);

    // Restart = seek 0 and play from the top.
    v.cl.wbuf.clearRetainingCapacity();
    v.control(.restart, 0);
    try v.settle();
    try v.expectAt(.playing, 0, 0);
    try v.expectSize(20, 5); // header dims again
    const got = try v.frames(v.cl);
    try testing.expect(countFrames(got, .snapshot) >= 1);
    try testing.expect(countFrames(got, .play_state) >= 1);
}

test "duration is known from the background scan before playback reaches EOF" {
    var v = try Viewing.init(rich_cast);
    defer v.deinit();
    try testing.expect(v.cp.scan != null);
    try testing.expectEqual(@as(?u64, null), v.cp.duration_ms);

    // One tick, still paused at 0: the scan alone finds the length and
    // announces it.
    v.tick(0);
    try testing.expect(v.cp.scan == null);
    try testing.expectEqual(@as(?u64, 2000), v.cp.duration_ms);
    try v.expectAt(.paused, 0, 0);
    try testdaemon.expectAnswer(v.cl, .play_state, "\"duration_ms\":2000");
}

test "the duration scan honours idle_time_limit like playback does" {
    var v = try Viewing.init(
        \\{"version": 2, "width": 20, "height": 5, "idle_time_limit": 1}
        \\[0.5, "o", "a"]
        \\[60.0, "o", "b"]
        \\
    );
    defer v.deinit();
    v.tick(0);
    v.play();
    try testing.expectEqual(@as(?u64, 1500), v.cp.duration_ms);
    try v.playToEnd(1000);
    try testing.expectEqual(@as(?u64, 1500), v.cp.duration_ms);
}

test "skip silence cuts long pauses without changing the duration" {
    var v = try Viewing.init(
        \\{"version": 2, "width": 20, "height": 5}
        \\[0.1, "o", "A"]
        \\[0.4, "o", "B"]
        \\[20.0, "o", "C"]
        \\
    );
    defer v.deinit();
    v.tick(0); // scan
    try testing.expectEqual(@as(?u64, 20_000), v.cp.duration_ms);
    v.control(.{ .skip_silence = true }, 0);
    v.play();

    // A short gap (0.1 -> 0.4) plays in real time.
    v.tick(150);
    try v.expectAt(.playing, 1, 150);
    // "B" is due; the 19.6s pause that starts right after it is cut to
    // SILENCE_MS at once: the clock jumps to just before "C", which
    // lands SILENCE_MS of wall time later.
    v.tick(400);
    try v.expectAt(.playing, 2, 20_000 - SILENCE_MS);
    v.tick(400 + @as(i64, SILENCE_MS));
    try v.expectAt(.finished, 3, 20_000);
    try testing.expectEqual(@as(?u64, 20_000), v.cp.duration_ms);
    // The state carries the toggle so every viewer shows it.
    const got = try v.expectText("ABC");
    try testdaemon.expectWords("\"skip_silence\":true", got[got.len - 1].payload);

    // Off again: a restart plays the pause at full length.
    v.control(.{ .skip_silence = false }, 0);
    v.control(.restart, 0);
    try v.settle();
    v.tick(1_000);
    try v.expectAt(.playing, 2, 1_000);
}

test "step_forward/step_back move one screen-changing frame at a time" {
    var v = try Viewing.init(rich_cast);
    defer v.deinit();

    // Paused at 0: a forward step applies "one " and lands on its time.
    v.control(.step_forward, 0);
    v.tick(0);
    try v.expectAt(.paused, 1, 100);
    try testing.expectEqualStrings(try v.gridPlayedTo(100), try v.grid());

    // Two presses before the daemon services either: both count. The
    // resize is a frame; the marker at 1.5s is not.
    v.control(.step_forward, 0);
    v.control(.step_forward, 0);
    v.tick(0);
    try v.expectAt(.paused, 3, 1000);
    try v.expectSize(30, 8);
    v.control(.step_forward, 0);
    v.tick(0);
    try testing.expectEqual(@as(usize, 1), v.cp.markers.items.len);

    // The last frame finishes it, and a step past that changes nothing.
    try v.expectAt(.finished, 4, 2000);
    v.control(.step_forward, 0);
    v.tick(0);
    try v.expectAt(.finished, 4, 2000);

    // Back from the end replays to just after frame 3 ("two"), paused.
    v.control(.step_back, 0);
    try v.settle();
    try v.expectAt(.paused, 3, 1000);
    try testing.expectEqualStrings(try v.gridPlayedTo(1000), try v.grid());

    // Two back steps in flight accumulate, landing after the first frame.
    v.control(.step_back, 0);
    v.control(.step_back, 0);
    try v.settle();
    try v.expectAt(.paused, 1, 100);
    try v.expectSize(20, 5);

    // Down to frame 0, where a back step is a no-op.
    v.control(.step_back, 0);
    try v.settle();
    try v.expectAt(.paused, 0, 0);
    v.control(.step_back, 0);
    try testing.expect(v.cp.seek == null);

    // Play resumes normal timing from the stepped-to point.
    v.control(.step_forward, 0);
    v.tick(0);
    v.control(.play, 0);
    v.tick(450);
    try v.expectAt(.playing, 2, 550); // the resize at 500
}

test "frames sharing one timestamp are still stepped one by one" {
    var v = try Viewing.init(
        \\{"version": 2, "width": 20, "height": 5}
        \\[0.5, "o", "one"]
        \\[0.5, "i", "x"]
        \\[0.5, "o", "two"]
        \\[0.5, "o", "three"]
        \\
    );
    defer v.deinit();
    for ([_][]const u8{ "one", "onetwo" }) |shown| {
        v.control(.step_forward, 0);
        v.tick(0);
        try testing.expectEqualStrings(shown, std.mem.trim(u8, try v.grid(), " \n"));
    }
    // Back one frame lands between two events of the SAME time.
    v.control(.step_back, 0);
    try v.settle();
    try v.expectAt(.paused, 1, 500);
    try testing.expectEqualStrings("one", std.mem.trim(u8, try v.grid(), " \n"));
}

test "frame steps pressed during a time seek apply from where it lands" {
    var v = try Viewing.init(rich_cast);
    defer v.deinit();

    // Seek to 700 (after "one " and the resize: frame 2), then two
    // forward steps before the replay has run at all.
    v.control(.{ .seek = 700 }, 0);
    v.control(.step_forward, 0);
    v.control(.step_forward, 0);
    try v.settle();
    v.tick(0);
    try v.expectAt(.finished, 4, 2000);

    // A back step queued behind a time seek replays once more from where
    // that seek landed: 1200 is frame 3, so it ends on frame 2.
    v.control(.{ .seek = 1200 }, 0);
    v.control(.step_back, 0);
    try v.settle(); // both replays: the seek, then the step's
    try v.expectAt(.paused, 2, 500);

    // The frame is a play_state fact, so a client can tell frame 0.
    v.cl.wbuf.clearRetainingCapacity();
    queuePlayState(v.cl, v.cp);
    try testdaemon.expectAnswer(v.cl, .play_state, "\"frame\":2");
}

test "play_control ignores unknown ops and rejects malformed payloads" {
    var v = try Viewing.init(simple_cast);
    defer v.deinit();
    playControl(v.d, v.cl, "{\"op\":\"warp\"}", 1_000);
    try testing.expectEqual(@as(usize, 0), v.cl.wbuf.items.len);
    playControl(v.d, v.cl, "not json", 1_000);
    _ = try testdaemon.answer(v.cl, .err);
}
