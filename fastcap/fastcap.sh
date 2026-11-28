#!/usr/bin/env bash
set -euo pipefail

# Faster screenshots from a Redroid container, by keeping one screencap process warm on the device.
# See README.en.md (README.md in Chinese) for how it works and the measurements.
#
# Usage:
#   fastcap.sh build              compile libfastcap.so and fastgz with the host compiler
#   fastcap.sh deploy SERIAL      push them to a device, start the server and time it against stock screencap
#   fastcap.sh status SERIAL      show whether the server is running and time the paths
#   fastcap.sh remove SERIAL      stop the server and delete its files from the device
#   fastcap.sh override MAA_DIR   write MAA_DIR/resource/config_custom.json, which makes that MAA copy call fastcap
#
# SERIAL is an adb serial such as 127.0.0.1:5555. MAA only gets its frame from fastcap on devices where it is
# deployed; on any other device the override falls back to plain screencap.

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

SOURCE_DIR="$ROOT/src"
BUILD_DIR="${FASTCAP_HOME:-$HOME/.local/share/fastcap}"
LIBRARY="$BUILD_DIR/libfastcap.so"
COMPRESSOR="$BUILD_DIR/fastgz"
DEVICE_DIR="/data/local/tmp/fastcap"

# fastgz compresses with Intel's ISA-L. Ubuntu packages only its shared library, so a static one is built once from
# this pinned source, into the build folder.
ISAL_VERSION="2.31.1"
ISAL_COMMIT="c387163fcbca62701d646149564c550c78a4f985"
ISAL_DIR="$BUILD_DIR/isa-l-$ISAL_VERSION"
ISAL_LIBRARY="$ISAL_DIR/bin/isa-l.a"

ACTION="${1:-}"
SERIAL="${2:-}"

die() {
    echo "Error: $*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

build_isal() {
    if [[ -f "$ISAL_LIBRARY" ]]; then
        return 0
    fi
    require_command git
    require_command make
    command -v nasm >/dev/null 2>&1 || die "Building ISA-L needs nasm: sudo apt install nasm"

    if [[ ! -d "$ISAL_DIR" ]]; then
        git -c advice.detachedHead=false clone --quiet --depth 1 --branch "v$ISAL_VERSION" https://github.com/intel/isa-l "$ISAL_DIR"
    fi
    [[ "$(git -C "$ISAL_DIR" rev-parse HEAD)" == "$ISAL_COMMIT" ]] || die "$ISAL_DIR is not ISA-L v$ISAL_VERSION ($ISAL_COMMIT). Delete the folder to fetch it again."
    # Only the two parts fastgz uses: deflate (igzip) and the CRC it needs for the gzip trailer.
    make -C "$ISAL_DIR" -f Makefile.unx units="crc igzip" -j"$(nproc)" lib >/dev/null
    [[ -f "$ISAL_LIBRARY" ]] || die "ISA-L did not build: $ISAL_LIBRARY is missing"
    echo "Built: $ISAL_LIBRARY"
}

build() {
    require_command gcc
    mkdir -p "$BUILD_DIR/stubs"

    # The server library runs inside Android's screencap, so it must bind to bionic. bionic is not available on the
    # host, so link against empty stand-ins that carry bionic's library names.
    gcc -shared -fPIC -nostdlib -fno-builtin -Wl,-soname,libc.so -o "$BUILD_DIR/stubs/libc.so" "$SOURCE_DIR/libc_stub.c"
    gcc -shared -fPIC -nostdlib -fno-builtin -Wl,-soname,libdl.so -o "$BUILD_DIR/stubs/libdl.so" "$SOURCE_DIR/libdl_stub.c"

    gcc -shared -fPIC -O2 -Wall -Wextra \
        -nostdlib -ffreestanding -fno-builtin -fno-stack-protector -fcf-protection=none -fvisibility=hidden \
        -Wl,-soname,libfastcap.so -Wl,--hash-style=both -Wl,-z,max-page-size=4096 -Wl,-z,noexecstack -Wl,--no-undefined \
        -o "$LIBRARY" "$SOURCE_DIR/fastcap.c" -L"$BUILD_DIR/stubs" -l:libc.so -l:libdl.so
    echo "Built: $LIBRARY"

    # The compressing client is its own process, so it is linked statically against the host's C library and ISA-L
    # and needs nothing from Android.
    build_isal
    gcc -O2 -Wall -Wextra -static -pthread -I"$ISAL_DIR/include" -o "$COMPRESSOR" "$SOURCE_DIR/fastgz.c" "$ISAL_LIBRARY" ||
        die "Could not build fastgz. It needs the static C library: sudo apt install libc6-dev"
    echo "Built: $COMPRESSOR"
}

# Build when nothing is built yet or a source file has changed since.
build_if_stale() {
    local source
    for source in "$SOURCE_DIR"/*.c; do
        if [[ ! -f "$LIBRARY" || ! -f "$COMPRESSOR" || "$source" -nt "$LIBRARY" || "$source" -nt "$COMPRESSOR" ]]; then
            build
            return 0
        fi
    done
}

device_shell() {
    adb -s "$SERIAL" shell "$@" | tr -d '\r'
}

require_device() {
    require_command adb
    [[ -n "$SERIAL" ]] || die "Missing the adb serial, for example: $0 $ACTION 127.0.0.1:5555"
    # A container this host's adb server has not talked to yet has to be connected first; harmless when it already is.
    if [[ "$SERIAL" == *:* ]]; then
        adb connect "$SERIAL" >/dev/null 2>&1 || true
    fi
    [[ "$(adb -s "$SERIAL" get-state 2>/dev/null)" == "device" ]] || die "No device with serial $SERIAL. Is the container running? (see: adb devices)"
}

# The server is the one screencap process that outlives its launcher and so belongs to init.
# An ordinary screencap that some MAA run has in flight keeps its real parent and is left alone.
stop_server() {
    device_shell 'for pid in $(pgrep -x screencap); do if [ "$(cut -d" " -f4 /proc/$pid/stat 2>/dev/null)" = 1 ]; then kill $pid; fi; done; rm -f '"$DEVICE_DIR"'/sock'
}

# Times are taken with the shell's own clock, so they do not include starting a `date` process.
time_paths() {
    device_shell '
        dir='"$DEVICE_DIR"'
        run() {
            for i in 1 2 3 4 5 6; do
                s=$EPOCHREALTIME; eval "$1" > /dev/null; e=$EPOCHREALTIME
                echo $(( (${e%.*} - ${s%.*}) * 1000 + (1${e#*.} - 1${s#*.}) / 1000 ))
            done | tr "\n" " "; echo ms
        }
        echo "frame sizes: stock $(screencap | wc -c) bytes, capture.sh $(sh $dir/capture.sh | wc -c), fastgz $($dir/fastgz 2>/dev/null | gzip -d 2>/dev/null | wc -c) after inflating"
        echo "compressed frame, which MAA asks for (6 runs each):"
        printf "  fastgz              : "; run "$dir/fastgz"
        printf "  screencap | gzip -1 : "; run "screencap | gzip -1"
        echo "raw frame (6 runs each):"
        printf "  capture.sh          : "; run "sh $dir/capture.sh"
        printf "  screencap           : "; run "screencap"'
}

status() {
    require_device
    device_shell '
        dir='"$DEVICE_DIR"'
        if [ ! -f $dir/libfastcap.so ]; then echo "fastcap is not deployed on this device"; exit 0; fi
        [ -x $dir/fastgz ] || echo "fastgz is missing: MAA falls back to capture.sh | gzip -1 (deploy again)"
        server=""
        for pid in $(pgrep -x screencap); do if [ "$(cut -d" " -f4 /proc/$pid/stat 2>/dev/null)" = 1 ]; then server=$pid; fi; done
        if [ -n "$server" ]; then echo "server running: pid $server, $(grep VmRSS /proc/$server/status | tr -s "\t " " ")"; else echo "server not running (the next capture starts it)"; fi'
    if [[ "$(device_shell "[ -f $DEVICE_DIR/capture.sh ] && echo yes")" == "yes" ]]; then
        time_paths
    fi
}

deploy() {
    require_device
    build_if_stale

    device_shell "mkdir -p $DEVICE_DIR && chmod 700 $DEVICE_DIR"
    # Push under temporary names and rename, so that a screenshot taken meanwhile never loads a half-written file.
    adb -s "$SERIAL" push "$LIBRARY" "$DEVICE_DIR/libfastcap.so.new" >/dev/null
    adb -s "$SERIAL" push "$COMPRESSOR" "$DEVICE_DIR/fastgz.new" >/dev/null
    adb -s "$SERIAL" push "$SOURCE_DIR/capture.sh" "$DEVICE_DIR/capture.sh.new" >/dev/null
    device_shell "cd $DEVICE_DIR && chmod 600 libfastcap.so.new capture.sh.new && chmod 700 fastgz.new && mv libfastcap.so.new libfastcap.so && mv capture.sh.new capture.sh && mv fastgz.new fastgz"
    # A server started from the previous library keeps running it until it is stopped.
    stop_server

    # The first capture finds no server, answers the slow way and starts one.
    device_shell "sh $DEVICE_DIR/capture.sh > /dev/null; sleep 1"
    echo "Deployed to $SERIAL."
    status
}

remove() {
    require_device
    stop_server
    device_shell "rm -rf $DEVICE_DIR"
    echo "Removed fastcap from $SERIAL."
}

# Write MaaCore's override file for resource/config.json into an MAA folder. MaaCore loads config_custom.json right
# after config.json; it has to be a complete copy, so it is regenerated from that folder's own file each time.
#
# Three changes, all to the "General" connection preset:
# - screencapRawWithGzip: "screencap | gzip -1" becomes fastgz, which fetches the frame from the warm server and
#   compresses it on several threads. If fastgz is missing or the server is down, the command continues with
#   capture.sh and gzip, and capture.sh in turn with plain screencap.
# - screencapRawByNC: the raw frame comes from capture.sh, with the same last resort.
# - ncAddress: for its RawByNc screenshot method MaaCore sends the device the first address in the device's ARP
#   table, expecting that to be the machine MAA runs on. On Docker's bridge another container can come first, so
#   sort the table, which puts the gateway (the Docker host, x.x.x.1) on top. Only matters to an MAA on that host.
override() {
    local maa_dir="$1"
    [[ -n "$maa_dir" ]] || die "Missing the MAA folder, for example: $0 override /path/to/MAA"
    local source="$maa_dir/resource/config.json"
    local target="$maa_dir/resource/config_custom.json"
    [[ -f "$source" ]] || die "Not found: $source"
    require_command jq

    local nc_address='[Adb] -s [AdbSerial] shell "cat /proc/net/arp | grep : | sort"'
    local capture="(sh $DEVICE_DIR/capture.sh 2>/dev/null || screencap)"
    local compressed="$DEVICE_DIR/fastgz 2>/dev/null || $capture"

    jq --arg nc "$nc_address" --arg capture "$capture" --arg compressed "$compressed" '
        (.connection[] | select(.configName == "General")) |= (
            .ncAddress = $nc
            | .screencapRawByNC |= sub("\"screencap "; "\"" + $capture + " ")
            | .screencapRawWithGzip |= sub("\"screencap "; "\"" + $compressed + " ")
        )' "$source" > "$target.tmp"

    # A release that words these commands differently would leave them untouched; say so instead of silently
    # running without the speed-up.
    if [[ "$(jq -r '.connection[] | select(.configName == "General") | (.screencapRawByNC | contains("capture.sh")) and (.screencapRawWithGzip | contains("fastgz"))' "$target.tmp")" != "true" ]]; then
        rm -f "$target.tmp"
        die "Could not patch the screencap commands in $source; its wording has changed."
    fi
    mv "$target.tmp" "$target"
    echo "Wrote: $target (from a config.json with SHA-256 $(sha256sum "$source" | cut -c1-16)...)"
}

case "$ACTION" in
    build) build ;;
    deploy) deploy ;;
    status) status ;;
    remove) remove ;;
    override) override "${2:-}" ;;
    *) die "Usage: $0 build | deploy SERIAL | status SERIAL | remove SERIAL | override MAA_DIR" ;;
esac
