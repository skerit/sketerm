//! PTY spawn / read / write, for the daemon's sessions (the GUI owns
//! no PTY).
//!
//! `spawn` opens a pseudo-tty pair and forks. Child sets up a
//! controlling terminal, dup2's the slave over fds 0/1/2, and
//! execvp's the requested program. Parent keeps the master fd and
//! the child pid.
//!
//! See `docs/lifecycle.md` for the full sequence and invariants.

const std = @import("std");
const c = @import("c.zig").c;
const unsetEnv = @import("util/env.zig").unset;
const platform = @import("util/platform.zig");
const version = @import("version.zig");

pub const SpawnError = error{
    OpenPty,
    Fork,
    ArgvTooLong,
};

pub const SpawnOpts = struct {
    /// Null-terminated argv. argv[0] is the binary to exec unless `exec_path` is set.
    argv: []const [*:0]const u8,
    /// File to exec when argv[0] is only the name the child should carry. null = argv[0].
    exec_path: ?[*:0]const u8 = null,
    /// Working directory for the child. null = inherit.
    cwd: ?[]const u8 = null,
    rows: u16 = 24,
    cols: u16 = 80,
    /// `TERM` env value the child should see. xterm-256color is the
    /// safe default — it advertises 256 colours but no sixel.
    term: [*:0]const u8 = "xterm-256color",
    /// `COLORTERM` env value. "truecolor" makes apps emit 24-bit SGR.
    color_term: [*:0]const u8 = "truecolor",
    /// Spawn as a login shell — argv[0] in the child gets a leading
    /// `-` per Unix convention so /etc/profile etc. are sourced.
    login_shell: bool = false,
    /// Remote-control identity exported into the child env
    /// (SKETERM_PANE_ID / SKETERM_SOCKET). 0 / null = not exported.
    pane_id: u32 = 0,
    socket_path: ?[*:0]const u8 = null,
    /// Stable session name exported as SKETERM_SESSION — the daemon owns
    /// it and it lives as long as the shell, so unlike the GUI pane id it
    /// never goes stale across a GUI restart/reattach. This is what
    /// `sketerm cli --pane self` / `sketerm mux` resolve "my pane" by.
    session_name: ?[*:0]const u8 = null,
    /// Lifetime-unique immutable daemon session identity used by panel
    /// persistence. Old daemons omit it; callers then use the disjoint legacy
    /// origin store rather than guessing from the reusable session name.
    session_origin_id: ?[*:0]const u8 = null,
    /// Exact externally connectable owning mux socket, which in broker mode
    /// is the broker listener rather than the worker's private control socket.
    mux_socket_path: ?[*:0]const u8 = null,
    /// Auto shell-integration (OSC 7/133 marks without rc edits).
    /// null = off / unsupported shell.
    shell_integration: ?ShellIntegration = null,
    /// WAYLAND_DISPLAY for the child (absolute socket path). Used by
    /// the mux daemon's native app pipe, where the daemon itself is
    /// the session's Wayland display.
    wayland_display: ?[*:0]const u8 = null,
    /// PULSE_SERVER for the child ("unix:<absolute path>"): the mux
    /// daemon is the session's PulseAudio server too (remote audio).
    pulse_server: ?[*:0]const u8 = null,
    /// Unset PULSE_SERVER when `pulse_server` is null. A daemon
    /// started from inside a sketerm session inherits that session's
    /// PULSE_SERVER; without this a hub-less child (audio disabled)
    /// points at another session's — possibly dead — sink socket.
    clear_pulse_server: bool = false,
    /// Private XDG_RUNTIME_DIR for an isolated app session (`sketerm
    /// app -i`). When set, the child's XDG_RUNTIME_DIR is pointed here
    /// and DBUS_SESSION_BUS_ADDRESS is cleared, so single-instance apps
    /// (pcmanfm's libfm socket, GApplication bus name) can't coalesce
    /// into an instance bound to another client's display. Absolute path.
    runtime_dir: ?[*:0]const u8 = null,
    /// Private session-bus address ("unix:path=...") for forwarded app
    /// sessions: the daemon reads the app's AT-SPI tree from this bus.
    /// Sets DBUS_SESSION_BUS_ADDRESS + the toolkit a11y-enable vars.
    a11y_bus_addr: ?[*:0]const u8 = null,
    /// Per-session GPU opt-in (`sketerm app --gpu`): skip the
    /// LIBGL_ALWAYS_SOFTWARE force so Mesa renders on the real GPU and
    /// presents linear dmabufs (the session's compositor announces
    /// linux-dmabuf when this is set).
    gpu: bool = false,
    /// Extra child environment as NUL-terminated "KEY=VALUE" strings,
    /// applied last (wins over the defaults above).
    env: []const [*:0]const u8 = &.{},
    /// Let a sibling debugger attach to the child (Yama relaxation, see
    /// `platform.allowAnyPtracer`). Set for headless-automation app
    /// sessions so the daemon can take a backtrace of a hung app;
    /// interactive terminal sessions leave it false.
    debuggable: bool = false,
};

pub const ShellIntegration = struct {
    pub const Kind = enum { zsh, fish, bash };
    kind: Kind,
    /// Absolute path of the per-shell integration script.
    script: [*:0]const u8,
    /// zsh: the ZDOTDIR shim dir; fish: the XDG_DATA_DIRS shim dir;
    /// bash: the rcfile FILE injected as `--rcfile` (bash has no env
    /// override for its interactive startup file).
    shim_dir: [*:0]const u8,
};

/// Cap on queued bytes per Pty before we start dropping. Hit only
/// when the child is hung (not draining the slave) and the user
/// keeps typing / pasting / broadcasting. 1 MiB ≈ 30 minutes of
/// typing at 60 wpm; in practice the queue empties within ms.
pub const WRITE_QUEUE_CAP: usize = 1024 * 1024;

pub const Pty = struct {
    master_fd: c_int,
    child_pid: c.pid_t,
    /// Bytes that wouldn't fit a non-blocking `write` because the
    /// slave's input queue (TIOCINQ, typically 4 KiB, plus ~64 KiB of
    /// kernel flip buffers) was full. Held in user-space and drained
    /// by `flushQueue` when the owner's poll loop sees the master
    /// writable (the daemon ORs POLLOUT in while `queuedBytes` > 0).
    /// Uses `std.heap.c_allocator`, independent of any caller's.
    write_queue: std.ArrayList(u8) = .empty,
    /// Bytes refused by a write or `WRITE_QUEUE_CAP` since the queue last ran
    /// empty. The owner reports the first refusal of an episode
    /// (`WriteResult.first_drop`) and the total when the queue drains
    /// (`flushQueue` returns it in `.drained`), so a hung child costs
    /// two log lines rather than one per keystroke — and never silence.
    dropped_since_full: usize = 0,

    pub const WriteResult = struct {
        /// Bytes the kernel accepted during this call.
        delivered: usize,
        /// Bytes parked in `write_queue` by this call.
        queued: usize,
        /// Bytes refused by a write, allocation failure, or `WRITE_QUEUE_CAP`.
        dropped: usize,
        /// `dropped > 0` and nothing had been dropped since the queue
        /// last drained: the caller's cue to log the refusal.
        first_drop: bool,
        failure: ?std.posix.E = null,
    };

    pub const Flush = union(enum) {
        /// Queue empty; payload = bytes dropped while it was full.
        drained: usize,
        /// Kernel took some or none; wait for the next POLLOUT.
        blocked,
        /// Write failed (EIO/EBADF...); queue discarded. Payload =
        /// bytes thrown away, drops included.
        failed: usize,
    };

    pub fn spawn(opts: SpawnOpts) SpawnError!Pty {
        var master: c_int = undefined;
        var slave: c_int = undefined;
        var winsz = c.struct_winsize{
            .ws_row = opts.rows,
            .ws_col = opts.cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

        if (c.openpty(&master, &slave, null, null, &winsz) != 0) return error.OpenPty;

        // FD_CLOEXEC on master.
        const flags = c.fcntl(master, c.F_GETFD, @as(c_int, 0));
        if (flags >= 0) _ = c.fcntl(master, c.F_SETFD, flags | c.FD_CLOEXEC);

        // O_NONBLOCK on master so `writeAll` never parks the GLib
        // main thread. A hung child (one that has stopped reading
        // its slave) used to block the whole UI for the duration of
        // every keystroke broadcast / motion-mode mouse event. Now
        // EAGAIN bounces back into our user-space queue and a GLib
        // POLLOUT watch drains it asynchronously.
        const file_flags = c.fcntl(master, c.F_GETFL, @as(c_int, 0));
        if (file_flags >= 0) _ = c.fcntl(master, c.F_SETFL, file_flags | c.O_NONBLOCK);

        if (opts.argv.len == 0 or opts.argv.len + 1 > 64) {
            _ = c.close(master);
            _ = c.close(slave);
            return error.ArgvTooLong;
        }

        const pid = c.fork();
        if (pid < 0) {
            _ = c.close(master);
            _ = c.close(slave);
            return error.Fork;
        }

        if (pid == 0) {
            childExec(slave, master, &opts);
            // childExec doesn't return.
        }

        // Parent.
        _ = c.close(slave);
        return .{
            .master_fd = master,
            .child_pid = pid,
        };
    }

    fn childExec(slave: c_int, master: c_int, opts: *const SpawnOpts) noreturn {
        _ = c.setsid();
        _ = c.ioctl(slave, c.TIOCSCTTY, @as(c_int, 0));
        _ = c.dup2(slave, 0);
        _ = c.dup2(slave, 1);
        _ = c.dup2(slave, 2);
        if (slave > 2) _ = c.close(slave);
        _ = c.close(master);

        // Yama relaxation BEFORE exec — it survives execve, and after
        // exec we no longer run.
        if (opts.debuggable) platform.allowAnyPtracer();

        platform.defaultSignals();
        // Reset signal mask (parent may have blocked SIGCHLD around fork).
        var empty_mask: c.sigset_t = undefined;
        _ = c.sigemptyset(&empty_mask);
        _ = c.sigprocmask(c.SIG_SETMASK, &empty_mask, null);

        // Set sketerm-specific env vars (overwrites if present).
        _ = c.setenv("TERM", opts.term, 1);
        _ = c.setenv("COLORTERM", opts.color_term, 1);
        _ = c.setenv("TERM_PROGRAM", "sketerm", 1);
        _ = c.setenv("TERM_PROGRAM_VERSION", version.string, 1);
        // Image-protocol detection hints. Most tools (yazi, lf, btop,
        // chafa, viu) look at $KITTY_WINDOW_ID for kitty graphics
        // capability and trust it without further interrogation. We
        // *do* support kitty graphics, so it's accurate. Sixel users
        // get DA1's `;4;` advertisement plus the `xterm-256color`
        // terminfo `Sixel` flag (when set via `term = ` in config).
        _ = c.setenv("KITTY_WINDOW_ID", "1", 1);
        // Remote control: lets `sketerm cli` inside the terminal find
        // the socket and self-address its own pane. "Not exported" must
        // mean ABSENT, not inherited: the daemon itself is often started
        // from inside a pane (an MCP server's private daemon, an
        // autostart from a shell), and a child that inherits THAT pane's
        // identity makes `sketerm mux attach` in a headless terminal take
        // over the user's live pane.
        if (opts.pane_id != 0) {
            var id_buf: [16]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&id_buf, "{d}", .{opts.pane_id}, 0)) |s| {
                _ = c.setenv("SKETERM_PANE_ID", s.ptr, 1);
            } else |_| {}
        } else {
            _ = unsetEnv("SKETERM_PANE_ID");
        }
        if (opts.session_name) |sn| _ = c.setenv("SKETERM_SESSION", sn, 1) else _ = unsetEnv("SKETERM_SESSION");
        if (opts.session_origin_id) |id| _ = c.setenv("SKETERM_SESSION_ORIGIN_ID", id, 1) else _ = unsetEnv("SKETERM_SESSION_ORIGIN_ID");
        if (opts.mux_socket_path) |sp| _ = c.setenv("SKETERM_MUX_SOCKET", sp, 1) else _ = unsetEnv("SKETERM_MUX_SOCKET");
        if (opts.socket_path) |sp| _ = c.setenv("SKETERM_SOCKET", sp, 1) else _ = unsetEnv("SKETERM_SOCKET");
        if (opts.wayland_display) |wd| {
            _ = c.setenv("WAYLAND_DISPLAY", wd, 1);
            // Software GL by default: without a GPU device the EGL
            // probe can crash GL apps at startup, and llvmpipe renders
            // into shm, exactly what the pixel pipeline ships. The
            // compositor DOES speak linux-dmabuf: LINEAR buffers use
            // CPU mmap, modifiers use runtime EGL/GLES readback.
            // opts.gpu (per session) or
            // SKETERM_MUX_DMABUF=1 (daemon-wide) drops this force so
            // Mesa renders on the real GPU and presents dmabufs.
            // SKETERM_MUX_NO_SOFTGL=1 also opts out; an
            // explicit user value is respected.
            // A daemon started from a pane carries that pane's value.
            if (opts.gpu)
                _ = unsetEnv("LIBGL_ALWAYS_SOFTWARE")
            else if (c.getenv("SKETERM_MUX_NO_SOFTGL") == null and
                c.getenv("SKETERM_MUX_DMABUF") == null)
                _ = c.setenv("LIBGL_ALWAYS_SOFTWARE", "1", 0);
        }
        if (opts.pulse_server) |ps| {
            _ = c.setenv("PULSE_SERVER", ps, 1);
        } else if (opts.clear_pulse_server) {
            _ = unsetEnv("PULSE_SERVER");
        }
        // Isolated app session: give the child a private runtime dir
        // and drop the inherited session bus. Both are how
        // single-instance apps find a peer for the same user — cutting
        // them keeps a second `sketerm app` invocation from handing its
        // window to an instance already rendering on another client.
        if (opts.runtime_dir) |rd| {
            _ = c.setenv("XDG_RUNTIME_DIR", rd, 1);
            _ = unsetEnv("DBUS_SESSION_BUS_ADDRESS");
        }
        // Private a11y session bus: the daemon spawned a dbus-daemon
        // for this app and reads its AT-SPI tree there. Point the app
        // at it and force toolkit accessibility on (GTK/Qt only
        // publish when it's enabled). Applied AFTER runtime_dir so it
        // wins over the DBUS unset above.
        if (opts.a11y_bus_addr) |addr| {
            _ = c.setenv("DBUS_SESSION_BUS_ADDRESS", addr, 1);
            // GTK4 takes GTK_A11Y=atspi|test|none (NOT "1", a GTK3-ism).
            _ = c.setenv("GTK_A11Y", "atspi", 1);
            _ = c.setenv("QT_ACCESSIBILITY", "1", 1);
            _ = c.setenv("QT_LINUX_ACCESSIBILITY_ALWAYS_ON", "1", 1);
            // dbus-broker silently reuses the HOST a11y bus, breaking
            // per-session isolation; force the reference dbus-daemon.
            _ = c.setenv("ATSPI_DBUS_IMPLEMENTATION", "dbus-daemon", 1);
        }

        // Auto shell-integration: hand the script path to the shim
        // and arrange the shell to read the shim first. zsh reads
        // startup files from $ZDOTDIR; fish auto-sources
        // vendor_conf.d snippets from $XDG_DATA_DIRS entries. The
        // shims restore both variables, so nothing leaks to children.
        if (opts.shell_integration) |si| {
            _ = c.setenv("SKETERM_SHELL_INTEGRATION", si.script, 1);
            switch (si.kind) {
                .zsh => {
                    if (c.getenv("ZDOTDIR")) |orig| {
                        _ = c.setenv("SKETERM_ORIG_ZDOTDIR", orig, 1);
                    }
                    _ = c.setenv("ZDOTDIR", si.shim_dir, 1);
                },
                .fish => {
                    var buf: [4096]u8 = undefined;
                    const cur = c.getenv("XDG_DATA_DIRS");
                    const cur_s: []const u8 = if (cur) |p| std.mem.span(@as([*:0]const u8, @ptrCast(p))) else "/usr/local/share:/usr/share";
                    if (std.fmt.bufPrintSentinel(&buf, "{s}:{s}", .{ std.mem.span(si.shim_dir), cur_s }, 0)) |joined| {
                        _ = c.setenv("XDG_DATA_DIRS", joined.ptr, 1);
                    } else |_| {}
                },
                // bash has no env override for its interactive rc
                // file — injected via `--rcfile` on the argv below.
                .bash => {},
            }
        }

        // Caller-supplied env last, so `launch_app env:{...}` can
        // override anything set above. putenv is exec-safe here (the
        // strings outlive us; exec copies the environment).
        for (opts.env) |kv| _ = c.putenv(@constCast(kv));

        // chdir if requested. Skip rather than truncate: a path that
        // doesn't fit (with its NUL terminator) would chdir to the
        // WRONG directory, so spawn in the inherited cwd instead.
        if (opts.cwd) |cwd| {
            var buf: [4096]u8 = undefined;
            if (cwd.len < buf.len) {
                @memcpy(buf[0..cwd.len], cwd);
                buf[cwd.len] = 0;
                _ = c.chdir(@ptrCast(&buf));
            }
        }

        // Build argv on the stack. login_shell mode: replace argv[0]
        // with `-<basename>` so the child sees itself as a login shell
        // and sources /etc/profile + ~/.profile (Unix convention).
        var argv_buf: [64]?[*:0]u8 = undefined;
        var login_buf: [128:0]u8 = undefined;
        for (opts.argv, 0..) |arg, i| argv_buf[i] = @constCast(arg);
        var argv_len = opts.argv.len;
        // bash integration: inject `--rcfile <shim>` — but only for a
        // BARE shell spawn (extra argv means a script/-c invocation,
        // where trailing options would become the script's arguments).
        // Login bash never reads an rcfile, so this stays inert there.
        if (opts.shell_integration) |si| {
            if (si.kind == .bash and argv_len == 1) {
                argv_buf[argv_len] = @constCast("--rcfile");
                argv_buf[argv_len + 1] = @constCast(si.shim_dir);
                argv_len += 2;
            }
        }
        argv_buf[argv_len] = null;
        if (opts.login_shell and opts.argv.len > 0) {
            const argv0_slice = std.mem.span(opts.argv[0]);
            // Find basename of the executable path.
            const slash = std.mem.lastIndexOfScalar(u8, argv0_slice, '/');
            const base = if (slash) |s| argv0_slice[s + 1 ..] else argv0_slice;
            login_buf[0] = '-';
            const n = @min(base.len, login_buf.len - 1);
            @memcpy(login_buf[1 .. 1 + n], base[0..n]);
            login_buf[1 + n] = 0;
            argv_buf[0] = @ptrCast(&login_buf);
        }

        _ = c.execvp(opts.exec_path orelse opts.argv[0], @ptrCast(&argv_buf));
        // execvp returned → failure.
        const msg = "sketerm: execvp failed\n";
        _ = c.write(2, msg.ptr, msg.len);
        c._exit(127);
    }

    pub fn setSize(self: Pty, rows: u16, cols: u16) void {
        var ws = c.struct_winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };
        _ = c.ioctl(self.master_fd, c.TIOCSWINSZ, &ws);
    }

    /// Decode a raw `waitpid` status into the WEXITSTATUS-style code
    /// (or -signo for fatal signals). Same convention the wire uses for
    /// a session's exit status — keep the two in lockstep.
    pub fn decodeStatus(status: c_int) i32 {
        if ((status & 0x7F) == 0) return @intCast((status >> 8) & 0xFF); // WIFEXITED
        return -@as(i32, @intCast(status & 0x7F)); // WIFSIGNALED → -signo
    }

    /// Non-blocking reap of an already-exited child. Returns the
    /// decoded exit status, or null if the child isn't reapable yet
    /// (still running, no such pid, or a remote pty with child_pid<=0,
    /// where waitpid(-1) would reap arbitrary children — never do
    /// that). Idempotent enough for the EOF path: once the kernel has
    /// reaped, a second call just returns null.
    pub fn reap(self: *Pty) ?i32 {
        if (self.child_pid <= 0) return null;
        var status: c_int = 0;
        const r = c.waitpid(self.child_pid, &status, c.WNOHANG);
        if (r != self.child_pid) return null;
        // Mark reaped so a later closeAndReap can't waitpid/signal the
        // (now potentially recycled) pid. Today the two calls share one
        // fork-free poll iteration, but make the invariant explicit.
        self.child_pid = -1;
        return decodeStatus(status);
    }

    /// Signal the child's whole process group, falling back to the bare
    /// child when the group is gone. The child called `setsid`, so its
    /// pgid equals its pid and every descendant that did not create its
    /// own group is caught — signalling only `child_pid` left a wrapper
    /// script's real payload (and any forked worker) running forever.
    fn signalTree(self: *Pty, sig: c_int) void {
        if (self.child_pid <= 0) return;
        if (c.kill(-self.child_pid, sig) < 0) _ = c.kill(self.child_pid, sig);
    }

    /// Close master and reap child. Closing the master delivers SIGHUP
    /// to the child via the kernel; most shells exit immediately. If
    /// the child ignores SIGHUP we escalate to TERM, then KILL — both
    /// aimed at the whole process GROUP, so descendants die with it.
    /// Returns the decoded exit status (WEXITSTATUS / -signo), or null
    /// if the child could not be reaped (already gone, ECHILD, …).
    pub fn closeAndReap(self: *Pty) ?i32 {
        self.releaseWriteResources();
        _ = c.close(self.master_fd);
        // No child to reap: a remote pty (child_pid == -1) or one already
        // reaped via reap(). Bail BEFORE waitpid — waitpid(-1) would reap
        // an arbitrary unrelated child (e.g. another mux session's).
        if (self.child_pid <= 0) return null;
        var status: c_int = 0;
        // Phase 1: poll for natural exit (~300 ms total).
        var i: u32 = 0;
        while (i < 30) : (i += 1) {
            const r = c.waitpid(self.child_pid, &status, c.WNOHANG);
            if (r == self.child_pid) return decodeStatus(status);
            if (r < 0) {
                // EINTR — try again. Other errors (ECHILD = no such
                // child, EINVAL etc.) mean we can't reap; bail.
                if (std.posix.errno(r) == .INTR) continue;
                return null;
            }
            _ = c.usleep(10 * 1000);
        }
        // Phase 2: SIGTERM, poll briefly.
        self.signalTree(c.SIGTERM);
        i = 0;
        while (i < 20) : (i += 1) {
            const r = c.waitpid(self.child_pid, &status, c.WNOHANG);
            if (r == self.child_pid) return decodeStatus(status);
            if (r < 0) {
                if (std.posix.errno(r) == .INTR) continue;
                return null;
            }
            _ = c.usleep(10 * 1000);
        }
        // Phase 3: SIGKILL, blocking wait. Loop on EINTR.
        self.signalTree(c.SIGKILL);
        while (true) {
            const r = c.waitpid(self.child_pid, &status, 0);
            if (r == self.child_pid) {
                // The group outlives its dead leader while any member
                // remains (an orphaned process group) — one last sweep
                // so a forked worker cannot survive the session.
                _ = c.kill(-self.child_pid, c.SIGKILL);
                return decodeStatus(status);
            }
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            return null;
        }
    }

    /// Free queued bytes. Idempotent, so a close after a failed
    /// spawn cannot trip on the queue.
    fn releaseWriteResources(self: *Pty) void {
        self.write_queue.deinit(std.heap.c_allocator);
    }

    /// Queue backpressure without blocking, reporting any bytes refused by the queue or a hard write failure.
    pub fn writeAll(self: *Pty, bytes: []const u8) WriteResult {
        // Preserve ordering: if there's already queued data, append
        // and let the drain flush it. A direct write here would race
        // ahead of the queued bytes.
        if (self.write_queue.items.len > 0) return self.queueBytes(bytes, 0);

        var written: usize = 0;
        while (written < bytes.len) {
            const n = c.write(self.master_fd, bytes.ptr + written, bytes.len - written);
            if (n < 0) {
                const errn = std.posix.errno(n);
                if (errn == .INTR) continue; // signal interrupted — retry
                if (errn == .AGAIN) {
                    // Slave's input queue full. Hand the rest to the
                    // owner's POLLOUT drain.
                    return self.queueBytes(bytes[written..], written);
                }
                return self.failedWrite(bytes.len, written, errn);
            }
            if (n == 0) return self.failedWrite(bytes.len, written, .IO);
            written += @intCast(n);
        }
        return .{ .delivered = written, .queued = 0, .dropped = 0, .first_drop = false };
    }

    /// Bytes waiting for the master to become writable. Non-zero is
    /// the daemon's cue to poll the master for POLLOUT.
    pub fn queuedBytes(self: *const Pty) usize {
        return self.write_queue.items.len;
    }

    fn failedWrite(self: *Pty, total: usize, written: usize, failure: std.posix.E) WriteResult {
        const dropped = total - written;
        return .{
            .delivered = written,
            .queued = 0,
            .dropped = dropped,
            .first_drop = self.noteDropped(dropped),
            .failure = failure,
        };
    }

    fn noteDropped(self: *Pty, dropped: usize) bool {
        const first_drop = dropped > 0 and self.dropped_since_full == 0;
        self.dropped_since_full +|= dropped;
        return first_drop;
    }

    /// Append to the user-space queue, capped to `WRITE_QUEUE_CAP`
    /// (further bytes are refused to bound memory in the hung-child
    /// case). The owner's poll loop is the wakeup: `queuedBytes` > 0
    /// means poll for POLLOUT and call `flushQueue`.
    fn queueBytes(self: *Pty, bytes: []const u8, delivered: usize) WriteResult {
        const cap_left = WRITE_QUEUE_CAP -| self.write_queue.items.len;
        var take = @min(bytes.len, cap_left);
        if (take > 0) {
            // An allocation failure is a refusal like any other, not
            // a silent loss: count it against the same cap.
            self.write_queue.appendSlice(std.heap.c_allocator, bytes[0..take]) catch {
                take = 0;
            };
        }
        const dropped = bytes.len - take;
        const first_drop = self.noteDropped(dropped);
        return .{ .delivered = delivered, .queued = take, .dropped = dropped, .first_drop = first_drop };
    }

    /// Write as much of the queue as the kernel will take right now.
    /// Called on POLLOUT by whichever loop watches the master; safe to
    /// call with an empty queue (returns `.drained`).
    pub fn flushQueue(self: *Pty) Flush {
        while (self.write_queue.items.len > 0) {
            const n = c.write(
                self.master_fd,
                self.write_queue.items.ptr,
                self.write_queue.items.len,
            );
            if (n < 0) {
                const errn = std.posix.errno(n);
                if (errn == .INTR) continue;
                if (errn == .AGAIN) return .blocked; // wait for next POLLOUT
                // Other errors — abandon the queue.
                return .{ .failed = self.discardQueue() };
            }
            if (n == 0) return .blocked;
            const consumed: usize = @intCast(n);
            // Shift remaining bytes down. Cheaper than a ring buffer
            // for the typical "small queue, occasional spike" pattern.
            const remaining = self.write_queue.items.len - consumed;
            std.mem.copyForwards(
                u8,
                self.write_queue.items[0..remaining],
                self.write_queue.items[consumed..],
            );
            self.write_queue.shrinkRetainingCapacity(remaining);
        }
        // Don't let one big paste pin its high-water capacity.
        if (self.write_queue.capacity > (256 << 10)) self.write_queue.clearAndFree(std.heap.c_allocator);
        const dropped = self.dropped_since_full;
        self.dropped_since_full = 0;
        return .{ .drained = dropped };
    }

    /// Throw the queue away (child gone / master broken). Returns the
    /// bytes lost, queued plus refused, and resets the drop episode.
    fn discardQueue(self: *Pty) usize {
        const lost = self.write_queue.items.len + self.dropped_since_full;
        self.write_queue.clearRetainingCapacity();
        self.dropped_since_full = 0;
        return lost;
    }
};

/// Collect the child's output in `out` until it holds `needle` or about ten
/// seconds pass; returns the length collected.
fn testReadUntil(pty: *Pty, out: []u8, needle: []const u8) usize {
    var len: usize = 0;
    var tries: u32 = 0;
    while (tries < 200 and std.mem.indexOf(u8, out[0..len], needle) == null) : (tries += 1) {
        var pfd = c.struct_pollfd{ .fd = pty.master_fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(&pfd, 1, 50) <= 0) continue;
        const n = c.read(pty.master_fd, out[len..].ptr, out.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    return len;
}

test "writeAll: input past a sleeping child is queued, never spun on or lost" {
    const clock = @import("util/clock.zig");
    var pty = try Pty.spawn(.{
        // Sleeps until the test wakes it, and not for ever, so that a write
        // that waits for its reader fails instead of hanging.
        .argv = &.{ "/bin/sh", "-c", "stty -echo; trap : USR1; echo READY; sleep 2 & wait; md5sum" },
    });
    defer _ = pty.closeAndReap();

    var out: [512]u8 = undefined;
    var len = testReadUntil(&pty, &out, "READY");
    try std.testing.expect(std.mem.indexOf(u8, out[0..len], "READY") != null);

    // 256 KiB of 64-byte lines: far past the kernel's ~68 KiB, under the cap.
    const payload = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(payload);
    for (payload, 0..) |*b, i| b.* = if (i % 64 == 63) '\n' else 'a' + @as(u8, @intCast((i * 7 + i / 64) % 26));
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(payload, &digest, .{});
    var hex_buf: [32]u8 = undefined;
    const hex = try std.fmt.bufPrint(&hex_buf, "{x}", .{&digest});

    const t0 = clock.nowMs();
    const r1 = pty.writeAll(payload);
    const r2 = pty.writeAll("\x04");
    // The child is asleep: the kernel took part, the rest is queued —
    // immediately, with no drop and no blocking poll loop in between.
    try std.testing.expect(clock.nowMs() - t0 < 200);
    try std.testing.expect(r1.delivered < payload.len);
    try std.testing.expectEqual(payload.len, r1.delivered + r1.queued);
    try std.testing.expectEqual(@as(usize, 0), r1.dropped);
    try std.testing.expectEqual(@as(usize, 1), r2.queued);
    try std.testing.expectEqual(r1.queued + 1, pty.queuedBytes());
    try std.testing.expect(pty.child_pid > 0); // 0 or -1 is more than the child
    try std.testing.expectEqual(@as(c_int, 0), c.kill(pty.child_pid, c.SIGUSR1));

    // Owner loop: POLLOUT drains, POLLIN collects md5sum's verdict.
    len = 0;
    var tries: u32 = 0;
    while (tries < 400 and std.mem.indexOf(u8, out[0..len], hex) == null) : (tries += 1) {
        var ev: c_short = c.POLLIN;
        if (pty.queuedBytes() > 0) ev |= c.POLLOUT;
        var pfd = c.struct_pollfd{ .fd = pty.master_fd, .events = ev, .revents = 0 };
        if (c.poll(&pfd, 1, 50) <= 0) continue;
        if (pfd.revents & c.POLLOUT != 0) {
            switch (pty.flushQueue()) {
                .drained => |dropped| try std.testing.expectEqual(@as(usize, 0), dropped),
                .blocked => {},
                .failed => return error.WriteFailed,
            }
        }
        if (pfd.revents & (c.POLLIN | c.POLLHUP) != 0) {
            const n = c.read(pty.master_fd, out[len..].ptr, out.len - len);
            if (n <= 0) break;
            len += @intCast(n);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), pty.queuedBytes());
    try std.testing.expect(std.mem.indexOf(u8, out[0..len], hex) != null);
}

test "writeAll: refusal past WRITE_QUEUE_CAP is bounded and reported once per episode" {
    // A child that never reads: everything queues, and the cap holds. Raw,
    // because Darwin's line mode swallows a line nobody finishes.
    var pty = try Pty.spawn(.{ .argv = &.{ "/bin/sh", "-c", "stty raw -echo; echo READY; sleep 30" } });
    defer _ = pty.closeAndReap();
    var out: [64]u8 = undefined;
    const len = testReadUntil(&pty, &out, "READY");
    try std.testing.expect(std.mem.indexOf(u8, out[0..len], "READY") != null);
    const chunk = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'x');
    var total_dropped: usize = 0;
    var first_drops: usize = 0;
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const r = pty.writeAll(chunk);
        total_dropped += r.dropped;
        if (r.first_drop) first_drops += 1;
    }
    try std.testing.expectEqual(WRITE_QUEUE_CAP, pty.queuedBytes());
    try std.testing.expect(total_dropped > 0);
    try std.testing.expectEqual(@as(usize, 1), first_drops);
    try std.testing.expectEqual(total_dropped, pty.dropped_since_full);
}

test "spawn: Ctrl+C ends a program also when the daemon was started by a script with `&`" {
    const ignore = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &ignore, &before);
    defer std.posix.sigaction(.INT, &before, null);
    var pty = try Pty.spawn(.{ .argv = &.{ "/bin/sh", "-c", "exec sleep 30" } });
    defer _ = pty.closeAndReap();
    const status = for (0..1000) |i| {
        // One that comes before the terminal is the child's reaches nobody.
        if (i % 10 == 0) _ = pty.writeAll("\x03");
        _ = c.usleep(10_000);
        // On macOS a program stays in its exit until its last output is
        // read, here the echoed ^C.
        var echoed: [64]u8 = undefined;
        _ = c.read(pty.master_fd, &echoed, echoed.len);
        if (pty.reap()) |status| break status;
    } else return error.StillRunning;
    try std.testing.expectEqual(@as(i32, -c.SIGINT), status);
}

test "writeAll reports hard failures without silently losing input" {
    var pty = Pty{ .master_fd = -1, .child_pid = -1 };
    defer pty.releaseWriteResources();
    const first = pty.writeAll("lost input");
    try std.testing.expectEqual(@as(usize, 10), first.dropped);
    try std.testing.expectEqual(@as(usize, 0), first.delivered + first.queued);
    try std.testing.expect(first.first_drop);
    try std.testing.expectEqual(std.posix.E.BADF, first.failure.?);
    const second = pty.writeAll("more");
    try std.testing.expectEqual(@as(usize, 4), second.dropped);
    try std.testing.expect(!second.first_drop);
    try std.testing.expectEqual(@as(usize, 14), pty.dropped_since_full);
    try std.testing.expectEqual(@as(usize, 14), pty.flushQueue().drained);
    try std.testing.expect(pty.writeAll("new episode").first_drop);
}

test "spawn: a GPU session draws on the card although the daemon's own shell says software" {
    var saved: @import("util/env.zig").SavedSet(&.{"LIBGL_ALWAYS_SOFTWARE"}) = .{};
    try saved.take();
    defer saved.restore();
    _ = c.setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
    for ([_]bool{ true, false }) |gpu| {
        var pty = try Pty.spawn(.{
            .argv = &.{ "/bin/sh", "-c", "echo L=${LIBGL_ALWAYS_SOFTWARE-unset}." },
            .wayland_display = "wl-test",
            .gpu = gpu,
        });
        var out: [128]u8 = undefined;
        const text = readUntil(&pty, &out, ".");
        _ = pty.closeAndReap();
        try std.testing.expect(std.mem.indexOf(u8, text, if (gpu) "L=unset." else "L=1.") != null);
    }
}

/// What the child wrote, up to `end` or 10 s.
fn readUntil(pty: *Pty, out: []u8, end: []const u8) []const u8 {
    var len: usize = 0;
    var tries: u32 = 0;
    while (tries < 200 and std.mem.indexOf(u8, out[0..len], end) == null) : (tries += 1) {
        var pfd = c.struct_pollfd{ .fd = pty.master_fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(&pfd, 1, 50) <= 0) continue;
        const n = c.read(pty.master_fd, out[len..].ptr, out.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    return out[0..len];
}

test "spawn: pane identity not exported is ABSENT in the child, never inherited" {
    // The spawning process stands in for a daemon started from inside a
    // pane: it carries a pane identity the child must not see.
    var saved: @import("util/env.zig").SavedSet(&.{ "SKETERM_PANE_ID", "SKETERM_SESSION", "SKETERM_SOCKET" }) = .{};
    try saved.take();
    defer saved.restore();
    _ = c.setenv("SKETERM_PANE_ID", "10", 1);
    _ = c.setenv("SKETERM_SESSION", "s1-10", 1);
    _ = c.setenv("SKETERM_SOCKET", "/nonexistent/gui.sock", 1);
    var pty = try Pty.spawn(.{
        .argv = &.{ "/bin/sh", "-c", "echo P=${SKETERM_PANE_ID-unset} S=${SKETERM_SESSION-unset} K=${SKETERM_SOCKET-unset}" },
        .session_name = "durable-1",
    });
    var out: [256]u8 = undefined;
    const text = readUntil(&pty, &out, "K=");
    _ = pty.closeAndReap();
    try std.testing.expect(std.mem.indexOf(u8, text, "P=unset") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "S=durable-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "K=unset") != null);
}
