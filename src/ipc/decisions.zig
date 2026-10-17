//! A client of OpenRouter's Decisions endpoint: one POST asks `noul`
//! questions about a JSON `state` and gets one probability per question
//! id. Modelled on nib's decider (`internal/decider/openrouter.go`): ZDR
//! and no data collection on every request, lenient decoding, one retry
//! for 429/5xx/network errors when the deadline allows, and a failure
//! vocabulary whose `auth` member tells the caller to stop asking.
//!
//! HTTP(S) goes through `std.http.Client` on a private single-threaded
//! `std.Io.Threaded`, so no system library is linked; it runs only in
//! `sketerm mcp`. A request never runs on the caller's thread: `start`
//! hands it to a detached worker and `Job.wait` polls with a deadline.
//! Whichever of the two finishes last frees the job (`State`), so a
//! caller that gave up never races the worker's teardown.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("../util/clock.zig");

pub const DEFAULT_URL = "https://openrouter.ai/api/alpha/decisions";
pub const DEFAULT_MODEL = "typesafe/jev-1.14";
/// A response body longer than this is a network failure.
pub const RESPONSE_MAX: usize = 1 << 20;
/// The wait before the one retry when the answer named none.
pub const RETRY_WAIT_MS: i64 = 200;
/// A retry is made only when this much is left after its wait.
pub const RETRY_MARGIN_MS: i64 = 100;
/// Requests in flight across the process; past it `start` fails `busy`.
/// Bounds the workers a hung far end can hold, since a worker the caller
/// gave up on still runs to the end of its socket timeouts.
pub const IN_FLIGHT_MAX: u32 = 4;
/// Receive/send timeout on the request's socket once connected.
pub const IO_TIMEOUT_MS: i64 = 30_000;

/// One `noul` question: is the claim in `instructions` true of the state?
pub const Question = struct {
    id: []const u8,
    instructions: []const u8,
    when_true: []const u8,
    when_false: []const u8,
};

/// Why a request has no answers (the vocabulary lives in `vocab.zig`,
/// where the tool schemas read it without linking this client).
pub const Failure = @import("../agent/vocab.zig").DecisionFailure;

pub const Answers = struct {
    /// One probability per asked question, in question order.
    p: []const f64,
    model: []const u8 = "",
    input_tokens: u64 = 0,
    cost: f64 = 0,
};

pub const Outcome = union(enum) {
    answers: Answers,
    failed: struct {
        failure: Failure,
        /// The HTTP status for `auth`/`http`, else 0.
        status: u16 = 0,
    },

    fn fail(f: Failure, status: u16) Outcome {
        return .{ .failed = .{ .failure = f, .status = status } };
    }
};

/// One request.
pub const Request = struct {
    url: []const u8 = DEFAULT_URL,
    key: []const u8,
    model: []const u8 = DEFAULT_MODEL,
    /// The `state` object, already JSON.
    state_json: []const u8,
    questions: []const Question,
    /// Monotonic ms (`clock.nowMs`) after which nothing more is tried.
    deadline_ms: i64,
};

/// The request body: model, provider routing (ZDR, no data collection),
/// state and the questions keyed by id.
pub fn requestBody(a: std.mem.Allocator, model: []const u8, state_json: []const u8, questions: []const Question) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.print("{{\"model\":{f},\"provider\":{{\"zdr\":true,\"data_collection\":\"deny\"}},\"state\":", .{std.json.fmt(model, .{})});
    try w.writeAll(state_json);
    try w.writeAll(",\"questions\":{");
    for (questions, 0..) |q, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("{f}:{{\"type\":\"noul\",\"instructions\":{f},\"criteria\":{{\"true\":{f},\"false\":{f}}}}}", .{
            std.json.fmt(q.id, .{}),
            std.json.fmt(q.instructions, .{}),
            std.json.fmt(q.when_true, .{}),
            std.json.fmt(q.when_false, .{}),
        });
    }
    try w.writeAll("}}");
    return aw.toOwnedSlice();
}

/// Decode a 200 body leniently: only `answers.<id>.noul`, `model` and
/// `usage` are read; every asked id must hold a number in [0, 1].
/// @return null for an invalid answer.
pub fn decode(a: std.mem.Allocator, body: []const u8, ids: []const []const u8) ?Answers {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return null;
    if (v != .object) return null;
    const answers = v.object.get("answers") orelse return null;
    if (answers != .object) return null;
    const p = a.alloc(f64, ids.len) catch return null;
    for (ids, p) |id, *out| {
        const ans = answers.object.get(id) orelse return null;
        if (ans != .object) return null;
        const x = numberOf(ans.object.get("noul") orelse return null) orelse return null;
        if (std.math.isNan(x) or x < 0 or x > 1) return null;
        out.* = x;
    }
    var res: Answers = .{ .p = p };
    if (v.object.get("model")) |m| if (m == .string) {
        res.model = m.string;
    };
    if (v.object.get("usage")) |u| if (u == .object) {
        if (u.object.get("input_tokens")) |n| if (numberOf(n)) |x| {
            if (x >= 0 and x < 1e15) res.input_tokens = @intFromFloat(x);
        };
        if (u.object.get("cost")) |n| if (numberOf(n)) |x| {
            res.cost = x;
        };
    };
    return res;
}

fn numberOf(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// One attempt's result and when a retry may follow (null: none helps).
const Attempt = struct {
    outcome: Outcome,
    retry_after_ms: ?i64 = null,
};

/// Ask synchronously, retrying once when the failure may pass and the
/// deadline leaves room for the wait. Answers are allocated in `a`.
pub fn perform(a: std.mem.Allocator, req: Request) Outcome {
    const body = requestBody(a, req.model, req.state_json, req.questions) catch return Outcome.fail(.invalid_request, 0);
    const ids = a.alloc([]const u8, req.questions.len) catch return Outcome.fail(.invalid_request, 0);
    for (req.questions, ids) |q, *id| id.* = q.id;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        if (clock.nowMs() >= req.deadline_ms) return Outcome.fail(.timeout, 0);
        const got = post(a, req, body, ids);
        if (got.outcome == .answers or attempt > 0) return got.outcome;
        const wait = got.retry_after_ms orelse return got.outcome;
        if (req.deadline_ms - clock.nowMs() < wait + RETRY_MARGIN_MS) return got.outcome;
        if (wait > 0) _ = c.usleep(@intCast(wait * 1000));
    }
}

fn post(a: std.mem.Allocator, req: Request, body: []const u8, ids: []const []const u8) Attempt {
    const uri = std.Uri.parse(req.url) catch return .{ .outcome = Outcome.fail(.invalid_request, 0) };
    const gpa = std.heap.c_allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    var client: std.http.Client = .{ .allocator = gpa, .io = threaded.io() };
    defer client.deinit();
    const auth = std.fmt.allocPrint(a, "Bearer {s}", .{req.key}) catch return .{ .outcome = Outcome.fail(.invalid_request, 0) };
    const network: Attempt = .{ .outcome = Outcome.fail(.network, 0), .retry_after_ms = RETRY_WAIT_MS };
    var hr = client.request(.POST, uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = .{ .override = auth },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &.{.{ .name = "X-Title", .value = "sketerm" }},
    }) catch |e| return switch (e) {
        error.UnsupportedUriScheme, error.UriMissingHost => .{ .outcome = Outcome.fail(.invalid_request, 0) },
        else => network,
    };
    defer hr.deinit();
    if (hr.connection) |conn| boundIo(conn.stream_reader.stream.socket.handle);
    hr.transfer_encoding = .{ .content_length = body.len };
    var bw = hr.sendBodyUnflushed(&.{}) catch return network;
    bw.writer.writeAll(body) catch return network;
    bw.end() catch return network;
    (hr.connection orelse return network).flush() catch return network;
    var redirect_buf: [1024]u8 = undefined;
    var response = hr.receiveHead(&redirect_buf) catch return network;
    const status: u16 = @intFromEnum(response.head.status);
    var retry_after: ?i64 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
        const secs = std.fmt.parseInt(i64, std.mem.trim(u8, h.value, " "), 10) catch continue;
        if (secs >= 0 and secs < 3600) retry_after = secs * 1000;
    };
    var transfer_buf: [4096]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const data = reader.allocRemaining(a, .limited(RESPONSE_MAX)) catch return network;
    if (status != 200) return switch (status) {
        401, 402, 403 => .{ .outcome = Outcome.fail(.auth, status) },
        429, 500...599 => .{ .outcome = Outcome.fail(.http, status), .retry_after_ms = retry_after orelse RETRY_WAIT_MS },
        else => .{ .outcome = Outcome.fail(.http, status) },
    };
    const answers = decode(a, data, ids) orelse return .{ .outcome = Outcome.fail(.invalid_answer, 0) };
    return .{ .outcome = .{ .answers = answers } };
}

/// A worker's socket never blocks past `IO_TIMEOUT_MS` once connected.
fn boundIo(fd: c_int) void {
    const tv = c.struct_timeval{ .tv_sec = @intCast(@divTrunc(IO_TIMEOUT_MS, 1000)), .tv_usec = 0 };
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));
}

// ── the detached worker ──────────────────────────────────────────

var in_flight = std.atomic.Value(u32).init(0);

/// Who frees a job: the second of the worker and the waiter to finish.
const State = enum(u8) { running, done, abandoned };

/// One request on its own detached thread. Everything it reads is its
/// own copy, in its own arena.
pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    req: Request,
    state: std.atomic.Value(u8) = .init(@intFromEnum(State.running)),
    outcome: Outcome = Outcome.fail(.timeout, 0),

    /// Copy `req` and start it.
    /// @return error.Busy past `IN_FLIGHT_MAX`.
    pub fn start(req: Request) error{ Busy, OutOfMemory, SpawnFailed }!*Job {
        if (in_flight.fetchAdd(1, .acq_rel) >= IN_FLIGHT_MAX) {
            _ = in_flight.fetchSub(1, .acq_rel);
            return error.Busy;
        }
        errdefer _ = in_flight.fetchSub(1, .acq_rel);
        const gpa = std.heap.c_allocator;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .arena = .init(gpa), .req = undefined };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        const qs = try a.alloc(Question, req.questions.len);
        for (req.questions, qs) |q, *o| o.* = .{
            .id = try a.dupe(u8, q.id),
            .instructions = try a.dupe(u8, q.instructions),
            .when_true = try a.dupe(u8, q.when_true),
            .when_false = try a.dupe(u8, q.when_false),
        };
        job.req = .{
            .url = try a.dupe(u8, req.url),
            .key = try a.dupe(u8, req.key),
            .model = try a.dupe(u8, req.model),
            .state_json = try a.dupe(u8, req.state_json),
            .questions = qs,
            .deadline_ms = req.deadline_ms,
        };
        const th = std.Thread.spawn(.{}, run, .{job}) catch return error.SpawnFailed;
        th.detach();
        return job;
    }

    fn run(job: *Job) void {
        job.outcome = perform(job.arena.allocator(), job.req);
        _ = in_flight.fetchSub(1, .acq_rel);
        if (job.state.cmpxchgStrong(@intFromEnum(State.running), @intFromEnum(State.done), .acq_rel, .acquire) != null) job.destroy();
    }

    fn destroy(job: *Job) void {
        job.arena.deinit();
        std.heap.c_allocator.destroy(job);
    }

    /// Wait until the job's deadline (or `deadline_ms`, the earlier) for
    /// its outcome, copied into `a`. The job is gone after this call: on
    /// a timeout the worker frees it when it ends.
    pub fn wait(job: *Job, a: std.mem.Allocator, deadline_ms: i64) Outcome {
        const until = @min(deadline_ms, job.req.deadline_ms);
        while (job.state.load(.acquire) == @intFromEnum(State.running) and clock.nowMs() < until) _ = c.usleep(2_000);
        if (job.state.cmpxchgStrong(@intFromEnum(State.running), @intFromEnum(State.abandoned), .acq_rel, .acquire) == null)
            return Outcome.fail(.timeout, 0);
        defer job.destroy();
        return switch (job.outcome) {
            .failed => job.outcome,
            .answers => |ans| .{ .answers = .{
                .p = a.dupe(f64, ans.p) catch return Outcome.fail(.invalid_request, 0),
                .model = a.dupe(u8, ans.model) catch "",
                .input_tokens = ans.input_tokens,
                .cost = ans.cost,
            } },
        };
    }
};

/// Requests running now (tests).
pub fn inFlight() u32 {
    return in_flight.load(.acquire);
}

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

/// A one-thread HTTP server on 127.0.0.1 answering each connection with
/// the next canned response; it records the request bodies it read.
pub const FakeServer = struct {
    fd: c_int,
    port: u16,
    responses: []const Canned,
    served: std.atomic.Value(u32) = .init(0),
    last_body: [8192]u8 = undefined,
    last_len: usize = 0,
    last_head: [2048]u8 = undefined,
    last_head_len: usize = 0,
    thread: ?std.Thread = null,

    pub const Canned = struct {
        status: u16 = 200,
        body: []const u8 = "",
        headers: []const u8 = "",
        /// Wait this long before answering.
        delay_ms: u32 = 0,
    };

    pub fn start(self: *FakeServer, responses: []const Canned) !void {
        self.responses = responses;
        self.fd = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
        if (self.fd < 0) return error.Socket;
        var addr = std.mem.zeroes(c.struct_sockaddr_in);
        addr.sin_family = c.AF_INET;
        addr.sin_addr.s_addr = std.mem.nativeToBig(u32, 0x7f000001);
        if (c.bind(self.fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_in)) != 0) return error.Bind;
        if (c.listen(self.fd, 8) != 0) return error.Listen;
        var len: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
        _ = c.getsockname(self.fd, @ptrCast(&addr), &len);
        self.port = std.mem.bigToNative(u16, addr.sin_port);
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    pub fn url(self: *const FakeServer, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/api/alpha/decisions", .{self.port}) catch unreachable;
    }

    pub fn stop(self: *FakeServer) void {
        _ = c.shutdown(self.fd, c.SHUT_RDWR);
        _ = c.close(self.fd);
        if (self.thread) |th| th.join();
    }

    fn serve(self: *FakeServer) void {
        var i: usize = 0;
        while (i < self.responses.len) : (i += 1) {
            const fd = c.accept(self.fd, null, null);
            if (fd < 0) return;
            defer _ = c.close(fd);
            self.readRequest(fd);
            const r = self.responses[i];
            if (r.delay_ms > 0) _ = c.usleep(r.delay_ms * 1000);
            var buf: [8192]u8 = undefined;
            const out = std.fmt.bufPrint(&buf, "HTTP/1.1 {d} X\r\nContent-Length: {d}\r\nConnection: close\r\n{s}\r\n{s}", .{ r.status, r.body.len, r.headers, r.body }) catch return;
            // Counted before the write: the client may return the moment it reads.
            _ = self.served.fetchAdd(1, .acq_rel);
            _ = c.write(fd, out.ptr, out.len);
        }
    }

    fn readRequest(self: *FakeServer, fd: c_int) void {
        var buf: [16384]u8 = undefined;
        var n: usize = 0;
        while (n < buf.len) {
            const got = c.read(fd, buf[n..].ptr, buf.len - n);
            if (got <= 0) return;
            n += @intCast(got);
            const head_end = std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") orelse continue;
            const head = buf[0..head_end];
            var want: usize = 0;
            var lines = std.mem.splitSequence(u8, head, "\r\n");
            while (lines.next()) |l| if (std.ascii.startsWithIgnoreCase(l, "content-length:")) {
                want = std.fmt.parseInt(usize, std.mem.trim(u8, l["content-length:".len..], " "), 10) catch 0;
            };
            if (n - head_end - 4 < want) continue;
            const body = buf[head_end + 4 .. head_end + 4 + want];
            self.last_len = @min(body.len, self.last_body.len);
            @memcpy(self.last_body[0..self.last_len], body[0..self.last_len]);
            self.last_head_len = @min(head.len, self.last_head.len);
            @memcpy(self.last_head[0..self.last_head_len], head[0..self.last_head_len]);
            return;
        }
    }
};

const SAMPLE_QS = [_]Question{
    .{ .id = "r0", .instructions = "Does `message` need `recipients.r0`?", .when_true = "yes", .when_false = "no" },
    .{ .id = "urgent", .instructions = "Is it urgent?", .when_true = "yes", .when_false = "no" },
};

test "the request body: model, ZDR provider routing, the state as given, one noul per id" {
    const a = t.allocator;
    const body = try requestBody(a, DEFAULT_MODEL, "{\"message\":\"hi \\\"x\\\"\"}", &SAMPLE_QS);
    defer a.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer v.deinit();
    const o = v.value.object;
    try t.expectEqualStrings(DEFAULT_MODEL, o.get("model").?.string);
    try t.expect(o.get("provider").?.object.get("zdr").?.bool);
    try t.expectEqualStrings("deny", o.get("provider").?.object.get("data_collection").?.string);
    try t.expectEqualStrings("hi \"x\"", o.get("state").?.object.get("message").?.string);
    const qs = o.get("questions").?.object;
    try t.expectEqual(@as(usize, 2), qs.count());
    try t.expectEqualStrings("noul", qs.get("r0").?.object.get("type").?.string);
    try t.expectEqualStrings("no", qs.get("urgent").?.object.get("criteria").?.object.get("false").?.string);
}

test "answers decode leniently: unknown fields pass, a missing id, out of range or a non-number is invalid" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ids = [_][]const u8{ "r0", "urgent" };
    const ok = decode(a, "{\"model\":\"m\",\"extra\":[1],\"answers\":{\"r0\":{\"type\":\"noul\",\"noul\":0.93,\"why\":\"x\"},\"urgent\":{\"noul\":0},\"other\":{\"noul\":7}},\"usage\":{\"input_tokens\":812,\"cost\":0.0004}}", &ids).?;
    try t.expectEqual(@as(f64, 0.93), ok.p[0]);
    try t.expectEqual(@as(f64, 0), ok.p[1]);
    try t.expectEqualStrings("m", ok.model);
    try t.expectEqual(@as(u64, 812), ok.input_tokens);
    try t.expect(decode(a, "{\"answers\":{\"r0\":{\"noul\":0.5}}}", &ids) == null);
    try t.expect(decode(a, "{\"answers\":{\"r0\":{\"noul\":1.5},\"urgent\":{\"noul\":0}}}", &ids) == null);
    try t.expect(decode(a, "{\"answers\":{\"r0\":{\"noul\":-0.1},\"urgent\":{\"noul\":0}}}", &ids) == null);
    try t.expect(decode(a, "{\"answers\":{\"r0\":{\"noul\":\"high\"},\"urgent\":{\"noul\":0}}}", &ids) == null);
    try t.expect(decode(a, "not json", &ids) == null);
    try t.expect(decode(a, "{\"answers\":[]}", &ids) == null);
}

const GOOD = "{\"model\":\"typesafe/jev-1.14\",\"answers\":{\"r0\":{\"type\":\"noul\",\"noul\":0.83},\"urgent\":{\"type\":\"noul\",\"noul\":0.1}},\"usage\":{\"input_tokens\":100,\"cost\":0.0001}}";

fn ask(a: std.mem.Allocator, srv: *const FakeServer, budget_ms: i64) Outcome {
    var ub: [96]u8 = undefined;
    return perform(a, .{ .url = srv.url(&ub), .key = "k-test", .state_json = "{\"message\":\"m\"}", .questions = &SAMPLE_QS, .deadline_ms = clock.nowMs() + budget_ms });
}

test "a plain-HTTP round trip: headers, body and answers" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
    try srv.start(&.{.{ .body = GOOD }});
    defer srv.stop();
    const got = ask(arena_state.allocator(), &srv, 5_000);
    try t.expectEqual(@as(f64, 0.83), got.answers.p[0]);
    const head = srv.last_head[0..srv.last_head_len];
    try t.expect(std.mem.indexOf(u8, head, "Bearer k-test") != null);
    try t.expect(std.mem.indexOf(u8, head, "X-Title: sketerm") != null);
    try t.expect(std.mem.indexOf(u8, head, "application/json") != null);
    try t.expect(std.mem.indexOf(u8, srv.last_body[0..srv.last_len], "\"zdr\":true") != null);
}

test "429 and 5xx are retried once (Retry-After honoured), 401/402/403 and other 4xx are not" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{ .{ .status = 429, .headers = "Retry-After: 0\r\n" }, .{ .body = GOOD } });
        defer srv.stop();
        try t.expect(ask(a, &srv, 5_000) == .answers);
        try t.expectEqual(@as(u32, 2), srv.served.load(.acquire));
    }
    {
        var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{ .{ .status = 503 }, .{ .status = 502 }, .{ .body = GOOD } });
        defer srv.stop();
        const got = ask(a, &srv, 5_000);
        try t.expectEqual(Failure.http, got.failed.failure);
        try t.expectEqual(@as(u16, 502), got.failed.status);
        // Once, not twice: the third answer was never asked for.
        try t.expectEqual(@as(u32, 2), srv.served.load(.acquire));
        // Unblock the server's last accept.
        _ = ask(a, &srv, 5_000);
    }
    for ([_]u16{ 401, 402, 403 }) |code| {
        var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        const r = [_]FakeServer.Canned{.{ .status = code }};
        try srv.start(&r);
        defer srv.stop();
        const got = ask(a, &srv, 5_000);
        try t.expectEqual(Failure.auth, got.failed.failure);
        try t.expectEqual(code, got.failed.status);
    }
    {
        var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{ .{ .status = 400 }, .{ .body = GOOD } });
        defer srv.stop();
        try t.expectEqual(Failure.http, ask(a, &srv, 5_000).failed.failure);
        try t.expectEqual(@as(u32, 1), srv.served.load(.acquire));
        _ = ask(a, &srv, 5_000);
    }
    {
        // A retry whose Retry-After does not fit the deadline is not made.
        var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{ .{ .status = 429, .headers = "Retry-After: 30\r\n" }, .{ .body = GOOD } });
        defer srv.stop();
        try t.expectEqual(Failure.http, ask(a, &srv, 2_000).failed.failure);
        try t.expectEqual(@as(u32, 1), srv.served.load(.acquire));
        _ = ask(a, &srv, 5_000);
    }
    {
        var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
        try srv.start(&.{.{ .body = "{\"answers\":{\"r0\":{\"noul\":0.5}}}" }});
        defer srv.stop();
        try t.expectEqual(Failure.invalid_answer, ask(a, &srv, 5_000).failed.failure);
    }
}

test "nothing listening is a network failure, retried once; a bad URL is invalid_request" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
    try srv.start(&.{});
    srv.stop();
    try t.expectEqual(Failure.network, ask(a, &srv, 5_000).failed.failure);
    try t.expectEqual(Failure.invalid_request, perform(a, .{ .url = "not a url", .key = "k", .state_json = "{}", .questions = &SAMPLE_QS, .deadline_ms = clock.nowMs() + 1000 }).failed.failure);
}

test "a job past its deadline answers timeout at once; the worker frees itself when it ends" {
    var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
    try srv.start(&.{.{ .body = GOOD, .delay_ms = 600 }});
    defer srv.stop();
    var ub: [96]u8 = undefined;
    const before = inFlight();
    const job = try Job.start(.{ .url = srv.url(&ub), .key = "k", .state_json = "{}", .questions = &SAMPLE_QS, .deadline_ms = clock.nowMs() + 5_000 });
    const started = clock.nowMs();
    try t.expectEqual(Failure.timeout, job.wait(t.allocator, clock.nowMs() + 100).failed.failure);
    try t.expect(clock.nowMs() - started < 500);
    // The abandoned worker finishes and leaves the in-flight count.
    const until = clock.nowMs() + 5_000;
    while (inFlight() > before and clock.nowMs() < until) _ = c.usleep(10_000);
    try t.expectEqual(before, inFlight());
}

test "a job that answers in time hands its answers over; past IN_FLIGHT_MAX start is busy" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    var srv: FakeServer = .{ .fd = -1, .port = 0, .responses = &.{} };
    try srv.start(&.{.{ .body = GOOD }});
    defer srv.stop();
    var ub: [96]u8 = undefined;
    const job = try Job.start(.{ .url = srv.url(&ub), .key = "k", .state_json = "{}", .questions = &SAMPLE_QS, .deadline_ms = clock.nowMs() + 5_000 });
    const got = job.wait(arena_state.allocator(), clock.nowMs() + 5_000);
    try t.expectEqual(@as(f64, 0.1), got.answers.p[1]);
    const saved = in_flight.swap(IN_FLIGHT_MAX, .acq_rel);
    defer in_flight.store(saved, .release);
    try t.expectError(error.Busy, Job.start(.{ .key = "k", .state_json = "{}", .questions = &SAMPLE_QS, .deadline_ms = 0 }));
}
