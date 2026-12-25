//! Remote directory browse (`file_list`): a bounded listing of one
//! directory for the GUI's remote file picker. Split out of
//! daemon_serve.zig.

const std = @import("std");
const c = @import("../c.zig").c;
const wire = @import("wire.zig");
const dmod = @import("daemon.zig");
const testdaemon = @import("testdaemon.zig");
const pathz = @import("../util/pathz.zig");
const Daemon = dmod.Daemon;
const Client = dmod.Client;
const Session = dmod.Session;
const cwdOfPid = dmod.cwdOfPid;

// === Remote directory browse (file_list) ===================
// Lets the GUI offer a "remote file picker" without the user
// typing paths. Read-only; no state kept (a one-shot reply).

/// Cap on entries per listing — bounds the reply size for huge dirs.
const max_list_entries = 4096;

/// One directory entry on the wire (JSON-serialized in file_listing).
pub const ListEntry = struct { name: []const u8, dir: bool, size: u64 };

pub fn listingError(cl: *Client, xfer: u32, path: []const u8, msg: []const u8) void {
    cl.queueJson(.file_listing, .{
        .xfer = xfer,
        .path = path,
        .entries = &[_]ListEntry{},
        .@"error" = msg,
        .truncated = false,
    });
}

test "a listing error is an empty listing on the frame the picker waits for" {
    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const cl = try testdaemon.client(d, 1);
    listingError(cl, 9, "/nope", "no such directory");
    try std.testing.expectEqualStrings(
        \\{"xfer":9,"path":"/nope","entries":[],"error":"no such directory","truncated":false}
    , try testdaemon.answer(cl, .file_listing));
}

test "a directory listing is bounded and answered on the same frame" {
    const t = std.testing;
    const dir = pathz.TempDir.make("browse") orelse return error.SkipZigTest;
    defer dir.remove();
    var path_buf: [96]u8 = undefined;
    const sub = try std.fmt.bufPrintSentinel(&path_buf, "{s}/sub", .{dir.path()}, 0);
    try t.expectEqual(@as(c_int, 0), c.mkdir(sub.ptr, 0o700));
    const file = try std.fmt.bufPrint(&path_buf, "{s}/f.txt", .{dir.path()});
    try @import("../util/atomicwrite.zig").writeFile(file, "abc", 0o600);

    const d = try testdaemon.bare(.worker);
    defer d.deinit();
    const cl = try testdaemon.client(d, 1);
    // Attach-scoped: an absolute path never consults the session's cwd,
    // so a bare Session record is enough here.
    var session: Session = undefined;
    session.exited = false;
    cl.attached = &session;
    defer cl.attached = null;
    var req_buf: [128]u8 = undefined;
    handleFileList(d, cl, try std.fmt.bufPrint(&req_buf, "{{\"xfer\":3,\"path\":\"{s}\"}}", .{dir.path()}));
    const listing = try testdaemon.answer(cl, .file_listing);
    try testdaemon.expectWords("\"xfer\":3,", listing);
    try testdaemon.expectWords("\"error\":\"\"", listing);
    try testdaemon.expectWords("{\"name\":\"sub\",\"dir\":true,", listing);
    try testdaemon.expectWords("{\"name\":\"f.txt\",\"dir\":false,\"size\":3}", listing);
}

pub fn handleFileList(self: *Daemon, cl: *Client, payload: []const u8) void {
    const Req = struct { xfer: u32 = 0, path: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Req, self.allocator, payload, .{ .ignore_unknown_fields = true }) catch {
        cl.queueErr("bad file_list");
        return;
    };
    defer parsed.deinit();
    const xfer = parsed.value.xfer;

    const s = cl.attached orelse {
        listingError(cl, xfer, "", "not attached to a session");
        return;
    };

    // Resolve the directory: empty → cwd, absolute as-is, else
    // relative to cwd.
    var dir_z: [4096]u8 = undefined;
    const req_path = parsed.value.path;
    const dirpath: [:0]const u8 = blk: {
        if (req_path.len == 0 or req_path[0] != '/') {
            var cwd_buf: [4096]u8 = undefined;
            const cwd = cwdOfPid(s.childPid(), &cwd_buf) orelse {
                listingError(cl, xfer, "", "cannot determine session directory");
                return;
            };
            if (req_path.len == 0) {
                break :blk std.fmt.bufPrintSentinel(&dir_z, "{s}", .{cwd}, 0) catch {
                    listingError(cl, xfer, "", "path too long");
                    return;
                };
            }
            break :blk std.fmt.bufPrintSentinel(&dir_z, "{s}/{s}", .{ cwd, req_path }, 0) catch {
                listingError(cl, xfer, "", "path too long");
                return;
            };
        }
        break :blk std.fmt.bufPrintSentinel(&dir_z, "{s}", .{req_path}, 0) catch {
            listingError(cl, xfer, "", "path too long");
            return;
        };
    };

    // Canonicalize for the reported path (collapses .. and symlinks)
    // so the GUI's address bar stays clean.
    var real_buf: [4096]u8 = undefined;
    const resolved: []const u8 = if (c.realpath(dirpath.ptr, &real_buf)) |r|
        std.mem.span(@as([*:0]const u8, @ptrCast(r)))
    else
        dirpath;

    const dir = c.opendir(dirpath.ptr) orelse {
        listingError(cl, xfer, resolved, "cannot open directory");
        return;
    };
    defer _ = c.closedir(dir);

    const Entry = ListEntry;
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    var truncated = false;

    while (c.readdir(dir)) |de| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
        if (name.len == 0) continue;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        // JSON can't carry non-UTF-8; skip such names (very rare).
        if (!std.unicode.utf8ValidateSlice(name)) continue;
        if (entries.items.len >= max_list_entries) {
            truncated = true;
            break;
        }
        // Resolve type/size. d_type is a fast path; fall back to a
        // stat (following symlinks so a link to a dir browses).
        var is_dir = de.*.d_type == c.DT_DIR;
        var size: u64 = 0;
        if (de.*.d_type != c.DT_DIR) {
            var full_z: [4096]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&full_z, "{s}/{s}", .{ dirpath, name }, 0)) |fp| {
                var st: c.struct_stat = undefined;
                if (c.stat(fp.ptr, &st) == 0) {
                    is_dir = (st.st_mode & c.S_IFMT) == c.S_IFDIR;
                    if (!is_dir and st.st_size > 0) size = @intCast(st.st_size);
                }
            } else |_| {}
        }
        const owned = arena.dupe(u8, name) catch continue;
        entries.append(arena, .{ .name = owned, .dir = is_dir, .size = size }) catch break;
    }

    // Directories first, then case-insensitive by name.
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            if (a.dir != b.dir) return a.dir;
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lt);

    cl.queueJson(.file_listing, .{
        .xfer = xfer,
        .path = resolved,
        .entries = entries.items,
        .@"error" = "",
        .truncated = truncated,
    });
}
