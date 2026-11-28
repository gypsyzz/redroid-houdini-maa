# Redroid 13：带补丁的 houdini、fastcap 与 MAA 覆盖配置

**简体中文** | [English](README.en.md)

## 目的

目前在玩粥时碰到的一些问题，和解决方案，以省其他群友的时间精力和token。

已知问题：
1. Waydroid无法（轻易）多开
2. libndnk 有bug,进入任何关卡会卡死，并在无boss关直接胜利。防止YJ官方以bug为理由封禁帐号，且恢复游戏的乐趣，选择libhoudini为x86转arm的转译器。
3. libhoudini有time bomb，在文件发布的9个月后停止运行，与容器创建时间无关。
4. MAA的帧率偏低，只有5fps左右，导致在抄作业时容易误操作。

建议让AI阅读本README，并代理操作（

## 简介

从零构建一个 Redroid 容器（Docker 中的 Android 13，x86_64）所需的全部内容。这个容器可以运行 ARM64 安卓游戏，并由 [MAA](https://github.com/MaaAssistantArknights/MaaAssistantArknights) 控制：

1. **镜像**：Redroid 13 加上 Intel 的 houdini ARM 转译器，并修复了 houdini 内置的到期日期。
2. **容器**：用选中 houdini 的参数创建。
3. **fastcap**：容器内的截图加速器。MAA 的一次截图从约 100 ms 降到约 19 ms。
4. **MAA 一侧**：让 MAA 调用 fastcap 的脚本，Windows 和 Linux 各一个。
5. **可选**：供运行在另一台机器上的 MAA 使用的中继。

| 路径 | 内容 |
|---|---|
| `image/build.sh` | 获取固定版本的各个部分，给 `libhoudini.so` 打补丁，构建镜像 |
| `image/patch-timebomb.sh` | 单独的到期补丁 |
| `image/Dockerfile`、`image/houdini.rc` | 镜像定义，以及注册 houdini 的 init 脚本 |
| `host/` | 加载 binder 内核模块的两个文件 |
| `container/create.sh` | 创建并启动容器 |
| `container/check.sh` | 检查运行中的容器能否转译 ARM 代码 |
| `container/redroid.service` | 可选的用户级 systemd 单元，登录后启动容器 |
| `fastcap/` | 截图加速器：源码、构建与部署脚本，以及它自己的 [`README.md`](fastcap/README.md) |
| `maa/Set-FastcapOverride.ps1` | 让 Windows 上的 MAA 使用 fastcap |
| `relay/redroid-adb-lan@.service` | 可选的局域网 adb 中继 |

本仓库不包含任何 houdini 文件。它们是 Intel 的专有软件；`image/build.sh` 会从下文列出的公开仓库下载。

## 宿主机要求

- **装有 Docker 的 x86_64 Linux**，以及有权运行 `docker` 的用户。开发环境为 Ubuntu 26.04、内核 7.0、Docker 29。
- **binder 内核模块。** Android 内部通过 binder 通信；没有它，容器能启动，但永远无法完成开机。在 Ubuntu 上，该模块位于 `linux-modules-extra-$(uname -r)`。

  ```shell
  sudo cp host/modprobe.d-redroid-binder.conf /etc/modprobe.d/redroid-binder.conf
  sudo cp host/modules-load.d-redroid-binder.conf /etc/modules-load.d/redroid-binder.conf
  sudo modprobe binder_linux
  ```

  第一个文件让模块创建 Android 需要的三个设备（`binder`、`hwbinder`、`vndbinder`）；第二个文件让它在每次开机时加载。
- **Mesa 能通过 `/dev/dri/renderD128` 使用的 GPU**，用于默认的 `host` 渲染。开发时用的是带 virtio GPU 的虚拟机。没有 GPU 时，设置 `REDROID_GPU_MODE=guest` 改用软件渲染。
- **工具**：构建镜像需要 `git`；fastcap 需要 `gcc`、`libc6-dev`、`nasm`、`make` 和 `adb`；`container/check.sh` 需要 `python3`；`jq` 只有 `fastcap.sh override` 用到。

## 1. 构建镜像

```shell
./image/build.sh                     # 构建 redroid13-houdini:hpe14-patched
```

耗时约半分钟，另加下载时间（houdini 75 MB；首次构建还要下载 2.9 GB 的基础镜像）。工作文件放在 `~/.cache/redroid-houdini`，构建完成后可以删除。

镜像由基础镜像加一层组成，这一层向 `/system` 复制了 653 个文件：

| 部分 | 来源 | 固定到 |
|---|---|---|
| 基础：Redroid 13 | `ghcr.io/codysk/redroid:13_ndk` | 镜像摘要 `sha256:cf9ea7e5…` |
| houdini 14.0.0（随 Google Play Games 电脑版发布的构建） | `supremegamers/vendor_intel_proprietary_houdini` | 提交 `9e77896350caccd228b36b2e1b4a994aa4bd48da` |
| 链接器修复：多了四行的 `init.rc`，以及这四行所应用的两个补丁 | `rote66/redroid_libhoudini_hack` 的 `13.0.0` 目录 | 提交 `a2194c5e294cbbfdfe87e51eb9eddb4c3621d8c3` |
| `houdini.rc`，从 `/system` 注册转译器 | `image/houdini.rc`，内容与 `ayasa520/redroid-script` 生成的相同 | 本仓库 |
| 到期补丁 | `image/patch-timebomb.sh` | 文件打补丁前后的 SHA-256 |

Redroid 12 及以上版本需要链接器修复：Android 的链接器只从它生成的配置所允许的路径加载库，而 houdini 的 ARM 库不在其中。`init.rc` 里新增的几行会在每次开机时修补这份配置。

### 时间炸弹

每个 houdini 构建都带有一个日期，过了这个日期就停止转译：它把系统时间与编译进库里的常量比较（库导出了 `ibt_get_expire_date`），日期一过就跳转到崩溃。此后 ARM 应用一启动就退出，而 Android 的其他部分照常工作。这个构建的日期是 2026-08-31 00:00 UTC。

补丁把 64 位库中的这一条条件跳转替换成空操作：

| | |
|---|---|
| 文件 | `lib64/libhoudini.so`，9,323,480 字节 |
| 偏移 | `0xe6085` |
| 修改前 | `0f 83 68 0d 00 00`（`jae`），文件 SHA-256 `b321439df5a64ff29a62bb168303e58f800e94113c399f52795c42793f7f5f1e` |
| 修改后 | `90 90 90 90 90 90`，文件 SHA-256 `847be255d03886974ff0cff09d09b7530301d24671ce0f80172ab3a0629d23b8` |

`patch-timebomb.sh` 会拒绝哈希与第一个值不符的文件，写入前检查这六个字节，写入后检查第二个哈希。它也可以用在已经安装在别处的库上。

- 补丁由 Vvamp 制作，发布于 [waydroid-helper issue 127](https://github.com/waydroid-helper/waydroid-helper/issues/127) 和 [Vvamp/Libhoudini-hpe-14-timebomb-patch](https://github.com/Vvamp/Libhoudini-hpe-14-timebomb-patch)。这个问题的讨论见 [waydroid_script issue 285](https://github.com/casualsnek/waydroid_script/issues/285)。
- 2026-11-28（到期三个月后）在这里验证过：使用未打补丁的库时，`container/check.sh` 的测试程序在 `libhoudini.so` 内崩溃；使用打过补丁的库则正常运行。
- 32 位的 `lib/libhoudini.so` 是另一个构建（14.0.0_y），没有打补丁。没有测试过 32 位 ARM 应用。
- 上游仓库后来发布了更新的 houdini，到期日为 2028-07-01（提交 `2f8f088671182e17e67321e098e8411a3972a628`，`waydroid_script` 现在用的就是它）。这里没有试过；`patch-timebomb.sh` 不适用于它。

## 2. 创建容器

```shell
./container/create.sh
./container/check.sh
adb connect 127.0.0.1:5555
```

`create.sh` 以特权模式运行镜像，把宿主机的一个目录作为 Android 的 `/data`，adb 只发布在 `127.0.0.1` 上，等待 Android 开机完成后关闭蓝牙。各项设置通过环境变量给出：

| 变量 | 默认值 | 含义 |
|---|---|---|
| `REDROID_NAME` | `redroid13-houdini` | 容器名 |
| `REDROID_IMAGE` | `redroid13-houdini:hpe14-patched` | 要运行的镜像 |
| `REDROID_DATA_DIR` | `~/redroid13-houdini` | 作为 `/data` 的宿主机目录；安装的所有内容都在这里 |
| `REDROID_ADB_PORT` | `5555` | adb 的宿主机端口 |
| `REDROID_WIDTH`、`REDROID_HEIGHT`、`REDROID_DPI`、`REDROID_FPS` | `1280`、`720`、`320`、`60` | 屏幕；MAA 要求 16:9 且不低于 1280x720 |
| `REDROID_GPU_MODE` | `host` | `host` 或 `guest`（软件渲染） |

对 ARM 应用起作用的启动参数是 `ro.dalvik.vm.native.bridge=libhoudini.so`、向应用提供 ARM ABI 的 `ro.product.cpu.abilist*` 列表，以及 `ro.enable.native.bridge.exec*`。基础镜像里还带有 Google 的 `ndk_translation`；这些参数选用的是 houdini。

`check.sh` 读回这些设置，检查库是否为打过补丁的版本、链接器修复是否生效，并通过转译器运行一个 808 字节的 ARM64 程序。它会输出 `All checks passed.`，或者输出没有通过的那一行。

容器以 `--restart=no` 创建。宿主机重启后用 `docker start redroid13-houdini` 启动它，或者把 `container/redroid.service` 安装为用户级单元（说明在文件内）。应用用 `adb install` 安装；只含 ARM64 的 APK 可以像在手机上一样安装。

## 3. 部署 fastcap

```shell
cd fastcap
./fastcap.sh deploy 127.0.0.1:5555
```

它用宿主机的 `gcc` 编译两个小的二进制文件，推送到容器内的 `/data/local/tmp/fastcap/`，并与原版截图对比计时。工作原理和测量数据见 [`fastcap/README.md`](fastcap/README.md)。这些文件在容器重启后仍然保留，不需要重复其他步骤。

## 4. 让 MAA 使用 fastcap

只部署不会改变任何事：还需要告诉 MAA。MaaCore 在加载自己的 `resource/config.json` 之后，会紧接着加载 `resource/config_custom.json`，下面的脚本写的就是这个文件。在 MAA 中，连接配置必须是“通用模式”（`General`），因为覆盖文件改的就是这个预设。之后重启 MAA。

**Windows 上的 MAA**

```powershell
.\Set-FastcapOverride.ps1 -MaaDir 'C:\Tools\MAA' -Action Apply
.\Set-FastcapOverride.ps1 -MaaDir 'C:\Tools\MAA'              # 查看状态
```

覆盖文件是 `config.json` 的完整副本，所以 MAA 更新改动了这个文件之后，它就过期了。每次更新后用 `-Action Refresh` 运行脚本，例如放进计划任务；它会根据当前的 `config.json` 重新生成文件，如果上游改了这些命令的写法，则会把它删除。`-Action Remove` 用来关闭 fastcap。

**Linux 上的 MAA**（maa-cli 或其他基于 MaaCore 的程序）

```shell
./fastcap/fastcap.sh override /path/to/MAA
```

在没有 fastcap 的容器上，修改后的命令会回退到原版 `screencap`，所以覆盖文件可以放心保留。

## 5. 可选：MAA 运行在另一台机器上

`create.sh` 只把 adb 发布在 `127.0.0.1` 上。`relay/redroid-adb-lan@.service` 是一个 `socat` 中继，监听宿主机的局域网地址，只允许一个客户端连接；需要填写的两个地址和安装命令在文件开头。

请保留 `nodelay` 选项。adb 把一个数据包的包头和负载分两次写出；开启 Nagle 算法时，中继会扣住第二次写入，直到第一次被确认，而对端会把确认延迟 40 ms。从 Windows 客户端测量，一次空的 adb 调用在没有这个选项时耗时 95 ms，有这个选项时 44 ms（其中 35 ms 是 `adb.exe` 自身的启动时间）。

## 已验证的内容

2026-11-28，对照一个一直以这套配置运行的容器：

- **镜像**：`build.sh` 生成的层与该容器所用镜像的层逐个文件相同（653 个文件）。只有文件权限不同：`build.sh` 设为常规的 644 和 755。
- **容器设置**：`create.sh` 中的参数和 Docker 选项与该容器的完全一致，用 `docker inspect` 比较过。脚本本身没有实际运行过来创建容器。
- **转译**：`check.sh` 在该容器上通过；换成未打补丁的库，它的 ARM64 测试会崩溃。
- **fastcap**：这里的副本编译出的二进制文件与已部署的完全相同。使用它们时，连续和并行的 560 次截图全部完整到达，静止画面下的帧与原版逐字节相同。
- **Windows 脚本**：对已有的 MAA 目录运行它的 `Status` 动作，报告那里的覆盖文件是最新的，说明它生成的是同样的文件。

## 来源

- [remote-android/redroid-doc](https://github.com/remote-android/redroid-doc)：Redroid 本身，以及它的启动参数的含义。
- [ayasa520/redroid-script](https://github.com/ayasa520/redroid-script)：本仓库沿用的、向 Redroid 镜像加入 houdini 的方法。
- [casualsnek/waydroid_script](https://github.com/casualsnek/waydroid_script)：houdini 版本及其到期问题的跟踪之处。
- [supremegamers/vendor_intel_proprietary_houdini](https://github.com/supremegamers/vendor_intel_proprietary_houdini)、[rote66/redroid_libhoudini_hack](https://github.com/rote66/redroid_libhoudini_hack)：构建时下载的部分。
- [intel/isa-l](https://github.com/intel/isa-l)：fastcap 使用的压缩库，由 `fastcap.sh` 从源码构建。

## 许可证

MIT，见 `LICENSE`。它适用于本仓库中的文件。

- `image/houdini.rc` 原样取自 `ayasa520/redroid-script`，同为 MIT；它的声明见 `image/LICENSE.redroid-script`。
- houdini 以及 `image/build.sh` 下载的其他文件不属于本仓库，也不受本仓库许可证的约束。houdini 是 Intel 的专有软件。
