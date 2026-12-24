//! Pages whose document may run no scripts, for the browser rigs: one with
//! the header a site of saved copies sends, and the ordinary ones around it.

const std = @import("std");
const tcpserver = @import("tcpserver.zig");

/// The whole header, with the page's own address in it: a sandbox that lets
/// popups out and scripts nowhere.
const COPY_CSP = "Content-Security-Policy: default-src 'none'; style-src http://{0s} 'unsafe-inline'; img-src http://{0s} data:; " ++
    "font-src http://{0s} data:; media-src http://{0s} data:; script-src 'none'; connect-src 'none'; frame-src 'none'; " ++
    "object-src 'none'; form-action 'none'; base-uri 'none'; sandbox allow-popups allow-popups-to-escape-sandbox\r\n";

const Page = struct { path: []const u8, extra: []const u8 = "", body: []const u8 };

const pages = [_]Page{
    .{ .path = "/plain", .body = "<!doctype html><title>Plain</title><h1>Plain heading</h1><button>Press</button>" },
    // The page's own scripts are off here, ours are not.
    .{
        .path = "/csp",
        .extra = "Content-Security-Policy: script-src 'none'\r\n",
        .body = "<!doctype html><title>Csp</title><h1>Csp heading</h1><script>document.title='ran'</script>",
    },
    .{
        .path = "/allowed",
        .extra = "Content-Security-Policy: sandbox allow-scripts\r\n",
        .body = "<!doctype html><title>Allowed</title><h1>Allowed heading</h1>",
    },
    // The page around such documents is an ordinary one.
    .{
        .path = "/framed",
        .body = "<!doctype html><title>Framed</title><h1>Framed heading</h1><iframe sandbox src=\"/plain\"></iframe>" ++
            "<iframe src=\"/copy\"></iframe><iframe sandbox srcdoc=\"<p>inner\"></iframe>",
    },
};

const COPY_BODY = "<!doctype html><title>Copy</title><style>html{background:#00f}</style><h1>Copied heading</h1><p>copied text <a href=\"/plain\">Copied link</a></p>";

pub const Server = struct {
    lis: tcpserver.Listener = .{ .backlog = 32, .poll_ms = 100 },

    pub fn start(self: *Server) bool {
        return self.lis.start(self, &onConn);
    }

    pub fn deinit(self: *Server) void {
        self.lis.deinit();
    }

    /// Borrows `buf`.
    pub fn url(self: *const Server, buf: []u8, path: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}{s}", .{ self.lis.port, path }) catch unreachable;
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *Server = @ptrCast(@alignCast(ctx.?));
        var buf: [4096]u8 = undefined;
        const raw = tcpserver.readRequest(afd, &buf, 3000);
        const from = (std.mem.indexOfScalar(u8, raw, ' ') orelse return false) + 1;
        const to = std.mem.indexOfScalarPos(u8, raw, from, ' ') orelse return false;
        const path = raw[from..to];
        if (std.mem.eql(u8, path, "/copy")) {
            var host_buf: [32]u8 = undefined;
            const host = std.fmt.bufPrint(&host_buf, "127.0.0.1:{d}", .{self.lis.port}) catch return false;
            var csp: [640]u8 = undefined;
            tcpserver.respondOk(afd, "text/html", COPY_BODY, std.fmt.bufPrint(&csp, COPY_CSP, .{host}) catch return false);
            return false;
        }
        for (pages) |p| if (std.mem.eql(u8, path, p.path)) {
            tcpserver.respondOk(afd, "text/html", p.body, p.extra);
            return false;
        };
        tcpserver.respond(afd, "404 Not Found", "text/plain", "?", "");
        return false;
    }
};
