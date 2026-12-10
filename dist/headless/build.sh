#!/usr/bin/env bash
#
# Build the headless browser-server release bundle of HEAD in a pinned
# container (docs/release.md) and write it, plus its .sha256, to OUTPUT_DIR.
# The build context is a clean depth-1 clone of HEAD, never the worktree:
# uncommitted changes are left out, and the clone's .git gives the binaries
# their real commit stamp (build.zig runs `git describe`).

set -euo pipefail

out=${1:?usage: dist/headless/build.sh OUTPUT_DIR}
here=$(dirname "$(readlink -f "$0")")
root=$(git -C "$here" rev-parse --show-toplevel)
# shellcheck source=../stage.sh
source "$root/dist/stage.sh"

commit=$(git -C "$root" rev-parse HEAD)
image=sketerm-headless-build
work=$(mktemp -d)
cid=
cleanup() {
    [ -z "$cid" ] || docker rm "$cid" >/dev/null
    rm -rf "$work"
}
trap cleanup EXIT

# Tags are not fetched, so the stamp is the same before and after tagging.
git init -q "$work/src"
git -C "$work/src" fetch -q --depth 1 --no-tags "file://$root" "$commit"
git -C "$work/src" checkout -q --detach FETCH_HEAD
version=$(sketerm_semver "$work/src")
asset="sketerm-headless-$version-linux-x86_64.tar.gz"

sketerm_say "building $asset from $commit"
docker build -f "$work/src/dist/headless/Dockerfile" -t "$image" "$work/src"

mkdir -p "$out"
cid=$(docker create "$image")
docker cp "$cid:/out/$asset" "$out/$asset"
docker cp "$cid:/out/$asset.sha256" "$out/$asset.sha256"
(cd "$out" && sha256sum -c "$asset.sha256")
sketerm_say "wrote $out/$asset"
