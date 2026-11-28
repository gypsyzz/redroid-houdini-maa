#!/usr/bin/env bash
set -euo pipefail

# Check that a running container translates ARM code: the settings that select houdini, the linker fix, and an
# ARM64 program actually run through the translator. That last step is the one an expired, unpatched libhoudini
# fails.
#
# Usage: check.sh [CONTAINER]     (default: $REDROID_NAME, or redroid13-houdini)
#
# Needs python3 on the host to write the 808-byte test program; it puts that one file in /data/local/tmp and
# removes it again.

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
NAME="${1:-${REDROID_NAME:-redroid13-houdini}}"
TEST_PROGRAM="/data/local/tmp/redroid-check-arm64"

die() {
    echo "Error: $*" >&2
    exit 1
}

in_container() {
    docker exec "$NAME" "$@" | tr -d '\r'
}

FAILED=0
report() {
    local label="$1" found="$2" wanted="$3"
    if [[ "$found" == "$wanted" ]]; then
        echo "ok    $label: $found"
    else
        echo "FAIL  $label: '$found', expected '$wanted'"
        FAILED=1
    fi
}

command -v docker >/dev/null 2>&1 || die "Required command not found: docker"
command -v python3 >/dev/null 2>&1 || die "Required command not found: python3"
[[ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" == "true" ]] || die "Container is not running: $NAME"

report "Android has booted" "$(in_container getprop sys.boot_completed)" "1"
report "native bridge" "$(in_container getprop ro.dalvik.vm.native.bridge)" "libhoudini.so"
report "64-bit ABIs offered to apps" "$(in_container getprop ro.product.cpu.abilist64)" "x86_64,arm64-v8a"
report "libhoudini.so is the patched one" "$(in_container sha256sum /system/lib64/libhoudini.so | cut -d' ' -f1)" "847be255d03886974ff0cff09d09b7530301d24671ce0f80172ab3a0629d23b8"
report "linker configuration permits houdini's ARM64 libraries" "$(in_container grep -c 'namespace.default.permitted.paths += /system/${LIB}/arm64$' /linkerconfig/ld.config.txt)" "1"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"; docker exec "$NAME" rm -f "$TEST_PROGRAM" >/dev/null 2>&1 || true' EXIT
python3 "$ROOT/make-arm64-hello.py" "$scratch/hello"
docker cp --quiet "$scratch/hello" "$NAME:$TEST_PROGRAM"
in_container chmod 755 "$TEST_PROGRAM"
report "an ARM64 program runs through houdini" "$(in_container /system/bin/houdini64 "$TEST_PROGRAM" 2>&1 || true)" "hello from arm64"

if [[ "$FAILED" != 0 ]]; then
    echo "Some checks failed."
    exit 1
fi
echo "All checks passed."
