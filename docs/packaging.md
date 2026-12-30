# Packaging

The GitHub release asset (the headless browser-server bundle) is another matter:
`docs/release.md`.

## Arch

`dist/PKGBUILD` builds the locally-checked-out repo (no remote source) and packages `sketerm`,
`sketerm-mux`, and `sketerm-webengine`. On an Arch-compatible makepkg/pacman host, run
`cd dist && ./install.sh` (= `makepkg -sif`), or add `--no-install` to build with `makepkg -sf`
without installing the resulting package. Because `-s` remains enabled, `--no-install` may still
ask pacman to install missing build/runtime dependencies. There is no `check()`: installing is
not the time to run the suite.

**Plain `makepkg -si` is a trap**: `pkgver()` derives from HEAD and uncommitted changes do not
move it, so rebuilding the same commit hits "A package has already been built", exits 13, and
installs NOTHING while leaving the old binary in place.

## The `pkgver=` line and its filter

makepkg rewrites the `pkgver=` line on every build; a **clean filter keeps that out of git** so
it no longer shows as a permanent local edit (which made `git pull` complain). `.gitattributes`
marks `dist/PKGBUILD filter=pkgver`, and the driver lives in local git config: **a fresh clone
must set it up or the dirt comes back**:

```bash
git config filter.pkgver.clean  "sed -E 's/^pkgver=.*/pkgver=0.0.0/'"
git config filter.pkgver.smudge cat
```

The stored `pkgver=0.0.0` is a deliberate placeholder: `pkgver()` derives the real version from
`build.zig.zon` at build time, so the committed value is never read for anything. The filter
masks ONLY that one assignment line: every other edit to PKGBUILD still diffs normally, and a
clone without the driver configured degrades gracefully (git no-ops on an undefined filter).

## The version has one source

**It is `.version` in `build.zig.zon`.** `build.zig` imports the zon and hands the string to
every target as `build_options.version`; `src/version.zig` re-exports it (with the `:0` sentinel
re-attached, since callers pass it to `fprintf`) for the GUI, the daemon and the MCP server,
which is how `sketerm doctor` detects binary skew. `pkgver()` greps the same line and appends
`.r<commit-count>.g<sha>`. Bump that one line and everything moves together; never hardcode a
version anywhere else.

Consequence: **any module importing `src/version.zig` must be in a target that has a
`build_options` module**, and a new option set must add `version` or that target won't compile
(`addFactOptions` in `build.zig` does it for the shared ones, `web_opts` for itself).

## `install.sh`

`dist/test-install.sh` is its rootless regression test. It uses fake package-manager probes and
runs `PKGBUILD.build()`/`package()` against temporary outputs; it never installs a package.

- The dpkg `--deps` path intentionally does not request a `zig` package because supported
  Debian/Ubuntu releases do not consistently provide a supported toolchain; install Zig 0.16.x or
  0.17.x separately, and the installer rejects any other version before building.
- makepkg passthrough is deliberately an allowlist, not makepkg's full CLI: exact non-relocating
  options listed by `dist/install.sh --help` are preserved byte-for-byte, while long
  abbreviations, positional/environment arguments, `--config` (makepkg sources it as shell),
  `-D`/`--dir`, `-p`, install-enabling options, and modes that skip the requested package build
  are rejected. This keeps the installer anchored to `dist/PKGBUILD` and makes `--no-install`
  authoritative. It still passes `-s`, so dependency installation is possible even in no-install
  mode.
- On dpkg hosts, `--deps` installs GUI development packages before the eligibility probe for
  GUI/auto mode. Without `--deps`, `--gui-only` fails on missing/old dependencies and auto mode
  degrades to mux-only with a warning.
- Without makepkg and dpkg it is a plain install into `--prefix`, which owns what its manifest
  (`share/sketerm/plain-install-manifest`) lists. It takes sudo only where a directory it writes to
  is not the caller's own. Files are copied to `<prefix>/.sketerm-install` and renamed into place:
  copied straight over the prefix they failed on Linux while the daemon ran ("Text file busy"), and
  directories that were there took the staged ones' permissions.
- **On macOS** that is the path taken, with `~/.local` as the prefix. It asks for no libpulse and
  no layer-shell, builds the browser helper against what `zig build fetch-cef` downloaded and
  installs it as the bundle in `lib/sketerm/`, leaves out desktop entries, portal, D-Bus and
  systemd files, and carries the x86_64 Linux daemon for `sketerm ssh`.
- `install.sh` and `stage.sh` run on macOS's own tools and its bash 3.2: no `install -D`, no
  `find -printf`, and `mktemp -d` only with a template (it ignores `TMPDIR` otherwise).
  `dist/test-install.sh` runs on both systems (bash 4 for the test itself).

## `stage.sh` is the one recipe

`dist/stage.sh` is the single implementation of version derivation (`sketerm_pkgver`), the build
recipe (`sketerm_build`) and the package content (`sketerm_stage`), used by both `PKGBUILD` and
the dpkg/plain paths: each caller is one line, and `dist/test-install.sh` asserts the two
backends still agree. GUI packages therefore stage the same five identities, icons, portal files,
and shared assets.

Only the CEF paths differ: `install.sh` passes the probed `$CEF_INCLUDE`/`$CEF_LIB`, while
`PKGBUILD` passes the distro locations as literals so the Arch package cannot be redirected by
the caller's environment. Non-Arch paths also build and package `sketerm-webengine` when
`CEF_INCLUDE` and `CEF_LIB` identify a system CEF header/runtime pair (defaults
`/usr/include/cef` and `/usr/lib/cef`); without one, the browser identity still ships but the
installer warns explicitly that the helper is omitted.

## Five application identities

Five desktop entries and five app icons ship for the terminal, file manager, viewer, editor, and
browser because **each mode is its own application identity**. `sketerm files` registers the
GApplication id `dev.sker.sketerm.files` and sets the matching prgname, so on Wayland the
toplevel app_id and on X11 the WM_CLASS are that string and KDE gives the file manager its own
taskbar entry and icon (a per-window `gtk_window_set_icon_name` cannot do this).
**`StartupWMClass` in each entry MUST stay equal to its app id.**

- `data/dev.sker.sketerm.desktop` + `data/icons/hicolor/scalable/apps/dev.sker.sketerm.svg` are
  the terminal; the others add `.files`, `.viewer`, `.editor`, `.web` to both names.
- The file manager declares `MimeType=inode/directory;x-scheme-handler/file;` so it can be set as
  the default file manager.
- The browser (`sketerm web [url]`, or the `sketerm-web` hardlink) declares the types
  `x-scheme-handler/http`, `x-scheme-handler/https`, `text/html` and `application/xhtml+xml` so
  it can be set as the default browser. Its `Exec=sketerm-web %U` runs the argv0 identity
  hardlink `dist/stage.sh` creates beside the files/viewer/editor ones, which is free to carry
  that name because the CEF helper is `sketerm-webengine` and only the exact basename is matched.

This is additive: a browser face on a pane inside a terminal window (palette
`new_browser_tab`/`new_browser_split`, `cli new-browser-tab`, `sketerm files --here|--tab`) is
unrelated to the files identity and must keep working.

## Icons and terminfo

**Every SVG under `data/icons/hicolor/scalable/{apps,actions}` is staged by glob, never by a
hand-written list, and `dist/test-install.sh` drift-tests both directions**: every
`sketerm-*-symbolic` name `src/` asks for has a file, and every bundled file reaches both
backends' staged trees (a list is how the bookmark button shipped as the text "Bookmark").

Terminfo source at `terminfo/sketerm-256color.src`, `tic`-compiled into `/usr/share/terminfo` by
the PKGBUILD.
