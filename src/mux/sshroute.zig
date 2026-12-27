//! Shared SSH route planning for direct and forced Tor mux connections.

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");
const shellquote = @import("../util/shellquote.zig");
const socks5_client = @import("socks5_client.zig");
const selfexec = @import("selfexec.zig");

pub const Mode = enum { auto, ssh, udp, tor };
pub const Route = enum { direct, tor };

/// A route spec reads as `.auto` with the whole text as `host`; callers that
/// dial check `RouteSpec.isRoute` first (`Conn.connectRemote` and the
/// `connectSsh*` family do), so a route can never reach a bare ssh argv.
pub const RemoteSpec = struct {
    host: []const u8,
    mode: Mode,

    pub fn parse(spec: []const u8) RemoteSpec {
        if (std.mem.startsWith(u8, spec, "udp:")) return .{ .host = spec[4..], .mode = .udp };
        if (std.mem.startsWith(u8, spec, "ssh:")) return .{ .host = spec[4..], .mode = .ssh };
        if (std.mem.startsWith(u8, spec, "tor:")) return .{ .host = spec[4..], .mode = .tor };
        return .{ .host = spec, .mode = .auto };
    }
};

/// Whether `destination` is an SSH destination that is safe on a command
/// line: an alias, a host or `user@host`, no option and no shell
/// metacharacter. The ONE rule for every destination this module puts on
/// an argv or into a remote command (ProxyCommand `%h`, route hops).
pub fn validDestination(destination: []const u8) bool {
    if (destination.len == 0 or destination.len > 255 or destination[0] == '-') return false;
    for (destination) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_', '@', ':', '[', ']' => {},
        else => return false,
    };
    return true;
}

/// One hop of a route: a valid destination that is not itself a
/// transport-prefixed or routed spec (`udp:b`, `tor:b`, `route:b`).
pub fn validHop(hop: []const u8) bool {
    if (!validDestination(hop)) return false;
    if (RemoteSpec.parse(hop).mode != .auto) return false;
    return !std.mem.startsWith(u8, hop, RouteSpec.PREFIX) and !std.mem.startsWith(u8, hop, "sock:");
}

const webpresence = @import("../web/webpresence.zig");

/// A host spec that reaches a daemon THROUGH other hosts:
/// `route:[tor:]<hop>[/<hop>...][#<instance>]`. The first hop is dialed
/// over ssh from here (through Tor with `tor:`); every further hop is
/// dialed by the `sketerm-mux --proxy --via` on the hop before it; the
/// optional instance is a live MCP server's private daemon on the LAST
/// hop, else that host's per-user daemon. `/` and `#` cannot occur in a
/// destination (`validDestination`), and `route:` is no transport
/// prefix, so no existing spec (bare host, user@host, udp:/ssh:/tor:,
/// sock:) parses as a route.
pub const RouteSpec = struct {
    pub const PREFIX = "route:";
    pub const MAX_HOPS = 8;

    tor: bool = false,
    hop_buf: [MAX_HOPS][]const u8 = undefined,
    n_hops: u8 = 0,
    instance: ?[]const u8 = null,

    pub const Error = error{ NotARoute, BadHop, TooManyHops, BadInstance, NotRouted };

    pub fn isRoute(spec: []const u8) bool {
        return std.mem.startsWith(u8, spec, PREFIX);
    }

    pub fn hops(self: *const RouteSpec) []const []const u8 {
        return self.hop_buf[0..self.n_hops];
    }

    /// Append one hop; refused unless `validHop`.
    pub fn addHop(self: *RouteSpec, hop: []const u8) Error!void {
        if (!validHop(hop)) return error.BadHop;
        if (self.n_hops >= MAX_HOPS) return error.TooManyHops;
        self.hop_buf[self.n_hops] = hop;
        self.n_hops += 1;
    }

    /// The slices point into `spec`.
    /// @throws NotRouted for a single hop without an instance: that is the plain host spec.
    pub fn parse(spec: []const u8) Error!RouteSpec {
        if (!isRoute(spec)) return error.NotARoute;
        var rest = spec[PREFIX.len..];
        var out: RouteSpec = .{};
        if (std.mem.startsWith(u8, rest, "tor:")) {
            out.tor = true;
            rest = rest["tor:".len..];
        }
        if (std.mem.indexOfScalar(u8, rest, '#')) |hash| {
            const inst = rest[hash + 1 ..];
            if (!webpresence.validInstance(inst)) return error.BadInstance;
            out.instance = inst;
            rest = rest[0..hash];
        }
        var it = std.mem.splitScalar(u8, rest, '/');
        while (it.next()) |hop| try out.addHop(hop);
        try out.check();
        return out;
    }

    /// Refuse what `parse` would refuse; builders call it before `format`.
    pub fn check(self: *const RouteSpec) Error!void {
        if (self.n_hops == 0) return error.BadHop;
        if (self.n_hops == 1 and self.instance == null) return error.NotRouted;
        for (self.hops()) |hop| if (!validHop(hop)) return error.BadHop;
        if (self.instance) |inst| if (!webpresence.validInstance(inst)) return error.BadInstance;
    }

    /// The canonical text `parse` reads back.
    pub fn format(self: *const RouteSpec, buf: []u8) (Error || error{NoSpaceLeft})![]const u8 {
        try self.check();
        var w: std.Io.Writer = .fixed(buf);
        w.writeAll(PREFIX) catch return error.NoSpaceLeft;
        if (self.tor) w.writeAll("tor:") catch return error.NoSpaceLeft;
        for (self.hops(), 0..) |hop, i| {
            if (i > 0) w.writeByte('/') catch return error.NoSpaceLeft;
            w.writeAll(hop) catch return error.NoSpaceLeft;
        }
        if (self.instance) |inst| w.print("#{s}", .{inst}) catch return error.NoSpaceLeft;
        return w.buffered();
    }
};

/// Where an MCP sub-agent's sessions live, as the MCP registry records it:
/// `user` (this host's per-user daemon: local and `ssh -tt` agents),
/// `host:<destination>` (that host's per-user daemon: the remote
/// sketerm-mux transport) or `instance` (an MCP server's private daemon,
/// as servers before `user` published local agents).
pub const Location = union(enum) {
    instance,
    host: []const u8,
    /// The per-user daemon of the host whose registry names the agent.
    user,

    pub fn parse(text: []const u8) ?Location {
        if (std.mem.eql(u8, text, "instance")) return .instance;
        if (std.mem.eql(u8, text, "user")) return .user;
        if (std.mem.startsWith(u8, text, "host:") and text.len > "host:".len) return .{ .host = text["host:".len..] };
        return null;
    }

    pub fn format(self: Location, buf: []u8) error{NoSpaceLeft}![]const u8 {
        return switch (self) {
            .instance => std.fmt.bufPrint(buf, "instance", .{}),
            .host => |h| std.fmt.bufPrint(buf, "host:{s}", .{h}),
            .user => std.fmt.bufPrint(buf, "user", .{}),
        };
    }
};

/// The host spec a viewer dials to watch an agent at `location` of the MCP
/// instance `instance` whose registry a daemon reported. `reached` is the
/// spec that daemon was reached at (null or `sock:...` = this machine,
/// i.e. the local registry); `local_socket` is the instance's daemon
/// socket from the local registry and is only read for local `instance`
/// agents. Remote: `instance` -> the reached hops plus `#instance`;
/// `host:B` -> the reached hops plus `/B` (B's per-user daemon). Local:
/// `instance` -> `sock:<local_socket>`; `host:B` -> plain `B`. A UDP or
/// automatic first hop becomes plain ssh: routes always dial ssh.
pub fn watchSpec(
    buf: []u8,
    reached: ?[]const u8,
    instance: []const u8,
    local_socket: []const u8,
    location: Location,
) (RouteSpec.Error || error{NoSpaceLeft})![]const u8 {
    const local = if (reached) |r| std.mem.startsWith(u8, r, "sock:") else true;
    if (local) return switch (location) {
        .instance => blk: {
            if (local_socket.len == 0) return error.BadInstance;
            break :blk std.fmt.bufPrint(buf, "sock:{s}", .{local_socket});
        },
        .host => |h| blk: {
            if (!validHop(h)) return error.BadHop;
            break :blk std.fmt.bufPrint(buf, "{s}", .{h});
        },
        .user => blk: {
            var path_buf: [600]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&path_buf);
            const path = @import("sockpath.zig").defaultSocketPath(fba.allocator()) catch return error.NoSpaceLeft;
            break :blk std.fmt.bufPrint(buf, "sock:{s}", .{path});
        },
    };
    var route: RouteSpec = .{};
    if (RouteSpec.isRoute(reached.?)) {
        const base = try RouteSpec.parse(reached.?);
        route.tor = base.tor;
        for (base.hops()) |hop| try route.addHop(hop);
    } else {
        const remote = RemoteSpec.parse(reached.?);
        route.tor = remote.mode == .tor;
        try route.addHop(remote.host);
    }
    switch (location) {
        .instance => {
            if (!webpresence.validInstance(instance)) return error.BadInstance;
            route.instance = instance;
        },
        .host => |h| try route.addHop(h),
        // The reached host's own daemon: a lone hop is the plain host spec.
        .user => if (route.n_hops == 1)
            return std.fmt.bufPrint(buf, "{s}{s}", .{ if (route.tor) "tor:" else "", route.hops()[0] }),
    }
    return route.format(buf);
}

/// What one ssh/scp invocation differs in; everything else every sketerm
/// ssh leg shares comes from `Args.options`.
pub const Leg = struct {
    pub const Tool = enum { ssh, scp };
    pub const Tty = enum {
        /// `-T`: a protocol pipe or a script, never a pty.
        none,
        /// `-tt`: an interactive session on a pty it always gets.
        force,
    };

    tool: Tool = .ssh,
    /// Ignored for scp, whose `-T` means "no strict filename checking".
    tty: Tty = .none,
    /// `BatchMode=yes`: fail instead of prompting. Off only where a prompt
    /// lands on a screen a human or the caller reads (interactive sessions).
    batch: bool = true,
    /// ServerAlive keepalives, for legs that live as long as a session.
    keepalive: bool = false,
    /// `-N` + `ExitOnForwardFailure=yes`: a port-forward-only connection.
    forward: bool = false,
    /// `ClearAllForwardings=yes`; it clears command-line `-L` too, so a
    /// forward leg must keep it off.
    clear_forwardings: bool = true,
    /// Ride sketerm's own ControlMaster (`sshmaster.zig` governs its age).
    /// Direct routes only, and only where `multiplexAvailable()`.
    multiplex: bool = false,
    /// Ride that ControlMaster only where one is up already, and never become it.
    ride: bool = false,
};

/// Seconds every sketerm ssh/scp leg waits for its TCP connection.
pub const CONNECT_TIMEOUT_SECS: u32 = 10;
const CONNECT_TIMEOUT_OPTION = std.fmt.comptimePrint("ConnectTimeout={d}", .{CONNECT_TIMEOUT_SECS});

/// The line of ssh's stderr saying it could not reach the host at all (no
/// route, refused, timed out, unknown name), or null: anything else (auth,
/// a missing remote binary) means the host answered.
pub fn unreachableLine(stderr: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        for ([_][]const u8{ "ssh: connect to host ", "ssh: Could not resolve hostname " }) |p| {
            if (std.mem.startsWith(u8, line, p)) return line;
        }
        if (std.mem.indexOf(u8, line, "Connection timed out during banner exchange") != null) return line;
    }
    return null;
}

/// Whether ssh's stderr says that the login itself was turned down, which
/// the same login will be again.
pub fn loginRefused(stderr: []const u8) bool {
    return refusedLine(stderr) != null;
}

/// The last line of ssh's stderr that says so.
pub fn refusedLine(stderr: []const u8) ?[]const u8 {
    var it = std.mem.splitBackwardsScalar(u8, stderr, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        for ([_][]const u8{ "Host key verification failed", "Too many authentication failures", "Authentication failed" }) |words| {
            if (std.mem.indexOf(u8, line, words) != null) return line;
        }
        if (methodsDenied(line)) return line;
    }
    return null;
}

/// "Permission denied (publickey,password)". Only ssh names the ways to log
/// in: other programs say it of a file, with an error number in the brackets.
fn methodsDenied(line: []const u8) bool {
    const words = "Permission denied (";
    const list = line[(std.mem.indexOf(u8, line, words) orelse return false) + words.len ..];
    var it = std.mem.splitScalar(u8, list[0 .. std.mem.indexOfScalar(u8, list, ')') orelse return false], ',');
    while (it.next()) |method| {
        for ([_][]const u8{ "publickey", "password", "keyboard-interactive", "hostbased", "gssapi-with-mic", "gssapi-keyex", "none" }) |known| {
            if (std.mem.eql(u8, method, known)) return true;
        }
    }
    return false;
}

/// Why a connect failed, for a person, from what ssh wrote: its own words,
/// without the addresses. Null when nothing there is ssh's: a server's banner
/// and what its programs print are not shown.
pub fn reason(stderr: []const u8) ?[]const u8 {
    const line = refusedLine(stderr) orelse unreachableLine(stderr) orelse ours: {
        var it = std.mem.splitBackwardsScalar(u8, stderr, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.indexOf(u8, line, "sketerm-mux") != null and std.mem.indexOf(u8, line, "not found") != null) return "sketerm is not installed there";
            for ([_][]const u8{ "ssh: ", "kex_exchange_identification: ", "Connection closed by ", "Connection reset by " }) |p| {
                if (std.mem.startsWith(u8, line, p)) break :ours line;
            }
        }
        return null;
    };
    for ([_][]const u8{ "Permission denied (", "Connection closed by ", "Connection reset by " }, [_]bool{ true, false, false }) |words, keep_rest| {
        const at = std.mem.indexOf(u8, line, words) orelse continue;
        return std.mem.trimEnd(u8, if (keep_rest) line[at..] else line[at..][0.."Connection closed".len], ". ");
    }
    const after = if (std.mem.lastIndexOf(u8, line, ": ")) |at| line[at + 2 ..] else line;
    return std.mem.trimEnd(u8, after, ". ");
}

/// Moves sketerm's ControlPath directory (default `~/.ssh`), so a test can
/// run masters the user's own sessions never see.
pub const CONTROL_DIR_ENV = "SKETERM_SSH_CONTROL_DIR";
/// The basename prefix of every control socket sketerm creates.
pub const CONTROL_PREFIX = "sketerm-";

/// The ssh binary of every mux-side leg: `$SKETERM_SSH` (tests fake a remote host) or `ssh`.
pub fn sshBinary() [*:0]const u8 {
    return if (c.getenv("SKETERM_SSH")) |p| p else "ssh";
}

/// Whether sketerm may multiplex at all: the real ssh (a `$SKETERM_SSH`
/// test wrapper keeps the historical plain argv) and an existing control dir.
pub fn multiplexAvailable() bool {
    if (c.getenv("SKETERM_SSH") != null) return false;
    var buf: [512:0]u8 = undefined;
    const dir = controlDir(&buf) orelse return false;
    var st: c.struct_stat = undefined;
    return c.stat(dir.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

/// The directory sketerm's control sockets live in.
pub fn controlDir(buf: *[512:0]u8) ?[:0]const u8 {
    if (c.getenv(CONTROL_DIR_ENV)) |raw| {
        const v = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (v.len > 1 and v[0] == '/') return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.trimEnd(u8, v, "/")}, 0) catch null;
    }
    const home_raw = c.getenv("HOME") orelse return null;
    const home = std.mem.span(@as([*:0]const u8, @ptrCast(home_raw)));
    return std.fmt.bufPrintSentinel(buf, "{s}/.ssh", .{home}, 0) catch null;
}

pub const Plan = struct {
    destination: []const u8,
    route: Route = .direct,
    tor_endpoint: []const u8 = socks5_client.DEFAULT_ENDPOINT,

    /// OpenSSH percent-expands `%h` INTO the ProxyCommand string and then
    /// runs the result through `/bin/sh -c`. Our command starts with `exec`,
    /// which makes an injected `';cmd;'` unreachable today, but that is a
    /// subtle property to depend on: one edit to the command prefix would
    /// turn a destination into arbitrary local execution, hence the
    /// module-level `validDestination`.
    pub fn init(destination: []const u8, route: Route, tor_endpoint: []const u8) !Plan {
        if (!validDestination(destination)) return error.BadDestination;
        if (route == .tor) _ = try socks5_client.Endpoint.parse(tor_endpoint);
        return .{ .destination = destination, .route = route, .tor_endpoint = tor_endpoint };
    }

    /// A host spec as the MCP tools take it: `tor:` forces Tor, `ssh:` and a
    /// bare destination are direct, anything else is refused.
    pub fn fromSpec(spec: []const u8, tor_endpoint: []const u8) !Plan {
        const remote = RemoteSpec.parse(spec);
        return switch (remote.mode) {
            .auto, .ssh => init(remote.host, .direct, tor_endpoint),
            .tor => init(remote.host, .tor, tor_endpoint),
            .udp => error.BadDestination,
        };
    }

    /// Stable memo identity: a direct verification never suppresses a Tor-routed check.
    pub fn memoKey(self: Plan, buf: []u8) ?[]const u8 {
        return switch (self.route) {
            .direct => std.fmt.bufPrint(buf, "ssh:{s}", .{self.destination}) catch null,
            .tor => std.fmt.bufPrint(buf, "tor:{s}:{s}", .{ self.tor_endpoint, self.destination }) catch null,
        };
    }

    /// Build one leg's options once, then append them to its argv.
    pub fn args(self: Plan, leg: Leg) !Args {
        var out = Args{ .route = self.route, .leg = leg };
        const shares = self.route == .direct and multiplexAvailable();
        out.leg.multiplex = leg.multiplex and shares;
        out.leg.ride = leg.ride and shares;
        if (out.leg.multiplex or out.leg.ride) {
            var dir_buf: [512:0]u8 = undefined;
            const dir = controlDir(&dir_buf) orelse return error.NoControlDir;
            const cp = std.fmt.bufPrintSentinel(&out.control, "ControlPath={s}/" ++ CONTROL_PREFIX ++ "%C", .{dir}, 0) catch return error.ControlPathTooLong;
            out.control_len = cp.len;
        }
        if (self.route == .tor) try out.buildProxy(self.tor_endpoint);
        return out;
    }
};

pub const Args = struct {
    route: Route,
    leg: Leg,
    proxy: [12 * 1024:0]u8 = undefined,
    proxy_len: usize = 0,
    control: [600:0]u8 = undefined,
    control_len: usize = 0,

    fn buildProxy(self: *Args, endpoint: []const u8) !void {
        var exe_buf: [4096]u8 = undefined;
        const exe = platform.exePath(&exe_buf) orelse return error.ExecutablePathUnavailable;
        var command: std.ArrayList(u8) = .empty;
        defer command.deinit(std.heap.c_allocator);
        try command.appendSlice(std.heap.c_allocator, "ProxyCommand=exec ");
        try shellquote.appendQuoted(&command, std.heap.c_allocator, exe);
        try command.append(std.heap.c_allocator, ' ');
        try command.appendSlice(std.heap.c_allocator, selfexec.Mode.socks5_connect.flag().?);
        try command.append(std.heap.c_allocator, ' ');
        try shellquote.appendQuoted(&command, std.heap.c_allocator, endpoint);
        // OpenSSH expands these after applying the original destination's
        // Host/Match config. Quoting keeps the expansions as single argv.
        try command.appendSlice(std.heap.c_allocator, " '%h' '%p'");
        if (command.items.len >= self.proxy.len) return error.ProxyCommandTooLong;
        @memcpy(self.proxy[0..command.items.len], command.items);
        self.proxy[command.items.len] = 0;
        self.proxy_len = command.items.len;
    }

    /// Whether this leg rides sketerm's own ControlMaster.
    pub fn multiplexes(self: *const Args) bool {
        return self.leg.multiplex;
    }

    /// Most options any leg emits, plus room to grow.
    pub const MAX_OPTIONS = 44;

    /// The ONE definition of the options every sketerm ssh/scp leg carries.
    ///
    /// Two consumers need different string shapes — `execvp` argv wants
    /// `[*:0]`, the MCP tools build `[]const u8` lists for termdrive — and
    /// a hand-copied second list is exactly how an option goes missing from
    /// one of them. Everything here is a literal or a buffer of `self`, all
    /// null-terminated, so one sentinel-slice list serves both.
    pub fn options(self: *const Args, out: *[MAX_OPTIONS][:0]const u8) usize {
        var n: usize = 0;
        const put = struct {
            fn f(buf: *[MAX_OPTIONS][:0]const u8, i: *usize, v: [:0]const u8) void {
                buf[i.*] = v;
                i.* += 1;
            }
        }.f;
        const leg = self.leg;
        if (leg.tool == .ssh) {
            if (leg.forward) put(out, &n, "-N");
            put(out, &n, switch (leg.tty) {
                .none => "-T",
                .force => "-tt",
            });
        }
        // No sketerm leg ever wants X11: a user's `ForwardX11 yes` prints
        // "X11 forwarding request failed" onto a terminal, a protocol pipe
        // or a script's output. `-o` works for scp too, unlike `-x`.
        put(out, &n, "-o");
        put(out, &n, "ForwardX11=no");
        // A host that is down answers no SYN: without a bound ssh waits for
        // the kernel's ~2 min of retries. A multiplexed leg that reuses a
        // live master opens no TCP connection, so this never touches it.
        put(out, &n, "-o");
        put(out, &n, CONNECT_TIMEOUT_OPTION);
        if (leg.batch) {
            put(out, &n, "-o");
            put(out, &n, "BatchMode=yes");
        }
        if (leg.keepalive) {
            put(out, &n, "-o");
            put(out, &n, "ServerAliveInterval=15");
            put(out, &n, "-o");
            put(out, &n, "ServerAliveCountMax=4");
        }
        if (leg.forward) {
            put(out, &n, "-o");
            put(out, &n, "ExitOnForwardFailure=yes");
        }
        // A dedicated mux/deployment connection must not recreate unrelated
        // LocalForward/RemoteForward/DynamicForward entries from ssh_config.
        if (leg.clear_forwardings) {
            put(out, &n, "-o");
            put(out, &n, "ClearAllForwardings=yes");
        }
        switch (self.route) {
            .direct => if (leg.multiplex or leg.ride) {
                // `%C` is a fixed-length hash, so the socket path stays
                // well under the sun_path limit.
                put(out, &n, "-o");
                put(out, &n, if (leg.multiplex) "ControlMaster=auto" else "ControlMaster=no");
                put(out, &n, "-o");
                put(out, &n, self.control[0..self.control_len :0]);
                if (!leg.multiplex) return n;
                put(out, &n, "-o");
                put(out, &n, "ControlPersist=120");
            },
            .tor => {
                // Command-line -o values precede and therefore override the
                // user's ProxyJump/ProxyCommand and multiplexing settings.
                put(out, &n, "-o");
                put(out, &n, self.proxy[0..self.proxy_len :0]);
                put(out, &n, "-o");
                put(out, &n, "ProxyJump=none");
                put(out, &n, "-o");
                put(out, &n, "ProxyUseFdpass=no");
                // A direct ControlMaster must never satisfy a Tor request.
                put(out, &n, "-o");
                put(out, &n, "ControlMaster=no");
                put(out, &n, "-o");
                put(out, &n, "ControlPath=none");
                put(out, &n, "-o");
                put(out, &n, "ControlPersist=no");
                // No canonicalization or host-IP lookup may resolve the
                // destination outside Tor. Host-key lookup still uses the
                // original SSH alias and all of its remaining config.
                put(out, &n, "-o");
                put(out, &n, "CanonicalizeHostname=no");
                put(out, &n, "-o");
                put(out, &n, "CheckHostIP=no");
                put(out, &n, "-o");
                put(out, &n, "VerifyHostKeyDNS=no");
                put(out, &n, "-o");
                put(out, &n, "GSSAPIAuthentication=no");
            },
        }
        return n;
    }

    /// Append the options to an `execvp` argv.
    pub fn append(self: *const Args, argv: []?[*:0]const u8, count: *usize) !void {
        var buf: [MAX_OPTIONS][:0]const u8 = undefined;
        const n = self.options(&buf);
        if (count.* + n > argv.len) return error.ArgumentOverflow;
        for (buf[0..n]) |opt| {
            argv[count.*] = opt.ptr;
            count.* += 1;
        }
    }

    /// Same options for callers that spawn ssh/scp through a `[]const u8`
    /// argv list (the MCP terminal, transfer and port-forward tools).
    pub fn appendSlices(self: *const Args, allocator: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
        var buf: [MAX_OPTIONS][:0]const u8 = undefined;
        const n = self.options(&buf);
        // Duped: the Tor ProxyCommand and the ControlPath live inside
        // `self`, which is a stack temporary at every caller here.
        for (buf[0..n]) |opt| try out.append(allocator, try allocator.dupe(u8, opt));
    }
};

test "remote specs recognize forced Tor without changing the SSH destination" {
    const t = std.testing;
    const spec = RemoteSpec.parse("tor:work-alias");
    try t.expectEqual(Mode.tor, spec.mode);
    try t.expectEqualStrings("work-alias", spec.host);
}

test "Tor route forces the internal proxy and disables direct multiplexing" {
    const t = std.testing;
    const plan = try Plan.init("work-alias", .tor, socks5_client.DEFAULT_ENDPOINT);
    var args = try plan.args(.{ .multiplex = true });
    var argv: [48:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    try args.append(&argv, &count);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(t.allocator);
    for (argv[0..count]) |arg| {
        if (joined.items.len != 0) try joined.append(t.allocator, ' ');
        try joined.appendSlice(t.allocator, std.mem.span(arg.?));
    }
    try t.expect(std.mem.indexOf(u8, joined.items, "--internal-socks5-connect") != null);
    try t.expect(std.mem.indexOf(u8, joined.items, "127.0.0.1:9050") != null);
    try t.expect(std.mem.indexOf(u8, joined.items, "'%h' '%p'") != null);
    try t.expect(std.mem.indexOf(u8, joined.items, "ControlMaster=no") != null);
    try t.expect(std.mem.indexOf(u8, joined.items, "ControlMaster=auto") == null);
    try t.expect(std.mem.indexOf(u8, joined.items, "CanonicalizeHostname=no") != null);
    try t.expect(std.mem.indexOf(u8, joined.items, "VerifyHostKeyDNS=no") != null);
    try t.expect(std.mem.indexOf(u8, joined.items, "ProxyUseFdpass=no") != null);
    try t.expect(std.mem.indexOf(u8, joined.items, "ClearAllForwardings=yes") != null);
}

test "a destination that could break out of the ProxyCommand is refused" {
    const t = std.testing;
    // Reaches Plan.init from [domain.*] config, saved layouts and MCP args.
    try t.expectError(error.BadDestination, Plan.init("box';touch /tmp/x;'", .tor, DEFAULT_ENDPOINT_FOR_TEST));
    try t.expectError(error.BadDestination, Plan.init("box\ntouch /tmp/x", .tor, DEFAULT_ENDPOINT_FOR_TEST));
    try t.expectError(error.BadDestination, Plan.init("box$(id)", .tor, DEFAULT_ENDPOINT_FOR_TEST));
    try t.expectError(error.BadDestination, Plan.init("box`id`", .tor, DEFAULT_ENDPOINT_FOR_TEST));
    try t.expectError(error.BadDestination, Plan.init("-oProxyCommand=bad", .tor, DEFAULT_ENDPOINT_FOR_TEST));
    // Legitimate shapes still pass, on both routes.
    _ = try Plan.init("me@build.example.com", .tor, DEFAULT_ENDPOINT_FOR_TEST);
    _ = try Plan.init("abcdefghij234567.onion", .tor, DEFAULT_ENDPOINT_FOR_TEST);
    _ = try Plan.init("work-alias_2", .direct, DEFAULT_ENDPOINT_FOR_TEST);
}

const DEFAULT_ENDPOINT_FOR_TEST = socks5_client.DEFAULT_ENDPOINT;

test "the slice form carries the same options as the argv form; scp drops the ssh-only flags" {
    const t = std.testing;
    const plan = try Plan.init("work-alias", .tor, socks5_client.DEFAULT_ENDPOINT);
    var args = try plan.args(.{});

    var argv: [48:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    try args.append(&argv, &count);

    var slices: std.ArrayList([]const u8) = .empty;
    defer slices.deinit(t.allocator);
    try args.appendSlices(t.allocator, &slices);
    defer for (slices.items) |item| t.allocator.free(item);

    // One definition, two shapes: they must not drift.
    try t.expectEqual(count, slices.items.len);
    for (argv[0..count], slices.items) |a, b| try t.expectEqualStrings(std.mem.span(a.?), b);

    // scp form: `-T` there means "no strict filename checking", so the
    // ssh-only flag is dropped and every `-o` option is kept.
    var scp_args = try plan.args(.{ .tool = .scp });
    var scp: std.ArrayList([]const u8) = .empty;
    defer scp.deinit(t.allocator);
    try scp_args.appendSlices(t.allocator, &scp);
    defer for (scp.items) |item| t.allocator.free(item);
    try t.expectEqual(slices.items.len - 1, scp.items.len);
    for (scp.items) |item| try t.expect(!std.mem.eql(u8, item, "-T") and !std.mem.eql(u8, item, "-x"));
    var proxies: usize = 0;
    for (scp.items) |item| if (std.mem.startsWith(u8, item, "ProxyCommand=")) {
        proxies += 1;
    };
    try t.expectEqual(@as(usize, 1), proxies);
}

fn joinedOptions(a: std.mem.Allocator, args: *const Args) ![]const u8 {
    var buf: [Args.MAX_OPTIONS][:0]const u8 = undefined;
    const n = args.options(&buf);
    var out: std.ArrayList(u8) = .empty;
    for (buf[0..n]) |o| {
        try out.appendSlice(a, o);
        try out.append(a, ' ');
    }
    return out.items;
}

test "every leg disables X11 and keeps its own differences explicit" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const legs = [_]Leg{
        .{},
        .{ .tool = .scp },
        .{ .tty = .force, .batch = false, .keepalive = true, .clear_forwardings = false, .multiplex = true },
        .{ .forward = true, .keepalive = true, .clear_forwardings = false },
        .{ .multiplex = true },
    };
    for ([_]Route{ .direct, .tor }) |route| for (legs) |leg| {
        const plan = try Plan.init("box", route, socks5_client.DEFAULT_ENDPOINT);
        var args = try plan.args(leg);
        const text = try joinedOptions(a, &args);
        try t.expect(std.mem.indexOf(u8, text, "-o ForwardX11=no ") != null);
        try t.expect(std.mem.indexOf(u8, text, "-o ConnectTimeout=10 ") != null);
        try t.expectEqual(leg.batch, std.mem.indexOf(u8, text, "BatchMode=yes") != null);
        try t.expectEqual(leg.keepalive, std.mem.indexOf(u8, text, "ServerAliveInterval=15") != null);
        try t.expectEqual(leg.clear_forwardings, std.mem.indexOf(u8, text, "ClearAllForwardings=yes") != null);
        try t.expectEqual(leg.forward, std.mem.startsWith(u8, text, "-N "));
        if (leg.tool == .ssh) try t.expect(std.mem.indexOf(u8, text, if (leg.tty == .force) "-tt " else "-T ") != null);
        // Tor never rides a direct master, whatever the leg asks.
        if (route == .tor) try t.expect(std.mem.indexOf(u8, text, "ControlMaster=auto") == null);
    };
}

test "an unreachable host is told apart from a host that answered" {
    const t = std.testing;
    try t.expectEqualStrings("ssh: connect to host 10.255.255.1 port 22: Connection timed out", unreachableLine("Warning: noise\nssh: connect to host 10.255.255.1 port 22: Connection timed out\r\n").?);
    try t.expect(unreachableLine("ssh: connect to host box port 22: No route to host\n") != null);
    try t.expect(unreachableLine("ssh: connect to host box port 22: Connection refused\n") != null);
    try t.expect(unreachableLine("ssh: Could not resolve hostname nope: Name or service not known\n") != null);
    try t.expect(unreachableLine("Connection timed out during banner exchange\nConnection to 10.0.0.1 port 22 timed out\n") != null);
    // The host answered: auth, a missing command, nothing at all.
    try t.expect(unreachableLine("me@box: Permission denied (publickey).\n") == null);
    try t.expect(loginRefused("Welcome\nme@box: Permission denied (publickey).\n"));
    try t.expect(!loginRefused("sh: 1: /home/me/.cache/sketerm/mux/sketerm-mux-1: Permission denied\n"));
    try t.expect(!loginRefused("error: could not read ~/.cargo/env: Permission denied (os error 13)\nConnection closed by 10.1.2.3 port 22\n"));
    for ([_][]const u8{ "publickey,gssapi-keyex,gssapi-with-mic,password", "keyboard-interactive", "publickey,otp" }) |methods| {
        var buf: [128]u8 = undefined;
        try t.expect(loginRefused(try std.fmt.bufPrint(&buf, "me@box: Permission denied ({s}).\r\n", .{methods})));
    }
    try t.expect(!loginRefused("ssh: connect to host box port 22: No route to host"));
    try t.expect(!loginRefused(""));
    try t.expect(unreachableLine("sh: 1: sketerm-mux: not found\n") == null);
    try t.expect(unreachableLine("") == null);
}

test "the reason for a person is what ssh said, and never a banner" {
    const t = std.testing;
    const banner = "*** Authorized use only: all of it is recorded ***\n";
    for ([_][2][]const u8{
        .{ banner ++ "me@box.example: Permission denied (publickey,password).\r\n", "Permission denied (publickey,password)" },
        .{ "Received disconnect from 10.1.2.3 port 22:2: Too many authentication failures\nDisconnected from 10.1.2.3 port 22\n", "Too many authentication failures" },
        .{ "No ED25519 host key is known for box and you have requested strict checking.\nHost key verification failed.\n", "Host key verification failed" },
        .{ "ssh: connect to host box port 22: No route to host\r\n", "No route to host" },
        .{ "ssh: Could not resolve hostname nope: Name or service not known", "Name or service not known" },
        .{ "kex_exchange_identification: Connection closed by remote host\nConnection closed by 10.1.2.3 port 22\n", "Connection closed" },
        .{ banner ++ "bash: line 1: sketerm-mux: command not found\n", "sketerm is not installed there" },
    }) |case| try t.expectEqualStrings(case[1], reason(case[0]).?);
    try t.expect(reason(banner) == null);
    try t.expect(reason("") == null);
}

test "multiplexing uses sketerm's own ControlPath under the control dir" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    if (c.getenv("SKETERM_SSH") != null) return error.SkipZigTest;
    var tmpl = "/tmp/skcd-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&tmpl) orelse return error.SkipZigTest;
    const dir = std.mem.span(@as([*:0]u8, @ptrCast(dir_ptr)));
    defer _ = c.rmdir(dir_ptr);
    var saved: @import("../util/env.zig").Saved = .{};
    try saved.override(CONTROL_DIR_ENV, dir_ptr);
    defer saved.restore();
    const plan = try Plan.init("box", .direct, socks5_client.DEFAULT_ENDPOINT);
    var args = try plan.args(.{ .multiplex = true });
    try t.expect(args.multiplexes());
    const text = try joinedOptions(a, &args);
    try t.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, "ControlPath={s}/sketerm-%C ", .{dir})) != null);
    try t.expect(std.mem.indexOf(u8, text, "ControlMaster=auto") != null);
    // One that only rides never becomes the master.
    var rider = try plan.args(.{ .ride = true });
    const rides = try joinedOptions(a, &rider);
    try t.expect(!rider.multiplexes() and std.mem.indexOf(u8, rides, "ControlPath=") != null);
    try t.expect(std.mem.indexOf(u8, rides, "ControlMaster=no ") != null and std.mem.indexOf(u8, rides, "ControlPersist") == null);
    // A leg that does not ask stays off sketerm's master.
    var plain = try plan.args(.{});
    try t.expect(!plain.multiplexes());
    try t.expect(std.mem.indexOf(u8, try joinedOptions(a, &plain), "ControlPath") == null);
}

test "MCP host specs map onto one plan: tor: forced, ssh: and bare direct, udp: refused" {
    const t = std.testing;
    try t.expectEqual(Route.tor, (try Plan.fromSpec("tor:box", DEFAULT_ENDPOINT_FOR_TEST)).route);
    try t.expectEqualStrings("box", (try Plan.fromSpec("ssh:box", DEFAULT_ENDPOINT_FOR_TEST)).destination);
    try t.expectEqual(Route.direct, (try Plan.fromSpec("me@box", DEFAULT_ENDPOINT_FOR_TEST)).route);
    try t.expectError(error.BadDestination, Plan.fromSpec("udp:box", DEFAULT_ENDPOINT_FOR_TEST));
    try t.expectError(error.BadDestination, Plan.fromSpec("box name", DEFAULT_ENDPOINT_FOR_TEST));
}

test "route specs round-trip through their one canonical text" {
    const t = std.testing;
    const cases = [_][]const u8{
        "route:hosta#tmp-4242",
        "route:me@hosta/hostb",
        "route:a/b/c#work_1",
        "route:tor:abcdefghij234567.onion/inner#default",
        "route:[::1]/b",
    };
    for (cases) |text| {
        const r = try RouteSpec.parse(text);
        var buf: [256]u8 = undefined;
        try t.expectEqualStrings(text, try r.format(&buf));
    }
    const r = try RouteSpec.parse("route:tor:a/b#x");
    try t.expect(r.tor);
    try t.expectEqual(@as(usize, 2), r.hops().len);
    try t.expectEqualStrings("b", r.hops()[1]);
    try t.expectEqualStrings("x", r.instance.?);
}

test "route specs refuse what could not be dialed safely" {
    const t = std.testing;
    try t.expectError(error.NotARoute, RouteSpec.parse("hosta"));
    try t.expectError(error.NotRouted, RouteSpec.parse("route:hosta"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:a//b"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:a/b;rm -rf ~"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:a/$(id)"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:a/-oProxyCommand=x"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:a/udp:b"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:udp:a/b"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:a/route:b"));
    try t.expectError(error.BadHop, RouteSpec.parse("route:a/sock:b"));
    try t.expectError(error.BadInstance, RouteSpec.parse("route:a#"));
    try t.expectError(error.BadInstance, RouteSpec.parse("route:a#../x"));
    try t.expectError(error.BadInstance, RouteSpec.parse("route:a#x/y"));
    try t.expectError(error.TooManyHops, RouteSpec.parse("route:a/b/c/d/e/f/g/h/i"));
}

test "route specs never collide with the existing host specs" {
    const t = std.testing;
    for ([_][]const u8{ "box", "user@box", "udp:box", "ssh:box", "tor:box", "sock:/run/x/mux.sock", "[::1]" }) |spec| {
        try t.expect(!RouteSpec.isRoute(spec));
        try t.expectError(error.NotARoute, RouteSpec.parse(spec));
    }
    // ...and a route is never mistaken for a transport prefix or a destination.
    try t.expectEqual(Mode.auto, RemoteSpec.parse("route:a#x").mode);
    try t.expect(!validDestination("route:a#x"));
    try t.expect(!validDestination("route:a/b"));
}

test "agent locations round-trip" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("instance", try (Location{ .instance = {} }).format(&buf));
    try t.expectEqualStrings("host:me@b", try (Location{ .host = "me@b" }).format(&buf));
    try t.expectEqual(Location.instance, Location.parse("instance").?);
    try t.expectEqualStrings("b", Location.parse("host:b").?.host);
    try t.expect(Location.parse("host:") == null);
    try t.expect(Location.parse("elsewhere") == null);
}

test "watchSpec derives the route an agent is watched at" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    // Reached at host A (any transport): instance -> A#I, host:B -> A/B.
    try t.expectEqualStrings("route:a#tmp-9", try watchSpec(&buf, "a", "tmp-9", "", .instance));
    try t.expectEqualStrings("route:a/b", try watchSpec(&buf, "udp:a", "tmp-9", "", .{ .host = "b" }));
    try t.expectEqualStrings("route:a#tmp-9", try watchSpec(&buf, "ssh:a", "tmp-9", "", .instance));
    try t.expectEqualStrings("route:tor:a/b", try watchSpec(&buf, "tor:a", "x", "", .{ .host = "b" }));
    // Reached through a route: its hops are kept, its own instance is not.
    try t.expectEqualStrings("route:a/b#w", try watchSpec(&buf, "route:a/b", "w", "", .instance));
    try t.expectEqualStrings("route:a/c", try watchSpec(&buf, "route:a#x", "w", "", .{ .host = "c" }));
    // The local registry: the private socket, or the host's own daemon.
    try t.expectEqualStrings("sock:/run/u/sketerm/mcp-w/mux.sock", try watchSpec(&buf, null, "w", "/run/u/sketerm/mcp-w/mux.sock", .instance));
    try t.expectEqualStrings("b", try watchSpec(&buf, null, "w", "", .{ .host = "b" }));
    try t.expectEqualStrings("b", try watchSpec(&buf, "sock:/x/mux.sock", "w", "", .{ .host = "b" }));
    // A host an MCP accepted but a route cannot carry is refused.
    try t.expectError(error.BadHop, watchSpec(&buf, "a", "w", "", .{ .host = "b;x" }));
    try t.expectError(error.BadHop, watchSpec(&buf, null, "w", "", .{ .host = "b c" }));
    try t.expectError(error.BadInstance, watchSpec(&buf, "a", "../w", "", .instance));
    // The reached host's per-user daemon: that host itself, or the route to it.
    try t.expectEqualStrings("a", try watchSpec(&buf, "udp:a", "w", "", .user));
    try t.expectEqualStrings("tor:a", try watchSpec(&buf, "tor:a", "w", "", .user));
    try t.expectEqualStrings("route:a/b", try watchSpec(&buf, "route:a/b#w", "w", "", .user));
    try t.expect(std.mem.endsWith(u8, try watchSpec(&buf, null, "w", "", .user), "/sketerm/mux.sock"));
    try t.expect(std.mem.startsWith(u8, try watchSpec(&buf, null, "w", "", .user), "sock:"));
    var lb: [16]u8 = undefined;
    try t.expectEqualStrings("user", try (Location.parse("user").?).format(&lb));
}

test "route memo identity separates direct and Tor verification" {
    const direct = try Plan.init("alias", .direct, socks5_client.DEFAULT_ENDPOINT);
    const tor = try Plan.init("alias", .tor, socks5_client.DEFAULT_ENDPOINT);
    var direct_buf: [128]u8 = undefined;
    var tor_buf: [128]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, direct.memoKey(&direct_buf).?, tor.memoKey(&tor_buf).?));
}
