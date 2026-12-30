const std = @import("std");

/// Single source of truth for the semver: `build.zig.zon`'s `.version`,
/// handed to every target as `build_options.version` and re-exported by
/// `src/version.zig`. `dist/stage.sh`'s `sketerm_pkgver` greps the same line.
const semver = @import("build.zig.zon").version;

/// Spelled `Optimize.ReleaseFast` etc., never `.ReleaseFast`: Zig 0.17 renamed
/// the tags to `.fast`/`.safe`/`.debug` and kept only these declarations.
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    // `vendor/pkgconfig/sketerm-gui.pc` (see `gui_pkg`) has to be on the
    // pkg-config search path before any step resolves it.
    registerGuiPkgConfigPath(b);

    // Two codegen profiles. RELEASE builds what ships: the install step,
    // `mux`, `mcp-standalone`, `mux-portable`, every dist/ script (they
    // all pass `-Doptimize=ReleaseFast`), the benchmarks and the GUI/GL
    // render rigs. DEV builds what only verifies: the unit-test roots,
    // the headless smoke rigs, and the sketerm-mux, sketerm-mcp and GUI
    // binaries those rigs drive (`dev` below).
    //
    // Release links with LLD on Linux: it is the linker packaging has
    // always shipped with, and Debug through LLD fails on Arch + gcc 15
    // (crt1.o's `.sframe` R_X86_64_PC64 relocs). The self-hosted ELF
    // linker has no such problem: the unit tests and the dev profile
    // link libc, GTK and GLib through it. On macOS the self-hosted Mach-O
    // linker is the supported path; LLD's Mach-O port is not.
    const use_lld = target.result.os.tag == .linux;

    // Default ReleaseFast for the shipped binary. Terminals are
    // perf-sensitive and runtime safety checks have measurable cost
    // (parser throughput, render latency).
    const optimize_arg = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "release-profile build mode (default ReleaseFast; Debug fails to link through LLD on Arch + gcc 15)",
    );
    const optimize = optimize_arg orelse Optimize.ReleaseFast;

    const strip_default = optimize != Optimize.Debug and optimize != Optimize.ReleaseSafe;
    const strip = b.option(bool, "strip", "strip debug info") orelse strip_default;

    // LLVM spends minutes optimizing the monolithic test roots and the
    // binaries the smoke rigs drive. Zig's self-hosted x86 backend
    // compiles them in seconds; shipped artifacts still use LLVM. Keep an
    // explicit parity switch for compiler-sensitive failures; it defaults
    // on wherever `selfHostedBackend` says the self-hosted one cannot go.
    const test_llvm = b.option(
        bool,
        "test-llvm",
        "compile unit tests and smoke rigs with LLVM (slower; matches production codegen)",
    ) orelse !selfHostedBackend(target.result);

    // Pre-translate the GTK+glib+freetype+stb C headers into a single
    // generated Zig module via a TranslateC step. In Zig 0.16 the
    // in-process `@cImport` on this header set crashes `zig build-exe`
    // (SEGV inside Aro), but the same input through a standalone
    // `zig translate-c` subprocess succeeds. Out-of-process step it
    // is. See `vendor/cimport_root.h` for the headers + workaround
    // defines. pkg-config resolution is attached to this TranslateC
    // step, not run here, so `zig build mux` never probes GUI packages.
    //
    // wlr-layer-shell placement for quake mode (ui/quake.zig) comes from
    // gtk4-layer-shell, which is LINKED rather than dlopen'd: it works by
    // interposing libwayland-client's `wl_proxy_*` symbols, so it only
    // functions when it precedes libwayland-client in the DT_NEEDED
    // order (`configureSysDeps` links it before the GTK roster for that
    // reason); a dlopen after GTK has pulled libwayland in lands behind
    // it in the symbol search scope and intercepts nothing. Linux only,
    // on by default; `-Dlayer-shell=false` builds a GUI that keeps the
    // xdg-toplevel fallback everywhere, for hosts without the package
    // (Ubuntu 24.04 ships none). Compositor support is still probed at
    // RUNTIME (`gtk_layer_is_supported`) -- linking is not a switch.
    gui_layer_shell = target.result.os.tag == .linux and
        (b.option(bool, "layer-shell", "Link gtk4-layer-shell for quake-mode edge/monitor placement (default on on Linux)") orelse true);
    const cbindings_mod = buildCBindings(b, target, optimize);

    // Lean translation of `vendor/cimport_core.h` for the GTK-free
    // mux binaries — keeps their libc surface explicit and identical
    // to what the musl-targeted mux-portable build sees.
    const core_cbindings_mod = buildCoreCBindings(b, target, optimize);

    // Build options: `glib` tells pty.zig whether a GLib main loop
    // exists (GUI) or not (sketerm-mux daemon, which must not link
    // glib and uses blocking fallbacks for the write queue).
    // `winstream_sck` enables the ScreenCaptureKit window-stream
    // backend (winstream/sck.zig + sck_shim.m): only on NATIVE
    // macOS builds — cross builds (mux-portable from Linux) have no
    // macOS SDK to link the frameworks against.
    const native_sck = b.graph.host.result.os.tag == .macos and
        target.result.os.tag == .macos;
    // Same condition, named for the NSAccessibility bridge (a11y/nsax*):
    // its ObjC shim only builds on a native macOS toolchain.
    const native_macos = native_sck;
    // Lossy video streaming for forwarded app windows (wlhost/vcodec.zig):
    // x264 + SVT-AV1 encode in the daemon, libavcodec decode in the GUI.
    // The codec libraries are RUNTIME-LOADED (dlopen), never linked, so
    // this only needs their HEADERS at build time; sketerm-mux keeps its
    // libc-only ELF graph and a host without the libraries negotiates
    // lossless. The default is AUTO-DETECTED here, at configure time
    // (build_options must be known before the graph exists; the third
    // deliberate eager probe after the two fribidi ones): on when
    // pkg-config finds x264 + libavcodec + libavutil, with AV1 encode
    // additionally needing SvtAv1Enc. `-Dvideo=false` forces it off;
    // `-Dvideo=true` fails the build when the headers are missing. The
    // musl-portable daemon never has it (lossless only).
    const video = configureVideo(b, target, optimize);
    video_cfg = video;
    // VideoToolbox H.264 encoder — the Mac-native video-tile encode path
    // (no libx264/libavcodec needed; a system framework). Auto-on for a
    // native macOS toolchain so the daemon can produce tiles a -Dvideo
    // client decodes. Only activates when such a client attaches.
    const have_vtenc = native_macos;
    // Opus for the remote-audio path (mux/opuscodec.zig): ~12x less
    // bandwidth than raw PCM. Normal builds probe libopus at runtime,
    // preserving the daemon's dependency-free link graph; portable
    // builds compile the probe out. `false` is an explicit opt-out.
    const have_opus = b.option(bool, "audio-opus", "Runtime Opus compression for remote audio (default on)") orelse true;
    // Runtime EGL/GLES probing imports modifier-backed linux-dmabufs
    // without adding either library to the daemon's ELF dependencies.
    const have_dmabuf_import = target.result.os.tag == .linux and
        (b.option(bool, "dmabuf-import", "Runtime EGL/GLES import for modifier-backed dma-bufs (default on on Linux)") orelse true);
    // Commit id + commit date for Help > About and the daemon's `build`
    // announce (`Conn.buildStale`). Stable per commit so a rebuild
    // without new commits stays fully cached; tarball builds without git
    // degrade to "unknown". Only the RELEASE profile is stamped: every
    // artifact imports it, so a stamped dev profile recompiled every test
    // and smoke unit after each commit. Dev artifacts carry `DEV_STAMP`
    // (no test asserts a real one) unless `-Dstamp=true`.
    compat.configureEveryTime(b);
    const git_commit = runCapture(b, &.{ "git", "-C", compat.rootPath(b), "describe", "--always", "--dirty" }) orelse "unknown";
    const git_date = runCapture(b, &.{ "git", "-C", compat.rootPath(b), "log", "-1", "--format=%cd", "--date=format:%Y-%m-%d %H:%M" }) orelse "unknown";
    // What orders two builds (src/mux/upgrade.zig). The newest time of the whole history, not that of its last commit:
    // one commit from a computer whose clock was ahead made every later build look older. The number of commits
    // decides between builds that share such a time; a dirty tree is newer than its commit.
    var git_time: i64 = 0;
    var git_count: i64 = 0;
    var times = std.mem.tokenizeScalar(u8, runCapture(b, &.{ "git", "-C", compat.rootPath(b), "log", "--format=%ct" }) orelse "", '\n');
    while (times.next()) |line| : (git_count += 2) git_time = @max(git_time, std.fmt.parseInt(i64, line, 10) catch 0);
    if (git_time != 0 and std.mem.endsWith(u8, git_commit, "-dirty")) git_count += 1;
    const release_facts: OptionFacts = .{
        .commit = git_commit,
        .commit_date = git_date,
        .commit_time = git_time,
        .commit_count = git_count,
        .winstream_sck = native_sck,
        .video = video.enabled,
        .video_av1enc = video.av1enc,
        .vtenc = have_vtenc,
        .audio_opus = have_opus,
        .dmabuf_import = have_dmabuf_import,
    };
    var dev_facts = release_facts;
    if (!(b.option(bool, "stamp", "stamp the git commit into dev-profile artifacts too (unit tests, smoke rigs)") orelse false)) {
        dev_facts.commit = DEV_STAMP;
        dev_facts.commit_date = DEV_STAMP;
        dev_facts.commit_time = 0;
        dev_facts.commit_count = 0;
    }
    const release: Profile = .{
        .optimize = optimize,
        .strip = strip,
        .use_llvm = null,
        .use_lld = use_lld,
        .sanitize_c = null,
        .glib_opts = optionsModule(b, true, release_facts),
        .noglib_opts = optionsModule(b, false, release_facts),
    };
    // Dev executables are ReleaseSafe: bounds and overflow checks for the
    // code under test without Debug's per-allocation stack capture in
    // DebugAllocator, which the smoke rigs' timeouts cannot afford. The C
    // they compile builds without sanitizers, as in release: ReleaseSafe's
    // default UBSan trap kills the GUI with SIGILL in vendored
    // stb_image_write (`stbiw__jpg_writeBits`). The C bindings and C
    // libraries they link stay at `-Doptimize`, and the unit-test roots
    // take the dev backend and stamp but keep `-Doptimize` as they always
    // have.
    const dev: Profile = .{
        .optimize = Optimize.ReleaseSafe,
        .strip = false,
        .use_llvm = test_llvm,
        .use_lld = if (test_llvm) use_lld else false,
        .sanitize_c = .off,
        .glib_opts = optionsModule(b, true, dev_facts),
        .noglib_opts = optionsModule(b, false, dev_facts),
    };
    const glib_opts_mod = release.glib_opts;
    const noglib_opts_mod = release.noglib_opts;

    // Vendored Tree-sitter runtime + pinned upstream grammars for the
    // editor's syntax highlighting. Built once and linked into the
    // GUI-side artifacts only — see `buildTreeSitter`/`addTreeSitter`.
    const tree_sitter = buildTreeSitter(b, target, optimize, use_lld);
    const egl_mod = buildEglBindings(b, target, optimize);

    const bin_deps: BinDeps = .{
        .target = target,
        .cbindings = cbindings_mod,
        .core_cbindings = core_cbindings_mod,
        .tree_sitter = tree_sitter,
        .native_sck = native_sck,
        .native_macos = native_macos,
        .have_vtenc = have_vtenc,
    };
    const exe = guiExe(b, bin_deps, release);
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);
    // Second install of the SAME artifact as `sketerm-files`: the
    // dedicated file manager ships as its own executable (argv[0]
    // dispatch in filebrowser/entry.zig) so desktop taskbars that
    // match windows by process/cmdline can never merge the two apps.
    // The PKGBUILD hardlinks instead of shipping this copy twice.
    b.getInstallStep().dependOn(
        &b.addInstallArtifact(exe, .{ .dest_sub_path = "sketerm-files" }).step,
    );
    b.getInstallStep().dependOn(
        &b.addInstallArtifact(exe, .{ .dest_sub_path = "sketerm-viewer" }).step,
    );
    b.getInstallStep().dependOn(
        &b.addInstallArtifact(exe, .{ .dest_sub_path = "sketerm-editor" }).step,
    );
    // The browser identity is `sketerm-web`; the CEF helper it drives is
    // `sketerm-webengine` precisely so this name stays free for it.
    b.getInstallStep().dependOn(
        &b.addInstallArtifact(exe, .{ .dest_sub_path = "sketerm-web" }).step,
    );

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    compat.passthruArgs(run_cmd);
    const run_step = b.step("run", "Run sketerm");
    run_step.dependOn(&run_cmd.step);

    // sketerm-mux session daemon (`zig build mux`; see `muxExe`).
    const mux_exe = muxExe(b, bin_deps, release);
    const install_mux = b.addInstallArtifact(mux_exe, .{});
    b.getInstallStep().dependOn(&install_mux.step);
    const mux_step = b.step("mux", "Build the sketerm-mux session daemon");
    mux_step.dependOn(&install_mux.step);

    // GTK-free MCP server (`sketerm-mcp`, see `mcpExe`) for hosts whose
    // GTK is too old or absent for the GUI. Not part of the default
    // install; `zig build mcp-standalone`. Ship it beside sketerm-mux and
    // sketerm-webengine, which it finds as siblings.
    const mcp_exe = mcpExe(b, bin_deps, release);
    const mcp_standalone_step = b.step("mcp-standalone", "Build sketerm-mcp, the GTK-free MCP server (no GUI toolchain needed)");
    mcp_standalone_step.dependOn(&b.addInstallArtifact(mcp_exe, .{}).step);
    mcp_standalone_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path("data/shell-integration"),
        .install_dir = .prefix,
        .install_subdir = "share/sketerm/shell-integration",
    }).step);

    // Dev-profile builds of the binaries the smoke rigs drive. Rigs that
    // exec them by path get them installed into `dev-bin`, at the same
    // depth as `bin/`, so their exe-relative lookups
    // (`shellintegration.baseDir`'s `../share` and `../../data`) resolve
    // exactly as they do for an installed build; see `DevBins`.
    const dev_gui_exe = guiExe(b, bin_deps, dev);
    const dev_mux_exe = muxExe(b, bin_deps, dev);
    const dev_mcp_exe = mcpExe(b, bin_deps, dev);
    const dev_bin_dir: std.Build.InstallDir = .{ .custom = "dev-bin" };
    // Scripted stub language server — `sketerm-lsp-stub`. A REAL
    // process speaking the LSP base protocol over stdio, so the smoke
    // rigs exercise spawn + pipes + framing without depending on zls or
    // clangd being installed on the build host. Core dependency set:
    // it must stay as GTK-free as the protocol code it tests.
    const lsp_stub_mod = dev.module(b, target, "src/lsp_stub.zig");
    configureCoreDeps(b, lsp_stub_mod, core_cbindings_mod);
    lsp_stub_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, lsp_stub_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const lsp_stub_exe = dev.executable(b, "sketerm-lsp-stub", lsp_stub_mod);
    const dev_bins: DevBins = .{
        .dir = dev_bin_dir,
        .gui = &b.addInstallArtifact(dev_gui_exe, .{ .dest_dir = .{ .override = dev_bin_dir } }).step,
        .mux = &b.addInstallArtifact(dev_mux_exe, .{ .dest_dir = .{ .override = dev_bin_dir } }).step,
        .mcp = &b.addInstallArtifact(dev_mcp_exe, .{ .dest_dir = .{ .override = dev_bin_dir } }).step,
        .lsp_stub = &b.addInstallArtifact(lsp_stub_exe, .{ .dest_dir = .{ .override = dev_bin_dir } }).step,
    };
    const dev_gui_step = b.step("dev-gui", "Build the dev-profile GUI and daemon (into zig-out/dev-bin), to look at a change");
    dev_gui_step.dependOn(dev_bins.gui);
    dev_gui_step.dependOn(dev_bins.mux);
    const lsp_stub_step = b.step("lsp-stub", "Build the scripted stub language server the smoke rigs drive (into zig-out/dev-bin)");
    lsp_stub_step.dependOn(dev_bins.lsp_stub);

    // Public mux-client SDK — the supported module for OUT-OF-REPO
    // daemon clients (agent harnesses, automation). Consumers add
    // sketerm as a build.zig.zon dependency and import
    // `dep.module("mux-client")`; the module carries its own core
    // cbindings + build_options, so a consumer never touches that
    // plumbing. Same lean dep set as sketerm-mux (libc only, no
    // GTK/GLib) — `mux-client-check` below is the guard that keeps
    // the exported graph that way.
    const mux_client_mod = b.addModule("mux-client", .{
        .root_source_file = b.path("src/mux_client_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureCoreDeps(b, mux_client_mod, core_cbindings_mod);
    mux_client_mod.addImport("build_options", noglib_opts_mod);
    addVideo(b, mux_client_mod); // runtime-loaded video codec shims (no-op without -Dvideo)

    const mux_client_check_mod = b.createModule(.{
        .root_source_file = b.path("src/mux_client_check.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    mux_client_check_mod.addImport("mux-client", mux_client_mod);
    const mux_client_check_exe = b.addExecutable(.{
        .name = "mux-client-check",
        .root_module = mux_client_check_mod,
        .use_lld = use_lld,
    });
    const mux_client_check_step = b.step(
        "mux-client-check",
        "Compile the public mux-client SDK module standalone (guards its lean dep graph)",
    );
    mux_client_check_step.dependOn(&mux_client_check_exe.step);

    // Portable daemon for server deployment — `zig build mux-portable`.
    // The default build targets the NATIVE CPU (ReleaseFast), so a
    // binary built on a Zen 4 laptop SIGILLs on a Zen 2 server (AVX-512
    // in, e.g., memcpy-sized vector loops). This artifact is baseline
    // CPU + static musl: one binary that runs on any Linux box of the
    // same architecture, regardless of CPU generation or libc. Cross-
    // arch via `-Dportable-target=aarch64-linux-musl`. Linux packaging
    // always passes its package architecture explicitly; the x86_64
    // fallback below is only the direct developer-command default.
    // fribidi is deliberately NOT linked: the daemon never calls bidi
    // (ldd of the native build confirms it's dropped), and there is no
    // static musl fribidi on build hosts. A new daemon-side fribidi
    // reference fails this link — that's the desired signal.
    const portable_triple = b.option(
        []const u8,
        "portable-target",
        "target triple for mux-portable (default x86_64-linux-musl)",
    ) orelse "x86_64-linux-musl";
    // mux-portable NEVER carries the ScreenCaptureKit backend:
    // explicit -Dportable-target triples count as cross builds, so
    // zig adds no macOS SDK framework search paths — even on a Mac
    // host. A capture-capable Mac daemon is the native `zig build
    // mux`; portable stays the lowest-common-denominator artifact.
    const portable_facts: OptionFacts = .{
        .commit = git_commit,
        .commit_date = git_date,
        .commit_time = release_facts.commit_time,
        .commit_count = release_facts.commit_count,
        .winstream_sck = false,
        .video = false,
        .video_av1enc = false,
        .vtenc = false,
        .audio_opus = false,
        .dmabuf_import = false,
    };
    const portable = portableDaemon(b, portable_triple, optimize, strip, test_llvm, portable_facts, dev_facts);
    const mux_portable_step = b.step(
        "mux-portable",
        "Build a baseline-CPU sketerm-mux (static musl on Linux) for remote deployment",
    );
    mux_portable_step.dependOn(&portable.atomicwrite_tests.step);
    mux_portable_step.dependOn(&portable.tests.step);
    // `zig build portable-tests -Dportable-target=...` installs that test
    // binary to copy onto the target and run there.
    const portable_tests_step = b.step("portable-tests", "Install the -Dportable-target test binary (platform + agents walk) to run on that target");
    portable_tests_step.dependOn(&b.addInstallArtifact(portable.tests, .{ .dest_sub_path = b.fmt("sketerm-portable-tests-{s}", .{portable_triple}) }).step);
    mux_portable_step.dependOn(&b.addInstallArtifact(portable.daemon, .{}).step);

    // Mux end-to-end smoke — `zig build smoke-mux` (headless).
    const smoke_mux_mod = dev.module(b, target, "src/smoke_mux.zig");
    configureCoreDeps(b, smoke_mux_mod, core_cbindings_mod);
    smoke_mux_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_mux_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_mux_mod);
    if (have_vtenc) addVtEnc(b, smoke_mux_mod);
    const smoke_mux = dev.executable(b, "sketerm-smoke-mux", smoke_mux_mod);
    const smoke_mux_run = b.addRunArtifact(smoke_mux);
    // The ticket stage spawns real --udp-listen/--udp-connect children.
    smoke_mux_run.addArtifactArg(dev_mux_exe);
    // The peer stage drives real MCP servers.
    smoke_mux_run.addArtifactArg(dev_mcp_exe);
    const smoke_mux_step = b.step("smoke-mux", "Mux daemon end-to-end smoke (headless)");
    smoke_mux_step.dependOn(&smoke_mux_run.step);

    // UDP transport + NAT hole-punch smoke — `zig build smoke-udp`
    // (headless). Drives the REAL bootstrap: fake ssh execs the built
    // sketerm-mux --udp-listen against an isolated in-process daemon,
    // including a wrong-announced-port stage only the punch survives.
    const smoke_udp_mod = dev.module(b, target, "src/smoke_udp.zig");
    configureCoreDeps(b, smoke_udp_mod, core_cbindings_mod);
    smoke_udp_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_udp_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_udp_mod);
    if (have_vtenc) addVtEnc(b, smoke_udp_mod);
    const smoke_udp = dev.executable(b, "sketerm-smoke-udp", smoke_udp_mod);
    const smoke_udp_run = b.addRunArtifact(smoke_udp);
    smoke_udp_run.addArtifactArg(dev_mux_exe);
    const smoke_udp_step = b.step("smoke-udp", "UDP transport + hole-punch smoke (headless)");
    smoke_udp_step.dependOn(&smoke_udp_run.step);

    // xdg-foreign / xdg-dialog smoke — `zig build smoke-foreign`
    // (headless). Daemon thread + scripted raw-Wayland clients:
    // cross-connection parenting, revocation (surface death AND
    // vanished exporter, both through the idle-brain sweep), reattach
    // replay, session-scoped handles, modality.
    const smoke_foreign_mod = dev.module(b, target, "src/smoke_foreign.zig");
    configureCoreDeps(b, smoke_foreign_mod, core_cbindings_mod);
    smoke_foreign_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_foreign_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_foreign_mod);
    if (have_vtenc) addVtEnc(b, smoke_foreign_mod);
    const smoke_foreign = dev.executable(b, "sketerm-smoke-foreign", smoke_foreign_mod);
    const smoke_foreign_run = b.addRunArtifact(smoke_foreign);
    const smoke_foreign_step = b.step("smoke-foreign", "xdg-foreign cross-connection parenting smoke (headless)");
    smoke_foreign_step.dependOn(&smoke_foreign_run.step);

    // Forwarded-app video smoke — `zig build smoke-video` (headless).
    // A real mpv on a session display, a replica-compositor viewer per
    // negotiated codec (lossless reference, legacy bool -> H.264, H.264,
    // AV1): tiles arrive in exactly that codec and decode to the
    // reference colours. Skips cleanly without -Dvideo or mpv.
    const smoke_video_mod = dev.module(b, target, "src/smoke_video.zig");
    configureCoreDeps(b, smoke_video_mod, core_cbindings_mod);
    smoke_video_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_video_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_video_mod);
    if (have_vtenc) addVtEnc(b, smoke_video_mod);
    const smoke_video = dev.executable(b, "sketerm-smoke-video", smoke_video_mod);
    const smoke_video_run = b.addRunArtifact(smoke_video);
    const smoke_video_step = b.step("smoke-video", "Forwarded-app video streaming smoke: each codec end to end (headless, needs mpv)");
    smoke_video_step.dependOn(&smoke_video_run.step);

    // File-service smoke — `zig build smoke-fs` (headless). Daemon
    // thread + fsdrive client: listings, live view deltas, verbs,
    // ranged read/write, monolith AND broker mode.
    const smoke_fs_mod = dev.module(b, target, "src/smoke_fs.zig");
    configureCoreDeps(b, smoke_fs_mod, core_cbindings_mod);
    smoke_fs_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_fs_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_fs_mod);
    if (have_vtenc) addVtEnc(b, smoke_fs_mod);
    const smoke_fs = dev.executable(b, "sketerm-smoke-fs", smoke_fs_mod);
    const smoke_fs_run = b.addRunArtifact(smoke_fs);
    const smoke_fs_step = b.step("smoke-fs", "Mux file-service end-to-end smoke (headless)");
    smoke_fs_step.dependOn(&smoke_fs_run.step);

    // FUSE-mount smoke — `zig build smoke-fuse` (headless; SKIPs
    // where fusermount3 / /dev/fuse is unavailable). Daemon thread +
    // fsmount serve thread + kernel-visible file ops.
    const smoke_fuse_mod = dev.module(b, target, "src/smoke_fuse.zig");
    configureCoreDeps(b, smoke_fuse_mod, core_cbindings_mod);
    smoke_fuse_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_fuse_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_fuse_mod);
    if (have_vtenc) addVtEnc(b, smoke_fuse_mod);
    const smoke_fuse = dev.executable(b, "sketerm-smoke-fuse", smoke_fuse_mod);
    const smoke_fuse_run = b.addRunArtifact(smoke_fuse);
    const smoke_fuse_step = b.step("smoke-fuse", "FUSE mount end-to-end smoke (headless)");
    smoke_fuse_step.dependOn(&smoke_fuse_run.step);

    // MCP isolation + headless-terminal smoke — `zig build smoke-mcp`.
    // Spawns the dev GUI's `sketerm mcp` and drives it over stdio; only
    // needs /bin/sh (no display / GUI apps / a11y bus).
    const smoke_mcp_mod = dev.module(b, target, "src/smoke_mcp.zig");
    configureCoreDeps(b, smoke_mcp_mod, core_cbindings_mod);
    smoke_mcp_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_mcp_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_mcp_mod);
    if (have_vtenc) addVtEnc(b, smoke_mcp_mod);
    const smoke_mcp = dev.executable(b, "sketerm-smoke-mcp", smoke_mcp_mod);
    const smoke_mcp_run = b.addRunArtifact(smoke_mcp);
    dev_bins.drive(smoke_mcp_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_mcp_run.setCwd(b.path("."));
    const smoke_mcp_step = b.step("smoke-mcp", "MCP isolation + headless-terminal smoke (headless)");
    smoke_mcp_step.dependOn(&smoke_mcp_run.step);

    // Broker (process-isolation) smoke — `zig build smoke-broker` (headless).
    const smoke_broker_mod = dev.module(b, target, "src/smoke_broker.zig");
    configureCoreDeps(b, smoke_broker_mod, core_cbindings_mod);
    smoke_broker_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, smoke_broker_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, smoke_broker_mod);
    if (have_vtenc) addVtEnc(b, smoke_broker_mod);
    const smoke_broker = dev.executable(b, "sketerm-smoke-broker", smoke_broker_mod);
    const smoke_broker_run = b.addRunArtifact(smoke_broker);
    // The ticket stage spawns real --udp-listen/--udp-connect children.
    smoke_broker_run.addArtifactArg(dev_mux_exe);
    // The peer stage drives real MCP servers.
    smoke_broker_run.addArtifactArg(dev_mcp_exe);
    const smoke_broker_step = b.step("smoke-broker", "Broker process-isolation end-to-end smoke (headless)");
    smoke_broker_step.dependOn(&smoke_broker_run.step);

    // Capture replay tool — `zig build replay -- capture.bin [cols rows]`.
    const replay_mod = b.createModule(.{
        .root_source_file = b.path("src/replay.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureSysDeps(b, replay_mod, cbindings_mod);
    replay_mod.addImport("build_options", glib_opts_mod);
    addVideo(b, replay_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    addMcpToolsJson(b, replay_mod);
    const replay = b.addExecutable(.{
        .name = "sketerm-replay",
        .root_module = replay_mod,
        .use_lld = use_lld,
    });
    const replay_run = b.addRunArtifact(replay);
    compat.passthruArgs(replay_run);
    const replay_step = b.step("replay", "Replay a captured PTY byte stream into a Screen dump");
    replay_step.dependOn(&replay_run.step);

    // Parser microbenchmark — `zig build bench-parser`.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_parser.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = true,
    });
    configureSysDeps(b, bench_mod, cbindings_mod);
    bench_mod.addImport("build_options", glib_opts_mod);
    addVideo(b, bench_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const bench = b.addExecutable(.{
        .name = "sketerm-bench-parser",
        .root_module = bench_mod,
        .use_lld = use_lld,
    });
    const bench_run = b.addRunArtifact(bench);
    const bench_step = b.step("bench-parser", "Parser microbenchmark");
    bench_step.dependOn(&bench_run.step);

    // Editor benchmark — `zig build bench-editor [-- --quick | --notes FILE...]`.
    // The text core plus colours and line layout, which need Tree-sitter and
    // the font libraries; nothing here opens a window or a GL context.
    const bench_ed_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_editor.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = true,
    });
    configureSysDeps(b, bench_ed_mod, cbindings_mod);
    bench_ed_mod.addImport("build_options", glib_opts_mod);
    addTreeSitter(b, bench_ed_mod, tree_sitter);
    addVideo(b, bench_ed_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const bench_ed = b.addExecutable(.{
        .name = "sketerm-bench-editor",
        .root_module = bench_ed_mod,
        .use_lld = use_lld,
    });
    const bench_ed_run = b.addRunArtifact(bench_ed);
    compat.passthruArgs(bench_ed_run);
    const bench_ed_step = b.step("bench-editor", "Editor benchmark: rope and document on huge files, colours and layout on 95 long notes");
    bench_ed_step.dependOn(&bench_ed_run.step);

    // Image preview transport benchmark — `zig build bench-preview -- <image>...`.
    // Core dependency set: it times the daemon's own (libc + stb) stages.
    const bench_pv_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_preview.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = true,
    });
    configureCoreDeps(b, bench_pv_mod, core_cbindings_mod);
    bench_pv_mod.addImport("build_options", noglib_opts_mod);
    addVideo(b, bench_pv_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const bench_pv = b.addExecutable(.{
        .name = "sketerm-bench-preview",
        .root_module = bench_pv_mod,
        .use_lld = use_lld,
    });
    const bench_pv_run = b.addRunArtifact(bench_pv);
    compat.passthruArgs(bench_pv_run);
    const bench_pv_step = b.step("bench-preview", "Image preview stage timings and sizes per bound and codec");
    bench_pv_step.dependOn(&bench_pv_run.step);

    // The headless GL harnesses below (smoke-image, smoke-cell,
    // bench-cell-upload, smoke-transparency, smoke-gl-core) drive GL
    // through EGL surfaceless contexts — there is no EGL on macOS, so
    // they are registered only for Linux targets. `zig build test`
    // plus running the app is the macOS verification path.
    const has_egl = target.result.os.tag == .linux;

    // Headless image-render smoke — `zig build smoke-image`.
    if (has_egl) {
        const smoke_mod = dev.module(b, target, "src/smoke_image.zig");
        // image_pass imports c.zig which @cIncludes gtk/gtk.h etc, so we
        // need every system header path. Reuse the same set as the main
        // exe.
        configureSysDeps(b, smoke_mod, cbindings_mod);
        smoke_mod.addImport("build_options", dev.glib_opts);
        addVideo(b, smoke_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        addEgl(smoke_mod, egl_mod);
        const smoke = dev.executable(b, "sketerm-smoke-image", smoke_mod);
        const smoke_run = b.addRunArtifact(smoke);
        const smoke_step = b.step("smoke-image", "Headless GL image render check");
        smoke_step.dependOn(&smoke_run.step);
    }

    // End-to-end GUI smoke — `zig build smoke-e2e`. Fully headless and
    // self-hosted: it starts a private daemon, asks it for a display
    // session, and runs the built app as a Wayland client of sketerm's
    // own compositor. Drives it over the remote-control socket AND over
    // a real seat (keys/clicks + pixel assertions). No Xvfb — X11
    // changes GTK's input-method behaviour and produces false greens.
    const smoke_e2e_mod = dev.module(b, target, "src/smoke_e2e.zig");
    configureSysDeps(b, smoke_e2e_mod, cbindings_mod);
    smoke_e2e_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_e2e_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const smoke_e2e = dev.executable(b, "sketerm-smoke-e2e", smoke_e2e_mod);
    const smoke_e2e_run = b.addRunArtifact(smoke_e2e);
    // It execs the GUI and daemon.
    dev_bins.drive(smoke_e2e_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_e2e_run.setCwd(b.path("."));
    const smoke_e2e_step = b.step("smoke-e2e", "End-to-end GUI smoke on sketerm's own compositor (headless, no X)");
    smoke_e2e_step.dependOn(&smoke_e2e_run.step);

    // Remote-playback smoke — `zig build smoke-stream` (headless, no
    // display): daemon thread + the viewer's remotestream GObject driven
    // as giostreamsrc drives it, both transcode and raw modes.
    const smoke_stream_mod = dev.module(b, target, "src/smoke_stream.zig");
    configureSysDeps(b, smoke_stream_mod, cbindings_mod);
    smoke_stream_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_stream_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const smoke_stream = dev.executable(b, "sketerm-smoke-stream", smoke_stream_mod);
    const smoke_stream_run = b.addRunArtifact(smoke_stream);
    const smoke_stream_step = b.step("smoke-stream", "Remote video playback stream smoke: daemon transcode spool + GIO stream (headless)");
    smoke_stream_step.dependOn(&smoke_stream_run.step);

    // Remote-playback throughput over a real link -- `zig build bench-stream --
    // <host-spec> <path> [mebibytes] [policy]`. Same dependency set as smoke-stream.
    const bench_stream_mod = dev.module(b, target, "src/bench_stream.zig");
    configureSysDeps(b, bench_stream_mod, cbindings_mod);
    bench_stream_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, bench_stream_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const bench_stream = dev.executable(b, "sketerm-bench-stream", bench_stream_mod);
    const bench_stream_run = b.addRunArtifact(bench_stream);
    compat.passthruArgs(bench_stream_run);
    const bench_stream_step = b.step("bench-stream", "Remote video stream throughput over a real host link");
    bench_stream_step.dependOn(&bench_stream_run.step);

    // Browser measurement rig — `zig build measure-web`. Same display-
    // session recipe as smoke-e2e, plus a fractional viewer scale, for
    // the hover-latency and sharpness numbers (src/web_measure.zig).
    // Release profile on purpose, like the benchmarks: the latency it
    // reports is the shipped GUI's, not a ReleaseSafe dev build's.
    {
        const wm_mod = b.createModule(.{
            .root_source_file = b.path("src/web_measure.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        configureSysDeps(b, wm_mod, cbindings_mod);
        wm_mod.addImport("build_options", glib_opts_mod);
        addVideo(b, wm_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        const wm = b.addExecutable(.{
            .name = "sketerm-web-measure",
            .root_module = wm_mod,
            .use_lld = use_lld,
        });
        const wm_run = b.addRunArtifact(wm);
        wm_run.step.dependOn(&install_exe.step);
        wm_run.step.dependOn(&install_mux.step);
        wm_run.setCwd(b.path("."));
        compat.passthruArgs(wm_run);
        const wm_step = b.step("measure-web", "Browser latency/sharpness measurement rig (headless display session)");
        wm_step.dependOn(&wm_run.step);
    }

    // LSP GUI smoke — `zig build smoke-lsp-gui`. Same rig as smoke-e2e
    // (private daemon, display session, viewer attached first), running
    // the real editor against a real language server:
    // typescript-language-server when it is on PATH, else the scripted
    // sketerm-lsp-stub. Asserts diagnostics render and that the
    // completion / hover popups actually open, with screenshots.
    const smoke_lsp_mod = dev.module(b, target, "src/smoke_lsp_gui.zig");
    configureSysDeps(b, smoke_lsp_mod, cbindings_mod);
    smoke_lsp_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_lsp_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const smoke_lsp = dev.executable(b, "sketerm-smoke-lsp-gui", smoke_lsp_mod);
    const smoke_lsp_run = b.addRunArtifact(smoke_lsp);
    dev_bins.drive(smoke_lsp_run, &.{ dev_bins.gui, dev_bins.mux, dev_bins.lsp_stub });
    smoke_lsp_run.setCwd(b.path("."));
    const smoke_lsp_step = b.step("smoke-lsp-gui", "Drive the real editor GUI against a real language server (headless, no X)");
    smoke_lsp_step.dependOn(&smoke_lsp_run.step);

    // Agent glance GUI smoke — `zig build smoke-agents-gui`. Same rig as
    // smoke-lsp-gui; plays an MCP server through the registry's own
    // writer and asserts the pane titlebar chip, the tab badge and the
    // chip's popover follow its record (src/smoke_agents_gui.zig).
    const smoke_agents_mod = dev.module(b, target, "src/smoke_agents_gui.zig");
    configureSysDeps(b, smoke_agents_mod, cbindings_mod);
    smoke_agents_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_agents_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    const smoke_agents = dev.executable(b, "sketerm-smoke-agents-gui", smoke_agents_mod);
    const smoke_agents_run = b.addRunArtifact(smoke_agents);
    dev_bins.drive(smoke_agents_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_agents_run.setCwd(b.path("."));
    const smoke_agents_step = b.step("smoke-agents-gui", "Sub-agent titlebar chip, tab badge and popover on the real GUI, once per colour theme (headless, no X)");
    smoke_agents_step.dependOn(&smoke_agents_run.step);

    // Split-ratio smoke — `zig build smoke-split`. A split keeps its
    // fraction through resizes, a drag and a min-size squeeze at scale
    // 1.3 (src/smoke_split.zig).
    const smoke_split_mod = dev.module(b, target, "src/smoke_split.zig");
    configureSysDeps(b, smoke_split_mod, cbindings_mod);
    smoke_split_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_split_mod);
    const smoke_split = dev.executable(b, "sketerm-smoke-split", smoke_split_mod);
    const smoke_split_run = b.addRunArtifact(smoke_split);
    dev_bins.drive(smoke_split_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_split_run.setCwd(b.path("."));
    const smoke_split_step = b.step("smoke-split", "A pane split keeps its proportions through resizes, a drag and a squeeze at fractional scale (headless, no X)");
    smoke_split_step.dependOn(&smoke_split_run.step);

    // File-view column smoke — `zig build smoke-columns`. A header grip
    // drag toward the edge (GTK autoscrolls it) and a squeeze never
    // starve the Name column (src/smoke_columns.zig).
    const smoke_columns_mod = dev.module(b, target, "src/smoke_columns.zig");
    configureSysDeps(b, smoke_columns_mod, cbindings_mod);
    smoke_columns_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_columns_mod);
    const smoke_columns = dev.executable(b, "sketerm-smoke-columns", smoke_columns_mod);
    const smoke_columns_run = b.addRunArtifact(smoke_columns);
    dev_bins.drive(smoke_columns_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_columns_run.setCwd(b.path("."));
    const smoke_columns_step = b.step("smoke-columns", "A file view's columns never starve the Name column: grip drags into GTK's autoscroll edge, squeezes (headless, no X)");
    smoke_columns_step.dependOn(&smoke_columns_run.step);

    // The unit tests that need a screen (src/smoke_unit_screen.zig).
    const smoke_unit_screen_mod = dev.module(b, target, "src/smoke_unit_screen.zig");
    configureSysDeps(b, smoke_unit_screen_mod, cbindings_mod);
    smoke_unit_screen_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_unit_screen_mod);
    const smoke_unit_screen = dev.executable(b, "sketerm-smoke-unit-screen", smoke_unit_screen_mod);
    const smoke_unit_screen_run = b.addRunArtifact(smoke_unit_screen);
    dev_bins.drive(smoke_unit_screen_run, &.{dev_bins.mux});
    smoke_unit_screen_run.setCwd(b.path("."));
    const smoke_unit_screen_step = b.step("smoke-unit-screen", "The unit tests that need a screen, on a display session of their own (headless, no X)");
    smoke_unit_screen_step.dependOn(&smoke_unit_screen_run.step);

    // Sidebar drives smoke — `zig build smoke-drives`. A stick plugged
    // in on a fake UDisks2 (private bus) appears, mounts, ejects and
    // unlocks from the file manager's sidebar (src/smoke_drives.zig).
    const smoke_drives_mod = dev.module(b, target, "src/smoke_drives.zig");
    configureSysDeps(b, smoke_drives_mod, cbindings_mod);
    smoke_drives_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_drives_mod);
    const smoke_drives = dev.executable(b, "sketerm-smoke-drives", smoke_drives_mod);
    const smoke_drives_run = b.addRunArtifact(smoke_drives);
    dev_bins.drive(smoke_drives_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_drives_run.setCwd(b.path("."));
    const smoke_drives_step = b.step("smoke-drives", "A USB stick appears in the sidebar, opens, ejects and unlocks, on a fake UDisks2 (headless, no X)");
    smoke_drives_step.dependOn(&smoke_drives_run.step);

    // File-view tree smoke — `zig build smoke-tree`. Expanding and
    // collapsing directory rows in a scrolled listing keeps the scroll
    // offset and the keyboard cursor (src/smoke_tree.zig).
    const smoke_tree_mod = dev.module(b, target, "src/smoke_tree.zig");
    configureSysDeps(b, smoke_tree_mod, cbindings_mod);
    smoke_tree_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_tree_mod);
    const smoke_tree = dev.executable(b, "sketerm-smoke-tree", smoke_tree_mod);
    const smoke_tree_run = b.addRunArtifact(smoke_tree);
    dev_bins.drive(smoke_tree_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_tree_run.setCwd(b.path("."));
    const smoke_tree_step = b.step("smoke-tree", "Expanding/collapsing file-view tree rows keeps the scroll offset and the keyboard cursor (headless, no X)");
    smoke_tree_step.dependOn(&smoke_tree_run.step);

    // "Computers and Sessions" smoke — `zig build smoke-machines`. Two
    // pretend computers behind a fake ssh (src/smoke_machines.zig).
    const smoke_machines_mod = dev.module(b, target, "src/smoke_machines.zig");
    configureSysDeps(b, smoke_machines_mod, cbindings_mod);
    smoke_machines_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_machines_mod);
    const smoke_machines = dev.executable(b, "sketerm-smoke-machines", smoke_machines_mod);
    const smoke_machines_run = b.addRunArtifact(smoke_machines);
    dev_bins.drive(smoke_machines_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_machines_run.setCwd(b.path("."));
    const smoke_machines_step = b.step("smoke-machines", "The sessions of other computers are listed, open, and come back after a restart (headless, fake ssh)");
    smoke_machines_step.dependOn(&smoke_machines_run.step);

    // File manager smoke — `zig build smoke-files`. Folder tabs, the last
    // tab and the first window of `sketerm files` (src/smoke_files.zig).
    const smoke_files_mod = dev.module(b, target, "src/smoke_files.zig");
    configureSysDeps(b, smoke_files_mod, cbindings_mod);
    smoke_files_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_files_mod);
    const smoke_files = dev.executable(b, "sketerm-smoke-files", smoke_files_mod);
    const smoke_files_run = b.addRunArtifact(smoke_files);
    dev_bins.drive(smoke_files_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_files_run.setCwd(b.path("."));
    const smoke_files_step = b.step("smoke-files", "The file manager's folder tabs and windows open and close as an application's do (headless, no X)");
    smoke_files_step.dependOn(&smoke_files_run.step);

    // Editor session smoke — `zig build smoke-edsession`. The editor's own
    // window ends in every way and comes back whole (src/smoke_edsession.zig).
    const smoke_edsession_mod = dev.module(b, target, "src/smoke_edsession.zig");
    configureSysDeps(b, smoke_edsession_mod, cbindings_mod);
    smoke_edsession_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_edsession_mod);
    const smoke_edsession = dev.executable(b, "sketerm-smoke-edsession", smoke_edsession_mod);
    const smoke_edsession_run = b.addRunArtifact(smoke_edsession);
    dev_bins.drive(smoke_edsession_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_edsession_run.setCwd(b.path("."));
    const smoke_edsession_step = b.step("smoke-edsession", "The editor's own window comes back as it was left, unsaved text included (headless, no X)");
    smoke_edsession_step.dependOn(&smoke_edsession_run.step);

    // Drag-out smoke — `zig build smoke-dragout`. File-browser entries
    // dragged onto a foreign-style receiver arrive as file:// URIs,
    // remote ones fetched into the staging cache on request, while
    // sketerm's own targets keep getting specs (src/smoke_dragout.zig).
    const smoke_dragout_mod = dev.module(b, target, "src/smoke_dragout.zig");
    configureSysDeps(b, smoke_dragout_mod, cbindings_mod);
    smoke_dragout_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_dragout_mod);
    const smoke_dragout = dev.executable(b, "sketerm-smoke-dragout", smoke_dragout_mod);
    const smoke_dragout_run = b.addRunArtifact(smoke_dragout);
    dev_bins.drive(smoke_dragout_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_dragout_run.setCwd(b.path("."));
    const smoke_dragout_step = b.step("smoke-dragout", "Dragged file-browser entries reach other applications as file:// URIs, remote ones fetched on request (headless, no X)");
    smoke_dragout_step.dependOn(&smoke_dragout_run.step);

    // Disk-usage analyzer smoke — `zig build smoke-usage`. Streaming
    // results, clicks and browser re-renders never rebuild result rows
    // or drop the selection, focus or scroll (src/smoke_usage.zig).
    const smoke_usage_mod = dev.module(b, target, "src/smoke_usage.zig");
    configureSysDeps(b, smoke_usage_mod, cbindings_mod);
    smoke_usage_mod.addImport("build_options", dev.glib_opts);
    addVideo(b, smoke_usage_mod);
    const smoke_usage = dev.executable(b, "sketerm-smoke-usage", smoke_usage_mod);
    const smoke_usage_run = b.addRunArtifact(smoke_usage);
    dev_bins.drive(smoke_usage_run, &.{ dev_bins.gui, dev_bins.mux });
    smoke_usage_run.setCwd(b.path("."));
    const smoke_usage_step = b.step("smoke-usage", "The disk-usage analyzer keeps its rows, selection, focus and scroll through streaming results and re-renders (headless, no X)");
    smoke_usage_step.dependOn(&smoke_usage_run.step);

    // AT-SPI accessibility smoke — `zig build smoke-atspi` (Linux).
    // Same self-hosted rig as smoke-e2e, PLUS a private accessibility
    // bus (dbus-daemon + at-spi2-registryd via mux/a11yhub.zig): the
    // GUI runs with GTK_A11Y=atspi on that bus and the harness asserts
    // real org.a11y.atspi.Text replies — terminal text, caret motion,
    // drag selection. Separate from smoke-e2e on purpose: that harness
    // pins GTK_A11Y=none so its GUI children can never register on the
    // user's live a11y bus. SKIPs where the bus tooling is absent.
    if (!native_macos) {
        const smoke_atspi_mod = dev.module(b, target, "src/smoke_atspi.zig");
        configureSysDeps(b, smoke_atspi_mod, cbindings_mod);
        smoke_atspi_mod.addImport("build_options", dev.glib_opts);
        addVideo(b, smoke_atspi_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        const smoke_atspi = dev.executable(b, "sketerm-smoke-atspi", smoke_atspi_mod);
        const smoke_atspi_run = b.addRunArtifact(smoke_atspi);
        dev_bins.drive(smoke_atspi_run, &.{ dev_bins.gui, dev_bins.mux });
        smoke_atspi_run.setCwd(b.path("."));
        const smoke_atspi_step = b.step("smoke-atspi", "Terminal-pane AT-SPI accessibility smoke on a private a11y bus (headless, no X)");
        smoke_atspi_step.dependOn(&smoke_atspi_run.step);
    }

    // Web-page AT-SPI projection smoke — `zig build smoke-webax`.
    // No CEF and no GUI: wire frames feed the mirrored AX tree, the
    // pure-Zig projection embeds it on a private a11y bus, and the
    // daemon's own AT-SPI client walks the registry and asserts roles,
    // names, extents and incremental updates. SKIPs where the bus
    // tooling is absent.
    if (!native_macos) {
        const smoke_webax_mod = dev.module(b, target, "src/smoke_webax.zig");
        configureSysDeps(b, smoke_webax_mod, cbindings_mod);
        smoke_webax_mod.addImport("build_options", dev.glib_opts);
        addVideo(b, smoke_webax_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        const smoke_webax = dev.executable(b, "sketerm-smoke-webax", smoke_webax_mod);
        const smoke_webax_run = b.addRunArtifact(smoke_webax);
        smoke_webax_run.setCwd(b.path("."));
        const smoke_webax_step = b.step("smoke-webax", "Web-page AT-SPI projection smoke on a private a11y bus (no CEF, no GUI)");
        smoke_webax_step.dependOn(&smoke_webax_run.step);
    }

    // macOS NSAccessibility smoke — `zig build smoke-a11y`. Drives a
    // real SketermTermView through the AX selectors VoiceOver uses and
    // asserts they match a known screen (incl. an astral char, so the
    // codepoint→UTF-16 translation is checked end-to-end). Native macOS
    // only: it links the ObjC accessibility shim + a test probe. Still
    // the release profile: no Linux host can run it to prove a move,
    // and the self-hosted backend cannot build for aarch64-macOS.
    if (native_macos) {
        const smoke_a11y_mod = b.createModule(.{
            .root_source_file = b.path("src/smoke_a11y_macos.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        configureSysDeps(b, smoke_a11y_mod, cbindings_mod);
        smoke_a11y_mod.addImport("build_options", glib_opts_mod);
        addVideo(b, smoke_a11y_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        addNsaxBridge(b, smoke_a11y_mod);
        smoke_a11y_mod.addCSourceFile(.{
            .file = b.path("src/a11y/nsax_probe.m"),
            .flags = &.{"-fobjc-arc"},
        });
        const smoke_a11y = b.addExecutable(.{
            .name = "sketerm-smoke-a11y",
            .root_module = smoke_a11y_mod,
            .use_lld = use_lld,
        });
        const smoke_a11y_run = b.addRunArtifact(smoke_a11y);
        const smoke_a11y_step = b.step("smoke-a11y", "macOS NSAccessibility round-trip check (native macOS only)");
        smoke_a11y_step.dependOn(&smoke_a11y_run.step);
    }

    // Headless cell-render smoke — `zig build smoke-cell`. Drives a
    // small Screen → Atlas → CellPass → GridPass through an EGL
    // surfaceless context, reads pixels back, asserts text + focus
    // border were rendered. Catches regressions in the instanced
    // cell pipeline + multi-page atlas.
    if (has_egl) {
        const smoke_cell_mod = dev.module(b, target, "src/smoke_cell.zig");
        configureSysDeps(b, smoke_cell_mod, cbindings_mod);
        smoke_cell_mod.addImport("build_options", dev.glib_opts);
        addVideo(b, smoke_cell_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        addEgl(smoke_cell_mod, egl_mod);
        addShaderFiles(b, smoke_cell_mod);
        const smoke_cell = dev.executable(b, "sketerm-smoke-cell", smoke_cell_mod);
        const smoke_cell_run = b.addRunArtifact(smoke_cell);
        const smoke_cell_step = b.step("smoke-cell", "Headless GL cell-pipeline render check");
        smoke_cell_step.dependOn(&smoke_cell_run.step);
    }

    // Headless cell-upload microbench — `zig build bench-cell-upload`.
    // Same EGL surfaceless context as smoke-cell, but at 4K with a
    // realistic-sized cell grid, looped to measure per-frame upload +
    // draw + GPU-finish latency. Used to isolate GL cost from GTK4 /
    // Wayland integration when chasing render stalls.
    if (has_egl) {
        const bench_cell_mod = b.createModule(.{
            .root_source_file = b.path("src/bench_cell_upload.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        configureSysDeps(b, bench_cell_mod, cbindings_mod);
        bench_cell_mod.addImport("build_options", glib_opts_mod);
        addVideo(b, bench_cell_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        addEgl(bench_cell_mod, egl_mod);
        const bench_cell = b.addExecutable(.{
            .name = "sketerm-bench-cell-upload",
            .root_module = bench_cell_mod,
            .use_lld = use_lld,
        });
        const bench_cell_run = b.addRunArtifact(bench_cell);
        const bench_cell_step = b.step("bench-cell-upload", "Headless cell-upload microbench (isolates GL from GTK)");
        bench_cell_step.dependOn(&bench_cell_run.step);
    }

    // Headless transparency smoke — `zig build smoke-transparency`.
    // Drives the same stack as smoke-cell but with bg alpha=0.5,
    // asserts the readback FBO retains translucency. Plan-v3 had
    // this gating C; added retroactively as regression coverage.
    if (has_egl) {
        const smoke_trans_mod = dev.module(b, target, "src/smoke_transparency.zig");
        configureSysDeps(b, smoke_trans_mod, cbindings_mod);
        smoke_trans_mod.addImport("build_options", dev.glib_opts);
        addVideo(b, smoke_trans_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        addEgl(smoke_trans_mod, egl_mod);
        const smoke_trans = dev.executable(b, "sketerm-smoke-transparency", smoke_trans_mod);
        const smoke_trans_run = b.addRunArtifact(smoke_trans);
        const smoke_trans_step = b.step("smoke-transparency", "Headless GL bg-alpha render check");
        smoke_trans_step.dependOn(&smoke_trans_run.step);
    }

    // Headless editor-pipeline smoke — `zig build smoke-editor`.
    // Renders a real Document through editor_font itemization +
    // editor_layout + EditorPass (EGL surfaceless, same as smoke-cell),
    // asserting itemization, bidi order, hit testing, cache
    // invalidation, and rendered selection/caret pixels.
    if (has_egl) {
        const smoke_editor_mod = dev.module(b, target, "src/smoke_editor.zig");
        configureSysDeps(b, smoke_editor_mod, cbindings_mod);
        smoke_editor_mod.addImport("build_options", dev.glib_opts);
        addVideo(b, smoke_editor_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        addEgl(smoke_editor_mod, egl_mod);
        addTreeSitter(b, smoke_editor_mod, tree_sitter);
        const smoke_editor = dev.executable(b, "sketerm-smoke-editor", smoke_editor_mod);
        const smoke_editor_run = b.addRunArtifact(smoke_editor);
        // The LSP stage spawns the stub server by path; building it first
        // is what makes `zig build smoke-editor` self-contained.
        dev_bins.drive(smoke_editor_run, &.{dev_bins.lsp_stub});
        const smoke_editor_step = b.step("smoke-editor", "Headless editor text pipeline render check");
        smoke_editor_step.dependOn(&smoke_editor_run.step);
    }

    // Desktop-GL core shader smoke — `zig build smoke-gl-core`.
    // Compiles every shader under a GL 3.3 core context: the macOS
    // GDK path, provable on a Linux box via Mesa's EGL desktop-GL.
    if (has_egl) {
        const smoke_core_mod = dev.module(b, target, "src/smoke_gl_core.zig");
        configureSysDeps(b, smoke_core_mod, cbindings_mod);
        smoke_core_mod.addImport("build_options", dev.glib_opts);
        addVideo(b, smoke_core_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
        addEgl(smoke_core_mod, egl_mod);
        smoke_core_mod.addAnonymousImport("crt_glsl", .{
            .root_source_file = b.path("data/shaders/crt.glsl"),
        });
        const smoke_core = dev.executable(b, "sketerm-smoke-gl-core", smoke_core_mod);
        const smoke_core_run = b.addRunArtifact(smoke_core);
        const smoke_core_step = b.step("smoke-gl-core", "Compile all shaders under desktop GL 3.3 core (macOS GL path)");
        smoke_core_step.dependOn(&smoke_core_run.step);
    }

    const tests_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureSysDeps(b, tests_mod, cbindings_mod);
    tests_mod.addImport("build_options", testOptionsModule(b, true, dev_facts, dev_bins));
    addVideo(b, tests_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, tests_mod);
    // Link the NSAccessibility shim so `zig build test` compiles AND
    // links the macOS a11y bridge end-to-end (tests.zig imports nsax.zig).
    if (native_macos) addNsaxBridge(b, tests_mod);
    // libx264 + shim so `zig build test` compiles AND exercises the
    // vcodec x264 backend wherever x264 is installed.
    if (have_vtenc) addVtEnc(b, tests_mod);
    addTreeSitter(b, tests_mod, tree_sitter);
    // docs/ is outside the source module root; drift tests that check a
    // doc against its code vocabulary embed it this way.
    tests_mod.addAnonymousImport("docs_config_md", .{ .root_source_file = b.path("docs/config.md") });
    tests_mod.addAnonymousImport("docs_mcp_md", .{ .root_source_file = b.path("docs/mcp.md") });
    addMcpToolsJson(b, tests_mod);
    const test_filter = b.option([]const []const u8, "test-filter", "Build only the unit tests with this in their name, FILE.test.NAME: grid.screen for one file (may repeat)") orelse &.{};
    const tests = b.addTest(.{
        .root_module = tests_mod,
        .test_runner = sharedTestRunner(b, tests_mod, dev),
        .filters = test_filter,
        .use_llvm = dev.use_llvm,
        .use_lld = dev.use_lld,
    });
    smoke_unit_screen_run.addArg("--tests");
    smoke_unit_screen_run.addArtifactArg(tests);
    const test_roots = b.addSystemCommand(&.{"bash"});
    test_roots.addFileArg(b.path("dist/test-test-roots.sh"));
    test_roots.has_side_effects = true;
    const test_graph_step = b.step("test-graph", "Verify direct unit-test root coverage and dependency tiers");
    test_graph_step.dependOn(&test_roots.step);

    // `errdefer` in a function that cannot return an error compiles
    // clean and never runs. See src/lint_errdefer.zig; every test step
    // depends on it so the class cannot come back.
    const lint_errdefer_exe = addHostTool(b, "sketerm-lint-errdefer", "src/lint_errdefer.zig");
    const lint_errdefer_self = b.addRunArtifact(lint_errdefer_exe);
    lint_errdefer_self.addArg("--self-check");
    const lint_errdefer = b.addRunArtifact(lint_errdefer_exe);
    lint_errdefer.addDirectoryArg(b.path("src"));
    lint_errdefer.step.dependOn(&lint_errdefer_self.step);
    const lint_errdefer_step = b.step("lint-errdefer", "Reject `errdefer` in functions that cannot return an error");
    lint_errdefer_step.dependOn(&lint_errdefer.step);

    // A raw `unsetenv` on the startup environ array breaks std's
    // fixed-length view of it; every removal goes through env.unset.
    const env_removal = b.addSystemCommand(&.{"bash"});
    env_removal.addFileArg(b.path("dist/test-env-removal.sh"));
    env_removal.has_side_effects = true;
    const env_removal_step = b.step("lint-env-removal", "Reject environment removals that bypass env.unset");
    env_removal_step.dependOn(&env_removal.step);

    // 0.17's `zig fmt` rewrites @intFromEnum/@enumFromInt to builtins 0.16
    // does not have; the tree must keep building on both.
    const zig16_builtins = b.addSystemCommand(&.{"bash"});
    zig16_builtins.addFileArg(b.path("dist/test-zig16-builtins.sh"));
    zig16_builtins.has_side_effects = true;
    const zig16_builtins_step = b.step("lint-zig16-builtins", "Reject Zig 0.17-only builtins that 0.17's zig fmt writes");
    zig16_builtins_step.dependOn(&zig16_builtins.step);

    // Real OLD sketerm-mux builds (dist/skew-baselines.txt, built once per
    // machine) against this tree: handover, adoption and GUI attach in both
    // directions. See src/smoke_skew.zig; every test step depends on it.
    const skew_mod = dev.module(b, target, "src/smoke_skew.zig");
    configureCoreDeps(b, skew_mod, core_cbindings_mod);
    skew_mod.addImport("build_options", dev.noglib_opts);
    addVideo(b, skew_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, skew_mod);
    if (have_vtenc) addVtEnc(b, skew_mod);
    const skew = b.addSystemCommand(&.{"bash"});
    skew.addFileArg(b.path("dist/test-skew.sh"));
    skew.addArg(compat.zigExe(b));
    skew.addArtifactArg(dev_mux_exe);
    skew.addArtifactArg(dev.executable(b, "sketerm-test-skew", skew_mod));
    skew.has_side_effects = true;
    const skew_step = b.step("test-skew", "Version-skew gate: real old sketerm-mux builds hand over to and adopt this one, both ways");
    skew_step.dependOn(&skew.step);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&test_roots.step);
    test_step.dependOn(&lint_errdefer.step);
    test_step.dependOn(&env_removal.step);
    test_step.dependOn(&zig16_builtins.step);
    if (test_filter.len == 0) test_step.dependOn(&skew.step);
    runUnitTests(b, test_step, tests, dev_bins, test_filter);

    const coverage_lib = addCoverage(b, tests, smoke_e2e, dev_bins);

    const atomicwrite_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/util/atomicwrite.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    atomicwrite_tests_mod.addImport("cbindings", core_cbindings_mod);
    const atomicwrite_tests = b.addTest(.{
        .root_module = atomicwrite_tests_mod,
        .use_llvm = dev.use_llvm,
        .use_lld = dev.use_lld,
    });
    const atomicwrite_test_step = b.step("test-atomicwrite", "Run atomic file replacement tests");
    atomicwrite_test_step.dependOn(&b.addRunArtifact(atomicwrite_tests).step);

    // GTK-free subset — `zig build test-core`. The full `test` step
    // above compiles the GUI, so on a host whose GTK is older than the
    // GUI requires (Ubuntu 22.04 ships 4.6 against the 4.16 the GUI
    // calls into) NOTHING is runnable, daemon logic included. This step
    // uses the same lean dependency set as `sketerm-mux` so the core is
    // always testable wherever the daemon itself builds.
    const coretests_mod = b.createModule(.{
        .root_source_file = b.path("src/tests_core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureCoreDeps(b, coretests_mod, core_cbindings_mod);
    coretests_mod.addImport("build_options", testOptionsModule(b, false, dev_facts, dev_bins));
    addVideo(b, coretests_mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (native_sck) addSckBackend(b, coretests_mod);
    if (have_vtenc) addVtEnc(b, coretests_mod);
    // test-core covers src/editor/syntax.zig, which is GTK-free but
    // tree-sitter-backed. This is the ONLY non-GUI module that gets the
    // C runtime — `mux`/`mux-portable` use configureCoreDeps WITHOUT it,
    // which is what keeps the daemon's link graph clean.
    addTreeSitter(b, coretests_mod, tree_sitter);
    // config.zig's drift test embeds docs/config.md, as in tests_mod.
    coretests_mod.addAnonymousImport("docs_config_md", .{ .root_source_file = b.path("docs/config.md") });
    addMcpToolsJson(b, coretests_mod);
    const coretests = b.addTest(.{
        .root_module = coretests_mod,
        .test_runner = sharedTestRunner(b, coretests_mod, dev),
        .filters = test_filter,
        .use_llvm = dev.use_llvm,
        .use_lld = dev.use_lld,
    });
    const core_test_step = b.step("test-core", "Run the GTK-free unit-test subset (no GUI toolchain needed)");
    core_test_step.dependOn(&test_roots.step);
    core_test_step.dependOn(&lint_errdefer.step);
    core_test_step.dependOn(&env_removal.step);
    core_test_step.dependOn(&zig16_builtins.step);
    if (test_filter.len == 0) core_test_step.dependOn(&skew.step);
    // `test` runs every one of these tests itself; what it cannot show is that
    // they build and link without GTK.
    const check_core_step = b.step("check-core", "Build the GTK-free unit tests without running them (`test` runs the same ones)");
    check_core_step.dependOn(&test_roots.step);
    check_core_step.dependOn(&lint_errdefer.step);
    check_core_step.dependOn(&env_removal.step);
    check_core_step.dependOn(&zig16_builtins.step);
    check_core_step.dependOn(&coretests.step);
    runUnitTests(b, core_test_step, coretests, dev_bins, test_filter);

    // Optional CEF browser helper — `zig build fetch-cef` / `zig build
    // web`. Strictly opt-in: nothing below is reachable from the default
    // step, the binary distribution is never downloaded unless the fetch
    // step is asked for by name, and the CEF headers are only translated
    // when that distribution is already on disk.
    const cef = addCef(b, target, optimize, strip, use_lld, have_opus, core_cbindings_mod, dev, dev_mux_exe, dev_bins, smoke_mcp_run, &.{ smoke_e2e_run, smoke_dragout_run }, &test_roots.step, &lint_errdefer.step, &env_removal.step, &zig16_builtins.step);

    if (has_egl) {
        const round = Round.init(b);
        for ([_]*std.Build.Step{ &test_roots.step, &lint_errdefer.step, &env_removal.step, &zig16_builtins.step }) |s| round.step.dependOn(s);
        round.ready("gui", &.{.{ "sketerm", dev_gui_exe }}, &.{});
        round.ready("mux", &.{.{ "sketerm-mux", dev_mux_exe }}, &.{});
        round.ready("mcp", &.{.{ "sketerm-mcp", dev_mcp_exe }}, &.{});
        round.ready("lsp-stub", &.{.{ "sketerm-lsp-stub", lsp_stub_exe }}, &.{});
        round.ready("unit", &.{.{ "unit-tests", tests }}, &.{});
        round.ready("check-core", &.{}, &.{&coretests.step});
        if (coverage_lib) |lib| round.ready("coverage", &.{.{ "libcoverage.so", lib }}, &.{});
        for ([_][]const u8{ "x86_64-linux-musl", "aarch64-macos" }) |triple| {
            const p = portableDaemon(b, triple, optimize, strip, test_llvm, portable_facts, dev_facts);
            round.ready(b.fmt("portable-{s}", .{triple}), &.{}, &.{ &p.daemon.step, &p.tests.step, &p.atomicwrite_tests.step });
        }
        const gui_rigs = dev.module(b, target, "src/smoke_rigs_gui.zig");
        configureSysDeps(b, gui_rigs, cbindings_mod);
        gui_rigs.addImport("build_options", dev.glib_opts);
        addVideo(b, gui_rigs);
        addEgl(gui_rigs, egl_mod);
        addTreeSitter(b, gui_rigs, tree_sitter);
        addShaderFiles(b, gui_rigs);
        round.ready("rigs-gui", &.{.{ "rigs-gui", dev.executable(b, "sketerm-rigs-gui", gui_rigs) }}, &.{});
        const core_rigs = dev.module(b, target, "src/smoke_rigs_core.zig");
        configureCoreDeps(b, core_rigs, core_cbindings_mod);
        core_rigs.addImport("build_options", dev.noglib_opts);
        addVideo(b, core_rigs);
        round.ready("rigs-core", &.{.{ "rigs-core", dev.executable(b, "sketerm-rigs-core", core_rigs) }}, &.{});
        if (cef) |w| {
            round.ready("webengine", &.{}, &.{w.install});
            round.ready("unit-web", &.{.{ "unit-web", w.tests }}, &.{});
            round.ready("unit-web-native", &.{ .{ "unit-web-loader", w.loader_tests }, .{ "unit-web-supervisor", w.supervisor_tests } }, &.{});
            round.ready("rigs-web", &.{.{ "rigs-web", w.rigs }}, &.{});
        }

        // Zig 0.16 has to compile the same tree. What a compile error can be is found
        // without writing a program, so nothing here asks for one (`-fno-emit-bin`).
        const check_all = b.step("check-all", "Look for compile errors in everything, writing no program (dist/round.py does so with the older Zig)");
        check_all.dependOn(&zig16_builtins.step);
        const roots = [_]?*std.Build.Step.Compile{ dev_gui_exe, dev_mux_exe, dev_mcp_exe, tests, coretests } ++
            if (cef) |w| [_]?*std.Build.Step.Compile{ w.helper, w.tests } else [_]?*std.Build.Step.Compile{ null, null };
        for (roots) |maybe| if (maybe) |r| check_all.dependOn(compilesOnly(b, r.name, r.root_module, r.kind, r.test_runner));
        for ([_]?*std.Build.Module{ gui_rigs, core_rigs, if (cef) |w| w.rigs.root_module else null }) |maybe|
            if (maybe) |mod| check_all.dependOn(compilesOnly(b, "rigs", mod, .exe, null));
    }
}

/// `zig build round-build`: everything dist/round.py runs, in one graph. It is
/// told of each program as soon as that one is built, so the first rigs run
/// while the last ones still compile.
const Round = struct {
    b: *std.Build,
    step: *std.Build.Step,
    only: []const u8,

    const Program = struct { []const u8, *std.Build.Step.Compile };

    fn init(b: *std.Build) Round {
        const whole = b.addSystemCommand(&.{ "python3", "-B" });
        whole.addFileArg(b.path("dist/round.py"));
        compat.passthruArgs(whole);
        whole.setCwd(b.path("."));
        whole.has_side_effects = true;
        b.step("round", "The whole round of tests, side by side, within 10 minutes (`-- --help` for its options)").dependOn(&whole.step);
        return .{
            .b = b,
            .step = b.step("round-build", "Build what dist/round.py runs (it starts this step itself)"),
            .only = b.option([]const u8, "round-only", "Build these programs of the round alone: gui,mux,rigs-core") orelse "",
        };
    }

    /// `programs` are linked into zig-out/dev-bin under their names.
    fn ready(r: Round, name: []const u8, programs: []const Program, needs: []const *std.Build.Step) void {
        if (r.only.len > 0) {
            var it = std.mem.tokenizeScalar(u8, r.only, ',');
            while (it.next()) |one| {
                if (std.mem.eql(u8, one, name)) break;
            } else return;
        }
        const run = r.b.addSystemCommand(&.{ "python3", "-B" });
        run.addFileArg(r.b.path("dist/round.py"));
        run.addArgs(&.{ "--ready", name });
        for (programs) |p| run.addPrefixedArtifactArg(r.b.fmt("{s}=", .{p[0]}), p[1]);
        for (needs) |s| run.step.dependOn(s);
        run.setCwd(r.b.path("."));
        run.has_side_effects = true;
        r.step.dependOn(&run.step);
    }
};

/// A compile step that writes no program: nothing asks it for one.
fn compilesOnly(b: *std.Build, name: []const u8, root: *std.Build.Module, kind: std.Build.Step.Compile.Kind, runner: ?std.Build.Step.Compile.TestRunner) *std.Build.Step {
    const exe = if (kind == .@"test")
        b.addTest(.{ .name = name, .root_module = root, .test_runner = runner, .use_llvm = false, .use_lld = false })
    else
        b.addExecutable(.{ .name = name, .root_module = root, .use_llvm = false, .use_lld = false });
    return &exe.step;
}

/// The shipped CRT shaders, embedded so that the GL rigs compile and run the
/// REAL files (data/ is outside the module root). The GPL-licensed ports get
/// into test programs only, which are never distributed (data/shaders/README).
fn addShaderFiles(b: *std.Build, mod: *std.Build.Module) void {
    for ([_][2][]const u8{
        .{ "crt_glsl", "crt" },
        .{ "crt_lottes_glsl", "crt-lottes" },
        .{ "crt_easymode_glsl", "crt-easymode" },
        .{ "zfast_crt_glsl", "zfast-crt" },
    }) |f| mod.addAnonymousImport(f[0], .{ .root_source_file = b.path(b.fmt("data/shaders/{s}.glsl", .{f[1]})) });
}

/// The static daemon for one `-Dportable-target` triple, and the two test
/// programs compiled (not run: the triple is mostly another machine's) for it.
const PortableDaemon = struct {
    daemon: *std.Build.Step.Compile,
    atomicwrite_tests: *std.Build.Step.Compile,
    tests: *std.Build.Step.Compile,
};

fn portableDaemon(
    b: *std.Build,
    triple: []const u8,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    test_llvm: bool,
    facts: OptionFacts,
    dev_facts: OptionFacts,
) PortableDaemon {
    const target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch
        @panic("bad -Dportable-target triple"));
    const cbindings = buildCoreCBindings(b, target, optimize);
    // The test roots take the dev backend wherever the self-hosted one
    // supports the triple.
    const dev_backend = !test_llvm and selfHostedBackend(target.result);
    const test_lld = !dev_backend and target.result.os.tag == .linux;
    // Compile the focused test root for every portable target. This analyzes
    // both the production and fault-injected syscall adapters without trying
    // to run a cross-compiled test binary on the build host.
    const atomicwrite_mod = b.createModule(.{
        .root_source_file = b.path("src/util/atomicwrite.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    atomicwrite_mod.addImport("cbindings", cbindings);
    const daemon_mod = b.createModule(.{
        .root_source_file = b.path("src/mux_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    configureShippableCoreDeps(b, daemon_mod, cbindings);
    daemon_mod.addImport("build_options", optionsModule(b, false, facts));
    var test_facts = facts;
    test_facts.commit = dev_facts.commit;
    test_facts.commit_date = dev_facts.commit_date;
    test_facts.commit_time = dev_facts.commit_time;
    test_facts.commit_count = dev_facts.commit_count;
    // The OS-specific process primitives (`platform.parentOf` and the
    // `sketerm mcp agents` walk over it) compiled for the portable target,
    // like atomicwrite above; nothing the daemon links reaches them.
    const tests_mod = b.createModule(.{
        .root_source_file = b.path("src/tests_portable.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureShippableCoreDeps(b, tests_mod, cbindings);
    tests_mod.addImport("build_options", optionsModule(b, false, test_facts));
    return .{
        .daemon = b.addExecutable(.{
            // Linux keeps `sketerm-mux-portable`; other OSes get a suffixed
            // name so a macOS cross build never clobbers the Linux artifact.
            .name = portable_targets.artifactNameForTriple(triple),
            .root_module = daemon_mod,
            // Keyed on the PORTABLE triple, not the host target — a
            // `-Dportable-target=aarch64-macos` cross build needs the
            // self-hosted Mach-O linker.
            .use_lld = target.result.os.tag == .linux,
        }),
        .atomicwrite_tests = b.addTest(.{ .root_module = atomicwrite_mod, .use_llvm = !dev_backend, .use_lld = test_lld }),
        .tests = b.addTest(.{ .root_module = tests_mod, .use_llvm = !dev_backend, .use_lld = test_lld }),
    };
}

/// How one family of artifacts compiles and links; `build` declares the
/// two families (release, dev) and says which artifact belongs to which.
const Profile = struct {
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    /// Null leaves the backend to Zig's default for the mode (LLVM for
    /// the release modes).
    use_llvm: ?bool,
    use_lld: bool,
    /// The C sources compiled into the profile's modules (stb, codec
    /// shims). Null is the mode's default.
    sanitize_c: ?std.zig.SanitizeC,
    glib_opts: *std.Build.Module,
    noglib_opts: *std.Build.Module,

    fn executable(p: Profile, b: *std.Build, name: []const u8, mod: *std.Build.Module) *std.Build.Step.Compile {
        return b.addExecutable(.{ .name = name, .root_module = mod, .use_llvm = p.use_llvm, .use_lld = p.use_lld });
    }

    /// A libc-linked module for one of the profile's executables.
    fn module(p: Profile, b: *std.Build, target: std.Build.ResolvedTarget, root: []const u8) *std.Build.Module {
        return b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = p.optimize,
            .sanitize_c = p.sanitize_c,
            .link_libc = true,
            .strip = p.strip,
        });
    }
};

/// The dev-profile binaries installed into `dir` for the rigs that exec
/// them by path (`src/smoke/bindir.zig`), one install step each.
const DevBins = struct {
    dir: std.Build.InstallDir,
    gui: *std.Build.Step,
    mux: *std.Build.Step,
    mcp: *std.Build.Step,
    lsp_stub: *std.Build.Step,

    /// Name `dir` on `run`'s argv (`--bin-dir`) and install `needs` first.
    fn drive(d: DevBins, run: *std.Build.Step.Run, needs: []const *std.Build.Step) void {
        for (needs) |s| run.step.dependOn(s);
        run.addArg("--bin-dir");
        compat.addInstalledDirArg(run, d.dir);
    }
};

/// A unit-test run autostarts THIS tree's daemon (`build_options.test_mux_bin`,
/// see `testOptionsModule`), never whatever `sketerm-mux` is on PATH: an
/// installed one predates the tree under test and once read the user's
/// config as a peer hub.
fn unitTestDaemon(run: *std.Build.Step.Run, d: DevBins) void {
    run.step.dependOn(d.mux);
}

/// src/test_runner.zig, which hands on to the compiler's own runner.
fn sharedTestRunner(b: *std.Build, tests_mod: *std.Build.Module, p: Profile) std.Build.Step.Compile.TestRunner {
    tests_mod.addAnonymousImport("standard_test_runner", .{ .root_source_file = compat.zigLibFile(b, "compiler/test_runner.zig") });
    // Where Zig's own code generator is young, the compiler's runner does not
    // speak to `zig build` (std.Build.addRunArtifact has the list).
    const simple = p.use_llvm == false and tests_mod.resolved_target.?.result.cpu.arch != .x86_64;
    return .{ .path = b.path("src/test_runner.zig"), .mode = if (simple) .simple else .server };
}

/// How many processes the unit tests are dealt over. Every fourth test goes to
/// the same one, so slow neighbours in a file are spread and nothing has to be
/// kept up to date; `-j` says how many of them run at a time.
const TEST_SHARES = 4;

fn runUnitTests(b: *std.Build, step: *std.Build.Step, tests: *std.Build.Step.Compile, d: DevBins, filter: []const []const u8) void {
    const shares: usize = if (filter.len == 0) TEST_SHARES else 1;
    for (1..shares + 1) |share| {
        const run = b.addRunArtifact(tests);
        if (tests.test_runner.?.mode == .simple) run.expectExitCode(0);
        if (shares > 1) run.addArg(b.fmt("--share={d}/{d}", .{ share, shares }));
        unitTestDaemon(run, d);
        step.dependOn(&run.step);
    }
}

/// `zig build coverage`: dist/coverage.py runs the unit tests and the window
/// rig as they are, with a library in them that marks the lines they reach.
/// Returns that library, which `dist/round.py --map` puts into every part.
fn addCoverage(b: *std.Build, unit: *std.Build.Step.Compile, rig: *std.Build.Step.Compile, d: DevBins) ?*std.Build.Step.Compile {
    const step = b.step("coverage", "Which lines the unit tests and the window rig run (Linux x86-64; see -Dcoverage)");
    const choice = b.option([]const u8, "coverage", "What `coverage` runs: unit, tests (unit, with each test's own lines), or parts of smoke-e2e like FILES,QUAKE (default: unit and every part)") orelse "";
    const host = b.graph.host.result;
    if (host.os.tag != .linux or host.cpu.arch != .x86_64) {
        step.dependOn(&b.addFail("coverage works on Linux x86-64 only").step);
        return null;
    }
    const lib_mod = b.createModule(.{ .target = b.graph.host, .optimize = Optimize.ReleaseFast, .link_libc = true });
    lib_mod.addCSourceFile(.{ .file = b.path("dist/coverage.c") });
    const lib = b.addLibrary(.{ .name = "coverage", .linkage = .dynamic, .root_module = lib_mod });

    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(b.path("dist/coverage.py"));
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.addArg("--lib");
    run.addArtifactArg(lib);
    run.addArg("--src");
    run.addDirectoryArg(b.path("src"));
    const each_test = std.mem.eql(u8, choice, "tests");
    const only_unit = each_test or std.mem.eql(u8, choice, "unit");
    if (only_unit or choice.len == 0) {
        run.addArg("--unit");
        run.addArtifactArg(unit);
    }
    if (each_test) run.addArg("--each-test");
    if (!only_unit) {
        run.addArg("--rig");
        run.addArtifactArg(rig);
        run.addArgs(&.{ "--parts", choice });
    }
    d.drive(run, if (only_unit) &.{d.mux} else &.{ d.gui, d.mux });
    step.dependOn(&run.step);
    return lib;
}

/// The commit and commit date dev-profile artifacts carry instead of git's.
const DEV_STAMP = "dev";

/// What `build_options` carries beside `glib` and the semver.
const OptionFacts = struct {
    commit: []const u8,
    commit_date: []const u8,
    /// The newest commit time in the history, unix seconds; 0 when git did not say or the artifact is not stamped.
    commit_time: i64,
    /// Twice the number of commits, one more with uncommitted changes.
    commit_count: i64,
    winstream_sck: bool,
    video: bool,
    video_av1enc: bool,
    vtenc: bool,
    audio_opus: bool,
    dmabuf_import: bool,
};

/// One `build_options` module. `glib` tells pty.zig whether a GLib main
/// loop exists (GUI) or not (sketerm-mux, which must not link glib); WebM
/// app recording (util/videorec.zig) links libvpx, so it follows `glib`
/// and every noglib artifact records GIF and says so in capabilities.
fn optionsModule(b: *std.Build, glib: bool, f: OptionFacts) *std.Build.Module {
    const o = b.addOptions();
    addFactOptions(o, glib, f);
    return o.createModule();
}

/// `optionsModule` plus `test_mux_bin`: the dev `sketerm-mux` installed into
/// `d.dir`, which `selfexec.binOverride` spawns from the unit-test binaries.
fn testOptionsModule(b: *std.Build, glib: bool, f: OptionFacts, d: DevBins) *std.Build.Module {
    const o = b.addOptions();
    addFactOptions(o, glib, f);
    compat.addInstalledPathOption(o, "test_mux_bin", d.dir, "sketerm-mux");
    return o.createModule();
}

fn addFactOptions(o: *std.Build.Step.Options, glib: bool, f: OptionFacts) void {
    o.addOption(bool, "glib", glib);
    o.addOption([]const u8, "version", semver);
    o.addOption([]const u8, "commit", f.commit);
    o.addOption([]const u8, "commit_date", f.commit_date);
    o.addOption(i64, "commit_time", f.commit_time);
    o.addOption(i64, "commit_count", f.commit_count);
    o.addOption(bool, "winstream_sck", f.winstream_sck);
    o.addOption(bool, "video", f.video);
    o.addOption(bool, "video_av1enc", f.video_av1enc);
    o.addOption(bool, "vtenc", f.vtenc);
    o.addOption(bool, "audio_opus", f.audio_opus);
    o.addOption(bool, "dmabuf_import", f.dmabuf_import);
    o.addOption(bool, "webm_rec", glib);
}

/// What the GUI, sketerm-mux and sketerm-mcp are built from in either profile.
const BinDeps = struct {
    target: std.Build.ResolvedTarget,
    cbindings: *std.Build.Module,
    core_cbindings: *std.Build.Module,
    tree_sitter: TreeSitter,
    native_sck: bool,
    native_macos: bool,
    have_vtenc: bool,
};

/// The `sketerm` GUI (plus its `cli`/`ssh`/`mux`/`mcp` subcommands).
fn guiExe(b: *std.Build, d: BinDeps, p: Profile) *std.Build.Step.Compile {
    const mod = p.module(b, d.target, "src/main.zig");
    configureSysDeps(b, mod, d.cbindings);
    mod.addImport("build_options", p.glib_opts);
    addVideo(b, mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    addMcpToolsJson(b, mod);
    // NSAccessibility bridge (live on macOS: GTK4 has no NSAccessibility
    // backend, so every pane hangs an element on the window's content
    // view through a11y/nsax.zig). main.zig force-includes nsax.zig on
    // macOS so its export callbacks are present for the shim to resolve.
    if (d.native_macos) addNsaxBridge(b, mod);
    if (d.have_vtenc) addVtEnc(b, mod); // VideoToolbox H.264 encode (macOS)
    addTreeSitter(b, mod, d.tree_sitter); // editor syntax highlighting (GUI only)
    return p.executable(b, "sketerm", mod);
}

/// The sketerm-mux session daemon. LEAN dependency set: terminal core
/// only (libc + fribidi + vendored stb), no GTK; the whole point is
/// scp-ing one binary to a server. The cbindings module is imported for
/// libc/fribidi decls; unused GTK externs are never referenced so nothing
/// GTK gets linked.
fn muxExe(b: *std.Build, d: BinDeps, p: Profile) *std.Build.Step.Compile {
    const mod = p.module(b, d.target, "src/mux_main.zig");
    configureCoreDeps(b, mod, d.core_cbindings);
    mod.addImport("build_options", p.noglib_opts);
    addVideo(b, mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    if (d.native_sck) addSckBackend(b, mod);
    if (d.have_vtenc) addVtEnc(b, mod); // daemon-side VideoToolbox encode (macOS)
    return p.executable(b, "sketerm-mux", mod);
}

/// The GTK-free MCP server: the portable daemon's dependency set, so
/// `sketerm mcp`'s headless terminal/app/web tools run anywhere
/// sketerm-mux does.
fn mcpExe(b: *std.Build, d: BinDeps, p: Profile) *std.Build.Step.Compile {
    const mod = p.module(b, d.target, "src/mcp_main.zig");
    configureShippableCoreDeps(b, mod, d.core_cbindings);
    mod.addImport("build_options", p.noglib_opts);
    addVideo(b, mod); // runtime-loaded video codec shims (no-op without -Dvideo)
    addMcpToolsJson(b, mod);
    return p.executable(b, "sketerm-mcp", mod);
}

/// Pinned CEF binary distribution ("minimal" distro). SINGLE source of
/// truth: the download URL, the cache directory, the translated
/// bindings and the linked engine all derive from it. Bumping CEF is
/// this one line plus the per-platform checksums and a `zig build
/// fetch-cef`.
const CEF_VERSION = "151.3.16+gbe1e15d+chromium-151.0.7922.109";

/// SHA-256 of the "minimal" tarball for CEF_VERSION, per CDN platform,
/// checked after download. Each was cross-checked once against the
/// SHA-1 the CDN's index.json publishes for the same file; bump them
/// together with CEF_VERSION.
const CEF_SHA256_LINUX64 = "eaeb313e6039de464855893d287c4d5eb4ec7126978ea83c6164bf4a23dc017a";
const CEF_SHA256_MACOSARM64 = "80e6d586fc683a13002d49b913f7b71d01866b7619bec759e5b302b9d53e6995";

/// The distro-packaged CEF, probed when no cached distribution and no
/// explicit `-Dcef-include`/`-Dcef-lib` is available.
///
/// These are the SAME two paths (and the same "usable" test: a
/// `<include>/include/capi/cef_app_capi.h` plus a `<lib>/libcef.so`)
/// that `dist/install.sh`'s `probe_web` defaults to and that
/// `dist/PKGBUILD` passes as literals, so build.zig, the installer and
/// the package all agree on what "the system CEF" means.
const SYSTEM_CEF_INCLUDE = "/usr/include/cef";
const SYSTEM_CEF_LIB = "/usr/lib/cef";

/// The CDN platform slug and the checksum for a build target.
///
/// macOS is arm64-only here deliberately: `macosx64` exists on the CDN
/// but nothing in this project has ever run on an Intel Mac, and a pin
/// nobody verifies is worse than an honest refusal.
fn cefPlatform(target: std.Target) ?struct { slug: []const u8, sha256: []const u8 } {
    if (target.os.tag == .linux and target.cpu.arch == .x86_64)
        return .{ .slug = "linux64", .sha256 = CEF_SHA256_LINUX64 };
    if (target.os.tag == .macos and target.cpu.arch == .aarch64)
        return .{ .slug = "macosarm64", .sha256 = CEF_SHA256_MACOSARM64 };
    return null;
}

/// The REAL uBlock Origin build smoke-web stage 35 measures against.
///
/// A fixture of our own can only prove that our own code paths run;
/// only the shipped extension can prove that uBO's module graph, its
/// Port traffic and its filter engine survive contact with this host.
/// Pinned by version AND checksum, and fetched by `zig build
/// fetch-webext-fixtures` — never by `zig build smoke-web`, which must
/// not touch the network. Stage 35b reports itself SKIPPED when the file
/// is absent instead of failing, exactly as stage 24 reports a host with
/// no GPU.
const UBO_VERSION = "1.73.0";
const UBO_URL = "https://addons.mozilla.org/firefox/downloads/file/4940584/ublock_origin-1.73.0.xpi";
const UBO_SHA256 = "bccc51a773150af4af6e1fd62c7bfdeb7238b79ff2381b998fa9f2e38f64786a";

/// Register the optional CEF acquisition step and the `sketerm-webengine`
/// helper it feeds.
///
/// Two hard rules shape this function. (1) A plain `zig build` must
/// never touch the network nor translate a CEF header, so the only
/// unconditional work here is one or two `access()` calls — the download
/// lives behind `fetch-cef`, and the TranslateC step + executable are
/// only CONFIGURED when the distribution is already unpacked. (2) When
/// it is absent, `zig build web` must still exist and say what to run,
/// which is what the `addFail` branch is for; every other step is
/// unaffected either way.
fn addCef(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    use_lld: bool,
    have_opus: bool,
    core_cbindings_mod: *std.Build.Module,
    /// The rigs, their sketerm-mux/sketerm-mcp and the helper's unit
    /// tests build on it; the helper itself is release (`web` installs it).
    dev: Profile,
    dev_mux_exe: *std.Build.Step.Compile,
    dev_bins: DevBins,
    smoke_mcp_run: *std.Build.Step.Run,
    /// Rigs that run the helper out of `zig-out/bin`: they install a fresh
    /// one first, or they silently test the last `zig build web`.
    helper_runs: []const *std.Build.Step.Run,
    test_roots: *std.Build.Step,
    lint_errdefer: *std.Build.Step,
    env_removal: *std.Build.Step,
    zig16_builtins: *std.Build.Step,
) ?CefPrograms {
    // Default cache location, XDG-correct: $XDG_CACHE_HOME/sketerm/cef/
    // <version>/ (~/.cache/... when unset). Version-scoped so several
    // pinned distributions can coexist and a bump never half-overwrites
    // the previous one.
    const default_root = if (b.graph.environ_map.get("XDG_CACHE_HOME")) |xdg|
        b.fmt("{s}/sketerm/cef/{s}", .{ xdg, CEF_VERSION })
    else if (b.graph.environ_map.get("HOME")) |home|
        b.fmt("{s}/.cache/sketerm/cef/{s}", .{ home, CEF_VERSION })
    else
        b.fmt("{s}/.zig-cache/cef/{s}", .{ compat.rootPath(b), CEF_VERSION });
    const root_opt = b.option(
        []const u8,
        "cef-root",
        "unpacked CEF binary distribution to build sketerm-webengine against (default: $XDG_CACHE_HOME/sketerm/cef/<pinned version>)",
    );
    const cef_root = root_opt orelse default_root;
    // A downloaded distribution keeps headers and libraries in one
    // tree (<root>/include, <root>/Release); a DISTRO-PACKAGED CEF
    // splits them (/usr/include/cef, /usr/lib/cef). Both are supported
    // by overriding the two halves independently — which is how the
    // Arch package builds against `cef` instead of shipping 300MB of
    // its own Chromium.
    const include_opt = b.option(
        []const u8,
        "cef-include",
        "directory whose include/capi/*.h are the CEF headers (default: <cef-root>, then the system install)",
    );
    const lib_opt = b.option(
        []const u8,
        "cef-lib",
        "directory holding libcef.so and its .pak/icudtl.dat siblings (default: <cef-root>/Release, then the system install)",
    );

    // `+` is not URL-safe in a path segment; the CDN serves the encoded
    // form. Everything else in a CEF version string already is.
    var url_version: std.ArrayList(u8) = .empty;
    for (CEF_VERSION) |ch| {
        if (ch == '+') {
            url_version.appendSlice(b.allocator, "%2B") catch @panic("OOM");
        } else {
            url_version.append(b.allocator, ch) catch @panic("OOM");
        }
    }
    // The CDN slug for THIS target. A platform with no pin gets a
    // `web` step that says so rather than a build that half-works.
    const cef_plat = cefPlatform(target.result);
    const is_mac_cef = target.result.os.tag == .macos;
    const url = b.fmt(
        "https://cef-builds.spotifycdn.com/cef_binary_{s}_{s}_minimal.tar.bz2",
        .{ url_version.items, if (cef_plat) |p| p.slug else "linux64" },
    );

    // curl + tar rather than Zig code: the fetch is a developer-invoked
    // one-off, and shelling out keeps resume/retry/decompression out of
    // build.zig. Unpacks to a sibling `.tmp` and renames, so an aborted
    // download can never leave a half-distribution that later looks
    // cached.
    const fetch = b.addSystemCommand(&.{
        "sh", "-c",
        \\set -eu
        \\root="$1"; url="$2"; sum="$3"; kind="$4"
        \\fw="Chromium Embedded Framework"
        \\if [ "$kind" = mac ]; then
        \\  marker="$root/Release/$fw.framework/$fw"
        \\else
        \\  marker="$root/Release/libcef.so"
        \\fi
        \\if [ -e "$marker" ]; then
        \\  echo "cef: already present at $root"
        \\  exit 0
        \\fi
        \\tmp="$root.tmp"
        \\rm -rf "$tmp"
        \\mkdir -p "$tmp"
        \\echo "cef: downloading $url"
        \\curl -fL --retry 3 -o "$tmp/cef.tar.bz2" "$url"
        \\# sha256sum is coreutils; macOS ships `shasum -a 256`. Pick
        \\# whichever exists rather than making coreutils a build dep.
        \\if command -v sha256sum >/dev/null 2>&1; then
        \\  echo "$sum  $tmp/cef.tar.bz2" | sha256sum -c - >/dev/null || bad=1
        \\else
        \\  echo "$sum  $tmp/cef.tar.bz2" | shasum -a 256 -c - >/dev/null || bad=1
        \\fi
        \\if [ "${bad:-0}" = 1 ]; then
        \\  echo "cef: SHA-256 mismatch, refusing to unpack" >&2
        \\  rm -rf "$tmp"; exit 1
        \\fi
        \\tar -xjf "$tmp/cef.tar.bz2" -C "$tmp" --strip-components=1
        \\rm -f "$tmp/cef.tar.bz2"
        \\if [ "$kind" = mac ]; then
        \\  # macOS ships everything INSIDE the framework already —
        \\  # there is no top-level Resources/ to flatten. What it does
        \\  # need is the VERSIONED bundle layout: macOS 26 / Xcode 26
        \\  # reject a flat framework, and CEF's README documents the
        \\  # relative-symlink shape below as the fix.
        \\  d="$tmp/Release/$fw.framework"
        \\  mkdir -p "$d/Versions/A"
        \\  for item in "$fw" Libraries Resources; do
        \\    [ -e "$d/$item" ] || continue
        \\    mv "$d/$item" "$d/Versions/A/$item"
        \\    ln -s "Versions/Current/$item" "$d/$item"
        \\  done
        \\  ln -s A "$d/Versions/Current"
        \\else
        \\  # icudtl.dat, the .pak files and locales/ are looked up NEXT
        \\  # TO libcef.so — CefSettings.resources_dir_path does NOT
        \\  # redirect the icudtl probe. Flattening Resources/* into
        \\  # Release/ is the standard CEF deploy layout and is
        \\  # required, not a shortcut.
        \\  cp -a "$tmp/Resources/." "$tmp/Release/"
        \\fi
        \\rm -rf "$root"
        \\mv "$tmp" "$root"
        \\echo "cef: installed at $root"
        ,
        "sh",
    });
    fetch.addArg(cef_root);
    fetch.addArg(url);
    fetch.addArg(if (cef_plat) |p| p.sha256 else CEF_SHA256_LINUX64);
    fetch.addArg(if (is_mac_cef) "mac" else "elf");
    // Produces no build output the graph can hash; without this the Run
    // step would be cached away and a deleted cache never re-fetched.
    fetch.has_side_effects = true;
    const fetch_step = b.step("fetch-cef", b.fmt("Download the pinned CEF binary distribution ({s}) into the build cache", .{CEF_VERSION}));
    fetch_step.dependOn(&fetch.step);

    // The real-extension fixture for smoke-web stage 35. Same shape as
    // fetch-cef and for the same reasons: developer-invoked, checksum
    // pinned, never reached by a plain build or by the smoke run itself.
    const ubo_dir = if (b.graph.environ_map.get("XDG_CACHE_HOME")) |xdg|
        b.fmt("{s}/sketerm/webext-fixtures", .{xdg})
    else if (b.graph.environ_map.get("HOME")) |home|
        b.fmt("{s}/.cache/sketerm/webext-fixtures", .{home})
    else
        b.fmt("{s}/.zig-cache/webext-fixtures", .{compat.rootPath(b)});
    const ubo_xpi = b.fmt("{s}/ublock_origin-{s}.xpi", .{ ubo_dir, UBO_VERSION });
    const fetch_ext = b.addSystemCommand(&.{
        "sh", "-c",
        \\set -eu
        \\out="$1"; url="$2"; sum="$3"
        \\if [ -e "$out" ]; then
        \\  echo "webext-fixtures: already present at $out"
        \\  exit 0
        \\fi
        \\mkdir -p "$(dirname "$out")"
        \\echo "webext-fixtures: downloading $url"
        \\curl -fL --retry 3 -o "$out.tmp" "$url"
        \\echo "$sum  $out.tmp" | sha256sum -c - >/dev/null || {
        \\  echo "webext-fixtures: SHA-256 mismatch, refusing to keep it" >&2
        \\  rm -f "$out.tmp"; exit 1
        \\}
        \\mv "$out.tmp" "$out"
        \\echo "webext-fixtures: installed $out"
        ,
        "sh",
    });
    fetch_ext.addArg(ubo_xpi);
    fetch_ext.addArg(UBO_URL);
    fetch_ext.addArg(UBO_SHA256);
    fetch_ext.has_side_effects = true;
    const fetch_ext_step = b.step(
        "fetch-webext-fixtures",
        b.fmt("Download the real uBlock Origin {s} XPI smoke-web stage 35 measures against", .{UBO_VERSION}),
    );
    fetch_ext_step.dependOn(&fetch_ext.step);

    const web_step = b.step("web", "Build sketerm-webengine, the CEF browser helper (needs `zig build fetch-cef`)");
    const test_web_step = b.step("test-web", "Run CEF-gated browser-helper unit tests");
    test_web_step.dependOn(test_roots);
    test_web_step.dependOn(lint_errdefer);
    test_web_step.dependOn(env_removal);
    test_web_step.dependOn(zig16_builtins);
    const smoke_web_step = b.step("smoke-web", "browser-helper end-to-end smoke (headless)");
    const bench_wreq_step = b.step("bench-webreq", "Blocking-webRequest added-latency benchmark (real helper, real page)");
    const native_untrusted_step = if (target.result.os.tag == .linux)
        b.step("test-web-untrusted-native", "Run restricted-loader and cleanup-supervisor native C tests (Linux, needs CEF)")
    else
        null;
    const smoke_untrusted_step = if (target.result.os.tag == .linux)
        b.step("smoke-web-untrusted", "Run the full restricted-browser Python suite against fresh helper/MCP artifacts (Linux)")
    else
        null;
    const smoke_public_step = if (target.result.os.tag == .linux)
        b.step("smoke-web-public", "Check policy.public_subresources end to end against public and private addresses in network namespaces (Linux)")
    else
        null;
    if (target.result.os.tag == .linux) {
        const rig = b.addSystemCommand(&.{ "python3", "-B" });
        rig.addFileArg(b.path("dist/test-web-untrusted.py"));
        rig.addArg("--rig-only");
        rig.has_side_effects = true;
        const rig_step = b.step("test-web-untrusted-rig", "Run restricted-browser fixture/RPC/PID rig tests only (Linux, no browser)");
        rig_step.dependOn(&rig.step);
    }

    // The engine binary this platform actually ships: an ELF shared
    // object on Linux, an unversioned framework bundle on macOS.
    const cef_binary_rel = if (is_mac_cef)
        "Chromium Embedded Framework.framework/Chromium Embedded Framework"
    else
        "libcef.so";

    // Where the cached distribution WOULD be, before any fallback: the
    // two halves are overridable independently because a downloaded
    // distribution keeps them in one tree while a distro package splits
    // them.
    const cache_include = include_opt orelse cef_root;
    const cache_lib = lib_opt orelse b.fmt("{s}/Release", .{cef_root});
    // An explicit path is the answer, right or wrong: a caller that
    // named a CEF gets a hard error about THAT CEF rather than a silent
    // redirection to some other one. Packaging depends on this —
    // `dist/PKGBUILD` pins the distro locations as literals precisely so
    // the build cannot be pointed elsewhere.
    const cef_explicit = root_opt != null or include_opt != null or lib_opt != null;

    // Probe the two halves separately: a split system install has no
    // Release dir at all, and a header-only hit would fail at link.
    const Probe = struct {
        fn usable(bb: *std.Build, inc: []const u8, lib: []const u8, bin_rel: []const u8) bool {
            std.Io.Dir.accessAbsolute(bb.graph.io, bb.fmt("{s}/{s}", .{ lib, bin_rel }), .{}) catch return false;
            std.Io.Dir.accessAbsolute(bb.graph.io, bb.fmt("{s}/include/capi/cef_app_capi.h", .{inc}), .{}) catch return false;
            return true;
        }
    };

    // Selection order: explicit options / cached distribution first, then
    // the SYSTEM install the installer already probes. Without the
    // fallback an isolated or empty XDG_CACHE_HOME made every CEF-gated
    // step fail on a host that has a perfectly good `/usr/lib/cef` — the
    // one the Arch package links against.
    var include_root = cache_include;
    var release_dir = cache_lib;
    var used_system = false;
    const have_cef = blk: {
        if (cef_plat == null) break :blk false;
        if (Probe.usable(b, cache_include, cache_lib, cef_binary_rel)) break :blk true;
        if (cef_explicit or is_mac_cef) break :blk false;
        if (!Probe.usable(b, SYSTEM_CEF_INCLUDE, SYSTEM_CEF_LIB, cef_binary_rel)) break :blk false;
        include_root = SYSTEM_CEF_INCLUDE;
        release_dir = SYSTEM_CEF_LIB;
        used_system = true;
        break :blk true;
    };
    // Only the fallback is announced: the cached distribution is the
    // documented default and a line on every plain `zig build` would be
    // noise, while linking against a CEF the caller never named is worth
    // exactly one line.
    if (used_system) {
        std.debug.print("cef: using system install {s} (headers) + {s} (libcef.so); no cached distribution at {s}\n", .{
            include_root, release_dir, cache_lib,
        });
    }
    if (!have_cef) {
        const missing = if (cef_plat == null) b.addFail(b.fmt(
            "no pinned CEF distribution for {s}-{s} — the browser helper is Linux x86_64 and macOS arm64 only",
            .{ @tagName(target.result.cpu.arch), @tagName(target.result.os.tag) },
        )) else b.addFail(b.fmt(
            "no usable CEF at {s} ({s}) + {s} (headers){s} — run `zig build fetch-cef`, " ++
                "or point -Dcef-include=/-Dcef-lib= at a system install (e.g. " ++
                SYSTEM_CEF_INCLUDE ++ " and " ++ SYSTEM_CEF_LIB ++ ")",
            .{
                release_dir,
                cef_binary_rel,
                include_root,
                if (cef_explicit or is_mac_cef) "" else " and none at " ++ SYSTEM_CEF_INCLUDE ++ " + " ++ SYSTEM_CEF_LIB,
            },
        ));
        web_step.dependOn(&missing.step);
        test_web_step.dependOn(&missing.step);
        smoke_web_step.dependOn(&missing.step);
        bench_wreq_step.dependOn(&missing.step);
        if (native_untrusted_step) |step| step.dependOn(&missing.step);
        if (smoke_untrusted_step) |step| step.dependOn(&missing.step);
        if (smoke_public_step) |step| step.dependOn(&missing.step);
        return null;
    }

    // The spike proved this header set translates clean, so unlike the
    // GTK/core roots there is no sed fixup pass here. `-I` is the
    // distribution root because CEF's headers include each other as
    // "include/capi/...".
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("vendor/cef_root.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // macOS SDKs before Xcode 14.3 ship no <uchar.h>, and CEF's
    // cef_string_types.h only guards that include behind `#ifdef
    // __clang__` — which Aro does not define, so it takes the
    // unconditional branch and fails on a Command Line Tools SDK.
    // Shim FIRST so it shadows nothing on a host that has the real one.
    if (is_mac_cef) tc.addIncludePath(b.path("vendor/aro_shims/cef"));
    tc.addIncludePath(.{ .cwd_relative = include_root });
    const cef_mod = tc.createModule();

    // Rooted at src/ (see src/webengine.zig): the helper's own code is
    // all under src/web/, but a module cannot import above its root
    // directory and the helper legitimately shares libc-only helpers
    // with the daemon and the GUI.
    const web_mod = b.createModule(.{
        .root_source_file = b.path("src/webengine.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    web_mod.addImport("cef", cef_mod);
    // libc decls only (sockets, poll, mmap): the helper is GTK-free by
    // the same rule the daemon follows, and the fribidi/stb declarations
    // this module also carries are never referenced, so nothing extra
    // links.
    web_mod.addImport("cbindings", core_cbindings_mod);
    web_mod.addIncludePath(.{ .cwd_relative = include_root });
    web_mod.addCSourceFile(.{
        .file = b.path("vendor/web_untrusted.c"),
        .flags = &.{ "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror" },
    });
    web_mod.addCSourceFile(.{
        .file = b.path("vendor/web_supervisor.c"),
        .flags = &.{ "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror" },
    });
    // Raw-deflate codec for inline frames (frames-inline): the same
    // pure-std module pool updates on the native app pipe use. A named
    // module because src/wlhost/ sits outside the helper's module root.
    web_mod.addImport("zpool", b.createModule(.{
        .root_source_file = b.path("src/wlhost/zpool.zig"),
        .target = target,
        .optimize = optimize,
    }));
    // `cef_release_dir` is what the LD_PRELOAD re-exec points at — the
    // helper must preload the SAME libcef.so it linked against, so the
    // path belongs to the build, not to a runtime search.
    // Where libcef.so will LIVE when the helper runs, which is not
    // where it lives when the helper links: a package builds against
    // the cached distribution and ships the runtime under /usr/lib.
    // Both the rpath and the LD_PRELOAD path follow this one.
    const runtime_dir = b.option(
        []const u8,
        "cef-runtime-dir",
        "directory holding libcef.so at RUN time (packaging; default: the build-time Release dir)",
    ) orelse release_dir;
    const web_opts = b.addOptions();
    web_opts.addOption([]const u8, "version", semver);
    web_opts.addOption([]const u8, "cef_release_dir", runtime_dir);
    // Stream audio (web-stream + stream-audio) reuses mux/opuscodec.zig,
    // which probes libopus at runtime: nothing new is linked.
    web_opts.addOption(bool, "audio_opus", have_opus);
    // Encoded watch frames (frames-encoded) reuse wlhost/surfenc.zig:
    // pixcodec needs the vendored zstd, and the video route the same
    // runtime-loaded codec shims as every other target, so CEF stays the
    // only library this binary links. VideoToolbox is not wired here; a
    // macOS helper encodes lossless unless x264 is loadable.
    web_opts.addOption(bool, "video", video_cfg.enabled);
    web_opts.addOption(bool, "video_av1enc", video_cfg.av1enc);
    web_opts.addOption(bool, "vtenc", false);
    const web_opts_mod = web_opts.createModule();
    web_mod.addImport("build_options", web_opts_mod);
    addZstd(b, web_mod);
    addVideo(b, web_mod);
    if (is_mac_cef) {
        // macOS links the framework DIRECTLY, and the framework's own
        // install name is what makes that work:
        //
        //   @executable_path/../Frameworks/Chromium Embedded Framework
        //       .framework/Chromium Embedded Framework
        //
        // That path is relative to the executable, and it is EXACTLY
        // the layout a macOS bundle already has (`Contents/MacOS/exe`
        // beside `Contents/Frameworks/`). So one binary works both
        // from a bundle and from `zig-out/bin/` with the framework
        // staged at `zig-out/Frameworks/` — see the install step below.
        //
        // CEF's README advises loading the framework dynamically
        // instead (`cef_load_library`, via `libcef_dll_dylib.cc`). That
        // route was tried first and abandoned for a toolchain reason,
        // recorded here so nobody re-treads it: the wrapper is C++, its
        // capi includes pull in <cstring>, and Zig 0.16 cannot supply
        // C++ headers here — its BUNDLED libc++ fails to compile
        // against a current macOS SDK (`INFINITY` undeclared in
        // __random/clamp_to_integral.h), while the SDK's own libc++
        // headers refuse to be used out of Zig's include order
        // ("<cstring> tried including <string.h> but didn't find
        // libc++'s"). Direct linking needs no C++ translation unit at
        // all. The cost is that the helper is not relocatable away from
        // its framework — which it never was on Linux either (it needs
        // the .pak/icudtl.dat siblings there).
        web_mod.addFrameworkPath(.{ .cwd_relative = release_dir });
        web_mod.linkFramework("Chromium Embedded Framework", .{});
        // CEF's macOS message pump runs on Cocoa's run loop, so the
        // helper needs an NSApplication (implementing CefAppProtocol)
        // before cef_initialize — without one it starts, spawns its
        // children, and then never finishes a navigation. See the file.
        web_mod.addCSourceFile(.{
            .file = b.path("src/web/mac_app.m"),
            .flags = &.{ "-fobjc-arc", "-fno-sanitize=undefined" },
        });
        web_mod.linkFramework("Cocoa", .{});
    } else {
        web_mod.addLibraryPath(.{ .cwd_relative = release_dir });
        web_mod.linkSystemLibrary("cef", .{});
        // libcef.so is not on the loader's search path; the helper is
        // not relocatable anyway (it needs the .pak/icudtl.dat next to
        // the lib).
        web_mod.addRPath(.{ .cwd_relative = runtime_dir });
    }
    // KNOWN CONSTRAINT, harmless for this stub: Zig emits libc BEFORE
    // libcef in DT_NEEDED no matter the CLI order, and libcef's zygote
    // resolves dlsym(RTLD_NEXT, "close") — which then misses and aborts
    // with SIGTRAP "close symbol missing". It only bites once a browser
    // process is actually spawned, so the stub (which merely reads the
    // API hash) runs fine. The helper will re-exec itself with
    // LD_PRELOAD=<Release>/libcef.so to fix the resolution order;
    // implementation comes with the helper.
    const web_exe = b.addExecutable(.{
        // "sketerm-webengine", not "sketerm-web": the latter is the
        // GUI's identity hardlink (Plasma groups taskbar entries by
        // process, so `sketerm web` needs a distinct argv0 like
        // `sketerm-files` has). The engine helper is internal.
        .name = "sketerm-webengine",
        .root_module = web_mod,
        .use_lld = use_lld,
    });
    const web_tests = b.addTest(.{
        .root_module = web_mod,
        .use_llvm = dev.use_llvm,
        .use_lld = dev.use_lld,
    });
    const run_web_tests = b.addRunArtifact(web_tests);
    // The framework's install name is relative to an app bundle, and a test
    // binary is in none.
    if (is_mac_cef) run_web_tests.setEnvironmentVariable("DYLD_FRAMEWORK_PATH", release_dir);
    test_web_step.dependOn(&run_web_tests.step);
    // Installed by the `web` step only — never by `b.installArtifact`,
    // which would drag CEF into the default build.
    const web_install = b.addInstallArtifact(web_exe, .{});
    web_step.dependOn(&web_install.step);
    for (helper_runs) |run| run.step.dependOn(&web_install.step);

    var native_tests: ?[2]*std.Build.Step.Compile = null;
    if (native_untrusted_step) |step| {
        // Keep C assertions active even when the surrounding build is ReleaseFast.
        const flags = &.{ "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-UNDEBUG" };
        const loader_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        loader_mod.addIncludePath(.{ .cwd_relative = include_root });
        loader_mod.addCSourceFile(.{ .file = b.path("dist/test-web-untrusted.c"), .flags = flags });
        loader_mod.addLibraryPath(.{ .cwd_relative = release_dir });
        loader_mod.addRPath(.{ .cwd_relative = runtime_dir });
        for ([_][]const u8{ "cef", "dl", "pthread", "z", "ssl", "crypto" }) |lib| loader_mod.linkSystemLibrary(lib, .{});
        const loader = b.addExecutable(.{ .name = "test-web-untrusted-native", .root_module = loader_mod, .use_lld = use_lld });
        loader.rdynamic = true; // The DNS cancellation fixture interposes getaddrinfo.
        const loader_run = b.addRunArtifact(loader);
        loader_run.has_side_effects = true;
        step.dependOn(&loader_run.step);

        const supervisor_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        supervisor_mod.addCSourceFile(.{ .file = b.path("dist/test-web-supervisor.c"), .flags = flags });
        supervisor_mod.addCSourceFile(.{ .file = b.path("vendor/web_supervisor.c"), .flags = flags });
        const supervisor = b.addExecutable(.{ .name = "test-web-supervisor", .root_module = supervisor_mod, .use_lld = use_lld });
        const supervisor_run = b.addRunArtifact(supervisor);
        supervisor_run.has_side_effects = true;
        step.dependOn(&supervisor_run.step);
        test_web_step.dependOn(step);
        native_tests = .{ loader, supervisor };
    }
    if (smoke_untrusted_step) |step| {
        // No setEnvironmentVariable here: Zig 0.17 keeps the whole environment of the run that
        // configured the build with it, so a test picked once stayed picked in every later run.
        const smoke = b.addSystemCommand(&.{"bash"});
        smoke.addFileArg(b.path("dist/test-web-untrusted-netns.sh"));
        dev_bins.drive(smoke, &.{ dev_bins.mcp, dev_bins.mux });
        smoke.addArg("--helper");
        smoke.addArtifactArg(web_exe);
        smoke.has_side_effects = true;
        const acks = b.addSystemCommand(&.{ "python3", "-B" });
        acks.addFileArg(b.path("dist/test-web-untrusted-acks.py"));
        dev_bins.drive(acks, &.{ dev_bins.mcp, dev_bins.mux });
        acks.addArg("--helper");
        acks.addArtifactArg(web_exe);
        acks.has_side_effects = true;
        acks.step.dependOn(&smoke.step);
        step.dependOn(&acks.step);
    }

    if (smoke_public_step) |step| {
        const smoke = b.addSystemCommand(&.{ "python3", "-B" });
        smoke.addFileArg(b.path("dist/test-web-public.py"));
        dev_bins.drive(smoke, &.{ dev_bins.mcp, dev_bins.mux });
        smoke.addArg("--helper");
        smoke.addArtifactArg(web_exe);
        smoke.has_side_effects = true;
        step.dependOn(&smoke.step);
    }

    // macOS: the bare executable in `zig-out/bin/` CANNOT RUN. Chromium
    // resolves icudtl.dat and its .pak files through the framework
    // BUNDLE, which it only finds from a bundled main executable
    // ("icudtl.dat not found in bundle", then cef_initialize fails),
    // and it launches renderer/GPU/network children from a separate
    // helper .app rather than by re-executing us. So the real artifact
    // on this platform is `zig-out/sketerm-webengine.app`, assembled
    // here; every piece of it answers a failure documented in the
    // script. The loose binary is left in place as the thing the
    // bundle is built FROM, not as something to run.
    const mac_bundle = b.addSystemCommand(&.{"dist/macos-bundle.sh"});
    if (is_mac_cef) {
        compat.addInstalledDirArg(mac_bundle, .prefix);
        mac_bundle.addArtifactArg(web_exe);
        mac_bundle.addArg(release_dir);
        mac_bundle.has_side_effects = true;
        web_step.dependOn(&mac_bundle.step);
        for (helper_runs) |run| run.step.dependOn(&mac_bundle.step);
    }
    // What a rig is handed as the helper: this build's own, in the form
    // that runs here.
    const helper = struct {
        exe: *std.Build.Step.Compile,
        bundle: ?*std.Build.Step.Run,

        fn addArgTo(self: @This(), run: *std.Build.Step.Run) void {
            const bundle = self.bundle orelse return run.addArtifactArg(self.exe);
            run.addFileArg(compat.installedPath(run.step.owner, .prefix, "sketerm-webengine.app/Contents/MacOS/sketerm-webengine"));
            run.step.dependOn(&bundle.step);
        }
    }{ .exe = web_exe, .bundle = if (is_mac_cef) mac_bundle else null };

    // Browser-helper smoke — `zig build smoke-web` (headless). Spawns
    // the helper on a private short socket and drives the v1 protocol
    // as a client: handshake, memfd paint, trusted click, typing,
    // resize, popup request, history, clean shutdown. CEF-gated like
    // everything else here, and never reachable from the default step.
    const smoke_web_mod = dev.module(b, target, "src/smoke_web.zig");
    smoke_web_mod.addImport("cbindings", core_cbindings_mod);
    // The encoded-frames stage decodes what the helper sends exactly as
    // the GUI does (pixcodec regions, vcodec tiles).
    smoke_web_mod.addImport("build_options", web_opts_mod);
    addZstd(b, smoke_web_mod);
    addVideo(b, smoke_web_mod);
    const smoke_web = dev.executable(b, "sketerm-smoke-web", smoke_web_mod);
    const smoke_web_run = b.addRunArtifact(smoke_web);
    helper.addArgTo(smoke_web_run);
    // The remote-helper stage spawns a private sketerm-mux and asks IT
    // to launch the helper over a bridged byte channel.
    smoke_web_run.addArtifactArg(dev_mux_exe);
    // Stage 35b's real-extension fixture. Passed as a PATH, not a
    // dependency: the file may legitimately be absent (the stage then
    // reports itself skipped), and making the smoke step depend on the
    // fetch would put a download in everybody's test run.
    smoke_web_run.addArg(ubo_xpi);
    smoke_web_step.dependOn(&smoke_web_run.step);

    // smoke-mcp's real-engine stage runs the helper this build produced,
    // never whatever `zig-out/bin/sketerm-webengine` happens to hold: a
    // stale artifact there (a mid-refactor `zig build web`, an older
    // checkout) reads as a live protocol failure — every semantic op
    // timing out while load and title events still arrive — and the
    // smoke blames the client. Without CEF this function returns early
    // and the stage stays a clean SKIP.
    smoke_mcp_run.addArg("--web-bin");
    helper.addArgTo(smoke_mcp_run);

    // Blocking-webRequest latency benchmark — `zig build bench-webreq`.
    // Same shape as the smoke rig (a real helper on a private short
    // socket) because the number that matters is an END-TO-END one: a
    // microbenchmark of the registry would measure the wrong half.
    // Release profile, like every benchmark.
    const bench_wreq_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_webreq.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_wreq_mod.addImport("cbindings", core_cbindings_mod);
    const bench_wreq = b.addExecutable(.{
        .name = "sketerm-bench-webreq",
        .root_module = bench_wreq_mod,
        .use_lld = use_lld,
    });
    const bench_wreq_run = b.addRunArtifact(bench_wreq);
    helper.addArgTo(bench_wreq_run);
    bench_wreq_step.dependOn(&bench_wreq_run.step);

    const native = native_tests orelse return null;
    const rigs = dev.module(b, target, "src/smoke_rigs_web.zig");
    rigs.addImport("cbindings", core_cbindings_mod);
    rigs.addImport("build_options", web_opts_mod);
    addZstd(b, rigs);
    addVideo(b, rigs);
    return .{
        .helper = web_exe,
        .install = &web_install.step,
        .tests = web_tests,
        .loader_tests = native[0],
        .supervisor_tests = native[1],
        .rigs = dev.executable(b, "sketerm-rigs-web", rigs),
    };
}

/// What the whole round (`Round`) runs of the browser helper's programs.
const CefPrograms = struct {
    helper: *std.Build.Step.Compile,
    install: *std.Build.Step,
    tests: *std.Build.Step.Compile,
    loader_tests: *std.Build.Step.Compile,
    supervisor_tests: *std.Build.Step.Compile,
    rigs: *std.Build.Step.Compile,
};

/// The one GUI system-package roster lives in
/// `vendor/pkgconfig/sketerm-gui.pc` as a virtual package whose
/// `Requires:` lists gtk4, libadwaita-1, freetype2, harfbuzz, epoxy,
/// fribidi and fontconfig. TranslateC header resolution and module link
/// flags both ask for THIS name, so they cannot drift apart.
///
/// It is one package rather than seven because Zig resolves pkg-config
/// per package and dedupes only by package NAME: gtk4 and libadwaita-1
/// both expand to `-lgtk-4 -lharfbuzz -lglib-2.0 …`, so seven packages
/// hand the linker the same library up to three times. Zig's self-hosted
/// Mach-O linker (the only one that links Mach-O now — LLD's port is
/// unsupported) emits one LC_LOAD_DYLIB per `-l`, and current dyld
/// ABORTS a binary that names the same dylib twice. pkg-config dedupes a
/// `Requires:` closure itself, so asking it once fixes this at the
/// source. ELF hid the bug: GNU ld coalesces DT_NEEDED.
const gui_pkg = "sketerm-gui";

/// What GUI artifacts ask pkg-config for: `gui_pkg` itself, unless
/// `registerGuiPkgConfigPath` found the maker cannot see it.
var gui_pkgs: []const []const u8 = &.{gui_pkg};

/// Make `vendor/pkgconfig/` visible to the pkg-config invocations Zig
/// runs for `gui_pkg`, without disturbing a PKG_CONFIG_PATH the caller
/// set. Only the search path is touched here — no package is resolved,
/// so a GTK-less host can still build the daemon (`dist/test-mux-build.sh`).
///
/// Zig 0.17 runs pkg-config in its separate maker process, with the
/// environment `zig build` was started with; nothing build.zig puts in
/// its own environment reaches it. There `gui_pkg` resolves only when
/// the caller exported the directory, and otherwise `gui_pkgs` becomes
/// its `Requires:` roster, linked package by package. That is the
/// duplicate-`-l` link the virtual package exists to avoid, harmless on
/// ELF but fatal under dyld, so on macOS the GUI steps then fail with
/// the export to run instead (`guiPkgConfigGate`).
fn registerGuiPkgConfigPath(b: *std.Build) void {
    const dir = b.pathResolve(&.{ compat.rootPath(b), "vendor/pkgconfig" });
    const prev = b.graph.environ_map.get("PKG_CONFIG_PATH");
    if (compat.separate_maker) {
        if (prev) |p| {
            var it = std.mem.tokenizeScalar(u8, p, ':');
            while (it.next()) |entry| if (std.mem.eql(u8, b.pathResolve(&.{entry}), dir)) return;
        }
        gui_pkgs = guiRoster(b);
        return;
    }
    const merged = if (prev) |p| b.fmt("{s}:{s}", .{ dir, p }) else dir;
    b.graph.environ_map.put("PKG_CONFIG_PATH", merged) catch @panic("OOM");
}

/// The `Requires:` packages of `vendor/pkgconfig/sketerm-gui.pc`, so the
/// .pc file stays the one roster even when it cannot be linked by name.
fn guiRoster(b: *std.Build) []const []const u8 {
    const sub = "vendor/pkgconfig/" ++ gui_pkg ++ ".pc";
    const text = compat.readRootFile(b, sub);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const key = "Requires:";
        if (!std.mem.startsWith(u8, line, key)) continue;
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, line[key.len..], " \t,\r");
        while (it.next()) |n| {
            // `pkg >= 1.2`: the operator and version are not package names.
            if (std.mem.indexOfAny(u8, n[0..1], "<>=!") != null) {
                _ = it.next();
                continue;
            }
            names.append(b.allocator, n) catch @panic("OOM");
        }
        return names.items;
    }
    std.debug.panic("{s} has no Requires: line", .{sub});
}

/// What every GUI artifact checks before Zig resolves `gui_pkgs`, or null
/// on Zig 0.16. On 0.17 those lookups cannot be `.force` (see
/// `compat.pkg_config_required`), so a missing package would otherwise
/// degrade to a bare `-l` and a confusing translate or link error; on
/// macOS with the per-package roster it is a failure naming the export
/// to run (see `registerGuiPkgConfigPath`).
fn guiPkgConfigGate(b: *std.Build, target: std.Build.ResolvedTarget) ?*std.Build.Step {
    if (!compat.separate_maker) return null;
    if (gui_pkgs.len > 1 and target.result.os.tag == .macos) {
        // A cached failure would outlive the export that fixes it: the
        // environment is no configure input, so nothing invalidates it.
        compat.poisonCache(b);
        const fail = b.addFail(b.fmt(
            "Zig 0.17 runs pkg-config with zig build's own environment, so it cannot find " ++
                "vendor/pkgconfig/{s}.pc, and linking its packages one by one makes dyld refuse the GUI " ++
                "(duplicate LC_LOAD_DYLIB). Run: export PKG_CONFIG_PATH={s}/vendor/pkgconfig${{PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}}",
            .{ gui_pkg, compat.rootPath(b) },
        ));
        return &fail.step;
    }
    const pkg_config = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config";
    const check = b.addSystemCommand(&.{ pkg_config, "--print-errors", "--exists" });
    check.addArgs(gui_pkgs);
    if (gui_layer_shell) check.addArg("gtk4-layer-shell-0");
    check.setName("check GUI pkg-config packages");
    return &check.step;
}

/// Set up the out-of-process TranslateC step that turns
/// `vendor/cimport_root.h` into a Zig module. Returns a module each
/// binary can import as `@import("cbindings")`.
///
/// The raw translate-c output contains some invalid Zig that Aro emits
/// for discarded pointer-returning calls inside `static inline` glib
/// functions (e.g. `g_set_object`): `_ = @ptrCast(@alignCast(call()))`
/// fails with "@ptrCast must have a known result type". A sed pass
/// strips the redundant outer cast so the discard typechecks.
fn buildCBindings(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("vendor/cimport_root.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Generated shim FIRST so it shadows the system gdkversionmacros.h.
    tc.addIncludePath(generateGdkShim(b));
    for (gui_pkgs) |pkg| tc.linkSystemLibrary(pkg, .{ .use_pkg_config = compat.pkg_config_required });
    if (guiPkgConfigGate(b, target)) |gate| tc.step.dependOn(gate);
    // The macro is what `vendor/cimport_root.h` keys the
    // <gtk4-layer-shell.h> include on, so a `-Dlayer-shell=false` build
    // has no `gtk_layer_*` decls at all and window.zig's `@hasDecl`
    // gate compiles the layer path out.
    if (gui_layer_shell) {
        tc.defineCMacro("SKETERM_LAYER_SHELL", "1");
        tc.linkSystemLibrary("gtk4-layer-shell-0", .{ .use_pkg_config = compat.pkg_config_required });
    }
    tc.addIncludePath(b.path("vendor"));

    // Post-process: replace `_ = @ptrCast(@alignCast(<expr>));` with
    // `_ = <expr>;`. Aro emits the redundant casts when translating
    // discarded calls like `g_object_ref(x);` and Zig 0.16 rejects
    // `_ = @ptrCast(...)` because the result type is unknown at the
    // discard site. The capture is `[^;]+` rather than `.+` so it can
    // never run past the statement-terminating `;` — `.+` is greedy and
    // would corrupt two such discards sharing one line. Aro emits one
    // per line today, but the negated class keeps the rewrite correct
    // regardless of future output shape (the expr never contains `;`).
    const fix = b.addSystemCommand(&.{
        "sed",
        "-E",
        "s/_ = @ptrCast\\(@alignCast\\(([^;]+)\\)\\);/_ = \\1;/g",
    });
    fix.addFileArg(tc.getOutput());
    const fixed = fix.captureStdOut(.{ .basename = "cimport_root_fixed.zig" });

    return b.createModule(.{
        .root_source_file = fixed,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
}

/// Generate the Aro shim of the HOST's `gdk/version/gdkversionmacros.h`
/// (see src/gdk_shim_gen.zig) and return the include directory holding it.
/// pkg-config runs when the TranslateC step that includes this path is
/// built, never at graph construction, so GUI-less builds never probe gtk4.
/// The probe reruns every build (it is cheap) so a moved GTK is noticed;
/// the generator's dep file names the header, so an upgraded one regenerates.
fn generateGdkShim(b: *std.Build) std.Build.LazyPath {
    const pkg_config = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config";
    const probe = b.addSystemCommand(&.{ pkg_config, "--cflags-only-I", "gtk4" });
    probe.has_side_effects = true;
    const cflags = probe.captureStdOut(.{ .basename = "gtk4-cflags-I.txt" });
    const gen = b.addRunArtifact(addHostTool(b, "sketerm-gdk-shim-gen", "src/gdk_shim_gen.zig"));
    gen.addFileArg(cflags);
    const dir = gen.addOutputDirectoryArg("aro_shims");
    _ = gen.addDepFileOutputArg("gdkversionmacros.d");
    return dir;
}

/// Whether Zig's self-hosted backend + linker build for `t`: only x86_64
/// Linux (on aarch64-macOS `-fno-llvm` dies with SIGKILL).
fn selfHostedBackend(t: std.Target) bool {
    return t.os.tag == .linux and t.cpu.arch == .x86_64;
}

/// Build a libc-free helper executable for the build HOST, on the
/// self-hosted backend + linker where `selfHostedBackend` allows.
fn addHostTool(b: *std.Build, name: []const u8, root: []const u8) *std.Build.Step.Compile {
    const host = b.graph.host;
    const self_hosted = selfHostedBackend(host.result);
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = host,
            .optimize = Optimize.Debug,
        }),
        .use_llvm = !self_hosted,
        .use_lld = if (self_hosted) false else host.result.os.tag == .linux,
    });
}

/// Translate the lean core header set (`vendor/cimport_core.h`) for
/// GTK-free binaries. Separate from `buildCBindings` because the full
/// set drags in GTK system headers, which only translate against the
/// native glibc — the portable musl daemon needs a root that stays
/// libc-clean. Translated output lands at
/// `.zig-cache/o/*/cimport_core_fixed.zig`.
fn buildCoreCBindings(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("vendor/cimport_core.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const cflags = b.run(&.{ "pkg-config", "--cflags-only-I", "fribidi" });
    var it_inc = std.mem.tokenizeAny(u8, cflags, " \r\n\t");
    while (it_inc.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "-I")) {
            tc.addIncludePath(.{ .cwd_relative = b.dupe(tok[2..]) });
        }
    }
    tc.addIncludePath(b.path("vendor"));

    // Same discard-cast fixup as the full set (see buildCBindings);
    // harmless when the pattern never matches.
    const fix = b.addSystemCommand(&.{
        "sed",
        "-E",
        "s/_ = @ptrCast\\(@alignCast\\(([^;]+)\\)\\);/_ = \\1;/g",
    });
    fix.addFileArg(tc.getOutput());
    const fixed = fix.captureStdOut(.{ .basename = "cimport_core_fixed.zig" });

    return b.createModule(.{
        .root_source_file = fixed,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
}

/// Register the shared system-library / C-source / include-path set
/// on a module. Also wires the pre-translated C bindings module as
/// `@import("cbindings")` so `src/c.zig` can re-export it.
///
/// Lean dependency set for GTK-free binaries built on the terminal
/// core (sketerm-mux): cbindings decls, fribidi (grid/bidi.zig),
/// vendored stb_image (kitty/iterm image decode), libc. Keep this
/// list minimal — every entry is something a server must have.
fn configureCoreDeps(
    b: *std.Build,
    mod: *std.Build.Module,
    cbindings_mod: *std.Build.Module,
) void {
    mod.addImport("cbindings", cbindings_mod);
    addPkgConfig(b, mod, "fribidi");
    addCObject(b, mod, "vendor/stb_image_impl.c", &.{ "-O2", "-Wno-unused-function", "-Wno-unused-but-set-variable" });
    addZstd(b, mod);
    mod.addIncludePath(b.path("vendor"));
    addAgentAdapters(b, mod); // the daemon reads its peers' screens (mux/peerwork.zig)
}

/// `configureCoreDeps` minus the fribidi LINK, for binaries copied to other
/// hosts (`mux-portable`, `sketerm-mcp`): nothing they reach calls fribidi,
/// so libc stays the only runtime dependency.
fn configureShippableCoreDeps(
    b: *std.Build,
    mod: *std.Build.Module,
    cbindings_mod: *std.Build.Module,
) void {
    mod.addImport("cbindings", cbindings_mod);
    addPkgConfigIncludes(b, mod, "fribidi");
    addCObject(b, mod, "vendor/stb_image_impl.c", &.{ "-O2", "-Wno-unused-function", "-Wno-unused-but-set-variable" });
    addZstd(b, mod);
    mod.addIncludePath(b.path("vendor"));
    addAgentAdapters(b, mod);
}

/// A C file as an object of its own, built the way `mod` is. Added to the module itself it is compiled again for
/// every program that has the module: zstd takes clang 21 s, and there are 25 of them. Objects with the same
/// settings are one entry of the cache, so each is compiled once.
fn addCObject(b: *std.Build, mod: *std.Build.Module, comptime file: []const u8, flags: []const []const u8) void {
    const own = b.createModule(.{
        .target = mod.resolved_target,
        .optimize = mod.optimize,
        .link_libc = true,
        .strip = mod.strip,
        .sanitize_c = mod.sanitize_c,
        .pic = mod.pic,
        .omit_frame_pointer = mod.omit_frame_pointer,
    });
    own.addCSourceFile(.{ .file = b.path(file), .flags = flags });
    mod.addObject(b.addObject(.{ .name = comptime std.fs.path.stem(file), .root_module = own }));
}

/// Vendored single-file zstd, compiled statically into every artifact
/// that links src/wlhost/pixcodec.zig (called via extern fn — no header
/// needed). Self-contained C (ASM + legacy disabled in the amalgamation),
/// so it links the native daemon, the GUI, AND the musl-static portable
/// binary alike. See vendor/zstd/PROVENANCE.txt.
fn addZstd(b: *std.Build, mod: *std.Build.Module) void {
    addCObject(b, mod, "vendor/zstd/zstd.c", &.{ "-O3", "-Wno-unused-function", "-Wno-unused-but-set-variable", "-Wno-unused-parameter" });
    addPixfilterObject(b, mod);
}

/// The picture filters as LLVM compiles them, for the programs the
/// self-hosted x86 compiler makes (`src/wlhost/pixfilter.zig`); the others
/// have no reference to it and drop it.
fn addPixfilterObject(b: *std.Build, mod: *std.Build.Module) void {
    const target = mod.resolved_target orelse return;
    if (target.result.cpu.arch != .x86_64 or target.result.os.tag != .linux or !target.result.abi.isGnu()) return;
    const object = b.addObject(.{
        .name = "pixfilter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wlhost/pixfilter_object.zig"),
            .target = target,
            .optimize = Optimize.ReleaseFast,
        }),
        .use_llvm = true,
    });
    mod.addObject(object);
}

/// Vendored Tree-sitter runtime + the pinned upstream grammars behind
/// the editor's syntax highlighting (src/editor/syntax.zig). See
/// vendor/tree-sitter/PROVENANCE.txt for commits and licenses.
///
/// GUI-side artifacts ONLY. `configureCoreDeps` deliberately does not
/// call this: `sketerm-mux` must keep its libc-only link graph, and
/// `mux-portable` must keep building against static musl. The one
/// non-GUI exception is `test-core`, which exercises syntax.zig.
///
/// No grammar source is committed and no node/JS toolchain runs: each
/// `ts_grammars.Upstream` is a GitHub archive (generated `parser.c`
/// included) that `fetchGrammar` downloads when a step that compiles it
/// first runs, so a `sketerm-mux` build never touches the network.
/// `lib/src/lib.c` is upstream's amalgamation (it `#include`s every
/// other runtime .c), so exactly one translation unit compiles the
/// runtime. Each grammar gets ITS OWN include path because its
/// `tree_sitter/parser.h` pins the language ABI its table was generated
/// against.
const ts_grammars = @import("src/editor/grammars.zig");
const portable_targets = @import("src/mux/portable.zig");

const TS_CFLAGS = [_][]const u8{
    // gnu11, not c11: the runtime calls fdopen() and the byte-order
    // macros (be16toh), which strict ISO mode hides behind feature-test
    // macros. This is upstream's own dialect.
    "-std=gnu11",
    "-O2",
    "-Wno-unused-but-set-variable",
    "-Wno-unused-parameter",
    "-Wno-unused-function",
};

/// The runtime + one static lib per grammar. Each is a SEPARATE
/// compilation because `tree_sitter/parser.h` is a different file for
/// each of them: the runtime has its own internal `lib/src/parser.h`,
/// and a grammar's copy pins the language ABI its tables were generated
/// against (json is v14, the rest v15). Merging the include paths into
/// one module would let whichever `-I` came first silently shadow the
/// others.
const TreeSitter = struct {
    libs: [1 + ts_grammars.COUNT]*std.Build.Step.Compile,
    /// Unpacked upstream trees, indexed by `ts_grammars.Upstream`.
    trees: [std.enums.values(ts_grammars.Upstream).len]std.Build.LazyPath,
    /// `tree_sitter/api.h` translated out of process (Zig 0.17 removed `@cImport`).
    bindings: *std.Build.Module,
};

/// Downloads one pinned upstream archive and unpacks it into a cached
/// output directory.
///
/// The Run step's cache key is the URL and checksum, so it downloads
/// once per cache and again only when a pin changes. curl + tar for
/// the same reasons as `fetch-cef`; a checksum mismatch fails the build
/// rather than compiling unverified C.
fn fetchGrammar(b: *std.Build, up: ts_grammars.Upstream) std.Build.LazyPath {
    const pin = up.pin();
    const run = b.addSystemCommand(&.{
        "sh", "-c",
        \\set -eu
        \\out="$1"; url="$2"; sum="$3"
        \\tgz="$out.tar.gz"
        \\curl -fsSL --retry 3 -o "$tgz" "$url"
        \\if command -v sha256sum >/dev/null 2>&1; then
        \\  echo "$sum  $tgz" | sha256sum -c - >/dev/null || bad=1
        \\else
        \\  echo "$sum  $tgz" | shasum -a 256 -c - >/dev/null || bad=1
        \\fi
        \\if [ "${bad:-0}" = 1 ]; then
        \\  echo "tree-sitter: SHA-256 mismatch for $url, refusing to unpack" >&2
        \\  rm -f "$tgz"; exit 1
        \\fi
        \\mkdir -p "$out"
        \\tar -xzf "$tgz" -C "$out" --strip-components=1
        \\rm -f "$tgz"
        ,
        "sh",
    });
    run.setName(b.fmt("fetch tree-sitter-{s}", .{@tagName(up)}));
    const out = run.addOutputDirectoryArg(@tagName(up));
    run.addArg(b.fmt("https://github.com/{s}/archive/{s}.tar.gz", .{ pin.repo, pin.commit }));
    run.addArg(pin.sha256);
    return out;
}

fn buildTreeSitter(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    use_lld: bool,
) TreeSitter {
    var out: TreeSitter = undefined;
    const api = b.addTranslateC(.{
        .root_source_file = b.path("vendor/tree-sitter/lib/include/tree_sitter/api.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    out.bindings = api.createModule();
    for (std.enums.values(ts_grammars.Upstream), 0..) |up, i| out.trees[i] = fetchGrammar(b, up);

    const rt_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    rt_mod.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    rt_mod.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    // Upstream's amalgamation: lib.c `#include`s every other runtime
    // .c, so the whole runtime is one translation unit.
    rt_mod.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter/lib/src/lib.c"),
        .flags = &TS_CFLAGS,
    });
    out.libs[0] = b.addLibrary(.{
        .name = "tree-sitter",
        .root_module = rt_mod,
        .linkage = .static,
        .use_lld = use_lld,
    });

    for (std.enums.values(ts_grammars.Grammar), 0..) |g, i| {
        const dir = out.trees[@intFromEnum(g.upstream())].path(b, g.srcDir());
        const g_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        g_mod.addIncludePath(dir);
        g_mod.addCSourceFile(.{
            .file = dir.path(b, "parser.c"),
            .flags = &TS_CFLAGS,
        });
        if (g.hasScanner()) {
            g_mod.addCSourceFile(.{
                .file = dir.path(b, "scanner.c"),
                .flags = &TS_CFLAGS,
            });
        }
        out.libs[1 + i] = b.addLibrary(.{
            .name = b.fmt("tree-sitter-{s}", .{@tagName(g)}),
            .root_module = g_mod,
            .linkage = .static,
            .use_lld = use_lld,
        });
    }
    return out;
}

fn addTreeSitter(b: *std.Build, mod: *std.Build.Module, ts: TreeSitter) void {
    mod.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    for (ts.libs) |lib| mod.linkLibrary(lib);
    mod.addImport("tree_sitter", ts.bindings);
    // The highlight queries ride along as embedded assets. They live in
    // the fetched trees, outside the source module root, so @embedFile
    // needs an anonymous import (same trick as the CRT shaders in
    // smoke-cell).
    for (std.enums.values(ts_grammars.Query)) |q| {
        const src = q.source();
        mod.addAnonymousImport(b.fmt("ts_query_{s}", .{@tagName(q)}), .{
            .root_source_file = ts.trees[@intFromEnum(src.upstream)].path(b, src.path),
        });
    }
}

/// Link EGL and expose epoxy's `<epoxy/egl.h>` as `@import("egl")` for the
/// headless GL rigs (`src/smoke/eglboot.zig`); Zig 0.17 removed `@cImport`.
fn addEgl(mod: *std.Build.Module, egl: *std.Build.Module) void {
    mod.linkSystemLibrary("EGL", .{});
    mod.addImport("egl", egl);
}

fn buildEglBindings(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("vendor/cimport_egl.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tc.linkSystemLibrary("epoxy", .{ .use_pkg_config = compat.pkg_config_required });
    return tc.createModule();
}

/// The video-tile codec configuration `configureVideo` resolved.
const VideoCfg = struct {
    /// x264 + libavcodec shims compiled (build_options.video).
    enabled: bool = false,
    /// SVT-AV1 shim compiled too (build_options.video_av1enc).
    av1enc: bool = false,
    /// The shims as one static library, linked into every module that
    /// sees build_options (unreferenced archive members cost nothing).
    lib: ?*std.Build.Step.Compile = null,
};
var video_cfg: VideoCfg = .{};

fn pkgConfigExists(b: *std.Build, pkgs: []const []const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(b.allocator, &.{ "pkg-config", "--exists" }) catch return false;
    argv.appendSlice(b.allocator, pkgs) catch return false;
    var code: u8 = undefined; // written only on a nonzero exit
    _ = b.runAllowFail(argv.items, &code, .ignore) catch return false;
    return true;
}

/// Resolve `-Dvideo` (auto-detected by default, see the call site) and
/// build the shim library. The shims are compiled against the codec
/// HEADERS only: every library call goes through dlsym'd pointers
/// (vendor/*_shim.c), so no artifact gains an ELF dependency on x264,
/// SVT-AV1 or ffmpeg; wlhost/vcodec.zig dlopens them at runtime.
fn configureVideo(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) VideoCfg {
    const requested = b.option(bool, "video", "Lossy video streaming for forwarded apps: x264/SVT-AV1 encode + libavcodec decode, runtime-loaded (default: auto-detected from pkg-config headers)");
    const host = b.graph.host.result;
    // Host headers describe host libraries: only probe for native builds.
    const native = target.result.os.tag == host.os.tag and target.result.cpu.arch == host.cpu.arch;
    const base_pkgs = [_][]const u8{ "x264", "libavcodec", "libavutil" };
    if (requested == false) return .{};
    const found = native and pkgConfigExists(b, &base_pkgs);
    if (!found) {
        if (requested == true) {
            std.debug.print("error: -Dvideo=true, but pkg-config cannot find x264, libavcodec and libavutil development headers (install x264 + ffmpeg headers, or drop -Dvideo)\n", .{});
            std.process.exit(1);
        }
        if (native) std.debug.print("note: video streaming for forwarded apps DISABLED: x264/libavcodec/libavutil headers not found by pkg-config (install x264 + ffmpeg development files to enable; -Dvideo=false silences this). Apps still forward, lossless.\n", .{});
        return .{};
    }
    const av1enc = pkgConfigExists(b, &.{"SvtAv1Enc"});
    if (!av1enc) std.debug.print("note: AV1 video ENCODE disabled: SvtAv1Enc headers not found by pkg-config (H.264 streaming and AV1 decode unaffected; install svt-av1 development files to enable).\n", .{});

    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    const pkgs = [_][]const u8{ "x264", "libavcodec", "libavutil", "SvtAv1Enc" };
    for (pkgs[0..if (av1enc) pkgs.len else base_pkgs.len]) |pkg| addPkgConfigIncludes(b, mod, pkg);
    mod.addCSourceFile(.{ .file = b.path("vendor/x264_shim.c"), .flags = &.{"-O2"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/avdec_shim.c"), .flags = &.{"-O2"} });
    if (av1enc) mod.addCSourceFile(.{ .file = b.path("vendor/svtav1_shim.c"), .flags = &.{"-O2"} });
    const lib = b.addLibrary(.{ .name = "sketerm-vcodec-shims", .linkage = .static, .root_module = mod });
    return .{ .enabled = true, .av1enc = av1enc, .lib = lib };
}

/// Link the runtime-loading codec shims (see configureVideo) into a
/// module compiled with glib/noglib build_options. No-op without video.
fn addVideo(b: *std.Build, mod: *std.Build.Module) void {
    _ = b;
    if (video_cfg.lib) |lib| mod.linkLibrary(lib);
}

/// Embed the shipped agent adapters (every `data/agents/*.json`) into a
/// module as the generated `agent_adapters` import that
/// `src/agent/adapter.zig` reads: shipping a screen app is dropping a JSON
/// file there, no list to keep in sync. `facts.json` is not an adapter but
/// the facts vocabulary (`src/agent/facts.zig`), embedded as `facts_json`.
/// Every `configure*Deps` adds it: the agent tools, `replay --agent` and
/// the daemon's peer screen reader (`mux/peerwork.zig`) all load adapters.
fn addAgentAdapters(b: *std.Build, mod: *std.Build.Module) void {
    mod.addAnonymousImport("agent_adapters", .{ .root_source_file = agentAdaptersSource(b) });
}

var agent_adapters_src: ?std.Build.LazyPath = null;

/// The facts vocabulary's file in `data/agents` (never loaded as an adapter).
const FACTS_FILE = "facts.json";

fn agentAdaptersSource(b: *std.Build) std.Build.LazyPath {
    if (agent_adapters_src) |p| return p;
    const io = b.graph.io;
    var names: std.ArrayList([]const u8) = .empty;
    var dir = compat.openRootDir(b, io, "data/agents") catch @panic("data/agents is missing");
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch @panic("cannot list data/agents")) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
        names.append(b.allocator, b.dupe(e.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    const wf = b.addWriteFiles();
    var src: std.ArrayList(u8) = .empty;
    src.appendSlice(b.allocator, "//! Generated by build.zig from data/agents/*.json.\n" ++
        "pub const Shipped = struct { file: []const u8, json: []const u8 };\n" ++
        "pub const shipped = [_]Shipped{\n") catch @panic("OOM");
    for (names.items) |n| {
        _ = wf.addCopyFile(b.path(b.fmt("data/agents/{s}", .{n})), n);
        if (std.mem.eql(u8, n, FACTS_FILE)) continue;
        src.appendSlice(b.allocator, b.fmt("    .{{ .file = \"{s}\", .json = @embedFile(\"{s}\") }},\n", .{ n, n })) catch @panic("OOM");
    }
    src.appendSlice(b.allocator, "};\npub const facts_json = @embedFile(\"" ++ FACTS_FILE ++ "\");\n") catch @panic("OOM");
    const p = wf.add("agent_adapters.zig", src.items);
    agent_adapters_src = p;
    return p;
}

/// Give a module the `mcp_tools_json` import `src/ipc/mcp_tools.zig` serves
/// tools/list from: `src/mcp_tools_gen.zig` renders it from the tool table
/// at build time. Every module that reaches `TOOLS_JSON` needs this call.
fn addMcpToolsJson(b: *std.Build, mod: *std.Build.Module) void {
    mod.addAnonymousImport("mcp_tools_json", .{ .root_source_file = mcpToolsJsonSource(b) });
}

var mcp_tools_json_src: ?std.Build.LazyPath = null;

fn mcpToolsJsonSource(b: *std.Build) std.Build.LazyPath {
    if (mcp_tools_json_src) |p| return p;
    const gen = b.addRunArtifact(addHostTool(b, "sketerm-mcp-tools-gen", "src/mcp_tools_gen.zig"));
    const p = gen.addOutputFileArg("mcp_tools_json.zig");
    mcp_tools_json_src = p;
    return p;
}

/// VideoToolbox H.264 encoder shim (vendor/vtenc_shim.c) + the system
/// frameworks it needs — the Mac-native video-tile encode path. No
/// external codec lib: the daemon produces H.264 a `-Dvideo` (libavcodec)
/// client decodes. Gated on `vtenc` (native macOS toolchain).
fn addVtEnc(b: *std.Build, mod: *std.Build.Module) void {
    mod.addCSourceFile(.{ .file = b.path("vendor/vtenc_shim.c"), .flags = &.{"-O2"} });
    mod.linkFramework("VideoToolbox", .{});
    mod.linkFramework("CoreMedia", .{});
    mod.linkFramework("CoreVideo", .{});
    mod.linkFramework("CoreFoundation", .{});
}

/// ScreenCaptureKit window-stream backend (macOS native builds
/// only): the ObjC capture/input shim plus the frameworks it needs.
/// Gated on `winstream_sck` — never call this for cross targets.
fn addSckBackend(b: *std.Build, mod: *std.Build.Module) void {
    mod.addCSourceFile(.{
        .file = b.path("src/winstream/sck_shim.m"),
        .flags = &.{"-fobjc-arc"},
    });
    mod.linkFramework("ScreenCaptureKit", .{});
    mod.linkFramework("CoreMedia", .{});
    mod.linkFramework("CoreVideo", .{});
    mod.linkFramework("CoreGraphics", .{});
    mod.linkFramework("AppKit", .{});
    mod.linkFramework("ApplicationServices", .{});
    mod.linkFramework("Foundation", .{});
}

/// NSAccessibility (VoiceOver) bridge (macOS native builds only): the
/// ObjC `SketermTermView` shim + the frameworks it needs. Pairs with
/// the `export fn` callbacks in a11y/nsax.zig. Gated on `native_macos`.
fn addNsaxBridge(b: *std.Build, mod: *std.Build.Module) void {
    mod.addCSourceFile(.{
        .file = b.path("src/a11y/nsax_shim.m"),
        .flags = &.{"-fobjc-arc"},
    });
    mod.linkFramework("AppKit", .{});
    mod.linkFramework("Foundation", .{});
}

fn configureSysDeps(
    b: *std.Build,
    mod: *std.Build.Module,
    cbindings_mod: *std.Build.Module,
) void {
    mod.addImport("cbindings", cbindings_mod);
    // FIRST, before the GTK roster: gtk4-layer-shell interposes
    // libwayland-client's wl_proxy_* and only wins when it precedes
    // libwayland-client in DT_NEEDED order (upstream linking.md).
    // `smoke-e2e`'s quake stage checks the loaded order of the shipped
    // binary, so a reorder here fails a rig rather than a user.
    if (mod.resolved_target.?.result.os.tag == .linux and gui_layer_shell)
        addPkgConfig(b, mod, "gtk4-layer-shell-0");
    for (gui_pkgs) |pkg| addPkgConfig(b, mod, pkg);
    // Per-window WM_CLASS for remote app windows (wlapp.zig calls
    // XChangeProperty directly — GTK links X11 but doesn't re-export
    // it). Linux-only; the macOS GUI has no X11.
    if (mod.resolved_target.?.result.os.tag == .linux) {
        mod.linkSystemLibrary("X11", .{ .use_pkg_config = .yes });
        // Remote-audio playback (audio_sink.zig): async libpulse on
        // the GLib main loop. GUI-only — the daemon's PA *server*
        // (mux/pulse.zig) is hand-rolled and links nothing.
        addPkgConfig(b, mod, "libpulse");
        addPkgConfig(b, mod, "libpulse-mainloop-glib");
    }
    addCObject(b, mod, "vendor/stb_image_impl.c", &.{ "-O2", "-Wno-unused-function", "-Wno-unused-but-set-variable" });
    // VP9/WebM app-window recording (videorec.zig) — GUI-side only; the
    // daemon (configureCoreDeps) links no libvpx and stays libc-clean.
    addPkgConfig(b, mod, "vpx");
    mod.addCSourceFile(.{ .file = b.path("vendor/vpxenc_shim.c"), .flags = &.{"-O2"} });
    addZstd(b, mod);
    mod.addIncludePath(b.path("vendor"));
    addAgentAdapters(b, mod);
}

/// Whether GUI targets link gtk4-layer-shell (`-Dlayer-shell`, Linux
/// only). Written once by `build()` before the TranslateC step and any
/// `configureSysDeps` call read it; file scope because the twenty GUI
/// modules all go through `configureSysDeps` and the link ORDER inside
/// it is the whole point (see there).
var gui_layer_shell = false;

/// Resolve a pkg-config package only when a reachable compile step needs it.
fn addPkgConfig(b: *std.Build, mod: *std.Build.Module, pkg: []const u8) void {
    _ = b;
    mod.linkSystemLibrary(pkg, .{ .use_pkg_config = compat.pkg_config_required });
}

/// Capture a command's trimmed stdout, or null when the command is
/// unavailable or fails (tarball builds without git).
fn runCapture(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    var code: u8 = undefined;
    const out = b.runAllowFail(argv, &code, .ignore) catch return null;
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len == 0) return null;
    return trimmed;
}

/// Include paths only — for modules that compile against a package's
/// headers but must not link it (mux-portable: static musl, no system
/// shared libs available).
fn addPkgConfigIncludes(b: *std.Build, mod: *std.Build.Module, pkg: []const u8) void {
    const cflags = b.run(&.{ "pkg-config", "--cflags-only-I", pkg });
    var it_inc = std.mem.tokenizeAny(u8, cflags, " \r\n\t");
    while (it_inc.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "-I")) {
            const path = tok[2..];
            mod.addIncludePath(.{ .cwd_relative = b.dupe(path) });
        }
    }
}

/// The build-API differences between Zig 0.16 and 0.17, kept in one place so
/// dropping 0.16 is deleting this struct and inlining the 0.17 branches.
const compat = struct {
    /// Zig 0.17, told apart by `b.root` (0.16's `b.build_root`, a
    /// `Cache.Directory`, became that `Cache.Path`).
    const v017 = @hasField(std.Build, "root");

    /// 0.17 split `zig build` into a configure process running build.zig
    /// and a maker process running the steps; environment changes made
    /// here never reach the latter.
    const separate_maker = v017;

    /// A file of the running compiler's own lib folder.
    fn zigLibFile(b: *std.Build, sub_path: []const u8) std.Build.LazyPath {
        if (comptime v017) return std.Build.LazyPath.zig_lib.path(b, sub_path);
        return .{ .cwd_relative = b.pathJoin(&.{ b.graph.zig_lib_directory.path orelse ".", sub_path }) };
    }

    /// The running compiler, for steps that build another tree with it.
    fn zigExe(b: *std.Build) []const u8 {
        if (comptime @hasField(std.Build.Graph, "zig_exe")) return b.graph.zig_exe;
        return "zig";
    }

    /// A file under the build root read at configure time; on 0.17 also
    /// declared as a configure input so the cached configuration follows it.
    fn readRootFile(b: *std.Build, sub_path: []const u8) []const u8 {
        const io = b.graph.io;
        if (comptime v017) {
            b.dependOnFileContents(b.path(sub_path));
            const full = b.pathJoin(&.{ b.root.sub_path, sub_path });
            return b.root.root_dir.handle.readFileAlloc(io, full, b.allocator, .limited(1 << 20)) catch |e|
                std.debug.panic("cannot read {s}: {t}", .{ sub_path, e });
        }
        return b.build_root.handle.readFileAlloc(io, sub_path, b.allocator, .limited(1 << 20)) catch |e|
            std.debug.panic("cannot read {s}: {t}", .{ sub_path, e });
    }

    /// 0.17 keeps the result of build.zig and does not see that git would answer something else by now: a release
    /// build after a commit carried the stamp of the commit before. Costs 0.2 s per `zig build`, as on 0.16.
    fn configureEveryTime(b: *std.Build) void {
        if (comptime v017) b.graph.poisonCache();
    }

    fn rootPath(b: *std.Build) []const u8 {
        if (comptime v017) return b.root.toString(b.allocator) catch @panic("OOM");
        return b.build_root.path orelse ".";
    }

    /// How a required system package is resolved. 0.17's maker fails a
    /// `.force` lookup on any cflag it does not model (Arch's gtk4.pc
    /// carries `-mfpmath=sse`), which 0.16 only did under
    /// `--debug-pkg-config`; `.yes` ignores such flags, and
    /// `guiPkgConfigGate` restores the missing-package error it drops.
    const pkg_config_required: @FieldType(std.Build.Module.LinkSystemLibraryOptions, "use_pkg_config") =
        if (v017) .yes else .force;

    /// A build-root directory listed at configure time; on 0.17 the listing
    /// is declared as a configure input so the cached configuration follows it.
    fn openRootDir(b: *std.Build, io: std.Io, sub_path: []const u8) !std.Io.Dir {
        if (comptime v017) {
            b.dependOnDirectoryMetadata(b.path(sub_path));
            return b.root.openDir(io, sub_path, .{ .iterate = true });
        }
        return b.build_root.handle.openDir(io, sub_path, .{ .iterate = true });
    }

    /// Keep this configuration out of 0.17's configure cache, for a decision
    /// that rests on something the cache cannot track.
    fn poisonCache(b: *std.Build) void {
        if (comptime @hasDecl(std.Build.Graph, "poisonCache")) b.graph.poisonCache();
    }

    /// Forward `zig build <step> -- args`; 0.17 removed `b.args`, so build
    /// scripts can no longer see the arguments, only splice them in.
    fn passthruArgs(run: *std.Build.Step.Run) void {
        if (comptime @hasDecl(std.Build.Step.Run, "addPassthruArgs")) return run.addPassthruArgs();
        if (run.step.owner.args) |args| run.addArgs(args);
    }

    /// Where `sub_path` under `dir` gets installed. 0.17 removed
    /// `getInstallPath`: the prefix is only known at make time, so the
    /// path is a `LazyPath` relative to the install prefix.
    fn installedPath(b: *std.Build, dir: std.Build.InstallDir, sub_path: []const u8) std.Build.LazyPath {
        if (comptime !v017) return .{ .cwd_relative = b.getInstallPath(dir, sub_path) };
        const base: @FieldType(@FieldType(std.Build.LazyPath, "relative"), "base"), const dir_sub = switch (dir) {
            .prefix => .{ .install_prefix, "" },
            .bin => .{ .install_bin, "" },
            .lib => .{ .install_lib, "" },
            .header => .{ .install_include, "" },
            .custom => |p| .{ .install_prefix, p },
        };
        return .{ .relative = .{ .base = base, .sub_path = b.pathJoin(&.{ dir_sub, sub_path }) } };
    }

    fn addInstalledDirArg(run: *std.Build.Step.Run, dir: std.Build.InstallDir) void {
        run.addDirectoryArg(installedPath(run.step.owner, dir, ""));
    }

    /// A `[]const u8` option naming an installed file. Untracked on 0.17,
    /// so the option (and every module importing it) does not rebuild
    /// when that file changes; the string itself is stable.
    fn addInstalledPathOption(o: *std.Build.Step.Options, name: []const u8, dir: std.Build.InstallDir, sub_path: []const u8) void {
        const b = o.step.owner;
        if (comptime !v017) return o.addOption([]const u8, name, b.getInstallPath(dir, sub_path));
        o.addOptionPathUntracked(name, installedPath(b, dir, sub_path));
    }
};
