# Redroid 13 with patched houdini, fastcap and the MAA override

[简体中文](README.md) | **English**

## Purpose

Some problems I ran into while playing Arknights, and their solutions, written down to save others in the group time, effort and tokens.

Known problems:
1. Waydroid cannot (easily) run several instances.
2. libndk has a bug: the game freezes on entering any stage, and a stage without a boss is won outright. To keep Hypergryph from banning the account on the grounds of a bug, and to keep the game fun, libhoudini is used as the ARM translator on x86.
3. libhoudini has a time bomb: it stops working nine months after the file was released, whenever the container was created.
4. MAA's frame rate is low, only about 5 fps, which easily leads to wrong actions when replaying copied strategies.

Suggestion: let an AI read this README and do the work for you.

## Introduction

Everything needed to build, from nothing, one Redroid container (Android 13 in Docker, x86_64) that runs ARM64 Android games and is driven by [MAA](https://github.com/MaaAssistantArknights/MaaAssistantArknights):

1. **The image**: Redroid 13 plus Intel's houdini ARM translator, with the fix for houdini's built-in expiry date.
2. **The container**: created with the settings that select houdini.
3. **fastcap**: a screenshot accelerator inside the container. MAA's screenshot goes from about 100 ms to about 19 ms.
4. **The MAA side**: a script that makes MAA call fastcap, for Windows and for Linux.
5. **Optional**: a relay for an MAA that runs on another machine.

| Path | Contents |
|---|---|
| `image/build.sh` | Fetches the pinned parts, patches `libhoudini.so`, builds the image |
| `image/patch-timebomb.sh` | The expiry patch on its own |
| `image/Dockerfile`, `image/houdini.rc` | The image definition and the init script that registers houdini |
| `host/` | The two files that load the binder kernel module |
| `container/create.sh` | Creates and starts the container |
| `container/check.sh` | Checks that the running container translates ARM code |
| `container/redroid.service` | Optional user unit that starts the container after login |
| `fastcap/` | The screenshot accelerator: sources, build and deploy script, its own [`README.en.md`](fastcap/README.en.md) |
| `maa/Set-FastcapOverride.ps1` | Makes an MAA on Windows use fastcap |
| `relay/redroid-adb-lan@.service` | Optional adb relay to the LAN |

No houdini files are in this repository. They are proprietary to Intel; `image/build.sh` downloads them from the public mirror named below.

## What the host needs

- **x86_64 Linux with Docker**, and a user who may run `docker`. Developed on Ubuntu 26.04 with kernel 7.0 and Docker 29.
- **The binder kernel module.** Android talks to itself through binder; without it the container starts and never finishes booting. On Ubuntu the module is in `linux-modules-extra-$(uname -r)`.

  ```shell
  sudo cp host/modprobe.d-redroid-binder.conf /etc/modprobe.d/redroid-binder.conf
  sudo cp host/modules-load.d-redroid-binder.conf /etc/modules-load.d/redroid-binder.conf
  sudo modprobe binder_linux
  ```

  The first file makes the module create the three devices Android expects (`binder`, `hwbinder`, `vndbinder`); the second loads it at every boot.
- **A GPU that Mesa can use through `/dev/dri/renderD128`**, for the default `host` rendering. It was developed in a virtual machine with a virtio GPU. Without one, set `REDROID_GPU_MODE=guest` for software rendering.
- **Tools**: `git` for the image; `gcc`, `libc6-dev`, `nasm`, `make` and `adb` for fastcap; `python3` for `container/check.sh`; `jq` only for `fastcap.sh override`.

## 1. Build the image

```shell
./image/build.sh                     # builds redroid13-houdini:hpe14-patched
```

It takes about half a minute plus the downloads (75 MB of houdini; the 2.9 GB base image on the first build). Work files go to `~/.cache/redroid-houdini` and can be deleted afterwards.

The image is the base with one layer of 653 files copied into `/system`:

| Part | Source | Pinned to |
|---|---|---|
| Base: Redroid 13 | `ghcr.io/codysk/redroid:13_ndk` | image digest `sha256:cf9ea7e5…` |
| houdini 14.0.0 (the build shipped with Google Play Games for PC) | `supremegamers/vendor_intel_proprietary_houdini` | commit `9e77896350caccd228b36b2e1b4a994aa4bd48da` |
| Linker fix: `init.rc` with four added lines and the two patches they apply | `rote66/redroid_libhoudini_hack`, folder `13.0.0` | commit `a2194c5e294cbbfdfe87e51eb9eddb4c3621d8c3` |
| `houdini.rc`, which registers the translator from `/system` | `image/houdini.rc`, as written by `ayasa520/redroid-script` | this repository |
| The expiry patch | `image/patch-timebomb.sh` | SHA-256 of the file before and after |

The linker fix is needed on Redroid 12 and later: Android's linker only loads libraries from paths its generated configuration permits, and houdini's ARM libraries are not among them. The added `init.rc` lines patch that configuration at every boot.

### The time bomb

Every houdini build carries a date after which it stops translating: it compares the clock with a constant compiled into it (the library exports `ibt_get_expire_date`) and, once the date has passed, jumps to a crash. ARM apps then die at launch while everything else in Android keeps working. For this build the date is 2026-08-31 00:00 UTC.

The patch replaces that one conditional jump in the 64-bit library with no-ops:

| | |
|---|---|
| File | `lib64/libhoudini.so`, 9,323,480 bytes |
| Offset | `0xe6085` |
| Before | `0f 83 68 0d 00 00` (`jae`), file SHA-256 `b321439df5a64ff29a62bb168303e58f800e94113c399f52795c42793f7f5f1e` |
| After | `90 90 90 90 90 90`, file SHA-256 `847be255d03886974ff0cff09d09b7530301d24671ce0f80172ab3a0629d23b8` |

`patch-timebomb.sh` refuses any file that does not have the first hash, checks the six bytes before it writes, and checks the second hash afterwards. It can also be run on a library that is already installed somewhere.

- The patch is by Vvamp, published in [waydroid-helper issue 127](https://github.com/waydroid-helper/waydroid-helper/issues/127) and [Vvamp/Libhoudini-hpe-14-timebomb-patch](https://github.com/Vvamp/Libhoudini-hpe-14-timebomb-patch). The problem was tracked in [waydroid_script issue 285](https://github.com/casualsnek/waydroid_script/issues/285).
- Checked here on 2026-11-28, three months past the date: with the unpatched library the test program of `container/check.sh` crashes inside `libhoudini.so`; with the patched one it runs.
- The 32-bit `lib/libhoudini.so` is a different build (14.0.0_y) and is not patched. 32-bit ARM apps were not tried.
- The mirror has since published a newer houdini whose date is 2028-07-01 (commit `2f8f088671182e17e67321e098e8411a3972a628`, which `waydroid_script` now uses). It was not tried here; `patch-timebomb.sh` does not apply to it.

## 2. Create the container

```shell
./container/create.sh
./container/check.sh
adb connect 127.0.0.1:5555
```

`create.sh` runs the image privileged, with a host folder as Android's `/data`, adb published on `127.0.0.1` only, waits for Android to boot and switches Bluetooth off. Settings are environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `REDROID_NAME` | `redroid13-houdini` | Container name |
| `REDROID_IMAGE` | `redroid13-houdini:hpe14-patched` | Image to run |
| `REDROID_DATA_DIR` | `~/redroid13-houdini` | Host folder that becomes `/data`; everything installed lives here |
| `REDROID_ADB_PORT` | `5555` | Host port for adb |
| `REDROID_WIDTH`, `REDROID_HEIGHT`, `REDROID_DPI`, `REDROID_FPS` | `1280`, `720`, `320`, `60` | Screen; MAA wants 16:9 and at least 1280x720 |
| `REDROID_GPU_MODE` | `host` | `host` or `guest` (software rendering) |

The boot arguments that matter for ARM apps are `ro.dalvik.vm.native.bridge=libhoudini.so`, the `ro.product.cpu.abilist*` lists that offer the ARM ABIs to apps, and `ro.enable.native.bridge.exec*`. The base image also contains Google's `ndk_translation`; these arguments select houdini instead.

`check.sh` reads those settings back, checks that the library is the patched one and that the linker fix took effect, and runs an 808-byte ARM64 program through the translator. It prints `All checks passed.` or the line that failed.

The container is created with `--restart=no`. After a reboot start it with `docker start redroid13-houdini`, or install `container/redroid.service` as a user unit (instructions in the file). Install apps with `adb install`; an ARM64-only APK installs as on a phone.

## 3. Deploy fastcap

```shell
cd fastcap
./fastcap.sh deploy 127.0.0.1:5555
```

This builds two small binaries with the host's `gcc`, pushes them to `/data/local/tmp/fastcap/` in the container and times them against the stock screenshot. [`fastcap/README.en.md`](fastcap/README.en.md) explains how it works and has the measurements. The files survive a container restart; nothing else has to be repeated.

## 4. Make MAA use fastcap

Deploying alone changes nothing: MAA has to be told. MaaCore loads `resource/config_custom.json` right after its own `resource/config.json`, and the scripts below write that file. In MAA, the connection preset must be `General`, since that is the one the override changes. Restart MAA afterwards.

**MAA on Windows**

```powershell
.\Set-FastcapOverride.ps1 -MaaDir 'C:\Tools\MAA' -Action Apply
.\Set-FastcapOverride.ps1 -MaaDir 'C:\Tools\MAA'              # status
```

The override is a complete copy of `config.json`, so it goes stale when an MAA update changes that file. Run the script with `-Action Refresh` after every update, for example from a scheduled task; it rebuilds the file from the current `config.json`, and removes it if upstream has reworded the commands. `-Action Remove` turns fastcap off again.

**MAA on Linux** (maa-cli or anything else built on MaaCore)

```shell
./fastcap/fastcap.sh override /path/to/MAA
```

On a container without fastcap the changed commands fall back to plain `screencap`, so the override is safe to leave in place.

## 5. Optional: MAA on another machine

`create.sh` publishes adb on `127.0.0.1` only. `relay/redroid-adb-lan@.service` is a `socat` relay that listens on the host's LAN address and admits a single client; the two addresses to fill in and the install commands are at the top of the file.

Keep the `nodelay` options. adb sends a packet's header and its payload as two writes, and with Nagle's algorithm on, the relay holds the second until the first is acknowledged, which the other side delays by 40 ms. Measured from a Windows client, an empty adb call took 95 ms without the option and 44 ms with it (35 ms of that is `adb.exe` starting).

## What was checked

On 2026-11-28, against a container that has been running this setup:

- **Image**: the layer `build.sh` produces is identical, file for file (653 files), to the layer of the image that container runs on. Only the file modes differ: `build.sh` sets the usual 644 and 755.
- **Container settings**: the arguments and Docker options in `create.sh` are the same set as that container's, compared with `docker inspect`. The script itself was not run to create a container.
- **Translation**: `check.sh` passes on that container, and its ARM64 test crashes with the unpatched library.
- **fastcap**: the copy here builds binaries identical to the deployed ones. With those, 560 screenshots in a row and in parallel all arrived complete, and frames were byte-identical to stock on a still screen.
- **Windows script**: its `Status` action, run against existing MAA folders, reports the overrides there as current, so it generates the same file.

## Sources

- [remote-android/redroid-doc](https://github.com/remote-android/redroid-doc): Redroid itself, and what its boot arguments mean.
- [ayasa520/redroid-script](https://github.com/ayasa520/redroid-script): the way of adding houdini to a Redroid image that this follows.
- [casualsnek/waydroid_script](https://github.com/casualsnek/waydroid_script): where the houdini version and its expiry were tracked.
- [supremegamers/vendor_intel_proprietary_houdini](https://github.com/supremegamers/vendor_intel_proprietary_houdini), [rote66/redroid_libhoudini_hack](https://github.com/rote66/redroid_libhoudini_hack): the downloaded parts.
- [intel/isa-l](https://github.com/intel/isa-l): the compressor in fastcap, built from source by `fastcap.sh`.

## License

MIT, see `LICENSE`. It covers the files in this repository.

- `image/houdini.rc` is taken unchanged from `ayasa520/redroid-script`, which is also MIT; its notice is in `image/LICENSE.redroid-script`.
- houdini and the other files that `image/build.sh` downloads are not part of this repository and are not covered by its license. houdini is proprietary to Intel.
