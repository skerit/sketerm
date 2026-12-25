//! The browser protocol of KeePassXC, spoken over its own socket: the one
//! its browser extension speaks through `keepassxc-proxy`.
//!
//! Every message but the first is a NaCl box between a key pair made for
//! this one connection and KeePassXC's. KeePassXC knows a browser by the
//! `Association` its user gave a name in KeePassXC's own window; without one
//! it answers with nothing. Which logins fit an address, and whether to ask
//! before it hands one out, is its decision and its user's setting.
//!
//! A `Session` is one question (`Want`) as a state machine without a socket:
//! bytes in, bytes out, events. GTK-free. The GUI half is
//! `ui/keepassclient.zig`.

const std = @import("std");
const Box = std.crypto.nacl.Box;
const X25519 = std.crypto.dh.X25519;
const b64 = std.base64.standard;

/// Where it listens below the runtime folder, when its user has switched the
/// browser integration on; the second is what older ones have.
pub const SOCKETS = [_][]const u8{
    "app/org.keepassxc.KeePassXC/org.keepassxc.KeePassXC.BrowserServer",
    "org.keepassxc.KeePassXC.BrowserServer",
};

pub const KEY_LEN = Box.public_length;
pub const NONCE_LEN = Box.nonce_length;

/// The longest answer read. A database with hundreds of logins for one site
/// stays far below it.
const MAX_MESSAGE: usize = 1024 * 1024;

/// How KeePassXC knows this browser: the name its user gave it, and the key
/// that came with the request. Whoever has both can ask like we do, so the
/// file that keeps them is the user's alone.
pub const Association = struct {
    id: []const u8,
    key: []const u8,
};

pub const Login = struct {
    login: []const u8 = "",
    password: []const u8 = "",
    name: []const u8 = "",
    uuid: []const u8 = "",
    /// The one-time code of the moment; "" for a login that has none. By the
    /// time it is typed it can be over: ask for `Want.code`.
    totp: []const u8 = "",
};

/// The question of a session.
pub const Want = union(enum) {
    /// The logins for the address.
    logins,
    /// The one-time code of the login with this `Login.uuid`.
    code: []const u8,
    /// Keep this login for the address, in place of the password it has for
    /// that name. KeePassXC asks its user before it changes one.
    save: struct { login: []const u8, password: []const u8 },
};

/// Random bytes for one session. The caller's, so that a test can choose.
pub const Seed = struct {
    secret: [KEY_LEN]u8,
    id_secret: [KEY_LEN]u8,
    client: [NONCE_LEN]u8,
    nonce: [NONCE_LEN]u8,
};

pub const Event = union(enum) {
    /// KeePassXC asks its user to name this browser, once.
    naming,
    /// He did: keep this.
    named: Association,
    /// The database is locked, and KeePassXC shows its window. The question
    /// is asked again when it opens.
    locked,
    /// Borrowed until the next `next` or `deinit`, which wipe them.
    logins: []const Login,
    /// There is no login for the address, or none its user wants to give; or
    /// no one-time code.
    none,
    /// Borrowed like the logins.
    code: []const u8,
    saved,
    /// It had the login already, as it is.
    already,
    /// It did not take the login, or its user did not let us see the ones it
    /// has for the address, and a second one of the same name helps nobody.
    not_saved,
    /// He did not name it.
    refused,
    /// An answer we cannot read, or one that is not KeePassXC's.
    broken,
};

/// KeePassXC's error numbers that mean something to us (`BrowserAction`).
const Code = enum(u32) {
    database_not_opened = 1,
    denied = 6,
    association_failed = 8,
    no_url = 14,
    no_logins = 15,
    _,
};

const Action = enum {
    @"change-public-keys",
    @"test-associate",
    associate,
    @"get-logins",
    @"get-totp",
    @"set-login",
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    url: []u8,
    /// Its text is this session's own.
    want: Want,
    secret: [KEY_LEN]u8,
    public: [KEY_LEN]u8,
    id_key: [KEY_LEN]u8,
    client: [NONCE_LEN]u8,
    nonce: [NONCE_LEN]u8,
    host: ?[KEY_LEN]u8 = null,
    known: ?std.json.Parsed(Association) = null,
    asked: Action = .@"change-public-keys",
    /// Waiting for the user to open the database.
    waiting: bool = false,
    in: std.ArrayList(u8) = .empty,
    /// What is to be written to the socket.
    out: std.ArrayList(u8) = .empty,
    answer: std.heap.ArenaAllocator,
    /// The secrets in `answer`.
    plain: []u8 = &.{},
    entries: []const Login = &.{},

    /// @param known  what `Event.named` gave before, or null for a first time.
    pub fn init(gpa: std.mem.Allocator, url: []const u8, want: Want, known: ?Association, seed: Seed) !Session {
        const own_want = try copyWant(gpa, want);
        errdefer freeWant(gpa, own_want);
        const own_url = try gpa.dupe(u8, url);
        errdefer gpa.free(own_url);
        var self: Session = .{
            .gpa = gpa,
            .url = own_url,
            .want = own_want,
            .secret = seed.secret,
            .public = publicOf(seed.secret) orelse return error.BadSeed,
            .id_key = publicOf(seed.id_secret) orelse return error.BadSeed,
            .client = seed.client,
            .nonce = seed.nonce,
            .answer = .init(gpa),
        };
        errdefer self.release();
        if (known) |k| self.known = try copyAssociation(gpa, k);
        try self.sendKeys();
        return self;
    }

    pub fn deinit(self: *Session) void {
        self.release();
        self.gpa.free(self.url);
        freeWant(self.gpa, self.want);
        self.* = undefined;
    }

    fn release(self: *Session) void {
        std.crypto.secureZero(u8, &self.secret);
        if (self.known) |k| k.deinit();
        std.crypto.secureZero(u8, self.in.allocatedSlice());
        self.in.deinit(self.gpa);
        self.out.deinit(self.gpa);
        self.forget();
        self.answer.deinit();
    }

    /// Wipe the passwords of the last answer.
    fn forget(self: *Session) void {
        std.crypto.secureZero(u8, self.plain);
        for (self.entries) |e| std.crypto.secureZero(u8, @constCast(e.password));
        self.plain = &.{};
        self.entries = &.{};
        _ = self.answer.reset(.free_all);
    }

    pub fn receive(self: *Session, bytes: []const u8) !void {
        if (self.in.items.len + bytes.len > MAX_MESSAGE) return error.TooLarge;
        try self.in.appendSlice(self.gpa, bytes);
    }

    /// Take the next whole message out of what was received.
    /// @return null when there is none yet, or it asked for nothing but the
    ///         next question, which is then in `out`.
    pub fn next(self: *Session) !?Event {
        while (self.takeMessage()) |raw| {
            defer {
                std.crypto.secureZero(u8, raw);
                self.gpa.free(raw);
            }
            if (try self.handle(raw)) |event| return event;
        }
        return null;
    }

    /// KeePassXC writes its messages one after the other with nothing
    /// between them: one ends where its braces do.
    fn takeMessage(self: *Session) ?[]u8 {
        const all = self.in.items;
        const start = std.mem.indexOfScalar(u8, all, '{') orelse return null;
        var depth: usize = 0;
        var quoted = false;
        var i = start;
        while (i < all.len) : (i += 1) switch (all[i]) {
            '\\' => if (quoted) {
                i += 1;
            },
            '"' => quoted = !quoted,
            '{' => depth += @intFromBool(!quoted),
            '}' => if (!quoted) {
                depth -= 1;
                if (depth != 0) continue;
                const raw = self.gpa.dupe(u8, all[start .. i + 1]) catch return null;
                const rest = all.len - (i + 1);
                std.mem.copyForwards(u8, all[0..rest], all[i + 1 ..]);
                std.crypto.secureZero(u8, all[rest..]);
                self.in.shrinkRetainingCapacity(rest);
                return raw;
            },
            else => {},
        };
        return null;
    }

    const Envelope = struct {
        action: []const u8 = "",
        message: []const u8 = "",
        nonce: []const u8 = "",
        publicKey: []const u8 = "",
        errorCode: std.json.Value = .null,
    };

    fn handle(self: *Session, raw: []const u8) !?Event {
        self.forget();
        const a = self.answer.allocator();
        const env = std.json.parseFromSliceLeaky(Envelope, a, raw, .{ .ignore_unknown_fields = true }) catch return .broken;
        // KeePassXC tells every browser when its database opens or locks.
        if (std.mem.eql(u8, env.action, "database-unlocked")) {
            if (!self.waiting) return null;
            self.waiting = false;
            return self.askAgain();
        }
        const action = std.meta.stringToEnum(Action, env.action) orelse return null;
        if (action != self.asked) return null;
        if (codeOf(env.errorCode)) |code| return self.failed(code);
        if (action == .@"change-public-keys") {
            var key: [KEY_LEN]u8 = undefined;
            if (!decodeExact(&key, env.publicKey)) return .broken;
            self.host = key;
            return self.askAgain();
        }
        self.plain = self.open(a, env) orelse return .broken;
        return self.answered(a);
    }

    fn askAgain(self: *Session) !?Event {
        if (self.known) |k| {
            try self.ask(.@"test-associate", .{ .action = "test-associate", .id = k.value.id, .key = k.value.key });
            return null;
        }
        var own: [44]u8 = undefined;
        var id: [44]u8 = undefined;
        try self.ask(.associate, .{
            .action = "associate",
            .key = b64.Encoder.encode(&own, &self.public),
            .idKey = b64.Encoder.encode(&id, &self.id_key),
        });
        return .naming;
    }

    fn failed(self: *Session, code: Code) !?Event {
        switch (code) {
            .database_not_opened => {
                self.waiting = true;
                return .locked;
            },
            .no_logins => {
                if (self.want != .save or self.asked != .@"get-logins") return .none;
                try self.askSave("");
                return null;
            },
            .no_url => return .none,
            .denied => return if (self.asked == .associate) .refused else if (self.want == .save) .not_saved else .none,
            .association_failed => {
                // Its user removed us from the database, or opened another.
                const again = self.asked == .@"test-associate";
                if (self.known) |k| k.deinit();
                self.known = null;
                return if (again) self.askAgain() else .refused;
            },
            _ => return if (self.asked == .associate) .refused else if (self.asked == .@"set-login") .not_saved else .broken,
        }
    }

    const Answer = struct {
        success: []const u8 = "",
        id: []const u8 = "",
        totp: []const u8 = "",
        /// "success" or "error" in the answer to `set-login`.
        @"error": []const u8 = "",
    };

    fn answered(self: *Session, a: std.mem.Allocator) !?Event {
        const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const got = std.json.parseFromSliceLeaky(Answer, a, self.plain, lax) catch return .broken;
        // Apart, because `set-login` answers with `"entries": 0`.
        if (self.asked == .@"get-logins") {
            const Entries = struct { entries: []const Login = &.{} };
            self.entries = (std.json.parseFromSliceLeaky(Entries, a, self.plain, lax) catch return .broken).entries;
        }
        if (!std.mem.eql(u8, got.success, "true")) return if (self.asked == .associate) .refused else .broken;
        switch (self.asked) {
            .@"change-public-keys" => return .broken,
            .associate => {
                if (got.id.len == 0) return .broken;
                var id: [44]u8 = undefined;
                const key = b64.Encoder.encode(&id, &self.id_key);
                self.known = try copyAssociation(self.gpa, .{ .id = got.id, .key = key });
                try self.askWanted();
                return .{ .named = self.known.?.value };
            },
            .@"test-associate" => {
                try self.askWanted();
                return null;
            },
            .@"get-logins" => {
                if (self.want == .save) return self.saveBeside(self.entries);
                return if (self.entries.len == 0) .none else .{ .logins = self.entries };
            },
            .@"get-totp" => return if (got.totp.len == 0) .none else .{ .code = got.totp },
            .@"set-login" => return if (std.mem.eql(u8, got.@"error", "error")) .not_saved else .saved,
        }
    }

    /// KeePassXC has these for the address already.
    fn saveBeside(self: *Session, has: []const Login) !?Event {
        if (has.len == 0) return .not_saved;
        const new = self.want.save;
        var same: ?Login = null;
        for (has) |l| if (std.mem.eql(u8, l.login, new.login)) {
            if (std.mem.eql(u8, l.password, new.password)) return .already;
            same = same orelse l;
        };
        try self.askSave(if (same) |l| l.uuid else "");
        return null;
    }

    /// @param uuid  of the login that gets the new password, "" for a new login.
    fn askSave(self: *Session, uuid: []const u8) !void {
        const new = self.want.save;
        try self.ask(.@"set-login", .{
            .action = "set-login",
            .id = self.known.?.value.id,
            .url = self.url,
            .submitUrl = self.url,
            .login = new.login,
            .password = new.password,
            .uuid = uuid,
        });
    }

    fn askWanted(self: *Session) !void {
        switch (self.want) {
            .logins, .save => {},
            .code => |uuid| return self.ask(.@"get-totp", .{ .action = "get-totp", .uuid = uuid }),
        }
        const k = self.known.?.value;
        const keys = [_]Association{k};
        try self.ask(.@"get-logins", .{ .action = "get-logins", .url = self.url, .keys = &keys });
    }

    fn sendKeys(self: *Session) !void {
        self.asked = .@"change-public-keys";
        var key: [44]u8 = undefined;
        var nonce: [32]u8 = undefined;
        var client: [32]u8 = undefined;
        try self.write(.{
            .action = "change-public-keys",
            .publicKey = b64.Encoder.encode(&key, &self.public),
            .nonce = b64.Encoder.encode(&nonce, &self.nonce),
            .clientID = b64.Encoder.encode(&client, &self.client),
        });
    }

    fn ask(self: *Session, action: Action, question: anytype) !void {
        self.asked = action;
        // One key pair never uses a nonce twice: ours is odd after even.
        increment(&self.nonce);
        increment(&self.nonce);
        const plain = try std.json.Stringify.valueAlloc(self.gpa, question, .{});
        defer wipeFree(self.gpa, plain);
        const sealed = try self.gpa.alloc(u8, plain.len + Box.tag_length);
        defer self.gpa.free(sealed);
        try Box.seal(sealed, plain, self.nonce, self.host orelse return error.NoHostKey, self.secret);
        const text = try self.gpa.alloc(u8, b64.Encoder.calcSize(sealed.len));
        defer self.gpa.free(text);
        var nonce: [32]u8 = undefined;
        var client: [32]u8 = undefined;
        try self.write(.{
            .action = @tagName(action),
            .message = b64.Encoder.encode(text, sealed),
            .nonce = b64.Encoder.encode(&nonce, &self.nonce),
            .clientID = b64.Encoder.encode(&client, &self.client),
            // Its window comes up when the database is locked.
            .triggerUnlock = "true",
        });
    }

    fn write(self: *Session, message: anytype) !void {
        const text = try std.json.Stringify.valueAlloc(self.gpa, message, .{});
        defer self.gpa.free(text);
        try self.out.appendSlice(self.gpa, text);
    }

    /// The text of a sealed answer. Its nonce is ours plus one, which is what
    /// makes it the answer to this question and no older one.
    fn open(self: *Session, a: std.mem.Allocator, env: Envelope) ?[]u8 {
        var want = self.nonce;
        increment(&want);
        var nonce: [NONCE_LEN]u8 = undefined;
        if (!decodeExact(&nonce, env.nonce) or !std.mem.eql(u8, &nonce, &want)) return null;
        const len = b64.Decoder.calcSizeForSlice(env.message) catch return null;
        if (len < Box.tag_length) return null;
        const sealed = a.alloc(u8, len) catch return null;
        b64.Decoder.decode(sealed, env.message) catch return null;
        const text = a.alloc(u8, len - Box.tag_length) catch return null;
        Box.open(text, sealed, nonce, self.host orelse return null, self.secret) catch return null;
        return text;
    }
};

fn copyWant(gpa: std.mem.Allocator, from: Want) !Want {
    switch (from) {
        .logins => return .logins,
        .code => |uuid| return .{ .code = try gpa.dupe(u8, uuid) },
        .save => |new| {
            const login = try gpa.dupe(u8, new.login);
            errdefer gpa.free(login);
            return .{ .save = .{ .login = login, .password = try gpa.dupe(u8, new.password) } };
        },
    }
}

fn freeWant(gpa: std.mem.Allocator, want: Want) void {
    switch (want) {
        .logins => {},
        .code => |uuid| gpa.free(uuid),
        .save => |new| {
            gpa.free(new.login);
            wipeFree(gpa, new.password);
        },
    }
}

fn wipeFree(gpa: std.mem.Allocator, text: []const u8) void {
    std.crypto.secureZero(u8, @constCast(text));
    gpa.free(text);
}

fn copyAssociation(gpa: std.mem.Allocator, from: Association) !std.json.Parsed(Association) {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = .init(gpa);
    errdefer arena.deinit();
    return .{ .arena = arena, .value = .{ .id = try arena.allocator().dupe(u8, from.id), .key = try arena.allocator().dupe(u8, from.key) } };
}

/// 0.16 cannot fail to tell, 0.17 cannot fail.
fn publicOf(secret: [KEY_LEN]u8) ?[KEY_LEN]u8 {
    const key = X25519.recoverPublicKey(secret);
    if (comptime @typeInfo(@TypeOf(key)) == .error_union) return key catch null;
    return key;
}

/// `sodium_increment`: a little-endian number, plus one.
fn increment(nonce: *[NONCE_LEN]u8) void {
    for (nonce) |*byte| {
        byte.* +%= 1;
        if (byte.* != 0) return;
    }
}

fn decodeExact(out: []u8, text: []const u8) bool {
    const len = b64.Decoder.calcSizeForSlice(text) catch return false;
    if (len != out.len) return false;
    b64.Decoder.decode(out, text) catch return false;
    return true;
}

/// Numbers come as text, and as numbers from other versions.
fn codeOf(value: std.json.Value) ?Code {
    const n: i64 = switch (value) {
        .integer => |i| i,
        .string => |s| std.fmt.parseInt(i64, s, 10) catch return @enumFromInt(0),
        .null => return null,
        else => 0,
    };
    return @enumFromInt(std.math.cast(u32, n) orelse 0);
}

/// KeePassXC's end of the talk, for the tests and the rigs.
pub const FakeHost = struct {
    arena: std.heap.ArenaAllocator,
    secret: [KEY_LEN]u8 = @splat(7),
    client: [KEY_LEN]u8 = undefined,
    nonce: [NONCE_LEN]u8 = undefined,
    /// Of the last question.
    action: []const u8 = "",

    /// @return the plain text of a question, "" for the keys.
    pub fn hear(self: *FakeHost, bytes: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        const Question = struct { action: []const u8, publicKey: []const u8 = "", message: []const u8 = "", nonce: []const u8, clientID: []const u8 };
        const q = try std.json.parseFromSliceLeaky(Question, a, try a.dupe(u8, bytes), .{ .ignore_unknown_fields = true });
        self.action = q.action;
        if (!decodeExact(&self.nonce, q.nonce)) return error.BadNonce;
        if (q.publicKey.len != 0) return if (decodeExact(&self.client, q.publicKey)) "" else error.BadKey;
        const sealed = try a.alloc(u8, try b64.Decoder.calcSizeForSlice(q.message));
        try b64.Decoder.decode(sealed, q.message);
        if (sealed.len < Box.tag_length) return error.BadMessage;
        const text = try a.alloc(u8, sealed.len - Box.tag_length);
        try Box.open(text, sealed, self.nonce, self.client, self.secret);
        return text;
    }

    /// The answer to the last question, sealed.
    pub fn say(self: *FakeHost, text: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        increment(&self.nonce);
        const sealed = try a.alloc(u8, text.len + Box.tag_length);
        try Box.seal(sealed, text, self.nonce, self.client, self.secret);
        const message = try a.alloc(u8, b64.Encoder.calcSize(sealed.len));
        var nonce: [32]u8 = undefined;
        return std.json.Stringify.valueAlloc(a, .{
            .action = self.action,
            .message = b64.Encoder.encode(message, sealed),
            .nonce = b64.Encoder.encode(&nonce, &self.nonce),
        }, .{});
    }

    /// The answer to the keys, in the clear.
    pub fn sayKeys(self: *FakeHost) ![]const u8 {
        var key: [44]u8 = undefined;
        const public = publicOf(self.secret) orelse return error.BadKey;
        return std.json.Stringify.valueAlloc(self.arena.allocator(), .{
            .action = "change-public-keys",
            .publicKey = b64.Encoder.encode(&key, &public),
            .success = "true",
        }, .{});
    }
};

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

const TestTalk = struct {
    host: FakeHost,
    session: Session,

    fn init(url: []const u8, want: Want, known: ?Association) !TestTalk {
        const seed: Seed = .{ .secret = @splat(1), .id_secret = @splat(2), .client = @splat(3), .nonce = @splat(0xff) };
        var self: TestTalk = .{ .host = .{ .arena = .init(t.allocator) }, .session = try .init(t.allocator, url, want, known, seed) };
        errdefer self.deinit();
        _ = try self.hear();
        try t.expectEqualStrings("change-public-keys", self.host.action);
        try self.session.receive(try self.host.sayKeys());
        return self;
    }

    fn deinit(self: *TestTalk) void {
        self.session.deinit();
        self.host.arena.deinit();
    }

    fn hear(self: *TestTalk) ![]const u8 {
        defer self.session.out.clearRetainingCapacity();
        return self.host.hear(self.session.out.items);
    }

    fn say(self: *TestTalk, text: []const u8) !void {
        try self.session.receive(try self.host.say(text));
    }
};

test "keepassxc: a first time asks for a name, then for the logins" {
    var talk: TestTalk = try .init("https://example.org/login", .logins, null);
    defer talk.deinit();
    const s = &talk.session;
    try t.expect((try s.next()).? == .naming);
    try t.expect(std.mem.indexOf(u8, try talk.hear(), "\"idKey\"") != null);
    try talk.say("{\"success\":\"true\",\"id\":\"laptop\",\"hash\":\"x\"}");
    const named = (try s.next()).?.named;
    try t.expectEqualStrings("laptop", named.id);
    const asked = try talk.hear();
    try t.expectEqualStrings("get-logins", talk.host.action);
    try t.expect(std.mem.indexOf(u8, asked, "https://example.org/login") != null and std.mem.indexOf(u8, asked, "laptop") != null);
    try talk.say("{\"success\":\"true\",\"count\":\"1\",\"entries\":[{\"login\":\"jo\",\"password\":\"p\\u00e4ss}\\\"\",\"name\":\"Example\",\"uuid\":\"u\",\"stringFields\":[]}]}");
    const logins = (try s.next()).?.logins;
    try t.expectEqual(@as(usize, 1), logins.len);
    try t.expectEqualStrings("jo", logins[0].login);
    try t.expectEqualStrings("päss}\"", logins[0].password);
}

test "keepassxc: a locked database is asked again once it is open" {
    var talk: TestTalk = try .init("https://example.org/", .logins, .{ .id = "laptop", .key = "abc" });
    defer talk.deinit();
    const s = &talk.session;
    try t.expect(try s.next() == null);
    try t.expect(std.mem.indexOf(u8, try talk.hear(), "\"laptop\"") != null);
    try s.receive("{\"action\":\"test-associate\",\"error\":\"Database not opened\",\"errorCode\":\"1\"}");
    try t.expect((try s.next()).? == .locked);
    try t.expectEqual(@as(usize, 0), s.out.items.len);
    // Two messages at once, and the first in pieces.
    try s.receive("{\"action\":\"database-");
    try t.expect(try s.next() == null);
    try s.receive("locked\"}{\"action\":\"database-unlocked\"}");
    try t.expect(try s.next() == null);
    _ = try talk.hear();
    try t.expectEqualStrings("test-associate", talk.host.action);
    try talk.say("{\"success\":\"true\",\"id\":\"laptop\"}");
    try t.expect(try s.next() == null);
    _ = try talk.hear();
    try s.receive("{\"action\":\"get-logins\",\"error\":\"No logins found\",\"errorCode\":15}");
    try t.expect((try s.next()).? == .none);
}

test "keepassxc: a browser its user removed asks for a name again" {
    var talk: TestTalk = try .init("https://example.org/", .logins, .{ .id = "old", .key = "abc" });
    defer talk.deinit();
    const s = &talk.session;
    _ = try s.next();
    _ = try talk.hear();
    try s.receive("{\"action\":\"test-associate\",\"errorCode\":\"8\"}");
    try t.expect((try s.next()).? == .naming);
    _ = try talk.hear();
    try s.receive("{\"action\":\"associate\",\"errorCode\":\"6\"}");
    try t.expect((try s.next()).? == .refused);
}

test "keepassxc: an answer to another question is not believed" {
    var talk: TestTalk = try .init("https://example.org/", .logins, .{ .id = "laptop", .key = "abc" });
    defer talk.deinit();
    const s = &talk.session;
    _ = try s.next();
    _ = try talk.hear();
    increment(&talk.host.nonce);
    try talk.say("{\"success\":\"true\"}");
    try t.expect((try s.next()).? == .broken);
}

test "keepassxc: a login is saved beside what is there, changed under its own name, or left alone" {
    const new: Want = .{ .save = .{ .login = "jo", .password = "new" } };
    const others = "{\"login\":\"kim\",\"password\":\"k\",\"uuid\":\"11\"}";
    const cases = [_]struct { has: []const u8, uuid: ?[]const u8, says: []const u8 = "success", ends: std.meta.Tag(Event) }{
        .{ .has = "", .uuid = "", .ends = .saved },
        .{ .has = others, .uuid = "", .ends = .saved },
        .{ .has = others ++ ",{\"login\":\"jo\",\"password\":\"old\",\"uuid\":\"22\"}", .uuid = "22", .ends = .saved },
        // Its user answers "Cancel" in KeePassXC's own window.
        .{ .has = "{\"login\":\"jo\",\"password\":\"old\",\"uuid\":\"22\"}", .uuid = "22", .says = "error", .ends = .not_saved },
        .{ .has = "{\"login\":\"jo\",\"password\":\"new\",\"uuid\":\"22\"}", .uuid = null, .ends = .already },
    };
    for (cases) |case| {
        var talk: TestTalk = try .init("https://example.org/", new, .{ .id = "laptop", .key = "abc" });
        defer talk.deinit();
        const s = &talk.session;
        _ = try s.next();
        _ = try talk.hear();
        try talk.say("{\"success\":\"true\"}");
        try t.expect(try s.next() == null);
        _ = try talk.hear();
        try t.expectEqualStrings("get-logins", talk.host.action);
        var buf: [256]u8 = undefined;
        if (case.has.len == 0) {
            try s.receive("{\"action\":\"get-logins\",\"errorCode\":15}");
        } else try talk.say(try std.fmt.bufPrint(&buf, "{{\"success\":\"true\",\"entries\":[{s}]}}", .{case.has}));
        if (case.uuid) |uuid| {
            try t.expect(try s.next() == null);
            const asked = try talk.hear();
            try t.expectEqualStrings("set-login", talk.host.action);
            const Asked = struct { login: []const u8, password: []const u8, uuid: []const u8, id: []const u8 };
            const got = try std.json.parseFromSliceLeaky(Asked, talk.host.arena.allocator(), asked, .{ .ignore_unknown_fields = true });
            try t.expectEqualStrings("jo new laptop", try std.fmt.bufPrint(&buf, "{s} {s} {s}", .{ got.login, got.password, got.id }));
            try t.expectEqualStrings(uuid, got.uuid);
            try talk.say(try std.fmt.bufPrint(&buf, "{{\"success\":\"true\",\"count\":0,\"entries\":0,\"error\":\"{s}\"}}", .{case.says}));
        }
        try t.expectEqual(case.ends, std.meta.activeTag((try s.next()).?));
    }
}

test "keepassxc: nothing is saved beside logins its user keeps from us" {
    var talk: TestTalk = try .init("https://example.org/", .{ .save = .{ .login = "jo", .password = "new" } }, .{ .id = "laptop", .key = "abc" });
    defer talk.deinit();
    const s = &talk.session;
    _ = try s.next();
    _ = try talk.hear();
    try talk.say("{\"success\":\"true\"}");
    _ = try s.next();
    _ = try talk.hear();
    try talk.say("{\"success\":\"true\",\"entries\":[]}");
    try t.expect((try s.next()).? == .not_saved);
}

test "keepassxc: a one-time code is asked by the login it belongs to" {
    for ([_][]const u8{ "123456", "" }) |code| {
        var talk: TestTalk = try .init("https://example.org/", .{ .code = "aa11" }, .{ .id = "laptop", .key = "abc" });
        defer talk.deinit();
        const s = &talk.session;
        _ = try s.next();
        _ = try talk.hear();
        try talk.say("{\"success\":\"true\"}");
        _ = try s.next();
        try t.expect(std.mem.indexOf(u8, try talk.hear(), "\"aa11\"") != null);
        try t.expectEqualStrings("get-totp", talk.host.action);
        var buf: [64]u8 = undefined;
        try talk.say(try std.fmt.bufPrint(&buf, "{{\"success\":\"true\",\"totp\":\"{s}\"}}", .{code}));
        const event = (try s.next()).?;
        if (code.len == 0) try t.expect(event == .none) else try t.expectEqualStrings(code, event.code);
    }
}
