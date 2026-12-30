#!/usr/bin/env bash
#
# The package-independent half of every backend: version derivation,
# the build recipe, and the install tree. Sourced by dist/install.sh and by
# dist/PKGBUILD (which sets $startdir before sourcing), so nothing here may
# assume install.sh's helpers, options or globals exist.

# Progress output through whichever caller's helpers exist: install.sh's
# say/warn, else makepkg's msg/warning, else plain text.
sketerm_say() {
    if declare -F say >/dev/null 2>&1; then say "$*"
    elif declare -F msg >/dev/null 2>&1; then msg "%s" "$*"
    else printf '==> %s\n' "$*"
    fi
}

sketerm_warn() {
    if declare -F warn >/dev/null 2>&1; then warn "$*"
    elif declare -F warning >/dev/null 2>&1; then warning "%s" "$*"
    else printf '==> WARNING: %s\n' "$*" >&2
    fi
}

sketerm_is_macos() { [ "$(uname -s)" = Darwin ]; }

# `install -D`, which macOS's own install does not have.
sketerm_install() {
    local mode=$1 source=$2 output=$3
    mkdir -p "$(dirname "$output")" && install -m "$mode" "$source" "$output"
}

# The service file is UTF-8 and both the escaper below and D-Bus's value
# decoder handle arbitrary bytes, so only what genuinely breaks the file
# format is rejected: a newline ends the line, and control characters are not
# representable in it. A home directory with an accented name is a normal
# prefix, and rejecting it as non-ASCII bought nothing.
sketerm_validate_install_prefix() {
    local prefix=$1
    local LC_ALL=C
    [[ "$prefix" == /* && "$prefix" != *[[:cntrl:]]* ]]
}

# Quote one activation argument through both the service-file value decoder
# and D-Bus's shell-style command-line parser.
sketerm_quote_service_arg() {
    local value=$1 quoted='"' char
    local i
    for ((i = 0; i < ${#value}; i++)); do
        char=${value:i:1}
        case "$char" in
            '"'|'$'|'`') quoted+="\\\\$char" ;;
            '\')         quoted+='\\\\' ;;
            *)           quoted+="$char" ;;
        esac
    done
    printf '%s"\n' "$quoted"
}

sketerm_install_portal_service() {
    local source=$1 output=$2 prefix=$3 executable quoted line
    local found=0 tmp="$output.tmp"

    sketerm_validate_install_prefix "$prefix" || {
        printf '==> ERROR: install prefix must be an absolute path free of newlines and control characters\n' >&2
        return 1
    }
    while [ "$prefix" != / ] && [[ "$prefix" == */ ]]; do
        prefix=${prefix%/}
    done

    # Distro packages install the canonical source file unchanged.
    if [ "$prefix" = /usr ]; then
        sketerm_install 644 "$source" "$output"
        return
    fi

    if [ "$prefix" = / ]; then
        executable=/bin/sketerm
    else
        executable="$prefix/bin/sketerm"
    fi
    quoted=$(sketerm_quote_service_arg "$executable")

    install -d "$(dirname "$output")"
    : > "$tmp"
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            'Exec=/usr/bin/sketerm portal')
                printf 'Exec=%s portal\n' "$quoted" >> "$tmp"
                found=$((found + 1)) ;;
            Exec=*)
                rm -f "$tmp"
                printf '==> ERROR: unexpected Exec entry in %s\n' "$source" >&2
                return 1 ;;
            *)
                printf '%s\n' "$line" >> "$tmp" ;;
        esac
    done < "$source"
    if [ "$found" -ne 1 ]; then
        rm -f "$tmp"
        printf '==> ERROR: expected exactly one portal Exec entry in %s\n' "$source" >&2
        return 1
    fi
    install -m644 "$tmp" "$output"
    rm -f "$tmp"
}

# Map the package manager's host architecture to the deployment artifact's
# baseline Linux target. Keep aliases from both dpkg and uname/makepkg here.
# Failure is NOT fatal: the daemon and GUI build fine on every Linux
# architecture, only the musl artifact `sketerm ssh` scp's to a remote host
# has a fixed target list. Callers degrade, so the message is a warning.
sketerm_portable_target_for_arch() {
    case "$1" in
        x86_64|amd64) printf 'x86_64-linux-musl\n' ;;
        aarch64|arm64) printf 'aarch64-linux-musl\n' ;;
        *)
            sketerm_warn "unsupported Linux package architecture for sketerm-mux-portable: $1 (supported: x86_64/amd64, aarch64/arm64)"
            return 1 ;;
    esac
}

# The non-Linux portable targets every package carries beside its own Linux
# one, so deployment reaches those hosts too (cross builds need no SDK; Zig
# ad-hoc signs the Mach-O, which Apple Silicon requires to exec it). The
# declaring home of the target set is src/mux/portable.zig; stage.sh cannot
# import it, so dist/test-install.sh drift-tests this list and the Linux
# mapping above against that table.
sketerm_portable_foreign_targets() {
    printf 'aarch64-macos\n'
}

# The file `zig build mux-portable -Dportable-target=$1` installs: portable.zig's
# rule, Linux unsuffixed and every other OS suffixed by its triple.
sketerm_portable_artifact_name() {
    case "$1" in
        *-linux-*) printf 'sketerm-mux-portable\n' ;;
        *) printf 'sketerm-mux-portable-%s\n' "$1" ;;
    esac
}

# The semver alone; its one source of truth is .version in build.zig.zon.
sketerm_semver() {
    grep -m1 '\.version' "$1/build.zig.zon" | sed -E 's/.*"([^"]+)".*/\1/'
}

# The CEF release build.zig pins, which names its download directory.
sketerm_cef_version() {
    sed -nE 's/^const CEF_VERSION = "([^"]+)";$/\1/p' "$1/build.zig"
}

# The one derivation of the package version. A non-git tree (release
# tarball) simply has no .r<n>.g<sha>.
sketerm_pkgver() {
    local root=$1 ver
    ver=$(sketerm_semver "$root")
    if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        printf '%s.r%s.g%s' "$ver" \
            "$(git -C "$root" rev-list --count HEAD)" \
            "$(git -C "$root" rev-parse --short=7 HEAD)"
    else
        printf '%s' "$ver"
    fi
}

# The one build recipe. $web_ok gates the browser helper; $web_skip_reason is
# the caller's explanation for why it is off, $7 is the package manager's
# host architecture (empty reason for Arch, which requires distro cef), and
# $8 (default 1) says whether gtk4-layer-shell development files exist: 0
# builds the GUI with -Dlayer-shell=false, which keeps quake mode on the
# xdg-toplevel fallback everywhere (Ubuntu 24.04 ships no
# libgtk4-layer-shell-dev; Arch always has it, so PKGBUILD passes 1).
# build.zig knows that option on Linux only.
sketerm_build() {
    local root=$1 kind=$2 web_ok=$3 cef_include=$4 cef_lib=$5 web_skip_reason=${6:-}
    local package_arch=$7 layer_shell=${8:-1} portable_target target
    local gui_flags=()
    # A package is installed on machines other than the one that built it:
    # zig's default (-Dcpu=native) can bake in AVX-512 and the like, which
    # SIGILLs on an older CPU. mux-portable picks baseline itself.
    local cpu_flag=-Dcpu=baseline
    portable_target=$(sketerm_portable_target_for_arch "$package_arch") || portable_target=
    cd "$root"

    if [ "$kind" = gui ]; then
        if sketerm_is_macos; then
            # Zig 0.17 looks for sketerm-gui.pc in the caller's environment.
            export PKG_CONFIG_PATH="$root/vendor/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
        elif [ "$layer_shell" -eq 0 ]; then
            gui_flags+=(-Dlayer-shell=false)
            sketerm_warn "gtk4-layer-shell development files missing; quake_edge and quake_monitor fall back to xdg-toplevel placement (install libgtk4-layer-shell-dev for wlr-layer-shell placement)"
        fi
        # Normal builds runtime-load Opus automatically, and the forwarded-app
        # video codecs when their headers are present (-Dvideo auto-detects
        # and prints a note when it turns itself off).
        sketerm_say "building GUI + daemon"
        zig build -Doptimize=ReleaseFast "$cpu_flag" ${gui_flags[@]+"${gui_flags[@]}"}
        if [ "$web_ok" -eq 1 ]; then
            # The browser helper is built against a SPLIT cef install (headers
            # and runtime in two places, unlike the single-tree upstream
            # tarball), so both halves are pointed at explicitly.
            # -Dcef-runtime-dir defaults to -Dcef-lib, which is already the
            # installed location, so the rpath and the LD_PRELOAD the helper
            # re-execs with are both correct in the package.
            sketerm_say "building browser helper"
            zig build web -Doptimize=ReleaseFast "$cpu_flag" \
                -Dcef-include="$cef_include" \
                -Dcef-lib="$cef_lib"
        else
            sketerm_warn "$web_skip_reason; packaging browser identity without sketerm-webengine"
        fi
    else
        sketerm_say "building daemon only"
        zig build mux -Doptimize=ReleaseFast "$cpu_flag"
    fi

    # The portable daemon compiles the Opus and video probes out and stays
    # static/codec-free by design; it is what gets scp'd to servers.
    if [ -n "$portable_target" ]; then
        for target in "$portable_target" $(sketerm_portable_foreign_targets); do
            zig build mux-portable -Doptimize=ReleaseFast \
                -Dportable-target="$target"
        done
    else
        sketerm_warn "packaging without sketerm-mux-portable; \`sketerm ssh <host>\` will need sketerm-mux already installed there"
    fi
}

# Stage every bundled SVG of one icon directory. An empty or missing source
# directory is a hard error: silently staging nothing is exactly the failure
# this glob replaced.
sketerm_stage_icon_dir() {
    local source_dir=$1 dest_dir=$2 svg staged=0
    for svg in "$source_dir"/*.svg; do
        [ -f "$svg" ] || continue
        sketerm_install 644 "$svg" "$dest_dir/${svg##*/}"
        staged=$((staged + 1))
    done
    if [ "$staged" -eq 0 ]; then
        printf '==> ERROR: no icons found in %s\n' "$source_dir" >&2
        return 1
    fi
}

# Stage the package-independent install tree for every backend. A Mac gets it
# without what only a Linux desktop reads, and with the browser helper as the
# bundle it runs from; $9 is the CEF runtime directory that bundle copies.
sketerm_stage() {
    local root=$1 dest=$2 kind=$3 with_web=$4 tic_bin=$5 license_name=$6
    local service_prefix=${7:-/usr} with_portable=${8:-1} cef_lib=${9:-}
    local i
    cd "$root"

    sketerm_install 755 zig-out/bin/sketerm-mux "$dest/usr/bin/sketerm-mux"
    # Told explicitly rather than probed: a zig-out left over from a build on
    # another architecture must not be packaged as this one's artifact.
    # The foreign (macOS) artifacts ride the same gate: a package either can
    # deploy the daemon or says it cannot, never half of it.
    if [ "$with_portable" -eq 1 ]; then
        sketerm_install 755 zig-out/bin/sketerm-mux-portable \
            "$dest/usr/lib/sketerm/sketerm-mux-portable"
        for i in $(sketerm_portable_foreign_targets); do
            i=$(sketerm_portable_artifact_name "$i")
            sketerm_install 755 "zig-out/bin/$i" "$dest/usr/lib/sketerm/$i"
        done
    fi

    if [ "$kind" = gui ]; then
        sketerm_install 755 zig-out/bin/sketerm "$dest/usr/bin/sketerm"
        for i in files viewer editor web; do
            ln -f "$dest/usr/bin/sketerm" "$dest/usr/bin/sketerm-$i"
        done

        if [ "$with_web" -eq 1 ] && sketerm_is_macos; then
            dist/macos-bundle.sh "$dest/usr/lib/sketerm" \
                zig-out/bin/sketerm-webengine "$cef_lib" --copy
        elif [ "$with_web" -eq 1 ]; then
            sketerm_install 755 zig-out/bin/sketerm-webengine \
                "$dest/usr/bin/sketerm-webengine"
        fi

        if ! sketerm_is_macos; then
            for i in dev.sker.sketerm dev.sker.sketerm.files dev.sker.sketerm.viewer \
                     dev.sker.sketerm.editor dev.sker.sketerm.web; do
                sketerm_install 644 "data/$i.desktop" \
                    "$dest/usr/share/applications/$i.desktop"
                sketerm_install 644 data/systemd/10-sketerm-oom.conf \
                    "$dest/usr/lib/systemd/user/app-$i@.service.d/10-sketerm-oom.conf"
            done
            sketerm_install 644 data/sketerm.portal \
                "$dest/usr/share/xdg-desktop-portal/portals/sketerm.portal"
            sketerm_install_portal_service \
                data/org.freedesktop.impl.portal.desktop.sketerm.service \
                "$dest/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sketerm.service" \
                "$service_prefix"
        fi
        # Icons are staged by glob, never by a hand-written list: a list is how
        # the bookmark button shipped as the text "Bookmark" for two releases.
        # dist/test-install.sh drift-tests the result against src/'s references.
        for i in apps actions; do
            sketerm_stage_icon_dir "data/icons/hicolor/scalable/$i" \
                "$dest/usr/share/icons/hicolor/scalable/$i" || return 1
        done

        sketerm_install 644 data/sample.layout "$dest/usr/share/sketerm/sample.layout"
        # opencode plugin that pushes `sketerm mcp` sub-agent events into
        # the orchestrating session (docs/mcp.md, Sub-agents).
        sketerm_install 644 data/opencode/sketerm-agents.js \
            "$dest/usr/share/sketerm/opencode/sketerm-agents.js"

        for i in crt crt-lottes crt-easymode zfast-crt; do
            sketerm_install 644 "data/shaders/$i.glsl" \
                "$dest/usr/share/sketerm/shaders/$i.glsl"
        done
        sketerm_install 644 data/shaders/README "$dest/usr/share/sketerm/shaders/README"
    fi

    sketerm_install 644 LICENSE "$dest/usr/share/licenses/$license_name/LICENSE"
    sketerm_install 644 data/sample.conf "$dest/usr/share/sketerm/sample.conf"

    sketerm_install 644 data/shell-integration/sketerm.bash \
        "$dest/usr/share/sketerm/shell-integration/sketerm.bash"
    sketerm_install 644 data/shell-integration/sketerm.zsh \
        "$dest/usr/share/sketerm/shell-integration/sketerm.zsh"
    sketerm_install 644 data/shell-integration/sketerm.fish \
        "$dest/usr/share/sketerm/shell-integration/sketerm.fish"
    sketerm_install 644 data/shell-integration/zsh/.zshenv \
        "$dest/usr/share/sketerm/shell-integration/zsh/.zshenv"
    sketerm_install 644 data/shell-integration/bash/sketerm-rc.bash \
        "$dest/usr/share/sketerm/shell-integration/bash/sketerm-rc.bash"
    sketerm_install 644 data/shell-integration/fish-xdg/fish/vendor_conf.d/sketerm.fish \
        "$dest/usr/share/sketerm/shell-integration/fish-xdg/fish/vendor_conf.d/sketerm.fish"

    if [ -n "$tic_bin" ]; then
        install -d "$dest/usr/share/terminfo"
        "$tic_bin" -x -o "$dest/usr/share/terminfo" terminfo/sketerm-256color.src
    fi
}
