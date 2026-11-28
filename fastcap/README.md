# fastcap

**简体中文** | [English](README.en.md)

为 MAA 加速 Redroid 容器的截图。

MAA 每次截图都会在设备上运行 `screencap | gzip -1`。在 Redroid 容器里，数据到达 MAA 之前就要花掉约 100 ms 和 112 ms 的 CPU 时间。fastcap 去掉了四项开销，把它降到约 19 ms 和 27 ms 的 CPU 时间：

| 原版命令中的开销 | 大小 | fastcap 的做法 |
|---|---|---|
| `screencap` 的启动：262 个共享库 | 约 70 ms | 让一个 `screencap` 进程常驻，每个请求 fork 一份 |
| 帧以 720 次逐行写入的方式送出，而且要等进程退出后对端才知道帧已结束 | 约 15 ms | 把帧分成大块发送，并立即发出结束信号 |
| 为了读取截到的缓冲区而加载 gralloc mapper 和 35 MB 的 Mesa 驱动，退出时再卸载 | 约 7 ms，外加 17 ms 的 CPU 时间 | 常驻进程只加载一次；fork 出的副本在帧送达后立即退出 |
| 单线程的 `gzip -1` | 16-70 ms，画面越复杂越久 | 在取帧的同一个进程里用 ISA-L 双线程压缩：3-4 ms |

剩下的是：等待 SurfaceFlinger 截图约 6 ms，副本打开 GPU 设备并从宿主机 GPU 读回缓冲区约 5 ms，把帧交给客户端约 2.5 ms，以及压缩。

## 测量数据

1280x720，每次截图的耗时；宿主机为 6 核 Ryzen 5 5600G，容器运行在带 virtio GPU 的虚拟机中。

| 测量位置 | 原版 | fastcap |
|---|---|---|
| 设备上，压缩帧（MAA 请求的就是它） | 100-105 ms | 18-20 ms |
| 设备上，经 `capture.sh` 取得的原始帧 | 78-82 ms | 24-27 ms |
| 从宿主机经 adb，即 MAA 发送的命令 | 115-120 ms | 37-41 ms |

`./fastcap.sh status <serial>` 可以重复设备上的测量。

### 游戏运行时的 CPU 占用

根据容器自身的 CPU 统计测得，游戏停在开始界面，此时游戏本身约占 340 CPU-ms/秒（三分之一个核心）。CPU 一栏是一次截图在此基础上额外增加的量；每行 300 次截图。

| 完整的一次截图 | 耗时 | CPU |
|---|---|---|
| 原版 `screencap \| gzip -1` | 99 ms | 112 CPU-ms |
| `fastgz` | 18.5 ms | 26.5 CPU-ms |
| 回退路径 `capture.sh \| gzip -1` | 46 ms | 62 CPU-ms |
| 参考：不压缩的原始帧，`capture.sh` / 原版 | 26.5 / 83.5 ms | 32 / 84 CPU-ms |

### 压缩器

只测压缩，对象是一帧游戏画面（原始 3.7 MB），在宿主机上：

| 压缩器 | 耗时 | CPU | 输出 |
|---|---|---|---|
| zlib 级别 1，单线程（即 `gzip -1` 的做法） | 28.3 ms | 28.0 CPU-ms | 1,132,854 字节 |
| zlib 级别 1，四线程 | 10.7 ms | 30.5 CPU-ms | 1,134,820 字节 |
| libdeflate 级别 1，单线程 | 12.1 ms | 12.1 CPU-ms | 1,088,539 字节 |
| ISA-L 级别 2，单线程 | 5.9 ms | 5.9 CPU-ms | 1,143,368 字节 |
| ISA-L 级别 2，双线程（`fastgz` 的做法） | 3.2 ms | 6.2 CPU-ms | 1,144,820 字节 |
| ISA-L 级别 2，四线程 | 2.6 ms | 7.3 CPU-ms | 1,144,524 字节 |

ISA-L 级别 1 与级别 2 一样快，但输出大 3%；级别 3 的耗时超过两倍，体积却没有改善。libdeflate 没有办法让一个分块以能与下一块拼接的方式结束，所以只能单线程运行。`fastgz -t N` 可以覆盖默认的两个线程。

## 工作原理

- **`src/fastcap.c`** 编译为 `libfastcap.so`，预加载到一个常驻的 `screencap` 进程（服务端）中。它接管 `main()` 之前的最后一步：在那里一次性加载 gralloc mapper 和图形驱动，然后在一个 UNIX 套接字上等待，每个请求 fork 一个副本；副本以这个套接字为输出，运行未经修改的 `screencap` 代码。在副本中，这个库还替换了 `write()` 和 `close()`：发往客户端的各行被攒成 256 KB 的块；`screencap` 关闭输出时，连接的写方向被关闭，副本随即退出。字节内容与 `screencap` 的输出完全一致。
- **`src/fastgz.c`** 是 MAA 请求压缩帧时调用的客户端。它从套接字读取帧，用 ISA-L 分两块并行压缩，再拼成一个普通的 gzip 成员（与 `pigz -i` 的做法相同），因此 MAA 的解压不需要改动。除非拿到完整的帧，否则它什么都不输出，这样命令可以干净地回退。
- **`src/capture.sh`** 是获取原始帧的客户端，也是回退路径。如果服务端没有运行（例如容器重启之后），它用普通的 `screencap` 应答这一次请求，并为下一次请求启动服务端。
- 两个二进制文件都用宿主机的 `gcc` 构建。库链接到 Android libc 的两个空替身（`src/libc_stub.c`、`src/libdl_stub.c`）；`fastgz` 静态链接宿主机的 C 库和 ISA-L。不需要 Android 工具链。

## 目录结构

| 路径 | 内容 |
|---|---|
| `fastcap.sh` | 构建、部署、状态、移除，以及 MAA 覆盖文件 |
| `src/` | 上面提到的源码 |
| `~/.local/share/fastcap/` | 构建出的 `libfastcap.so` 和 `fastgz`；`isa-l-2.31.1/`，即 ISA-L 源码及其静态库。设置 `FASTCAP_HOME` 可以改用其他目录 |
| 设备上的 `/data/local/tmp/fastcap/` | `libfastcap.so`、`fastgz`、`capture.sh` 和套接字（目录权限 700） |

## 用法

```shell
./fastcap.sh build                    # 使用宿主机的 gcc；所需依赖见下文
./fastcap.sh deploy 127.0.0.1:5555    # 推送到容器，重启服务端，并对各条路径计时
./fastcap.sh status 127.0.0.1:5555
./fastcap.sh remove 127.0.0.1:5555
./fastcap.sh override <MAA 目录>      # 写入该 MAA 的 resource/config_custom.json
```

- `build` 需要 `gcc`、提供静态 C 库的 `libc6-dev`，以及构建 ISA-L 所需的 `nasm`、`make` 和 `git`。Ubuntu 只打包了 ISA-L 的动态库，所以首次构建会从 `github.com/intel/isa-l` 把 v2.31.1 克隆到构建目录，校验提交并构建静态库，需要几秒钟。之后的构建会复用它。
- 容器必须处于运行状态；脚本会让 adb 连接它。源文件有改动时，`deploy` 会先重新构建。
- 部署前请确认 MAA 没有正在这个容器上执行任务。替换文件期间的截图会回退到原版，但有问题的构建会把错误的帧交给 MAA。
- 文件保存在容器的数据目录里，容器重启后仍在。服务端不会保留；重启后的第一次截图走慢路径，并重新启动服务端。
- 服务端就是父进程为 init 的那个 `screencap` 进程。空闲时约占 38 MB。

## 让 MAA 调用它

只部署不会改变任何事：还需要告诉 MAA。无论在 Windows 还是 Linux 上，MaaCore 都会在 `resource/config.json` 之后紧接着加载 `resource/config_custom.json`。在 Linux 上由 `./fastcap.sh override <MAA 目录>` 写这个文件；在 Windows 上由 `../maa/Set-FastcapOverride.ps1` 完成。它是该目录下 `config.json` 的完整副本，只改了 `General` 连接预设（“通用模式”）的以下几个值：

- `screencapRawWithGzip`：`screencap | gzip -1` 变为

  ```
  /data/local/tmp/fastcap/fastgz 2>/dev/null || (sh /data/local/tmp/fastcap/capture.sh 2>/dev/null || screencap) | gzip -1
  ```

  如果 `fastgz` 不存在或服务端没有运行，就执行 `||` 之后的部分：`capture.sh` 加设备自带的 gzip，最后的退路是原版 `screencap`。因此没有 fastcap 的容器仍然可用，只比原版慢几毫秒。
- `screencapRawByNC`：`screencap | nc ...` 变为 `(sh /data/local/tmp/fastcap/capture.sh 2>/dev/null || screencap) | nc ...`。
- `ncAddress`（仅 `fastcap.sh override`）：对设备的 ARP 表排序，使 Docker 宿主机排在最前。这只影响运行在 Docker 宿主机本机上的 MAA 的 RawByNc 方式。

之后重启 MAA；`debug/asst.log` 中会出现 `Loading custom file for GeneralConfig`。

由于这个文件是完整副本，它只适用于 `config.json` 与生成它时完全相同的 MAA；每当 MAA 更新改动了 `config.json`，就必须重新生成。过期的文件会悄悄覆盖掉更新后的设置。

## 限制

- 不处理 `screencap -p`（MAA 较慢的 “Encode” 方式）；MAA 只有在两种原始方式都失败时才会用它。
- `fastgz` 只接受每像素 4 字节、前面带 12 或 16 字节头的帧，这正是这里 `screencap` 的输出格式。其他情况走回退路径。
- 这个库依赖于：bionic 在 `main()` 之前调用 `__libc_init`；`screencap` 用 `write()` 写出帧，并且在关闭输出之后不再做任何要紧的事；SELinux 允许从 `/data/local/tmp` 预加载（Redroid 中 SELinux 是关闭的）。它只支持 x86_64，并且只在本仓库的 Redroid 13 镜像上测试过。
- 服务端预先加载的库是按这个镜像命名的：gralloc mapper 2.1、`gralloc.gbm.so` 和 Mesa 的 virtio GPU 驱动。在没有这些库的镜像上，这一步什么都不做，每个副本自行加载所需的库，大约慢 7 ms。
- 每个 fork 出的副本仍然各自打开 GPU 设备。在服务端打开一次可以再省几毫秒，但会让所有副本共用一个 GPU 上下文，这一点没有尝试过。

## 检查

```shell
bash -n fastcap.sh
./fastcap.sh build
./fastcap.sh status 127.0.0.1:5555    # 对 1280x720，各项帧大小都应为 3686416
```

要在不影响正在使用的服务端的情况下试用改动过的库，可以把它推送到另一个目录，在独立的套接字上启动第二个服务端，然后让 `fastgz` 指向它：

```shell
setsid sh -c "FASTCAP_SOCKET=/data/local/tmp/fastcap-test/sock LD_PRELOAD=/data/local/tmp/fastcap-test/libfastcap.so exec screencap" </dev/null >/dev/null 2>&1 &
/data/local/tmp/fastcap/fastgz -v /data/local/tmp/fastcap-test/sock > /dev/null
```

这两个变量只能设置给 `screencap` 本身，如上所示，或者使用 `strace -E`。如果放在 `setsid` 或 `strace` 这类包装程序前面，库会被加载进包装程序，结果是包装程序自己变成了服务端。

`fastgz -f FILE` 压缩一个文件而不是向服务端请求，可以在宿主机上单独测试压缩器：输出必须通过 `gzip -t`，并且解压后与原文件逐字节相同。
