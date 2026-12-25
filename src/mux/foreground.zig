//! Which program has a session's terminal, by the name its user would call it: `nvim`, `make`,
//! `claude`. The one home of that rule, for the `.list` reply, `{{ PROGRAM }}` and `fg_signal`.
//!
//! A terminal knows a process group, not a program. Its leader may be the program, or only what
//! started it: an interpreter with a script, `sh -c`, `sudo`. `nameOf` reads a command line the
//! way a person does, and `Foreground.look` goes from a starter down to what it runs.

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");
const strz = @import("../util/strz.zig");
const shell = @import("shell.zig");

/// The longest name kept, in bytes.
pub const NAME_MAX: usize = 64;
/// How long after its last output a session is looked at once more: a shell prints the end of
/// the typed line first and only then starts the command.
pub const SETTLE_MS: i64 = 300;

/// What a process is to the terminal it stands in front of.
const Role = enum {
    program,
    /// A shell that reads its commands from the terminal.
    shell,
    /// It is there to run another program in front of itself: `sh -c`, `sudo`, `flock`.
    starter,
    /// A shell running a script file. Its name is what was typed; what it runs has the terminal
    /// only once that program took it over (raw mode), as an editor or an assistant does.
    script,
};

const Named = struct { name: []const u8, role: Role };

/// How a program that runs scripts reads its own command line: letters of its short options.
const Runner = struct {
    names: []const []const u8,
    shell: bool = false,
    /// The program text follows, or arrives on stdin: there is no script file.
    code: []const u8,
    /// The name of a module follows.
    module: []const u8 = "",
    /// An argument of the option follows.
    value: []const u8 = "",
    /// Long options an argument follows, unless written with `=`.
    long: []const []const u8 = &.{},
};

const RUNNERS = [_]Runner{
    .{ .names = &.{ "sh", "bash", "dash", "ash", "zsh", "ksh", "mksh", "csh", "tcsh", "nu", "elvish", "xonsh" }, .shell = true, .code = "cs", .value = "oO", .long = &.{ "--rcfile", "--init-file" } },
    .{ .names = &.{"fish"}, .shell = true, .code = "c", .value = "CdDfop", .long = &.{ "--init-command", "--debug", "--features", "--debug-output", "--profile" } },
    .{ .names = &.{ "python", "pypy" }, .code = "c", .module = "m", .value = "WX" },
    .{ .names = &.{ "node", "nodejs" }, .code = "ep", .value = "rC", .long = &.{ "--require", "--import", "--loader", "--conditions" } },
    .{ .names = &.{"ruby"}, .code = "e", .value = "rI" },
    .{ .names = &.{"perl"}, .code = "eE", .value = "I" },
    .{ .names = &.{"php"}, .code = "r", .value = "dc" },
    .{ .names = &.{"lua"}, .code = "e", .value = "l" },
};

const STARTERS = [_][]const u8{ "sudo", "doas", "su", "flock", "timeout", "time", "strace", "unbuffer", "dbus-run-session", "systemd-inhibit", "caffeinate" };

/// The runner called `name`, a version behind it allowed ("python3.12").
fn runnerOf(name: []const u8) ?*const Runner {
    for (&RUNNERS) |*r| for (r.names) |n| {
        if (name.len < n.len or !std.ascii.eqlIgnoreCase(name[0..n.len], n)) continue;
        if (std.mem.indexOfNone(u8, name[n.len..], "0123456789.") == null) return r;
    };
    return null;
}

/// The name and role of the process the system calls `comm`, by the NUL-separated start of its
/// command line ("" when that is unknown).
fn nameOf(comm: []const u8, argv: []const u8) Named {
    var args = std.mem.splitScalar(u8, argv, 0);
    const typed = programWord(args.first(), comm);
    const own = if (typed.len > 0) typed else programWord(comm, "");
    if (strz.contains(&STARTERS, own)) return .{ .name = own, .role = .starter };
    const r = runnerOf(own) orelse return .{ .name = own, .role = .program };
    switch (runs(r, &args)) {
        .terminal => return .{ .name = own, .role = if (r.shell) .shell else .program },
        // sketerm's own launcher is the session's shell about to start, and
        // for a list that is told in that moment nothing runs in it.
        .code => if (r.shell) return .{ .name = own, .role = if (shell.isLauncher(argv)) .shell else .starter },
        .file => |path| {
            const script = scriptName(path);
            if (r.shell) return .{ .name = script, .role = .script };
            if (std.mem.startsWith(u8, script, comm) or !renamed(comm)) return .{ .name = script, .role = .program };
        },
    }
    return .{ .name = if (renamed(comm)) programWord(comm, "") else own, .role = .program };
}

/// Whether an interpreter's process carries a name its script gave it, and not the interpreter's
/// own or that of its main thread, which is what recent node versions show.
fn renamed(comm: []const u8) bool {
    return comm.len > 0 and runnerOf(comm) == null and !std.mem.endsWith(u8, comm, "MainThread");
}

/// The program an argv[0] names: its file, without the dash of a login shell. A program may
/// write a title over it ("npm run dev", "nginx: master process"), whose first word counts.
fn programWord(argv0: []const u8, comm: []const u8) []const u8 {
    const text = if (argv0.len > 1 and argv0[0] == '-') argv0[1..] else argv0;
    const word = text[0 .. std.mem.indexOfAny(u8, text, " :") orelse text.len];
    if (std.mem.indexOfScalar(u8, word, '/') == null) return word;
    // A path with a space in it, when the system knows the file by that name too.
    const file = std.fs.path.basename(text);
    if (comm.len > 0 and std.mem.startsWith(u8, file, comm)) return file;
    return std.fs.path.basename(word);
}

const Runs = union(enum) { terminal, code, file: []const u8 };

/// What the arguments behind argv[0] make `r` run.
fn runs(r: *const Runner, args: *std.mem.SplitIterator(u8, .scalar)) Runs {
    while (args.next()) |arg| {
        if (arg.len == 0) continue;
        if (arg[0] != '-' and !(r.shell and arg[0] == '+')) return .{ .file = arg };
        if (arg.len == 1) return .code;
        if (std.mem.startsWith(u8, arg, "--")) {
            if (arg.len == 2) return if (args.next()) |f| .{ .file = f } else .terminal;
            if (std.mem.eql(u8, arg, "--command") or std.mem.startsWith(u8, arg, "--command=") or std.mem.startsWith(u8, arg, "--eval") or std.mem.startsWith(u8, arg, "--print")) return .code;
            if (strz.contains(r.long, arg)) _ = args.next();
            continue;
        }
        for (arg[1..], 2..) |letter, rest| {
            const takes = std.mem.indexOfScalar(u8, r.value, letter) != null;
            const module = std.mem.indexOfScalar(u8, r.module, letter) != null;
            if (std.mem.indexOfScalar(u8, r.code, letter) != null) return .code;
            if (!takes and !module) continue;
            const value = if (rest < arg.len) arg[rest..] else args.next() orelse return .terminal;
            if (module) return .{ .file = value };
            break;
        }
    }
    return .terminal;
}

/// What a script is called: its file, or its package when the file has a name every package
/// uses ("cli.js" in `@anthropic-ai/claude-code`, whose program is `claude`).
fn scriptName(path: []const u8) []const u8 {
    const file = std.fs.path.basename(path);
    const stem = file[0 .. std.mem.lastIndexOfScalar(u8, file, '.') orelse file.len];
    if (!strz.contains(&.{ "cli", "index", "main", "bin" }, stem)) return file;
    const root = "/node_modules/";
    const at = std.mem.lastIndexOf(u8, path, root) orelse return file;
    var parts = std.mem.splitScalar(u8, path[at + root.len ..], '/');
    var package = parts.first();
    if (std.mem.startsWith(u8, package, "@")) package = parts.next() orelse return file;
    for ([_][]const u8{ "-cli", "-code" }) |end| {
        if (package.len > end.len and std.mem.endsWith(u8, package, end)) return package[0 .. package.len - end.len];
    }
    return if (package.len > 0) package else file;
}

/// One process as it was read, kept so that its command line is not read again.
const Seen = struct {
    pid: c.pid_t = 0,
    started: u64 = 0,
    image: u64 = 0,
    comm_buf: [NAME_MAX]u8 = undefined,
    comm_len: u8 = 0,
    name_buf: [NAME_MAX]u8 = undefined,
    name_len: u8 = 0,
    role: Role = .program,
    /// Read twice: the first time may fall between a shell's fork and the exec, when the new
    /// process still shows the shell's own command line.
    sure: bool = false,

    fn name(self: *const Seen) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Who has a session's terminal, for judging what is printed on it (`shellcommand.zig`).
pub const Front = union(enum) {
    /// The session's own shell, one that reads its commands from the terminal.
    shell,
    /// What the own shell started, by the process group it gave that job; the same one while a
    /// shell inside the job runs jobs of its own. The session's first process when that is no
    /// shell.
    job: c.pid_t,
    unknown,
};

/// What stands in front on one session's terminal, as last looked at.
pub const Foreground = struct {
    name_buf: [NAME_MAX]u8 = undefined,
    name_len: u8 = 0,
    /// The session's own shell waits for a command.
    at_prompt: bool = false,
    /// Monotonic ms of the last look; 0 = never.
    looked_ms: i64 = 0,
    seen: [8]Seen = @splat(.{}),
    next_seen: usize = 0,

    /// The program in front, the session's own shell included; "" = unknown.
    pub fn name(self: *const Foreground) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// The program that keeps the session busy: "" while its own shell waits for a command.
    pub fn program(self: *const Foreground) []const u8 {
        return if (self.at_prompt) "" else self.name();
    }

    /// Whether the last look came late enough after the output of `activity_ms` to have seen
    /// what that output announced.
    pub fn settled(self: *const Foreground, activity_ms: i64) bool {
        return self.looked_ms >= activity_ms + SETTLE_MS;
    }

    /// Look again at the terminal behind `master_fd`, whose session began with process `child`.
    /// @return whether the answer changed.
    pub fn look(self: *Foreground, master_fd: c_int, child: c.pid_t, now_ms: i64) bool {
        self.looked_ms = now_ms;
        var found = Seen{};
        const at_prompt = self.find(master_fd, child, &found);
        if (at_prompt == self.at_prompt and std.mem.eql(u8, found.name(), self.name())) return false;
        self.at_prompt = at_prompt;
        self.name_buf = found.name_buf;
        self.name_len = found.name_len;
        return true;
    }

    /// Who has the terminal behind `master_fd` right now, in a session that began with `child`.
    pub fn front(self: *Foreground, master_fd: c_int, child: c.pid_t) Front {
        if (master_fd < 0) return .unknown;
        const pgrp = c.tcgetpgrp(master_fd);
        if (pgrp <= 0) return .unknown;
        if (pgrp != child) return .{ .job = jobOf(child, pgrp) };
        const own = self.read(child) orelse return .unknown;
        return if (own.role == .shell) .shell else .{ .job = child };
    }

    /// The process that names what is in front, into `found` (left empty when unknown).
    /// @return whether it is the session's own shell, waiting.
    fn find(self: *Foreground, master_fd: c_int, child: c.pid_t, found: *Seen) bool {
        if (master_fd < 0) return false;
        const pgrp = c.tcgetpgrp(master_fd);
        if (pgrp <= 0) return false;
        var pid = pgrp;
        found.* = self.read(pid) orelse blk: {
            // `git log | less` once git has ended.
            pid = livingMember(child, pgrp) orelse return false;
            break :blk self.read(pid) orelse return false;
        };
        if (found.role == .shell) return pid == child;
        var at = found.*;
        for (0..self.seen.len) |_| {
            switch (at.role) {
                .program => {
                    found.* = at;
                    break;
                },
                // `sudo -i`: the starter says more than the shell it opened.
                .shell => break,
                .script => if (!rawMode(master_fd)) break,
                .starter => {},
            }
            pid = newestChild(pid) orelse break;
            at = self.read(pid) orelse break;
        }
        return false;
    }

    /// `pid` as it is now; null when it ended.
    fn read(self: *Foreground, pid: c.pid_t) ?Seen {
        const brief = platform.briefOf(pid) orelse return null;
        if (brief.ended) return null;
        const slot = for (&self.seen) |*s| {
            if (s.pid == pid) break s;
        } else blk: {
            self.next_seen = (self.next_seen + 1) % self.seen.len;
            break :blk &self.seen[self.next_seen];
        };
        const again = slot.pid == pid and slot.started == brief.started and slot.image == brief.image and
            std.mem.eql(u8, slot.comm_buf[0..slot.comm_len], brief.name());
        if (again and slot.sure) return slot.*;
        var argv_buf: [4096]u8 = undefined;
        const argv = if (brief.stuck) "" else platform.argvStartOfPid(pid, &argv_buf) orelse "";
        const named = nameOf(brief.name(), argv);
        slot.* = .{ .pid = pid, .started = brief.started, .image = brief.image, .role = named.role, .sure = again and !brief.stuck };
        slot.comm_len = @intCast(brief.name().len);
        @memcpy(slot.comm_buf[0..slot.comm_len], brief.name());
        slot.name_len = @intCast(strz.displayText(&slot.name_buf, strz.clipUtf8(named.name, NAME_MAX)).len);
        return slot.*;
    }
};

/// Whether process `pid` is the program called `name`, by the rule for what is in front.
pub fn runsProgram(pid: c.pid_t, name: []const u8) bool {
    var fg = Foreground{};
    const seen = fg.read(pid) orelse return false;
    return seen.role == .program and std.mem.eql(u8, seen.name(), name);
}

/// Whether a program reads this terminal key by key, as every full-screen one does, and a shell
/// while a line is typed at its prompt.
pub fn rawMode(master_fd: c_int) bool {
    var tio: c.struct_termios = undefined;
    if (c.tcgetattr(master_fd, &tio) != 0) return false;
    return tio.c_lflag & @as(@TypeOf(tio.c_lflag), @intCast(c.ICANON)) == 0;
}

/// The group of the job of `child` that group `pgrp` belongs to; `pgrp` itself when the way up
/// to `child` is not known.
fn jobOf(child: c.pid_t, pgrp: c.pid_t) c.pid_t {
    var pid = pgrp;
    for (0..32) |_| {
        const b = platform.briefOf(pid) orelse {
            if (pid != pgrp) break;
            pid = livingMember(child, pgrp) orelse break;
            continue;
        };
        if (b.parent == child) return b.pgrp;
        if (b.parent <= 1) break;
        pid = b.parent;
    }
    return pgrp;
}

/// The child `pid` started last: a shell waits for the command it runs in front, so that one is
/// the newest.
fn newestChild(pid: c.pid_t) ?c.pid_t {
    var kids: [64]c.pid_t = undefined;
    var newest: ?c.pid_t = null;
    var started: u64 = 0;
    for (platform.childrenOf(pid, &kids)) |kid| {
        const b = platform.briefOf(kid) orelse continue;
        if (b.ended or b.started < started) continue;
        newest = kid;
        started = b.started;
    }
    return newest;
}

/// The newest living process of group `pgrp` below `root`: a job's leader is its first process
/// and may end before the rest.
fn livingMember(root: c.pid_t, pgrp: c.pid_t) ?c.pid_t {
    var queue: [64]c.pid_t = undefined;
    queue[0] = root;
    var queued: usize = 1;
    var next: usize = 0;
    var newest: ?c.pid_t = null;
    var started: u64 = 0;
    while (next < queued) : (next += 1) {
        var kids: [64]c.pid_t = undefined;
        for (platform.childrenOf(queue[next], &kids)) |kid| {
            const b = platform.briefOf(kid) orelse continue;
            if (!b.ended and b.pgrp == pgrp and b.started >= started) {
                newest = kid;
                started = b.started;
            }
            if (queued == queue.len) continue;
            queue[queued] = kid;
            queued += 1;
        }
    }
    return newest;
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

fn expectNamed(name: []const u8, role: Role, comm: []const u8, argv: []const u8) !void {
    const got = nameOf(comm, argv);
    errdefer std.debug.print("comm '{s}', argv '{s}' gave '{s}' ({s})\n", .{ comm, argv, got.name, @tagName(got.role) });
    try t.expectEqualStrings(name, got.name);
    try t.expectEqual(role, got.role);
}

test "a program is called what was typed: its file, not its path, dash, title or cut-off name" {
    try expectNamed("nvim", .program, "nvim", "nvim\x00src/main.zig\x00");
    try expectNamed("make", .program, "make", "/usr/bin/make\x00-j8\x00");
    try expectNamed("startplasma-wayland", .program, "startplasma-way", "/usr/bin/startplasma-wayland\x00");
    // A title written over the command line, and one only the system shows.
    try expectNamed("npm", .program, "npm run dev", "npm run dev\x00\x00\x00");
    try expectNamed("nginx", .program, "nginx", "nginx: master process /usr/sbin/nginx\x00");
    try expectNamed("tmux", .program, "tmux: client", "tmux\x00attach\x00");
    // macOS lists the file behind a link: here one named for its version.
    try expectNamed("claude", .program, "2.1.354", "claude\x00--resume\x00");
    try expectNamed("My App", .program, "My App", "/Applications/My App.app/Contents/MacOS/My App\x00");
    try expectNamed("chrome", .program, "chrome", "/opt/chrome/chrome --type=gpu --dir=/a/b\x00");
    // No command line: another user's, a stuck process, or an empty argv[0].
    try expectNamed("htop", .program, "htop", "");
    try expectNamed("tmux", .program, "tmux: server", "\x00");
    try expectNamed("", .program, "", "");
}

test "a shell is a shell only while it reads from the terminal" {
    try expectNamed("fish", .shell, "fish", "/bin/fish\x00");
    try expectNamed("zsh", .shell, "zsh", "-zsh\x00");
    try expectNamed("bash", .shell, "bash", "bash\x00--rcfile\x00/usr/share/sketerm/shim.bash\x00-i\x00");
    try expectNamed("bash", .shell, "bash", "bash\x00-o\x00vi\x00+O\x00extglob\x00");
    try expectNamed("fish", .shell, "fish", "fish\x00-C\x00cd /srv\x00--init-command=ls\x00");
    try expectNamed("sh", .shell, "sh", "");
    // A command to run: what matters is what it starts.
    try expectNamed("sh", .starter, "sh", "/bin/sh\x00-c\x00make -j8\x00");
    try expectNamed("sh", .shell, "sh", shell.remote_login_argv[0] ++ "\x00-c\x00" ++ shell.remote_login_argv[2]);
    try expectNamed("bash", .starter, "bash", "bash\x00-lc\x00claude; bash\x00");
    try expectNamed("fish", .starter, "fish", "fish\x00--command=htop\x00");
    try expectNamed("bash", .starter, "bash", "bash\x00-s\x00stable\x00");
    // A script file is called by its name, however it was started.
    try expectNamed("deploy.sh", .script, "deploy.sh", "/bin/bash\x00./deploy.sh\x00--fast\x00");
    try expectNamed("deploy.sh", .script, "bash", "bash\x00-eo\x00pipefail\x00tools/deploy.sh\x00");
    try expectNamed("claude-container", .script, "bash", "bash\x00/home/u/bin/claude-container\x00zenit\x00--proxy\x00");
    try expectNamed("run", .script, "sh", "sh\x00--\x00run\x00");
}

test "an interpreter is called by its script, its module, or the name the script gave itself" {
    try expectNamed("manage.py", .program, "python3", "python3\x00-u\x00manage.py\x00runserver\x00");
    try expectNamed("mitmdump", .program, "mitmdump", "/usr/bin/python\x00/usr/sbin/mitmdump\x00-s\x00x.py\x00");
    try expectNamed("very-long-script-name", .program, "very-long-scrip", "/usr/bin/python3\x00/opt/very-long-script-name\x00");
    try expectNamed("http.server", .program, "python3.12", "python3.12\x00-Im\x00http.server\x00");
    try expectNamed("app.py", .program, "Python", "/opt/homebrew/bin/python3\x00-W\x00ignore\x00app.py\x00");
    try expectNamed("python3", .program, "python3", "python3\x00-c\x00print(1)\x00");
    try expectNamed("python3", .program, "python3", "python3\x00");
    // node names its main thread, so the system's name says nothing.
    try expectNamed("eslint", .program, "MainThread", "node\x00/usr/bin/eslint\x00src\x00");
    try expectNamed("server.js", .program, "node-MainThread", "node\x00--inspect\x00-r\x00dotenv/config\x00server.js\x00");
    try expectNamed("node", .program, "MainThread", "node\x00-e\x001+1\x00");
    try expectNamed("node", .program, "node", "node\x00--print\x00process.pid\x00");
    try expectNamed("irb", .program, "ruby", "/usr/bin/ruby\x00/usr/bin/irb\x00");
    try expectNamed("ack", .program, "perl", "perl\x00-I\x00lib\x00/usr/bin/ack\x00TODO\x00");
}

test "claude reads claude, natively and under node" {
    try expectNamed("claude", .program, "claude", "claude\x00--resume\x00");
    try expectNamed("claude", .program, "claude", "/home/u/.local/share/claude/versions/2.1.354/claude\x00");
    // Started through its link, through its file, and once it wrote its title.
    try expectNamed("claude", .program, "MainThread", "node\x00/usr/bin/claude\x00");
    try expectNamed("claude", .program, "node", "node\x00/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js\x00--resume\x00");
    try expectNamed("claude", .program, "claude", "node\x00/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js\x00");
    try expectNamed("gemini", .program, "node", "node\x00/usr/lib/node_modules/@google/gemini-cli/dist/index.js\x00");
    // A file every package has says nothing only inside a package.
    try expectNamed("index.js", .program, "node", "node\x00src/index.js\x00");
}

test "a starter is looked through" {
    try expectNamed("sudo", .starter, "sudo", "sudo\x00nvim\x00/etc/fstab\x00");
    try expectNamed("flock", .starter, "flock", "flock\x00--shared\x00/tmp/l\x00claude\x00");
}

test "a name that is no UTF-8, or longer than is kept, stays text" {
    var fg = Foreground{};
    const long = "a" ++ @import("../util/repeat.zig").repeat("\u{e9}", 40).*;
    fg.name_len = @intCast(strz.displayText(&fg.name_buf, strz.clipUtf8(long, NAME_MAX)).len);
    try t.expectEqual(@as(usize, 63), fg.name().len);
    try t.expect(std.unicode.utf8ValidateSlice(fg.name()));
}

/// A session's worth of terminal: `argv` on a pty of its own.
const TestTerminal = struct {
    master: c_int,
    child: c.pid_t,
    fg: Foreground = .{},

    fn start(argv: []const ?[*:0]const u8) !TestTerminal {
        var args: [8:null]?[*:0]const u8 = @splat(null);
        @memcpy(args[0..argv.len], argv);
        var master: c_int = undefined;
        // forkpty makes the child lead a session on the pty, so its group is the one in front.
        const pid = c.forkpty(&master, null, null, null);
        if (pid < 0) return error.SkipZigTest;
        if (pid == 0) {
            platform.defaultSignals();
            _ = c.execvp(args[0].?, @ptrCast(&args));
            c._exit(127);
        }
        return .{ .master = master, .child = pid };
    }

    fn stop(self: *TestTerminal) void {
        _ = c.close(self.master);
        _ = c.kill(-self.child, c.SIGKILL);
        _ = c.kill(self.child, c.SIGKILL);
        _ = c.waitpid(self.child, null, 0);
    }

    fn front(self: *TestTerminal) Front {
        return self.fg.front(self.master, self.child);
    }

    fn say(self: *TestTerminal, line: []const u8) !void {
        try t.expectEqual(@as(isize, @intCast(line.len)), c.write(self.master, line.ptr, line.len));
    }

    /// Look until the answer is `program` at two looks in a row, as a session is looked at.
    fn expectProgram(self: *TestTerminal, program: []const u8, at_prompt: bool) !void {
        var same: u32 = 0;
        for (0..500) |i| {
            _ = self.fg.look(self.master, self.child, @intCast(i));
            same = if (std.mem.eql(u8, self.fg.program(), program) and self.fg.at_prompt == at_prompt) same + 1 else 0;
            if (same == 2) return;
            _ = c.usleep(10_000);
        }
        std.debug.print("in front: '{s}' (at_prompt {}), wanted '{s}'\n", .{ self.fg.name(), self.fg.at_prompt, program });
        return error.TestExpectedProgram;
    }
};

test "a command that is the whole session is in front of itself" {
    if (!platform.is_linux) return error.SkipZigTest;
    var term = try TestTerminal.start(&.{ "sleep", "30" });
    defer term.stop();
    try term.expectProgram("sleep", false);
    try t.expectEqualStrings("sleep", term.fg.name());
    try t.expect(runsProgram(term.child, "sleep"));
    try t.expect(!runsProgram(term.child, "claude") and !runsProgram(0, "sleep"));
}

/// Kernels without CONFIG_PROC_CHILDREN name the starter only.
fn childrenKnown() bool {
    var path: [64:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&path, "/proc/self/task/{d}/children", .{c.getpid()}, 0) catch return false;
    return c.access(z.ptr, c.F_OK) == 0;
}

test "a shell shows its command, then nothing at its prompt again; a starter and a script show theirs" {
    if (!platform.is_linux or !childrenKnown()) return error.SkipZigTest;
    var term = try TestTerminal.start(&.{ "/bin/sh", "-i" });
    defer term.stop();
    try term.expectProgram("", true);
    try t.expectEqualStrings("sh", term.fg.name());
    try term.say("sleep 30\n");
    try term.expectProgram("sleep", false);
    try term.say("\x03");
    try term.expectProgram("", true);
    // The `;` keeps the inner shell from turning into its last command.
    try term.say("sh -c 'sleep 30; :'\n");
    try term.expectProgram("sleep", false);
    try term.say("\x03");
    try term.expectProgram("", true);
    // The leader of this job ends at once.
    try term.say("true | sleep 30\n");
    try term.expectProgram("sleep", false);
    try term.say("\x03");
    try term.expectProgram("", true);
}

test "a shell that replaces itself is no shell at its prompt any more, also under its own name" {
    if (!platform.is_linux or !childrenKnown()) return error.SkipZigTest;
    var term = try TestTerminal.start(&.{ "/bin/sh", "-i" });
    defer term.stop();
    try term.expectProgram("", true);
    try term.say("exec sh -c 'sleep 30; :'\n");
    try term.expectProgram("sleep", false);
}

test "a job is the one the session's own shell started, whatever runs inside it" {
    if (!platform.is_linux or !childrenKnown()) return error.SkipZigTest;
    var term = try TestTerminal.start(&.{ "/bin/sh", "-i" });
    defer term.stop();
    try term.expectProgram("", true);
    try t.expectEqual(Front.shell, term.front());
    // A shell in the shell gives its own jobs groups of their own.
    try term.say("sh -i\n");
    try term.expectProgram("sh", false);
    const inside = term.front();
    try t.expect(inside == .job and inside.job != term.child);
    try term.say("sleep 30\n");
    try term.expectProgram("sleep", false);
    try t.expect(c.tcgetpgrp(term.master) != inside.job);
    try t.expectEqual(inside, term.front());
    try term.say("\x03");
    try term.expectProgram("sh", false);
    try term.say("exit\n");
    try term.expectProgram("", true);
    try t.expectEqual(Front.shell, term.front());
    // The leader of this job ends at once.
    try term.say("true | sleep 30\n");
    try term.expectProgram("sleep", false);
    try t.expectEqual(Front{ .job = c.tcgetpgrp(term.master) }, term.front());
    try term.say("\x03");
    try term.expectProgram("", true);
    // The shell became the program.
    try term.say("exec sleep 30\n");
    try term.expectProgram("sleep", false);
    try t.expectEqual(Front{ .job = term.child }, term.front());
    try t.expectEqual(Front.unknown, term.fg.front(-1, term.child));
}

test "a script goes by its own name until a program takes the terminal over" {
    if (!platform.is_linux or !childrenKnown()) return error.SkipZigTest;
    var path_buf: [64:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/sk-front-{d}", .{c.getpid()}, 0);
    const text = "head -n1 >/dev/null; stty raw; sleep 30; :\n";
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o700));
    try t.expect(fd >= 0);
    defer _ = c.unlink(path.ptr);
    try t.expectEqual(@as(isize, text.len), c.write(fd, text, text.len));
    _ = c.close(fd);
    var term = try TestTerminal.start(&.{ "/bin/sh", path.ptr });
    defer term.stop();
    try term.expectProgram(std.fs.path.basename(path), false);
    try term.say("\n");
    try term.expectProgram("sleep", false);
}

test "no terminal and an ended session have no program" {
    var fg = Foreground{};
    try t.expect(!fg.look(-1, 0, 5));
    try t.expectEqualStrings("", fg.program());
    // A pipe is no terminal.
    var fds: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    try t.expect(!fg.look(fds[0], c.getpid(), 1000));
    try t.expect(fg.settled(700) and !fg.settled(701));
}
