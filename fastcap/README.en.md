# fastcap

[简体中文](README.md) | **English**

Faster screenshots from a Redroid container, for MAA.

MAA runs `screencap | gzip -1` on the device for every screenshot. In a Redroid container that takes about 100 ms and 112 ms of CPU before anything reaches MAA. fastcap brings it to about 19 ms and 27 ms of CPU by removing four costs:

| Cost in the stock command | Size | What fastcap does |
|---|---|---|
| `screencap` starting up: 262 shared libraries | about 70 ms | Keeps one `screencap` process warm and forks it per request |
| The frame leaving as 720 one-row writes, and its end only showing when the process has exited | about 15 ms | Sends the frame in large pieces and signals the end at once |
| Loading the gralloc mapper and the 35 MB Mesa driver to read the captured buffer, and unloading them again at exit | about 7 ms, and 17 ms of CPU | The warm process loads them once; a forked copy exits the moment its frame is delivered |
| `gzip -1` on one thread | 16-70 ms, more the busier the screen | Compresses with ISA-L on two threads, in the process that fetched the frame: 3-4 ms |

What is left: about 6 ms waiting for SurfaceFlinger to capture, about 5 ms for the copy to open the GPU device and read the buffer back from the host GPU, about 2.5 ms to hand the frame to the client, and the compression.

## Measurements

1280x720, times per screenshot, on a 6-core Ryzen 5 5600G host running the container in a virtual machine with a virtio GPU.

| Where it is measured | Stock | fastcap |
|---|---|---|
| On the device, compressed frame, which is what MAA asks for | 100-105 ms | 18-20 ms |
| On the device, raw frame through `capture.sh` | 78-82 ms | 24-27 ms |
| From the host through adb, the command MAA sends | 115-120 ms | 37-41 ms |

`./fastcap.sh status <serial>` repeats the device figures.

### CPU use with a game running

Measured from the container's own CPU accounting with a game on its start screen, which by itself used about 340 CPU-ms per second (a third of one core). CPU figures are what a screenshot adds on top of that; 300 screenshots per row.

| Whole screenshot | Time | CPU |
|---|---|---|
| Stock `screencap \| gzip -1` | 99 ms | 112 CPU-ms |
| `fastgz` | 18.5 ms | 26.5 CPU-ms |
| The fallback, `capture.sh \| gzip -1` | 46 ms | 62 CPU-ms |
| For reference, raw frame without compression: `capture.sh` / stock | 26.5 / 83.5 ms | 32 / 84 CPU-ms |

### The compressor

Compression alone, on one game frame (3.7 MB raw), on the host:

| Compressor | Time | CPU | Output |
|---|---|---|---|
| zlib level 1, one thread (what `gzip -1` does) | 28.3 ms | 28.0 CPU-ms | 1,132,854 bytes |
| zlib level 1, four threads | 10.7 ms | 30.5 CPU-ms | 1,134,820 bytes |
| libdeflate level 1, one thread | 12.1 ms | 12.1 CPU-ms | 1,088,539 bytes |
| ISA-L level 2, one thread | 5.9 ms | 5.9 CPU-ms | 1,143,368 bytes |
| ISA-L level 2, two threads (what `fastgz` does) | 3.2 ms | 6.2 CPU-ms | 1,144,820 bytes |
| ISA-L level 2, four threads | 2.6 ms | 7.3 CPU-ms | 1,144,524 bytes |

ISA-L level 1 was as fast as level 2 and 3% larger; level 3 took more than twice the time for no gain. libdeflate has no way to end a piece so that the next can be joined to it, so it could only run on one thread. `fastgz -t N` overrides the two threads.

## How it works

- **`src/fastcap.c`** becomes `libfastcap.so`, preloaded into one long-lived `screencap` process, the server. It takes over the last step before `main()`. There it loads the gralloc mapper and the graphics driver once, then waits on a UNIX socket and forks a copy per request, which runs the unmodified `screencap` code with the socket as its output. In that copy the library also stands in for `write()` and `close()`: rows headed for the client are gathered into 256 KB pieces, and when `screencap` closes its output the connection is shut down for writing and the copy exits. The bytes are exactly what `screencap` prints.
- **`src/fastgz.c`** is the client MAA calls for a compressed frame. It reads the frame from the socket, deflates it in two pieces in parallel with ISA-L and joins them into one ordinary gzip member, the way `pigz -i` does, so MAA's inflater needs no change. It prints nothing unless it has a complete frame, so the command can fall back cleanly.
- **`src/capture.sh`** is the client for a raw frame, and the fallback. If the server is not running, for example after the container restarted, it answers that one request with a normal `screencap` and starts the server for the next.
- Both binaries are built with the host's `gcc`. The library is linked against two empty stand-ins for Android's libc (`src/libc_stub.c`, `src/libdl_stub.c`); `fastgz` is linked statically against the host's C library and ISA-L. No Android toolchain is needed.

## Layout

| Path | Contents |
|---|---|
| `fastcap.sh` | Build, deploy, status, remove, and the MAA override |
| `src/` | The sources above |
| `~/.local/share/fastcap/` | Built `libfastcap.so` and `fastgz`; `isa-l-2.31.1/`, the ISA-L source and its static library. Set `FASTCAP_HOME` to use another folder |
| `/data/local/tmp/fastcap/` on a device | `libfastcap.so`, `fastgz`, `capture.sh` and the socket (folder mode 700) |

## Use

```shell
./fastcap.sh build                    # host gcc; see below for what it needs
./fastcap.sh deploy 127.0.0.1:5555    # push to a container, restart the server, time the paths
./fastcap.sh status 127.0.0.1:5555
./fastcap.sh remove 127.0.0.1:5555
./fastcap.sh override <MAA folder>    # write that MAA's resource/config_custom.json
```

- `build` needs `gcc`, `libc6-dev` for the static C library, and for ISA-L `nasm`, `make` and `git`. Ubuntu packages only ISA-L's shared library, so the first build clones v2.31.1 from `github.com/intel/isa-l` into the build folder, checks the commit and builds the static library, which takes a few seconds. Later builds reuse it.
- The container has to be running; the script connects adb to it. `deploy` rebuilds first when a source file has changed.
- Check that MAA is not in a run on that container before deploying. A screenshot taken during the swap falls back to stock, but a faulty build would hand MAA bad frames.
- The files live in the container's data, so they survive a container restart. The server does not; the first screenshot afterwards goes the slow way and starts it again.
- The server is the `screencap` process whose parent is init. It idles at about 38 MB.

## Making MAA call it

Deploying alone changes nothing: MAA has to be told. MaaCore loads `resource/config_custom.json` right after `resource/config.json`, on Windows and Linux alike. `./fastcap.sh override <MAA folder>` writes that file on Linux; `../maa/Set-FastcapOverride.ps1` does it on Windows. It is a complete copy of that folder's `config.json` with these values of the `General` connection preset changed:

- `screencapRawWithGzip`: `screencap | gzip -1` becomes

  ```
  /data/local/tmp/fastcap/fastgz 2>/dev/null || (sh /data/local/tmp/fastcap/capture.sh 2>/dev/null || screencap) | gzip -1
  ```

  If `fastgz` is missing or the server is down, the part after `||` runs: `capture.sh` with the device's gzip, and plain `screencap` as the last resort. A container without fastcap therefore still works, a few ms slower than stock.
- `screencapRawByNC`: `screencap | nc ...` becomes `(sh /data/local/tmp/fastcap/capture.sh 2>/dev/null || screencap) | nc ...`.
- `ncAddress` (`fastcap.sh override` only): the device's ARP table is sorted, which puts the Docker host first. This only matters for the RawByNc method of an MAA running on the Docker host itself.

Restart MAA afterwards; `debug/asst.log` then shows `Loading custom file for GeneralConfig`.

Because the file is a complete copy, it only fits an MAA whose `config.json` is identical to the one it was generated from, and it has to be regenerated whenever an MAA update changes `config.json`. A stale file would silently override newer settings.

## Limits

- `screencap -p` (MAA's slow "Encode" method) is not served; MAA only uses it when the two raw methods fail.
- `fastgz` only accepts a frame of 4 bytes per pixel behind a 12 or 16 byte header, which is what `screencap` prints here. Anything else goes through the fallback.
- The library relies on bionic calling `__libc_init` before `main()`, on `screencap` writing its frame with `write()` and doing nothing that matters after closing its output, and on SELinux allowing a preload from `/data/local/tmp` (it is disabled in Redroid). It is x86_64 only and was tested on the Redroid 13 image of this repository only.
- The libraries the server loads ahead are named for that image: gralloc mapper 2.1, `gralloc.gbm.so` and Mesa's virtio GPU driver. On an image without them that step does nothing and each copy loads what it needs itself, about 7 ms slower.
- Each forked copy still opens the GPU device itself. Opening it once in the server would save a few more ms but would make all copies share one GPU context, which was not tried.

## Checks

```shell
bash -n fastcap.sh
./fastcap.sh build
./fastcap.sh status 127.0.0.1:5555    # frame sizes must all read 3686416 for 1280x720
```

To try a changed library without touching the live server, push it to another folder and start a second server on its own socket, then point `fastgz` at it:

```shell
setsid sh -c "FASTCAP_SOCKET=/data/local/tmp/fastcap-test/sock LD_PRELOAD=/data/local/tmp/fastcap-test/libfastcap.so exec screencap" </dev/null >/dev/null 2>&1 &
/data/local/tmp/fastcap/fastgz -v /data/local/tmp/fastcap-test/sock > /dev/null
```

Set the two variables only for `screencap` itself, as above or with `strace -E`. In front of a wrapper such as `setsid` or `strace` the library is loaded into the wrapper, which then becomes the server.

`fastgz -f FILE` compresses a file instead of asking the server, which tests the compressor alone on the host: the output must pass `gzip -t` and inflate to the same bytes.
