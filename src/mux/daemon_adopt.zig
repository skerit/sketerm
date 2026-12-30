//! Worker adoption: session workers outlive their broker.
//!
//! A worker used to exit on broker control EOF, so replacing the broker
//! binary (an upgrade) or losing it to a crash ended every session. Now a
//! worker that could open an ADOPTION LISTENER treats that EOF as being
//! orphaned: its session keeps running, clients it already serves keep
//! being served, and the next broker on the same socket adopts it.
//!
//! Rendezvous. The listener is a stream socket at
//! `<broker socket>.w/<origin_id>` (directory mode 0700, so only the
//! owning user can connect). A broker scans that directory at startup
//! (waiting, bounded, for the answers before it serves anyone, so the
//! first `list` after an upgrade already shows every session) and every
//! `SCAN_INTERVAL_MS` after, and offers each worker it does not already
//! hold a FRESH `platform.controlSocketpair` end over the stream: one
//! `'B' <offer version>` message carrying the fd in SCM_RIGHTS. The
//! stream is only the doorbell; the control channel itself is the same
//! datagram pair a fork creates, so every opcode, every size limit and
//! the Darwin `n <= 0` rule stay exactly as they are.
//!
//! The worker accepts an offer only while it has no live broker (it first
//! drains a pending control EOF, since the old broker's exit and the new
//! broker's scan can race), then answers on the new channel with one
//! `'D'` JSON record (`WorkerAdopt`): name, identity, pids and hub paths,
//! i.e. everything the adopting broker did not see at fork time. From
//! there it is an ordinary worker: `'M'` pushes resume, `'A'`/`'K'`/`'R'`
//! work. A worker with a live broker refuses by closing the offered fd,
//! which the offering broker reads as control EOF and forgets (on Darwin
//! it holds the offered end itself until the worker hangs up the stream,
//! see `platform.sockets_die_in_transit`).
//!
//! Version skew. The control opcodes and the `'A'` handoff encoding are
//! append-only, `'D'` is parsed with unknown fields ignored, and the
//! offer carries a version a worker may ignore, so a broker adopts
//! workers built by older binaries and an older broker adopts newer
//! ones. A record the broker cannot use leaves the worker running and
//! serving the clients it has (never killed). Workers from before this
//! mechanism have no listener and exit with their broker, as they always
//! did; that is why a handover (`quit_idle` + `handover`) refuses while
//! the broker holds a worker that did not report `adopt`.
//!
//! Backstops. An orphaned worker is not anyone's child, so PDEATHSIG is
//! not what bounds it: workers keep the inherited lifetime fence
//! (`lifetime.zig`) and exit when it trips, which is what reaps orphans
//! under a test harness. The per-user daemon is never fenced, and there
//! an orphan lives exactly as long as its session: that is the point.

const std = @import("std");
const c = @import("../c.zig").c;
const log = @import("log.zig");
const platform = @import("../util/platform.zig");
const sockpath = @import("sockpath.zig");
const relisten = @import("relisten.zig");
const build_options = @import("build_options");
const dmod = @import("daemon.zig");
const daemon_control = @import("daemon_control.zig");
const nowMs = @import("../util/clock.zig").nowMs;
const Daemon = dmod.Daemon;
const Worker = dmod.Worker;
const WorkerAdopt = dmod.WorkerAdopt;
const snapshot = @import("snapshot.zig");
const wire = @import("wire.zig");

/// The offer layout this build sends. A worker accepts any version: the
/// offer carries nothing but the channel, and the answer is its own
/// versioned record.
pub const OFFER_VERSION: u8 = 1;
/// Directory beside the broker socket that holds the worker listeners.
pub const DIR_SUFFIX = ".w";
/// How often a running broker looks for orphans it has not adopted yet.
pub const SCAN_INTERVAL_MS: i64 = 2000;
/// How long a starting broker waits for the adoption answers before it
/// serves clients.
pub const STARTUP_WAIT_MS: i64 = 1500;
/// A listener file younger than this is never removed as stale: its
/// worker may sit between `bind` and `listen`.
const STALE_MIN_AGE_S: i64 = 10;

fn dirPath(buf: []u8, broker_sock: []const u8) ?[:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}" ++ DIR_SUFFIX, .{broker_sock}, 0) catch null;
}

fn listenerPath(buf: []u8, broker_sock: []const u8, origin_id: []const u8) ?[:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}" ++ DIR_SUFFIX ++ "/{s}", .{ broker_sock, origin_id }, 0) catch null;
}

// ── worker side ─────────────────────────────────────────────────────

/// Open this worker's adoption listener. Failure is logged and leaves the
/// worker non-adoptable (it then exits with its broker, as before).
pub fn workerListen(self: *Daemon, origin_id: []const u8) void {
    const broker_sock = self.broker_sock orelse return;
    var dir_buf: [512]u8 = undefined;
    const dir = dirPath(&dir_buf, broker_sock) orelse return;
    if (c.mkdir(dir.ptr, 0o700) != 0 and std.posix.errno(-1) != .EXIST) {
        log.warn("worker: cannot create adoption dir {s}; session ends with its broker", .{dir});
        return;
    }
    var path_buf: [512]u8 = undefined;
    const path = listenerPath(&path_buf, broker_sock, origin_id) orelse return;
    var addr: c.struct_sockaddr_un = undefined;
    sockpath.fillSockaddrUn(&addr, path) catch {
        log.warn("worker: adoption socket path too long ({d} bytes); session ends with its broker", .{path.len});
        return;
    };
    const fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return;
    _ = c.unlink(path.ptr); // the origin id is ours alone; a leftover is dead
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0 or c.listen(fd, 4) != 0) {
        log.warn("worker: adoption listener {s} failed; session ends with its broker", .{path});
        _ = c.close(fd);
        return;
    }
    _ = c.chmod(path.ptr, 0o600);
    const fl = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    _ = c.fcntl(fd, c.F_SETFL, fl | c.O_NONBLOCK);
    var st: c.struct_stat = undefined;
    if (c.lstat(path.ptr, &st) == 0) {
        self.adopt_dev = platform.devNumber(st.st_dev);
        self.adopt_ino = @intCast(st.st_ino);
    }
    self.adopt_path = self.allocator.dupe(u8, path) catch {
        _ = c.close(fd);
        _ = c.unlink(path.ptr);
        return;
    };
    self.adopt_fd = fd;
}

/// Close the listener and unlink it, but only while the path is still the
/// inode this worker bound.
pub fn closeListener(self: *Daemon) void {
    if (self.adopt_fd >= 0) _ = c.close(self.adopt_fd);
    self.adopt_fd = -1;
    const p = self.adopt_path orelse return;
    self.adopt_path = null;
    defer self.allocator.free(p);
    var z: [512]u8 = undefined;
    const pz = std.fmt.bufPrintSentinel(&z, "{s}", .{p}, 0) catch return;
    if (relisten.pathState(p, .{ .dev = self.adopt_dev, .ino = self.adopt_ino }) == .ours) _ = c.unlink(pz.ptr);
}

/// Bind the adoption listener again when its file was removed (the runtime dir went away),
/// once the broker's socket directory is back; the worker never creates that directory itself.
pub fn workerRelisten(self: *Daemon) void {
    const path = self.adopt_path orelse return;
    if (self.sessions.items.len == 0) return;
    if (relisten.pathState(path, .{ .dev = self.adopt_dev, .ino = self.adopt_ino }) != .missing) return;
    if (!relisten.parentReady(path)) return;
    closeListener(self);
    workerListen(self, &self.sessions.items[0].origin_id);
    if (self.adopt_fd >= 0) log.info("worker pid={d}: adoption listener re-bound after its file was removed", .{c.getpid()});
}

/// Control EOF on an adoptable worker: the broker is gone. Keep the
/// session and every attached client; wait for the next broker.
pub fn workerOrphaned(self: *Daemon) void {
    if (self.control_fd >= 0) _ = c.close(self.control_fd);
    self.control_fd = -1;
    // A rename the old broker never answered can no longer be answered.
    if (self.worker_rename_request) |pending| {
        self.worker_rename_request = null;
        for (self.clients.items) |cl| {
            if (cl.id == pending.requester_id and !cl.dead) cl.queueErr("session rename lost: the broker restarted");
        }
    }
    @import("daemon_hostlist.zig").giveUp(self);
    log.info("worker pid={d}: broker gone; session kept, waiting for adoption", .{c.getpid()});
}

/// A broker knocked on the adoption listener.
pub fn workerOnAdopt(self: *Daemon) void {
    const conn = c.accept(self.adopt_fd, null, null);
    if (conn < 0) return;
    defer _ = c.close(conn);
    var pfd = c.struct_pollfd{ .fd = conn, .events = c.POLLIN, .revents = 0 };
    if (c.poll(&pfd, 1, 500) <= 0) return;
    var buf: [16]u8 = undefined;
    var passed: c_int = -1;
    const n = daemon_control.controlRecv(conn, &buf, &passed);
    if (n < 1 or buf[0] != 'B' or passed < 0) {
        if (passed >= 0) _ = c.close(passed);
        return;
    }
    // The previous broker's exit and this offer race: settle any control
    // traffic already queued (its EOF included) before deciding.
    var rounds: usize = 0;
    while (self.control_fd >= 0 and self.running and rounds < 16) : (rounds += 1) {
        var cp = c.struct_pollfd{ .fd = self.control_fd, .events = c.POLLIN, .revents = 0 };
        _ = c.poll(&cp, 1, 0);
        if (cp.revents & (c.POLLIN | c.POLLHUP | c.POLLERR) == 0 and !platform.controlPeerGone(self.control_fd)) break;
        daemon_control.workerOnControl(self);
    }
    if (self.control_fd >= 0 or !self.running or self.sessions.items.len == 0 or deadOnArrival(passed)) {
        // A live broker already holds us (or we are on our way out, or
        // the offer is no use): closing the offered end is the refusal.
        _ = c.close(passed);
        return;
    }
    _ = c.fcntl(passed, c.F_SETFD, c.FD_CLOEXEC);
    self.control_fd = passed;
    if (!sendAdoptRecord(self)) {
        // The new broker hears EOF and forgets the offer; we stay an
        // orphan for its next scan.
        _ = c.close(passed);
        self.control_fd = -1;
        return;
    }
    // A full metadata push follows on the next tick.
    self.wpush = .{};
    log.info("worker pid={d}: adopted by a restarted broker (offer v{d})", .{ c.getpid(), if (n >= 2) buf[1] else 0 });
}

/// Whether an offered channel cannot be read: its broker is gone, or it died
/// on the way (`platform.sockets_die_in_transit`, from a broker that kept no
/// copy). A record would still get out over it, and leave that broker with
/// a worker that then hangs up.
fn deadOnArrival(fd: c_int) bool {
    var byte: [1]u8 = undefined;
    const n = c.recv(fd, &byte, 1, c.MSG_PEEK | c.MSG_DONTWAIT);
    return n == 0 or (n < 0 and std.posix.errno(-1) != .AGAIN);
}

fn sendAdoptRecord(self: *Daemon) bool {
    const s = self.sessions.items[0];
    const rec = WorkerAdopt{
        .wpid = c.getpid(),
        .name = s.name,
        .origin_name = s.origin_name,
        .origin_id = &s.origin_id,
        .build = build_options.commit,
        .pid = s.childPid(),
        .app = s.app,
        .display = s.display,
        .ttl_secs = @intCast(@max(@divTrunc(s.ttl_ms, 1000), 0)),
        .wl = if (s.wl_display_path) |p| p else "",
        .pa = if (s.pa_socket_path) |p| p else "",
        .rt = if (s.runtime_dir_path) |p| p else "",
        .x = if (s.xwayland) |*xwl| xwl.display_name else "",
        .xa = if (s.xwayland) |*xwl| xwl.auth_path else "",
        .xwayland = s.xwayland != null,
        .gpu = s.gpu,
        .output_width = s.output_width,
        .output_height = s.output_height,
        .snapshot_max = daemon_control.WorkerLimits.this_build.snapshot_version,
        .limits = daemon_control.WorkerLimits.this_build,
        .argv = s.argv,
        .started_ms = s.started_ms,
    };
    var aw: std.Io.Writer.Allocating = .init(self.allocator);
    defer aw.deinit();
    aw.writer.writeByte('D') catch return false;
    std.json.Stringify.value(rec, .{}, &aw.writer) catch return false;
    return daemon_control.controlSend(self.control_fd, aw.written(), -1);
}

// ── broker side ─────────────────────────────────────────────────────

/// Scan for orphans when the interval has passed (the first call scans).
pub fn brokerMaybeScan(self: *Daemon, now: i64) void {
    if (self.adopt_scan_ms != 0 and now - self.adopt_scan_ms < SCAN_INTERVAL_MS) return;
    self.adopt_scan_ms = now;
    brokerScan(self);
}

/// Startup: offer every orphan a channel and wait, bounded, for the
/// answers, so the first client this broker serves sees every session.
pub fn brokerAdoptAtStartup(self: *Daemon) void {
    self.adopt_scan_ms = nowMs();
    brokerScan(self);
    const deadline = nowMs() + STARTUP_WAIT_MS;
    while (nowMs() < deadline) {
        var fds: [64]c.struct_pollfd = undefined;
        var owners: [64]*Worker = undefined;
        var n: usize = 0;
        for (self.workers.items) |w| {
            if (!w.adopting or w.dead or n == fds.len) continue;
            fds[n] = .{ .fd = w.control_fd, .events = c.POLLIN, .revents = 0 };
            owners[n] = w;
            n += 1;
            // While we hold the offered end, a refusal shows up here only.
            if (w.in_transit.items.len == 0 or n == fds.len) continue;
            fds[n] = .{ .fd = w.in_transit.items[0].doorbell, .events = c.POLLIN, .revents = 0 };
            owners[n] = w;
            n += 1;
        }
        if (n == 0) break;
        const left: c_int = @intCast(@max(deadline - nowMs(), 1));
        if (c.poll(&fds, @intCast(n), left) <= 0) continue;
        for (fds[0..n], owners[0..n]) |pfd, w| {
            if (pfd.fd != w.control_fd) {
                w.settleInTransit(nowMs());
            } else if (pfd.revents & c.POLLIN != 0) {
                daemon_control.brokerOnWorkerControl(self, w);
            } else if (pfd.revents & (c.POLLHUP | c.POLLERR) != 0) {
                w.dead = true;
            }
        }
    }
}

fn knownOrigin(self: *Daemon, origin: []const u8) bool {
    for (self.workers.items) |w| {
        if (!w.dead and std.mem.eql(u8, &w.origin_id, origin)) return true;
    }
    return false;
}

/// Offer a control channel to every listener this broker does not hold.
pub fn brokerScan(self: *Daemon) void {
    if (self.sock_path.len == 0 or self.handing_over) return;
    var dir_buf: [512]u8 = undefined;
    const dir_z = dirPath(&dir_buf, self.sock_path) orelse return;
    const dir = c.opendir(dir_z.ptr) orelse return;
    defer _ = c.closedir(dir);
    while (c.readdir(dir)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        if (!@import("wire.zig").validSessionOriginId(name)) continue;
        if (knownOrigin(self, name)) continue;
        offer(self, name);
    }
}

fn offer(self: *Daemon, origin: []const u8) void {
    var path_buf: [512]u8 = undefined;
    const path = listenerPath(&path_buf, self.sock_path, origin) orelse return;
    var addr: c.struct_sockaddr_un = undefined;
    sockpath.fillSockaddrUn(&addr, path) catch return;
    const fd = platform.socketCloexec(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return;
    defer _ = c.close(fd);
    const fl = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    _ = c.fcntl(fd, c.F_SETFL, fl | c.O_NONBLOCK);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) {
        if (std.posix.errno(-1) == .CONNREFUSED) removeIfStale(path);
        return; // EAGAIN (backlog full) and the rest: next scan
    }
    var sp: [2]c_int = undefined;
    if (platform.controlSocketpair(&sp, daemon_control.WORKER_META_BUF) != 0) return;
    defer _ = c.close(sp[1]);
    const msg = [_]u8{ 'B', OFFER_VERSION };
    if (!daemon_control.controlSend(fd, &msg, sp[1])) {
        _ = c.close(sp[0]);
        return;
    }
    _ = c.fcntl(sp[0], c.F_SETFD, c.FD_CLOEXEC);
    const w = newAdoptingWorker(self, origin, sp[0]) catch {
        _ = c.close(sp[0]);
        return;
    };
    w.holdInTransit(sp[1], fd);
    self.workers.append(self.allocator, w) catch w.deinit();
}

fn newAdoptingWorker(self: *Daemon, origin: []const u8, control_fd: c_int) !*Worker {
    const name = try self.allocator.dupe(u8, "");
    errdefer self.allocator.free(name);
    const origin_name = try self.allocator.dupe(u8, "");
    errdefer self.allocator.free(origin_name);
    const w = try self.allocator.create(Worker);
    w.* = .{
        .allocator = self.allocator,
        .name = name,
        .origin_name = origin_name,
        .origin_id = origin[0..dmod.SESSION_ORIGIN_ID_LEN].*,
        .pid = 0,
        .control_fd = control_fd,
        .adopted = true,
        .adopting = true,
    };
    return w;
}

/// A refused connect means nobody listens: the worker is gone. Remove its
/// leftover file, unless it is young enough to be a worker mid-setup.
fn removeIfStale(path: [:0]const u8) void {
    var st: c.struct_stat = undefined;
    if (c.lstat(path.ptr, &st) != 0) return;
    const now_s: i64 = @divTrunc(@import("../util/clock.zig").wallMs(), 1000);
    const ts = if (@hasField(c.struct_stat, "st_mtim")) st.st_mtim else st.st_mtimespec;
    if (now_s - @as(i64, @intCast(ts.tv_sec)) < STALE_MIN_AGE_S) return;
    _ = c.unlink(path.ptr);
}

/// The worker's 'D' answer to an offer: fill in the record, or forget
/// the offer when the answer is unusable (the worker keeps running).
pub fn brokerOnAdoptRecord(self: *Daemon, w: *Worker, payload: []const u8) void {
    if (!w.adopting) return;
    w.landed(); // the answer came over the offered channel
    var parsed = std.json.parseFromSlice(WorkerAdopt, self.allocator, payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch {
        log.warn("adoption: unreadable record from worker {s}; left running unadopted", .{&w.origin_id});
        w.dead = true;
        return;
    };
    defer parsed.deinit();
    const rec = parsed.value;
    if (!std.mem.eql(u8, rec.origin_id, &w.origin_id) or rec.name.len == 0 or
        rec.name.len > dmod.MAX_SESSION_NAME or rec.wpid <= 0)
    {
        log.warn("adoption: worker {s} answered for another identity; left running unadopted", .{&w.origin_id});
        w.dead = true;
        return;
    }
    var name_buf: [dmod.MAX_SESSION_NAME]u8 = undefined;
    var name: []const u8 = rec.name;
    if (nameInUse(self, rec.name, w)) {
        // A session took the name while this worker was orphaned. The
        // broker is the rename authority: suffix the origin id and tell
        // the worker, exactly like a rename.
        const keep = @min(rec.name.len, dmod.MAX_SESSION_NAME - 9);
        name = std.fmt.bufPrint(&name_buf, "{s}-{s}", .{ rec.name[0..keep], w.origin_id[0..8] }) catch rec.name;
        var msg: [1 + dmod.MAX_SESSION_NAME]u8 = undefined;
        msg[0] = 'R';
        @memcpy(msg[1..][0..name.len], name);
        _ = w.tell(msg[0 .. 1 + name.len]);
    }
    w.renameTo(name) catch {
        w.dead = true;
        return;
    };
    const origin_name = self.allocator.dupe(u8, if (rec.origin_name.len > 0) rec.origin_name else rec.name) catch {
        w.dead = true;
        return;
    };
    self.allocator.free(w.origin_name);
    w.origin_name = origin_name;
    w.pid = rec.wpid;
    w.child_pid = rec.pid;
    w.app = rec.app;
    w.display = rec.display;
    w.ttl_secs = rec.ttl_secs;
    w.setOwned(&w.wl_display, rec.wl);
    w.setOwned(&w.pulse_server, rec.pa);
    w.setOwned(&w.runtime_dir, rec.rt);
    w.setOwned(&w.x_display, rec.x);
    w.setOwned(&w.xauthority, rec.xa);
    w.xwayland = rec.xwayland;
    w.gpu = rec.gpu;
    w.output_width = rec.output_width;
    w.output_height = rec.output_height;
    w.setOwned(&w.build, rec.build);
    w.setOrigin(rec.argv, rec.started_ms);
    w.limits = daemon_control.WorkerLimits.reported(rec.limits, rec.snapshot_max);
    w.adopting = false;
    w.ready = true;
    w.adoptable = true;
    log.info("adopted worker pid={d} session='{s}' (record v{d}, build {s}, proto {d}, snapshot v{d}, native state v{d}, panel rpc v{d})", .{
        w.pid,          w.name,                    rec.v,                     rec.build,
        w.limits.proto, w.limits.snapshot_version, w.limits.native_state_max, w.limits.panel_rpc,
    });
}

fn nameInUse(self: *Daemon, name: []const u8, except: *Worker) bool {
    for (self.workers.items) |other| {
        if (other == except or other.dead or other.adopting) continue;
        if (other.matchesName(name)) return true;
    }
    return false;
}

/// Why a handover must not happen now, or null. Workers are what a
/// handover keeps, so they only block it when they could not be adopted;
/// everything else the broker itself holds would be lost.
pub fn handoverBlocker(self: *Daemon, buf: []u8) ?[]const u8 {
    for (self.workers.items) |w| {
        if (w.dead) continue;
        if (w.adopting or !w.ready)
            return std.fmt.bufPrint(buf, "busy: session '{s}' is still starting", .{w.name}) catch "busy";
        if (!w.adoptable)
            return std.fmt.bufPrint(buf, "busy: session '{s}' cannot be handed over (its worker predates adoption)", .{w.name}) catch "busy";
    }
    var jobs: usize = 0;
    for (self.fs_jobs.items) |j| {
        if (j.state == .running or j.state == .paused) jobs += 1;
    }
    const transfers = self.uploads.items.len + self.downloads.items.len;
    if (jobs == 0 and transfers == 0 and self.debug_jobs.items.len == 0 and self.channels.items.len == 0) return null;
    return std.fmt.bufPrint(buf, "busy: {d} running job(s), {d} transfer(s), {d} debugger job(s), {d} open channel(s)", .{
        jobs, transfers, self.debug_jobs.items.len, self.channels.items.len,
    }) catch "busy";
}

const t = std.testing;
const testdaemon = @import("testdaemon.zig");
const pathz = @import("../util/pathz.zig");

test "an adoption record round-trips and tolerates old and new layouts" {
    const rec = WorkerAdopt{
        .wpid = 4242,
        .name = "work",
        .origin_name = "work",
        .origin_id = "0123456789abcdef0123456789abcdef",
        .build = "v1",
        .pid = 4243,
        .wl = "/run/wl",
        .display = true,
    };
    var aw: std.Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try std.json.Stringify.value(rec, .{}, &aw.writer);
    const back = try std.json.parseFromSlice(WorkerAdopt, t.allocator, aw.written(), .{ .ignore_unknown_fields = true });
    defer back.deinit();
    try t.expectEqual(@as(i32, 4242), back.value.wpid);
    try t.expectEqualStrings("work", back.value.name);
    try t.expect(back.value.display);
    // A newer worker's extra fields are ignored; an older one's missing
    // fields default.
    const future = try std.json.parseFromSlice(WorkerAdopt, t.allocator,
        \\{"v":9,"wpid":7,"name":"n","origin_id":"x","future":{"a":1}}
    , .{ .ignore_unknown_fields = true });
    defer future.deinit();
    try t.expectEqual(@as(u32, 9), future.value.v);
    try t.expectEqualStrings("", future.value.wl);
}

test "a broker adopts an orphaned worker over a fresh control channel" {
    const dir = pathz.TempDir.make("adopt") orelse return error.SkipZigTest;
    defer dir.remove();
    var sock_buf: [128]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sock_buf, "{s}/mux.sock", .{dir.path()});

    // The worker half, with a live "old broker" channel.
    var old_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&old_pair, 4096));
    const worker = try testdaemon.bare(.worker);
    defer worker.deinit();
    worker.control_fd = old_pair[1];
    worker.broker_sock = try t.allocator.dupe(u8, sock);
    workerListen(worker, "0123456789abcdef0123456789abcdef");
    try t.expect(worker.adopt_fd >= 0);

    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    broker.sock_path = try t.allocator.dupe(u8, sock);

    // The scan finds the listener and offers a channel; the worker still
    // has its old broker (and no session), so it refuses: the offered
    // channel reads EOF and the old one is untouched.
    brokerScan(broker);
    try t.expectEqual(@as(usize, 1), broker.workers.items.len);
    try t.expect(broker.workers.items[0].adopting);
    workerOnAdopt(worker);
    broker.workers.items[0].settleInTransit(nowMs());
    var buf: [256]u8 = undefined;
    var passed: c_int = -1;
    try t.expect(daemon_control.controlRecv(broker.workers.items[0].control_fd, &buf, &passed) <= 0);
    try t.expectEqual(old_pair[1], worker.control_fd);

    // The old broker dies: control EOF orphans an adoptable worker
    // instead of stopping it.
    _ = c.close(old_pair[0]);
    daemon_control.workerOnControl(worker);
    try t.expect(worker.running);
    try t.expectEqual(@as(c_int, -1), worker.control_fd);
}

test "a session of the per-user daemon on macOS, whose temporary folder has a long name, is adoptable" {
    if (!platform.is_macos) return error.SkipZigTest;
    const dir = pathz.TempDir.make("adopt-long") orelse return error.SkipZigTest;
    defer dir.remove();
    var real_buf: [4096]u8 = undefined;
    var z: [4096]u8 = undefined;
    const real = std.mem.span(c.realpath(try pathz.pathZ(&z, dir.path()), &real_buf) orelse return error.SkipZigTest);
    // As long as "/private/var/folders/<2>/<30>/T/sketerm/mux.sock" is.
    const want = 73;
    const leaf = "/mux.sock";
    try t.expect(real.len + 1 + leaf.len < want);
    var sock_buf: [want]u8 = @splat('s');
    @memcpy(sock_buf[0..real.len], real);
    sock_buf[real.len] = '/';
    @memcpy(sock_buf[want - leaf.len ..], leaf);
    try pathz.makeDirs(sock_buf[0 .. want - leaf.len], 0o700);

    const worker = try testdaemon.bare(.worker);
    defer worker.deinit();
    worker.broker_sock = try t.allocator.dupe(u8, &sock_buf);
    workerListen(worker, "0123456789abcdef0123456789abcdef");
    try t.expect(worker.adopt_fd >= 0);
    try t.expectEqual(@as(usize, 108), worker.adopt_path.?.len);
    // The next broker finds it by the long name and gets through to it.
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    broker.sock_path = try t.allocator.dupe(u8, &sock_buf);
    brokerScan(broker);
    try t.expectEqual(@as(usize, 1), broker.workers.items.len);
    workerOnAdopt(worker);
}

test "what a session was started with, and when, survives a change of broker" {
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&pair, daemon_control.WORKER_META_BUF));
    const worker = try daemon_control.initWorker(t.allocator, pair[1], "", "");
    defer worker.deinit();
    const s = try testdaemon.spawn(worker, .{ .name = "build", .argv = &.{ "/bin/sh", "-c", "read x" }, .local = true });
    try t.expect(s.started_ms > 0);

    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    const w = try newAdoptingWorker(broker, &s.origin_id, pair[0]);
    try broker.workers.append(t.allocator, w);
    try t.expect(sendAdoptRecord(worker));
    daemon_control.brokerOnWorkerControl(broker, w);
    try t.expect(w.ready);
    try t.expectEqual(s.started_ms, w.started_ms);
    try t.expectEqual(@as(usize, 3), w.argv.len);
    try t.expectEqualStrings("read x", w.argv[2]);

    // A worker built before them sends neither.
    w.adopting = true;
    var buf: [160]u8 = undefined;
    brokerOnAdoptRecord(broker, w, try std.fmt.bufPrint(&buf, "{{\"wpid\":4242,\"name\":\"build\",\"origin_id\":\"{s}\"}}", .{&s.origin_id}));
    try t.expect(!w.dead and !w.adopting);
    try t.expectEqual(@as(usize, 0), w.argv.len);
    try t.expectEqual(@as(i64, 0), w.started_ms);
}

test "a push that meets the closed broker does not keep the worker from the next one" {
    const dir = pathz.TempDir.make("adopt") orelse return error.SkipZigTest;
    defer dir.remove();
    var sock_buf: [128]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sock_buf, "{s}/mux.sock", .{dir.path()});
    const worker = try daemon_control.initWorker(t.allocator, -1, "", sock);
    defer worker.deinit();
    const s = try testdaemon.spawn(worker, .{ .name = "kept", .argv = &.{"/bin/cat"}, .local = true });
    workerListen(worker, &s.origin_id);
    try t.expect(worker.adopt_fd >= 0);
    // After the fork: a session's child holds what it inherits until it
    // has exec'd, and the old broker would not be gone until then.
    var old_pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&old_pair, daemon_control.WORKER_META_BUF));
    worker.control_fd = old_pair[1];
    try t.expect(!platform.controlPeerGone(old_pair[1]));

    // The old broker renames the session and dies; the worker, which has
    // read neither, tells it something first.
    try t.expect(daemon_control.controlSend(old_pair[0], "Rkept2", -1));
    _ = c.close(old_pair[0]);
    daemon_control.maybePushMeta(worker);
    try worker.tick(0);
    try t.expectEqualStrings("kept2", s.name);
    try worker.tick(0);
    try t.expectEqual(@as(c_int, -1), worker.control_fd);
    try t.expect(worker.running);

    // An offer that cannot be read is refused without a word.
    {
        var sp: [2]c_int = undefined;
        try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&sp, daemon_control.WORKER_META_BUF));
        defer _ = c.close(sp[0]);
        try t.expect(!deadOnArrival(sp[1]));
        _ = c.shutdown(sp[1], c.SHUT_RD);
        var knock = try @import("client.zig").Conn.connect(t.allocator, worker.adopt_path.?);
        defer knock.deinit();
        try t.expect(daemon_control.controlSend(knock.fd, &.{ 'B', OFFER_VERSION }, sp[1]));
        try worker.tick(0);
        _ = c.close(sp[1]);
        try t.expectEqual(@as(c_int, -1), worker.control_fd);
        var buf: [64]u8 = undefined;
        var passed: c_int = -1;
        try t.expect(daemon_control.controlRecv(sp[0], &buf, &passed) <= 0);
    }

    // The next broker gets it, and notices in turn when it is gone.
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    broker.sock_path = try t.allocator.dupe(u8, sock);
    brokerScan(broker);
    try worker.tick(0);
    const w = broker.workers.items[0];
    daemon_control.brokerOnWorkerControl(broker, w);
    try t.expect(w.ready);
    try t.expectEqualStrings("kept2", w.name);
    _ = c.close(worker.control_fd);
    worker.control_fd = -1;
    _ = daemon_control.controlSend(w.control_fd, "Rkept3", -1);
    for (0..8) |_| {
        if (broker.workers.items.len == 0) break;
        try broker.tick(0);
    }
    try t.expectEqual(@as(usize, 0), broker.workers.items.len);
}

test "a handover refuses while a worker could not be adopted" {
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    const w = try testdaemon.hosted(broker, "legacy", -1);
    for ([_]struct { ready: bool, adoptable: bool, blocked: bool }{
        .{ .ready = true, .adoptable = false, .blocked = true },
        .{ .ready = true, .adoptable = true, .blocked = false },
        .{ .ready = false, .adoptable = true, .blocked = true },
    }) |case| {
        w.ready = case.ready;
        w.adoptable = case.adoptable;
        var buf: [192]u8 = undefined;
        try t.expectEqual(case.blocked, handoverBlocker(broker, &buf) != null);
    }
}

/// Adopts `w` from `record`, attaches a GUI client through the broker and
/// returns the `PassedClient` the worker end of the control pair receives.
fn testHandoffAfterAdopt(broker: *Daemon, w: *Worker, worker_end: c_int, record: []const u8, attach: []const u8) !daemon_control.PassedClient {
    w.adopting = true;
    w.ready = false;
    brokerOnAdoptRecord(broker, w, record);
    try t.expect(w.ready);
    var conn: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.socketpairCloexec(&conn));
    defer _ = c.close(conn[1]);
    const cl = try testdaemon.client(broker, 1);
    cl.fd = conn[0];
    cl.native_state_max = wire.NATIVE_STATE_VERSION;
    cl.panel_rpc_support = wire.PANEL_RPC_VERSION;
    broker.handleAttach(cl, attach);
    if (!cl.dead) return error.AttachNotHandedOff;
    var buf: [256]u8 = undefined;
    var passed: c_int = -1;
    const n = daemon_control.controlRecv(worker_end, &buf, &passed);
    try t.expect(n > 1 and buf[0] == 'A');
    if (passed >= 0) _ = c.close(passed);
    return daemon_control.PassedClient.decode(buf[1..@intCast(n)]);
}

test "a broker caps every negotiated version it hands an adopted worker to what that worker serves" {
    const broker = try testdaemon.bare(.broker);
    defer broker.deinit();
    var pair: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), platform.controlSocketpair(&pair, 4096));
    defer _ = c.close(pair[1]);
    const w = try testdaemon.hosted(broker, "10000000000000000000000000000001", pair[0]);
    w.adopted = true;
    const gui = "{\"name\":\"Mail\",\"kind\":\"gui\",\"panel_rpc\":2}";
    const oldest = daemon_control.WorkerLimits.oldest;

    // A record from before any limits (e991f1b0..2a35649f): every field
    // falls back to adoption's origin; such a worker rejects snapshot v14.
    var got = try testHandoffAfterAdopt(broker, w, pair[1],
        \\{"v":1,"wpid":4242,"name":"Mail","origin_id":"10000000000000000000000000000001","build":"8bc57f22"}
    , gui);
    try t.expectEqual(oldest, w.limits);
    try t.expectEqual(oldest.proto, got.proto);
    try t.expectEqual(oldest.snapshot_version, got.snapshot_version);
    try t.expectEqual(oldest.native_state_max, got.native_state_max);
    try t.expectEqual(oldest.panel_rpc, got.panel_rpc);

    // A 2a35649f worker's flat key still counts.
    got = try testHandoffAfterAdopt(broker, w, pair[1],
        \\{"v":1,"wpid":4242,"name":"Mail","origin_id":"10000000000000000000000000000001","snapshot_max":12}
    , gui);
    try t.expectEqual(@as(u8, 12), got.snapshot_version);
    try t.expectEqual(oldest.native_state_max, got.native_state_max);

    // Reported limits below this build cap each field on their own.
    got = try testHandoffAfterAdopt(broker, w, pair[1],
        \\{"v":1,"wpid":4242,"name":"Mail","origin_id":"10000000000000000000000000000001","snapshot_max":13,
        \\ "limits":{"proto":5,"native_state_max":7,"snapshot_version":9,"panel_rpc":1,"future_version":3}}
    , "{\"name\":\"Mail\",\"kind\":\"gui\",\"panel_rpc\":2,\"identity_first\":true}");
    try t.expectEqual(@as(u32, 5), got.proto);
    try t.expectEqual(@as(u8, 7), got.native_state_max);
    try t.expectEqual(@as(u8, 9), got.snapshot_version);
    try t.expectEqual(@as(u8, 1), got.panel_rpc);
    try t.expect(got.identity_first);

    // A panel-only requester is refused rather than downgraded.
    try t.expectError(error.AttachNotHandedOff, testHandoffAfterAdopt(broker, w, pair[1],
        \\{"v":1,"wpid":4242,"name":"Mail","origin_id":"10000000000000000000000000000001","limits":{"panel_rpc":1}}
    , "{\"name\":\"Mail\",\"panel_only\":true,\"panel_rpc\":2}"));

    // Limits above this build (a newer worker) are capped to this build.
    got = try testHandoffAfterAdopt(broker, w, pair[1],
        \\{"v":1,"wpid":4242,"name":"Mail","origin_id":"10000000000000000000000000000001",
        \\ "limits":{"proto":200,"native_state_max":200,"snapshot_version":200,"panel_rpc":200}}
    , gui);
    try t.expectEqual(daemon_control.WorkerLimits.this_build, w.limits);
    try t.expectEqual(@as(u32, wire.PROTO_VERSION), got.proto);
    try t.expectEqual(@as(u8, snapshot.SNAPSHOT_VERSION), got.snapshot_version);
    try t.expectEqual(wire.NATIVE_STATE_VERSION, got.native_state_max);
    try t.expectEqual(wire.PANEL_RPC_VERSION, got.panel_rpc);
}

test "a record without limits reads as e991f1b0's, and reported limits never exceed this build" {
    const L = daemon_control.WorkerLimits;
    try t.expectEqual(L{ .proto = 6, .native_state_max = 11, .snapshot_version = 11, .panel_rpc = 2 }, L.reported(null, 0));
    var flat = L.oldest;
    flat.snapshot_version = 12;
    try t.expectEqual(flat, L.reported(null, 12));
    try t.expectEqual(L.this_build, L.reported(.{ .proto = 99, .native_state_max = 99, .snapshot_version = 99, .panel_rpc = 99 }, 0));
    // A flat key past this build is capped too.
    try t.expectEqual(@as(u8, snapshot.SNAPSHOT_VERSION), L.reported(null, 255).snapshot_version);
}
