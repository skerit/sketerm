//! Stage of smoke-mux: client input outrunning a child that is not
//! reading its PTY.
//!
//! The slave's input queue holds a few KiB and the kernel's flip buffers
//! about 64 KiB more; everything a client sends past that while the
//! child is busy must be held by the daemon and delivered IN ORDER once
//! the child reads again. The regression this guards: the daemon-side
//! `Pty.queueBytes` used to spin for about a second on a full queue and
//! then silently drop the rest of the frame, so a large paste or a
//! `sketerm mux send` into a slow child was truncated with no message.
//!
//! Oracle: the child reads nothing until all is sent, then runs `md5sum`
//! over its tty until EOF. We send 512 KiB of lines followed by ^D and
//! compare the hash it prints against the one computed here — a missing,
//! reordered or duplicated byte changes the digest.
//!
//! `runUnderFlood` is the opposite pressure: one keystroke typed while
//! the child floods its terminal and the client reads slowly must still
//! reach the child promptly.

const std = @import("std");
const c = @import("c.zig").c;
const clock = @import("util/clock.zig");
const muxrig = @import("smoke/muxrig.zig");

const RIG = "smoke input-backlog stage";
const Viewer = muxrig.Viewer(RIG);

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print(RIG ++ ": FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

/// Total bytes sent while the child sleeps. Well past the kernel's
/// buffering (about 68 KiB) and well under `WRITE_QUEUE_CAP` (1 MiB).
pub const PAYLOAD_BYTES: usize = 512 * 1024;
const LINE_LEN: usize = 64;
/// One `.input` frame per chunk; several frames so the daemon's
/// per-frame path is exercised with a non-empty queue already pending.
const FRAME_BYTES: usize = 128 * 1024;

/// Deterministic printable payload: 64-byte lines (canonical mode caps a
/// single line at 4095 bytes; complete lines then throttle the master
/// write, which is exactly the backpressure under test). No control
/// bytes, so ISIG/IXON cannot reinterpret anything.
pub fn fillPayload(buf: []u8) void {
    for (buf, 0..) |*b, i| {
        if (i % LINE_LEN == LINE_LEN - 1) {
            b.* = '\n';
        } else {
            const line = i / LINE_LEN;
            b.* = 'a' + @as(u8, @intCast((i * 7 + line) % 26));
        }
    }
}

/// A client that follows session `name`, which runs `script`.
fn start(allocator: std.mem.Allocator, sock_path: []const u8, name: []const u8, script: []const u8) *Viewer {
    muxrig.once(RIG, allocator, sock_path, .spawn, .{
        .name = name,
        .argv = [_][]const u8{ "/bin/sh", "-c", script },
        .rows = @as(u16, 10),
        .cols = @as(u16, 80),
    }, .ok, "spawn");
    return Viewer.attach(allocator, sock_path, name);
}

fn end(v: *Viewer, name: []const u8) void {
    v.conn.sendJson(.kill, .{ .name = name }) catch fail("kill");
    (v.conn.recvExpect(&.{ .ok, .gone }) catch fail("kill ok")).deinit(v.allocator);
}

pub fn run(allocator: std.mem.Allocator, sock_path: []const u8) void {
    // Echo off so the payload does not scroll through the screen (and
    // the daemon's output path is not what we are measuring); canonical
    // mode stays on so the trailing ^D is an EOF for md5sum. Held open
    // after DONE: a session that already exited answers the kill with
    // `.err`, which read as a failed stage.
    var go_buf: [128]u8 = undefined;
    const go = std.fmt.bufPrintSentinel(&go_buf, "{s}/go-read", .{std.fs.path.dirname(sock_path).?}, 0) catch fail("socket path too long");
    const script = std.fmt.allocPrint(allocator, "stty -echo; echo READY; while [ ! -e '{s}' ]; do sleep 0.02; done; md5sum; echo DONE; sleep 30", .{go}) catch fail("oom");
    defer allocator.free(script);
    const v = start(allocator, sock_path, "inbacklog", script);
    defer v.deinit();
    v.awaitText("READY", 10_000, "child never reported READY");

    const payload = allocator.alloc(u8, PAYLOAD_BYTES) catch fail("oom");
    defer allocator.free(payload);
    fillPayload(payload);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(payload, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);

    // The child reads nothing until all is sent: every byte past the
    // kernel's buffering has to be held by the daemon.
    var frames = std.mem.window(u8, payload, FRAME_BYTES, FRAME_BYTES);
    while (frames.next()) |part| v.input(part);
    v.input("\x04");
    // The worker has all of it once it answers what was asked after it.
    muxrig.list(struct {}, RIG, &v.conn).deinit();
    _ = c.close(c.open(go.ptr, c.O_WRONLY | c.O_CREAT, @as(c.mode_t, 0o600)));
    v.awaitText("DONE", 30_000, "md5sum never finished: the daemon lost the EOF or bytes before it (truncated input)");
    if ((v.mirror.count(&hex) catch fail("extract")) == 0) {
        const txt = v.mirror.text() catch fail("extract");
        std.debug.print("expected md5 {s}\nscreen:\n{s}\n", .{ &hex, txt });
        fail("md5 mismatch: client input was truncated or reordered on its way to the child");
    }
    end(v, "inbacklog");
    std.debug.print("smoke input-backlog stage: {d} KiB queued past a sleeping child arrived intact\n", .{PAYLOAD_BYTES / 1024});
}

/// Upper bound for one keystroke to reach a child whose terminal is
/// flooding. Generous for a loaded box; starved input never arrives.
const FLOOD_INPUT_DEADLINE_MS: i64 = 5_000;

/// Input typed while the child floods its terminal and the client reads
/// slowly (a busy GUI) must still reach the child promptly: the flood only
/// stops once the child has read one byte, so starved input fails here.
pub fn runUnderFlood(allocator: std.mem.Allocator, sock_path: []const u8) void {
    const v = start(allocator, sock_path, "inflood", "stty -echo -icanon min 1; yes FLOODING-THE-TERMINAL & head -c 1 >/dev/null; kill $!; wait; echo; echo GOT-INPUT; sleep 30");
    defer v.deinit();
    v.awaitText("FLOODING-THE-TERMINAL", 10_000, "flood: the child never started flooding");

    // Let the flood build a backlog while this client reads slowly.
    const flood_until = clock.nowMs() + 1_000;
    while (clock.nowMs() < flood_until) {
        const f = v.conn.recvFrameFor(100) catch |err| switch (err) {
            error.Timeout => continue,
            else => fail("flood: stream read"),
        };
        f.deinit(allocator);
        _ = c.usleep(2_000);
    }
    v.input("x");
    const sent_at = clock.nowMs();
    v.awaitText("GOT-INPUT", FLOOD_INPUT_DEADLINE_MS, "flood: a keystroke sent while the child flooded its terminal never reached it (input starved by output)");
    const took = clock.nowMs() - sent_at;
    end(v, "inflood");
    std.debug.print("smoke input-backlog stage: a keystroke reached a flooding child in {d} ms\n", .{took});
}
