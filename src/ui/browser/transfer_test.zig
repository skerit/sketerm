//! Copies, moves and deletes as the file manager runs them: a view without
//! widgets, real daemons in a temporary folder, and a fake ssh to a second
//! computer. What counts is what is on the disks afterwards.

const std = @import("std");
const c = @import("../../c.zig").c;
const t = std.testing;
const pathz = @import("../../util/pathz.zig");
const platform = @import("../../util/platform.zig");
const nowMs = @import("../../util/clock.zig").nowMs;
const env = @import("../../util/env.zig");
const logins = @import("../../mux/logins.zig");
const muxclient = @import("../../mux/client.zig");
const fsjournal = @import("../../mux/fsjournal.zig");
const selfexec = @import("../../mux/selfexec.zig");
const store = @import("../../filebrowser/transfers.zig");
const file_transfers = @import("../file_transfers.zig");
const types = @import("types.zig");
const conn = @import("conn.zig");
const conflict = @import("conflict.zig");
const jobs = @import("jobs.zig");
const jobpanel = @import("jobpanel.zig");
const ops = @import("ops.zig");
const tabmove = @import("tabmove.zig");
const hostlink = @import("../hostlink.zig");
const BrowserView = @import("view.zig").BrowserView;

const FAR = "ssh:far";

/// Two computers: "near" is this one, "far" is reached through the fake ssh.
pub const Rig = struct {
    td: pathz.TempDir,
    pids: [2]c.pid_t = .{ -1, -1 },
    saved_env: [7]env.Saved = @splat(.{}),
    service: *file_transfers.Service = undefined,

    const dirs = [_][]const u8{ "near", "far" };

    pub fn init(self: *Rig) !void {
        const bin = selfexec.binOverride() orelse return error.SkipZigTest;
        self.* = .{ .td = pathz.TempDir.make("xfer") orelse return error.SkipZigTest };
        self.service = t.allocator.create(file_transfers.Service) catch |err| {
            self.td.remove();
            return err;
        };
        self.service.* = .{ .allocator = t.allocator, .shutting_down = true };
        errdefer self.deinit();
        var buf: [256]u8 = undefined;
        const ssh = self.path(&buf, "ssh");
        var text: [1024]u8 = undefined;
        try self.write("ssh", try std.fmt.bufPrint(&text,
            \\#!/bin/sh
            \\if [ "$1" = "-G" ]; then printf 'hostname 127.0.0.1\n'; exit 0; fi
            \\while [ $# -gt 0 ]; do
            \\  case "$1" in
            \\    -o|-L|-R|-D|-i|-p|-F|-J|-l|-S|-W|-b|-c|-e|-E|-m|-O|-Q|-w) shift 2 ;;
            \\    -*) shift ;;
            \\    *) break ;;
            \\  esac
            \\done
            \\shift
            \\d="{s}/far"
            \\[ -e "$d.down" ] && {{ cat "$d.down" >&2; exit 255; }}
            \\unset DBUS_SESSION_BUS_ADDRESS
            \\export XDG_RUNTIME_DIR="$d" XDG_STATE_HOME="$d" XDG_CONFIG_HOME="$d" HOME="$d" PATH="$d/bin:$PATH"
            \\exec /bin/sh -c "$*"
            \\
        , .{self.td.path()}));
        try t.expect(c.chmod(ssh.ptr, 0o755) == 0);
        try self.saved_env[4].override("SKETERM_SSH", ssh.ptr);
        try self.saved_env[5].override("SKETERM_FSJOB_PRE_INSTALL_DELAY_MS", self.path(&buf, "hold").ptr);
        // The user's own trash is not this rig's.
        try self.saved_env[6].override("XDG_DATA_HOME", self.td.pathZ());
        for (dirs, &self.pids) |name, *pid| {
            var rel: [64]u8 = undefined;
            for ([_][]const u8{ "", "/bin", "/src", "/dst" }) |sub|
                try t.expect(c.mkdir(self.path(&buf, try std.fmt.bufPrint(&rel, "{s}{s}", .{ name, sub })).ptr, 0o700) == 0);
            try t.expect(c.symlink(bin, self.path(&buf, try std.fmt.bufPrint(&rel, "{s}/bin/sketerm-mux", .{name})).ptr) == 0);
            const home = self.path(&buf, name);
            pid.* = c.fork();
            if (pid.* == 0) {
                platform.dieWithParent();
                // The user's service manager is not asked for a unit.
                _ = env.unset("DBUS_SESSION_BUS_ADDRESS");
                _ = c.dup2(c.open("/dev/null", c.O_WRONLY), 2);
                for ([_][*:0]const u8{ "XDG_RUNTIME_DIR", "XDG_STATE_HOME", "XDG_CONFIG_HOME", "HOME" }) |key| _ = c.setenv(key, home.ptr, 1);
                const argv = [_:null]?[*:0]const u8{ bin, "--broker", null };
                _ = c.execv(bin, @ptrCast(@constCast(&argv)));
                c._exit(127);
            }
        }
        const near = self.path(&buf, "near");
        for ([_][*:0]const u8{ "XDG_RUNTIME_DIR", "XDG_STATE_HOME", "XDG_CONFIG_HOME", "HOME" }, self.saved_env[0..4]) |key, *saved| try saved.override(key, near.ptr);
        for (dirs) |name| {
            var rel: [64]u8 = undefined;
            const sock = try std.fmt.bufPrint(&rel, "{s}/sketerm/mux.sock", .{name});
            const start = nowMs();
            while (!self.exists(sock)) {
                if (nowMs() - start > 20_000) return error.DaemonDidNotStart;
                _ = c.usleep(5_000);
            }
        }
    }

    pub fn deinit(self: *Rig) void {
        self.service.deinit();
        for (self.pids) |pid| if (pid > 0) {
            _ = c.kill(pid, c.SIGTERM);
            _ = c.waitpid(pid, null, 0);
        };
        for (&self.saved_env) |*saved| saved.restore();
        self.td.remove();
    }

    pub fn path(self: *const Rig, buf: *[256]u8, rel: []const u8) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ self.td.path(), rel }, 0) catch unreachable;
    }

    pub fn write(self: *const Rig, rel: []const u8, data: []const u8) !void {
        var buf: [256]u8 = undefined;
        const fp = c.fopen(self.path(&buf, rel).ptr, "wb") orelse return error.CreateFailed;
        defer _ = c.fclose(fp);
        if (c.fwrite(data.ptr, 1, data.len, fp) != data.len) return error.WriteFailed;
    }

    fn mkdir(self: *const Rig, rel: []const u8) !void {
        var buf: [256]u8 = undefined;
        try t.expect(c.mkdir(self.path(&buf, rel).ptr, 0o700) == 0);
    }

    fn exists(self: *const Rig, rel: []const u8) bool {
        var buf: [256]u8 = undefined;
        var st: c.struct_stat = undefined;
        return c.lstat(self.path(&buf, rel).ptr, &st) == 0;
    }

    pub fn holds(self: *const Rig, rel: []const u8, data: []const u8) bool {
        var buf: [256]u8 = undefined;
        const fp = c.fopen(self.path(&buf, rel).ptr, "rb") orelse return false;
        defer _ = c.fclose(fp);
        const got = t.allocator.alloc(u8, data.len + 1) catch return false;
        defer t.allocator.free(got);
        return std.mem.eql(u8, got[0..c.fread(got.ptr, 1, got.len, fp)], data);
    }

    /// Keep finished copies from getting their final name.
    fn hold(self: *const Rig) !void {
        try self.write("hold", "");
    }

    fn release(self: *const Rig) void {
        self.remove("hold");
    }

    fn remove(self: *const Rig, rel: []const u8) void {
        var buf: [256]u8 = undefined;
        _ = c.unlink(self.path(&buf, rel).ptr);
    }

    /// The names in a folder, hidden ones too, sorted and joined.
    fn list(self: *const Rig, rel: []const u8, out: []u8) []const u8 {
        var buf: [256]u8 = undefined;
        const dir = c.opendir(self.path(&buf, rel).ptr) orelse return "?";
        defer _ = c.closedir(dir);
        var names: [64][64]u8 = undefined;
        var slices: [64][]const u8 = undefined;
        var n: usize = 0;
        while (c.readdir(dir)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or n == names.len) continue;
            slices[n] = std.fmt.bufPrint(&names[n], "{s}", .{name[0..@min(name.len, 64)]}) catch unreachable;
            n += 1;
        }
        std.mem.sort([]const u8, slices[0..n], {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        var w = std.Io.Writer.fixed(out);
        for (slices[0..n], 0..) |name, i| w.print("{s}{s}", .{ if (i == 0) "" else " ", name }) catch break;
        return w.buffered();
    }

    const Staged = struct { helper: c.pid_t, cancel_noted: bool };

    /// The near daemon's newest copy, while it is complete and waits for its
    /// final name.
    fn staged(self: *const Rig) ?Staged {
        var buf: [256]u8 = undefined;
        const dir = @import("../../mux/daemon.zig").Daemon.fsJobsDirAlloc(t.allocator, self.path(&buf, "near/sketerm/mux.sock")) catch return null;
        defer t.allocator.free(dir);
        var id: u64 = 64;
        while (id > 0) : (id -= 1) {
            var file: [512]u8 = undefined;
            const rec = fsjournal.load(t.allocator, std.fmt.bufPrint(&file, "{s}/{d}.json", .{ dir, id }) catch return null) catch continue;
            defer rec.deinit();
            if (!std.mem.eql(u8, rec.value.op, "cross_copy")) continue;
            const reached = std.mem.eql(u8, rec.value.state, "running") and std.mem.eql(u8, rec.value.phase, "destination_staged");
            return if (reached) .{ .helper = @intCast(rec.value.pid), .cancel_noted = fsjournal.cancelRequested(dir, id) } else null;
        }
        return null;
    }

    fn ledgerEmpty(_: *const Rig) bool {
        const entries = store.list(t.allocator) catch return false;
        defer store.freeList(t.allocator, entries);
        return entries.len == 0;
    }
};

/// One browser pane, as far as file operations go.
const Pane = struct {
    rig: *Rig,
    view: BrowserView,
    tabs: [2]types.BTab = undefined,
    /// A second window: like the process's one link to a computer, `pump`
    /// gives every frame to both.
    other: ?*Pane = null,

    const near = 0;
    const far = 1;

    fn open(self: *Pane, rig: *Rig) !void {
        self.* = .{ .rig = rig, .view = .{ .allocator = t.allocator, .widgets_dead = true, .transfer_service = rig.service } };
        errdefer self.close();
        for (Rig.dirs, [_]?[]const u8{ null, FAR }, &self.tabs) |name, host, *tab| {
            const hc = try t.allocator.create(types.HostConn);
            hc.* = .{ .view = &self.view, .host = null, .conn = .{ .allocator = t.allocator, .fd = -1 } };
            try self.view.conns.append(t.allocator, hc);
            if (host) |h| {
                hc.host = try t.allocator.dupe(u8, h);
                hc.conn = try muxclient.Conn.connectRemote(t.allocator, h, .{});
            } else {
                var buf: [256]u8 = undefined;
                hc.conn = try muxclient.Conn.connectLocalAutostartAt(t.allocator, rig.path(&buf, "near/sketerm/mux.sock"));
            }
            hc.conn.setNonBlocking();
            hc.state = .ready;
            tab.* = .{ .view = &self.view, .hc = hc, .root = try folder(""), .page = undefined, .listing_box = undefined, .colview = undefined, .tab_label = undefined };
            try self.view.tabs.append(t.allocator, tab);
            var rel: [64]u8 = undefined;
            try self.show(tab, try std.fmt.bufPrint(&rel, "{s}/dst", .{name}));
        }
        rig.service.addMediatedDriver(@ptrCast(&self.view), &jobs.adoptMediated, &ops.adoptPasteBatch, &jobs.refreshJobsPanel);
    }

    fn folder(path: []const u8) !*types.Dir {
        const dir = try t.allocator.create(types.Dir);
        dir.* = .{ .allocator = t.allocator, .path = try t.allocator.dupe(u8, path), .view_id = 0 };
        return dir;
    }

    /// Put `tab` in a folder and tell it what is there.
    fn show(self: *Pane, tab: *types.BTab, rel: []const u8) !void {
        var buf: [256]u8 = undefined;
        const root = try folder(self.rig.path(&buf, rel));
        tab.root.deinit();
        tab.root = root;
        var names_buf: [1024]u8 = undefined;
        var names = std.mem.tokenizeScalar(u8, self.rig.list(rel, &names_buf), ' ');
        while (names.next()) |name| {
            var full: [128]u8 = undefined;
            var path_buf: [256]u8 = undefined;
            var st: c.struct_stat = undefined;
            const isdir = c.stat(self.rig.path(&path_buf, try std.fmt.bufPrint(&full, "{s}/{s}", .{ rel, name })).ptr, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFDIR;
            try root.entries.append(t.allocator, .{
                .name = try t.allocator.dupe(u8, name),
                .kind = try t.allocator.dupe(u8, if (isdir) "dir" else "file"),
                .tdir = isdir,
                .size = 0,
                .mode = 0,
                .mtime_ms = 0,
                .target = null,
            });
        }
    }

    fn close(self: *Pane) void {
        const view = &self.view;
        jobs.unclaimMediated(view);
        self.rig.service.removeMediatedDriver(@ptrCast(view));
        view.dropOperations();
        for (view.tabs.items) |tab| {
            tab.selected.deinit(t.allocator);
            for (tab.pending_select.items) |p| t.allocator.free(p);
            tab.pending_select.deinit(t.allocator);
            tab.root.deinit();
        }
        view.tabs.deinit(t.allocator);
        for (view.conns.items) |hc| hc.destroy(t.allocator);
        view.conns.deinit(t.allocator);
        for (view.reconnects.items) |r| r.destroy(t.allocator);
        view.reconnects.deinit(t.allocator);
    }

    fn paste(self: *Pane, to: usize, from: usize, rels: []const []const u8, cut: bool) !void {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const srcs = try arena.allocator().alloc([]u8, rels.len);
        for (rels, srcs) |rel, *src| src.* = try std.fmt.allocPrint(arena.allocator(), "{s}/{s}", .{ self.rig.td.path(), rel });
        try t.expect(ops.beginPaste(&self.view, &self.tabs[to], self.tabs[from].hc.host, srcs, cut, false));
        while (ops.stepPaste(&self.view)) {}
    }

    /// Feed the view until `done` says so.
    fn until(self: *Pane, what: []const u8, ctx: anytype, done: *const fn (@TypeOf(ctx), *Pane) bool) !void {
        const start = nowMs();
        while (!done(ctx, self)) {
            if (nowMs() - start > 30_000) {
                std.debug.print("waited in vain for {s}\n", .{what});
                return error.Timeout;
            }
            self.turn();
            _ = c.usleep(1_000);
        }
    }

    fn turn(self: *Pane) void {
        self.pump();
        if (self.other) |other| other.pump();
        while (c.g_main_context_iteration(null, 0) != 0) {}
    }

    fn pump(self: *Pane) void {
        // Its own idle callback stops for a view without widgets.
        _ = ops.stepPaste(&self.view);
        for (self.view.conns.items) |hc| {
            if (hc.state != .ready) continue;
            hc.conn.flushQueued() catch {};
            _ = hc.conn.fillAvailable();
            while (hc.conn.takeFrame() catch null) |f| {
                defer f.deinit(hc.conn.allocator);
                var effects: conn.FrameEffects = .{};
                conn.feedFrame(&self.view, hc, f.ftype, f.payload, &effects);
                const other = self.other orelse continue;
                conn.feedFrame(&other.view, other.view.hostConnFor(hc.host).?, f.ftype, f.payload, &effects);
            }
        }
    }

    /// Press a button of the one copy this pane shows.
    fn press(self: *Pane, comptime op: []const u8) void {
        const row = self.view.jobs.items[0];
        self.view.sendOp(row.hc, .{ .req = self.view.nextReq(), .op = op, .job = row.job });
    }

    fn paused(want: bool, self: *Pane) bool {
        return self.view.jobs.items.len == 1 and (self.view.jobs.items[0].state == .paused) == want;
    }

    fn idle(_: void, self: *Pane) bool {
        for (self.view.jobs.items) |row| if (!row.terminal() or row.retry_scheduled) return false;
        return self.quiet();
    }

    fn quiet(self: *Pane) bool {
        return self.view.pending_jobs.items.len == 0 and self.view.copy_queue.items.items.len == 0 and
            self.view.retry_pending.items.len == 0 and self.view.pending_undo.items.len == 0 and
            self.view.copy_acks.items.len == 0 and self.view.op_batches.entries.items.len == 0;
    }

    fn settle(self: *Pane) !void {
        try self.until("every operation to end", {}, &idle);
    }

    fn askedAbout(count: usize, self: *Pane) bool {
        for (self.view.conflicts.queue.items) |item| if (!item.src_known) return false;
        return self.view.conflicts.queue.items.len == count;
    }

    fn told(self: *Pane) []const u8 {
        return self.view.op_batches.told[0..self.view.op_batches.told_len];
    }
};

fn staged(_: void, pane: *Pane) bool {
    return pane.rig.staged() != null;
}

test "a move to another computer survives a killed helper and a closed pane, and asks about a taken name" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const delay = file_transfers.retry_delay_ms;
    file_transfers.retry_delay_ms = 50;
    defer file_transfers.retry_delay_ms = delay;
    const big = try t.allocator.alloc(u8, 3 << 20);
    defer t.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate((i *% 2654435761) >> 13);
    try rig.mkdir("near/src/tree");
    for ([_][]const u8{ "near/src/tree/big", "near/src/late" }) |rel| try rig.write(rel, big);
    try rig.write("near/src/tree/small", "small");
    try rig.write("near/src/taken", "mine");
    try rig.write("far/dst/taken", "theirs");

    var names: [1024]u8 = undefined;
    var pane: Pane = undefined;
    try pane.open(&rig);
    {
        errdefer pane.close();
        try rig.hold();
        try pane.paste(Pane.far, Pane.near, &.{ "near/src/tree", "near/src/taken" }, true);
        // Copied and verified, not installed: nothing has its final name, and
        // everything is still where it came from.
        try pane.until("the first copy to be staged", {}, &staged);
        try t.expect(!rig.exists("far/dst/tree") and rig.holds("near/src/tree/big", big));
        try t.expect(c.kill(-rig.staged().?.helper, c.SIGKILL) == 0);
        rig.release();
        try pane.settle();
        try t.expect(rig.holds("far/dst/tree/big", big) and rig.holds("far/dst/tree/small", "small"));
        try t.expect(!rig.exists("near/src/tree"));
        // The taken name waits for an answer, and both files are whole.
        try t.expect(Pane.askedAbout(1, &pane));
        try t.expect(rig.holds("far/dst/taken", "theirs") and rig.holds("near/src/taken", "mine"));
    }
    pane.close();

    // Another pane asks again, and the next one inherits a copy under way.
    try pane.open(&rig);
    {
        errdefer pane.close();
        try pane.until("the question to come back", @as(usize, 1), &Pane.askedAbout);
        try t.expectEqual(@as(usize, 1), conflict.applyChoices(&pane.view, .keep_both, false));
        try pane.settle();
        try t.expectEqualStrings("taken taken (copy) tree", rig.list("far/dst", &names));
        try t.expect(rig.holds("far/dst/taken", "theirs") and rig.holds("far/dst/taken (copy)", "mine"));
        try rig.hold();
        try pane.paste(Pane.far, Pane.near, &.{"near/src/late"}, true);
        try pane.until("the copy to be staged", {}, &staged);
    }
    pane.close();
    try pane.open(&rig);
    defer pane.close();
    try pane.until("the copy to have a row again", {}, struct {
        fn f(_: void, p: *Pane) bool {
            return p.view.jobs.items.len > 0;
        }
    }.f);
    try t.expect(!rig.exists("far/dst/late"));
    rig.release();
    try pane.settle();
    try t.expect(rig.holds("far/dst/late", big));
    try t.expectEqualStrings("late taken taken (copy) tree", rig.list("far/dst", &names));
    try t.expectEqualStrings("", rig.list("near/src", &names));

    // Canceled half way: nothing there, the source untouched, no record left.
    try rig.write("near/src/stays", big);
    try rig.hold();
    try pane.paste(Pane.far, Pane.near, &.{"near/src/stays"}, true);
    try pane.until("the copy to be staged", {}, &staged);
    const row = pane.view.jobs.items[pane.view.jobs.items.len - 1];
    try t.expect(rig.service.requestMediatedCancel(row.retry.?.token));
    pane.view.sendOp(pane.tabs[Pane.near].hc, .{ .req = pane.view.nextReq(), .op = "job_cancel", .job = row.job });
    try pane.until("the cancellation to be noted", {}, struct {
        fn f(_: void, p: *Pane) bool {
            return (p.rig.staged() orelse return true).cancel_noted;
        }
    }.f);
    rig.release();
    try pane.settle();
    try t.expectEqualStrings("late taken taken (copy) tree", rig.list("far/dst", &names));
    try t.expect(rig.holds("near/src/stays", big));
    try t.expect(rig.ledgerEmpty());
    try t.expectEqual(@as(u32, 0), rig.service.illegal_transitions);
}

test "a cut goes on in the window its folder moves to: running, paused, or waiting for an answer" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.mkdir("near/src/tree");
    try rig.write("near/src/tree/one", "one");
    try rig.write("near/src/taken", "mine");
    try rig.write("far/dst/taken", "theirs");
    var one: Pane = undefined;
    try one.open(&rig);
    defer one.close();
    var two: Pane = undefined;
    try two.open(&rig);
    defer two.close();
    one.other = &two;
    two.other = &one;
    // Else its own tab would be as near to the copy.
    try two.show(&two.tabs[Pane.far], "far/src");
    const moving = &one.tabs[Pane.far];

    try rig.hold();
    try one.paste(Pane.far, Pane.near, &.{ "near/src/tree", "near/src/taken" }, true);
    try one.until("the copy to be staged", {}, &staged);
    try one.until("both files of the name to be known", @as(usize, 1), &Pane.askedAbout);
    try tabmove.carryWork(moving, &two.view);
    try t.expect(moving.view == &two.view and one.view.tabs.items.len == 1);
    try t.expectEqual(@as(usize, 0), one.view.jobs.items.len + one.view.conflicts.queue.items.len);
    try t.expect(Pane.askedAbout(1, &two) and two.view.jobs.items.len == 1);
    const row = two.view.jobs.items[0];
    try t.expect(row.hc.view == &two.view and row.retry.?.dst_hc == moving.hc and moving.hc.view == &two.view);

    // Paused by its new window, and still when it comes back.
    two.press("job_pause");
    try two.until("the copy to pause", true, &Pane.paused);
    try tabmove.carryWork(moving, &one.view);
    try t.expect(Pane.paused(true, &one) and two.view.jobs.items.len == 0);
    rig.release();
    for (0..200) |_| {
        one.turn();
        _ = c.usleep(1_000);
    }
    try t.expect(!rig.exists("far/dst/tree") and rig.holds("near/src/tree/one", "one"));
    one.press("job_resume");
    try one.settle();
    try t.expect(rig.holds("far/dst/tree/one", "one") and !rig.exists("near/src/tree"));

    // The question goes along too, and its answer is carried out there.
    try t.expect(Pane.askedAbout(1, &one));
    try tabmove.carryWork(moving, &two.view);
    try t.expect(Pane.askedAbout(0, &one) and Pane.askedAbout(1, &two));
    try t.expectEqual(@as(usize, 1), conflict.applyChoices(&two.view, .keep_both, false));
    try two.settle();
    var names: [1024]u8 = undefined;
    try t.expectEqualStrings("taken taken (copy) tree", rig.list("far/dst", &names));
    try t.expect(rig.holds("far/dst/taken", "theirs") and rig.holds("far/dst/taken (copy)", "mine"));
    try t.expectEqualStrings("", rig.list("near/src", &names));
    try t.expect(rig.ledgerEmpty());
    try t.expectEqual(@as(u32, 0), rig.service.illegal_transitions);
}

fn nobodyAnswers(_: ?[]const u8) ?muxclient.Conn {
    return null;
}

test "a cut to a computer that went away waits, or fails and goes on with Retry, also in another window" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const delay = file_transfers.retry_delay_ms;
    file_transfers.retry_delay_ms = 50;
    defer file_transfers.retry_delay_ms = delay;
    try rig.mkdir("near/src/tree");
    for ([_][]const u8{ "near/src/tree/one", "near/src/tree/two", "near/src/late" }) |rel| try rig.write(rel, rel);
    var one: Pane = undefined;
    try one.open(&rig);
    defer one.close();
    var two: Pane = undefined;
    try two.open(&rig);
    defer two.close();
    one.other = &two;
    two.other = &one;
    try two.show(&two.tabs[Pane.far], "far/src");
    const moving = &one.tabs[Pane.far];
    const Row = struct {
        fn failed(_: void, pane: *Pane) bool {
            const rows = pane.view.jobs.items;
            return rows.len == 1 and rows[0].state == .failed and !rows[0].retry_scheduled and Pane.quiet(pane);
        }
        fn waits(_: void, pane: *Pane) bool {
            for (pane.view.jobs.items) |row| if (std.mem.indexOf(u8, row.messageText(), "retrying in") != null) return true;
            return false;
        }
    };

    // All of it is there under a hidden name when the helper dies, and the
    // next one is refused.
    try rig.hold();
    try one.paste(Pane.far, Pane.near, &.{"near/src/tree"}, true);
    try one.until("the copy to be staged", {}, &staged);
    try rig.write("far.down", "me@far: Permission denied (publickey).\n");
    try t.expect(c.kill(-rig.staged().?.helper, c.SIGKILL) == 0);
    rig.release();
    try one.until("the cut to fail", {}, &Row.failed);
    try t.expect(std.mem.indexOf(u8, one.view.jobs.items[0].messageText(), "refused the login") != null);
    try t.expect(!rig.exists("far/dst/tree") and rig.holds("near/src/tree/one", "near/src/tree/one"));

    // Its folder goes to the other window, where a Retry is refused as well.
    try tabmove.carryWork(moving, &two.view);
    try t.expect(one.view.jobs.items.len == 0 and Row.failed({}, &two));
    two.view.retryCopyJob(two.view.jobs.items[0]);
    try t.expect(!Row.failed({}, &two));
    try two.until("the cut to fail again", {}, &Row.failed);
    try t.expect(!rig.exists("far/dst/tree") and rig.holds("near/src/tree/two", "near/src/tree/two"));
    rig.remove("far.down");
    two.view.retryCopyJob(two.view.jobs.items[0]);
    try two.settle();
    var names: [1024]u8 = undefined;
    try t.expectEqualStrings("tree", rig.list("far/dst", &names));
    try t.expect(rig.holds("far/dst/tree/one", "near/src/tree/one") and rig.holds("far/dst/tree/two", "near/src/tree/two"));

    // One that finds nobody there waits by itself, and in the window it is in then.
    try rig.write("far.down", "ssh: connect to host far port 22: No route to host\n");
    try tabmove.carryWork(moving, &one.view);
    try one.paste(Pane.far, Pane.near, &.{"near/src/late"}, true);
    try one.until("the cut to wait", {}, &Row.waits);
    try tabmove.carryWork(moving, &two.view);
    try t.expect(Row.waits({}, &two) and !Row.waits({}, &one));
    rig.remove("far.down");
    try two.settle();
    try t.expect(rig.holds("far/dst/late", "near/src/late"));
    try t.expectEqualStrings("", rig.list("near/src", &names));
    try t.expect(rig.ledgerEmpty());
    try t.expectEqual(@as(u32, 0), rig.service.illegal_transitions);
}

test "a computer that refuses the login holds back neither a paste nor a Retry, but what asks by itself" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const delay = file_transfers.retry_delay_ms;
    file_transfers.retry_delay_ms = 50;
    defer file_transfers.retry_delay_ms = delay;
    for ([_][]const u8{ "near/src/new", "near/src/again", "near/src/late" }) |rel| try rig.write(rel, rel);
    var pane: Pane = undefined;
    try pane.open(&rig);
    defer pane.close();
    const view = &pane.view;
    const far = pane.tabs[Pane.far].hc;

    // The window lost the other computer, and it does not answer.
    far.state = .dead;
    defer far.state = .ready;
    hostlink.test_dial = nobodyAnswers;
    logins.reset();
    defer {
        hostlink.test_dial = null;
        logins.reset();
    }
    const gone = view.hostConnFor(FAR).?;
    try t.expect(gone.state == .dead and conn.hostConnBy(view, FAR, .aside) == null);

    // This computer's daemon asks by itself.
    try pane.paste(Pane.far, Pane.near, &.{"near/src/new"}, true);
    try pane.settle();
    try t.expect(rig.holds("far/dst/new", "near/src/new") and !rig.exists("near/src/new"));

    // A move failed, and the computer that ran it has yet to hear that this is known.
    var src_buf: [256]u8 = undefined;
    var dst_buf: [256]u8 = undefined;
    const src = rig.path(&src_buf, "near/src/again");
    const dst = rig.path(&dst_buf, "far/dst/again");
    const JOB = 4242;
    const token = rig.service.newUserCopy("", src, FAR, dst, true, true, 0, 1, "", @ptrCast(view)).?;
    try t.expect(rig.service.noteMediatedTerminal(token, FAR, JOB, false));
    rig.service.setMediatedFailed(token, "broke off", false);
    const near = pane.tabs[Pane.near].hc;
    const template: types.CopyRetry = .{
        .coordinator = near,
        .src_hc = near,
        .dst_hc = gone,
        .src_path = @constCast(src),
        .dst_path = @constCast(dst),
        .label = @constCast("again"),
        .token = @constCast(token),
        .dest_key = 1,
        .move = true,
        .no_replace = true,
    };
    const row = try t.allocator.create(types.JobRow);
    row.* = .{ .hc = near, .job = JOB, .label = try t.allocator.dupe(u8, "again"), .op = .move, .state = .failed, .retry = template.clone(t.allocator).? };
    try view.jobs.append(t.allocator, row);
    for (0..2) |_| {
        try t.expect(logins.begin(FAR, .user));
        logins.end(FAR, .refused, "");
    }
    // As after a lost connection (`conn.hostDied`).
    const dials = hostlink.dial_count;
    rig.service.redispatchMediated(token, .itself);
    try t.expectEqual(@as(usize, 1), view.copy_acks.items.len);
    try t.expectEqual(dials, hostlink.dial_count);

    view.retryCopyJob(row);
    try t.expectEqual(dials + 1, hostlink.dial_count);
    try t.expect(view.copy_acks.items[0].retry_wanted and rig.exists("near/src/again"));
    // Asking on without the user waits for its time.
    try t.expect(conn.hostConnBy(view, FAR, .aside) == null);
    far.state = .ready;
    try pane.settle();
    try t.expect(rig.holds("far/dst/again", "near/src/again") and !rig.exists("near/src/again"));
    try t.expect(rig.ledgerEmpty() and view.jobs.items.len == 2);

    // One that no window holds any more.
    far.state = .dead;
    const late = rig.path(&src_buf, "near/src/late");
    const lost = rig.service.newUserCopy("", late, FAR, rig.path(&dst_buf, "far/dst/late"), true, true, 0, 1, "", @ptrCast(view)).?;
    rig.service.setMediatedFailed(lost, "broke off", true);
    const before = hostlink.dial_count;
    rig.service.retryMediated(lost);
    try t.expectEqual(before + 1, hostlink.dial_count);
    try pane.settle();
    try t.expect(rig.holds("far/dst/late", "near/src/late") and !rig.exists("near/src/late") and rig.ledgerEmpty());
}

/// The service hears its daemon and `done` comes true of the record of `token`.
fn untilState(pane: *Pane, token: []const u8, state: store.State) !void {
    const Want = struct { token: []const u8, state: store.State };
    try pane.until("the transfer to end", Want{ .token = token, .state = state }, &struct {
        fn done(want: Want, p: *Pane) bool {
            const it = record(p, want.token) orelse return false;
            return it.state == want.state and it.ack_job == 0;
        }
    }.done);
}

fn record(pane: *Pane, token: []const u8) ?@TypeOf(pane.rig.service.intents.items[0]) {
    for (pane.rig.service.intents.items) |it| if (std.mem.eql(u8, it.token, token)) return it;
    return null;
}

fn inList(pane: *Pane) usize {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    return jobpanel.report(&pane.view, arena.allocator()).entries.len;
}

test "Clear Finished takes off what failed as well, a drag that could not be fetched too, but not what the user has to see to" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var pane: Pane = undefined;
    try pane.open(&rig);
    defer pane.close();
    const service = rig.service;
    service.shutting_down = false;
    var bufs: [2][256]u8 = undefined;
    service.attach(try muxclient.Conn.connectLocalAutostartAt(t.allocator, rig.path(&bufs[0], "near/sketerm/mux.sock")));
    const said = struct {
        fn f(p: *Pane, words: []const u8) !void {
            const note = std.mem.sliceTo(&p.view.jobs_panel.note_buf, 0);
            if (words.len == 0) return t.expectEqualStrings("", note);
            if (std.mem.indexOf(u8, note, words) == null) return t.expectEqualStrings(words, note);
        }
    }.f;

    // A file dragged to another program that is not on its computer any more:
    // whoever asked for it lets go of it (`dragout.failFetch`).
    for (0..3) |i| {
        const token = service.submitDelivery(t.allocator, FAR, rig.path(&bufs[0], "far/src/shot"), "", rig.path(&bufs[1], "near/dst/shot"), false, false, @ptrCast(&pane.view)).?;
        defer t.allocator.free(token);
        try untilState(&pane, token, .failed);
        try t.expect(service.cancel(token));
        const it = record(&pane, token).?;
        try t.expect(it.state == .failed and !it.cancel_requested and std.mem.indexOf(u8, it.message, "NOENT") != null);
        // What the versions before 0.2.8 have left in the record.
        if (i > 0) it.cancel_requested = true;
        // One by its own X.
        if (i == 1) try t.expectEqual(.gone, jobpanel.dismissToken(&pane.view, service, token));
        try t.expectEqual(@max(i, 1), inList(&pane));
    }
    jobpanel.clearFinished(&pane.view);
    try t.expect(inList(&pane) == 0 and rig.ledgerEmpty());
    try said(&pane, "");

    // A copy whose computer has yet to hear that its end was seen, and is away.
    const far = pane.tabs[Pane.far].hc;
    far.state = .dead;
    hostlink.test_dial = nobodyAnswers;
    logins.reset();
    defer {
        hostlink.test_dial = null;
        logins.reset();
    }
    const away = service.newUserCopy("", rig.path(&bufs[0], "near/src/a"), FAR, rig.path(&bufs[1], "far/dst/a"), false, true, 0, 1, FAR, @ptrCast(&pane.view)).?;
    try t.expect(service.noteMediatedTerminal(away, FAR, 77, false));
    service.setMediatedFailed(away, "broke off", true);
    try t.expectEqual(@as(usize, 1), inList(&pane));
    jobpanel.clearFinished(&pane.view);
    try t.expect(inList(&pane) == 0 and !rig.ledgerEmpty());
    far.state = .ready;
    for (pane.view.copy_acks.items) |*ack| {
        ack.hc = far;
        ack.retry_due_ms = 0;
    }
    jobs.pumpCopyAcks(&pane.view);

    // Two cuts, one of which left its original under another name.
    const words = "the copy is complete and installed; gone; the source is called .b.sketerm-move-7 until this is tried again";
    for ([_][]const u8{ "b", "c" }, [_][]const u8{ words, "broke off" }) |name, message| {
        const token = service.newUserCopy("", name, FAR, name, true, true, 0, 1, FAR, @ptrCast(&pane.view)).?;
        service.setMediatedFailed(token, message, true);
    }
    jobpanel.clearFinished(&pane.view);
    try t.expectEqual(@as(usize, 1), inList(&pane));
    try said(&pane, "b stays in the list: a file of it may still have a hidden name.");
    const left = try t.allocator.dupe(u8, service.intents.items[service.intents.items.len - 1].token);
    defer t.allocator.free(left);
    try t.expectEqual(.gone, jobpanel.dismissToken(&pane.view, service, left));
    try said(&pane, "Taken off the list. " ++ words);
    try t.expectEqual(@as(usize, 0), inList(&pane));

    // Nothing that is over: a click still says something.
    const waits = service.newUserCopy("", "d", FAR, "d", false, true, 0, 1, FAR, @ptrCast(&pane.view)).?;
    try t.expect(service.recordMediatedFailure(waits, "away", true));
    jobpanel.clearFinished(&pane.view);
    try said(&pane, "Nothing in the list is over yet.");
    service.setMediatedFailed(waits, "away", true);
    jobpanel.clearFinished(&pane.view);
    try pane.settle();
    try t.expect(inList(&pane) == 0 and rig.ledgerEmpty());
}

test "a move, a merge and a delete of many leave behind only what they name" {
    if (c.getuid() == 0) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var pane: Pane = undefined;
    try pane.open(&rig);
    defer pane.close();
    var names: [1024]u8 = undefined;
    const here = &pane.tabs[Pane.near];

    // One of three cannot leave its folder.
    try rig.mkdir("near/src/shut");
    for ([_][]const u8{ "near/src/a", "near/src/b", "near/src/shut/stuck" }) |rel| try rig.write(rel, rel);
    var shut: [256]u8 = undefined;
    _ = c.chmod(rig.path(&shut, "near/src/shut").ptr, 0o500);
    defer _ = c.chmod(rig.path(&shut, "near/src/shut").ptr, 0o700);
    try pane.paste(Pane.near, Pane.near, &.{ "near/src/a", "near/src/shut/stuck", "near/src/b" }, true);
    try pane.settle();
    try t.expectEqualStrings("a b", rig.list("near/dst", &names));
    try t.expectEqualStrings("1 of 3 not moved: stuck (permission denied)", pane.told());
    try t.expect(rig.holds("near/src/shut/stuck", "near/src/shut/stuck"));

    // A folder moved onto one of its name: a merge keeps what only that one has.
    for ([_][]const u8{ "near/src/both", "near/dst/both" }) |rel| try rig.mkdir(rel);
    try rig.write("near/src/both/new", "new");
    try rig.write("near/dst/both/old", "old");
    try pane.show(here, "near/dst");
    try pane.paste(Pane.near, Pane.near, &.{"near/src/both"}, true);
    try pane.until("both folders to be known", @as(usize, 1), &Pane.askedAbout);
    try t.expectEqual(@as(usize, 1), conflict.applyChoices(&pane.view, .replace, false));
    try pane.settle();
    try t.expectEqualStrings("new old", rig.list("near/dst/both", &names));
    try t.expectEqualStrings("shut", rig.list("near/src", &names));

    // Asked on one computer, answered after the tab went to another: the same
    // paths are not deleted there. On the right one, what stays is named.
    var paths = [_][]u8{ try pathOf(&rig, "near/dst/a"), try pathOf(&rig, "near/src/shut/stuck"), try pathOf(&rig, "near/dst/both") };
    defer for (paths) |p| t.allocator.free(p);
    var dirs = [_]bool{ false, false, true };
    var req = ops.DeleteReq{ .allocator = t.allocator, .view = 0, .tab = here, .host = @constCast(FAR), .paths = &paths, .dirs = &dirs };
    ops.deleteConfirmed(&pane.view, &req);
    try pane.settle();
    try t.expectEqualStrings("a b both", rig.list("near/dst", &names));
    req.host = null;
    ops.deleteConfirmed(&pane.view, &req);
    try pane.settle();
    try t.expectEqualStrings("b", rig.list("near/dst", &names));
    try t.expectEqualStrings("1 of 3 not deleted: stuck (permission denied)", pane.told());

    // A folder on the other computer that takes nothing: said, and still here.
    _ = c.chmod(rig.path(&shut, "far/dst").ptr, 0o500);
    try pane.paste(Pane.far, Pane.near, &.{"near/dst/b"}, true);
    try pane.settle();
    _ = c.chmod(rig.path(&shut, "far/dst").ptr, 0o700);
    const row = pane.view.jobs.items[pane.view.jobs.items.len - 1];
    try t.expect(row.state == .failed and std.mem.indexOf(u8, row.messageText(), "permission denied") != null);
    try t.expect(rig.holds("near/dst/b", "near/src/b"));
    try t.expectEqualStrings("", rig.list("far/dst", &names));
    // Copied to the same place after that cut failed: a copy.
    try pane.paste(Pane.far, Pane.near, &.{"near/dst/b"}, false);
    try pane.settle();
    try t.expect(rig.holds("far/dst/b", "near/src/b") and rig.holds("near/dst/b", "near/src/b"));
}

fn copying(count: usize, pane: *Pane) bool {
    var n: usize = 0;
    for (pane.view.jobs.items) |row| if (row.state == .running and row.files_done == 1) {
        n += 1;
    };
    return n == count;
}

test "small copies to another computer run together, cuts and big ones one at a time" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var pane: Pane = undefined;
    try pane.open(&rig);
    defer pane.close();
    const small = [_][]const u8{ "near/src/a", "near/src/b", "near/src/c", "near/src/d", "near/src/e", "near/src/f" };
    for (small) |rel| try rig.write(rel, rel);
    const big = try t.allocator.alloc(u8, @import("../../filebrowser/xferqueue.zig").SMALL_BYTES + 1);
    defer t.allocator.free(big);
    @memset(big, 'x');
    for ([_][]const u8{ "near/src/big", "near/src/large" }) |rel| try rig.write(rel, big);
    const Case = struct { rels: []const []const u8, cut: bool = false, together: usize };
    for ([_]Case{
        .{ .rels = &small, .together = 4 },
        .{ .rels = &.{ "near/src/big", "near/src/large" }, .together = 1 },
        .{ .rels = &small, .cut = true, .together = 1 },
    }) |case| {
        for (small) |rel| {
            var there: [64]u8 = undefined;
            rig.remove(try std.fmt.bufPrint(&there, "far/dst/{s}", .{std.fs.path.basename(rel)}));
        }
        try rig.hold();
        try pane.paste(Pane.far, Pane.near, case.rels, case.cut);
        try pane.until("the copies to wait for their name", case.together, &copying);
        // Whatever else was allowed to begin would have been sent with that.
        try t.expectEqual(case.rels.len - case.together, pane.view.copy_queue.items.items.len + pane.view.pending_jobs.items.len);
        rig.release();
        try pane.settle();
        for (case.rels) |rel| {
            var there: [64]u8 = undefined;
            const copy = try std.fmt.bufPrint(&there, "far/dst/{s}", .{std.fs.path.basename(rel)});
            try t.expect(rig.holds(copy, if (case.rels.len == 2) big else rel));
            try t.expectEqual(!case.cut, rig.exists(rel));
        }
    }
}

fn pathOf(rig: *const Rig, rel: []const u8) ![]u8 {
    return std.fmt.allocPrint(t.allocator, "{s}/{s}", .{ rig.td.path(), rel });
}
