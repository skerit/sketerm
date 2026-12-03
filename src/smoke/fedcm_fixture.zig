//! The federated sign-in (FedCM) fixture shared by smoke-web stage fc and
//! smoke-e2e's web sign-in stage: a relying party page whose one button
//! asks for a sign-in, and an identity provider answering the protocol's
//! endpoints. Every title the page sets starts with `fc:` (`ready`,
//! `pending`, `token:<token>`, `err:<name>`), and a script sets `med`
//! to choose the request's mediation.

const std = @import("std");
const tcpserver = @import("tcpserver.zig");

/// A relying party and an identity provider: two loopback origins of one site, the provider with two accounts
/// and a sign-in page that sets its session cookie and the `Set-Login` status.
pub const FedcmFixture = struct {
    rp: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 100 },
    idp: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 100 },
    /// `/accounts` answers 401 whatever the cookie says: the provider no longer knows the user.
    signed_out: std.atomic.Value(bool) = .init(false),
    /// `/login` signs nobody in.
    login_refuses: std.atomic.Value(bool) = .init(false),
    login_hits: std.atomic.Value(u32) = .init(0),
    assert_hits: std.atomic.Value(u32) = .init(0),
    /// What the provider's endpoints were asked without the `webidentity` destination: must stay 0.
    bare_hits: std.atomic.Value(u32) = .init(0),
    page: [1024]u8 = undefined,
    page_len: usize = 0,

    const page_fmt =
        "<!doctype html><html><head><title>fc:ready</title></head><body>" ++
        // Magenta edge to edge, so a rig finds the click target by colour.
        "<button style=\"position:fixed;inset:0;width:100%;height:100%;border:0;background:#f0f\" onclick=\"go('active')\">Sign in</button>" ++
        "<script>var med='optional';function go(mode){{document.title='fc:pending';" ++
        "navigator.credentials.get({{identity:{{providers:[{{configURL:'http://localhost:{d}/config.json',clientId:'rp1'," ++
        "params:{{nonce:'n1'}}}}],mode:mode}},mediation:med}})" ++
        ".then(function(c){{document.title='fc:token:'+c.token;}},function(e){{document.title='fc:err:'+e.name;}});}}" ++
        "</script></body></html>";

    pub fn start(self: *FedcmFixture) bool {
        if (!self.idp.start(self, &onIdp)) return false;
        if (!self.rp.start(self, &onRp)) return false;
        const page = std.fmt.bufPrint(&self.page, page_fmt, .{self.idp.port}) catch return false;
        self.page_len = page.len;
        return true;
    }

    pub fn shutdown(self: *FedcmFixture) void {
        self.rp.deinit();
        self.idp.deinit();
    }

    /// The whole request: a POST's body can arrive in a later segment than its headers.
    fn readAll(afd: c_int, buf: []u8) []const u8 {
        var n: usize = 0;
        while (n < buf.len) {
            const got = tcpserver.readRequest(afd, buf[n..], 2000);
            if (got.len == 0) break;
            n += got.len;
            const head_end = std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") orelse continue;
            var want: usize = 0;
            if (std.ascii.findIgnoreCase(buf[0..head_end], "content-length:")) |at| {
                const rest = std.mem.trim(u8, buf[at + "content-length:".len .. head_end], " ");
                const eol = std.mem.indexOfScalar(u8, rest, '\r') orelse rest.len;
                want = std.fmt.parseInt(usize, rest[0..eol], 10) catch 0;
            }
            if (n >= head_end + 4 + want) break;
        }
        return buf[0..n];
    }

    fn onRp(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *FedcmFixture = @ptrCast(@alignCast(ctx.?));
        var buf: [4096]u8 = undefined;
        _ = readAll(afd, &buf);
        tcpserver.respondOk(afd, "text/html", self.page[0..self.page_len], "");
        return false;
    }

    fn onIdp(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *FedcmFixture = @ptrCast(@alignCast(ctx.?));
        var buf: [8192]u8 = undefined;
        const raw = readAll(afd, &buf);
        var body_buf: [512]u8 = undefined;
        var extra_buf: [192]u8 = undefined;
        const port = self.idp.port;
        const json = "application/json";
        const is = struct {
            fn f(r: []const u8, comptime line: []const u8) bool {
                return std.mem.startsWith(u8, r, line);
            }
        }.f;
        if (is(raw, "GET /login")) {
            _ = self.login_hits.fetchAdd(1, .release);
            if (self.login_refuses.load(.acquire))
                return done(afd, "200 OK", "text/html", "<html><head><title>idp:refused</title></head><body>no</body></html>", "");
            return done(afd, "200 OK", "text/html", "<html><head><title>idp:signed-in</title></head><body>ok</body></html>", "Set-Cookie: sid=1; Path=/; SameSite=None; Secure\r\nSet-Login: logged-in\r\n");
        }
        if (is(raw, "GET /favicon")) return done(afd, "404 Not Found", "text/plain", "", "");
        // Everything else is the protocol's own traffic, which only the engine may send.
        if (std.ascii.findIgnoreCase(raw, "sec-fetch-dest: webidentity") == null) {
            _ = self.bare_hits.fetchAdd(1, .release);
            return done(afd, "403 Forbidden", "text/plain", "", "");
        }
        if (is(raw, "GET /.well-known/web-identity")) {
            const body = std.fmt.bufPrint(&body_buf, "{{\"provider_urls\":[\"http://localhost:{d}/config.json\"],\"accounts_endpoint\":\"http://localhost:{d}/accounts\",\"login_url\":\"http://localhost:{d}/login\"}}", .{ port, port, port }) catch return false;
            return done(afd, "200 OK", json, body, "");
        }
        if (is(raw, "GET /config.json"))
            return done(afd, "200 OK", json, "{\"accounts_endpoint\":\"/accounts\",\"client_metadata_endpoint\":\"/client_metadata\",\"id_assertion_endpoint\":\"/assert\",\"login_url\":\"/login\"}", "");
        if (is(raw, "GET /accounts")) {
            if (self.signed_out.load(.acquire) or std.mem.indexOf(u8, raw, "sid=1") == null)
                return done(afd, "401 Unauthorized", json, "{}", "");
            return done(afd, "200 OK", json, "{\"accounts\":[" ++
                "{\"id\":\"acc-alice\",\"name\":\"Alice Example\",\"email\":\"alice@idp.test\",\"given_name\":\"Alice\"}," ++
                "{\"id\":\"acc-bob\",\"name\":\"Bob Example\",\"email\":\"bob@idp.test\",\"given_name\":\"Bob\"}]}", "");
        }
        const cors = std.fmt.bufPrint(&extra_buf, "Access-Control-Allow-Origin: http://localhost:{d}\r\nAccess-Control-Allow-Credentials: true\r\n", .{self.rp.port}) catch return false;
        if (is(raw, "GET /client_metadata")) {
            const body = std.fmt.bufPrint(&body_buf, "{{\"privacy_policy_url\":\"http://localhost:{d}/pp\",\"terms_of_service_url\":\"http://localhost:{d}/tos\"}}", .{ self.rp.port, self.rp.port }) catch return false;
            return done(afd, "200 OK", json, body, cors);
        }
        if (is(raw, "POST /assert")) {
            _ = self.assert_hits.fetchAdd(1, .release);
            const key = "account_id=";
            const at = std.mem.indexOf(u8, raw, key) orelse return done(afd, "400 Bad Request", json, "{}", cors);
            const rest = raw[at + key.len ..];
            const id = rest[0 .. std.mem.indexOfAny(u8, rest, "&\r\n") orelse rest.len];
            const body = std.fmt.bufPrint(&body_buf, "{{\"token\":\"tok-{s}\"}}", .{id}) catch return false;
            return done(afd, "200 OK", json, body, cors);
        }
        return done(afd, "404 Not Found", "text/plain", "", "");
    }

    fn done(afd: c_int, status: []const u8, ctype: []const u8, body: []const u8, extra: []const u8) bool {
        tcpserver.respond(afd, status, ctype, body, extra);
        return false;
    }
};
