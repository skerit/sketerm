//! A loopback HTTPS server with a throwaway self-signed certificate,
//! for the smoke rigs (smoke-web's certificate stages, smoke-mcp's
//! refused open). Needs `openssl`; when it is missing, `start` answers
//! null and the caller SKIPS rather than fails. Libc only, so both dependency sets can import it.

const std = @import("std");
const c = @import("c.zig").c;
const clock = @import("util/clock.zig");

pub const Server = struct {
    pid: c.pid_t,
    port: u16,

    pub fn stop(self: Server) void {
        _ = c.kill(self.pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(self.pid, &status, 0);
    }
};

/// Run `openssl` to completion with `args` (argv[0] included). True on
/// a clean exit.
fn runOpenssl(args: []const ?[*:0]const u8) bool {
    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        // stdin from /dev/null: an `openssl req` missing a switch
        // PROMPTS, and a prompting child would hang the whole rig.
        const devnull = c.open("/dev/null", c.O_RDWR);
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            _ = c.dup2(devnull, 2);
        }
        var vec: [20:null]?[*:0]const u8 = @splat(null);
        if (args.len >= vec.len) c._exit(127);
        for (args, 0..) |a, i| vec[i] = a;
        _ = c.execvp("openssl", @ptrCast(@constCast(&vec)));
        c._exit(127);
    }
    var status: c_int = 0;
    if (c.waitpid(pid, &status, 0) != pid) return false;
    return status == 0;
}

pub fn writeFile(dir: []const u8, name: []const u8, body: []const u8) bool {
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ dir, name }, 0) catch return false;
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return false;
    defer _ = c.close(fd);
    return c.write(fd, body.ptr, body.len) == @as(isize, @intCast(body.len));
}

/// Mint a self-signed certificate in `dir` and serve `dir`'s files on
/// a loopback port (`openssl s_server -WWW`: a request for `/x.html`
/// answers `dir/x.html`). Write the pages before calling.
pub fn start(dir: []const u8) ?Server {
    var key_buf: [512]u8 = undefined;
    const key = std.fmt.bufPrintSentinel(&key_buf, "{s}/k.pem", .{dir}, 0) catch return null;
    var crt_buf: [512]u8 = undefined;
    const crt = std.fmt.bufPrintSentinel(&crt_buf, "{s}/c.pem", .{dir}, 0) catch return null;
    // `-subj` is not optional: without it `req` prompts for a subject.
    if (!runOpenssl(&[_]?[*:0]const u8{
        "openssl", "req",    "-x509", "-newkey",       "rsa:2048",
        "-keyout", key.ptr,  "-out",  crt.ptr,         "-days",
        "1",       "-nodes", "-subj", "/CN=localhost",
    })) return null;

    // One that another program takes meanwhile ends openssl at once.
    for (0..5) |_| if (serve(dir, key, crt)) |server| return server;
    return null;
}

/// A loopback port nobody listens on right now, by the kernel's choice.
fn freePort() ?u16 {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var addr = loopback(0);
    var len: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
    if (c.bind(fd, @ptrCast(&addr), len) != 0 or c.getsockname(fd, @ptrCast(&addr), &len) != 0) return null;
    return std.mem.bigToNative(u16, addr.sin_port);
}

fn loopback(port: u16) c.struct_sockaddr_in {
    var addr = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_family = c.AF_INET;
    addr.sin_port = std.mem.nativeToBig(u16, port);
    addr.sin_addr.s_addr = std.mem.nativeToBig(u32, 0x7f000001);
    return addr;
}

fn serve(dir: []const u8, key: [:0]const u8, crt: [:0]const u8) ?Server {
    const port = freePort() orelse return null;
    var port_buf: [16]u8 = undefined;
    const port_z = std.fmt.bufPrintSentinel(&port_buf, "{d}", .{port}, 0) catch return null;

    const pid = c.fork();
    if (pid < 0) return null;
    if (pid == 0) {
        const devnull = c.open("/dev/null", c.O_RDWR);
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            _ = c.dup2(devnull, 2);
        }
        // `-WWW` serves files relative to the CWD.
        var dir_z: [512:0]u8 = @splat(0);
        if (dir.len >= dir_z.len) c._exit(127);
        @memcpy(dir_z[0..dir.len], dir);
        if (c.chdir(&dir_z) != 0) c._exit(127);
        var vec: [12:null]?[*:0]const u8 = @splat(null);
        vec[0] = "openssl";
        vec[1] = "s_server";
        vec[2] = "-key";
        vec[3] = key.ptr;
        vec[4] = "-cert";
        vec[5] = crt.ptr;
        vec[6] = "-accept";
        vec[7] = port_z.ptr;
        vec[8] = "-WWW";
        vec[9] = "-quiet";
        _ = c.execvp("openssl", @ptrCast(@constCast(&vec)));
        c._exit(127);
    }
    const deadline = clock.nowMs() + 30_000;
    while (clock.nowMs() < deadline) {
        const up = probePort(port);
        var status: c_int = 0;
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) return null;
        if (up) return .{ .pid = pid, .port = port };
        _ = c.usleep(20_000);
    }
    _ = c.kill(pid, c.SIGKILL);
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    return null;
}

pub fn probePort(port: u16) bool {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    var addr = loopback(port);
    return c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_in)) == 0;
}
