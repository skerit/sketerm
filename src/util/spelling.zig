//! Spell checking through enchant, loaded at runtime: without the
//! library, or without a dictionary, there is simply none. Enchant asks
//! hunspell, aspell and others, and keeps the user's own words in
//! ~/.config/enchant, shared with every program that uses it.
//!
//! One thread only. A word is right when ANY of the languages knows it,
//! for who writes in two of them.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Broker = opaque {};
const Dict = opaque {};

const Api = struct {
    init: *const fn () callconv(.c) ?*Broker,
    free: *const fn (*Broker) callconv(.c) void,
    request: *const fn (*Broker, [*:0]const u8) callconv(.c) ?*Dict,
    free_dict: *const fn (*Broker, *Dict) callconv(.c) void,
    list: *const fn (*Broker, *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, ?*anyopaque) callconv(.c) void, ?*anyopaque) callconv(.c) void,
    check: *const fn (*Dict, [*]const u8, isize) callconv(.c) c_int,
    suggest: *const fn (*Dict, [*]const u8, isize, ?*usize) callconv(.c) ?[*]?[*:0]u8,
    free_list: *const fn (*Dict, [*]?[*:0]u8) callconv(.c) void,
    add: *const fn (*Dict, [*]const u8, isize) callconv(.c) void,
    ignore: *const fn (*Dict, [*]const u8, isize) callconv(.c) void,
};

extern fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;

var tried = false;
var loaded: ?Api = null;

fn api() ?*const Api {
    if (!tried) {
        tried = true;
        loaded = load();
    }
    return if (loaded) |*a| a else null;
}

fn load() ?Api {
    const h = @import("platform.zig").dlopenAny(&.{ "libenchant-2.so.2", "libenchant-2.2.dylib" }) orelse return null;
    var out: Api = undefined;
    inline for (.{
        .{ "init", "enchant_broker_init" },            .{ "free", "enchant_broker_free" },
        .{ "request", "enchant_broker_request_dict" }, .{ "free_dict", "enchant_broker_free_dict" },
        .{ "list", "enchant_broker_list_dicts" },      .{ "check", "enchant_dict_check" },
        .{ "suggest", "enchant_dict_suggest" },        .{ "free_list", "enchant_dict_free_string_list" },
        .{ "add", "enchant_dict_add" },                .{ "ignore", "enchant_dict_add_to_session" },
    }) |s| {
        @field(out, s[0]) = @ptrCast(@alignCast(dlsym(h, s[1]) orelse return null));
    }
    return out;
}

/// More languages than anybody writes in at once.
const MAX_DICTS = 4;
/// Longer than this is no word.
pub const MAX_WORD = 64;
/// Verdicts kept before the memory starts over.
const MAX_KNOWN = 50_000;

pub const Speller = struct {
    alloc: Allocator,
    api: *const Api,
    broker: *Broker,
    dicts: [MAX_DICTS]*Dict = undefined,
    n: usize = 0,
    /// What was asked before: words and whether they are right.
    known: std.StringHashMapUnmanaged(bool) = .empty,
    words: std.heap.ArenaAllocator,

    pub const Error = error{ NoLibrary, NoDictionary, OutOfMemory };

    /// `languages`: "en_US, nl"; those without a dictionary are passed over.
    pub fn open(alloc: Allocator, languages: []const u8) Error!Speller {
        const a = api() orelse return error.NoLibrary;
        const broker = a.init() orelse return error.OutOfMemory;
        var self = Speller{ .alloc = alloc, .api = a, .broker = broker, .words = .init(alloc) };
        errdefer self.close();
        var it = std.mem.tokenizeAny(u8, languages, ", ;");
        while (it.next()) |tag| {
            if (self.n == MAX_DICTS) break;
            var buf: [32:0]u8 = undefined;
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{tag}, 0) catch continue;
            self.dicts[self.n] = a.request(broker, z) orelse continue;
            self.n += 1;
        }
        if (self.n == 0) return error.NoDictionary;
        return self;
    }

    pub fn close(self: *Speller) void {
        for (self.dicts[0..self.n]) |d| self.api.free_dict(self.broker, d);
        self.api.free(self.broker);
        self.known.deinit(self.alloc);
        self.words.deinit();
    }

    /// The answer when it was given before.
    pub fn remembered(self: *const Speller, word: []const u8) ?bool {
        return self.known.get(word);
    }

    pub fn isRight(self: *Speller, word: []const u8) bool {
        if (word.len == 0 or word.len > MAX_WORD) return true;
        if (self.known.get(word)) |right| return right;
        const right = for (self.dicts[0..self.n]) |d| {
            if (self.api.check(d, word.ptr, @intCast(word.len)) == 0) break true;
        } else false;
        self.remember(word, right);
        return right;
    }

    fn remember(self: *Speller, word: []const u8, right: bool) void {
        if (self.known.getPtr(word)) |v| {
            v.* = right;
            return;
        }
        if (self.known.count() >= MAX_KNOWN) self.forget();
        const copy = self.words.allocator().dupe(u8, word) catch return;
        self.known.put(self.alloc, copy, right) catch return;
    }

    fn forget(self: *Speller) void {
        self.known.clearRetainingCapacity();
        _ = self.words.reset(.retain_capacity);
    }

    /// Up to `out.len` better words, copied with `alloc`, taken from each
    /// language in turn.
    pub fn suggest(self: *Speller, alloc: Allocator, word: []const u8, out: [][:0]u8) usize {
        var n: usize = 0;
        if (word.len == 0 or word.len > MAX_WORD) return 0;
        const each = @max(1, out.len / self.n);
        for (self.dicts[0..self.n], 1..) |d, i| {
            var count: usize = 0;
            const list = self.api.suggest(d, word.ptr, @intCast(word.len), &count) orelse continue;
            defer self.api.free_list(d, list);
            const until = if (i == self.n) out.len else @min(out.len, n + each);
            for (list[0..count]) |maybe| {
                if (n >= until) break;
                const s = std.mem.span(maybe orelse break);
                const twice = for (out[0..n]) |o| {
                    if (std.mem.eql(u8, o, s)) break true;
                } else false;
                if (twice) continue;
                out[n] = alloc.dupeSentinel(u8, s, 0) catch return n;
                n += 1;
            }
        }
        return n;
    }

    /// Add `word` to the user's own words, in the first language.
    pub fn add(self: *Speller, word: []const u8) void {
        self.api.add(self.dicts[0], word.ptr, @intCast(word.len));
        // Other forms of it may be right now as well.
        self.forget();
    }

    /// Let `word` pass until the program ends.
    pub fn ignore(self: *Speller, word: []const u8) void {
        self.api.ignore(self.dicts[0], word.ptr, @intCast(word.len));
        self.remember(word, true);
    }
};

/// The languages there are dictionaries for, as "nl, en_US". Empty without any.
pub fn installed(buf: []u8) []const u8 {
    const a = api() orelse return "";
    const broker = a.init() orelse return "";
    defer a.free(broker);
    var w = std.Io.Writer.fixed(buf);
    a.list(broker, &struct {
        fn each(tag: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, user: ?*anyopaque) callconv(.c) void {
            const out: *std.Io.Writer = @ptrCast(@alignCast(user.?));
            const t = std.mem.span(tag);
            var it = std.mem.tokenizeAny(u8, out.buffered(), ", ");
            while (it.next()) |had| if (std.mem.eql(u8, had, t)) return;
            if (out.buffered().len + t.len + 2 > out.buffer.len) return;
            if (out.buffered().len > 0) out.writeAll(", ") catch return;
            out.writeAll(t) catch return;
        }
    }.each, &w);
    return w.buffered();
}

/// The language of `locale` ("nl_BE.UTF-8" -> "nl_BE"); empty for "C".
pub fn ofLocale(locale: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, locale, ".@") orelse locale.len;
    const tag = locale[0..end];
    return if (std.mem.eql(u8, tag, "C") or std.mem.eql(u8, tag, "POSIX")) "" else tag;
}

const testing = std.testing;

test "spelling: the language of a locale" {
    try testing.expectEqualStrings("nl_BE", ofLocale("nl_BE.UTF-8"));
    try testing.expectEqualStrings("de_DE", ofLocale("de_DE@euro"));
    try testing.expectEqualStrings("", ofLocale("C.UTF-8"));
    try testing.expectEqualStrings("", ofLocale(""));
}

test "spelling: a dictionary that is there tells words apart" {
    var buf: [256]u8 = undefined;
    const all = installed(&buf);
    if (all.len == 0) return error.SkipZigTest;
    try testing.expectError(error.NoDictionary, Speller.open(testing.allocator, "xx_XX"));
    const first = all[0 .. std.mem.indexOfScalar(u8, all, ',') orelse all.len];
    var list_buf: [300]u8 = undefined;
    var s = try Speller.open(testing.allocator, try std.fmt.bufPrint(&list_buf, "xx_XX, {s}", .{first}));
    defer s.close();
    try testing.expect(!s.isRight("qzxvwqk"));
    try testing.expectEqual(@as(?bool, false), s.remembered("qzxvwqk"));
    s.ignore("qzxvwqk");
    try testing.expect(s.isRight("qzxvwqk"));
    var out: [3][:0]u8 = undefined;
    const n = s.suggest(testing.allocator, "waterr", &out);
    for (out[0..n]) |o| testing.allocator.free(o);
}
