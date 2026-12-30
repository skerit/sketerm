#!/usr/bin/env bash

set -euo pipefail

here=$(dirname "$(readlink -f "$0")")
root=$(readlink -f "$here/..")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fakebin="$work/bin"
mkdir -p "$fakebin"
real_dpkg_deb=$(command -v dpkg-deb || true)

cat > "$fakebin/pkg-config" <<'EOF'
#!/usr/bin/env bash
if [ -n "${INSTALL_TEST_PKG_CONFIG_LOG:-}" ]; then
    printf '<pkg-config>' >> "$INSTALL_TEST_PKG_CONFIG_LOG"
    printf ' <%s>' "$@" >> "$INSTALL_TEST_PKG_CONFIG_LOG"
    printf '\n' >> "$INSTALL_TEST_PKG_CONFIG_LOG"
fi
for missing in ${INSTALL_TEST_PKG_CONFIG_MISSING:-}; do
    # A module this "release" never ships, whatever --deps installed.
    if [ "${1:-}" = --modversion ] && [ "${2:-}" = "$missing" ]; then
        printf 'missing development package\n' >&2
        exit 88
    fi
done
if [ "${INSTALL_TEST_PKG_CONFIG_FAIL:-0}" -eq 1 ] \
        && [ ! -e "${INSTALL_TEST_DEPS_READY:-/no/such/file}" ]; then
    printf 'missing development package\n' >&2
    exit 88
fi
printf '99.0\n'
EOF

cat > "$fakebin/makepkg" <<'EOF'
#!/usr/bin/env bash
printf '%s\0' "$@" > "$INSTALL_TEST_ARGV"
printf '%s\n' "$PWD" > "$INSTALL_TEST_CWD"
status=${INSTALL_TEST_STATUS:-0}
if [ "$status" -ne 0 ]; then
    printf 'fake makepkg failure\n' >&2
fi
exit "$status"
EOF

cat > "$fakebin/tic" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$fakebin/pacman" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$fakebin/zig" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = version ] || exit 89
printf '%s\n' "${INSTALL_TEST_ZIG_VERSION:-0.16.0}"
EOF

chmod +x "$fakebin/pkg-config" "$fakebin/makepkg" "$fakebin/tic" \
    "$fakebin/pacman" "$fakebin/zig"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_argv() {
    local expected="$work/expected-argv"
    printf '%s\0' "$@" > "$expected"
    cmp -s "$expected" "$INSTALL_TEST_ARGV" \
        || fail "makepkg argv did not match"
}

run_installer() {
    local output=$1
    shift
    PATH="$fakebin:$PATH" \
        INSTALL_TEST_ARGV="$work/actual-argv" \
        INSTALL_TEST_CWD="$work/actual-cwd" \
        "$here/install.sh" "$@" > "$output" 2>&1
}

INSTALL_TEST_ARGV="$work/actual-argv"
INSTALL_TEST_CWD="$work/actual-cwd"

INSTALL_TEST_PKG_CONFIG_FAIL=1 run_installer "$work/help.out" --help
[[ "$(<"$work/help.out")" == *"./install.sh --no-install"* ]] \
    || fail "help omitted documented installer flags"
[[ "$(<"$work/help.out")" != *"set -euo pipefail"* ]] \
    || fail "help leaked installer implementation"

run_installer "$work/normal.out" \
    --gui-only --deps \
    -cLm --key "/tmp/installer-dir pfile" '--key=literal*'
assert_argv -sif -cLm --key "/tmp/installer-dir pfile" '--key=literal*'
[ "$(<"$INSTALL_TEST_CWD")" = "$here" ] \
    || fail "makepkg did not run from dist"

run_installer "$work/no-install.out" \
    --gui-only --no-install -- -A --nocheck --key=/tmp/installer-dir-pfile
assert_argv -sf -A --nocheck --key=/tmp/installer-dir-pfile

INSTALL_TEST_PKG_CONFIG_FAIL=1 run_installer "$work/missing-deps.out" --deps
assert_argv -sif

set +e
INSTALL_TEST_ZIG_VERSION=0.15.2 run_installer "$work/arch-bad-zig.out" --no-install
status=$?
set -e
[ "$status" -eq 1 ] || fail "Arch path accepted Zig 0.15.2"
[[ "$(<"$work/arch-bad-zig.out")" == *"requires Zig 0.16.x or 0.17.x"* ]] \
    || fail "Arch path gave no Zig 0.16.x or 0.17.x guidance"

for rejected in -i -cif --install --inst --insta --instal --needed --asdeps \
                -D -D/tmp/installer-dir -cD/tmp/installer-dir -p -pfile \
                --d=/tmp/build --di=/tmp/build --dir=/tmp/build; do
    set +e
    run_installer "$work/rejected.out" --no-install -- "$rejected"
    status=$?
    set -e
    [ "$status" -eq 1 ] || fail "unsafe makepkg option was accepted: $rejected"
    case "$rejected" in
        *D*|-p*|--d*)
            [[ "$(<"$work/rejected.out")" == *"source-relocating makepkg options"* ]] \
                || fail "relocating option had the wrong failure: $rejected" ;;
    esac
done

for rejected in -o -R -S --packagelist --printsrcinfo --verifysource \
                --config=/tmp/makepkg.conf 'CFLAGS=-pipe'; do
    set +e
    run_installer "$work/rejected.out" -- "$rejected"
    status=$?
    set -e
    [ "$status" -eq 1 ] || fail "non-building makepkg argument was accepted: $rejected"
done

set +e
PATH="$fakebin:$PATH" \
    INSTALL_TEST_ARGV="$work/actual-argv" \
    INSTALL_TEST_CWD="$work/actual-cwd" \
    INSTALL_TEST_STATUS=23 \
    "$here/install.sh" --gui-only > "$work/failure.out" 2>&1
status=$?
set -e
[ "$status" -eq 23 ] || fail "makepkg failure status was not preserved"

set +e
run_installer "$work/non-arch.out" --mux-only --nocheck
status=$?
set -e
[ "$status" -eq 1 ] || fail "non-Arch passthrough arguments were not rejected"
[[ "$(<"$work/non-arch.out")" == *"makepkg passthrough arguments require"* ]] \
    || fail "non-Arch passthrough failure was not explicit"

set +e
run_installer "$work/conflict.out" --mux-only --gui-only
status=$?
set -e
[ "$status" -eq 1 ] || fail "conflicting build modes were not rejected"

set +e
run_installer "$work/prefix.out" --prefix --no-install
status=$?
set -e
[ "$status" -eq 1 ] || fail "missing --prefix value was not rejected"

set +e
run_installer "$work/empty-prefix.out" --prefix ''
status=$?
set -e
[ "$status" -eq 1 ] || fail "empty --prefix value was not rejected"

set +e
run_installer "$work/arch-prefix.out" --gui-only --prefix "/unused prefix"
status=$?
set -e
[ "$status" -eq 1 ] || fail "Arch --prefix was not rejected"
[[ "$(<"$work/arch-prefix.out")" == *"--prefix applies only to plain installs"* ]] \
    || fail "Arch --prefix failure was not explicit"

fixture="$work/package-source"
export INSTALL_TEST_LIBRARY_DIR="$fixture/libraries"
mkdir -p "$fixture/dist" "$fixture/zig-out/bin" "$work/pkg" "$INSTALL_TEST_LIBRARY_DIR"
: > "$INSTALL_TEST_LIBRARY_DIR/libdelta-real.so"
ln -s libdelta-real.so "$INSTALL_TEST_LIBRARY_DIR/libdelta.so"
: > "$INSTALL_TEST_LIBRARY_DIR/libunowned.so"
cp "$here/install.sh" "$fixture/dist/install.sh"
cp "$here/stage.sh" "$fixture/dist/stage.sh"
ln -s "$root/data" "$fixture/data"
ln -s "$root/terminfo" "$fixture/terminfo"
ln -s "$root/LICENSE" "$fixture/LICENSE"
ln -s "$root/build.zig.zon" "$fixture/build.zig.zon"
ln -s "$root/build.zig" "$fixture/build.zig"
[ "$(grep -m1 minimum_zig_version "$root/build.zig.zon")" = \
    '    .minimum_zig_version = "0.16.0",' ] \
    || fail "build.zig.zon does not require Zig 0.16.0"
source "$here/stage.sh"
mapfile -t foreign_portables < <(
    for target in $(sketerm_portable_foreign_targets); do
        sketerm_portable_artifact_name "$target"
    done)
[ "${#foreign_portables[@]}" -ge 1 ] || fail "stage.sh lists no foreign portable targets"
for binary in sketerm sketerm-mux sketerm-mux-portable sketerm-webengine \
        "${foreign_portables[@]}"; do
    cp "$(type -P true)" "$fixture/zig-out/bin/$binary"
done

cat > "$fakebin/zig" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = version ]; then
    printf '%s\n' "${INSTALL_TEST_ZIG_VERSION:-0.16.0}"
    exit 0
fi
if [ "${INSTALL_TEST_ZIG_PROBE_FRIBIDI:-0}" -eq 1 ] \
        && [ "${1:-}" = build ]; then
    pkg-config --cflags-only-I fribidi >/dev/null
fi
printf '<call>' >> "$INSTALL_TEST_ZIG_LOG"
printf ' <%s>' "$@" >> "$INSTALL_TEST_ZIG_LOG"
printf '\n' >> "$INSTALL_TEST_ZIG_LOG"
EOF

cat > "$fakebin/dpkg-query" <<'EOF'
#!/usr/bin/env bash
for never in ${INSTALL_TEST_DPKG_NEVER_INSTALLED:-}; do
    # A package no apt call of this run can install (optional deps).
    [ "${3:-}" = "$never" ] && exit 1
done
if [ "${INSTALL_TEST_DEPS_MISSING:-0}" -eq 1 ] \
        && [ ! -e "${INSTALL_TEST_DEPS_READY:-/no/such/file}" ]; then
    exit 1
fi
printf 'install ok installed'
EOF

# Ownership searches can emit diversion records before an owner, or only
# diversions for a symlink whose resolved target is owned. Exercise both,
# architecture-qualified owners, local diversions and a dpkg-unowned library.
cat > "$fakebin/dpkg" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --print-architecture) printf '%s\n' "${INSTALL_TEST_DPKG_ARCH:-amd64}" ;;
    -S)
        case "$2" in
            */libalpha.so) printf 'alpha-runtime:amd64: %s\n' "$2" ;;
            */libbeta.so)
                printf 'diversion by diversion-manager from: %s\n' "$2"
                printf 'diversion by diversion-manager to: %s.distrib\n' "$2"
                printf 'beta-runtime:amd64: %s\n' "$2" ;;
            */libdelta.so)
                printf 'diversion by delta-runtime from: %s\n' "$2"
                printf 'diversion by delta-runtime to: %s.usr-is-merged\n' "$2" ;;
            */libdelta-real.so) printf 'delta-runtime:amd64: %s\n' "$2" ;;
            */libepsilon.so)
                printf 'local diversion from: %s\n' "$2"
                printf 'local diversion to: %s.distrib\n' "$2"
                printf 'epsilon-runtime: %s\n' "$2" ;;
            */libgamma.so) printf 'gamma-runtime: %s\n' "$2" ;;
            */libunowned.so)
                printf 'local diversion from: %s\n' "$2"
                printf 'local diversion to: %s.distrib\n' "$2" ;;
            *) exit 1 ;;
        esac ;;
    *) printf 'forbidden dpkg invocation: %s\n' "$*" >> "$INSTALL_TEST_FORBIDDEN"; exit 91 ;;
esac
EOF

cat > "$fakebin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -m) printf '%s\n' "${INSTALL_TEST_UNAME_M:-x86_64}" ;;
    -s) printf '%s\n' "${INSTALL_TEST_UNAME_S:-Linux}" ;;
    *) exec /usr/bin/uname "$@" ;;
esac
EOF

cat > "$fakebin/ldd" <<'EOF'
#!/usr/bin/env bash
case "${1##*/}" in
    sketerm-mux)
        printf 'libalpha.so => /lib/libalpha.so (0x0)\n'
        printf 'libbeta.so => /lib/libbeta.so (0x0)\n'
        printf 'libgamma.so => /lib/libgamma.so (0x0)\n'
        printf 'libdelta.so => %s/libdelta.so (0x0)\n' "$INSTALL_TEST_LIBRARY_DIR"
        printf 'libepsilon.so => /lib/libepsilon.so (0x0)\n'
        printf 'libunowned.so => %s/libunowned.so (0x0)\n' "$INSTALL_TEST_LIBRARY_DIR" ;;
    sketerm)
        printf 'libgamma.so => /lib/libgamma.so (0x0)\n'
        printf 'libdelta.so => %s/libdelta.so (0x0)\n' "$INSTALL_TEST_LIBRARY_DIR" ;;
    sketerm-webengine)
        printf 'libepsilon.so => /lib/libepsilon.so (0x0)\n'
        printf 'libalpha.so => /lib/libalpha.so (0x0)\n'
        printf 'libunowned.so => %s/libunowned.so (0x0)\n' "$INSTALL_TEST_LIBRARY_DIR" ;;
esac
EOF

cat > "$fakebin/dpkg-deb" <<'EOF'
#!/usr/bin/env bash
[ "$1" = --root-owner-group ] && [ "$2" = --build ] || exit 92
stagedir=$3
debfile=$4
[ -x "$stagedir/usr/bin/sketerm-mux" ] || exit 94
if [ -x "$stagedir/usr/bin/sketerm" ]; then
    [ -x "$stagedir/usr/bin/sketerm-webengine" ] || exit 96
    [ -f "$stagedir/usr/share/xdg-desktop-portal/portals/sketerm.portal" ] || exit 97
    [ "$(grep '^Exec=' "$stagedir/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service")" = \
        'Exec=/usr/bin/sketerm portal' ] || exit 98
fi
cp "$stagedir/DEBIAN/control" "$INSTALL_TEST_CONTROL_LOG"
printf '%s\n' "$debfile" > "$INSTALL_TEST_DEB_LOG"
if [ -n "${INSTALL_TEST_STAGED_PORTABLE_LOG:-}" ]; then
    cp -r "$stagedir/usr/lib/sketerm" "$INSTALL_TEST_STAGED_PORTABLE_LOG"
fi
if [ -n "${INSTALL_TEST_REAL_DPKG_DEB:-}" ]; then
    exec "$INSTALL_TEST_REAL_DPKG_DEB" "$@"
fi
printf 'fake deb\n' > "$debfile"
EOF

for command_name in sudo apt-get; do
    cat > "$fakebin/$command_name" <<'EOF'
#!/usr/bin/env bash
if [ "${INSTALL_TEST_ALLOW_SUDO:-0}" -eq 1 ]; then
    exec "$@"
fi
printf 'forbidden privileged invocation: %s %s\n' "$0" "$*" >> "$INSTALL_TEST_FORBIDDEN"
exit 95
EOF
done

cat > "$fakebin/apt-get" <<'EOF'
#!/usr/bin/env bash
printf '<apt>' >> "$INSTALL_TEST_APT_LOG"
printf ' <%s>' "$@" >> "$INSTALL_TEST_APT_LOG"
printf '\n' >> "$INSTALL_TEST_APT_LOG"
if [ "${1:-}" = install ]; then
    for arg in "$@"; do
        # The release has no such package: apt fails the whole call, as
        # it would for one unknown name inside a required list.
        if [ -n "${INSTALL_TEST_APT_UNAVAILABLE:-}" ] \
                && [ "$arg" = "$INSTALL_TEST_APT_UNAVAILABLE" ]; then
            printf 'E: Unable to locate package %s\n' "$arg" >&2
            exit 100
        fi
    done
    : > "$INSTALL_TEST_DEPS_READY"
fi
EOF

cat > "$work/no-makepkg.bash" <<'EOF'
command() {
    if [ "$#" -ge 2 ] && [ "$1" = -v ] && [ "$2" = makepkg ]; then
        return 1
    fi
    builtin command "$@"
}
EOF

cat > "$work/no-packager.bash" <<'EOF'
command() {
    if [ "$#" -ge 2 ] && [ "$1" = -v ]; then
        case "$2" in
            makepkg|dpkg-deb) return 1 ;;
        esac
    fi
    builtin command "$@"
}
EOF

chmod +x "$fixture/dist/install.sh" "$fakebin/zig" "$fakebin/dpkg-query" \
    "$fakebin/dpkg" "$fakebin/uname" "$fakebin/ldd" "$fakebin/dpkg-deb" \
    "$fakebin/sudo" "$fakebin/apt-get"

cef_include="$work/cef/include-root"
cef_lib="$work/cef/lib"
mkdir -p "$cef_include/include/capi" "$cef_lib"
: > "$cef_include/include/capi/cef_app_capi.h"
: > "$cef_lib/libcef.so"

set +e
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_ZIG_LOG="$work/rejected-zig.log" \
    "$fixture/dist/install.sh" --gui-only --prefix "$work/plain-prefix" \
    > "$work/debian-prefix.out" 2>&1
status=$?
set -e
[ "$status" -eq 1 ] || fail "dpkg --prefix was not rejected"
[[ "$(<"$work/debian-prefix.out")" == *"--prefix applies only to plain installs"* ]] \
    || fail "dpkg --prefix failure was not explicit"

set +e
BASH_ENV="$work/no-packager.bash" \
    PATH="$fakebin:$PATH" \
    INSTALL_TEST_ZIG_LOG="$work/rejected-zig.log" \
    "$fixture/dist/install.sh" --mux-only --deps \
    > "$work/plain-deps.out" 2>&1
status=$?
set -e
[ "$status" -eq 1 ] || fail "plain --deps was not rejected"
[[ "$(<"$work/plain-deps.out")" == *"--deps requires"* ]] \
    || fail "plain --deps failure was not explicit"

INSTALL_TEST_ZIG_LOG="$work/zig.log"
INSTALL_TEST_DEB_LOG="$work/deb.log"
INSTALL_TEST_FORBIDDEN="$work/forbidden.log"
INSTALL_TEST_APT_LOG="$work/apt.log"
INSTALL_TEST_DEPS_READY="$work/deps-ready"
INSTALL_TEST_CONTROL_LOG="$work/control"
expected_depends='Depends: alpha-runtime, beta-runtime, delta-runtime, epsilon-runtime, gamma-runtime'

# An architecture with no portable musl target still gets its daemon: only
# the remote-deployment artifact is impossible there, and it is packaged
# without it after saying so.
rm -f "$work/unsupported-package-zig.log"
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_DPKG_ARCH=riscv64 \
    INSTALL_TEST_ZIG_LOG="$work/unsupported-package-zig.log" \
    INSTALL_TEST_DEB_LOG="$work/unsupported-deb.log" \
    INSTALL_TEST_CONTROL_LOG="$work/unsupported-control" \
    INSTALL_TEST_FORBIDDEN="$work/forbidden.log" \
    "$fixture/dist/install.sh" --mux-only --no-install \
    > "$work/unsupported-package-arch.out" 2>&1 \
    || fail "installer refused to build for an unsupported portable architecture"
[[ "$(<"$work/unsupported-package-zig.log")" == *"<call> <build> <mux> <-Doptimize=ReleaseFast> <-Dcpu=baseline>"* ]] \
    || fail "unsupported portable architecture did not build the daemon"
[[ "$(<"$work/unsupported-package-zig.log")" != *"<mux-portable>"* ]] \
    || fail "unsupported portable architecture attempted a portable build"
[[ "$(<"$work/unsupported-package-arch.out")" == *"unsupported Linux package architecture"* ]] \
    || fail "installer did not name the unsupported architecture"
[[ "$(<"$work/unsupported-package-arch.out")" == *"must have sketerm-mux installed already"* ]] \
    || fail "installer did not explain what the omitted artifact costs"
[ "$(grep '^Architecture:' "$work/unsupported-control")" = 'Architecture: riscv64' ] \
    || fail "unsupported portable architecture produced the wrong package arch"
[ "$(grep '^Depends:' "$work/unsupported-control")" = "$expected_depends" ] \
    || fail "Debian Depends included diversion metadata or missed an owner: $(grep '^Depends:' "$work/unsupported-control")"

rm -f "$INSTALL_TEST_DEPS_READY"
: > "$INSTALL_TEST_APT_LOG"
: > "$work/pkg-config.log"
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_PKG_CONFIG_FAIL=1 \
    INSTALL_TEST_PKG_CONFIG_LOG="$work/pkg-config.log" \
    INSTALL_TEST_ZIG_PROBE_FRIBIDI=1 \
    INSTALL_TEST_DEPS_MISSING=1 \
    INSTALL_TEST_DEPS_READY="$INSTALL_TEST_DEPS_READY" \
    INSTALL_TEST_APT_LOG="$INSTALL_TEST_APT_LOG" \
    INSTALL_TEST_ALLOW_SUDO=1 \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    INSTALL_TEST_DEB_LOG="$INSTALL_TEST_DEB_LOG" \
    INSTALL_TEST_CONTROL_LOG="$INSTALL_TEST_CONTROL_LOG" \
    INSTALL_TEST_REAL_DPKG_DEB="$real_dpkg_deb" \
    INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
    "$fixture/dist/install.sh" --mux-only --deps --no-install \
    > "$work/debian-mux-deps.out" 2>&1
printf '%s\n' \
    '<apt> <update>' \
    '<apt> <install> <-y> <build-essential> <pkg-config> <ncurses-bin> <libfribidi-dev>' \
    > "$work/expected-mux-apt.log"
cmp -s "$work/expected-mux-apt.log" "$INSTALL_TEST_APT_LOG" \
    || fail "--mux-only --deps package list or apt order did not match"
# One probe per zig build: the daemon, then each portable target.
for build in mux x86_64-linux-musl $(sketerm_portable_foreign_targets); do
    printf '%s\n' '<pkg-config> <--cflags-only-I> <fribidi>'
done > "$work/expected-mux-pkg-config.log"
cmp -s "$work/expected-mux-pkg-config.log" "$work/pkg-config.log" \
    || fail "mux builds did not probe fribidi cleanly after dependency installation"

BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    CEF_INCLUDE="$cef_include" \
    CEF_LIB="$cef_lib" \
    INSTALL_TEST_PKG_CONFIG_FAIL=1 \
    INSTALL_TEST_DEPS_MISSING=1 \
    INSTALL_TEST_DPKG_NEVER_INSTALLED=libgtk4-layer-shell-dev \
    INSTALL_TEST_DEPS_READY="$INSTALL_TEST_DEPS_READY" \
    INSTALL_TEST_APT_LOG="$INSTALL_TEST_APT_LOG" \
    INSTALL_TEST_ALLOW_SUDO=1 \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    INSTALL_TEST_DEB_LOG="$INSTALL_TEST_DEB_LOG" \
    INSTALL_TEST_CONTROL_LOG="$INSTALL_TEST_CONTROL_LOG" \
    INSTALL_TEST_REAL_DPKG_DEB="$real_dpkg_deb" \
    INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
    "$fixture/dist/install.sh" --gui-only --deps --no-install \
    > "$work/debian.out" 2>&1

[ -f "$(<"$INSTALL_TEST_DEB_LOG")" ] \
    || fail "non-Arch --no-install did not build a package"
# gtk4-layer-shell is absent from Ubuntu 24.04, so it must never sit in the
# required apt list (one unknown name fails that whole call) and gets an
# apt call of its own instead.
[[ "$(<"$INSTALL_TEST_APT_LOG")" == *"<apt> <install> <-y> <libgtk4-layer-shell-dev>"* ]] \
    || fail "--gui-only --deps did not install the optional gtk4-layer-shell dev package in its own apt call"
! grep -q '<libpulse-dev> <libgtk4-layer-shell-dev>' "$INSTALL_TEST_APT_LOG" \
    || fail "libgtk4-layer-shell-dev was put in the required apt list"
grep -q '^<call> <build> <-Doptimize=ReleaseFast> <-Dcpu=baseline>$' "$INSTALL_TEST_ZIG_LOG" \
    || fail "a host with gtk4-layer-shell was built with the layer-shell fallback flag"
[ ! -e "$INSTALL_TEST_FORBIDDEN" ] \
    || fail "non-Arch --no-install attempted a privileged install"
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <-Doptimize=ReleaseFast> <-Dcpu=baseline>"* ]] \
    || fail "non-Arch GUI build was not invoked"
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <mux-portable> <-Doptimize=ReleaseFast> <-Dportable-target=x86_64-linux-musl>"* ]] \
    || fail "non-Arch portable daemon build was not invoked"
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <web> <-Doptimize=ReleaseFast> <-Dcpu=baseline> <-Dcef-include=$cef_include> <-Dcef-lib=$cef_lib>"* ]] \
    || fail "non-Arch browser helper build was not invoked"
# Packages run on other machines: every build but mux-portable (which picks
# its own baseline) must pin a baseline CPU, never zig's native default.
! grep '^<call> <build>' "$INSTALL_TEST_ZIG_LOG" | grep -v '<mux-portable>' | grep -vq '<-Dcpu=baseline>' \
    || fail "a packaged build was compiled for the build host's native CPU"
[[ "$(<"$INSTALL_TEST_APT_LOG")" == *"<apt> <install> <-y> <build-essential> <pkg-config>"* ]] \
    || fail "--gui-only --deps did not install GUI dependencies before probing"
[[ "$(<"$work/debian.out")" == *"staged only, not installed"* ]] \
    || fail "non-Arch --no-install result was not reported"
[ "$(grep '^Depends:' "$INSTALL_TEST_CONTROL_LOG")" = "$expected_depends" ] \
    || fail "Debian Depends did not contain only owning package names, comma-space separated"
if [ -n "$real_dpkg_deb" ]; then
    "$real_dpkg_deb" --info "$(<"$INSTALL_TEST_DEB_LOG")" > "$work/deb-info"
    [[ "$(<"$work/deb-info")" == *"$expected_depends"* ]] \
        || fail "dpkg-deb --info did not parse the expected Depends line"
fi

rm -f "$INSTALL_TEST_DEPS_READY"
: > "$INSTALL_TEST_ZIG_LOG"
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    CEF_INCLUDE="$cef_include" \
    CEF_LIB="$cef_lib" \
    INSTALL_TEST_PKG_CONFIG_FAIL=1 \
    INSTALL_TEST_DEPS_MISSING=1 \
    INSTALL_TEST_DEPS_READY="$INSTALL_TEST_DEPS_READY" \
    INSTALL_TEST_APT_LOG="$INSTALL_TEST_APT_LOG" \
    INSTALL_TEST_ALLOW_SUDO=1 \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    INSTALL_TEST_DEB_LOG="$INSTALL_TEST_DEB_LOG" \
    INSTALL_TEST_CONTROL_LOG="$INSTALL_TEST_CONTROL_LOG" \
    INSTALL_TEST_REAL_DPKG_DEB="$real_dpkg_deb" \
    INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
    "$fixture/dist/install.sh" --deps --no-install \
    > "$work/debian-auto.out" 2>&1
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <-Doptimize=ReleaseFast> <-Dcpu=baseline>"* ]] \
    || fail "auto --deps stayed locked to a mux-only build"

# Ubuntu 24.04: no libgtk4-layer-shell-dev in the archive at all. The
# optional apt call fails, the installer says so and goes on, and the GUI
# is built with -Dlayer-shell=false (the quake fallback) rather than not
# at all.
rm -f "$INSTALL_TEST_DEPS_READY"
: > "$INSTALL_TEST_ZIG_LOG"
: > "$INSTALL_TEST_APT_LOG"
set +e
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    CEF_INCLUDE="$cef_include" \
    CEF_LIB="$cef_lib" \
    INSTALL_TEST_PKG_CONFIG_FAIL=1 \
    INSTALL_TEST_PKG_CONFIG_MISSING=gtk4-layer-shell-0 \
    INSTALL_TEST_DEPS_MISSING=1 \
    INSTALL_TEST_DPKG_NEVER_INSTALLED=libgtk4-layer-shell-dev \
    INSTALL_TEST_APT_UNAVAILABLE=libgtk4-layer-shell-dev \
    INSTALL_TEST_DEPS_READY="$INSTALL_TEST_DEPS_READY" \
    INSTALL_TEST_APT_LOG="$INSTALL_TEST_APT_LOG" \
    INSTALL_TEST_ALLOW_SUDO=1 \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    INSTALL_TEST_DEB_LOG="$INSTALL_TEST_DEB_LOG" \
    INSTALL_TEST_CONTROL_LOG="$INSTALL_TEST_CONTROL_LOG" \
    INSTALL_TEST_REAL_DPKG_DEB="$real_dpkg_deb" \
    INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
    "$fixture/dist/install.sh" --gui-only --deps --no-install \
    > "$work/debian-no-layer-shell.out" 2>&1
status=$?
set -e
[ "$status" -eq 0 ] \
    || fail "a release without libgtk4-layer-shell-dev failed the GUI install: $(<"$work/debian-no-layer-shell.out")"
[[ "$(<"$INSTALL_TEST_APT_LOG")" == *"<apt> <install> <-y> <libgtk4-layer-shell-dev>"* ]] \
    || fail "the optional gtk4-layer-shell package was not attempted"
[[ "$(<"$work/debian-no-layer-shell.out")" == *"libgtk4-layer-shell-dev is not available on this release"* ]] \
    || fail "an unavailable optional package was not reported"
[[ "$(<"$work/debian-no-layer-shell.out")" == *"gtk4-layer-shell development files missing"* ]] \
    || fail "building without gtk4-layer-shell was not reported"
grep -q '^<call> <build> <-Doptimize=ReleaseFast> <-Dcpu=baseline> <-Dlayer-shell=false>$' "$INSTALL_TEST_ZIG_LOG" \
    || fail "a host without gtk4-layer-shell was not built with -Dlayer-shell=false"
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <web> <-Doptimize=ReleaseFast> <-Dcpu=baseline>"* ]] \
    || fail "the browser helper was skipped on a host without gtk4-layer-shell"
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <mux-portable> <-Doptimize=ReleaseFast>"* ]] \
    || fail "the portable daemon was skipped on a host without gtk4-layer-shell"

rm -f "$INSTALL_TEST_DEPS_READY" "$INSTALL_TEST_ZIG_LOG"
: > "$INSTALL_TEST_APT_LOG"
set +e
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_PKG_CONFIG_FAIL=1 \
    INSTALL_TEST_DEPS_READY="$INSTALL_TEST_DEPS_READY" \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    "$fixture/dist/install.sh" --gui-only --no-install \
    > "$work/debian-no-deps.out" 2>&1
status=$?
set -e
[ "$status" -eq 1 ] || fail "--gui-only without --deps ignored missing GUI dependencies"
[ ! -e "$INSTALL_TEST_ZIG_LOG" ] || fail "--gui-only probed dependencies after starting the build"
[ ! -s "$INSTALL_TEST_APT_LOG" ] || fail "GUI dependencies were installed without --deps"

: > "$INSTALL_TEST_ZIG_LOG"
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    INSTALL_TEST_PKG_CONFIG_FAIL=1 \
    INSTALL_TEST_DEPS_READY="$INSTALL_TEST_DEPS_READY" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    INSTALL_TEST_DEB_LOG="$INSTALL_TEST_DEB_LOG" \
    INSTALL_TEST_CONTROL_LOG="$INSTALL_TEST_CONTROL_LOG" \
    INSTALL_TEST_REAL_DPKG_DEB="$real_dpkg_deb" \
    INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
    "$fixture/dist/install.sh" --no-install \
    > "$work/debian-auto-no-deps.out" 2>&1
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <mux> <-Doptimize=ReleaseFast> <-Dcpu=baseline>"* ]] \
    || fail "auto mode without --deps did not degrade to mux"
[[ "$(<"$work/debian-auto-no-deps.out")" == *"building the sketerm-mux daemon only"* ]] \
    || fail "auto mode without --deps did not explain its mux fallback"

for bad_zig in 0.15.2 0.18.0; do
    rm -f "$INSTALL_TEST_ZIG_LOG"
    set +e
    BASH_ENV="$work/no-packager.bash" \
        PATH="$fakebin:$PATH" \
        SKETERM_TIC="$fakebin/tic" \
        INSTALL_TEST_ZIG_VERSION="$bad_zig" \
        INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
        "$fixture/dist/install.sh" --mux-only --no-install \
        > "$work/bad-zig.out" 2>&1
    status=$?
    set -e
    [ "$status" -eq 1 ] || fail "unsupported Zig $bad_zig was accepted"
    [[ "$(<"$work/bad-zig.out")" == *"requires Zig 0.16.x or 0.17.x"* ]] \
        || fail "unsupported Zig $bad_zig did not produce clear guidance"
    [ ! -e "$INSTALL_TEST_ZIG_LOG" ] || fail "unsupported Zig $bad_zig started a build"
done

rm -f "$INSTALL_TEST_ZIG_LOG"
BASH_ENV="$work/no-packager.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_ZIG_VERSION=0.17.0 \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    "$fixture/dist/install.sh" --mux-only --no-install \
    > "$work/zig-017.out" 2>&1 \
    || fail "supported Zig 0.17.0 was rejected"
[[ "$(<"$INSTALL_TEST_ZIG_LOG")" == *"<call> <build> <mux>"* ]] \
    || fail "supported Zig 0.17.0 did not build the daemon"

rm -f "$INSTALL_TEST_ZIG_LOG"
unsafe_prefix="$work/plain-prefix"$'\n''Exec=/bin/false'
set +e
BASH_ENV="$work/no-packager.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    "$fixture/dist/install.sh" --gui-only --no-install \
        --prefix "$unsafe_prefix" \
    > "$work/plain-unsafe-prefix.out" 2>&1
status=$?
set -e
[ "$status" -eq 1 ] || fail "plain install accepted a newline in its prefix"
[[ "$(<"$work/plain-unsafe-prefix.out")" == \
    *"absolute path free of newlines and control characters"* ]] \
    || fail "unsafe plain prefix failure was not explicit"
[ ! -e "$INSTALL_TEST_ZIG_LOG" ] \
    || fail "unsafe plain prefix was rejected only after starting the build"

: > "$INSTALL_TEST_APT_LOG"
set +e
BASH_ENV="$work/no-makepkg.bash" \
    PATH="$fakebin:$PATH" \
    INSTALL_TEST_ZIG_VERSION=0.15.2 \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    INSTALL_TEST_APT_LOG="$INSTALL_TEST_APT_LOG" \
    "$fixture/dist/install.sh" --mux-only --deps --no-install \
    > "$work/debian-bad-zig.out" 2>&1
status=$?
set -e
[ "$status" -eq 1 ] || fail "dpkg --deps accepted Zig 0.15.2"
[ ! -s "$INSTALL_TEST_APT_LOG" ] || fail "dpkg --deps ran apt before rejecting Zig"

mkdir -p "$work/plain-tmp" "$work/plain-prefix"
BASH_ENV="$work/no-packager.bash" \
    TMPDIR="$work/plain-tmp" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    CEF_INCLUDE="$cef_include" \
    CEF_LIB="$cef_lib" \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    "$fixture/dist/install.sh" --gui-only --no-install \
    > "$work/plain.out" 2>&1
[[ "$(<"$work/plain.out")" == *"staged in $work/plain-tmp/"* ]] \
    || fail "plain --no-install did not preserve and report its staging tree"
plain_stage=("$work/plain-tmp"/tmp.*)
[ ${#plain_stage[@]} -eq 1 ] || fail "plain staging tree was not preserved exactly once"
for identity in dev.sker.sketerm dev.sker.sketerm.files dev.sker.sketerm.viewer \
                dev.sker.sketerm.editor dev.sker.sketerm.web; do
    [ -e "${plain_stage[0]}/usr/share/applications/$identity.desktop" ] \
        || fail "plain GUI stage omitted $identity.desktop"
    [ -e "${plain_stage[0]}/usr/share/icons/hicolor/scalable/apps/$identity.svg" ] \
        || fail "plain GUI stage omitted $identity.svg"
done
for path in \
    usr/bin/sketerm-files usr/bin/sketerm-viewer usr/bin/sketerm-editor \
    usr/bin/sketerm-web usr/bin/sketerm-webengine \
    usr/share/icons/hicolor/scalable/actions/sketerm-reader-symbolic.svg \
    usr/share/xdg-desktop-portal/portals/sketerm.portal \
    usr/lib/systemd/user/app-dev.sker.sketerm@.service.d/10-sketerm-oom.conf \
    usr/lib/systemd/user/app-dev.sker.sketerm.files@.service.d/10-sketerm-oom.conf \
    usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service; do
    [ -e "${plain_stage[0]}/$path" ] || fail "plain GUI stage omitted $path"
done
plain_default_service="${plain_stage[0]}/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service"
[ "$(grep '^Exec=' "$plain_default_service")" = \
    'Exec="/usr/local/bin/sketerm" portal' ] \
    || fail "default plain stage did not activate /usr/local/bin/sketerm"

mkdir -p "$work/plain-no-cef-tmp"
set +e
BASH_ENV="$work/no-packager.bash" \
    TMPDIR="$work/plain-no-cef-tmp" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    CEF_INCLUDE="$work/no-cef-include" \
    CEF_LIB="$work/no-cef-lib" \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    "$fixture/dist/install.sh" --gui-only --no-install \
    > "$work/plain-no-cef.out" 2>&1
status=$?
set -e
[ "$status" -eq 0 ] || fail "CEF-less plain stage failed: $(<"$work/plain-no-cef.out")"
plain_no_cef_stage=("$work/plain-no-cef-tmp"/tmp.*)
[ -e "${plain_no_cef_stage[0]}/usr/bin/sketerm-web" ] \
    || fail "CEF-less stage omitted browser identity"
[ ! -e "${plain_no_cef_stage[0]}/usr/bin/sketerm-webengine" ] \
    || fail "CEF-less stage packaged an unbuilt browser helper"
[[ "$(<"$work/plain-no-cef.out")" == *"packaging browser identity without sketerm-webengine"* ]] \
    || fail "CEF-less stage did not report its browser-helper limitation"

cat > "$fakebin/cp" <<'EOF'
#!/usr/bin/env bash
dest=${!#}
if [ -n "${INSTALL_TEST_CP_FAIL_DEST:-}" ] \
        && [ "$dest" = "$INSTALL_TEST_CP_FAIL_DEST" ]; then
    printf 'simulated interrupted plain install\n' >&2
    exit 73
fi
exec /bin/cp "$@"
EOF
chmod +x "$fakebin/cp"

# No sudo is allowed here: every prefix below is the caller's own.
run_plain_gui_install() {
    local output=$1 install_prefix=$2 with_cef=$3
    local include lib
    if [ "$with_cef" -eq 1 ]; then
        include=$cef_include
        lib=$cef_lib
    else
        include=$work/no-cef-include
        lib=$work/no-cef-lib
    fi
    BASH_ENV="$work/no-packager.bash" \
        PATH="$fakebin:$PATH" \
        SKETERM_TIC="$fakebin/tic" \
        CEF_INCLUDE="$include" \
        CEF_LIB="$lib" \
        INSTALL_TEST_CP_FAIL_DEST="${INSTALL_TEST_CP_FAIL_DEST:-}" \
        INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
        INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
        "$fixture/dist/install.sh" --gui-only --prefix "$install_prefix" \
        > "$output" 2>&1
}

# Prefixes that need both service-file escaping and D-Bus argv quoting retain
# their exact executable path, non-ASCII bytes included: a home directory with
# an accented name must install like any other. If the D-Bus test tools are
# installed, exercise the actual activation parser as well as the staged text.
# UTF-8 e-acute / i-diaeresis, spelled in escapes so this file stays ASCII.
plain_accent=$'pr\303\251fix na\303\257ve'
plain_special_prefix="$work/plain $plain_accent \$cash \`tick\` 'single' \"double\" back\\slash #hash &semi; =eq"
mkdir -p "$plain_special_prefix"
run_plain_gui_install "$work/plain-special.out" "$plain_special_prefix" 1
plain_special_service="$plain_special_prefix/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service"
plain_special_manifest="$plain_special_prefix/share/sketerm/plain-install-manifest"
[ -x "$plain_special_prefix/bin/sketerm" ] \
    || fail "custom-prefix activation command does not exist"
[ "$(grep -c '^Exec=' "$plain_special_service")" -eq 1 ] \
    || fail "custom-prefix service does not contain exactly one Exec entry"
grep -Fqx 'Name=org.freedesktop.impl.portal.desktop.sketerm' \
    "$plain_special_service" \
    || fail "custom-prefix service changed its D-Bus name"
grep -Fq "$plain_accent" "$plain_special_service" \
    || fail "custom-prefix service lost the non-ASCII part of the prefix"
grep -Fqx 'share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service' \
    "$plain_special_manifest" \
    || fail "plain manifest omitted the generated portal service"

if command -v dbus-run-session >/dev/null 2>&1 \
        && command -v dbus-send >/dev/null 2>&1 \
        && command -v dbus-test-tool >/dev/null 2>&1 \
        && command -v timeout >/dev/null 2>&1; then
    rm -f "$plain_special_prefix/bin/sketerm"
    cat > "$plain_special_prefix/bin/sketerm" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$INSTALL_TEST_ACTIVATION_LOG"
exec dbus-test-tool echo --name=org.freedesktop.impl.portal.desktop.sketerm
EOF
    chmod +x "$plain_special_prefix/bin/sketerm"
    INSTALL_TEST_ACTIVATION_LOG="$work/activation-argv" \
        XDG_DATA_HOME="$work/activation-data-home" \
        XDG_DATA_DIRS="$plain_special_prefix/share" \
        dbus-run-session -- timeout 15 dbus-send --session --print-reply \
            --dest=org.freedesktop.impl.portal.desktop.sketerm \
            /org/freedesktop/portal/desktop org.freedesktop.DBus.Peer.Ping \
            > "$work/activation.out" 2>&1 \
        || fail "D-Bus could not activate the custom-prefix service: $(<"$work/activation.out")"
    [ "$(<"$work/activation-argv")" = portal ] \
        || fail "D-Bus activation did not execute the generated command"
fi

# Plain installs own only paths listed in their prefix manifest. A CEF-less
# upgrade removes a previously managed helper even when it was modified, but
# leaves unrelated files alone. Re-enabling CEF installs and tracks it again.
plain_upgrade_prefix="$work/plain-upgrade-prefix"
mkdir -p "$plain_upgrade_prefix"
run_plain_gui_install "$work/plain-upgrade-cef.out" "$plain_upgrade_prefix" 1
plain_manifest="$plain_upgrade_prefix/share/sketerm/plain-install-manifest"
[ -x "$plain_upgrade_prefix/bin/sketerm-webengine" ] \
    || fail "CEF plain install omitted sketerm-webengine"
[ -f "$plain_manifest" ] \
    || fail "plain install did not publish its managed-file manifest"
grep -Fqx bin/sketerm-webengine "$plain_manifest" \
    || fail "plain manifest omitted sketerm-webengine"
grep -Fqx 'share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service' \
    "$plain_manifest" \
    || fail "plain upgrade manifest omitted the portal service"

mkdir -p "$plain_upgrade_prefix/share/unrelated"
printf 'keep bin\n' > "$plain_upgrade_prefix/bin/not-sketerm"
printf 'keep shared\n' > "$plain_upgrade_prefix/share/unrelated/keep"
printf 'keep local\n' > "$plain_upgrade_prefix/share/sketerm/local-note"
printf 'retired asset\n' > "$plain_upgrade_prefix/share/sketerm/retired-asset"
printf 'share/sketerm/retired-asset\n' >> "$plain_manifest"
printf 'locally modified helper\n' > "$plain_upgrade_prefix/bin/sketerm-webengine"
chmod +x "$plain_upgrade_prefix/bin/sketerm-webengine"
printf '%s\n' \
    '[D-BUS Service]' \
    'Name=org.freedesktop.impl.portal.desktop.sketerm' \
    'Exec=/stale/sketerm portal' \
    > "$plain_upgrade_prefix/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service"

run_plain_gui_install "$work/plain-upgrade-no-cef.out" "$plain_upgrade_prefix" 0
[ ! -e "$plain_upgrade_prefix/bin/sketerm-webengine" ] \
    || fail "CEF-less upgrade retained a modified managed helper"
! grep -Fqx bin/sketerm-webengine "$plain_manifest" \
    || fail "CEF-less upgrade kept sketerm-webengine in the manifest"
[ "$(<"$plain_upgrade_prefix/bin/not-sketerm")" = 'keep bin' ] \
    || fail "plain upgrade changed an unrelated bin file"
[ "$(<"$plain_upgrade_prefix/share/unrelated/keep")" = 'keep shared' ] \
    || fail "plain upgrade changed an unrelated share file"
[ "$(<"$plain_upgrade_prefix/share/sketerm/local-note")" = 'keep local' ] \
    || fail "plain upgrade changed an untracked file in a managed directory"
[ ! -e "$plain_upgrade_prefix/share/sketerm/retired-asset" ] \
    || fail "plain upgrade retained another obsolete managed asset"
[ "$(grep '^Exec=' "$plain_upgrade_prefix/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service")" = \
    "Exec=\"$plain_upgrade_prefix/bin/sketerm\" portal" ] \
    || fail "plain upgrade did not refresh the portal activation command"

run_plain_gui_install "$work/plain-upgrade-reenable.out" "$plain_upgrade_prefix" 1
cmp -s "$fixture/zig-out/bin/sketerm-webengine" \
    "$plain_upgrade_prefix/bin/sketerm-webengine" \
    || fail "re-enabled CEF did not restore the current helper"
grep -Fqx bin/sketerm-webengine "$plain_manifest" \
    || fail "re-enabled CEF did not restore helper ownership"

# Obsolete cleanup happens before the overlay, while manifest replacement is
# last. An interrupted copy therefore cannot leave the stale helper runnable,
# and the old manifest remains available for the next retry.
cp "$plain_manifest" "$work/plain-manifest-before-interrupt"
set +e
INSTALL_TEST_CP_FAIL_DEST="$plain_upgrade_prefix/.sketerm-install/" \
    run_plain_gui_install "$work/plain-upgrade-interrupted.out" \
        "$plain_upgrade_prefix" 0
status=$?
set -e
[ "$status" -eq 1 ] || fail "interrupted plain copy reported success"
[[ "$(<"$work/plain-upgrade-interrupted.out")" == *"could not copy the staged install"* ]] \
    || fail "interrupted plain copy was not reported"
! grep -q ' done$' "$work/plain-upgrade-interrupted.out" \
    || fail "interrupted plain copy printed the final success report"
[ ! -e "$plain_upgrade_prefix/bin/sketerm-webengine" ] \
    || fail "interrupted CEF-less upgrade left the stale helper runnable"
cmp -s "$work/plain-manifest-before-interrupt" "$plain_manifest" \
    || fail "interrupted plain copy published a replacement manifest"

run_plain_gui_install "$work/plain-upgrade-retry.out" "$plain_upgrade_prefix" 0
! grep -Fqx bin/sketerm-webengine "$plain_manifest" \
    || fail "plain retry did not retire helper ownership"
run_plain_gui_install "$work/plain-upgrade-reenable-again.out" "$plain_upgrade_prefix" 1
[ -x "$plain_upgrade_prefix/bin/sketerm-webengine" ] \
    || fail "CEF re-enable after an interrupted upgrade omitted the helper"

# An upgrade replaces files, it does not write into them: Linux refuses that
# for the program of a running daemon. A directory that was there keeps its
# permissions, and nothing of the copy stays behind. The file is held open
# rather than linked: cp replaces a file that has a second name.
exec 9< "$plain_upgrade_prefix/bin/sketerm-mux"
cp "$plain_upgrade_prefix/bin/sketerm-mux" "$work/running-mux-before"
cp "$fixture/zig-out/bin/sketerm-mux" "$work/fixture-mux"
printf 'next version\n' >> "$fixture/zig-out/bin/sketerm-mux"
chmod 700 "$plain_upgrade_prefix/share"
run_plain_gui_install "$work/plain-upgrade-running.out" "$plain_upgrade_prefix" 1
cmp -s "$fixture/zig-out/bin/sketerm-mux" "$plain_upgrade_prefix/bin/sketerm-mux" \
    || fail "plain upgrade did not install the new daemon"
cmp -s - "$work/running-mux-before" <&9 \
    || fail "plain upgrade wrote into the file a running daemon was started from"
exec 9<&-
[ -n "$(find "$plain_upgrade_prefix/share" -prune -perm 700)" ] \
    || fail "plain upgrade changed the permissions of an existing directory"
[ "$plain_upgrade_prefix/bin/sketerm-web" -ef "$plain_upgrade_prefix/bin/sketerm" ] \
    || fail "plain install did not keep the identities as hardlinks"
[ ! -e "$plain_upgrade_prefix/.sketerm-install" ] \
    || fail "plain install left its copy behind"
cp "$work/fixture-mux" "$fixture/zig-out/bin/sketerm-mux"

# A prefix that is not the caller's own still goes through sudo.
if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$work/root-owned"
    chmod 555 "$work/root-owned"
    : > "$work/root-owned.log"
    set +e
    INSTALL_TEST_FORBIDDEN="$work/root-owned.log" \
        run_plain_gui_install "$work/root-owned.out" "$work/root-owned/usr" 0
    status=$?
    set -e
    [ "$status" -eq 1 ] || fail "an install without the rights for its prefix reported success"
    grep -q '/sudo ' "$work/root-owned.log" \
        || fail "an install into a prefix of somebody else did not ask for sudo"
fi

# An install into a prefix with no manifest owns nothing there yet, so it must
# not delete anything -- including the optional helper path it would install
# itself, which under --prefix /usr belongs to the distro package. It reports
# the leftover instead.
plain_legacy_prefix="$work/plain-legacy-prefix"
mkdir -p "$plain_legacy_prefix/bin" "$plain_legacy_prefix/share/legacy"
cp "$fixture/zig-out/bin/sketerm-webengine" \
    "$plain_legacy_prefix/bin/sketerm-webengine"
printf 'legacy unrelated\n' > "$plain_legacy_prefix/share/legacy/keep"
run_plain_gui_install "$work/plain-legacy-upgrade.out" "$plain_legacy_prefix" 0
[ -e "$plain_legacy_prefix/bin/sketerm-webengine" ] \
    || fail "first manifest upgrade deleted an unmanaged helper"
[[ "$(<"$work/plain-legacy-upgrade.out")" == *"was not installed by this script and is left alone"* ]] \
    || fail "first manifest upgrade did not report the unmanaged helper"
[ "$(<"$plain_legacy_prefix/share/legacy/keep")" = 'legacy unrelated' ] \
    || fail "first manifest upgrade changed unrelated legacy content"

# Once that install published a manifest, the helper is still not in it, so a
# second CEF-less run must go on leaving it alone.
run_plain_gui_install "$work/plain-legacy-again.out" "$plain_legacy_prefix" 0
[ -e "$plain_legacy_prefix/bin/sketerm-webengine" ] \
    || fail "manifest-tracked upgrade deleted an unmanaged helper"

# Manifest cleanup reclaims the directories it empties, and only those.
plain_downgrade_prefix="$work/plain-downgrade-prefix"
mkdir -p "$plain_downgrade_prefix"
run_plain_gui_install "$work/plain-downgrade-gui.out" "$plain_downgrade_prefix" 1
[ -d "$plain_downgrade_prefix/share/sketerm/shaders" ] \
    || fail "plain GUI install omitted the shader directory"
printf 'foreign icon\n' \
    > "$plain_downgrade_prefix/share/icons/hicolor/scalable/apps/other.svg"
BASH_ENV="$work/no-packager.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    "$fixture/dist/install.sh" --mux-only --prefix "$plain_downgrade_prefix" \
    > "$work/plain-downgrade-mux.out" 2>&1
[ ! -e "$plain_downgrade_prefix/share/sketerm/shaders" ] \
    || fail "mux-only downgrade left the emptied shader directory behind"
[ -f "$plain_downgrade_prefix/share/icons/hicolor/scalable/apps/other.svg" ] \
    || fail "directory pruning removed a foreign file"
[ -d "$plain_downgrade_prefix/share/sketerm" ] \
    || fail "directory pruning removed a directory that still holds files"

# A managed path that cannot be removed is a hard failure before new files or
# a new ownership manifest are published.
plain_blocked_prefix="$work/plain-blocked-prefix"
mkdir -p "$plain_blocked_prefix"
run_plain_gui_install "$work/plain-blocked-setup.out" "$plain_blocked_prefix" 1
blocked_manifest="$plain_blocked_prefix/share/sketerm/plain-install-manifest"
cp "$blocked_manifest" "$work/plain-blocked-manifest-before"
rm -f "$plain_blocked_prefix/bin/sketerm-webengine"
mkdir "$plain_blocked_prefix/bin/sketerm-webengine"
set +e
run_plain_gui_install "$work/plain-blocked-upgrade.out" "$plain_blocked_prefix" 0
status=$?
set -e
[ "$status" -eq 1 ] || fail "failed obsolete cleanup reported success"
[[ "$(<"$work/plain-blocked-upgrade.out")" == *"could not remove obsolete managed file"* ]] \
    || fail "failed obsolete cleanup was not reported"
! grep -q ' done$' "$work/plain-blocked-upgrade.out" \
    || fail "failed obsolete cleanup printed the final success report"
cmp -s "$work/plain-blocked-manifest-before" "$blocked_manifest" \
    || fail "failed obsolete cleanup published a replacement manifest"

BASH_ENV="$work/no-packager.bash" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_ZIG_LOG="$INSTALL_TEST_ZIG_LOG" \
    "$fixture/dist/install.sh" --mux-only --prefix "$work/plain-prefix" \
    > "$work/plain-prefix.out" 2>&1
[ -x "$work/plain-prefix/bin/sketerm-mux" ] \
    || fail "plain --prefix did not receive the installed daemon"

# macOS: Homebrew has no libpulse and no layer-shell, build.zig knows no
# -Dlayer-shell there, CEF is the cached download, and the helper is a bundle.
mac_home="$work/mac-home"
mac_cef="$mac_home/.cache/sketerm/cef/$(sketerm_cef_version "$fixture")"
[ "$mac_cef" != "$mac_home/.cache/sketerm/cef/" ] \
    || fail "could not read the CEF version from build.zig"
mkdir -p "$mac_cef/include/capi" "$mac_cef/Release/Chromium Embedded Framework.framework"
: > "$mac_cef/include/capi/cef_app_capi.h"
cat > "$fixture/dist/macos-bundle.sh" <<'EOF'
#!/usr/bin/env bash
app="$1/sketerm-webengine.app/Contents"
mkdir -p "$app/MacOS" "$app/Versions/A"
cp "$2" "$app/MacOS/sketerm-webengine"
printf '%s\n' "$3" "$4" > "$app/Versions/A/built from"
ln -s A "$app/Versions/Current"
EOF
chmod +x "$fixture/dist/macos-bundle.sh"
mac_zig_log="$work/mac-zig.log"
run_mac_install() {
    : > "$mac_zig_log"
    env -u CEF_INCLUDE -u CEF_LIB -u XDG_CACHE_HOME \
        BASH_ENV="$work/no-packager.bash" \
        HOME="$mac_home" \
        PATH="$fakebin:$PATH" \
        SKETERM_TIC="$fakebin/tic" \
        INSTALL_TEST_UNAME_S=Darwin \
        INSTALL_TEST_UNAME_M=arm64 \
        INSTALL_TEST_PKG_CONFIG_MISSING="libpulse libpulse-mainloop-glib gtk4-layer-shell-0" \
        INSTALL_TEST_ZIG_LOG="$mac_zig_log" \
        INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
        "$fixture/dist/install.sh" > "$1" 2>&1 \
        || fail "macOS install failed: $(<"$1")"
}
run_mac_install "$work/mac-first.out"
run_mac_install "$work/mac-again.out"
printf '%s\n' \
    '<call> <build> <-Doptimize=ReleaseFast> <-Dcpu=baseline>' \
    "<call> <build> <web> <-Doptimize=ReleaseFast> <-Dcpu=baseline> <-Dcef-include=$mac_cef> <-Dcef-lib=$mac_cef/Release>" \
    '<call> <build> <mux-portable> <-Doptimize=ReleaseFast> <-Dportable-target=x86_64-linux-musl>' \
    '<call> <build> <mux-portable> <-Doptimize=ReleaseFast> <-Dportable-target=aarch64-macos>' \
    > "$work/expected-mac-zig.log"
cmp -s "$work/expected-mac-zig.log" "$mac_zig_log" \
    || fail "macOS builds did not match: $(<"$mac_zig_log")"
mac_app="$mac_home/.local/lib/sketerm/sketerm-webengine.app/Contents"
for path in bin/sketerm bin/sketerm-mux bin/sketerm-web \
        lib/sketerm/sketerm-webengine.app/Contents/MacOS/sketerm-webengine; do
    [ -x "$mac_home/.local/$path" ] || fail "macOS install omitted $path"
done
[ "$(<"$mac_app/Versions/Current/built from")" = "$mac_cef/Release"$'\n--copy' ] \
    || fail "macOS browser bundle does not hold a copy of the cached CEF"
[ "$(readlink "$mac_app/Versions/Current")" = A ] \
    || fail "a second macOS install did not replace the links in the browser bundle"
for path in bin/sketerm-webengine share/applications share/dbus-1 \
        share/xdg-desktop-portal lib/systemd; do
    [ ! -e "$mac_home/.local/$path" ] || fail "macOS install included $path"
done
rm "$fixture/dist/macos-bundle.sh"

(
    export INSTALL_TEST_ZIG_LOG="$work/package-zig.log"
    CARCH=x86_64
    startdir="$fixture/dist"
    pkgdir="$work/pkg"
    source "$here/PKGBUILD"
    [[ " ${depends[*]} " == *" gtk4>=4.16 "* ]] || fail "PKGBUILD lacks GTK minimum"
    [[ " ${depends[*]} " == *" libadwaita>=1.5 "* ]] || fail "PKGBUILD lacks libadwaita minimum"
    [[ " ${depends[*]} " == *" glib2>=2.80 "* ]] || fail "PKGBUILD lacks GLib minimum"
    [[ " ${depends[*]} " == *" gtk4-layer-shell "* ]] || fail "PKGBUILD lacks gtk4-layer-shell (linked into the GUI for quake placement)"
    [[ " ${makedepends[*]} " == *" zig>=0.16.0 "* ]] || fail "PKGBUILD lacks Zig minimum"
    [[ " ${makedepends[*]} " == *" zig<0.18.0 "* ]] || fail "PKGBUILD lacks Zig upper bound"
    PATH="$fakebin:$PATH" build
    PATH="$fakebin:$PATH" package
)

grep -q '^<call> <build> <-Doptimize=ReleaseFast> <-Dcpu=baseline>$' "$work/package-zig.log" \
    || fail "PKGBUILD build() did not build the GUI with gtk4-layer-shell (it is a hard dependency there)"

[[ "$(<"$work/package-zig.log")" == *"<call> <build> <web> <-Doptimize=ReleaseFast> <-Dcpu=baseline> <-Dcef-include=/usr/include/cef> <-Dcef-lib=/usr/lib/cef>"* ]] \
    || fail "PKGBUILD build() did not build sketerm-webengine"
! grep '^<call> <build>' "$work/package-zig.log" | grep -v '<mux-portable>' | grep -vq '<-Dcpu=baseline>' \
    || fail "PKGBUILD build() compiled a packaged binary for the build host's native CPU"

[ -x "$work/pkg/usr/bin/sketerm-webengine" ] \
    || fail "PKGBUILD package() did not include sketerm-webengine"
[ "$(grep '^Exec=' "$work/pkg/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service")" = \
    'Exec=/usr/bin/sketerm portal' ] \
    || fail "PKGBUILD package() did not retain the canonical /usr activation path"
cmp -s "$root/data/org.freedesktop.impl.portal.desktop.sketerm.service" \
    "$work/pkg/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service" \
    || fail "PKGBUILD package() rewrote the canonical portal service"
[ ! -e "$work/pkg/usr/share/sketerm/plain-install-manifest" ] \
    || fail "PKGBUILD package() included plain-install ownership metadata"
cmp -s "$fixture/zig-out/bin/sketerm-webengine" \
    "$work/pkg/usr/bin/sketerm-webengine" \
    || fail "packaged sketerm-webengine did not come from the current build"

# ------------------------------------------------------------------------
# Bundled icons are staged by glob, never by a hand-written list, and this is
# the drift test that keeps it that way. A list is how sketerm-starred-symbolic
# and sketerm-non-starred-symbolic went uninstalled while src/ asked for them,
# so the bookmark button rendered as the text "Bookmark" on installed builds.

icon_src="$root/data/icons/hicolor/scalable"
mapfile -t referenced_icons < <(
    grep -rhoE '"sketerm-[a-z-]*-symbolic"' "$root/src" | tr -d '"' | sort -u)
[ "${#referenced_icons[@]}" -ge 6 ] \
    || fail "found no sketerm-*-symbolic icon references in src/"

for icon in "${referenced_icons[@]}"; do
    icon_home=
    for icon_dir in actions apps; do
        if [ -f "$icon_src/$icon_dir/$icon.svg" ]; then
            icon_home=$icon_dir
        fi
    done
    [ -n "$icon_home" ] \
        || fail "src/ references $icon with no file under data/icons/hicolor/scalable"
    icon_rel="usr/share/icons/hicolor/scalable/$icon_home/$icon.svg"
    [ -e "${plain_stage[0]}/$icon_rel" ] \
        || fail "plain GUI stage omitted referenced icon $icon_rel"
    [ -e "$work/pkg/$icon_rel" ] \
        || fail "PKGBUILD package() omitted referenced icon $icon_rel"
done

for icon_dir in actions apps; do
    for icon_svg in "$icon_src/$icon_dir"/*.svg; do
        icon_rel="usr/share/icons/hicolor/scalable/$icon_dir/${icon_svg##*/}"
        [ -e "${plain_stage[0]}/$icon_rel" ] \
            || fail "plain GUI stage omitted bundled icon $icon_rel"
        [ -e "$work/pkg/$icon_rel" ] \
            || fail "PKGBUILD package() omitted bundled icon $icon_rel"
    done
done

# ------------------------------------------------------------------------
# The version algorithm and the build recipe exist ONCE, in stage.sh, and
# both backends reach them through it. These assertions are what stops the
# copies growing back: they compare each caller's observable result against
# a direct call to the shared helper.

source "$here/stage.sh"

[ "$(sketerm_portable_target_for_arch x86_64)" = x86_64-linux-musl ] \
    || fail "x86_64 portable target mapping is wrong"
[ "$(sketerm_portable_target_for_arch amd64)" = x86_64-linux-musl ] \
    || fail "amd64 portable target mapping is wrong"
[ "$(sketerm_portable_target_for_arch aarch64)" = aarch64-linux-musl ] \
    || fail "aarch64 portable target mapping is wrong"
[ "$(sketerm_portable_target_for_arch arm64)" = aarch64-linux-musl ] \
    || fail "arm64 portable target mapping is wrong"
set +e
sketerm_portable_target_for_arch riscv64 \
    > "$work/unsupported-arch.out" 2> "$work/unsupported-arch.err"
status=$?
set -e
[ "$status" -eq 1 ] || fail "unsupported packaging architecture was accepted"
[ ! -s "$work/unsupported-arch.out" ] \
    || fail "unsupported packaging architecture emitted a target on stdout"
[[ "$(<"$work/unsupported-arch.err")" == *"unsupported Linux package architecture"* ]] \
    || fail "unsupported packaging architecture failure was not explicit"

# src/mux/portable.zig declares the portable target set (build naming and
# deployment both read it); stage.sh's two views of that set must match it.
mapfile -t table_rows < <(
    sed -nE 's/^[[:space:]]*row\("([^"]+)", \.([a-z]+),.*/\2 \1/p' \
        "$root/src/mux/portable.zig")
[ "${#table_rows[@]}" -ge 3 ] || fail "could not read the portable target table"
table_linux=$(printf '%s\n' "${table_rows[@]}" | sed -n 's/^linux //p' | sort)
table_foreign=$(printf '%s\n' "${table_rows[@]}" | grep -v '^linux ' | cut -d' ' -f2 | sort)
stage_linux=$(for arch in x86_64 aarch64; do
    sketerm_portable_target_for_arch "$arch"; done | sort)
[ "$table_linux" = "$stage_linux" ] \
    || fail "stage.sh Linux portable targets diverged from src/mux/portable.zig"
[ "$table_foreign" = "$(sketerm_portable_foreign_targets | sort)" ] \
    || fail "stage.sh foreign portable targets diverged from src/mux/portable.zig"

# Both Arch and plain staging carry every foreign artifact.
for name in "${foreign_portables[@]}"; do
    [ -x "${plain_stage[0]}/usr/lib/sketerm/$name" ] \
        || fail "plain stage omitted $name"
    [ -x "$work/pkg/usr/lib/sketerm/$name" ] \
        || fail "PKGBUILD package() omitted $name"
done

shared_ver=$(sketerm_pkgver "$fixture")
[ -n "$shared_ver" ] || fail "sketerm_pkgver produced no version"
[ "$shared_ver" = "$(grep -m1 '\.version' "$root/build.zig.zon" \
    | sed -E 's/.*"([^"]+)".*/\1/')" ] \
    || fail "sketerm_pkgver did not derive the version from build.zig.zon"

# The Debian backend's package filename must carry exactly that version.
# (The last deb built above is the auto-mode mux one; only the version part
# is asserted here, the name part is covered by the runs that produced it.)
[[ "$(basename "$(<"$INSTALL_TEST_DEB_LOG")")" == *"_${shared_ver}-1_amd64.deb" ]] \
    || fail "dpkg backend version diverged from sketerm_pkgver"

# ...and so must PKGBUILD's pkgver, without a pkgver() function: makepkg writes
# what that returns into the PKGBUILD, which git then shows as changed.
arch_ver=$(
    unset _SKETERM_PKGVER
    startdir="$fixture/dist"
    source "$here/PKGBUILD"
    ! declare -F pkgver >/dev/null || printf 'pkgver() is back: '
    printf '%s' "$pkgver"
)
[ "$arch_ver" = "$shared_ver" ] \
    || fail "PKGBUILD pkgver diverged from sketerm_pkgver ($arch_ver vs $shared_ver)"
# makepkg reads the file again for package(): the version of the first time stays.
kept_ver=$(
    export _SKETERM_PKGVER=1.2.3
    startdir="$fixture/dist"
    source "$here/PKGBUILD"
    printf '%s' "$pkgver"
)
[ "$kept_ver" = 1.2.3 ] || fail "PKGBUILD changed its version during a build ($kept_ver)"

# PKGBUILD build() must be nothing but the shared recipe with the distro
# CEF paths: same zig invocations, same order.
(
    export PATH="$fakebin:$PATH" INSTALL_TEST_ZIG_LOG="$work/shared-arch-build.log"
    : > "$INSTALL_TEST_ZIG_LOG"
    sketerm_build "$fixture" gui 1 /usr/include/cef /usr/lib/cef "" x86_64 >/dev/null 2>&1
)
cmp -s "$work/shared-arch-build.log" "$work/package-zig.log" \
    || fail "PKGBUILD build() diverged from the shared sketerm_build recipe"

# The non-Arch GUI build must be the same recipe with the probed CEF paths.
mkdir -p "$work/shared-tmp"
BASH_ENV="$work/no-packager.bash" \
    TMPDIR="$work/shared-tmp" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    CEF_INCLUDE="$cef_include" \
    CEF_LIB="$cef_lib" \
    INSTALL_TEST_ZIG_LOG="$work/installer-gui-build.log" \
    "$fixture/dist/install.sh" --gui-only --no-install \
    > "$work/installer-gui-build.out" 2>&1
(
    export PATH="$fakebin:$PATH" INSTALL_TEST_ZIG_LOG="$work/shared-gui-build.log"
    : > "$INSTALL_TEST_ZIG_LOG"
    sketerm_build "$fixture" gui 1 "$cef_include" "$cef_lib" "" amd64 >/dev/null 2>&1
)
cmp -s "$work/shared-gui-build.log" "$work/installer-gui-build.log" \
    || fail "install.sh GUI build diverged from the shared sketerm_build recipe"

# Same for the mux-only kind, and for a GUI build with no CEF available.
BASH_ENV="$work/no-packager.bash" \
    TMPDIR="$work/shared-tmp" \
    PATH="$fakebin:$PATH" \
    SKETERM_TIC="$fakebin/tic" \
    INSTALL_TEST_ZIG_LOG="$work/installer-mux-build.log" \
    "$fixture/dist/install.sh" --mux-only --no-install \
    > "$work/installer-mux-build.out" 2>&1
(
    export PATH="$fakebin:$PATH" INSTALL_TEST_ZIG_LOG="$work/shared-mux-build.log"
    : > "$INSTALL_TEST_ZIG_LOG"
    sketerm_build "$fixture" mux 0 "$cef_include" "$cef_lib" "no cef" amd64 >/dev/null 2>&1
)
cmp -s "$work/shared-mux-build.log" "$work/installer-mux-build.log" \
    || fail "install.sh mux build diverged from the shared sketerm_build recipe"
[[ "$(<"$work/shared-mux-build.log")" != *"<web>"* ]] \
    || fail "shared mux recipe built the browser helper"

(
    export PATH="$fakebin:$PATH" INSTALL_TEST_ZIG_LOG="$work/shared-nocef-build.log"
    : > "$INSTALL_TEST_ZIG_LOG"
    sketerm_build "$fixture" gui 0 /nope /nope "CEF headers or runtime not found" x86_64 \
        > "$work/shared-nocef.out" 2>&1
)
[[ "$(<"$work/shared-nocef-build.log")" != *"<web>"* ]] \
    || fail "shared recipe built the browser helper without CEF"
[[ "$(<"$work/shared-nocef.out")" == *"packaging browser identity without sketerm-webengine"* ]] \
    || fail "shared recipe did not explain the omitted browser helper"

# Build the real deployment artifact for each supported package architecture,
# then pass it through both plain and Debian staging. Reading e_machine from the
# staged/package copy catches a target argument that was omitted or mismapped.
elf_machine() {
    local lo hi
    read -r lo hi < <(od -An -tu1 -j18 -N2 "$1")
    printf '%s\n' "$((lo + hi * 256))"
}

# The macOS artifact is one build for every package architecture. Its real
# output name proves build.zig and stage.sh agree on the naming rule.
mac_target=aarch64-macos
mac_name=$(sketerm_portable_artifact_name "$mac_target")
(
    cd "$root"
    zig build mux-portable -Doptimize=ReleaseFast \
        -Dportable-target="$mac_target" --prefix "$work/cross-macos"
)
macho_arm64() {
    [ "$(od -An -tx1 -N8 "$1" | tr -d ' \n')" = cffaedfe0c000001 ]
}
macho_arm64 "$work/cross-macos/bin/$mac_name" \
    || fail "$mac_target build is not a Mach-O arm64 $mac_name"
cp "$work/cross-macos/bin/$mac_name" "$fixture/zig-out/bin/$mac_name"

for spec in \
        'x86_64 x86_64-linux-musl 62 amd64' \
        'aarch64 aarch64-linux-musl 183 arm64'; do
    read -r host_arch portable_target machine deb_arch <<< "$spec"
    cross_prefix="$work/cross-$host_arch"
    (
        cd "$root"
        zig build mux-portable -Doptimize=ReleaseFast \
            -Dportable-target="$portable_target" --prefix "$cross_prefix"
    )
    cross_artifact="$cross_prefix/bin/$(sketerm_portable_artifact_name "$portable_target")"
    [ "$(elf_machine "$cross_artifact")" -eq "$machine" ] \
        || fail "$portable_target build has the wrong ELF e_machine"

    cp "$cross_artifact" "$fixture/zig-out/bin/sketerm-mux"
    cp "$cross_artifact" "$fixture/zig-out/bin/sketerm-mux-portable"

    plain_arch_tmp="$work/plain-$host_arch"
    mkdir -p "$plain_arch_tmp"
    : > "$work/plain-$host_arch-zig.log"
    BASH_ENV="$work/no-packager.bash" \
        TMPDIR="$plain_arch_tmp" \
        PATH="$fakebin:$PATH" \
        SKETERM_TIC="$fakebin/tic" \
        INSTALL_TEST_UNAME_M="$host_arch" \
        INSTALL_TEST_ZIG_LOG="$work/plain-$host_arch-zig.log" \
        "$fixture/dist/install.sh" --mux-only --no-install \
        > "$work/plain-$host_arch.out" 2>&1
    plain_arch_stages=("$plain_arch_tmp"/tmp.*)
    [ ${#plain_arch_stages[@]} -eq 1 ] \
        || fail "$host_arch plain packaging did not preserve exactly one stage"
    plain_portable="${plain_arch_stages[0]}/usr/lib/sketerm/sketerm-mux-portable"
    [ "$(elf_machine "$plain_portable")" -eq "$machine" ] \
        || fail "$host_arch plain stage has the wrong portable ELF e_machine"
    macho_arm64 "${plain_arch_stages[0]}/usr/lib/sketerm/$mac_name" \
        || fail "$host_arch plain stage lacks the macOS portable artifact"
    [[ "$(<"$work/plain-$host_arch-zig.log")" == \
        *"<call> <build> <mux-portable> <-Doptimize=ReleaseFast> <-Dportable-target=$portable_target>"* ]] \
        || fail "$host_arch plain packaging did not pass $portable_target"

    : > "$work/debian-$host_arch-zig.log"
    staged_portable="$work/debian-$host_arch-portable"
    BASH_ENV="$work/no-makepkg.bash" \
        PATH="$fakebin:$PATH" \
        SKETERM_TIC="$fakebin/tic" \
        INSTALL_TEST_DPKG_ARCH="$deb_arch" \
        INSTALL_TEST_ZIG_LOG="$work/debian-$host_arch-zig.log" \
        INSTALL_TEST_DEB_LOG="$INSTALL_TEST_DEB_LOG" \
        INSTALL_TEST_CONTROL_LOG="$INSTALL_TEST_CONTROL_LOG" \
        INSTALL_TEST_STAGED_PORTABLE_LOG="$staged_portable" \
        INSTALL_TEST_REAL_DPKG_DEB="$real_dpkg_deb" \
        INSTALL_TEST_FORBIDDEN="$INSTALL_TEST_FORBIDDEN" \
        "$fixture/dist/install.sh" --mux-only --no-install \
        > "$work/debian-$host_arch.out" 2>&1
    [ "$(grep '^Architecture:' "$INSTALL_TEST_CONTROL_LOG")" = "Architecture: $deb_arch" ] \
        || fail "$host_arch Debian control architecture is inconsistent"
    [[ "$(basename "$(<"$INSTALL_TEST_DEB_LOG")")" == *"_${deb_arch}.deb" ]] \
        || fail "$host_arch Debian filename architecture is inconsistent"
    [ "$(elf_machine "$staged_portable/sketerm-mux-portable")" -eq "$machine" ] \
        || fail "$host_arch Debian stage has the wrong portable ELF e_machine"
    macho_arm64 "$staged_portable/$mac_name" \
        || fail "$host_arch Debian stage lacks the macOS portable artifact"
    [[ "$(<"$work/debian-$host_arch-zig.log")" == \
        *"<call> <build> <mux-portable> <-Doptimize=ReleaseFast> <-Dportable-target=$portable_target>"* ]] \
        || fail "$host_arch Debian packaging did not pass $portable_target"
    [[ "$(<"$work/debian-$host_arch-zig.log")" == \
        *"<call> <build> <mux-portable> <-Doptimize=ReleaseFast> <-Dportable-target=$mac_target>"* ]] \
        || fail "$host_arch Debian packaging did not build $mac_target"

    if [ -n "$real_dpkg_deb" ]; then
        deb_extract="$work/debian-$host_arch-extract"
        mkdir -p "$deb_extract"
        "$real_dpkg_deb" -x "$(<"$INSTALL_TEST_DEB_LOG")" "$deb_extract"
        [ "$($real_dpkg_deb -f "$(<"$INSTALL_TEST_DEB_LOG")" Architecture)" = "$deb_arch" ] \
            || fail "$host_arch Debian archive architecture is inconsistent"
        [ "$(elf_machine "$deb_extract/usr/lib/sketerm/sketerm-mux-portable")" -eq "$machine" ] \
            || fail "$host_arch Debian archive has the wrong portable ELF e_machine"
    fi
done

printf 'PASS: installer argument routing and package contents\n'
