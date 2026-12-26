# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

`sketerm` — native GTK4 terminal emulator written from scratch in Zig. No vendored terminal cores, no wrapper crates: parser/screen/atlas/render are all in-tree. Dependencies are system C libraries (`gtk4`, `libadwaita-1`, `freetype2`, `harfbuzz`, `epoxy`, `fribidi`, `fontconfig`, `libvpx` — VP9/WebM app-window recording, GUI-only; on Linux also `gtk4-layer-shell` for the drop-down window, `libpulse` for remote audio and X11 for `WM_CLASS`, all three GUI-only) plus vendored `stb_image.h`/`stb_image_write.h`/`msf_gif.h` for image + GIF encode and a vendored Tree-sitter runtime (`vendor/tree-sitter/`) plus upstream grammars the build downloads at the commits and checksums pinned in `src/editor/grammars.zig` (editor syntax highlighting — fetched and compiled for the GUI/test targets ONLY, never for `sketerm-mux`; grammar sources are never committed). Forwarded-app video codecs (x264, SVT-AV1, libavcodec) are never linked: `-Dvideo` compiles header-only shims that `dlopen` them at runtime (`docs/app-video.md`). The browser adds `cef` as an OPTIONAL dependency of `sketerm-webengine` alone: nothing else links it, and the GUI degrades to "no browser" when it is absent.

Three binaries ship: `sketerm` (the GUI, plus the `cli`/`ssh`/`mux` subcommands), `sketerm-mux` (the session daemon — **links libc only**, no GTK/GLib/freetype; check with `ldd` after touching its dep graph), and `sketerm-webengine` (the optional CEF browser helper — the ONLY binary that links CEF, kept in its own process for crash isolation; see `src/web/CLAUDE.md`). The headless release bundle carries a fourth, `sketerm-mcp`: the MCP server without GTK (`zig build mcp-standalone`). `sketerm-web` is not a binary of its own but an argv0 identity hardlink to the GUI, like `sketerm-files`.

## Toolchain pin

Zig **0.16.x or 0.17.x**, both supported from one tree (see "Building on both 0.16 and 0.17" below). Two codegen profiles (declared at the top of `build.zig`). RELEASE (install, `mux`, `mcp-standalone`, `mux-portable`, dist/ packaging, benchmarks, GUI/GL render rigs) is LLVM at `-Doptimize` (default `ReleaseFast`) linked by LLD on Linux (`-Doptimize=ReleaseSafe` has been reported to fail in translate-c, which is why dev keeps the C translations at `-Doptimize`); `Debug` through LLD fails to link on Arch + gcc 15 (gcc 15's `.sframe` section in `crt1.o`). DEV (the unit-test roots, the headless smoke rigs and the sketerm-mux/sketerm-mcp/GUI binaries they drive) is Zig's self-hosted x86 backend + linker, which link libc and GTK fine: the executables in `ReleaseSafe` with C sanitizers off, the test roots at `-Doptimize`. They compile in seconds to a minute instead of many minutes. Use `-Dtest-llvm=true` only for production-codegen parity or a suspected compiler-specific failure. Dev artifacts carry the constant commit stamp `dev` (`-Dstamp=true` for the real one) so a commit does not invalidate every test unit.

### Zig 0.16+ std-library quirks (will cost you turns)

- `std.posix` has **no** socket/bind/listen/accept/connect/mkdir/unlink/fcntl/getenv. Use libc through `@import("c.zig").c` (or the `cbindings` module in non-GUI targets). `std.posix.errno(ret)` still works for errno decoding.
- `std.process.argsAlloc`/`argsWithAllocator` are gone: `pub fn main(init: std.process.Init.Minimal)` + `init.args.vector` (see `main.zig`, `mux_main.zig`).
- `std.time.milliTimestamp`, `std.crypto.random`, `std.meta.intToEnum` are gone. Use `src/util/clock.zig` (`nowMs`/`nowUs`/`nowNs` monotonic, `wallMs` wall — the ONE home for that arithmetic, importable from both dependency sets), `c.getentropy`, `std.enums.fromInt`.
- File IO via libc (`c.fopen`/`c.open`) — `std.fs.cwd()` is gone (see `config.zig`).
- `std.Thread` has **no `Mutex`/`Condition`** (they moved behind an `Io` instance). Cross-thread state uses the repo's one spinlock, `src/util/spinlock.zig`, whose docblock documents why (and what a spinlock must never be held across). A condvar would need `pthread.h`, which is deliberately absent from `vendor/cimport_core.h` — adding it (musl-clean) is the right fix if a core-side module ever truly needs one, rather than more spinlocks.
- ArrayLists are unmanaged: `.empty`, `list.append(allocator, x)`.
- `std.Io.Writer.Allocating` for JSON stringify targets. `@abs(i64)` returns `u64`.
- `std.process.Child.run` is gone. Inside `build.zig` use `b.run` / `b.runAllowFail` (configure-time subprocesses, e.g. the git describe embed).
- `@cImport` is not used anywhere (0.17 removed it outright): every C header goes through an out-of-process TranslateC step (+ sed fixup for the GTK set; Aro can't parse GTK headers in-process). Translated bindings land at `.zig-cache/o/*/cimport_root_fixed.zig` (GUI set) and `cimport_core_fixed.zig` (mux set) — **grep there to check whether a C symbol exists before using it**. New C headers go in `vendor/cimport_root.h`; headers the mux side needs ALSO go in `vendor/cimport_core.h`, which must stay translatable against musl (no GTK/glibc-only headers — `zig build mux-portable` is the check). Smaller dedicated sets exist too: `tree_sitter/api.h` is `@import("tree_sitter")` (`buildTreeSitter`) and `<epoxy/egl.h>` is `@import("egl")` for the GL rigs (`vendor/cimport_egl.h`, `addEgl`).

### Building on both 0.16 and 0.17

Write code that compiles on BOTH; the install script and PKGBUILD accept 0.16.0 up to (not including) 0.18.0, and `build.zig.zon`'s `minimum_zig_version` stays 0.16.0. The extracted 0.16 toolchain is the way to check the other side (`/var/cache/pacman/pkg/zig-0.16.0-*.pkg.tar.zst` unpacks to a runnable `usr/bin/zig`). What breaks:

- **No `**` array/string repetition** (removed in 0.17). Arrays: `@as([n]T, @splat(v))` or a typed `var x: [n]T = @splat(v)`. A single repeated byte as a string: `&@as([n:0]u8, @splat('x'))` — keep the `:0`: `"x" ** n` was NUL-terminated, and a sentinel-less array still coerces to a C `[*c]` parameter, so dropping it compiles and then reads past the end (`setenv` did). Longer strings: `src/util/repeat.zig`'s `repeat("ab", n)`.
- **Reflection goes through `src/util/reflect.zig`** (`fields(T)`, `declNames(T)`, `StructFieldAttributes`, per-field `defaultValue()`): 0.17 reshaped `std.builtin.Type` into struct-of-arrays (`field_names`/`field_types`/`field_attrs`) and made `std.meta.fields` a compile error, so `@typeInfo(T).@"struct".fields` compiles on one version only.
- **Renamed std API — use the spelling both have**: `std.fmt.bufPrintSentinel(buf, fmt, args, 0)` (not `bufPrintZ`), `allocator.dupeSentinel(T, x, 0)` (not `dupeZ`), `std.ascii.findIgnoreCase` (not `indexOfIgnoreCase`), `EnumSet`/static bit set `.empty`/`.full` (not `initEmpty()`/`initFull()`), `std.hash.Crc32`. An `ArrayList` is no longer a plain `{items, capacity}` literal (0.17 added `pointer_stability`): `.initBuffer(&arr)` then set `items.len`.
- **`@hasDecl` sees only `pub` declarations on 0.17**, even in the declaring file — silently. Anything probed by `@hasDecl` (e.g. `web/protocol.zig`'s `encodeTo`/`decodeFrom`) must be `pub`.
- **`std.testing.allocator` is `SafeAllocator` on 0.17.** It grows buffers in place depending on heap layout and poisons freed memory even in ReleaseFast. An allocation-failure test therefore backs its `FailingAllocator` / `checkAllAllocationFailures` with `src/util/testalloc.zig`'s `no_resize` (else counts are nondeterministic and growths skip injection), and a use-after-free that 0.16 silently tolerated crashes (the `editor_layout` tests read a `line()` cache entry after the next `line()` freed it).
- **Build API differences live in `build.zig`'s `compat` struct** (`b.root` vs `b.build_root`, `addPassthruArgs` vs `b.args`, install paths as `LazyPath`s since `getInstallPath` is gone, configure inputs declared with `dependOn*`). Spell optimize modes `Optimize.ReleaseFast`, never `.ReleaseFast` (0.17's tags are `.fast`/`.safe`; `-Doptimize=ReleaseFast` still parses on both). 0.17 runs steps in a separate maker process with `zig build`'s own environment, so nothing build.zig puts in `b.graph.environ_map` reaches pkg-config or a Run step's child unless set on that step: the virtual `sketerm-gui.pc` only resolves when the caller exported `vendor/pkgconfig`, otherwise its `Requires:` roster is linked per package (fine on ELF; on macOS the GUI steps fail with the export to run — see `registerGuiPkgConfigPath`). The unit-test daemon path is `build_options.test_mux_bin` for the same reason (`selfexec.binOverride`), not an env var. 0.17 also fails `.force` pkg-config lookups on any unmodelled cflag (Arch's gtk4 has `-mfpmath=sse`), hence `compat.pkg_config_required` + the `pkg-config --exists` gate step.
- `errdefer |err|` is gone (0.17), as is `@cImport`.
- **Format with 0.16's `zig fmt`, never 0.17's.** 0.17's formatter rewrites `@intFromEnum` to `@backingInt` and `@enumFromInt` to `@fromBackingInt` (about a thousand sites in `src/`), and 0.16 rejects both as "invalid builtin function". `dist/test-zig16-builtins.sh` (`zig build lint-zig16-builtins`, a dependency of `test`, `test-core`, `check-core` and `test-web`) fails the build on either.

## Build / run / test

`zig build --help` lists every step with its own description — consult it
rather than a copy that drifts. Steps worth knowing exist for the GUI, the
`mux` / `mux-portable` daemons, the unit suites, the `smoke-*` end-to-end
rigs, the `bench-*` microbenchmarks, and `replay`:

```bash
zig build replay -- cap.bin [cols rows]  # raw PTY bytes -> Screen grid dump
```

**Run what the change touches, not everything.** `smoke-e2e`, `smoke-mcp`
and `smoke-web` run as parts, four side by side, each with a daemon and a window of its
own (`src/smoke/parts.zig`); a failure does not stop the others:

```bash
SKETERM_SMOKE_E2E=FILES,EDITOR_OPS zig build smoke-e2e  # parts whose names begin so
SKETERM_SMOKE_E2E=rest zig build smoke-e2e              # only what did not pass last time
SKETERM_SMOKE_MCP=WEB zig build smoke-mcp               # the same for smoke-mcp and smoke-web
```

The names are in each rig's `SUITE`; a part's output is `zig-out/<rig>/<PART>.log`. A new
stage gets a part, or a place in one, and its waits go through `src/smoke/patience.zig`: a
fixed pause followed by ONE look fails on a busy machine. The whole of a rig runs once,
before a branch lands.

A new small rig with a window starts from `src/smoke/guirig.zig`; `src/smoke_columns.zig` is a
short example.

Tests are discovered via `src/tests.zig`, which `_ = @import(...)`s every module containing `test` blocks. **When adding a new test file, add it to `src/tests.zig`** or `zig build test` won't pick it up.

`src/tests_core.zig` is the GTK-free subset behind `zig build test-core`, built with the same lean `configureCoreDeps` set as `sketerm-mux`. It exists because `zig build test` compiles the GUI, so on a host whose GTK predates what the GUI calls into (Ubuntu 22.04 ships 4.6 vs the 4.16 required) the whole suite — daemon logic included — is unrunnable. **A new core-side test file belongs in BOTH roots**; anything reaching `ui/`/`render/` belongs only in `tests.zig`, and putting it in `tests_core.zig` breaks the build for `mux-portable` users.

**Before landing, `zig build test check-core` is enough.** Every test of `test-core` also runs in `test`; `check-core` only builds and links that root without GTK, which `test` cannot show. `test-core` is for a machine without a recent GTK, and for core work, where it is the quicker one.

**Root assignment is enforced, not trusted.** `dist/test-test-roots.sh` runs as a dependency of `test`, `test-core`, `check-core` and `test-web`: it finds every `src/**.zig` carrying a `test` block and fails the build unless the right roots import it — core modules by BOTH `tests.zig` and `tests_core.zig`, `ui/`/`render/` and the listed GUI-dependency outliers by `tests.zig` only, and CEF-typed code by `src/webengine.zig` (the `zig build test-web` root, which needs a CEF install) and by neither other root. Duplicate imports fail too. So a test block in a module nobody imports is a build error rather than a test that silently never runs, and a GTK-free exception under `ui/` is one edit to that script's classification lists.

**Three more gates are dependencies of the same four steps**: `lint-zig16-builtins` (above), `lint-env-removal` (an environment variable is removed only with `env.unset` from `src/util/env.zig`: a raw `unsetenv` leaves a hole in the array Zig's std still scans, and the process dies at its next print to stderr) and `lint-errdefer` (`src/lint_errdefer.zig`). Zig 0.16 accepts `errdefer` in a function that cannot return an error, compiles it clean, and then never runs it — every `catch return` inside such a function skips the rollback while reading as correct cleanup. The 2026-08 sweep that motivated it found 22, several in the daemon. It is an AST walk over `std.zig.Ast`, so comments, strings and disabled branches are classified rather than guessed; when it flags you, give the function an error return instead of deleting the `errdefer`.

GUI system-package resolution is attached to reachable compile/TranslateC steps, never performed eagerly while constructing the graph (the two configure-time fribidi probes and the `-Dvideo` header auto-detection, which build_options needs before the graph exists, are the deliberate exceptions). `dist/test-mux-build.sh` injects a pkg-config that rejects every GUI package and runs real `mux`/`mux-portable` builds; keep it passing when changing build dependencies.

`-Dtest-filter=TEXT` builds only the unit tests with TEXT in their name, `FILE.test.NAME` with dots for slashes: `zig build test -Dtest-filter=grid.screen` for one file, in seconds instead of minutes (the old-daemon check of `test-skew` is left out then).

**`test` and `test-core` run as four processes side by side**, every fourth test each (`src/test_runner.zig` in front of the compiler's own runner; `-j` limits how many run at once). A test therefore has three others beside it, and the runs of other trees: a name in `/tmp` holds the pid or comes from `pathz.TempDir`. `XDG_RUNTIME_DIR` and `XDG_STATE_HOME` are a folder of the process's own, there is no session bus, and shells a test starts write no history. The `failed command` line of a failure names its `--share=2/4`; without `--listen=-` it runs that share again.

### Coverage: which lines the tests run

`zig build coverage` (Linux x86-64 only) runs the unit tests and the window rig as they are, with a library in them that marks every line at its first run, and prints a table per folder with the largest files and functions nothing runs. It takes no special build and hardly more time than the tests themselves, and says below its tables what it leaves out. `dist/coverage.py` and `dist/coverage.c` are all of it; the output is in `zig-out/coverage/`.

```bash
zig build coverage -Dcoverage=unit         # the unit tests alone (with -Dtest-filter: one file's)
zig build coverage -Dcoverage=FILES,QUAKE  # parts of smoke-e2e
zig build coverage -Dcoverage=tests        # tests.txt: each unit test's time, lines, and lines no other runs
python3 dist/coverage.py lost BEFORE.txt zig-out/coverage/lines.txt  # BEFORE: a copy of lines.txt from before the tests changed
```

A line that ran is not a line that was checked. Before a test goes, put the fault it was for into the code and see another test fail.

### The `glib` build option

`build.zig` defines a bool `build_options.glib`. GUI targets get `true`; `sketerm-mux` and `smoke-mux` get `false` plus the lean `configureCoreDeps` dependency set (libc only). It gates GLib-only code inside modules BOTH dependency sets compile; today that is `ui/panel/assets.zig`'s GObject refcounting. `src/pty.zig` is GLib-free (only daemons own PTYs): the per-Pty write queue (`WRITE_QUEUE_CAP`, 1 MiB) is drained by `flushQueue` when the daemon's poll loop sees POLLOUT on the session entry (`Daemon.tick` -> `flushSessionInput`). `writeAll` never blocks or spins; the only refusal is the cap, reported through `WriteResult.first_drop` / `Flush.drained` so the daemon logs it (a spin-then-drop fallback silently truncated pastes into a slow child once). Anything imported by the mux side (`src/mux/*`, parser, grid) must stay free of GTK/GLib references.

## Architecture (read `docs/architecture.md` for full detail)

**Unified client-server: the GUI is always a mux client.** Every terminal — local OR remote — is a session owned by the `sketerm-mux` daemon; the GUI process owns no PTY and runs no parser/worker thread. `Terminal` is `initRemote` only: it watches the daemon socket via `g_unix_fd_add`, applies parsed EVENTS straight to `Screen`, and swaps the whole grid on a SNAPSHOT. Local tabs/splits are minted as GUI-owned (`Remote.ephemeral`) sessions on the auto-started per-user daemon (`Window.daemonSpawnPane` → `muxConnect(null)` = `connectLocalAutostart`); the daemon does the PTY read + parse in its single-threaded poll loop. Closing a tab kills its session (no leak); a GUI crash skips teardown so sessions survive for reattach (durability). **The old in-process path (per-pane worker thread + lock-free SPSC ring + `drain_pending` cross-thread wakeup + `mainDrain`) was removed** — don't reintroduce it.

**`DrainHandle` is a weak terminal identity.** Copy the nonzero `usize` token into deferred work. Only the GUI thread may register, resolve or retire it; detached workers pass it back untouched. `Terminal.initRemote` registers before publishing callbacks and rolls back on failure. `Terminal.deinit` retires the token before freeing the terminal. `resolve()` returns null for stale tokens, even after address reuse. The last removal frees the registry without resetting the serial; exhaustion fails registration rather than wrapping. Use `userData()` / `resolveUser()` for opaque GLib data, never a pointer cast or dereference.

**Threading rule:** all GTK/GDK/GL/Screen/ImageStore *widget and render* state lives on the main thread, and terminal rendering has no worker — the daemon (separate process) does the off-thread parsing. Never block the GLib main loop on a socket read; the socket is non-blocking + watched. The one exception is short-lived **detached** workers for blocking IO or a long parse that touches none of that state (`docs/lifecycle.md`, "Threads", lists them all; add a new one there. A `GdkPixbuf` decode is a self-contained pixel-buffer operation, not widget/render state, and is explicitly allowed off-thread): they touch no GTK widget/render or Screen state, they hand back through `g_idle_add`, and ONLY the idle handback frees the job, so a cancelled worker can never race its own teardown. A worker that needs GTK is a bug, not a pattern to copy.

**`Cell` is `extern struct`, 8 bytes flat.** Heavy data (OSC 8 links, multi-codepoint clusters, styles, Glyph Protocol glyphs) lives in side tables on `Screen` (`pool`, `links`, `clusters`, `glyphs`); image placements live in the pane's `ImageStore`. `comptime` asserts pin the size at 8.

**Pane vs TerminalSurface.** `src/ui/pane.zig` is the interactive workspace cell (input, menus, faces as `pane.faces` slots in `src/ui/paneface.zig`, Window sinks as ONE `pane.sinks` owner wired by `Window.wirePaneSinks`, split-tree participation); the terminal RENDERER — GtkGLArea + GL lifecycle, GridPass/CellPass/ImagePass/BgPass/shader/linear-light passes, ImageStore, cursor-blink/trail/bell/tick visual timers — is `TerminalSurface` in `src/ui/terminal_surface.zig`, composed by value inside Pane (`pane.surface`) and usable without Pane (cast-playback viewer). The surface owns the presentation-geometry policy `TerminalSurface.Geometry`: `live_terminal` (allocation drives the grid + resize propagation; what panes use) vs `fixed_grid` (letterboxed fixed cols x rows, never propagates geometry). What the surface's tick/resize notice but only the session owner can act on (child exit, IME caret placement, grid COUNT changes) goes out through its `host_ctx`/`on_child_exit`/`on_before_redraw`/`on_grid_geometry` hooks.

**One `GtkGLArea` per pane, nothing shared at the GL level.** Each `TerminalSurface` owns its own `Atlas` (`surface.atlas`), built against its own context; there is no window-level root context or share group. **Reparenting unrealizes the `GtkGLArea` and destroys its `GdkGLContext`** — `TerminalSurface`'s realize handler (`terminal_surface.zig onRealize`) therefore treats every realize as potentially a re-realize: `Atlas.deinit`, then `forgetGL()` on `GridPass`/`ImagePass`/`ImageStore`/`BgPass` so the realize path rebuilds against the fresh context. Without this, cached non-zero shader IDs from a dead context cause silent black renders.

**Viewer state on a `Screen` follows its text.** Anything that names display rows (selection, copy cursor, view offset, search matches) moves in `Screen.followIntoScrollback` when lines scroll out; a resize or a snapshot lays the text out anew, and `grid/viewplace.zig` finds the scroll position, selection and copy cursor again by the text around them (`Window` repeats the search and leaves hint mode, `modes.relayout`); anything that holds line ids is remapped in `reflowMain` (`shellLineIds`). Search matches are set with `setSearchHighlights` and read after `settleSearchRows`. Use `clampedViewOffset()`, never `view_offset`, to turn a pointer or cursor position into a row. A config value pushed into a `Screen` that snapshots do not carry goes in `snapshot.keepViewerSettings`, or the next snapshot resets it. A synchronized update (`?2026h`) holds painting for at most 150 ms (`Terminal.capSyncHold`).

**Renderer invariants.** After ANY atlas rebuild/swap, call `surface.onAtlasRebuilt()` — the single method that does `cell_pass.markAllDirty()` plus the GridPass `vbuf_valid`/`vbo_uploaded`/`row_caches_valid` resets (generation counters reset to 0 and won't trip eviction detection); never hand-copy that list again. GridPass `Snapshot` must gain a hash/field for any new Screen-side overlay state (hints, copy cursor, …) or the vbuf won't rebuild. Emoji/CJK rows render via CellPass, not GridPass — `rowNeedsBidiOrComplexShape` only routes RTL/complex scripts to the overlay; glyph-rendering changes must hit BOTH shader pairs.

**Shaders carry NO `#version`/`precision` lines.** `gl.zig compileShader` injects a per-API header (`300 es` on Linux/GLES, `330 core` on macOS desktop GL) — adding a version line to a shader source breaks one of the two platforms. `zig build smoke-gl-core` compiles every shader under desktop GL 3.3 core (the macOS path) via Mesa. Never call `gtk_gl_area_set_use_es` directly; use `gl.requestArea` + `gl.adoptAreaApi`.

**Platform layer.** A Linux-vs-macOS primitive that more than one module needs lives in `src/util/platform.zig` (exe path, eventfd-vs-pipe wakeup, runtime dir, cloexec sockets), keyed on comptime `builtin.os.tag`; only what belongs to one feature (inotify vs kqueue in `mux/fsserve.zig`) switches on the OS where it is. OS-specific headers are `#ifdef __linux__`-gated in `vendor/cimport_*.h`. `zig build mux-portable -Dportable-target=aarch64-macos` is the cross-compile check — keep it green. See `docs/macos.md`. **A green macOS build is not a working macOS build**: the 2026-08 re-verification found five bugs that all compiled fine and then failed at runtime (no session could spawn, no file could transfer) — run the smoke rigs, not just the compiler.

**Tab/pane tree is plain Zig data; GTK widgets are the view.** The model is `src/ui/tree.zig` (`Window.PaneTree`), one per tab, attached to the AdwTabPage as qdata (`sketerm-tree`) so it travels with cross-window tab drags. **Every widget-tree mutation (split / pane close / mux takeover / restore-build) must update the model in the same function** — `splitLeaf`/`removeLeaf`/`replaceLeaf`. Queries (`tabPageForPane`, layout collection, duplicate-tab) read the model, which stays correct while a pane is zoomed (zoom only reparents widgets). `SKETERM_VERIFY_TREE=1` cross-checks model vs widgets after each mutation and aborts on divergence — smoke-e2e runs with it set. Layout persistence (`layout.zig`) serializes the model to JSON; widgets+model rebuild from the tree on load. `src/ui/winsession.zig` writes every open window to `$XDG_STATE_HOME/sketerm/last.json` when the last window closes, when the program is told to end and on the `save_layout` action; restored via `--restore`, or any file via `--layout <path>` (`docs/layout.md`). This is step 1 of de-GTK-ing `src/ui` (goal: a future native AppKit frontend reusing core + model).

**Computers and Sessions** (`docs/computers.md`): `src/machines/` is the GTK-free model (which computers, the memory in `machines.json`, the words), `ui/machinewatch.zig` asks and remembers for the whole process, `ui/machineswin.zig` shows it, `ui/sessionopen.zig` opens or starts sessions. Looking must never cost a login: a computer with an open session is asked over that session's connection (`Terminal.requestHostList`). An attached connection's plain `.list` answers for ITS SESSION ONLY (the worker does); only a reply with `scope: "host"` may replace what is remembered. Closing a tab forgets its session, closing a WINDOW must not: a logout closes every window first.

**"Restart Sketerm"** (`src/ui/restart.zig`, `docs/lifecycle.md`) replaces the program in its own process and keeps every shell. State of a window or pane that must come along goes in `SavedWindow`/`PaneSpec`, written for `Kept.running` only; work that ends with the program is counted in `restart.Lost`, which asks first.

**CSI handling is split.** `Screen.csi()` is a small dispatcher that routes by `params.private` to `csiPrivate` (`?`), `csiAux` (`>`), `csiKittyKbd` (`=`/`<`), or `csiPublic`. Don't fold logic back into one giant function. CSI params are u16; `Event.Csi` carries colon sub-params via `setSub(idx)`/`isSub`.

**Helpers worth knowing.** `cast.userData(T, user)` in `src/util/cast.zig` collapses `@ptrCast(@alignCast(user.?))` for GTK callbacks. `style.Resolver` in `src/render/style.zig` is the ONE place a style entry becomes colours (bold-bright, reverse, dim, conceal, min-contrast, SGR 58), used by both `cell_pass` and `grid_pass` — don't copy that logic into a third place. The same file also owns ALL SGR line-decoration geometry — rects (`decoThin`/`decoStrip`/`decoDoubleLines`) and the undercurl wave (`CURLY_*`/`curlyStripHeight`) — plus `DECO_GLSL`, the one GLSL mirror generated from those very constants and prepended to BOTH shader pairs (`sk_decoStrip`, `sk_curlyCoverage`). CellPass places its strip in-shader while GridPass emits quads on the CPU, so a hand-written rect or a second wave formula in either pass is a visible seam on rows that switch passes; `smoke-cell`'s deco + curly stages assert per-scanline and per-column parity. `src/ui/webframe.zig` is the same deal for browser frame presentation (refcounted `Map`, `buildBgraTexture`, `decodeInlineRect`, `cefButton`/`modsOf`/`modsFromState`), shared by `webface.zig` and `webaction.zig`. `input.matchWithDefaults` is the one binding lookup (pane table or defaults, lowered-then-raw keyval) used by every face that dispatches global actions — `viewer.zig` included. `input.actionKey` is the one answer to which key an action has, and `Pane.canAct` (with `WebFace.canAct`) the one to whether it has something to act on: the pane menu greys by it, the command palette leaves the row out. A new action gets its row in `src/ui/commandcat.zig` (a test asks for it), which says in front of what and in which applications it is offered. `src/ui/debounce.zig` is the one debounced-write state machine: its `teardown()` FLUSHES a pending write instead of dropping it, which is why the tree sidebar and the file browser both keep a width changed in the last 400ms before close. `src/util/pathz.zig` owns path helpers (`makeParentDirs`). Each of these exists because the logic HAD been written twice.

## Subsystem guidance (loaded on demand)

Each subsystem's rules live in a nested `CLAUDE.md` that loads when you work in
that directory, and the reference detail behind them (measurements, wire
behaviour, why a rule exists) in `docs/internals/{ipc,mux,web}.md`, indexed by
section title at the end of the nested file. **Read the nested file, and the
sections that cover the code you are about to change** — the invariants below
hold whether or not they are loaded, because breaking one is how each was
learned. New detail goes in `docs/internals/`, wrapped under 100 columns: a
nested file is loaded in full every session, and tools cut long lines.

- **`src/ipc/CLAUDE.md`** — remote control, the MCP server, appdrive/termdrive,
  the browser tools.
  - MCP responses must stay newline-free (NDJSON framing).
  - Every appdrive/termdrive connection runs NON-BLOCKING with deadline recvs;
    plain blocking `recvFrame`/`recvExpect` must NOT be reintroduced on MCP paths.
  - Never always-stream native frames toward MCP clients — the backlog cap is
    what stopped screenshots lagging whole screens on busy apps.
  - Socket discovery in `resolveSocket` must skip `mux.sock`.
  - A new server-side capability (lane, backend, mode, optional dep) is
    a `capabilities` fact in the SAME commit, schema included; consumers
    must never have to fingerprint behaviour.
  - A held certificate error is ANSWERED by every client: headless fails
    closed (`accept_cert` opts one fingerprint in), the GUI asks its user,
    and both report it as a `cert` fact. A dropped `ev_cert_error` is a
    load that hangs forever.

- **`src/mux/CLAUDE.md`** — the session daemon, wire protocol, transports,
  Wayland app forwarding, audio, external displays.
  - The wire protocol carries **parsed events, never re-encoded escape
    sequences**; FrameType/EventTag bytes are append-only.
  - `sketerm-mux` links **libc only** — never hard-link GTK/GLib/freetype,
    EGL/GLES/libdrm, gdk-pixbuf, libopus or a video codec (x264, SVT-AV1,
    libavcodec: all dlopen'd) into it. `ldd` after touching its
    dep graph; `zig build mux-portable` is the musl check.
  - The GUI holds no `Pty` at all (a `Terminal` is only a daemon client).
    The `child_pid <= 0` guard in `Pty.reap`/`Pty.closeAndReap` must stay:
    without it a reaped pty would `waitpid(-1)` and reap another session's child.
  - Any process hosting a `Daemon` must answer `--keep` (display keepers are
    spawned as the daemon's own `/proc/self/exe`).
  - The broker↔worker control channel is `platform.controlSocketpair`, NOT a
    raw `socketpair` — Darwin has no AF_UNIX SEQPACKET at all, and its
    datagram size cap is a socket-buffer setting. A closed peer there is
    `recv() == -1`/ECONNRESET, so "channel gone" is `n <= 0`, never `n == 0`.
  - Every autostart path runs `relisten.reclaim` first, and it signals ONLY
    a daemon holding a live `mux-daemons/<pid>.json` record: an older
    orphan holds the user's shells and must never be signalled or killed.

- **`src/web/CLAUDE.md`** — the CEF browser helper (`sketerm-webengine`),
  with `src/ui/webface.zig`'s header as its GUI-side counterpart.
  - Startup order is fixed: `LD_PRELOAD` re-exec, `cef_api_hash` FIRST,
    our own argv parsed BEFORE `cef_execute_process` (Chromium rewrites
    the argv block in place), same argv to execute AND initialize.
  - `--ozone-platform=headless` spawns NO GPU process at all; only
    `=wayland` gives dma-buf frames.
  - CEF paces itself; external begin frames cost a constant ~30ms of
    input latency and must not become the default again.
  - Frames are `GdkTexture`s in GTK's scene graph, never a `GtkGLArea`
    (its integer scale factor double-resamples on fractional displays).
  - A blocking-webRequest decision is answered by the extension's
    background page INSIDE the helper — never routed to the GUI, never
    over the mux wire. Every held request is answered on every exit, and
    the deadline fails OPEN.

- **`src/ui/browser/CLAUDE.md`** (+ pointer in `src/filebrowser/`) — the file
  browser.
  - The GUI never touches the disk: every file op goes to the daemon.
  - `renderList` splices a WINDOW, not the whole store; a full renderList per
    delta is the storm that ate clicks and flickered hover for minutes.
  - Content mutations outside the delta path MUST call `tab.noteChangedFull`,
    or rows show stale cells.

- **`src/lsp/CLAUDE.md`** (+ `docs/lsp.md` for the full reference) — the
  editor's Language Server Protocol client.
  - Everything under `src/lsp/` is GTK-free and in BOTH test roots; the GTK
    and GLib side is `src/ui/editorlsp*.zig`. `config.zig` imports `lsp/servers.zig` and
    `config.zig` is compiled into `sketerm-mux`.
  - LSP `character` is UTF-16 code units by default — never index a rope with
    one; go through `lsp/position.zig`.
  - `didChange` ranges are captured by a `Document` observer (PRE-edit)
    and queued DESCENDING by offset.
  - Responses are revision-stamped and dropped when stale; a missing server
    degrades silently.

## Memory ownership

- All long-lived state via the process allocator each `main` creates from `src/util/gpa.zig`: libc malloc in release builds, Zig's `DebugAllocator` (leak and double-free checks) in the ReleaseSafe dev profile the rigs run. Never name `std.heap.DebugAllocator` in a shipped binary: with its checks compiled out it still never reuses a slot, which cost 3.3 us per small allocation and 80x the live size in resident memory. The daemon also calls `gpa.returnLargeBuffers()`, or every worker keeps its largest attach snapshot resident.
- An `Event`'s OSC/APC/DCS body is a heap slice the event owns; whoever applies or sends it frees it with `Event.deinit`. There is no parse arena.
- **A struct that keeps a raw `GtkWidget*` past the widget tree's lifetime must OWN a reference to it.** `ui/imhost.zig` is the worked example: `gtk_im_context_set_client_widget(NULL)` on a multicontext walks the OLD client widget, and GTK's Wayland IM module `g_set_object`s that widget — so the IM often holds its LAST reference and the widget's `::destroy` (the hook a face would sever from) cannot fire until the IM lets go. Every "sever it early enough" rule there was therefore unkeepable; ImHost refs its client widget in `attach` and unrefs at the END of `detach` instead, so a detach from ANY teardown path — pane close, standalone editor window finalize, `wlapp` window teardown — is safe. Do not re-add an ordering rule to replace it.
- **`Pane.severFaces()` is the single pre-teardown entry point**: IM, browser, editor, panel, web and app-embed faces, the surface's callbacks and the AT-SPI bridge, all idempotent, called by every path that is about to destroy a pane's widgets (`Window.unlistPane`, `closePane`, `swapPaneInPlace`, the tab-close sweep) and once more as a last resort from `Pane.deinit`. It replaced four hand-copied `detachIm(); detachBrowser();` lists that the editor face was never added to. Add a new face as a `paneface.Faces` slot and to `severFaces`, never to the call sites; `paneface.Slot.take`/`teardown` is the one copy of the two-phase detach order. A face's prepare-destroy is handed the pane's `widgets_dead` so the last-resort call cannot touch finalized widgets.
- **Three mechanisms stop a callback firing into freed user-data. Pick exactly ONE per allocation; they are not layers.** `g_signal_connect_object` is unavailable here (user-data is a Zig struct, not a GObject), so the question "does my data outlive this widget's callbacks?" has to be answered by hand every time. It has three answers:
  1. **The widget owns the data** — a `GDestroyNotify` as `g_signal_connect_data`'s 5th arg, or `g_object_set_data_full`. Correct *by construction*, so **prefer it whenever the data's lifetime may legitimately end with the widget**: GObject frees attached data at finalize, strictly after `::destroy` has been emitted from dispose, so no handler can run against freed memory and nobody has to remember anything. `menu.zig`/`prefs.zig` (notify), `panelwin.zig`/`browser/menu.zig`/`viewer.zig` (qdata) are the worked examples.
  2. **Disconnect at teardown** (`g_signal_handlers_disconnect_matched` with `G_SIGNAL_MATCH_DATA`) — for data that must OUTLIVE the widget or is shared by several widgets. Correct but *conditional*: it holds only if EVERY teardown path reaches the disconnect, so use it only where a single choke point guarantees that (the `severFaces` shape, `Pane.deinit`, a face's own `deinit`). `panel/view.zig`, `imhost.zig`, `remotectl.zig`, `configwatch.zig`. Owning a reference to the widget is NOT a substitute: our ref need not be the last one, so the widget's `::destroy` can still fire frames after we are freed.
  3. **A liveness fence** — for callbacks that are not widget-attached at all and so have no widget to hang ownership on: idle callbacks, timers, async socket replies, cross-thread handbacks. `DrainHandle` exists for exactly this. The nullable back-pointer variant (`CompCtx.view`, severed by `PanelView.deinit`) is the same idea for a context that must survive its owner.
- **Do not combine 1 and 2 — that combination is worse than either alone.** A `GDestroyNotify` on a signal connection runs when the CLOSURE is destroyed, and an explicit disconnect destroys the closure: the disconnect *is* the free. Any code that expected the data to survive the disconnect then has a use-after-free. (Qdata-at-finalize plus a disconnect is safely combinable, because there the free is tied to the object's finalize, not to the closure — `panelwin.zig` relies on that ordering.) The rule forbids *expecting the data to outlive the disconnect*, not the disconnect itself: deliberately disconnecting IN ORDER to free is correct and is how `tabsidebar.zig`'s `pruneTitleWatches` drops a per-page title watch — the `GDestroyNotify` runs, unregisters the context and releases the sidebar ref. Write it that way only where the notify is the single owner and the caller treats the context as gone immediately after. Where one context is user-data for several connections, exactly one owner: `panel/view.zig`'s `Compare` is owned by its qdata notify and *borrowed*, notify-free, by its four gesture controllers.
- **`src/ui/panel/canary.zig` is a DETECTOR, not a fourth mechanism.** Panel heap contexts carry a `magic: u32`, poisoned at free; every callback resolves user-data through `canary.live(T, user)` and bails on a mismatch. It cannot make a wrong lifetime right — it converts an undebuggable random crash into an immediate, obvious one at the first stale callback. The check must stay an explicit branch: what ships is ReleaseFast, where `std.debug.assert` compiles away.
- **Unsaved editor text is dropped only after somebody was asked.** A pane close or detach asks through `deferPaneDiscard` (`window.zig`), a tab close adds up `winfaces.paneDirtyCount` over its panes, a window close uses `winfaces.closeToll`, a session takeover refuses while the count is not 0. A new path that destroys an editor face needs one of these. `editorjournal.keep_unsaved` is set only around windows nobody confirmed closing (a signal, a logout); a release then writes a last recovery snapshot instead of discarding it.
- **The editor's OWN window asks nothing, because it keeps everything** (`editor_restore_session`, `src/ui/editorsession.zig`): every unsaved text is in the journal and the list of tabs in `editor-session.json` BEFORE the window goes (`EditorView.closing_keeps`), and only what could not be written is asked about. Its records carry `journal.Header.kept`: nobody else offers or prunes them, so a pane must never count them as recovered work. One window owns the session, by flock; text of any other window goes to the owner or waits for it.
- **A file the USER owns is replaced through `pathz.resolveLinks`**, so a link (`~/.zshrc -> dotfiles/zshrc`) stays a link and its target gets the text. App-owned state keeps replacing whatever is at the path.
- GTK signal contexts allocated on the heap (`*Ctx` types) **must** carry their own `allocator: std.mem.Allocator` and pass a matching destroy callback as `g_signal_connect_data`'s 5th arg. When the context owns nothing but itself that callback is `cast.destroyCtx(T)` (`src/util/cast.zig`) — do not hand-write another "resolve, then `allocator.destroy`" fn; every `add*Row` builder in `prefs.zig`, `menu.zig`'s `ActionSlot` and `menuchrome.zig`'s `HoverCtx` connections use it. Write a custom `freeXxxCtx` only when the context also owns slices or references that must be released first (`browser/locbar.zig`'s `PathCtx.free`). Skip the destroy-notify only when the user-data is the dialog's main `Ctx` (managed elsewhere) or is a non-heap pointer.
- Config lives in an arena: `applyConfigChange` clones into a fresh arena and frees the old one — anything holding config-arena slices (pane `font_path`, `active_profile`, `font_family`, …) must be re-pointed in that loop.
- **Pane-level settings are `ProfileSettings` bundles.** `Config.settings` IS the Default profile; `[profile.<name>]` sections are COMPLETE copies (seeded from Default at parse time — no inherit sentinels). Resolve a pane's bundle with `Config.profileSettings(name)` (empty/"default"/unknown → Default); never write field-by-field profile-vs-global fallbacks. App-level keys (window, mouse, keybinds, rendering flags, bells, background image/opacity) stay flat on `Config`.

## Debugging tips

- **Daemon log**: every daemon writes lifecycle + warnings to `$XDG_STATE_HOME/sketerm/mux.log` (all instances share it; `[pid]` attributes lines; rotated at 2MB to `.old`). `SKETERM_MUX_LOG=debug` adds wlhost tracing — pool mirror lifecycle (mapped/orphaned/reclaimed with incarnation serials) and commit pixel-path TRANSITIONS ("commit resolves NO mirror" is the silent-black-window failure class). `=off` disables the file, `=<path>` logs there at debug level. Warnings always also hit stderr. Module: `src/mux/log.zig` (libc-only, no allocator).
- `zig build replay -- capture.bin [cols rows]` replays raw PTY bytes through parser→Screen and dumps the grid — invaluable for "app X renders wrong" reports. Capture with a small `pty.fork` tee script.
- **Headless GUI testing: sketerm is its own display. NEVER Xvfb, never `GDK_BACKEND=x11`, never xdotool.** X11 changes the code under test: `GtkIMMulticontext` resolves to `GtkIMContextSimple` there, so IM/dead-key behaviour under Xvfb is not the behaviour on any Wayland compositor advertising `zwp_text_input_manager_v3` — an Xvfb run of smoke-e2e went green while dead keys were broken everywhere real. Any input- or compositor-related result from an X session is untrustworthy. The replacement is an external display session: `sketerm-mux display create --name <n> --ttl <secs> --json --socket <isolated mux.sock>` returns `{session, environment:{WAYLAND_DISPLAY, XDG_RUNTIME_DIR, PULSE_SERVER, LIBGL_ALWAYS_SOFTWARE}}` — export that to the GUI (**never derive `wl-*` paths yourself**), set `GDK_BACKEND=wayland` and unset `DISPLAY`. **Attach a viewer BEFORE starting the GUI**: the compositor brain is client-side, so an unattended hub never configures the toplevel it is handed and nothing ever paints. `src/smoke_e2e.zig` is the worked example (private daemon → display create → `appdrive.App.attachExisting` → GUI child → `waitFirstWindow`); the same `appdrive` API gives clicks/keys/screenshots/pixel diffs from Zig, and `sketerm mcp`'s app tools give them interactively. Destroy the session by name and kill pids exactly; `--ttl` is the orphan backstop. ALWAYS isolate `XDG_CONFIG_HOME`/`XDG_STATE_HOME` (prefs auto-saves would clobber the real config.conf) and set `SKETERM_APP_ID` so GApplication uniqueness doesn't reuse a live instance.
- **Dead keys ARE covered end to end** (`deadKeyStage` in `src/smoke_e2e.zig`). Two things make it possible: `sketerm-mux display create --kb-layout <name>` picks the session keymap (us/gb/fr/be/de), and `appdrive.App.tapKeyCodes` injects raw evdev HARDWARE keycodes on the seat. Use `tapKeyCodes` for anything with no codepoint of its own — `typeText`/`pressKey` go through `src/ipc/xkblayout.zig`, which maps CHARACTERS and skips every dead keysym, so `^` is untypable through them; evdev codes are keymap-independent and the session keymap does the rest (BE: 26 = `dead_circumflex`, 18 = `e`, i.e. xkb `<AD11>`/`<AD03>` minus the constant 8). The stage runs a SECOND display session (a session's keymap is fixed at creation) and a SECOND GUI instance, the latter deliberately WITHOUT `GTK_IM_MODULE=wayland`: that variable is what puts the main instance's editor face on a GtkIMMulticontext, and on Wayland a multicontext resolves to GTK's `wayland` IM module, which has no compose engine (see `src/ui/imhost.zig`). Composing is `GtkIMContextSimple`'s job. So the two instances test different halves and neither is redundant — the main one proves the IME/text-input-v3 path exists, the Belgian one proves `^`+`e` -> `ê` in both the terminal pane and an editor tab. Do not re-add an X path to "cover" any of this — X would test a different IM implementation.
- **A harness that starts a daemon out of process arms `lifetime.arm()` first** (`src/util/lifetime.zig`): a pipe whose read end is published as `$SKETERM_MUX_LIFETIME_FD` and inherited by every descendant, while only the harness holds the write end. `sketerm-mux` polls it and shuts down on EOF, so every broker below the harness (the one it spawned, the one `sketerm mcp` or a GUI autostarted, their workers) retires when the harness dies by ANY path, SIGKILL and panics included. Before this, 53 brokers from one day's smoke runs and a dozen from a consumer's IT suite were alive at night. `platform.dieWithParent` on exec'd children stays as the SIGKILL backstop for a wedged daemon; a forked child that does not exec must `dropWriteEnd()`.
- **Isolated test daemons: keep the socket path SHORT.** `sockaddr_un` caps at ~108 bytes; a daemon under a deep scratchpad path fails to bind (`BadPath`) and the GUI then silently autostarts the INSTALLED daemon instead. Use something like `/tmp/<short>/sketerm/mux.sock`.
- **macOS isolation needs an explicit socket, not just XDG vars.** On Darwin the runtime dir derives from `TMPDIR`, so isolating `XDG_CONFIG_HOME`/`XDG_STATE_HOME`/`SKETERM_APP_ID` per the recipe above is NOT enough: an "isolated" GUI still autostart-connects to the user's REAL daemon and its durable sessions (observed 2026-08-20 — an agent's test session appeared in the user's live mux.log). Always pass an explicit short `--socket` path (and point the GUI at it) on macOS.
- A `zig build test` run can fail spuriously in the OCR (tesseract) tests with leak warnings; rerun once before diagnosing.
- **`sketerm doctor` lists every sketerm process of the current user** (`src/procinv.zig`): daemons with the socket they should serve, session workers with their session name, file jobs, keepers, GUI subcommands, browser helpers. It identifies by executable, so it also finds daemons started before 0.1.5, which re-exec'd via `/proc/self/exe` with argv[0] `/proc/self/exe` and comm **"exe"** — invisible to `ps ax | grep sketerm` and `pgrep -x sketerm-mux` (a stale test daemon once silently kept serving an old binary for an hour this way). Every self-exec now passes argv[0] `sketerm-mux` and `mux_main` renames the process (`src/mux/selfexec.zig`). A daemon whose socket file is gone or answered by another daemon is a doctor WARNING: its sessions are alive and unreachable, and doctor says whether it takes the path back by itself (`src/mux/relisten.zig`) or is an older build that cannot. When hunting rig leftovers, start with doctor under the isolated env, then match `/proc/<pid>/environ` against the isolated dir.
- **`sketerm doctor` attaches to every listed session once** (view-only, read-only, then detach and close; `src/mux/attachprobe.zig`) and warns about each one that refuses, drops, sends no snapshot, or sends one that does not restore, naming the worker's pid and build (an adopted worker runs its old binary, which is how sessions list fine and attach never). TTL sessions are skipped: a viewer would postpone their expiry.
- **NEVER `pkill`/`killall`/`pgrep -f` on ANY "sketerm" name, including `pkill -x sketerm-mux`.** A by-name kill destroys the USER's real daemon and durable sessions (their running work), not just isolated test instances. There is no safe `pkill` here. Clean up a test instance by exact PID only: launch it under an isolated `XDG_RUNTIME_DIR`, capture the GUI pid at launch and kill just that; for its daemon, list read-only with `pgrep -x sketerm-mux` and kill ONLY the pid whose `/proc/<pid>/environ` contains YOUR isolated `XDG_RUNTIME_DIR=`. When unsure, leave the isolated process running rather than risk a broad kill.

## Commit style

Gitmoji + scope + short subject (≤70 chars), then a 2-3 line body explaining why. Examples from `git log`:
```
🐛 prefs: free row-builder signal contexts via GDestroyNotify
♻️ render: extract shared color resolution into style.zig
✨ goto_tab_1..9 actions (Alt+1..9)
📝 SESSION: log goto_tab_1..9
```
`🐛` bug fix · `✨` feature · `♻️` refactor · `✅` tests · `📝` docs/SESSION

`docs/SESSION.md` is a running log of what's landed; many `📝 SESSION:` commits update it after a feature commit. Keep that pattern when adding sizable features.

Design documents are never committed — proposals stay untracked in the working tree.

**The history is linear — there are NO merge commits, ever.** Integrate with
`git rebase` (or `git pull --rebase`, or `git cherry-pick`), never `git merge`.
This includes the parallel-agent worktree flow: a finished worktree branch is
rebased onto `master` and fast-forwarded, not merged. `git merge --no-ff`,
`git merge` of a diverged branch, and "Merge branch 'x'" subjects are all
forbidden. Set `git config pull.rebase true` and `git config merge.ff only` in a
fresh clone. Ten merge commits were force-rewritten out of the published history
on 2026-08-20; do not put them back.

**Commit messages carry no assistant trailers.** No `Co-Authored-By:` line for
Claude or any other model, and no `Claude-Session:` URL, even when a tool's own
instructions say to append one. The message ends at the last real sentence of
the body. Those trailers were force-rewritten out of every branch on 2026-08-20
along with the merges.

## Packaging

`dist/PKGBUILD` builds the locally-checked-out repo (no remote source) and packages `sketerm`, `sketerm-mux`, and `sketerm-webengine`. On an Arch-compatible makepkg/pacman host, run `cd dist && ./install.sh` (= `makepkg -sif`), or add `--no-install` to build with `makepkg -sf` without installing the resulting package. Because `-s` remains enabled, `--no-install` may still ask pacman to install missing build/runtime dependencies. **Plain `makepkg -si` is a trap**: `pkgver()` derives from HEAD and uncommitted changes do not move it, so rebuilding the same commit hits "A package has already been built", exits 13, and installs NOTHING while leaving the old binary in place. There is no `check()`: installing is not the time to run the suite. makepkg rewrites the `pkgver=` line on every build; a **clean filter keeps that out of git** so it no longer shows as a permanent local edit (which made `git pull` complain). `.gitattributes` marks `dist/PKGBUILD filter=pkgver`, and the driver lives in local git config — **a fresh clone must set it up or the dirt comes back**:

Run `dist/test-install.sh` for the rootless installer regression test. It uses fake package-manager probes and runs `PKGBUILD.build()`/`package()` against temporary outputs; it never installs a package.

The dpkg `--deps` path intentionally does not request a `zig` package because supported Debian/Ubuntu releases do not consistently provide a supported toolchain; install Zig 0.16.x or 0.17.x separately, and the installer rejects any other version before building.

Installer makepkg passthrough is deliberately an allowlist, not makepkg's full CLI: exact non-relocating options listed by `dist/install.sh --help` are preserved byte-for-byte, while long abbreviations, positional/environment arguments, `--config` (makepkg sources it as shell), `-D`/`--dir`, `-p`, install-enabling options, and modes that skip the requested package build are rejected. This keeps the installer anchored to `dist/PKGBUILD` and makes `--no-install` authoritative. It still passes `-s`, so dependency installation is possible even in no-install mode.

`dist/stage.sh` is the single implementation of version derivation (`sketerm_pkgver`), the build recipe (`sketerm_build`) and the package content (`sketerm_stage`), used by both `PKGBUILD` and the dpkg/plain paths — each caller is one line, and `dist/test-install.sh` asserts the two backends still agree. Only the CEF paths differ: `install.sh` passes the probed `$CEF_INCLUDE`/`$CEF_LIB`, while `PKGBUILD` passes the distro locations as literals so the Arch package cannot be redirected by the caller's environment. GUI packages therefore stage the same five identities, icons, portal files, and shared assets. Non-Arch paths also build and package `sketerm-webengine` when `CEF_INCLUDE` and `CEF_LIB` identify a system CEF header/runtime pair (defaults `/usr/include/cef` and `/usr/lib/cef`); without one, the browser identity still ships but the installer warns explicitly that the helper is omitted. On dpkg hosts, `--deps` installs GUI development packages before the eligibility probe for GUI/auto mode. Without `--deps`, `--gui-only` fails on missing/old dependencies and auto mode degrades to mux-only with a warning.

The GitHub release asset, a headless browser-server bundle for Docker images, is built by `dist/headless/build.sh` from HEAD in a pinned container; `docs/release.md` is how a release is cut.

```bash
git config filter.pkgver.clean  "sed -E 's/^pkgver=.*/pkgver=0.0.0/'"
git config filter.pkgver.smudge cat
```

The stored `pkgver=0.0.0` is a deliberate placeholder: `pkgver()` derives the real version from `build.zig.zon` at build time, so the committed value is never read for anything. The filter masks ONLY that one assignment line — every other edit to PKGBUILD still diffs normally, and a clone without the driver configured degrades gracefully (git no-ops on an undefined filter).

**The semver has exactly one source of truth: `.version` in `build.zig.zon`.** `build.zig` imports the zon and hands the string to every target as `build_options.version`; `src/version.zig` re-exports it (with the `:0` sentinel re-attached, since callers pass it to `fprintf`) for the GUI, the daemon and the MCP server, which is how `sketerm doctor` detects binary skew. `pkgver()` greps the same line and appends `.r<commit-count>.g<sha>`. Bump that one line and everything moves together — never hardcode a version anywhere else. Consequence: **any module importing `src/version.zig` must be in a target that has a `build_options` module**, and a new option set must add `version` or that target won't compile (`addFactOptions` in `build.zig` does it for the shared ones, `web_opts` for itself).

Five desktop entries and five app icons ship for the terminal, file manager, viewer, editor, and browser because **each mode is its own application identity**. `sketerm files` registers the GApplication id `dev.sker.sketerm.files` and sets the matching prgname, so on Wayland the toplevel app_id and on X11 the WM_CLASS are that string and KDE gives the file manager its own taskbar entry and icon (a per-window `gtk_window_set_icon_name` cannot do this). `data/dev.sker.sketerm.desktop` + `data/icons/hicolor/scalable/apps/dev.sker.sketerm.svg` are the terminal; `data/dev.sker.sketerm.files.desktop` + `data/icons/hicolor/scalable/apps/dev.sker.sketerm.files.svg` are the file manager, and the latter declares `MimeType=inode/directory;x-scheme-handler/file;` so it can be set as the default file manager. `data/dev.sker.sketerm.web.desktop` + `data/icons/hicolor/scalable/apps/dev.sker.sketerm.web.svg` are the browser (`sketerm web [url]`, or the `sketerm-web` hardlink), declaring `x-scheme-handler/http;x-scheme-handler/https;text/html;application/xhtml+xml;` so it can be set as the default browser; its `Exec=sketerm-web %U` runs the argv0 identity hardlink `dist/stage.sh` creates beside the files/viewer/editor ones, which is free to carry that name because the CEF helper is `sketerm-webengine` and only the exact basename is matched. `StartupWMClass` in each entry MUST stay equal to its app id. **Every SVG under `data/icons/hicolor/scalable/{apps,actions}` is staged by glob, never by a hand-written list, and `dist/test-install.sh` drift-tests both directions** — every `sketerm-*-symbolic` name `src/` asks for has a file, and every bundled file reaches both backends' staged trees (a list is how the bookmark button shipped as the text "Bookmark"). This is additive: a browser face on a pane inside a terminal window (palette `new_browser_tab`/`new_browser_split`, `cli new-browser-tab`, `sketerm files --here|--tab`) is unrelated to the files identity and must keep working. Terminfo source at `terminfo/sketerm-256color.src` — `tic`-compiled into `/usr/share/terminfo` by the PKGBUILD.
