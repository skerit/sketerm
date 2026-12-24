//! Mandatory CEF startup switches and coalesced feature overrides.

const std = @import("std");
const webroute = @import("route.zig");

/// A Chromium switch that carries a list of features, and the one the helper always puts in it.
pub const FeatureSwitch = struct {
    prefix: []const u8,
    own: []const u8,

    /// The feature list `arg` carries when it is this switch.
    pub fn value(self: FeatureSwitch, arg: []const u8) ?[]const u8 {
        return if (std.mem.startsWith(u8, arg, self.prefix)) arg[self.prefix.len..] else null;
    }
};
pub const disable_features: FeatureSwitch = .{ .prefix = "--disable-features=", .own = "ImmersiveReadAnything" };
/// Looking for televisions and speakers to play on: Chromium asks the whole local network by multicast and then talks
/// to what answers, around any proxy, when a page asks whether there are any (`video.remote`, `PresentationRequest`).
pub const local_discovery = "MediaRouter,DialMediaRouteProvider,CastMediaRouteProvider";
/// `<link rel=prerender>` makes Chromium load the link in a hidden page of its own. That page is no view: its
/// requests carry no browser, so a view's policy, filter and request log never see them, and in the default
/// profile not even `intercept.gate` does. Chromium starts it whatever `net.network_prediction_options` says
/// (`NoStatePrefetchManager::IsPredictionEnabled`); held back, it does nothing for the link at all.
/// Prefetching by `<link rel=prefetch>` and speculation rules belongs to the page's view and stays on.
pub const enable_features: FeatureSwitch = .{ .prefix = "--enable-features=", .own = "NoStatePrefetchHoldback" };
const no_first_run = "--no-first-run";
/// Chromium's content-layer FedCM dialog controller, with NO value: it then selects nothing by itself.
pub const fedcm_content_ui = "--use-fake-ui-for-fedcm";

/// Chromium installs every extension listed under /usr/share/chromium/extensions into each new profile, from the
/// web store: KDE's browser integration reads history and downloads and replaces functions in every page. An
/// assistant's browser starts with this switch. Sketerm's own extensions are not Chromium's and keep working.
pub const no_extensions = "--disable-extensions";

/// Chromium 151 keeps the memory its processes share in files under /dev/shm (158 has memfds for it). Docker gives a
/// container 64 MB there; a page of large pictures was measured at 595 MB, and a full /dev/shm kills its renderer.
/// With this switch the files go to the temporary directory instead.
pub const no_dev_shm = "--disable-dev-shm-usage";
const SHM_ENOUGH = 1 << 30;

/// The file system behind a directory, in bytes. A tmpfs without a limit reports a total of 0.
pub const Room = struct { total: u64, free: u64 };

/// Whether shared memory belongs in the temporary directory. Null is a directory no file can be made in.
pub fn shmTooSmall(shm: ?Room, tmp: ?Room) bool {
    const t = tmp orelse return false;
    const s = shm orelse return true;
    return s.total != 0 and s.total < SHM_ENOUGH and t.free > s.free;
}

/// Copy argv while reserving the helper's mandatory startup switches.
pub fn withDefaults(argv: []const [*:0]const u8, features: [2][:0]u8, buf: *[64][*c]u8) [][*c]u8 {
    var n: usize = 0;
    for (argv) |a| {
        const arg = std.mem.span(a);
        if (disable_features.value(arg) != null or enable_features.value(arg) != null or std.mem.eql(u8, arg, no_first_run) or isFedcmUiSwitch(arg)) continue;
        if (n + 4 >= buf.len) break;
        buf[n] = @ptrCast(@constCast(a));
        n += 1;
    }
    for (features) |list| {
        buf[n] = @ptrCast(list.ptr);
        n += 1;
    }
    // AIDEV-NOTE: CEF's first-run UI can block cef_initialize forever on a
    // fresh cache, before our control socket exists. Sketerm owns the UI;
    // Chromium must never start its onboarding, even on a Wayland helper.
    buf[n] = @ptrCast(@constCast(no_first_run));
    // AIDEV-NOTE: an Alloy windowless view has no Chrome window, and Chrome's
    // own FedCM account chooser dereferences that null window (SIGSEGV in
    // IdentityDialogController::ShowLoadingDialog, CEF 158). This switch
    // selects the content-layer controller instead, which shows nothing and
    // waits for cefhost/fedcm.zig to answer over the view's DevTools session.
    buf[n + 1] = @ptrCast(@constCast(fedcm_content_ui));
    return buf[0 .. n + 2];
}

/// The helper's own switches that decide where it connects, how it is confined or what its pages are told.
const guarded_switches = [_]struct { name: []const u8, takes_value: bool }{
    .{ .name = "--proxy", .takes_value = true },
    .{ .name = "--proxy-decides-addresses", .takes_value = false },
    .{ .name = "--public-only", .takes_value = false },
    .{ .name = "--languages", .takes_value = true },
    .{ .name = "--timezone", .takes_value = true },
    .{ .name = "--untrusted", .takes_value = false },
    .{ .name = "--untrusted-root", .takes_value = true },
    .{ .name = "--untrusted-lifetime-fd", .takes_value = true },
};

/// The first guarded switch spelled so that the parser, which matches whole arguments and reads a value from the
/// NEXT one, would pass over it: `--proxy=URL`, or `--proxy` with nothing after it. The helper would then browse
/// direct, or unconfined, although it was told not to. Only the name is returned: a proxy url can hold a password.
pub fn misusedSwitch(argv: []const [*:0]const u8) ?[]const u8 {
    for (argv, 1..) |a, next| {
        const arg = std.mem.span(a);
        for (guarded_switches) |s| {
            if (!std.mem.startsWith(u8, arg, s.name)) continue;
            const rest = arg[s.name.len..];
            if (rest.len == 0 and s.takes_value and next == argv.len) return s.name;
            if (rest.len != 0 and rest[0] == '=') return s.name;
        }
    }
    return null;
}

/// Every host goes through the route's proxy, loopback included, which Chromium otherwise leaves out.
pub const route_bypass_list = "<-loopback>";
/// WebRTC gathers no host or STUN candidate and uses UDP only through a proxy that carries it (SOCKS5 here
/// does not), so a page cannot learn this machine's addresses through ICE.
pub const route_webrtc_policy = "disable_non_proxied_udp";
const proxy_server_prefix = "--proxy-server=";

/// Storage for one routed launch; it must outlive CEF, which reads argv in place.
pub const RouteBuf = [proxy_server_prefix.len + webroute.MAX_PROXY_URL + 1]u8;

/// Append the switches that put a helper on the route `proxy` (Chromium's spelling) to `buf[0..n]`.
///
/// Chromium fills the proxy settings of the BROWSER (its own requests) and of every profile, saved ones that
/// open later included, from its command line (`ChromeCommandLinePrefStore`), so nothing in the process has
/// ever been without the route. They go last: Chromium keeps the last spelling of a repeated switch. What the
/// engine made of them is read back at `Host.install`.
pub fn appendRoute(buf: *[64][*c]u8, n: usize, proxy: []const u8, storage: *RouteBuf) error{NoSpace}![][*c]u8 {
    const server = std.fmt.bufPrintSentinel(storage, proxy_server_prefix ++ "{s}", .{proxy}, 0) catch return error.NoSpace;
    const switches = [_][*:0]const u8{
        server.ptr,
        "--proxy-bypass-list=" ++ route_bypass_list,
        "--webrtc-ip-handling-policy=" ++ route_webrtc_policy,
    };
    if (n + switches.len > buf.len) return error.NoSpace;
    for (switches, buf[n..][0..switches.len]) |value, *slot| slot.* = @ptrCast(@constCast(value));
    return buf[0 .. n + switches.len];
}

/// Whether `arg` is the FedCM controller switch in any spelling; an inherited one is dropped because a VALUE
/// (`=account-id`) makes Chromium sign that account in with no question asked.
pub fn isFedcmUiSwitch(arg: []const u8) bool {
    if (!std.mem.startsWith(u8, arg, fedcm_content_ui)) return false;
    return arg.len == fedcm_content_ui.len or arg[fedcm_content_ui.len] == '=';
}

/// Merges every inherited value of one feature switch, because Chromium's parser keeps only the last.
pub const Builder = struct {
    out: []u8,
    len: usize,
    which: FeatureSwitch,
    have_own: bool = false,

    pub const Error = error{NoSpace};

    /// Starts one merged switch in caller-owned storage.
    pub fn init(out: []u8, which: FeatureSwitch) Error!Builder {
        if (out.len <= which.prefix.len) return error.NoSpace;
        @memcpy(out[0..which.prefix.len], which.prefix);
        return .{ .out = out, .len = which.prefix.len, .which = which };
    }

    /// Adds a comma-separated feature list without changing feature order.
    pub fn add(self: *Builder, value: []const u8) Error!void {
        var it = std.mem.splitScalar(u8, value, ',');
        while (it.next()) |feature| {
            if (feature.len == 0) continue;
            if (std.mem.eql(u8, feature, self.which.own)) self.have_own = true;
            const separator: usize = @intFromBool(self.len != self.which.prefix.len);
            if (feature.len > self.out.len -| self.len -| separator -| 1) return error.NoSpace;
            if (separator != 0) {
                self.out[self.len] = ',';
                self.len += 1;
            }
            @memcpy(self.out[self.len..][0..feature.len], feature);
            self.len += feature.len;
        }
    }

    /// Appends the helper's own feature when absent and terminates the switch.
    pub fn finish(self: *Builder) Error![:0]u8 {
        if (!self.have_own) try self.add(self.which.own);
        if (self.len >= self.out.len) return error.NoSpace;
        self.out[self.len] = 0;
        return self.out[0..self.len :0];
    }
};

test "CEF disable-features builder adds the Read Anything workaround" {
    var buf: [128]u8 = undefined;
    var builder = try Builder.init(&buf, disable_features);
    try std.testing.expectEqualStrings(
        "--disable-features=ImmersiveReadAnything",
        try builder.finish(),
    );
}

test "CEF disable-features builder preserves and coalesces existing values" {
    var buf: [256]u8 = undefined;
    var builder = try Builder.init(&buf, disable_features);
    try builder.add("BackForwardCache,Translate");
    try builder.add("OptimizationHints");
    try std.testing.expectEqualStrings(
        "--disable-features=BackForwardCache,Translate,OptimizationHints,ImmersiveReadAnything",
        try builder.finish(),
    );
}

test "CEF disable-features builder does not duplicate the workaround" {
    var buf: [256]u8 = undefined;
    var builder = try Builder.init(&buf, disable_features);
    try builder.add("BackForwardCache,ImmersiveReadAnything");
    try builder.add("");
    try std.testing.expectEqualStrings(
        "--disable-features=BackForwardCache,ImmersiveReadAnything",
        try builder.finish(),
    );
    try std.testing.expectEqualStrings(
        "BackForwardCache,ImmersiveReadAnything",
        disable_features.value("--disable-features=BackForwardCache,ImmersiveReadAnything").?,
    );
    try std.testing.expect(disable_features.value("--enable-features=BackForwardCache") == null);
}

test "a hidden prerender page is held back beside whatever a child process inherits" {
    // Chromium hands its children the features in force as this same switch.
    for ([_][]const u8{ "--enable-features=PdfOopif<Trial", "--enable-features=PdfOopif<Trial,NoStatePrefetchHoldback" }) |inherited| {
        var buf: [256]u8 = undefined;
        var builder = try Builder.init(&buf, enable_features);
        try builder.add(enable_features.value(inherited).?);
        try std.testing.expectEqualStrings("--enable-features=PdfOopif<Trial,NoStatePrefetchHoldback", try builder.finish());
    }
}

test "CEF disable-features builder reports insufficient storage" {
    var buf: [32]u8 = undefined;
    var builder = try Builder.init(&buf, disable_features);
    try std.testing.expectError(error.NoSpace, builder.finish());
}

/// Both feature switches as a launch without any inherits them.
fn testFeatures(storage: *[2][128]u8) ![2][:0]u8 {
    var out: [2][:0]u8 = undefined;
    for (&out, storage, [_]FeatureSwitch{ disable_features, enable_features }) |*list, *buf, which| {
        var builder = try Builder.init(buf, which);
        list.* = try builder.finish();
    }
    return out;
}

test "CEF startup defaults survive fresh, inherited and full argument lists" {
    const t = std.testing;
    var storage: [2][128]u8 = undefined;
    const features = try testFeatures(&storage);
    var buf: [64][*c]u8 = undefined;

    const fresh = withDefaults(&.{ "helper", "--socket", "/tmp/browser.sock" }, features, &buf);
    try t.expectEqual(@as(usize, 7), fresh.len);
    try t.expectEqualStrings("helper", std.mem.span(fresh[0]));
    try t.expectEqualStrings("/tmp/browser.sock", std.mem.span(fresh[2]));
    try t.expectEqualStrings(features[0], std.mem.span(fresh[3]));
    try t.expectEqualStrings(features[1], std.mem.span(fresh[4]));
    try t.expectEqualStrings(no_first_run, std.mem.span(fresh[5]));
    try t.expectEqualStrings(fedcm_content_ui, std.mem.span(fresh[6]));

    const inherited = withDefaults(&.{ "helper", no_first_run, "--type=renderer", features[0].ptr, features[1].ptr, fedcm_content_ui }, features, &buf);
    try t.expectEqual(@as(usize, 6), inherited.len);
    try t.expectEqualStrings("--type=renderer", std.mem.span(inherited[1]));
    try t.expectEqualStrings(features[0], std.mem.span(inherited[2]));
    try t.expectEqualStrings(features[1], std.mem.span(inherited[3]));
    try t.expectEqualStrings(no_first_run, std.mem.span(inherited[4]));
    try t.expectEqualStrings(fedcm_content_ui, std.mem.span(inherited[5]));

    const many: [80][*:0]const u8 = @splat("--extra");
    const full = withDefaults(&many, features, &buf);
    try t.expectEqual(buf.len, full.len);
    try t.expectEqualStrings(features[0], std.mem.span(full[full.len - 4]));
    try t.expectEqualStrings(features[1], std.mem.span(full[full.len - 3]));
    try t.expectEqualStrings(no_first_run, std.mem.span(full[full.len - 2]));
    try t.expectEqualStrings(fedcm_content_ui, std.mem.span(full[full.len - 1]));
}

test "a switch that decides egress or confinement is never passed over in silence" {
    const t = std.testing;
    for ([_][]const [*:0]const u8{
        &.{"helper"},
        &.{ "helper", "--socket", "/tmp/s", "--proxy", "socks5://127.0.0.1:9050", "--proxy-decides-addresses" },
        &.{ "helper", "--untrusted", "--untrusted-root", "/run/u", "--untrusted-lifetime-fd", "7" },
        &.{ "helper", "--type=renderer", "--proxy-server=http://127.0.0.1:1" }, // Chromium's own
    }) |argv| try t.expectEqual(@as(?[]const u8, null), misusedSwitch(argv));
    for (guarded_switches) |s| {
        var buf: [64]u8 = undefined;
        const joined = try std.fmt.bufPrintSentinel(&buf, "{s}=x", .{s.name}, 0);
        try t.expectEqualStrings(s.name, misusedSwitch(&.{ "helper", joined, "--linger-ms", "5" }).?);
        const bare = try std.fmt.bufPrintSentinel(&buf, "{s}", .{s.name}, 0);
        const last = misusedSwitch(&.{ "helper", "--linger-ms", "5", bare });
        if (s.takes_value) try t.expectEqualStrings(s.name, last.?) else try t.expect(last == null);
    }
}

test "a route's switches come last and never fit halfway" {
    const t = std.testing;
    var buf: [64][*c]u8 = undefined;
    var storage: RouteBuf = undefined;
    buf[0] = @ptrCast(@constCast("--proxy-server=http://inherited:1"));
    const out = try appendRoute(&buf, 1, "socks5://127.0.0.1:9050", &storage);
    try t.expectEqual(@as(usize, 4), out.len);
    try t.expectEqualStrings("--proxy-server=socks5://127.0.0.1:9050", std.mem.span(out[1]));
    try t.expectEqualStrings("--proxy-bypass-list=<-loopback>", std.mem.span(out[2]));
    try t.expectEqualStrings("--webrtc-ip-handling-policy=disable_non_proxied_udp", std.mem.span(out[3]));

    try t.expectEqual(buf.len, (try appendRoute(&buf, buf.len - 3, "http://127.0.0.1:1", &storage)).len);
    try t.expectError(error.NoSpace, appendRoute(&buf, buf.len - 2, "http://127.0.0.1:1", &storage));
    const long: [webroute.MAX_PROXY_URL + 1]u8 = @splat('a');
    try t.expectEqualStrings(long[1..], std.mem.span((try appendRoute(&buf, 0, long[1..], &storage))[0])["--proxy-server=".len..]);
    try t.expectError(error.NoSpace, appendRoute(&buf, 0, &long, &storage));
}

test "shared memory leaves a small /dev/shm for a temporary directory with more room" {
    const t = std.testing;
    const mb = 1 << 20;
    const disk: Room = .{ .total = 100_000 * mb, .free = 40_000 * mb };
    const docker: Room = .{ .total = 64 * mb, .free = 64 * mb };
    try t.expect(shmTooSmall(docker, disk));
    try t.expect(shmTooSmall(null, disk)); // no /dev/shm, or not ours to write
    try t.expect(!shmTooSmall(.{ .total = 1024 * mb, .free = 1024 * mb }, disk)); // docker run --shm-size=1g
    try t.expect(!shmTooSmall(.{ .total = 0, .free = 0 }, disk)); // no limit
    try t.expect(!shmTooSmall(docker, .{ .total = 32 * mb, .free = 32 * mb }));
    try t.expect(!shmTooSmall(docker, null));
    try t.expect(!shmTooSmall(null, null));
}

test "an inherited FedCM controller switch can never carry an account to sign in" {
    const t = std.testing;
    var storage: [2][128]u8 = undefined;
    const features = try testFeatures(&storage);
    var buf: [64][*c]u8 = undefined;
    const out = withDefaults(&.{ "helper", "--use-fake-ui-for-fedcm=acc-1", "--use-fake-ui-for-fedcm-other" }, features, &buf);
    try t.expectEqual(@as(usize, 6), out.len);
    try t.expectEqualStrings("--use-fake-ui-for-fedcm-other", std.mem.span(out[1]));
    try t.expectEqualStrings(fedcm_content_ui, std.mem.span(out[5]));
    try t.expect(isFedcmUiSwitch("--use-fake-ui-for-fedcm"));
    try t.expect(isFedcmUiSwitch("--use-fake-ui-for-fedcm=x"));
    try t.expect(!isFedcmUiSwitch("--use-fake-ui-for-fedcm-other"));
}
