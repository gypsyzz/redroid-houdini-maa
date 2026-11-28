#!/usr/bin/env bash
set -euo pipefail

# Remove the expiry check from the 64-bit libhoudini.so of houdini 14.0.0_z.GoogleGame_com1.2.
#
# Every houdini build carries a date after which it refuses to translate ARM code: it compares the clock with a
# constant compiled into it and, when the date has passed, jumps to a crash. For this build the date is
# 2026-08-31 00:00 UTC. The patch replaces that one conditional jump (6 bytes, "jae") with no-ops, so the comparison
# is still made and nothing follows from it.
#
# The patch was published by Vvamp in https://github.com/waydroid-helper/waydroid-helper/issues/127 and
# https://github.com/Vvamp/Libhoudini-hpe-14-timebomb-patch. It applies to exactly one file, identified by its
# SHA-256; anything else is refused.
#
# Usage: patch-timebomb.sh PATH/TO/lib64/libhoudini.so

LIBRARY="${1:-}"

STOCK_SHA256="b321439df5a64ff29a62bb168303e58f800e94113c399f52795c42793f7f5f1e"
PATCHED_SHA256="847be255d03886974ff0cff09d09b7530301d24671ce0f80172ab3a0629d23b8"
PATCH_OFFSET=$((0xe6085))
STOCK_BYTES="0f 83 68 0d 00 00"

die() {
    echo "Error: $*" >&2
    exit 1
}

[[ -n "$LIBRARY" && -f "$LIBRARY" ]] || die "Usage: $0 PATH/TO/lib64/libhoudini.so"

hash_of() {
    sha256sum "$1" | cut -d' ' -f1
}

current="$(hash_of "$LIBRARY")"
if [[ "$current" == "$PATCHED_SHA256" ]]; then
    echo "Already patched: $LIBRARY"
    exit 0
fi
[[ "$current" == "$STOCK_SHA256" ]] || die "$LIBRARY is not the libhoudini.so this patch was made for (SHA-256 $current). Not touched."

found="$(od -An -tx1 -j "$PATCH_OFFSET" -N 6 "$LIBRARY" | xargs)"
[[ "$found" == "$STOCK_BYTES" ]] || die "Unexpected bytes at offset $PATCH_OFFSET: $found. Not touched."

printf '\x90\x90\x90\x90\x90\x90' | dd of="$LIBRARY" bs=1 seek="$PATCH_OFFSET" conv=notrunc status=none

[[ "$(hash_of "$LIBRARY")" == "$PATCHED_SHA256" ]] || die "$LIBRARY does not have the expected SHA-256 after patching. Fetch it again."
echo "Patched: $LIBRARY"
