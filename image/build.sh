#!/usr/bin/env bash
set -euo pipefail

# Build the Redroid 13 image with Intel's houdini ARM translator, patched so that it keeps working after its
# built-in expiry date. See ../README.en.md (README.md in Chinese).
#
# Usage: build.sh [IMAGE]
#   IMAGE   name and tag for the built image (default: redroid13-houdini:hpe14-patched)
#
# Work files go to ${REDROID_BUILD_DIR:-~/.cache/redroid-houdini}: the two checkouts (about 290 MB) and the Docker
# build context made from them (about 210 MB). All of it can be deleted after the build.

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

IMAGE="${1:-redroid13-houdini:hpe14-patched}"
WORK_DIR="${REDROID_BUILD_DIR:-$HOME/.cache/redroid-houdini}"

# houdini 14.0.0_z.GoogleGame_com1.2, extracted from Google Play Games for PC. The commit pins the exact files.
HOUDINI_REPOSITORY="https://github.com/supremegamers/vendor_intel_proprietary_houdini"
HOUDINI_COMMIT="9e77896350caccd228b36b2e1b4a994aa4bd48da"
HOUDINI_DIR="$WORK_DIR/houdini-$HOUDINI_COMMIT"

# What Redroid 12 and later need on top of the houdini files: Android's linker only loads libraries from the paths
# its generated configuration permits, and houdini's ARM libraries are not among them. These files are init.rc with
# four added lines, which patch that configuration at every boot, and the two patches they apply.
HACK_REPOSITORY="https://github.com/rote66/redroid_libhoudini_hack"
HACK_COMMIT="a2194c5e294cbbfdfe87e51eb9eddb4c3621d8c3"
HACK_DIR="$WORK_DIR/libhoudini-hack-$HACK_COMMIT"
HACK_ANDROID_VERSION="13.0.0"

CONTEXT_DIR="$WORK_DIR/context"

die() {
    echo "Error: $*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# Check out exactly one commit of a repository; the commit hash vouches for the content.
fetch_commit() {
    local repository="$1" commit="$2" target="$3"

    if [[ -d "$target/.git" && "$(git -C "$target" rev-parse HEAD 2>/dev/null)" == "$commit" ]]; then
        # Start from the committed files again, in case an earlier run was interrupted.
        git -C "$target" checkout --quiet --force "$commit"
        return 0
    fi
    rm -rf "$target"
    mkdir -p "$target"
    git -C "$target" init --quiet
    git -C "$target" remote add origin "$repository"
    echo "Fetching $repository ($commit) ..."
    git -C "$target" fetch --quiet --depth 1 origin "$commit"
    git -C "$target" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
    [[ "$(git -C "$target" rev-parse HEAD)" == "$commit" ]] || die "Fetched something other than $commit from $repository"
}

prepare_context() {
    rm -rf "$CONTEXT_DIR"
    mkdir -p "$CONTEXT_DIR/system"
    cp -r "$HOUDINI_DIR/prebuilts/." "$CONTEXT_DIR/system/"

    cp -r "$HACK_DIR/$HACK_ANDROID_VERSION/etc/." "$CONTEXT_DIR/system/etc/"

    "$ROOT/patch-timebomb.sh" "$CONTEXT_DIR/system/lib64/libhoudini.so"

    # The init script the houdini repository ships points at /vendor; this one registers the translator from /system.
    cp "$ROOT/houdini.rc" "$CONTEXT_DIR/system/etc/init/houdini.rc"

    # Android's usual modes, whatever umask the checkout was made with.
    find "$CONTEXT_DIR/system" -type d -exec chmod 755 {} +
    find "$CONTEXT_DIR/system" -type f -exec chmod 644 {} +
    chmod 755 "$CONTEXT_DIR/system/bin/houdini" "$CONTEXT_DIR/system/bin/houdini64"

    cp "$ROOT/Dockerfile" "$CONTEXT_DIR/Dockerfile"
}

require_command git
require_command docker

fetch_commit "$HOUDINI_REPOSITORY" "$HOUDINI_COMMIT" "$HOUDINI_DIR"
fetch_commit "$HACK_REPOSITORY" "$HACK_COMMIT" "$HACK_DIR"
prepare_context
docker build --tag "$IMAGE" "$CONTEXT_DIR"
echo "Built image: $IMAGE"
