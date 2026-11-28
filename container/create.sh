#!/usr/bin/env bash
set -euo pipefail

# Create and start one Redroid container from the image built by ../image/build.sh, wait until Android has booted
# and switch Bluetooth off. See ../README.en.md (README.md in Chinese) for what the host needs first.
#
# Usage: create.sh
#
# Settings, each an environment variable with a default:
#   REDROID_NAME       container name                              redroid13-houdini
#   REDROID_IMAGE      image to run                                redroid13-houdini:hpe14-patched
#   REDROID_DATA_DIR   host folder that becomes Android's /data    ~/redroid13-houdini
#   REDROID_ADB_PORT   host port for adb, bound to 127.0.0.1       5555
#   REDROID_WIDTH, REDROID_HEIGHT, REDROID_DPI, REDROID_FPS        1280, 720, 320, 60
#   REDROID_GPU_MODE   host (render on the host's GPU) or guest (software rendering)   host
#
# The container is created with --restart=no: after a reboot start it with `docker start <name>`, or install
# redroid.service.

NAME="${REDROID_NAME:-redroid13-houdini}"
IMAGE="${REDROID_IMAGE:-redroid13-houdini:hpe14-patched}"
DATA_DIR="${REDROID_DATA_DIR:-$HOME/redroid13-houdini}"
ADB_PORT="${REDROID_ADB_PORT:-5555}"
WIDTH="${REDROID_WIDTH:-1280}"
HEIGHT="${REDROID_HEIGHT:-720}"
DPI="${REDROID_DPI:-320}"
FPS="${REDROID_FPS:-60}"
GPU_MODE="${REDROID_GPU_MODE:-host}"

die() {
    echo "Error: $*" >&2
    exit 1
}

command -v docker >/dev/null 2>&1 || die "Required command not found: docker"
docker image inspect "$IMAGE" >/dev/null 2>&1 || die "Missing image: $IMAGE. Build it first with image/build.sh."
if docker container inspect "$NAME" >/dev/null 2>&1; then
    die "Container already exists: $NAME"
fi
# Android talks to itself through binder; without the devices the container starts and never finishes booting.
[[ -e /dev/binder || -e /dev/binderfs/binder ]] || die "No binder device on this host. Load the binder_linux module first (see README.en.md, 'What the host needs')."

mkdir -p "$DATA_DIR"

# - The first block is the screen.
# - The second block makes Android offer the ARM ABIs to apps and names houdini as the translator for them.
# - The build fingerprint is the one of a stock Android 13 device; some apps refuse an unknown one.
docker run --detach \
    --name "$NAME" \
    --restart=no \
    --privileged \
    --security-opt label=disable \
    --shm-size=64m \
    --mount "type=bind,src=$DATA_DIR,dst=/data" \
    --publish "127.0.0.1:${ADB_PORT}:5555" \
    "$IMAGE" \
    androidboot.redroid_width="$WIDTH" \
    androidboot.redroid_height="$HEIGHT" \
    androidboot.redroid_dpi="$DPI" \
    androidboot.redroid_fps="$FPS" \
    androidboot.redroid_virtual_wifi=1 \
    androidboot.redroid_gpu_mode="$GPU_MODE" \
    androidboot.use_memfd=1 \
    persist.sys.nativebridge=1 \
    ro.product.cpu.abilist=x86_64,arm64-v8a,x86,armeabi-v7a,armeabi \
    ro.product.cpu.abilist32=x86,armeabi-v7a,armeabi \
    ro.product.cpu.abilist64=x86_64,arm64-v8a \
    ro.dalvik.vm.isa.arm=x86 \
    ro.dalvik.vm.isa.arm64=x86_64 \
    ro.enable.native.bridge.exec=1 \
    ro.enable.native.bridge.exec64=1 \
    ro.dalvik.vm.native.bridge=libhoudini.so \
    ro.build.fingerprint=google/kiwi_x86_64/vsoc_kiwi_x86_64:13/SKR1.230306.001.A3/9888534:user/release-keys \
    >/dev/null

echo "Waiting for Android to boot ..."
timeout 180 bash -c 'until docker exec "$1" getprop sys.boot_completed 2>/dev/null | grep -qx 1; do sleep 2; done' _ "$NAME" ||
    die "$NAME did not finish booting within 3 minutes. Look at: docker logs $NAME, and docker exec $NAME logcat -d | tail"

# Nothing in a container uses Bluetooth, and its service otherwise keeps restarting.
docker exec "$NAME" cmd bluetooth_manager disable >/dev/null 2>&1 || true

echo "Started $NAME. adb: adb connect 127.0.0.1:$ADB_PORT"
