//! File names that are no text. A file name may hold any byte, and what an old archive or another system wrote
//! need not be UTF-8, which is all that a label, an entry and JSON's strings can hold.
//!
//! `toText` gives such a name a form that is text and still says which bytes it had: a byte that belongs to no
//! character becomes U+FFFD, the replacement character, followed by a variation selector that names the byte and
//! that nothing draws. `toBytes` takes it back, and `toBytes(toText(x))` is `x` for every x, so two names never
//! become one. A name that holds such a pair as real characters has them taken apart too.
//!
//! The window uses the text form everywhere; `toBytes` runs where a name leaves it for the file system.

const std = @import("std");
const Allocator = std.mem.Allocator;
const reflect = @import("reflect.zig");

/// U+FFFD.
const MARK = "\u{FFFD}";
/// The variation selector of byte 0x80; the 127 after it are the other bytes that can be wrong.
const FIRST: u21 = 0xE0100;
const PAIR = MARK.len + 4;

/// The pair that stands for `byte`.
fn pairOf(byte: u8) [PAIR]u8 {
    var out: [PAIR]u8 = undefined;
    out[0..MARK.len].* = MARK.*;
    _ = std.unicode.utf8Encode(FIRST + (byte - 0x80), out[MARK.len..]) catch unreachable;
    return out;
}

/// The byte that `text` starts with the pair of.
fn byteOf(text: []const u8) ?u8 {
    if (text.len < PAIR or !std.mem.startsWith(u8, text, MARK) or charLen(text[MARK.len..]) != 4) return null;
    const cp = std.unicode.utf8Decode(text[MARK.len..PAIR]) catch return null;
    return if (cp >= FIRST and cp < FIRST + 0x80) @intCast(cp - FIRST + 0x80) else null;
}

/// Whether `text` stands for bytes that are no text.
pub fn isMarked(text: []const u8) bool {
    var rest = text;
    while (std.mem.indexOf(u8, rest, MARK)) |at| {
        if (byteOf(rest[at..]) != null) return true;
        rest = rest[at + MARK.len ..];
    }
    return false;
}

/// Whether `toText` leaves `name` as it is.
pub fn isText(name: []const u8) bool {
    return std.unicode.utf8ValidateSlice(name) and !isMarked(name);
}

/// Length of the character `name` starts with, 0 when it starts with none.
fn charLen(name: []const u8) usize {
    const n = std.unicode.utf8ByteSequenceLength(name[0]) catch return 0;
    if (n > name.len) return 0;
    _ = std.unicode.utf8Decode(name[0..n]) catch return 0;
    return n;
}

pub fn toText(a: Allocator, name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < name.len) {
        const n = if (byteOf(name[i..]) != null) 0 else charLen(name[i..]);
        if (n > 0) {
            try out.appendSlice(a, name[i..][0..n]);
            i += n;
        } else {
            // Of a pair that is really there only the first character is taken apart: what follows is no pair then.
            const bad = if (charLen(name[i..]) == 0) 1 else MARK.len;
            for (name[i..][0..bad]) |b| try out.appendSlice(a, &pairOf(b));
            i += bad;
        }
    }
    return out.toOwnedSlice(a);
}

pub fn toTextZ(a: Allocator, name: []const u8) Allocator.Error![:0]u8 {
    const text = try toText(a, name);
    defer a.free(text);
    return a.dupeSentinel(u8, text, 0);
}

pub fn toBytes(a: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        if (byteOf(text[i..])) |b| {
            try out.append(a, b);
            i += PAIR;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

pub fn toBytesZ(a: Allocator, text: []const u8) Allocator.Error![:0]u8 {
    const bytes = try toBytes(a, text);
    defer a.free(bytes);
    return a.dupeSentinel(u8, bytes, 0);
}

/// `toBytes` into `buf`, for the C libraries; null when it does not fit.
pub fn bytesZ(buf: []u8, text: []const u8) ?[:0]u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (true) : (n += 1) {
        if (n == buf.len) return null;
        if (i == text.len) break;
        const wrong = byteOf(text[i..]);
        buf[n] = wrong orelse text[i];
        i += if (wrong == null) 1 else PAIR;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

/// `value` as it came in a message, with every name in it as text. What has to change is allocated in `arena`.
pub fn textIn(arena: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    return convert(arena, .text, @TypeOf(value), value);
}

/// `value` as it goes into a message to the file service, with every name in it as the file system has it. JSON
/// writes such a string as an array of numbers, which every daemon reads.
pub fn bytesIn(arena: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    return convert(arena, .bytes, @TypeOf(value), value);
}

/// A message of the file service with every name in it as text, or an error when it is none. Strings may point into
/// `json`.
pub fn read(comptime T: type, arena: Allocator, json: []const u8) !T {
    return textIn(arena, try std.json.parseFromSliceLeaky(T, arena, json, .{ .ignore_unknown_fields = true }));
}

/// `read` for a caller that keeps the strings longer than `json`.
pub fn readOwned(comptime T: type, arena: Allocator, json: []const u8) !T {
    return textIn(arena, try std.json.parseFromSliceLeaky(T, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }));
}

const Way = enum { text, bytes };

fn differs(way: Way, s: []const u8) bool {
    return switch (way) {
        .text => !isText(s),
        .bytes => isMarked(s),
    };
}

/// Whether anything in `v` has to change; a listing of thousands of ordinary names is looked at and not copied.
fn touches(way: Way, comptime T: type, v: T) bool {
    switch (@typeInfo(T)) {
        .optional => |o| return if (v) |x| touches(way, o.child, x) else false,
        .@"struct" => {
            inline for (reflect.fields(T)) |f| {
                if (!f.attrs.@"comptime" and touches(way, f.type, @field(v, f.name))) return true;
            }
            return false;
        },
        .pointer => |p| {
            if (p.size != .slice) return false;
            if (p.child == u8) return differs(way, v);
            for (v) |x| if (touches(way, p.child, x)) return true;
            return false;
        },
        else => return false,
    }
}

fn convert(arena: Allocator, way: Way, comptime T: type, v: T) Allocator.Error!T {
    if (!touches(way, T, v)) return v;
    switch (@typeInfo(T)) {
        .optional => |o| return if (v) |x| try convert(arena, way, o.child, x) else null,
        .@"struct" => {
            var out = v;
            inline for (reflect.fields(T)) |f| {
                if (!f.attrs.@"comptime") @field(out, f.name) = try convert(arena, way, f.type, @field(v, f.name));
            }
            return out;
        },
        .pointer => |p| {
            if (p.size != .slice) return v;
            if (p.child == u8) {
                const s = switch (way) {
                    .text => try toText(arena, v),
                    .bytes => try toBytes(arena, v),
                };
                return if (p.sentinel() != null) try arena.dupeSentinel(u8, s, 0) else s;
            }
            const out = try arena.alloc(p.child, v.len);
            for (out, v) |*o, x| o.* = try convert(arena, way, p.child, x);
            return out;
        },
        else => return v,
    }
}

const t = std.testing;

test "every name comes back byte for byte, and as text on the way" {
    const names = [_][]const u8{
        "",                  "plain.txt",          "caf\u{e9}",                 "caf\xe9.txt",       "\xff",         "\xc3",
        "\xf0\x9f\x98",      "\x80\x81\xfe",       "a\u{fffd}b",                "\u{fffd}",          "\xed\xa0\x80", "\u{1f600}\xe9",
        // The names that look like what `toText` makes.
        "\u{fffd}\u{e0100}", "\u{fffd}\u{e017f}x", "\u{fffd}\u{fffd}\u{e0169}", "\u{fffd}\u{e0180}", "\u{e0100}",
    };
    for (names) |name| {
        const text = try toText(t.allocator, name);
        defer t.allocator.free(text);
        try t.expect(std.unicode.utf8ValidateSlice(text));
        try t.expectEqual(isText(name), std.mem.eql(u8, name, text));
        const back = try toBytes(t.allocator, text);
        defer t.allocator.free(back);
        try t.expectEqualStrings(name, back);
        var buf: [64]u8 = undefined;
        try t.expectEqualStrings(name, bytesZ(&buf, text).?);
        try t.expect(bytesZ(buf[0..name.len], text) == null);
    }
    // Two names that look alike are not the same.
    const one = try toText(t.allocator, "caf\xe9");
    defer t.allocator.free(one);
    const two = try toText(t.allocator, "caf\xe8");
    defer t.allocator.free(two);
    try t.expect(!std.mem.eql(u8, one, two));
    try t.expect(isMarked(one) and !isMarked("caf\u{fffd}"));

    var prng = std.Random.DefaultPrng.init(7);
    var buf: [40]u8 = undefined;
    for (0..2000) |_| {
        const name = buf[0..prng.random().uintAtMost(usize, buf.len)];
        prng.random().bytes(name);
        const text = try toText(t.allocator, name);
        defer t.allocator.free(text);
        try t.expect(std.unicode.utf8ValidateSlice(text));
        const back = try toBytes(t.allocator, text);
        defer t.allocator.free(back);
        try t.expectEqualStrings(name, back);
    }
}

test "a message is converted wherever a name is in it, and goes over the wire" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Row = struct { name: []const u8, size: u64 = 0, target: ?[]const u8 = null };
    const Reply = struct { req: u32, rows: []const Row, paths: []const []const u8 = &.{}, z: [:0]const u8 = "" };
    const raw = Reply{ .req = 3, .rows = &.{ .{ .name = "good" }, .{ .name = "b\xe9", .size = 4, .target = "\xe8" } }, .paths = &.{"/a/\xff"}, .z = "z\xe9" };
    const text = try textIn(arena, raw);
    try t.expect(isMarked(text.rows[1].name) and isMarked(text.rows[1].target.?) and isMarked(text.paths[0]) and isMarked(text.z));
    try t.expectEqualStrings("good", text.rows[0].name);
    try t.expectEqual(@as(u64, 4), text.rows[1].size);
    // Nothing to change: the very same memory.
    const plain = Reply{ .req = 1, .rows = &.{.{ .name = "x" }} };
    try t.expectEqual(plain.rows.ptr, (try textIn(arena, plain)).rows.ptr);

    const back = try bytesIn(arena, .{ .op = "rename", .rows = text.rows, .to = @as([]const u8, text.paths[0]) });
    var aw: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(back, .{}, &aw.writer);
    const Got = struct { op: []const u8, rows: []const Row, to: []const u8 };
    const got = try std.json.parseFromSliceLeaky(Got, arena, aw.written(), .{});
    try t.expectEqualStrings("b\xe9", got.rows[1].name);
    try t.expectEqualStrings("/a/\xff", got.to);
    try t.expectEqualStrings("rename", got.op);
}
