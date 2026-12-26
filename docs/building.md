# Building: dependencies, profiles, two Zig versions

`zig build --help` lists every step with its own description. Which tests to run is in
`docs/testing.md`, packages are in `docs/packaging.md`, a Mac is in `docs/macos.md`.

## What is linked where

System C libraries of the GUI: `gtk4`, `libadwaita-1`, `freetype2`, `harfbuzz`, `epoxy`,
`fribidi`, `fontconfig`, `libvpx` (VP9/WebM app-window recording); on Linux also
`gtk4-layer-shell` for the drop-down window, `libpulse` for remote audio and X11 for `WM_CLASS`.
None of all these may reach the daemon, which links libc only.

- Vendored: `stb_image.h`/`stb_image_write.h`/`msf_gif.h` for image + GIF encode and a
  Tree-sitter runtime (`vendor/tree-sitter/`). The upstream grammars are downloaded by the build
  at the commits and checksums pinned in `src/editor/grammars.zig` (editor syntax highlighting):
  fetched and compiled for the GUI/test targets ONLY, never for `sketerm-mux`; grammar sources
  are never committed.
- Forwarded-app video codecs (x264, SVT-AV1, libavcodec) are never linked: `-Dvideo` compiles
  header-only shims that `dlopen` them at runtime (`docs/app-video.md`).
- `cef` is an OPTIONAL dependency of `sketerm-webengine` alone: nothing else links it, and the
  GUI degrades to "no browser" when it is absent.

GUI system-package resolution is attached to reachable compile/TranslateC steps, never performed
eagerly while constructing the graph (the two configure-time fribidi probes and the `-Dvideo`
header auto-detection, which build_options needs before the graph exists, are the deliberate
exceptions). `dist/test-mux-build.sh` injects a pkg-config that rejects every GUI package and
runs real `mux`/`mux-portable` builds; keep it passing when changing build dependencies.

## Two codegen profiles

Declared at the top of `build.zig`.

- **RELEASE** (install, `mux`, `mcp-standalone`, `mux-portable`, dist/ packaging, benchmarks,
  GUI/GL render rigs) is LLVM at `-Doptimize` (default `ReleaseFast`) linked by LLD on Linux.
  `-Doptimize=ReleaseSafe` has been reported to fail in translate-c, which is why dev keeps the C
  translations at `-Doptimize`. `Debug` through LLD fails to link on Arch + gcc 15 (gcc 15's
  `.sframe` section in `crt1.o`).
- **DEV** (the unit-test roots, the headless smoke rigs and the sketerm-mux/sketerm-mcp/GUI
  binaries they drive) is Zig's self-hosted x86 backend + linker, which link libc and GTK fine:
  the executables in `ReleaseSafe` with C sanitizers off, the test roots at `-Doptimize`. They
  compile in seconds to a minute instead of many minutes. Use `-Dtest-llvm=true` only for
  production-codegen parity or a suspected compiler-specific failure.

Dev artifacts carry the constant commit stamp `dev` (`-Dstamp=true` for the real one) so a commit
does not invalidate every test unit.

## The `glib` build option

`build.zig` defines a bool `build_options.glib`. GUI targets get `true`; `sketerm-mux` and
`smoke-mux` get `false` plus the lean `configureCoreDeps` dependency set (libc only). It gates
GLib-only code inside modules BOTH dependency sets compile; today that is `ui/panel/assets.zig`'s
GObject refcounting. Anything imported by the mux side (`src/mux/*`, parser, grid) must stay free
of GTK/GLib references.

## Build-time gates

All are dependencies of `test`, `test-core`, `check-core` and `test-web`.

- **Test roots** (`dist/test-test-roots.sh`): `docs/testing.md`, "The two test roots".
- **`zig build lint-errdefer`** (`src/lint_errdefer.zig`). Zig 0.16 accepts `errdefer` in a
  function that cannot return an error, compiles it clean, and then never runs it: every
  `catch return` inside such a function skips the rollback while reading as correct cleanup. It
  is an AST walk over `std.zig.Ast`, so comments, strings and disabled branches are classified
  rather than guessed; when it flags you, give the function an error return instead of deleting
  the `errdefer`.
- **`zig build lint-env-removal`** (`dist/test-env-removal.sh`): an environment variable is
  removed only with `env.unset` from `src/util/env.zig`. A raw `unsetenv` leaves a hole in the
  array Zig's std still scans, and the process dies at its next print to stderr.
- **`zig build lint-zig16-builtins`** (`dist/test-zig16-builtins.sh`): see "Format with 0.16's
  `zig fmt`" below.

## Zig 0.16+ std-library quirks

- `std.posix` has **no** socket/bind/listen/accept/connect/mkdir/unlink/fcntl/getenv. Use libc
  through `@import("c.zig").c` (or the `cbindings` module in non-GUI targets).
  `std.posix.errno(ret)` still works for errno decoding.
- `std.process.argsAlloc`/`argsWithAllocator` are gone:
  `pub fn main(init: std.process.Init.Minimal)` + `init.args.vector` (see `main.zig`,
  `mux_main.zig`).
- `std.time.milliTimestamp`, `std.crypto.random`, `std.meta.intToEnum` are gone. Use
  `src/util/clock.zig` (`nowMs`/`nowUs`/`nowNs` monotonic, `wallMs` wall: the ONE home for that
  arithmetic, importable from both dependency sets), `c.getentropy`, `std.enums.fromInt`.
- File IO via libc (`c.fopen`/`c.open`): `std.fs.cwd()` is gone (see `config.zig`).
- `std.Thread` has **no `Mutex`/`Condition`** (they moved behind an `Io` instance). Cross-thread
  state uses the repo's one spinlock, `src/util/spinlock.zig`, whose docblock documents why (and
  what a spinlock must never be held across). A condvar would need `pthread.h`, which is
  deliberately absent from `vendor/cimport_core.h`; adding it (musl-clean) is the right fix if a
  core-side module ever truly needs one, rather than more spinlocks.
- ArrayLists are unmanaged: `.empty`, `list.append(allocator, x)`.
- `std.Io.Writer.Allocating` for JSON stringify targets. `@abs(i64)` returns `u64`.
- `std.process.Child.run` is gone. Inside `build.zig` use `b.run` / `b.runAllowFail`
  (configure-time subprocesses, e.g. the git describe embed).

## C headers

`@cImport` is not used anywhere (0.17 removed it outright): every C header goes through an
out-of-process TranslateC step (+ sed fixup for the GTK set; Aro can't parse GTK headers
in-process). Translated bindings land at `.zig-cache/o/*/cimport_root_fixed.zig` (GUI set) and
`cimport_core_fixed.zig` (mux set): **grep there to check whether a C symbol exists before using
it**.

New C headers go in `vendor/cimport_root.h`; headers the mux side needs ALSO go in
`vendor/cimport_core.h`, which must stay translatable against musl (no GTK/glibc-only headers;
`zig build mux-portable` is the check). OS-specific headers are `#ifdef __linux__`-gated in
`vendor/cimport_*.h`. Smaller dedicated sets exist too: `tree_sitter/api.h` is
`@import("tree_sitter")` (`buildTreeSitter`) and `<epoxy/egl.h>` is `@import("egl")` for the GL
rigs (`vendor/cimport_egl.h`, `addEgl`).

## Building on both 0.16 and 0.17

Write code that compiles on BOTH; the install script and PKGBUILD accept 0.16.0 up to (not
including) 0.18.0, and `build.zig.zon`'s `minimum_zig_version` stays 0.16.0. The extracted 0.16
toolchain is the way to check the other side (`/var/cache/pacman/pkg/zig-0.16.0-*.pkg.tar.zst`
unpacks to a runnable `usr/bin/zig`). What breaks:

- **No `**` array/string repetition** (removed in 0.17). Arrays: `@as([n]T, @splat(v))` or a
  typed `var x: [n]T = @splat(v)`. A single repeated byte as a string:
  `&@as([n:0]u8, @splat('x'))`. Keep the `:0`: `"x" ** n` was NUL-terminated, and a sentinel-less
  array still coerces to a C `[*c]` parameter, so dropping it compiles and then reads past the
  end (`setenv` did). Longer strings: `src/util/repeat.zig`'s `repeat("ab", n)`.
- **Reflection goes through `src/util/reflect.zig`** (`fields(T)`, `declNames(T)`,
  `StructFieldAttributes`, per-field `defaultValue()`): 0.17 reshaped `std.builtin.Type` into
  struct-of-arrays (`field_names`/`field_types`/`field_attrs`) and made `std.meta.fields` a
  compile error, so `@typeInfo(T).@"struct".fields` compiles on one version only.
- **Renamed std API, use the spelling both have**: `std.fmt.bufPrintSentinel(buf, fmt, args, 0)`
  (not `bufPrintZ`), `allocator.dupeSentinel(T, x, 0)` (not `dupeZ`), `std.ascii.findIgnoreCase`
  (not `indexOfIgnoreCase`), `EnumSet`/static bit set `.empty`/`.full` (not
  `initEmpty()`/`initFull()`), `std.hash.Crc32`. An `ArrayList` is no longer a plain
  `{items, capacity}` literal (0.17 added `pointer_stability`): `.initBuffer(&arr)` then set
  `items.len`.
- **`@hasDecl` sees only `pub` declarations on 0.17**, even in the declaring file, silently.
  Anything probed by `@hasDecl` (e.g. `web/protocol.zig`'s `encodeTo`/`decodeFrom`) must be
  `pub`.
- **`std.testing.allocator` is `SafeAllocator` on 0.17.** It grows buffers in place depending on
  heap layout and poisons freed memory even in ReleaseFast. An allocation-failure test therefore
  backs its `FailingAllocator` / `checkAllAllocationFailures` with `src/util/testalloc.zig`'s
  `no_resize` (else counts are nondeterministic and growths skip injection), and a use-after-free
  that 0.16 silently tolerated crashes (the `editor_layout` tests read a `line()` cache entry
  after the next `line()` freed it).
- `errdefer |err|` is gone (0.17), as is `@cImport`.
- **Format with 0.16's `zig fmt`, never 0.17's.** 0.17's formatter rewrites `@intFromEnum` to
  `@backingInt` and `@enumFromInt` to `@fromBackingInt` (about a thousand sites in `src/`), and
  0.16 rejects both as "invalid builtin function". `lint-zig16-builtins` fails the build on
  either.

### `build.zig` itself

Build API differences live in `build.zig`'s `compat` struct (`b.root` vs `b.build_root`,
`addPassthruArgs` vs `b.args`, install paths as `LazyPath`s since `getInstallPath` is gone,
configure inputs declared with `dependOn*`). Spell optimize modes `Optimize.ReleaseFast`, never
`.ReleaseFast` (0.17's tags are `.fast`/`.safe`; `-Doptimize=ReleaseFast` still parses on both).

0.17 runs steps in a separate maker process with `zig build`'s own environment, so nothing
build.zig puts in `b.graph.environ_map` reaches pkg-config or a Run step's child unless set on
that step:

- The virtual `sketerm-gui.pc` only resolves when the caller exported `vendor/pkgconfig`,
  otherwise its `Requires:` roster is linked per package (fine on ELF; on macOS the GUI steps
  fail with the export to run, see `registerGuiPkgConfigPath`).
- The unit-test daemon path is `build_options.test_mux_bin` for the same reason
  (`selfexec.binOverride`), not an env var.
- 0.17 also fails `.force` pkg-config lookups on any unmodelled cflag (Arch's gtk4 has
  `-mfpmath=sse`), hence `compat.pkg_config_required` + the `pkg-config --exists` gate step.
