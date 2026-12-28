//! A `sketerm mcp` subprocess driven over its stdio (NDJSON JSON-RPC),
//! shared by the rigs that run MCP servers: smoke-mcp, and the peer stage
//! of smoke-mux. `Mcp(fail)` takes the rig's own
//! `fail(comptime msg) noreturn`, so a broken pipe or a timeout fails the
//! rig that hit it, with that rig's cleanup.

const std = @import("std");
const c = @import("../c.zig").c;
const unsetEnv = @import("../util/env.zig").unset;
const version = @import("../version.zig");
const nowMs = @import("../util/clock.zig").nowMs;
const platform = @import("../util/platform.zig");
const patience = @import("patience.zig");

/// How long a server gets to end once its stdin closed. It gives its browser
/// helper up to 6 s to go by itself, which a helper on a busy Mac uses.
const EXIT_MS: i64 = if (platform.is_macos) patience.wait(6_000) else 5_000;
/// Room for the binary, `mcp` and the extra arguments.
const ARGV_MAX = 16;
/// The server flag the rigs run with unless `Options.structured` is false.
const STRUCTURED = "--structured";

pub const Options = struct {
    /// Arguments after `mcp`.
    extra: []const [*:0]const u8 = &.{},
    /// Run under a `/bin/sh` that stays the server's parent and carries
    /// these on its own argv (a Claude Code started with a channel
    /// option, as `agentpush.ancestorNamesChannel` reads it). Takes no
    /// `extra`.
    under: ?[]const [*:0]const u8 = null,
    /// With `under`: the parent shell also runs every `*.sh` dropped in
    /// this directory (as the server's sibling, so its ancestry is the
    /// server's client's), until the server exits. A file is renamed to
    /// `.sh.run` once taken.
    runs_dir: ?[*:0]const u8 = null,
    /// Removed from the child's environment, before `set_env` applies.
    unset_env: []const [*:0]const u8 = &.{},
    set_env: []const [2][*:0]const u8 = &.{},
    /// The child's working directory (null: the rig's).
    cwd: ?[*:0]const u8 = null,
    /// `--structured`: the rigs assert facts. False runs the text default. Only
    /// a server takes it: `extra` naming a subcommand (`agent-wait`, `peer`)
    /// runs that instead and gets no server flag.
    structured: bool = true,
};

pub fn Mcp(comptime fail: anytype) type {
    return struct {
        const Self = @This();

        pid: c.pid_t,
        to_child: c_int, // we write child's stdin
        from_child: c_int, // we read child's stdout
        id: u32 = 0,
        rbuf: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        /// The tool `sendTool` asked for last, and when.
        sent: []const u8 = "",
        sent_ms: i64 = 0,

        /// The last line `recvLine` returned; valid until its next call.
        var scratch: [1 << 20]u8 = undefined;
        var scratch_len: usize = 0;

        /// Spawn `sketerm mcp <extra...>`.
        pub fn spawn(allocator: std.mem.Allocator, exe: [*:0]const u8, extra: []const [*:0]const u8) Self {
            return spawnWith(allocator, exe, .{ .extra = extra });
        }

        /// Spawn `sketerm mcp` under a `/bin/sh` carrying `parent_args`.
        pub fn spawnUnder(allocator: std.mem.Allocator, exe: [*:0]const u8, parent_args: []const [*:0]const u8) Self {
            return spawnWith(allocator, exe, .{ .under = parent_args });
        }

        pub fn spawnWith(allocator: std.mem.Allocator, exe_in: [*:0]const u8, opts: Options) Self {
            // A relative binary path would not survive the child's chdir.
            var real_buf: [4096]u8 = undefined;
            const exe: [*:0]const u8 = if (opts.cwd != null) (c.realpath(exe_in, &real_buf) orelse fail("mcpproc: cannot resolve the binary for a cwd spawn")) else exe_in;
            // Build argv before fork (no allocation between fork and exec).
            var argv_buf: [ARGV_MAX:null]?[*:0]const u8 = @splat(null);
            var path: [*:0]const u8 = exe;
            if (opts.under) |parent_args| {
                if (opts.extra.len > 0) fail("mcpproc: a server under a parent shell takes no extra arguments");
                if (parent_args.len + 4 > ARGV_MAX) fail("mcpproc: too many parent arguments");
                path = "/bin/sh";
                argv_buf[0] = "/bin/sh";
                argv_buf[1] = "-c";
                // Not the last command, so sh does not exec it away. The
                // parent arguments are the shell's own, never the server's:
                // its flags ride $MCPPROC_FLAGS (set in `spawnArgv`).
                argv_buf[2] = if (opts.runs_dir != null)
                    // In the background with its stdin kept (an async list
                    // otherwise reads /dev/null, in dash even after `<&0`),
                    // polling the drop directory.
                    "exec 3<&0; \"$0\" mcp $MCPPROC_FLAGS <&3 3<&- & s=$!; exec 3<&-; while kill -0 $s 2>/dev/null; do for f in \"$MCPPROC_RUNS\"/*.sh; do [ -f \"$f\" ] && mv \"$f\" \"$f.run\" && sh \"$f.run\"; done; sleep 0.05; done; wait $s"
                else
                    "\"$0\" mcp $MCPPROC_FLAGS; :";
                argv_buf[3] = exe;
                for (parent_args, 0..) |e, i| argv_buf[4 + i] = e;
            } else {
                if (opts.extra.len + 3 > ARGV_MAX) fail("mcpproc: too many arguments");
                argv_buf[0] = exe;
                argv_buf[1] = "mcp";
                for (opts.extra, 0..) |e, i| argv_buf[2 + i] = e;
                const server = opts.extra.len == 0 or std.mem.startsWith(u8, std.mem.span(opts.extra[0]), "--");
                if (opts.structured and server) argv_buf[2 + opts.extra.len] = STRUCTURED;
            }
            return spawnArgv(allocator, path, &argv_buf, opts);
        }

        fn spawnArgv(allocator: std.mem.Allocator, path: [*:0]const u8, argv_buf: *const [ARGV_MAX:null]?[*:0]const u8, opts: Options) Self {
            var in_pipe: [2]c_int = undefined; // parent->child stdin
            var out_pipe: [2]c_int = undefined; // child->parent stdout
            if (c.pipe(&in_pipe) != 0 or c.pipe(&out_pipe) != 0) fail("pipe");
            const pid = c.fork();
            if (pid < 0) fail("fork");
            if (pid == 0) {
                _ = c.dup2(in_pipe[0], 0);
                _ = c.dup2(out_pipe[1], 1);
                _ = c.close(in_pipe[0]);
                _ = c.close(in_pipe[1]);
                _ = c.close(out_pipe[0]);
                _ = c.close(out_pipe[1]);
                for (opts.unset_env) |k| _ = unsetEnv(k);
                for (opts.set_env) |kv| _ = c.setenv(kv[0], kv[1], 1);
                if (opts.runs_dir) |d| _ = c.setenv("MCPPROC_RUNS", d, 1);
                if (opts.cwd) |d| if (c.chdir(d) != 0) c._exit(126);
                if (opts.under != null) _ = c.setenv("MCPPROC_FLAGS", if (opts.structured) STRUCTURED else "", 1);
                _ = c.execv(path, @ptrCast(@constCast(argv_buf)));
                c._exit(127);
            }
            _ = c.close(in_pipe[0]);
            _ = c.close(out_pipe[1]);
            // CLOEXEC on our ends: a LATER spawn's child must not inherit
            // this child's stdin write end, or closing it here never
            // reaches EOF while the sibling lives (two concurrent clients).
            _ = c.fcntl(in_pipe[1], c.F_SETFD, c.FD_CLOEXEC);
            _ = c.fcntl(out_pipe[0], c.F_SETFD, c.FD_CLOEXEC);
            return .{ .pid = pid, .to_child = in_pipe[1], .from_child = out_pipe[0], .allocator = allocator };
        }

        pub fn send(self: *Self, line: []const u8) void {
            var off: usize = 0;
            while (off < line.len) {
                const n = c.write(self.to_child, line.ptr + off, line.len - off);
                if (n <= 0) fail("write to child");
                off += @intCast(n);
            }
            _ = c.write(self.to_child, "\n", 1);
        }

        /// Read one newline-terminated JSON line (caller owns nothing; the
        /// slice is valid until the next call).
        pub fn recvLine(self: *Self, timeout_ms: i64) []const u8 {
            const line = self.recvLineOrNull(timeout_ms) orelse fail("timeout waiting for child reply");
            if (self.sent.len > 0) sayCall(self.sent, self.sent_ms);
            return line;
        }

        /// `recvLine`, or null when no whole line arrived within `timeout_ms`.
        pub fn recvLineOrNull(self: *Self, timeout_ms: i64) ?[]const u8 {
            const deadline = nowMs() + timeout_ms;
            while (true) {
                if (std.mem.indexOfScalar(u8, self.rbuf.items, '\n')) |nl| {
                    const line = self.rbuf.items[0..nl];
                    // A stable copy in the scratch buffer FIRST: the shift
                    // below overwrites `line` whenever a second reply arrived
                    // in the same read (deferred replies do that).
                    scratch_len = @min(line.len, scratch.len);
                    @memcpy(scratch[0..scratch_len], line[0..scratch_len]);
                    // Shift the remainder down for the next call.
                    const rest = self.rbuf.items[nl + 1 ..];
                    std.mem.copyForwards(u8, self.rbuf.items[0..rest.len], rest);
                    self.rbuf.shrinkRetainingCapacity(rest.len);
                    return scratch[0..scratch_len];
                }
                if (nowMs() > deadline) return null;
                var pfd = c.struct_pollfd{ .fd = self.from_child, .events = c.POLLIN, .revents = 0 };
                if (c.poll(&pfd, 1, 200) <= 0) continue;
                var tmp: [65536]u8 = undefined;
                const n = c.read(self.from_child, &tmp, tmp.len);
                if (n <= 0) fail("child closed stdout early");
                self.rbuf.appendSlice(self.allocator, tmp[0..@intCast(n)]) catch fail("oom");
            }
        }

        /// Issue a tools/call and return the first reply line.
        pub fn callTool(self: *Self, name: []const u8, args_json: []const u8) []const u8 {
            return self.callToolTimeout(name, args_json, 15_000);
        }

        /// `callTool` with a reply budget of its own.
        pub fn callToolTimeout(self: *Self, name: []const u8, args_json: []const u8, timeout_ms: i64) []const u8 {
            const t0 = nowMs();
            defer sayCall(name, t0);
            self.sendTool(name, args_json);
            return self.recvLineOrNull(timeout_ms) orelse {
                std.debug.print("smoke-mcp: {s} reply timed out after {d}ms\n", .{ name, timeout_ms });
                fail("timeout waiting for child reply");
            };
        }

        var first_call_ms: i64 = 0;

        /// `SKETERM_SMOKE_CALLS=1`: say when each call ended and how long
        /// it took, to find what a slow part spends its time on.
        pub fn sayCall(name: []const u8, t0: i64) void {
            if (c.getenv("SKETERM_SMOKE_CALLS") == null) return;
            if (first_call_ms == 0) first_call_ms = t0;
            const now = nowMs();
            std.debug.print("{d:7} +{d:5} {s}\n", .{ now - first_call_ms, now - t0, name });
        }

        /// Issue a tools/call WITHOUT reading the reply, for calls that
        /// make the server talk to a socket this process must serve first.
        pub fn sendTool(self: *Self, name: []const u8, args_json: []const u8) void {
            self.id += 1;
            self.sent = name;
            self.sent_ms = nowMs();
            var buf: [4096]u8 = undefined;
            const req = std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ self.id, name, args_json }) catch fail("req too long");
            self.send(req);
        }

        pub fn sendToolAllocated(self: *Self, name: []const u8, args_json: []const u8) void {
            self.id += 1;
            self.sent = name;
            self.sent_ms = nowMs();
            const req = std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ self.id, name, args_json }) catch
                fail("large request allocation");
            defer self.allocator.free(req);
            self.send(req);
        }

        /// Issue tools/list and return the raw reply line.
        pub fn listTools(self: *Self) []const u8 {
            self.id += 1;
            var buf: [256]u8 = undefined;
            const req = std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\"}}", .{self.id}) catch unreachable;
            self.send(req);
            return self.recvLine(15_000);
        }

        pub fn initialize(self: *Self) void {
            _ = self.initializeAs("smoke");
        }

        /// `initialize` as the client `client_name`. @return the reply line.
        pub fn initializeAs(self: *Self, client_name: []const u8) []const u8 {
            self.id += 1;
            var buf: [512]u8 = undefined;
            const req = std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"{s}\",\"version\":\"0\"}}}}}}", .{ self.id, version.mcp_protocol, client_name }) catch fail("initialize too long");
            const t0 = nowMs();
            defer sayCall("initialize", t0);
            self.send(req);
            return self.recvLine(10_000);
        }

        pub fn closeStdinWait(self: *Self) void {
            const t0 = nowMs();
            defer sayCall("exit after stdin close", t0);
            _ = c.close(self.to_child);
            var st: c_int = 0;
            const until = nowMs() + EXIT_MS;
            while (c.waitpid(self.pid, &st, c.WNOHANG) != self.pid) {
                _ = c.usleep(10_000);
                if (nowMs() < until) continue;
                _ = c.kill(self.pid, c.SIGKILL);
                _ = c.waitpid(self.pid, &st, 0);
                fail("mcp did not exit after stdin close");
            }
            _ = c.close(self.from_child);
            self.rbuf.deinit(self.allocator);
        }

        /// Close stdin and time the exit. @return ms until the child was
        /// reaped, or null when it was still running at `limit_ms` (it is
        /// then SIGKILLed and reaped).
        pub fn closeStdinTimed(self: *Self, limit_ms: i64) ?i64 {
            const t0 = nowMs();
            _ = c.close(self.to_child);
            defer {
                _ = c.close(self.from_child);
                self.rbuf.deinit(self.allocator);
            }
            var st: c_int = 0;
            while (nowMs() - t0 <= limit_ms) {
                if (c.waitpid(self.pid, &st, c.WNOHANG) == self.pid) return nowMs() - t0;
                _ = c.usleep(20_000);
            }
            _ = c.kill(self.pid, c.SIGKILL);
            _ = c.waitpid(self.pid, &st, 0);
            return null;
        }

        /// Stop a child that does not read its stdin (an `agent-wait`
        /// follower): SIGTERM to its exact pid, reaped.
        pub fn terminate(self: *Self) void {
            _ = c.close(self.to_child);
            _ = c.kill(self.pid, c.SIGTERM);
            var st: c_int = 0;
            _ = c.waitpid(self.pid, &st, 0);
            _ = c.close(self.from_child);
            self.rbuf.deinit(self.allocator);
        }
    };
}
