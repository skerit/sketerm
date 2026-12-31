//! A site that watches whether somebody looks at its page, for smoke-mcp's
//! WEBUNSEEN part: it wraps the functions a script in the page would call and
//! keeps their names in `calls`. A frame of another site stands in a closed
//! shadow root, as a robot check's tick box does, and says how it was clicked.

const std = @import("std");
const tcpserver = @import("tcpserver.zig");

/// Where the page puts the frame.
pub const BOX = [4]i64{ 120, 300, 300, 65 };
/// The value of the cookie no script can read.
pub const SECRET = "s3cr3t-of-this-site";

const PAGE = std.fmt.comptimePrint(
    \\<!doctype html><html lang="en"><title>unseen</title><body style="margin:0"><h1>A page</h1><button>Go</button>
    \\<div id="host" style="position:absolute;left:{d}px;top:{d}px"></div><script>
    \\var calls = '', watching = false;
    \\const box = document.createElement('iframe');
    \\box.src = location.origin.replace('127.0.0.1', 'localhost') + '/box';
    \\box.title = 'Tick box';
    \\box.style.cssText = 'width:{d}px;height:{d}px;border:0';
    \\document.getElementById('host').attachShadow({{ mode: 'closed' }}).appendChild(box);
    \\addEventListener('message', e => {{ document.title = 'box ' + e.data; }});
    \\const watch = (owner, name, label) => {{
    \\  const d = Object.getOwnPropertyDescriptor(owner, name), part = d.value ? 'value' : 'get', real = d[part];
    \\  d[part] = function (...a) {{ if (watching) calls += label + ' '; return Reflect.apply(real, this, a); }};
    \\  Object.defineProperty(owner, name, d);
    \\}};
    \\for (const n of ['eval', 'setTimeout', 'clearTimeout', 'getComputedStyle']) watch(window, n, n);
    \\watch(Promise.prototype, 'then', 'then'); watch(JSON, 'stringify', 'stringify'); watch(Math, 'min', 'min');
    \\watch(Object, 'keys', 'keys'); watch(Array.prototype, 'push', 'push'); watch(String.prototype, 'charCodeAt', 'charCodeAt');
    \\watch(Element.prototype, 'getAttribute', 'getAttribute'); watch(Element.prototype, 'getBoundingClientRect', 'getBoundingClientRect');
    \\watch(Document.prototype, 'querySelectorAll', 'querySelectorAll'); watch(Node.prototype, 'childNodes', 'childNodes');
    \\watching = true;
    \\</script></body></html>
, .{ BOX[0], BOX[1], BOX[2], BOX[3] });

const FRAME =
    \\<!doctype html><title>box</title><body style="margin:0;background:#eee"><script>
    \\let moves = 0, down = 0;
    \\addEventListener('pointermove', () => { moves++; });
    \\addEventListener('pointerdown', e => { down = e.timeStamp; });
    \\addEventListener('click', e => parent.postMessage([e.isTrusted ? 'trusted' : 'scripted', moves > 2 ? 'moved' : 'jumped',
    \\  e.timeStamp - down >= 20 ? 'held' : 'tapped', e.clientX >= 0 && e.clientX < 40 && e.clientY >= 0 && e.clientY < 65 ? 'inside' : 'beside'].join(' '), '*'));
    \\</script></body>
;

pub const Server = struct {
    lis: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 100 },

    pub fn start(self: *Server) bool {
        return self.lis.start(self, &onConn);
    }

    pub fn deinit(self: *Server) void {
        self.lis.deinit();
    }

    fn onConn(_: ?*anyopaque, afd: c_int) bool {
        var buf: [16384]u8 = undefined;
        var parts = std.mem.splitScalar(u8, tcpserver.readRequest(afd, &buf, 5_000), ' ');
        _ = parts.next();
        const path = parts.next() orelse return false;
        if (std.mem.eql(u8, path, "/"))
            tcpserver.respondOk(afd, "text/html; charset=utf-8", PAGE, "Set-Cookie: seen=yes; Path=/; SameSite=Lax\r\n" ++
                "Set-Cookie: clearance=" ++ SECRET ++ "; Path=/; Max-Age=3600; HttpOnly; Secure; SameSite=None; Partitioned\r\n")
        else if (std.mem.eql(u8, path, "/box"))
            tcpserver.respondOk(afd, "text/html; charset=utf-8", FRAME, "")
        else
            tcpserver.respond(afd, "404 Not Found", "text/plain", "", "");
        return false;
    }
};
