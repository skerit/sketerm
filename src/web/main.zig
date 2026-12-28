// sketerm-webengine — the CEF browser helper process.
//
// Hosts windowless (OSR) browsers and speaks the v1 wire protocol from
// protocol.zig over a unix socket. It is the ONLY binary that links
// CEF: the GUI and the daemon never see a CEF type, which is what keeps
// an engine swap to a new helper rather than a rewrite. It is a
// SEPARATE PROCESS for crash isolation — an engine crash must not take
// down the terminal and every shell in it. (Not for GTK reasons:
// libcef links no GTK, in either the upstream or the distro build.)
//
// Startup order matters and is not negotiable:
//   1. re-exec with LD_PRELOAD=libcef.so (LINUX only; see below),
//   2. cef_api_hash — the FIRST libcef call of any process,
//   3. cef_execute_process — returns for CEF's own subprocesses,
//   4. cef_initialize, then the socket loop.
//
// macOS differs in two ways, both in build.zig and documented there:
// the framework is linked directly (dyld binds it through the
// framework's own @executable_path/../Frameworks install name, so
// step 1 has nothing to fix), and there is no ozone platform — the
// engine renders through its own windowing layer and only the
// SOFTWARE paint path is wired up (see buildCefArgv).

const std = @import("std");
const builtin = @import("builtin");
const c = @import("cbindings");
const build_options = @import("build_options");
const cefargs = @import("cefargs.zig");
const cefhost = @import("cefhost.zig");
const ozone = @import("ozone.zig");
const server = @import("server.zig");
const pathz = @import("../util/pathz.zig");
const unsetEnv = @import("../util/env.zig").unset;
const untrusted = @import("cefhost/untrusted.zig");
const cef = @import("cef");
const untrusted_env = @import("untrusted_env.zig");
const webroute = @import("route.zig");
const publicproxy = @import("publicproxy.zig");
const pagelocale = @import("pagelocale.zig");

const USAGE =
    \\sketerm-web --socket PATH [--cache-dir PATH] [--proxy URL [--proxy-decides-addresses]]
    \\           [--public-only]  (reach public addresses only; --proxy must then
    \\            be a socks5 url that refuses the others)
    \\           [--languages TAG,TAG...] [--timezone NAME]  (what the pages, their
    \\            workers and the Accept-Language header say; Linux)
    \\           [--linger-ms N]
    \\           [--stream-dir PATH]  (pushed-stream sockets; default: beside
    \\            --socket, or a private dir under $XDG_RUNTIME_DIR)
    \\           [--dark]  (pages see a dark desktop)
    \\           (--socket-fd N and --frames-inline are the daemon's
    \\            remote-helper launch shape)
    \\
    \\Browser helper for sketerm. Listens on PATH, serves any number of
    \\clients, and exits when the last one disconnects — or, with
    \\--linger-ms N, keeps listening that long for the next client
    \\first (the broker-owned lifecycle).
    \\
;

/// `SKETERM_WEB_STDERR=/abs/path` appends this helper's stderr, and so its engine subprocesses' and CEF's, to that
/// file instead of the launcher's pipe; the owner's `web_diagnostic` excerpt is then empty. Ignored when untrusted.
fn redirectStderr() void {
    const where = std.mem.span(c.getenv("SKETERM_WEB_STDERR") orelse return);
    if (where.len == 0 or where[0] != '/') return;
    const fd = c.open(where.ptr, c.O_WRONLY | c.O_APPEND | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return;
    // dup2 clears close-on-exec on the duplicate, so every re-exec and subprocess inherits it.
    _ = c.dup2(fd, 2);
    _ = c.close(fd);
}

/// Marks a process that already re-exec'd; CEF's own subprocesses
/// inherit it through the environment and so never re-exec themselves.
const PRELOAD_GUARD = "SKETERM_WEB_PRELOADED";

pub fn main(init: std.process.Init.Minimal) u8 {
    // Before CEF/Chromium run: they remove variables on their own, past env.unset.
    @import("../util/env.zig").detachEnviron();
    const argv = init.args.vector;
    if (cefargs.misusedSwitch(argv)) |name| {
        std.debug.print("sketerm-web: {s} is misspelt: a value is the next argument, never `=value`, and a flag takes none\n", .{name});
        return 2;
    }
    var restricted = c.getenv("SKETERM_WEB_UNTRUSTED") != null;
    var subprocess = false;
    var private_root: ?[*:0]const u8 = null;
    var lifetime_fd: c_int = -1;
    for (argv, 0..) |arg, index| {
        const text = std.mem.span(arg);
        if (std.mem.eql(u8, text, "--untrusted")) restricted = true;
        if (std.mem.startsWith(u8, text, "--type=")) subprocess = true;
        if (std.mem.eql(u8, text, "--untrusted-root") and index + 1 < argv.len) private_root = argv[index + 1];
        if (std.mem.eql(u8, text, "--untrusted-lifetime-fd") and index + 1 < argv.len)
            lifetime_fd = std.fmt.parseInt(c_int, std.mem.span(argv[index + 1]), 10) catch return 2;
    }
    untrusted.enabled = restricted;
    if (restricted) {
        if (cef.sk_web_untrusted_core_limit() == 0 or c.setenv("SKETERM_WEB_UNTRUSTED", "1", 1) != 0) return 1;
        // The launcher already filtered envp; a direct launch gets the same list.
        if (!scrubUntrustedEnv()) return 1;
        // Only the original, pre-CEF process owns cleanup; the browser's
        // preload re-exec and CEF subprocesses must never fork another owner.
        if (!subprocess and c.getenv("SKETERM_WEB_SUPERVISED") == null) {
            const root = private_root orelse return 2;
            if (cef.sk_web_supervise(root, lifetime_fd) == 0) {
                std.debug.print("sketerm-web: untrusted lifecycle supervisor refused\n", .{});
                return 1;
            }
        }
    }
    if (!restricted and !subprocess and c.getenv(PRELOAD_GUARD) == null) redirectStderr();

    // (1) DT_NEEDED order workaround, LINUX ONLY. Zig always emits libc
    // BEFORE libcef, and libcef's zygote resolves dlsym(RTLD_NEXT,
    // "close") — which then misses glibc and aborts with SIGTRAP.
    // LD_PRELOAD of libcef.so fixes the resolution order, and it can
    // only be set before the loader runs, hence the re-exec.
    //
    // macOS needs nothing here: there is no zygote process on that
    // platform, and the framework is bound by dyld through its own
    // `@executable_path/../Frameworks/…` install name, so no load order
    // is ours to fix. Do not "port" this — a re-exec would only cost a
    // process spawn.
    if (builtin.target.os.tag != .macos and c.getenv(PRELOAD_GUARD) == null) {
        reexecPreloaded(argv);
        // Only reachable if the re-exec failed; carry on and hope the
        // zygote never needs the symbol.
    }

    // (3) OUR OWN ARGUMENTS, COPIED, BEFORE CEF EVER SEES ARGV.
    //
    // Chromium rewrites the process's argv BLOCK in place — switches
    // first, positional arguments after — as soon as its command line
    // contains a switch it has to act on early (an explicit
    // `--ozone-platform=` is one). `--socket /path` then reads back as
    // `--socket --cache-dir`, the helper binds a socket called
    // "--cache-dir" in its working directory, and the client waits
    // forever for a socket that will never appear. Parsing after
    // `cef_execute_process` was therefore always a latent bug; it only
    // stayed hidden while every switch we appended lived in .rodata
    // rather than in the argv block.
    var sock_buf: [4096]u8 = undefined;
    var cache_buf: [4096]u8 = undefined;
    var socket_path: ?[]const u8 = null;
    var cache_dir: ?[]const u8 = null;
    var stream_buf: [4096]u8 = undefined;
    var stream_dir: ?[]const u8 = null;
    var socket_fd: c_int = -1;
    var proxy_buf: [webroute.MAX_PROXY_URL]u8 = undefined;
    var instance_proxy: []const u8 = "";
    var proxy_decides_addresses = false;
    var public_only = false;
    // Outlives CEF, whose settings and callbacks read it.
    const Asked = struct {
        var locale: pagelocale.Locale = .{};
    };
    var frames_inline = false;
    var linger_ms: i64 = 0;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        if (std.mem.eql(u8, a, "--socket") and i + 1 < argv.len) {
            i += 1;
            socket_path = copyArg(&sock_buf, std.mem.span(argv[i]));
        } else if (std.mem.eql(u8, a, "--socket-fd") and i + 1 < argv.len) {
            // A pre-connected client descriptor from the spawning
            // daemon (remote-helper launch): no listen/accept at all.
            // The fd survived the LD_PRELOAD re-exec because nothing
            // set CLOEXEC on it yet; the server sets it the moment it
            // adopts the fd, before CEF spawns any subprocess.
            i += 1;
            socket_fd = std.fmt.parseInt(c_int, std.mem.span(argv[i]), 10) catch -1;
        } else if (std.mem.eql(u8, a, "--dark")) {
            cefhost.desktop_dark = true;
            cefhost.started_dark = true;
        } else if (std.mem.eql(u8, a, "--frames-inline")) {
            // Remote-helper mode: frames ride the socket in-band. The
            // GPU path would hand out dma-buf descriptors the bridge
            // cannot carry, so ask for CPU frames BEFORE the ozone
            // decision below reads the environment.
            frames_inline = true;
            _ = c.setenv("SKETERM_WEB_FRAMES", "cpu", 1);
        } else if (std.mem.eql(u8, a, "--cache-dir") and i + 1 < argv.len) {
            i += 1;
            cache_dir = copyArg(&cache_buf, std.mem.span(argv[i]));
        } else if (std.mem.eql(u8, a, "--stream-dir") and i + 1 < argv.len) {
            i += 1;
            stream_dir = copyArg(&stream_buf, std.mem.span(argv[i]));
        } else if (std.mem.eql(u8, a, "--proxy") and i + 1 < argv.len) {
            // This whole helper instance's route (proxy / tor / mux
            // egress): `buildCefArgv` hands it to Chromium at launch, so
            // neither a view nor the browser itself has a direct path.
            i += 1;
            instance_proxy = copyArg(&proxy_buf, std.mem.span(argv[i])) orelse {
                std.debug.print("sketerm-web: --proxy value is too long\n", .{});
                return 2;
            };
            // Chromium accepts a malformed proxy setting and then
            // browses DIRECT, so the shape is checked here, once.
            if (webroute.ProxyUrl.parseChromium(instance_proxy) == null) {
                std.debug.print("sketerm-web: --proxy must be socks5://HOST:PORT or http://HOST:PORT\n", .{});
                return 2;
            }
        } else if (std.mem.eql(u8, a, "--proxy-decides-addresses")) {
            // A caller-given proxy route: the proxy, not the engine's
            // literal private-address test, decides what a page reaches
            // (`webroute.Kind.proxyDecidesAddresses`).
            proxy_decides_addresses = true;
        } else if (std.mem.eql(u8, a, "--public-only")) {
            public_only = true;
        } else if (std.mem.eql(u8, a, "--languages") and i + 1 < argv.len) {
            i += 1;
            Asked.locale.addList(std.mem.span(argv[i])) catch |e| {
                std.debug.print("sketerm-web: --languages: {s}\n", .{@errorName(e)});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--timezone") and i + 1 < argv.len) {
            i += 1;
            Asked.locale.timezone = pagelocale.zone(std.mem.span(argv[i])) orelse {
                std.debug.print("sketerm-web: --timezone names no time zone of the IANA database\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--linger-ms") and i + 1 < argv.len) {
            // Broker-owned lifecycle: survive the LAST client's exit
            // and keep listening this long for the next one, then run
            // the normal graceful drain (`cef_shutdown` — the jar
            // flush) and exit. 0 keeps the exit-with-last-client shape.
            i += 1;
            linger_ms = std.fmt.parseInt(i64, std.mem.span(argv[i]), 10) catch 0;
        } else if (std.mem.eql(u8, a, "--keep")) {
            // Defensive: a daemon that ever spawns /proc/self/exe as a
            // session keeper must not get a browser helper instead.
            return 0;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("{s}", .{USAGE});
            return 0;
        }
    }

    // The broker is created before CEF can spawn a thread or subprocess.
    // Every browser descendant inherits the irreversible socket restriction.
    if (proxy_decides_addresses and instance_proxy.len == 0) return 2;
    if (public_only and (restricted or proxy_decides_addresses)) return 2;
    if (public_only and !subprocess) {
        // Bound before Chromium's command line is built, which names its
        // port; served before Chromium can open a connection.
        const S = struct {
            var proxy: publicproxy.Proxy = .{};
        };
        S.proxy.listen(instance_proxy) catch |e| {
            std.debug.print("sketerm-web: the public-address proxy could not start: {s}\n", .{@errorName(e)});
            return 1;
        };
        S.proxy.start() catch |e| {
            std.debug.print("sketerm-web: the public-address proxy could not start: {s}\n", .{@errorName(e)});
            return 1;
        };
        cefhost.public_proxy = &S.proxy;
        instance_proxy = S.proxy.url();
    }
    if (Asked.locale.present()) {
        const dir = cache_dir orelse return 2;
        takeLocale(&Asked.locale, dir) catch |e| {
            std.debug.print("sketerm-web: the pages' languages and time zone could not be prepared: {s}\n", .{@errorName(e)});
            return 1;
        };
    }
    if (restricted) {
        if (!subprocess) {
            const dir = cache_dir orelse return 2;
            pathz.makeDirs(dir, 0o700) catch return 1;
            var dir_buf: [4096]u8 = undefined;
            const dir_z = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0) catch return 1;
            // The broker makes every connection of this helper, so a
            // routed one dials the route's proxy and nothing else, in
            // curl's spelling (socks5h: the proxy resolves the host).
            var broker_proxy_buf: [webroute.MAX_PROXY_URL + 1]u8 = undefined;
            const broker_proxy: [*:0]const u8 = if (instance_proxy.len == 0) "" else blk: {
                const url = webroute.ProxyUrl.parseChromium(instance_proxy) orelse return 2;
                const text = url.formatCurl(broker_proxy_buf[0..webroute.MAX_PROXY_URL]) orelse return 2;
                broker_proxy_buf[text.len] = 0;
                break :blk @ptrCast(&broker_proxy_buf);
            };
            if (cef.sk_web_untrusted_start(dir_z, broker_proxy) == 0) {
                std.debug.print("sketerm-web: untrusted broker unavailable\n", .{});
                return 1;
            }
        }
        if (cef.sk_web_untrusted_confine() == 0) {
            if (!subprocess) cef.sk_web_untrusted_stop();
            std.debug.print("sketerm-web: untrusted confinement refused\n", .{});
            return 1;
        }
    }
    defer if (restricted and !subprocess) cef.sk_web_untrusted_stop();

    // The hash remains the first libcef call, including in subprocesses.
    if (!cefhost.apiHash()) return 1;

    // (4) The argv handed to CEF must go to cef_execute_process TOO,
    // not just cef_initialize: Chromium's global command line is
    // initialized by whichever runs first, and switches missing there
    // are silently ignored (a browser process that keeps its GPU
    // process paints EMPTY frames in windowless mode).
    const features = [2][:0]u8{
        featureSwitch(argv, cefargs.disable_features, if (restricted) untrusted.chromium_features else if (public_only) cefargs.local_discovery else "") orelse return 1,
        featureSwitch(argv, cefargs.enable_features, "") orelse return 1,
    };

    var argv_buf: [64][*c]u8 = undefined;
    var route_buf: cefargs.RouteBuf = undefined;
    const cef_argv = buildCefArgv(argv, features, instance_proxy, &route_buf, &argv_buf);

    // (5) CEF subprocess passthrough (renderer, gpu, zygote, ...).
    if (cefhost.executeProcess(@intCast(cef_argv.len), cef_argv.ptr)) |code| return code;

    // All CEF + allocator teardown runs inside this block (its defers);
    // the hard `_exit` below then terminates the browser process. A
    // browser process that hosted a WebExtensions background page can
    // otherwise HANG in libc's normal exit path — a CEF worker thread
    // outlives `cef_shutdown` and the atexit join never returns — so we
    // exit deterministically once our own teardown is complete rather
    // than returning through the C runtime.
    var exit_code: u8 = 0;
    {
        var gpa_state: @import("../util/gpa.zig").Process = .{};
        defer gpa_state.deinit();
        const gpa = gpa_state.allocator();

        const sock = socket_path orelse blk: {
            if (socket_fd >= 0) break :blk "";
            std.debug.print("sketerm-web: --socket PATH is required\n{s}", .{USAGE});
            return 2;
        };

        const given = cache_dir orelse defaultCacheDir(gpa) orelse {
            std.debug.print("sketerm-web: no --cache-dir and no HOME\n", .{});
            return 2;
        };
        defer if (cache_dir == null) gpa.free(given);
        mkdirAll(given);
        // CEF resolves the links in the root cache path and not in a
        // context's own, so behind one (macOS: `/tmp`) a named profile
        // counted as outside the root and was kept in memory only.
        var given_z: [4096]u8 = undefined;
        var real_buf: [4096]u8 = undefined;
        const cache: []const u8 = blk: {
            const z = pathz.pathZ(&given_z, given) catch break :blk given;
            break :blk std.mem.span(c.realpath(z, &real_buf) orelse break :blk given);
        };
        const log_path = std.fmt.allocPrint(gpa, "{s}/cef.log", .{cache}) catch return 1;
        defer gpa.free(log_path);

        if (!cefhost.initialize(@intCast(cef_argv.len), cef_argv.ptr, cache, log_path)) {
            std.debug.print("sketerm-web: cef_initialize failed\n", .{});
            return 1;
        }
        defer {
            if (restricted) cef.sk_web_untrusted_stop();
            cefhost.shutdown();
        }
        // Dumpability waits until the zygotes exist: a non-dumpable parent
        // cannot write the uid_map of the namespace sandbox's child.
        if (restricted and cef.sk_web_untrusted_nondumpable() == 0) return 1;

        var srv = server.Server.init(gpa, sock);
        srv.profile_dir = cache;
        srv.instance_proxy = instance_proxy;
        srv.proxy_decides_addresses = proxy_decides_addresses;
        srv.force_inline = frames_inline;
        srv.linger_ms = linger_ms;
        srv.stream_dir = stream_dir;
        defer srv.deinit();
        if (socket_fd >= 0) {
            srv.adoptClientFd(socket_fd);
        } else srv.listen() catch |e| {
            std.debug.print("sketerm-web: listen on {s} failed: {s}\n", .{ sock, @errorName(e) });
            return 1;
        };
        srv.run() catch |e| {
            std.debug.print("sketerm-web: serve failed: {s}\n", .{@errorName(e)});
            exit_code = 1;
        };
    }
    c._exit(exit_code);
}

/// Give this process, and so every child of it, the languages and the time zone its pages are to have. Before CEF,
/// which reads both once: the zone from TZ, the language from LANGUAGE.
fn takeLocale(locale: *const pagelocale.Locale, cache: []const u8) !void {
    if (!cefhost.PageLanguage.supported) return error.LinuxOnly;
    // An untrusted identity is in memory, where Chromium keeps no list (`PageLanguage.needsFiles`).
    if (untrusted.enabled and locale.several()) return error.UntrustedTakesOneLanguage;
    var z: [64:0]u8 = undefined;
    if (locale.timezone.len != 0) {
        const name = try std.fmt.bufPrintSentinel(&z, "{s}", .{locale.timezone}, 0);
        if (c.setenv("TZ", name.ptr, 1) != 0) return error.Environment;
    }
    if (locale.languages().len == 0) return;
    const first = try std.fmt.bufPrintSentinel(&z, "{s}", .{locale.first()}, 0);
    if (c.setenv("LANGUAGE", first.ptr, 1) != 0) return error.Environment;
    const Words = struct {
        var buf: [4096]u8 = undefined;
    };
    const words = try std.fmt.bufPrint(&Words.buf, "{s}/words", .{cache});
    pathz.removeTree(words);
    try pathz.makeDirs(words, 0o700);
    // Smoke seam: without its word files the engine takes another language, and has to be caught at it.
    const wanted = if (c.getenv("SKETERM_WEB_FAIL_LANGUAGE") != null) "en-US" else locale.first();
    try pagelocale.linkWords(build_options.cef_release_dir ++ "/locales", words, wanted);
    cefhost.page_language.list = locale.languages();
    cefhost.page_language.first = locale.first();
    cefhost.page_language.words_dir = words;
}

/// Re-exec this binary with LD_PRELOAD pointing at the CEF library the
/// build linked against. Returns only on failure.
/// Applies `untrusted_env` to this process; SKETERM_WEB_SUPERVISED is kept
/// because it marks a process the supervisor already forked.
fn scrubUntrustedEnv() bool {
    var names: [64][256:0]u8 = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const text = std.mem.span(entry);
        const name = text[0 .. std.mem.indexOfScalar(u8, text, '=') orelse text.len];
        if (std.mem.eql(u8, name, "SKETERM_WEB_SUPERVISED") or !untrusted_env.dropped(name)) continue;
        // unsetenv rewrites environ, so names are copied out first.
        if (count == names.len or name.len >= names[0].len) return false;
        @memcpy(names[count][0..name.len], name);
        names[count][name.len] = 0;
        count += 1;
    }
    for (names[0..count]) |*name| if (!unsetEnv(name)) return false;
    for (untrusted_env.sets) |kv| {
        var key: [64:0]u8 = undefined;
        var value: [64:0]u8 = undefined;
        const k = std.fmt.bufPrintSentinel(&key, "{s}", .{kv[0]}, 0) catch return false;
        const v = std.fmt.bufPrintSentinel(&value, "{s}", .{kv[1]}, 0) catch return false;
        if (c.setenv(k.ptr, v.ptr, 1) != 0) return false;
    }
    return true;
}

fn reexecPreloaded(argv: []const [*:0]const u8) void {
    var preload: [4096]u8 = undefined;
    const lib = std.fmt.bufPrintSentinel(&preload, "{s}/libcef.so", .{build_options.cef_release_dir}, 0) catch return;
    if (c.setenv("LD_PRELOAD", lib.ptr, 1) != 0) return;
    if (c.setenv(PRELOAD_GUARD, "1", 1) != 0) return;

    var vec: [256:null]?[*:0]u8 = undefined;
    if (argv.len + 1 > vec.len) return;
    for (argv, 0..) |a, i| vec[i] = @constCast(a);
    vec[argv.len] = null;
    var exe: [4096:0]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&exe, "/proc/self/exe", .{}, 0) catch return;
    _ = c.execv(path.ptr, @ptrCast(&vec));
}

/// One feature switch for CEF: every value `argv` carries for it, `extra`, and the helper's own. It is kept for
/// the life of the process, because CEF reads its arguments in place. Null when it cannot be built.
fn featureSwitch(argv: []const [*:0]const u8, which: cefargs.FeatureSwitch, extra: []const u8) ?[:0]u8 {
    var cap = which.prefix.len + which.own.len + extra.len + 3;
    for (argv) |a| cap += if (which.value(std.mem.span(a))) |value| value.len + 1 else 0;
    const storage = std.heap.c_allocator.alloc(u8, cap) catch {
        std.debug.print("sketerm-web: cannot allocate CEF arguments\n", .{});
        return null;
    };
    var builder = cefargs.Builder.init(storage, which) catch return null;
    for (argv) |a| if (which.value(std.mem.span(a))) |value| builder.add(value) catch return null;
    builder.add(extra) catch return null;
    return builder.finish() catch null;
}

/// The argv handed to CEF: ours plus compatibility and platform switches.
/// Existing feature switches are replaced by `features`, which coalesces
/// them so Chromium's last-switch-wins parser loses none.
/// The pointer list is truncated rather than overflowed.
///
/// The default accelerated-paint decision is runtime-probed
/// because the helper must keep working with no display at all (headless
/// CI, the smoke rig, a future remote helper). MEASURED 2026-08-10 on
/// Arch with CEF 150, an animating page at 3840x2160 physical:
///
///   --ozone-platform=headless   without an explicit SwiftShader policy,
///                               no `--type=gpu-process` is
///                               spawned — not with --enable-gpu, not
///                               with --ignore-gpu-blocklist, not with
///                               --use-angle=gl-egl/vulkan (those make
///                               the GPU process start and immediately
///                               exit: "Requested GL implementation not
///                               found in allowed implementations").
///                               Everything composites in software and
///                               `on_accelerated_paint` cannot fire.
///   --ozone-platform=x11        a GPU process appears and holds a
///                               render node, but paints still arrive
///                               through `on_paint`: no shared textures.
///   --ozone-platform=wayland    a GPU process appears, holds
///                               /dev/dri/renderD*, and
///                               `on_accelerated_paint` delivers
///                               single-plane BGRA dma-bufs. THE path.
///
/// The catch is that wayland ozone is not optional-with-fallback inside
/// Chromium: with no reachable compositor, `cef_initialize` fails and
/// the process exits 1. Hence `waylandReachable` — a real connect() to
/// the socket — decides BEFORE CEF starts, and anything short of a
/// working compositor plus a render node picks headless.
///
/// `--disable-gpu` and an explicit `--ozone-platform=` are passed
/// through untouched: that is how the smoke rig pins a mode.
fn buildCefArgv(argv: []const [*:0]const u8, features: [2][:0]u8, proxy: []const u8, route_buf: *cefargs.RouteBuf, buf: *[64][*c]u8) [][*c]u8 {
    var n = cefargs.withDefaults(argv, features, buf).len;
    if (proxy.len != 0) {
        n = (cefargs.appendRoute(buf, n, proxy, route_buf) catch {
            std.debug.print("sketerm-web: too many arguments to put the engine on its route\n", .{});
            c._exit(2);
        }).len;
        // Smoke seam: drop the last switch, the WebRTC policy, and let
        // `Host.install` find out from the engine.
        if (c.getenv("SKETERM_WEB_FAIL_WEBRTC_POLICY") != null) n -= 1;
    }
    if (untrusted.enabled) {
        // `--no-proxy-server` beats a routed helper's `--proxy-server`
        // and would fail its route closed. An untrusted Chromium opens
        // no Internet socket either way (the seccomp confinement).
        if (proxy.len == 0) {
            if (n + 1 > buf.len) c._exit(2);
            buf[n] = @ptrCast(@constCast("--no-proxy-server"));
            n += 1;
        }
        const switches = [_][*:0]const u8{
            "--disable-blink-features=" ++ untrusted.blink_features,
            "--host-resolver-rules=MAP * ~NOTFOUND",
            // NO_NEW_PRIVS forbids the setuid helper; naming it off makes the
            // namespace sandbox the only candidate instead of a fallback.
            "--disable-setuid-sandbox",
            "--disable-background-networking",
            "--disable-component-update",
            cefargs.no_extensions,
            "--disable-component-extensions-with-background-pages",
            "--disable-quic",
            "--disable-breakpad",
        };
        if (n + switches.len > buf.len) c._exit(2);
        for (switches) |value| {
            buf[n] = @ptrCast(@constCast(value));
            n += 1;
        }
    }
    if (cefhost.started_dark and n < buf.len) {
        buf[n] = @ptrCast(@constCast("--force-dark-mode"));
        n += 1;
    }
    // macOS has no ozone at all — Chromium uses its own windowing
    // layer, and `--ozone-platform=` is simply not a switch there. The
    // GPU decision the rest of this function makes is likewise moot:
    // an accelerated OSR paint on macOS delivers an IOSurface, not
    // dma-buf planes (`cef_accelerated_paint_info_t` has no `planes`
    // array there), and there is neither a wire frame nor a GTK
    // importer for one. So the helper stays on the SOFTWARE paint path
    // and says so, rather than probing for a compositor that cannot
    // exist. An IOSurface frame family would be a new capability, not
    // a tweak here.
    if (builtin.target.os.tag == .macos) {
        cefhost.setAccelerated(false);
        // Chromium's cookie store encrypts at rest with a key from the
        // KEYCHAIN ("Chrome Safe Storage"). For this helper — headless,
        // often ad-hoc-signed, re-identified every dev build — the
        // SecKeychain call never returns: no prompt appears, the key
        // never arrives, the cookie store never initializes, and CEF
        // then holds EVERY http(s) request on its cookie load
        // (`MaybeLoadCookies` in the interception wrapper), which
        // presented as "no page over the network ever finishes
        // loading" while data: URLs worked fine. The mock keychain is
        // Chromium's own test escape for exactly this; cookies still
        // persist, keyed by a mock secret instead of a keychain item.
        // Revisit only alongside a stable signing identity AND a
        // measured, bounded real-keychain path.
        //
        // And a profile database that cannot be opened ("Web Data") is a
        // modal alert on the desktop, which stops this thread until
        // somebody answers it. Told not to, Chromium goes on without it.
        for ([_][:0]const u8{ "--use-mock-keychain", "--noerrdialogs" }) |switch_arg| {
            const have = for (buf[0..n]) |a| {
                if (std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(a))), switch_arg)) break true;
            } else false;
            if (have or n == buf.len) continue;
            buf[n] = @constCast(switch_arg.ptr);
            n += 1;
        }
        return buf[0..n];
    }
    if (needsTmpShm(argv) and n < buf.len) {
        buf[n] = @ptrCast(@constCast(cefargs.no_dev_shm));
        n += 1;
    }
    // A CEF subprocess is this binary re-executed with Chromium's own
    // command line, which already carries the platform the browser
    // process chose — so the probes below run exactly once, in the
    // browser process, and every child inherits its answer. The
    // decision itself lives in ozone.zig (`SKETERM_WEB_OZONE` is
    // webdrive forcing the helper onto a mux session's display);
    // probes stay short-circuited here so a headless pick costs no
    // compositor connect.
    var explicit: ?[]const u8 = null;
    for (argv) |a| {
        const s = std.mem.span(a);
        if (std.mem.startsWith(u8, s, "--ozone-platform=")) explicit = s["--ozone-platform=".len..];
    }
    const override: ?[]const u8 = if (c.getenv("SKETERM_WEB_OZONE")) |o| std.mem.span(o) else null;
    const cpu_frames = if (c.getenv("SKETERM_WEB_FRAMES")) |v| std.mem.eql(u8, std.mem.span(v), "cpu") else false;
    const policy: ozone.WebglPolicy = if (c.getenv(ozone.WebglPolicy.ENV)) |v| ozone.WebglPolicy.parse(std.mem.span(v)) orelse {
        // A misspelt policy must not quietly become one that shows pages
        // a renderer the user asked to hide.
        std.debug.print("sketerm-web: {s} must be auto, hardware or off\n", .{ozone.WebglPolicy.ENV});
        c._exit(2);
    } else .auto;
    const choice = blk: {
        const g = gpuWanted();
        var inputs = ozone.Inputs{
            .explicit = explicit,
            .env_override = override,
            .gpu_wanted = g,
            .cpu_frames = cpu_frames,
            .software_gl = if (c.getenv("LIBGL_ALWAYS_SOFTWARE")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false,
            .webgl_policy = policy,
        };
        const forced_wayland = if (override) |o| std.mem.eql(u8, o, "wayland") else false;
        if (explicit == null and (g or forced_wayland)) inputs.wayland_reachable = waylandReachable();
        // A CPU-frame helper needs the render node for its WebGL
        // decision whatever the platform; the default chain only when
        // it could pick wayland.
        inputs.render_node = g and (cpu_frames or (inputs.wayland_reachable and !forced_wayland)) and ozone.renderNodePresent();
        break :blk ozone.choose(inputs);
    };
    if (explicit == null) {
        const want: [*:0]const u8 = if (std.mem.eql(u8, choice.platform, "wayland"))
            "--ozone-platform=wayland"
        else
            "--ozone-platform=headless";
        if (n < buf.len) {
            buf[n] = @ptrCast(@constCast(want));
            n += 1;
        }
    }
    // The untrusted helper keeps its own no-GPU policy whatever the
    // launcher asked; a SwiftShader or GPU process there would need a
    // separate security decision.
    const webgl: ?ozone.Webgl = if (untrusted.enabled) null else choice.webgl;
    cefhost.webgl = webgl;
    // A shell in a sketerm pane exports LIBGL_ALWAYS_SOFTWARE=1 (pty.zig,
    // for forwarded apps), and an MCP server started there hands it to
    // this helper: the GPU process would then pick llvmpipe and pages
    // would read a software renderer although a render node exists. The
    // render-node decision is this helper's; `SKETERM_WEB_GPU=0` is the
    // knob that vetoes it.
    if (webgl == .hardware) _ = unsetEnv("LIBGL_ALWAYS_SOFTWARE");
    if (webgl == .software) {
        // WebGL's SwiftShader process, but CPU OnPaint pixels.
        const switches = [_][*:0]const u8{ "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-gpu-compositing" };
        if (n + switches.len > buf.len) c._exit(2);
        for (switches) |value| {
            buf[n] = @ptrCast(@constCast(value));
            n += 1;
        }
    }
    if (choice.disable_gpu and !untrusted.enabled and n < buf.len) {
        buf[n] = @ptrCast(@constCast("--disable-gpu"));
        n += 1;
    }
    if (choice.mouse_pointer and !untrusted.enabled and n < buf.len) {
        buf[n] = @ptrCast(@constCast(ozone.MOUSE_POINTER_SWITCH));
        n += 1;
    }
    if (choice.disable_webgl and !untrusted.enabled) {
        const switches = [_][*:0]const u8{ "--disable-webgl", "--disable-webgl2" };
        if (n + switches.len > buf.len) c._exit(2);
        for (switches) |value| {
            buf[n] = @ptrCast(@constCast(value));
            n += 1;
        }
    }
    // Subpixel (LCD) text AA. MEASURED on the software (headless-ozone)
    // path: no effect — glyph pixels stay 100% neutral gray with the
    // flag AND an opaque background_color (0 of 6793 ink pixels carried
    // any color). Chromium's software OSR raster is grayscale-AA,
    // period; that is the one residual sharpness difference against a
    // subpixel-AA Firefox. The flag is kept because GPU rasterization
    // (ozone wayland) takes a different text path where it may enable
    // subpixel AA; harmless where it does nothing, and the background
    // is opaque either way.
    if (n < buf.len) {
        buf[n] = @ptrCast(@constCast("--enable-lcd-text"));
        n += 1;
    }
    cefhost.setAccelerated(choice.accelerated);
    cefhost.setScaleLever(choice.scale_lever);
    return buf[0..n];
}

/// Copy one argv value out of the argv block, which Chromium is free to
/// rewrite from under us the moment it parses the command line.
fn copyArg(buf: []u8, value: []const u8) ?[]const u8 {
    if (value.len > buf.len) return null;
    @memcpy(buf[0..value.len], value);
    return buf[0..value.len];
}

/// Whether to add `cefargs.no_dev_shm`. Each process decides from its own view of the machine; what the browser
/// process passed on is kept.
fn needsTmpShm(argv: []const [*:0]const u8) bool {
    var subprocess = false;
    for (argv) |a| {
        const arg = std.mem.span(a);
        if (std.mem.eql(u8, arg, cefargs.no_dev_shm)) return false;
        if (std.mem.startsWith(u8, arg, "--type=")) subprocess = true;
    }
    const tmp: [*:0]const u8 = if (c.getenv("TMPDIR")) |d| d else "/tmp";
    const shm = roomIn("/dev/shm");
    if (!cefargs.shmTooSmall(shm, roomIn(tmp))) return false;
    if (!subprocess) std.debug.print("sketerm-web: /dev/shm has {d} MB, too little for a heavy page; using {s}\n", .{ if (shm) |s| s.total >> 20 else 0, tmp });
    return true;
}

fn roomIn(dir: [*:0]const u8) ?cefargs.Room {
    if (c.access(dir, c.W_OK | c.X_OK) != 0) return null;
    var st: c.struct_statvfs = undefined;
    if (c.statvfs(dir, &st) != 0) return null;
    return .{ .total = @as(u64, st.f_blocks) *| st.f_frsize, .free = @as(u64, st.f_bavail) *| st.f_frsize };
}

/// `SKETERM_WEB_GPU=0` (or `off`/`no`) forces the software path. The
/// escape hatch for a driver quirk no fallback caught, and what the GUI
/// sets when the user turns GPU frames off.
fn gpuWanted() bool {
    const v = c.getenv("SKETERM_WEB_GPU") orelse return true;
    const s = std.mem.span(v);
    return !(std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "off") or std.mem.eql(u8, s, "no"));
}

/// Whether a Wayland compositor is actually reachable — a connect(),
/// not a getenv: `WAYLAND_DISPLAY` outlives the compositor that set it,
/// and a wrong answer here costs the whole process (cef_initialize
/// exits rather than falling back).
fn waylandReachable() bool {
    var path: [108]u8 = undefined;
    const disp = if (c.getenv("WAYLAND_DISPLAY")) |d| std.mem.span(d) else "wayland-0";
    const full = if (disp.len != 0 and disp[0] == '/')
        std.fmt.bufPrintSentinel(&path, "{s}", .{disp}, 0) catch return false
    else blk: {
        const dir = c.getenv("XDG_RUNTIME_DIR") orelse return false;
        break :blk std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ std.mem.span(dir), disp }, 0) catch return false;
    };

    var addr = std.mem.zeroes(c.struct_sockaddr_un);
    if (full.len + 1 > @sizeOf(@TypeOf(addr.sun_path))) return false;
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..full.len], full);
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    return c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) == 0;
}

/// $XDG_STATE_HOME/sketerm/web-cache, else ~/.local/state/... — the
/// browser profile (cookies, cache, Widevine CDM) lives there.
fn defaultCacheDir(gpa: std.mem.Allocator) ?[]const u8 {
    if (c.getenv("XDG_STATE_HOME")) |xdg| {
        const base = std.mem.span(xdg);
        if (base.len != 0) {
            return std.fmt.allocPrint(gpa, "{s}/sketerm/web-cache", .{base}) catch null;
        }
    }
    const home = c.getenv("HOME") orelse return null;
    return std.fmt.allocPrint(gpa, "{s}/.local/state/sketerm/web-cache", .{std.mem.span(home)}) catch null;
}

/// mkdir -p, ignoring every failure but the one that matters (a
/// missing cache dir surfaces as a cef_initialize failure).
fn mkdirAll(path: []const u8) void {
    pathz.makeDirs(path, 0o700) catch {};
}
