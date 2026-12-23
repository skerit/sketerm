//! The command line typed at the prompt of a session's own shell that still runs. It is typed
//! again into a new shell after a restart, so a wrong one is worse than none.
//!
//! Shells announce it with the marks they print around a command (OSC 133, OSC 633). Any program
//! can print those: a shell inside the shell, the far side of ssh, a log on screen, and Claude
//! Code at each turn. A mark does not say who printed it, but the terminal knows who is in
//! front, so marks are only collected as they are read, and judged together (`judge`) once
//! nothing is left to read. What decides then is what a shell cannot do: start a command without
//! showing its prompt before. Where that leaves two readings the command counts as unknown until
//! the shell shows its prompt again.

const std = @import("std");
const c = @import("../c.zig").c;
const percent = @import("../util/percent.zig");
const shellquote = @import("../util/shellquote.zig");
const Front = @import("foreground.zig").Front;

/// The longest command line kept, in bytes. A longer one is not known: half a command is another
/// command.
pub const LINE_MAX: usize = 1024;

const Line = struct {
    buf: [LINE_MAX]u8 = undefined,
    len: usize = 0,

    fn text(self: *const Line) []const u8 {
        return self.buf[0..self.len];
    }

    /// The line a mark carries as `value`, by the shell family's way of writing it; empty when
    /// that is malformed, too long, or no text to type.
    fn decoded(value: []const u8, how: enum { url, quoted, escaped }) Line {
        var out = Line{};
        const got = switch (how) {
            .url => unescape(&out.buf, value, '%', percentByte),
            .quoted => shellquote.unquote(&out.buf, value),
            .escaped => unescape(&out.buf, value, '\\', backslashByte),
        } orelse return out;
        if (typable(got)) out.len = got.len;
        return out;
    }
};

/// Whether `text` can be typed at a prompt and mean itself: no control character but the ends of
/// lines and the tabs of a pasted command.
fn typable(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        '\t', '\n' => {},
        0...8, 11...31, 0x7f...0x9f => return false,
        else => {},
    };
    return true;
}

const Escape = struct { byte: u8, len: usize };

/// `text` with every escape that starts with `lead` read by `one`; null when one is malformed or
/// `out` is too small.
fn unescape(out: []u8, text: []const u8, lead: u8, one: *const fn ([]const u8) ?Escape) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        const e: Escape = if (text[i] == lead) one(text[i..]) orelse return null else .{ .byte = text[i], .len = 1 };
        if (n == out.len) return null;
        out[n] = e.byte;
        i += e.len;
    }
    return out[0..n];
}

fn percentByte(s: []const u8) ?Escape {
    return .{ .byte = percent.escapedByte(s) orelse return null, .len = 3 };
}

/// VS Code's: `\\`, and `\x3b` for what would end the mark.
fn backslashByte(s: []const u8) ?Escape {
    if (s.len < 2) return null;
    if (s[1] == '\\') return .{ .byte = '\\', .len = 2 };
    if (s.len < 4 or s[1] != 'x') return null;
    return .{ .byte = std.fmt.parseInt(u8, s[2..4], 16) catch return null, .len = 4 };
}

/// The marks read since the last judgement, as far as it asks for them.
const Marks = struct {
    any: bool = false,
    /// The first one was a prompt, or the end of a command.
    prompt_first: bool = false,
    /// So was the last one; `ready`: it was a prompt.
    prompt_last: bool = false,
    ready: bool = false,
    /// Commands that began, and the line of the first.
    commands: usize = 0,
    line: Line = .{},
};

/// A command that was suspended, so that `fg` is known by it.
const Parked = struct { job: c.pid_t = 0, line: Line = .{} };

pub const ShellCommand = struct {
    /// The shell waits for a command. Otherwise something runs, or it is not known what does.
    at_prompt: bool = false,
    /// What runs, "" = nothing, or not known.
    line: Line = .{},
    /// The job last seen in front since `line` began or the prompt came, as `Front` names it.
    job: c.pid_t = 0,
    /// Something was typed that the shell may not have taken yet.
    touched: bool = false,
    /// Lines typed at this prompt.
    typed: usize = 0,
    parked: Parked = .{},
    marks: Marks = .{},
    /// The line OSC 633 ; E gave for the command mark that follows it.
    announced: Line = .{},

    /// The command line that runs, "" = none, or not known.
    pub fn text(self: *const ShellCommand) []const u8 {
        return self.line.text();
    }

    /// Input for the terminal from a person or a client, not the terminal's own answers.
    pub fn input(self: *ShellCommand, bytes: []const u8) void {
        self.touched = true;
        if (self.at_prompt and self.job == 0) self.typed +|= std.mem.count(u8, bytes, "\r") + std.mem.count(u8, bytes, "\n");
    }

    /// Collect the mark in `osc`, the body of any OSC the terminal received.
    pub fn read(self: *ShellCommand, osc: []const u8) void {
        const vscode = std.mem.startsWith(u8, osc, "633;");
        if (!vscode and !std.mem.startsWith(u8, osc, "133;")) return;
        const body = osc[4..];
        if (body.len == 0 or (body.len > 1 and body[1] != ';')) return;
        const options = if (body.len > 2) body[2..] else "";
        const m = &self.marks;
        switch (body[0]) {
            'A', 'D' => {
                if (!m.any) m.prompt_first = true;
                m.any = true;
                m.prompt_last = true;
                m.ready = body[0] == 'A';
                self.announced.len = 0;
            },
            'C' => {
                const line = lineOf(options) orelse self.announced;
                self.announced.len = 0;
                // Without a prompt in between it is the same start, told in the other dialect.
                if (m.commands == 0 or m.prompt_last) m.commands += 1;
                if (m.commands == 1 and m.line.len == 0) m.line = line;
                m.any = true;
                m.prompt_last = false;
            },
            // `E;<line>;<nonce>`: a `;` of the line itself is escaped.
            'E' => if (vscode) {
                self.announced = .decoded(options[0 .. std.mem.indexOfScalar(u8, options, ';') orelse options.len], .escaped);
            },
            else => {},
        }
    }

    /// Marks wait for `judge`.
    pub fn unjudged(self: *const ShellCommand) bool {
        return self.marks.any;
    }

    /// Decide what the marks read since the last call say. All that was printed before `front`
    /// was looked up must have been read: what put a job in front is then among the marks.
    pub fn judge(self: *ShellCommand, front: Front) void {
        const m = &self.marks;
        defer m.* = .{};
        if (!m.any) return;
        const job: c.pid_t = switch (front) {
            .shell => 0,
            .job => |j| j,
            .unknown => return self.forget(0),
        };
        if (job == 0 and m.prompt_last) return self.over(m.ready);
        if (self.at_prompt) self.judgeAtPrompt(m, job) else self.judgeRunning(m, job);
    }

    /// The shell was at its prompt, where it starts nothing until a line is typed.
    fn judgeAtPrompt(self: *ShellCommand, m: *const Marks, job: c.pid_t) void {
        // A line typed ahead counts as well, but only with the shell seen in front.
        const taken = self.job == 0 and (self.typed > 0 or (job == 0 and self.touched));
        if (m.commands == 0 or !taken) {
            // They come from the background, or from what a key of the line editor put in front.
            if (job == 0) return;
            return if (job == self.parked.job) self.adopt(job) else self.forget(job);
        }
        // One line makes one command, so what follows it is not the shell's.
        if (m.commands == 1 or self.typed == 1) self.begin(&m.line, job) else self.forget(job);
    }

    /// `line` was running, and what runs can print marks too.
    fn judgeRunning(self: *ShellCommand, m: *const Marks, job: c.pid_t) void {
        if (job != 0 and job == self.job) return;
        // With its first or its next job in front it still is the same line that runs, when the
        // shell cannot have started another: nobody typed one, or it did not come back to its
        // prompt and say so.
        const same = !self.touched or
            (job != 0 and (m.commands == 0 or (m.commands == 1 and !m.prompt_first and self.job == 0)));
        if (!same) return self.forget(job);
        if (job != 0) self.adopt(job);
    }

    /// The terminal was looked at while no mark waited, and no output either. `editing`: the own
    /// shell reads a line key by key, which it does at its prompt only.
    pub fn look(self: *ShellCommand, front: Front, editing: bool) void {
        switch (front) {
            // At the prompt it is what a key put there, or a line runs that no mark told of: this
            // shell does not tell.
            .job => |j| if (self.at_prompt and self.typed > 0 and j != self.parked.job) self.forget(j) else self.adopt(j),
            // It lost its marks: `exec bash --norc`, a prompt that was replaced.
            .shell => if (self.at_prompt) {
                self.job = 0;
            } else if (editing) self.forget(0),
            .unknown => {},
        }
    }

    /// The shell started `line`.
    fn begin(self: *ShellCommand, line: *const Line, job: c.pid_t) void {
        self.at_prompt = false;
        // Of more than one line, or of one that was typed before the prompt, some may be left.
        self.touched = self.typed != 1;
        // What it brings back is worth more: see `adopt`.
        if (resumes(line.text())) self.line.len = 0 else self.line = line.*;
        self.job = 0;
        if (job != 0) self.adopt(job);
    }

    /// `job` is in front: one that was suspended is known by the line it began with.
    fn adopt(self: *ShellCommand, job: c.pid_t) void {
        self.job = job;
        if (job != self.parked.job) return;
        self.at_prompt = false;
        self.line = self.parked.line;
        self.parked.job = 0;
    }

    /// What ran is over; `ready`: the shell shows its prompt.
    fn over(self: *ShellCommand, ready: bool) void {
        if (self.line.len > 0 and suspended(self.job)) self.parked = .{ .job = self.job, .line = self.line };
        if (!suspended(self.parked.job)) self.parked.job = 0;
        self.line.len = 0;
        self.job = 0;
        self.typed = 0;
        self.at_prompt = ready;
    }

    /// What runs, if anything does, is not known until the shell shows its prompt.
    fn forget(self: *ShellCommand, job: c.pid_t) void {
        self.at_prompt = false;
        self.line.len = 0;
        self.job = job;
    }
};

/// The command line among a command mark's options, in the way fish and kitty write it; null
/// when the mark carries none.
fn lineOf(options: []const u8) ?Line {
    if (std.mem.startsWith(u8, options, "cmdline_url=")) {
        const rest = options["cmdline_url=".len..];
        const end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
        // Only another option may follow; a `;` that was not escaped cut the line.
        return if (end == rest.len or isOption(rest[end + 1 ..])) .decoded(rest[0..end], .url) else .{};
    }
    // `%q` leaves a `;` in it, so it takes the rest.
    if (std.mem.startsWith(u8, options, "cmdline=")) return .decoded(options["cmdline=".len..], .quoted);
    return null;
}

fn isOption(s: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, s, '=') orelse return false;
    for (s[0..eq]) |b| if (!std.ascii.isAlphabetic(b) and b != '_') return false;
    return eq > 0;
}

/// Whether the line only brings a suspended job back, which a new shell has none of.
fn resumes(line: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, line, " \t\n");
    const first = words.next() orelse return false;
    return first[0] == '%' or std.mem.eql(u8, first, "fg");
}

/// Whether `job`, which no longer has the terminal, did not end. The session's first process is
/// not suspended: it became the shell that shows the prompt.
fn suspended(job: c.pid_t) bool {
    if (job <= 0 or c.getsid(job) == job) return false;
    return c.kill(-job, 0) == 0 or std.posix.errno(@as(c_int, -1)) == .PERM;
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

/// The line that the mark `osc` carries.
fn told(osc: []const u8) []const u8 {
    const S = struct {
        var cmd: ShellCommand = .{};
    };
    S.cmd = .{};
    S.cmd.read(osc);
    return S.cmd.marks.line.text();
}

test "a command mark carries its line the way fish, kitty and VS Code write it" {
    try t.expectEqualStrings("echo 'a b' | cat", told("133;C;cmdline_url=echo%20%27a%20b%27%20%7C%20cat"));
    try t.expectEqualStrings("for i in 1 2\ndo echo $i\ndone", told("133;C;cmdline_url=for%20i%20in%201%202%0Ado%20echo%20%24i%0Adone"));
    try t.expectEqualStrings("caf\u{e9} \u{2713}", told("133;C;cmdline_url=caf%C3%A9%20%E2%9C%93;aid=7"));
    try t.expectEqualStrings("a; b 100%", told("133;C;cmdline=a\\;\\ b\\ 100%"));
    try t.expectEqualStrings("if x\n\ty\nfi", told("133;C;cmdline=$'if x\\n\\ty\\nfi'"));
    try t.expectEqualStrings("", told("133;C"));
    try t.expectEqualStrings("", told("133;C;aid=7"));

    var cmd = ShellCommand{};
    cmd.read("633;E;echo a\\x3b echo \\\\n\\x0aexit;nonce");
    try t.expect(!cmd.unjudged());
    cmd.read("633;C");
    try t.expectEqualStrings("echo a; echo \\n\nexit", cmd.marks.line.text());
    // It belongs to one command only.
    cmd.marks = .{};
    cmd.read("633;C");
    try t.expectEqualStrings("", cmd.marks.line.text());
    cmd.read("633;D;0");
    cmd.read("633;C");
    try t.expectEqual(@as(usize, 2), cmd.marks.commands);
    // A shell that marks in both ways starts one command, whichever mark names it.
    cmd = .{};
    for ([_][]const u8{ "133;C", "633;E;make;n", "633;C" }) |mark| cmd.read(mark);
    try t.expectEqual(@as(usize, 1), cmd.marks.commands);
    try t.expectEqualStrings("make", cmd.marks.line.text());
}

test "a line that could not be typed again as it was is not known" {
    const fits = "x" ++ &@as([LINE_MAX - 1:0]u8, @splat('y'));
    try t.expectEqualStrings(fits, told("133;C;cmdline_url=" ++ fits));
    try t.expectEqualStrings(fits, told("133;C;cmdline=" ++ fits));
    for ([_][]const u8{
        // Too long, which is never cut.
        "133;C;cmdline_url=" ++ fits ++ "z",
        "133;C;cmdline=" ++ fits ++ "z",
        // Control characters, DEL and the C1 set.
        "133;C;cmdline_url=ls%1B%5B2J",
        "133;C;cmdline_url=ls%0D",
        "133;C;cmdline_url=ls%00",
        "133;C;cmdline_url=ls%7F",
        "133;C;cmdline_url=ls%C2%9B2J",
        "133;C;cmdline=$'ls\\E[2J'",
        // No text, or half an escape.
        "133;C;cmdline_url=cat%20%FF",
        "133;C;cmdline_url=100%",
        "133;C;cmdline_url=100%zz",
        "133;C;cmdline_url=cat log; rm x",
        "133;C;cmdline=ls -l",
        "133;C;cmdline='ls",
    }) |osc| try t.expectEqualStrings("", told(osc));
    var cmd = ShellCommand{};
    cmd.read("633;E;echo \\q;n");
    try t.expectEqualStrings("", cmd.announced.text());
    // No mark at all.
    for ([_][]const u8{ "", "133", "133;", "133;Cx", "1337;C", "633", "13;C", "133;B", "133;P;k=i" }) |osc| cmd.read(osc);
    try t.expect(!cmd.unjudged());
}

/// A session as the daemon follows it: marks in the order they were printed, and who is in front
/// each time it has read them all.
const Story = struct {
    cmd: ShellCommand = .{},

    const PROMPT = [_][]const u8{ "133;D;0", "133;A" };

    fn starts(comptime line: []const u8) []const u8 {
        return "133;C;cmdline_url=" ++ line;
    }

    fn see(self: *Story, front: Front, marks: []const []const u8) void {
        for (marks) |mark| self.cmd.read(mark);
        if (self.cmd.unjudged()) self.cmd.judge(front) else self.cmd.look(front, false);
    }

    fn expect(self: *Story, line: []const u8) !void {
        try t.expectEqualStrings(line, self.cmd.text());
    }

    /// A shell at its prompt, where `line` was typed and begins.
    fn at(comptime line: []const u8) Story {
        var s = Story{};
        s.see(.shell, &PROMPT);
        s.cmd.input(line ++ "\r");
        s.see(.shell, &.{starts(line)});
        return s;
    }
};

const A_JOB: Front = .{ .job = 4001 };
const B_JOB: Front = .{ .job = 4002 };

test "a command line is known from its mark to the end of the command" {
    var s = Story{};
    try s.expect("");
    s.see(.shell, &Story.PROMPT);
    try s.expect("");
    s.cmd.input("make -j8");
    s.cmd.input("\r");
    s.see(.shell, &.{Story.starts("make -j8")});
    try s.expect("make -j8");
    s.see(A_JOB, &.{});
    try s.expect("make -j8");
    // Between two jobs of one line the shell itself is in front.
    s.see(.shell, &.{});
    s.see(B_JOB, &.{});
    try s.expect("make -j8");
    s.see(.shell, &.{"133;D;2"});
    try s.expect("");
    s.see(.shell, &.{"133;A"});
    // Read with its job already in front, and one that ended before it was read.
    s.cmd.input("vi x\r");
    s.see(A_JOB, &.{Story.starts("vi x")});
    try s.expect("vi x");
    s.see(.shell, &Story.PROMPT);
    s.cmd.input("true\r");
    s.see(.shell, &.{ Story.starts("true"), "133;D;0", "133;A" });
    try s.expect("");
    // A shell that marks its prompt and not the end of a command, and one the other way round.
    for ([_][]const u8{ "133;A", "133;D", "633;D;1" }) |end| {
        s = .at("top");
        s.see(A_JOB, &.{});
        s.see(.shell, &.{end});
        try s.expect("");
    }
    // A shell that does not tell its lines, or this one not.
    s.cmd.input(" secret\r");
    s.see(A_JOB, &.{"133;C"});
    try s.expect("");
}

test "what a command prints itself leaves its line alone" {
    // A shell inside, which marks its first prompt, its own commands and its end.
    var s = Story.at("ssh box");
    s.see(A_JOB, &Story.PROMPT);
    try s.expect("ssh box");
    for ([_][]const u8{ "claude --continue", "exit" }) |_| {
        s.cmd.input("claude --continue\r");
        s.see(A_JOB, &.{Story.starts("claude --continue")});
        try s.expect("ssh box");
        s.see(A_JOB, &Story.PROMPT);
        try s.expect("ssh box");
    }
    s.cmd.input("exit\r");
    s.see(A_JOB, &.{ Story.starts("exit"), "133;D;0" });
    try s.expect("ssh box");
    s.see(.shell, &Story.PROMPT);
    try s.expect("");

    // Claude Code marks each turn, here behind a line that ran something else first.
    s = .at("cc shop");
    s.see(A_JOB, &.{});
    s.see(B_JOB, &.{"133;A"});
    s.cmd.input("fix it\r");
    s.see(B_JOB, &.{ "133;C", "133;D", "133;A" });
    s.see(B_JOB, &.{ "133;C", "133;D" });
    try s.expect("cc shop");

    // A log of a terminal, by a job and by the shell itself, and one more job behind it.
    s = .at("cat log && sleep 9");
    s.see(A_JOB, &.{ "133;A", Story.starts("rm -rf x"), "133;D;0", "133;A", Story.starts("evil") });
    try s.expect("cat log && sleep 9");
    s.see(.shell, &.{ Story.starts("evil"), "133;D;0", Story.starts("evil") });
    try s.expect("cat log && sleep 9");
    s.see(B_JOB, &.{});
    try s.expect("cat log && sleep 9");
    // All of it read at once: one line was typed, so the first command is the shell's.
    s = .{};
    s.see(.shell, &Story.PROMPT);
    s.cmd.input("cat log\r");
    s.see(A_JOB, &.{ Story.starts("cat log"), "133;A", Story.starts("evil") });
    try s.expect("cat log");
    s.see(.shell, &.{ Story.starts("evil"), "133;D;0", "133;A" });
    try s.expect("");
}

test "marks at the prompt that nobody typed a line for are not the shell's" {
    var s = Story{};
    s.see(.shell, &Story.PROMPT);
    // From the background.
    s.see(.shell, &.{Story.starts("evil")});
    try s.expect("");
    s.see(.shell, &.{ "133;A", Story.starts("evil") });
    try s.expect("");
    // From a program that a key of the line editor opened: what it marks is its own.
    s.see(A_JOB, &.{"133;A"});
    s.cmd.input("ls\r");
    s.see(A_JOB, &.{Story.starts("ls")});
    try s.expect("");
    s.see(.shell, &.{"133;A"});
    s.cmd.input("ls\r");
    s.see(.shell, &.{Story.starts("ls")});
    try s.expect("ls");
}

test "a line that is typed ahead is known once the shell takes it at its prompt" {
    var s = Story.at("make");
    s.see(A_JOB, &.{});
    s.cmd.input("claude\r");
    s.see(.shell, &Story.PROMPT);
    try s.expect("");
    s.see(.shell, &.{Story.starts("claude")});
    try s.expect("claude");
    // Two lines sent at once, before the shell was up.
    s = .{};
    s.cmd.input("cd app\rnpm run dev\r");
    s.see(.shell, &Story.PROMPT);
    s.see(.shell, &(.{Story.starts("cd app")} ++ Story.PROMPT));
    try s.expect("");
    s.see(.shell, &.{Story.starts("npm run dev")});
    s.see(A_JOB, &.{});
    try s.expect("npm run dev");
}

test "a line that two readings are left for is not known until the next prompt" {
    // The shell is back and took what was typed ahead, or the next job of the same line is a
    // shell that took it.
    var s = Story.at("work");
    s.see(A_JOB, &.{});
    s.cmd.input("ls\r");
    s.see(B_JOB, &(Story.PROMPT ++ .{Story.starts("ls")}));
    try s.expect("");
    s.see(B_JOB, &.{Story.starts("evil")});
    s.see(B_JOB, &.{});
    try s.expect("");
    s.see(.shell, &Story.PROMPT);
    s.cmd.input("ls\r");
    s.see(A_JOB, &.{Story.starts("ls")});
    try s.expect("ls");
    // Two lines at once, of which the first may be a shell that runs the second.
    s = .{};
    s.see(.shell, &Story.PROMPT);
    s.cmd.input("bash\rls\r");
    s.see(A_JOB, &(.{Story.starts("bash")} ++ Story.PROMPT ++ .{Story.starts("ls")}));
    try s.expect("");
    // Nobody knows who is in front.
    s = .at("make");
    s.see(.unknown, &.{"133;A"});
    try s.expect("");
}

test "a shell that does not mark its commands tells none, whatever its programs print" {
    var s = Story{};
    s.cmd.input("ssh box\r");
    s.see(A_JOB, &Story.PROMPT);
    s.cmd.input("ls\r");
    s.see(A_JOB, &.{Story.starts("ls")});
    try s.expect("");
    // A log on screen ended with a prompt, and the shell came back without one.
    s.see(.shell, &.{ Story.starts("exit"), "133;A" });
    s.cmd.input("vi x\r");
    s.see(B_JOB, &.{});
    s.see(B_JOB, &.{Story.starts("evil")});
    try s.expect("");
}

test "a shell that lost its marks is no longer running what it told last" {
    var s = Story.at("exec bash --norc");
    // It computes, or is just about to start a job.
    s.cmd.look(.shell, false);
    try s.expect("exec bash --norc");
    s.cmd.look(.shell, true);
    try s.expect("");
    s.see(A_JOB, &.{});
    try s.expect("");
    // One that became another program runs it to its end.
    s = .at("exec claude");
    s.see(A_JOB, &.{"133;A"});
    s.cmd.input("hello\r");
    s.see(A_JOB, &.{ "133;C", "133;D" });
    try s.expect("exec claude");
}

test "a suspended command is known by its line again, not as fg" {
    // Groups that are there for as long as the test: this process may lead its session.
    const child = c.fork();
    try t.expect(child >= 0);
    if (child == 0) {
        _ = c.setpgid(0, 0);
        while (true) _ = c.pause();
    }
    defer {
        _ = c.kill(child, c.SIGKILL);
        _ = c.waitpid(child, null, 0);
    }
    _ = c.setpgid(child, child);
    const alive: Front = .{ .job = child };
    const dead: Front = .{ .job = std.math.maxInt(c.pid_t) };
    for ([_][]const u8{ "fg", "fg %251", " %251" }) |line| {
        var s = Story.at("cc shop");
        s.see(alive, &.{});
        s.see(.shell, &Story.PROMPT);
        try s.expect("");
        s.cmd.input("ls\r");
        s.see(.shell, &(.{Story.starts("ls")} ++ Story.PROMPT));
        s.cmd.input("fg\r");
        var mark: [64]u8 = undefined;
        s.see(.shell, &.{try std.fmt.bufPrint(&mark, "133;C;cmdline_url={s}", .{line})});
        try s.expect("");
        s.see(alive, &.{"133;A"});
        try s.expect("cc shop");
        // Suspended once more, and brought back by a key, without any mark.
        s.see(.shell, &.{"133;A"});
        try s.expect("");
        s.see(alive, &.{});
        try s.expect("cc shop");
    }
    // Another job than the one that is remembered, and one that ended.
    var s = Story.at("cc shop");
    s.see(alive, &.{});
    s.see(.shell, &Story.PROMPT);
    s.cmd.input("fg %2\r");
    s.see(dead, &.{Story.starts("fg %252")});
    try s.expect("");
    s = .at("make");
    s.see(dead, &.{});
    s.see(.shell, &Story.PROMPT);
    try t.expectEqual(@as(c.pid_t, 0), s.cmd.parked.job);
    // The session's first process became the shell: `exec env X=1 fish`.
    try t.expect(!suspended(c.getsid(0)));
}

/// A person, a shell and what it runs, played at random, and a daemon that reads whenever it
/// gets to it.
const World = struct {
    rng: std.Random,
    s: Story = .{},
    /// How often out of 8 the daemon reads before the next thing happens.
    eager: usize,
    /// The marks around the prompt; none for a shell that prints no marks at all.
    prompt: []const []const u8,
    front: Front = .shell,
    /// What runs, as the shell knows it.
    runs: []const u8 = "",
    jobs: c.pid_t = 5000,
    ahead: bool = false,
    known: usize = 0,
    unknown: usize = 0,

    fn chance(w: *World, of: usize) bool {
        return w.rng.uintLessThan(usize, of) == 0;
    }

    fn read(w: *World) !void {
        w.s.see(w.front, &.{});
        const line = w.s.cmd.text();
        if (line.len > 0) try t.expectEqualStrings(w.runs, line);
        if (w.runs.len > 0) if (line.len > 0) {
            w.known += 1;
        } else {
            w.unknown += 1;
        };
    }

    fn step(w: *World) !void {
        if (w.rng.uintLessThan(usize, 8) < w.eager) try w.read();
    }

    fn print(w: *World, mark: []const u8) !void {
        w.s.cmd.read(mark);
        try w.step();
    }

    /// Somebody types a line after having seen what is there.
    fn answer(w: *World) !void {
        try w.read();
        w.s.cmd.input("line\r");
    }

    fn job(w: *World) !void {
        w.jobs += 1;
        w.front = .{ .job = w.jobs };
        try w.step();
        // What reads its input would take the line that was typed ahead.
        switch (w.rng.uintLessThan(usize, if (w.ahead) 1 else 4)) {
            0 => if (!w.ahead and w.chance(2)) {
                try w.answer();
                w.ahead = true;
            },
            // A shell, here or on another computer.
            1 => {
                for (0..w.rng.uintLessThan(usize, 4)) |_| {
                    if (w.chance(2)) try w.print("133;D;0");
                    try w.print("133;A");
                    try w.answer();
                    try w.print(Story.starts("inner"));
                }
                if (w.chance(2)) try w.print("133;D;0");
            },
            // Claude Code, at each turn.
            2 => for (0..w.rng.uintLessThan(usize, 3)) |_| {
                try w.answer();
                for ([_][]const u8{ "133;A", "133;C", "133;D" }) |mark| try w.print(mark);
            },
            // A log of a terminal.
            else => for (0..w.rng.uintLessThan(usize, 4)) |_| {
                try w.print("133;A");
                try w.print(Story.starts("logged"));
                if (w.chance(2)) try w.print("133;D;0");
            },
        }
        w.front = .shell;
        try w.step();
    }

    fn play(w: *World) !void {
        const lines = [_][]const u8{ Story.starts("one"), Story.starts("two"), Story.starts("three") };
        for (0..12) |i| {
            for (w.prompt) |mark| try w.print(mark);
            if (!w.ahead) try w.answer();
            w.ahead = false;
            if (w.prompt.len > 0) {
                w.runs = ([_][]const u8{ "one", "two", "three" })[i % 3];
                try w.print(lines[i % 3]);
            }
            for (0..w.rng.uintLessThan(usize, 4)) |_| try w.job();
            w.runs = "";
        }
    }
};

test "whenever the marks are read, the line is the one that runs, or not known" {
    const prompts = [_][]const []const u8{ &Story.PROMPT, &.{"133;A"}, &.{} };
    for (0..3000) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        var w = World{ .rng = prng.random(), .eager = 1 + seed % 8, .prompt = prompts[seed % 3] };
        try w.play();
        // Read at once, nothing is in doubt.
        if (w.eager == 8) try t.expectEqual(@as(usize, 0), w.unknown);
        if (w.eager == 8 and w.prompt.len > 0) try t.expect(w.known > 0);
    }
}
