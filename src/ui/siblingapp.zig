//! Cross-identity handoff: launch one of sketerm's application
//! identities as its own process.
//!
//! Spawning the sibling BINARY (falling back to `<exe> <subcommand>`
//! when the alias is not installed next to us) is deliberate and not
//! replaceable by IPC: each identity is a separate GApplication, so there
//! is no running instance of the target to talk to, and argv[0] is what
//! gives the new window its own app id, taskbar group and icon.
//!
//! This is also the one way out for a file name that goes to another of our
//! own programs: a window holds names as text (`util/rawname.zig`), an
//! argument holds the bytes of the file, and the other end turns them into
//! text again (`filebrowser/entry.zig`).

const std = @import("std");
const c = @import("../c.zig").c;
const platform = @import("../util/platform.zig");
const paths = @import("../filebrowser/paths.zig");
const rawname = @import("../util/rawname.zig");

pub const Identity = enum {
    terminal,
    files,
    editor,
    viewer,

    fn binary(self: Identity) []const u8 {
        return switch (self) {
            .terminal => "sketerm",
            .files => "sketerm-files",
            .editor => "sketerm-editor",
            .viewer => "sketerm-viewer",
        };
    }

    /// What tells `sketerm` to be this one.
    fn subcommand(self: Identity) ?[:0]const u8 {
        return switch (self) {
            .terminal => null,
            .files => "files",
            .editor => "edit",
            .viewer => "view",
        };
    }
};

/// Resolve `<dir-of-our-exe>/<name>`, or null when it is not there
/// (running from a build tree that only installed `sketerm`).
fn siblingBinary(name: []const u8, exe: [:0]const u8, buf: *[4096:0]u8) ?[:0]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, exe, '/') orelse return null;
    const candidate = std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ exe[0..slash], name }, 0) catch return null;
    return if (c.access(candidate.ptr, c.X_OK) == 0) candidate else null;
}

fn argvOf(arena: std.mem.Allocator, exe: [:0]const u8, sibling: ?[:0]const u8, which: Identity, args: []const []const u8) ![:null]?[*:0]u8 {
    var argv: std.ArrayList(?[*:0]u8) = .empty;
    try argv.append(arena, @constCast((sibling orelse exe).ptr));
    if (sibling == null) if (which.subcommand()) |word| try argv.append(arena, @constCast(word.ptr));
    for (args) |arg| try argv.append(arena, (try rawname.toBytesZ(arena, arg)).ptr);
    return argv.toOwnedSliceSentinel(arena, null);
}

/// Leave to come to the front, for the program about to be started: a second
/// start hands it on to the one that runs, which without it only blinks in the
/// task bar. The compositor gives it for a click of ours that is just over, so
/// ask before anything is waited for. Null where there is no such thing; else
/// `g_free` it.
pub fn activationToken() ?[*:0]u8 {
    const display = c.gdk_display_get_default() orelse return null;
    const context = c.gdk_display_get_app_launch_context(display) orelse return null;
    defer c.g_object_unref(context);
    return c.g_app_launch_context_get_startup_notify_id(@ptrCast(@alignCast(context)), null, null);
}

pub const How = struct {
    /// A variable the program gets besides ours.
    env: ?struct { name: [*:0]const u8, value: [*:0]const u8 } = null,
    /// An `activationToken` asked for earlier; null asks for one now.
    token: ?[*:0]const u8 = null,
};

/// Start `which` with `args`; a file name in them is in the text form.
/// @return false when the spawn itself failed.
pub fn start(which: Identity, args: []const []const u8, how: How) bool {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena_state.deinit();
    var exe_buf: [4096:0]u8 = undefined;
    const exe = platform.exePathZ(&exe_buf) orelse return false;
    var sibling_buf: [4096:0]u8 = undefined;
    const argv = argvOf(arena_state.allocator(), exe, siblingBinary(which.binary(), exe, &sibling_buf), which, args) catch return false;
    const asked = if (how.token == null) activationToken() else null;
    defer if (asked) |token| c.g_free(token);
    var envp = c.g_get_environ();
    defer c.g_strfreev(envp);
    if (how.token orelse asked) |token| envp = c.g_environ_setenv(envp, "XDG_ACTIVATION_TOKEN", token, 1);
    if (how.env) |extra| envp = c.g_environ_setenv(envp, extra.name, extra.value, 1);
    var gerr: [*c]c.GError = null;
    if (c.g_spawn_async(null, @ptrCast(argv.ptr), envp, @intCast(c.G_SPAWN_DEFAULT), null, null, null, &gerr) == 0) {
        if (gerr != null) c.g_error_free(gerr);
        return false;
    }
    return true;
}

pub const EditorOpen = struct {
    /// Insist on a window of its own. Without it the running Sketerm
    /// Editor instance adds the document as a tab of its window.
    new_window: bool = false,
};

/// Open `spec` in the Sketerm Editor application, optionally with the
/// caret at 1-based `line`: a tab of the running instance's window,
/// or a fresh window when there is none or `opts.new_window` asks.
pub fn openInEditor(spec: []const u8, line: ?usize, opts: EditorOpen) bool {
    var line_buf: [32]u8 = undefined;
    var args: [3][]const u8 = undefined;
    var n: usize = 0;
    if (opts.new_window) {
        args[n] = "--new-window";
        n += 1;
    }
    if (line) |l| {
        args[n] = std.fmt.bufPrint(&line_buf, "--line={d}", .{l}) catch return false;
        n += 1;
    }
    args[n] = spec;
    n += 1;
    return start(.editor, args[0..n], .{});
}

/// Show `spec` (a file) selected in its folder in Sketerm Files: a tab of the
/// window that is open, else a window.
pub fn showInFiles(spec: []const u8) bool {
    const loc = paths.parseSpec(spec);
    if (loc.path.len >= 3800) return false;
    const parent = std.fs.path.dirname(loc.path) orelse "/";
    var parent_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const parent_spec = paths.formatSpec(&parent_buf, loc.host, parent);
    var select_buf: [paths.SPEC_BUF_LEN]u8 = undefined;
    const select = std.fmt.bufPrint(&select_buf, "--select={s}", .{spec}) catch return false;
    return start(.files, &.{ parent_spec, select }, .{});
}

test "a name leaves as the bytes of the file and is the same text at the other end" {
    const t = std.testing;
    const entry = @import("../filebrowser/entry.zig");
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The last is a name that holds the characters of a marked one.
    for ([_][]const u8{ "/tmp/caf\xe9.txt", "/tmp/plain \u{e9}.txt", "/tmp/caf\u{FFFD}\u{E0169}.txt" }) |name| {
        const spec = try paths.formatSpecAlloc(arena, null, try rawname.toText(arena, name));
        const argv = try argvOf(arena, "/opt/x/sketerm-files", null, .editor, &.{ "--line=3", spec });
        try t.expectEqual(4, argv.len);
        try t.expectEqualStrings("edit", std.mem.span(argv[1].?));
        const arg = std.mem.span(argv[3].?);
        try t.expectEqualStrings(name, arg["local:".len..]);
        try t.expectEqualStrings(spec, try entry.resolveArgAlloc(arena, arg, null));
    }
    const own = try argvOf(arena, "/opt/x/sketerm-files", "/opt/x/sketerm", .terminal, &.{"play"});
    try t.expectEqual(2, own.len);
    try t.expectEqualStrings("/opt/x/sketerm", std.mem.span(own[0].?));
}
