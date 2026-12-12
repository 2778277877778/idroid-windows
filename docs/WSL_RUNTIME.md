# WSL2 arm64 运行层（`runtime/wsl`）

- 依据：`docs/PORTING_AUDIT.md`（commit `45d4d35`）、`docs/WINDOWS_ARCHITECTURE.md` §2/§4.2、`src/` 中的 `Dockerfile`、`docker/entrypoint.sh`、`kernel/signals.cpp`。
- 目标：在 ARM64 Windows 上把 iDroid 官方的 `linux/arm64` 镜像变成可 `wsl --import` 的 rootfs，并在其中准备固件、启动 `ikernel`。
- 非目标：在 x64 Windows 上假装能跑（见 §1）；把 WSL 当成 QEMU 的替代品（见 `docs/WINDOWS_ARCHITECTURE.md` §2）；在没有固件与 ARM64 硬件的情况下声称“启动成功”。

状态图例沿用 `PORTING_AUDIT.md`：**已实测** = 本机真实执行并留下输出；**已测（逻辑）** = 用桩/错误路径真实执行过，但真正的系统调用没在本机发生；**未验证** = 缺硬件/系统组件，没有执行过。

| 组件 | 状态 | 证据 |
| --- | --- | --- |
| `extract-oci.py` 拉取 + 校验 + 应用层 + 出 tar | **已实测** | §8.2：9 层 digest 全部校验、`usr/local/bin/ikernel` 为 AArch64 ELF、tar 回读验证 |
| `extract-oci.py --selftest`（whiteout/opaque/符号链接/硬链接/模式/路径穿越） | **已实测** | §8.3，25 项全过 |
| `setup.ps1` 架构拒绝、WSL 缺失、干跑、发行版已存在、tar 缺失 | **已测（逻辑）** | §8.7，退出码 2/4/0/7/5 |
| `setup.ps1` 真正执行 `wsl --import` | **未验证** | 本机没有 WSL，也不是 ARM64 |
| `run.sh` 参数/架构/错误路径 | **已测（逻辑）** | §8.6，退出码 0/2/3 |
| `run.sh` 在 arm64 上准备固件并 `exec ikernel` | **未验证** | 无 ARM64 硬件、无 WSL、无 11 GB 固件 |
| `probe.sh` 在非 arm64 上干净失败 | **已实测** | §8.5，退出码 1，2 项硬失败 |
| `probe.sh` 在 arm64 WSL2 内核上的判定 | **未验证** | 本机 `wsl --status` 退出码 50（未安装） |
| 端到端：iOS 到 SpringBoard | **未验证** | 不在本机可达范围 |

## 1. 为什么 x64 上这个运行层直接用不了

`ikernel` 是静态 arm64 **Linux** 程序，依赖真实 Linux 内核语义：`seccomp`/`SIGSYS`、`fork`、固定地址 `mmap`、`memfd` 共享 arena、共享 `futex`、`prctl(PR_PAC_SET_ENABLED_KEYS)`、`/proc`（`PORTING_AUDIT.md` §1、§3.2）。

- ARM64 Windows 上的 WSL2 运行 **arm64 Linux 内核 + arm64 userland**，这是零指令翻译的原生路径（`WINDOWS_ARCHITECTURE.md` 方案 E1）。
- x64 Windows 上的 WSL2 是 **x86_64** 内核 + x86_64 userland，`ikernel` 与 rootfs 都是 arm64 ELF，无法执行。
- 用 binfmt/qemu-user 兜不是办法：guest 的 `svc` 在到达宿主内核前已被 QEMU 解码，seccomp 看到的 `instruction_pointer` 是 QEMU 自己的 PC；`fork`/`prctl`/`/proc` 语义也全部错位（`PORTING_AUDIT.md` §1.6）。

因此：**x64 Windows 的运行时是 QEMU 全系统模拟（`runtime/qemu`，方案 E2），不是本目录。** `setup.ps1` 在 x64 上以退出码 2 明确说明这一点，不修改系统。

## 2. 前置条件

以下都是硬前提，`probe.sh` 会在运行层内逐条核对（判定规则见 §4.5）。

| 项 | 要求 | 检查位置 |
| --- | --- | --- |
| Windows 架构 | **ARM64**（Windows 11 ARM64，或 ARM64 虚拟机） | `setup.ps1` 宿主检查 |
| Windows 版本 | Windows 11 22000+（`wsl.exe --import --version 2`、`wsl --version`） | `setup.ps1` |
| WSL2 | 已安装的 Store 版 WSL（`wsl --version` 有输出） | `setup.ps1` |
| 内核 | Linux ≥ 5.13，或带 PAC prctl 回填的 5.10；且 PAuth CPU 上 `prctl(PR_PAC_SET_ENABLED_KEYS)` 可用 | `probe.sh` + `run.sh` 警告 |
| CPU | aarch64 + **LSE 原子指令**（`KNOWN-ISSUES.md:64`：不做软件模拟） | `probe.sh`（`/proc/cpuinfo` 的 `atomics`/`lse`） |
| seccomp | 能安装 filter 且 `SECCOMP_RET_TRAP`/`SIGSYS` 可达（`kernel/signals.cpp:697-711` 失败即 fatal） | `probe.sh` |
| 内存 | ≥ 8 GiB（`PORTING_AUDIT.md` §6） | `probe.sh` / `setup.ps1` 警告 |
| 磁盘 | ≥ 50 GB 空闲（固件 ~11 GB + 解包 root ~28 GB + VHDX） | `probe.sh` / `setup.ps1` |
| 网络 | 能访问 `ghcr.io`；若需代理，`HTTPS_PROXY` 会被 Python 的 urllib 自动采用 | §4.1 |
| Python | 3.8+（只依赖标准库；本机用 3.14.10） | §4.1 |
| 权限 | **不需要**管理员：只有装 WSL 需要；导入与运行都在用户目录里 | `setup.ps1` |
| Developer Mode | **不需要**：WSL 消费的是 tar，不是 NTFS 上的目录。只有在 Windows 上直接查看 rootfs 里的符号链接时才需要（§4.1） | `extract-oci.py` 自检 |

`/data`（固件、root、VHDX 里的内容）放在 WSL 发行版自己的 ext4 里，**不要**放在 `/mnt/c`：大小写敏感、符号链接和权限语义都要靠 ext4（`WINDOWS_ARCHITECTURE.md` §6）。

## 3. 文件与职责

| 文件 | 作用 | 退出码 |
| --- | --- | --- |
| `runtime/wsl/extract-oci.py` | 匿名拉取 `ghcr.io/tiann/idroid:latest` 的 `linux/arm64` 镜像，逐层校验 SHA-256，应用 OCI 层（whiteout/opaque/符号链接/硬链接/模式），生成 rootfs 目录与 `wsl --import` 用的 tar | 0 成功；2 用法；3 网络/registry；4 完整性；5 应用层；6 不支持；7 符号链接权限；8 自检失败 |
| `runtime/wsl/setup.ps1` | 检查宿主架构、`wsl.exe`、WSL 版本、发行版重名、rootfs tar；`wsl --import <名字> <目录> <tar> --version 2` 并把 `run.sh`/`probe.sh` 装到 `/opt/idroid/` | 0 成功/干跑通过；1 意外；2 架构不对；3 无 `wsl.exe`；4 WSL 不可用；5 tar/路径/空间问题；6 导入或校验失败；7 发行版已存在；8 干跑时有前置失败 |
| `runtime/wsl/run.sh` | 运行层入口（相当于 `docker/entrypoint.sh`）：校验 aarch64、`/proc`/`/dev`/`/sys`、seccomp 状况、`ikernel`/`fwprep`、rootfs 标记；缺 root 时跑 `fwprep install`；最后 `exec ikernel --root … --panel-port … --refresh … /sbin/launchd` | 0 成功/`--check` 通过；2 用法；3 架构；4 缺二进制；5 root/固件；6 内核文件系统/seccomp |
| `runtime/wsl/probe.sh` | 逐条核对 §2 的硬前提并给出结论 | 0 硬前提齐备；1 有硬前提失败；2 用法 |
| `runtime/wsl/out/` | **生成物**（不是源码）：`rootfs/`、`idroid-rootfs.tar`、`oci-manifest.json` | — |

四个脚本都是自包含的：`extract-oci.py` 只用 Python 标准库，`.ps1` 只用 Windows 自带 cmdlet（PowerShell 5.1 与 7 均可），`.sh` 只用 Debian/POSIX 基础工具。

## 4. 使用步骤

### 4.1 拉镜像、建 rootfs

```powershell
# 先看计划，不下载任何东西
python runtime/wsl/extract-oci.py --dry-run

# 真实拉取：目录 + 供 wsl --import 的裸 tar（体积约为解包后大小）
python runtime/wsl/extract-oci.py `
    --out runtime/wsl/out/rootfs `
    --tar runtime/wsl/out/idroid-rootfs.tar `
    --cache $env:TEMP\idroid-oci-cache
```

参数：

| 参数 | 说明 |
| --- | --- |
| `--out DIR` | 解包目录（检查内容、给 QEMU 侧用）。存在且非空需要 `--force` |
| `--tar FILE` / `--tar-gz FILE` | 额外产出 `wsl --import` 消费的 tarball（裸 tar / gzip 压缩） |
| `--cache DIR` | 保存已校验的层 blob，重跑直接复用；不给则用临时目录并在结束时删除 |
| `--chunk-size N` | 每个可续传的 HTTP Range 请求的大小（MiB，默认 2） |
| `--parallel N` | 每个 layer 的并发 Range 连接数（默认 4；受限链路可以调大，`1` 强制单连接） |
| `--symlink-mode auto\|require\|skip` | `auto`（默认）能建符号链接就建，否则只记在 manifest 并告警；`require` 直接失败；`skip` 从不在磁盘上建 |
| `--manifest FILE` | JSON 报告：层 digest、计数、校验结果（默认写在 tar 旁边） |
| `--platform` / `--ref` / `--registry` / `--repo` | 换平台或固定 digest：`--ref latest` 或 `--ref sha256:…` |
| `--dry-run` | 解析 manifest、打印层与大小，不下载 |
| `--selftest` | 离线跑 OCI 应用层与 tar 生成的 21 项测试（不联网） |
| `--token` / `IDROID_OCI_TOKEN` | 私有仓库用的 bearer token（公开镜像不需要） |

实现要点（这些不是“尽量做”，是 OCI 语义要求）：

- **匿名认证**：`GET https://ghcr.io/token?scope=repository:tiann/idroid:pull&service=ghcr.io`，拿到 bearer token；后续 manifest/blob 请求带 `Authorization`。
- **多架构 index**：镜像的 tag 指向 `application/vnd.oci.image.index.v1+json`，里面有 `linux/arm64` 与一个 `unknown/unknown`（attestation）。脚本按平台挑出 arm64，并校验返回的 manifest digest/大小与 index 记录一致。
- **逐层校验**：每个 blob 下载后校验 size 与 `sha256:` digest，不匹配立即失败（退出码 4），不会把坏数据层应用进 rootfs。
- **断点续传 + 并发**：按 Range 分段下载，完成的分段记在 `<blob>.part.done` 里；进程被杀后重跑会从断点继续。整文件在应用前重新哈希校验。
- **whiteout**：`.wh.<name>` 删除对应路径（含整棵子树），`.wh..wh..opq` 清空该目录的旧内容，`.wh..wh..plink` 忽略。
- **符号链接**：层条目可能穿过符号链接写入（例如 `bin` → `usr/bin` 时写 `bin/foo`），脚本按 OCI/overlay 语义解析到真实路径，写到 `usr/bin/foo`。
- **硬链接**：能建就建；不能建则复制内容；tar 里按 `LNKTYPE` 输出，参考成员先出。
- **模式/属主/时间**：以 manifest 为准记下来（NTFS 没有 POSIX 模式位），tar 里写 `uid=0, gid=0, uname=gname=root` 与真实模式（含 setuid）。
- **路径穿越**：层条目带 `..` 或绝对路径时直接失败，绝不写到 rootfs 之外。

关于 Windows 上的符号链接：普通用户没有 `SeCreateSymbolicLinkPrivilege`（报 `WinError 1314`），而 Debian 基础镜像里 `/bin`、`/lib`、`/sbin`、`/etc/os-release`、`/usr/bin/sh` 都是符号链接。默认 `auto` 模式的后果是：

- 目录里少了这些符号链接（877 个，其余文件都在），脚本会明确告警并把这些条目记在 manifest 里；
- **生成的 tar 仍然是完全正确的**：tar 条目从 manifest 合成，不依赖 NTFS 能不能表示符号链接；
- 因此 WSL 导入不受影响。只有“想在 Windows 上直接浏览一个可用的 rootfs”时才需要 Developer Mode，或用 `--symlink-mode require` 让脚本提前失败。

NTFS 上另外两个必须处理的坑（都是“目录能不能忠实表示 Linux 名字”的问题，不是 tar 的问题）：

- **`:` 会变成 NTFS 备用数据流（ADS）**。Debian 的 dpkg 有大量 `<包名>:<架构>.list` 之类文件名；在 Windows 上 `open()` 不会报错，而是把 `:arm64.list` 当作 `文件:流` 写进 ADS，普通列目录看不见，复制一次就丢。脚本把 `< > : " | ? *` 和控制字符转义成 `%XX`（本次实测 453 个路径），manifest 与 tar 里保留真实名字。
- **只有大小写不同的路径在 NTFS 上是同一个**。本镜像里有两对：`usr/lib/aarch64-linux-gnu/perl/5.36.0/{Sys,sys}` 与 `usr/share/perl/5.36.0/{Pod,pod}`。它们在目录里合并成一个（980 而不是 982 个目录），但 tar 里仍是两个不同目录、内容分别正确。

所以目录产物适合“核对内容、提供给其它运行层”，**不适合**直接拷进虚拟机磁盘：要注入就用脚本产出的 tar，或 `--out` 到 ext4 上（在 Linux 里跑脚本会自动创建真符号链接）。

产物（本机实测见 §8.2）：

```
runtime/wsl/out/rootfs/                 # 解包后的 rootfs（含 usr/local/bin/ikernel、fwprep、opt/idroid）
runtime/wsl/out/idroid-rootfs.tar       # wsl --import 消费
runtime/wsl/out/oci-manifest.json       # 层 digest、计数、校验结果、tarball sha256
```

**给 QEMU 运行层复用**：同一个脚本用 `--tar` 出一份裸 tar 给虚拟机注入，或用 `--out` 拿目录：

```powershell
# QEMU 侧（runtime/qemu）：解包目录 + 裸 tar，可复用 "--cache" 里的已校验 blob
python runtime/wsl/extract-oci.py `
    --out runtime/vm/idroid-rootfs `
    --tar runtime/vm/idroid-rootfs.tar `
    --cache $env:TEMP\idroid-oci-cache
```

只想校验已有的 tar/目录时，用 `--dry-run` 看层 digest，再用 `oci-manifest.json` 里的 `layers[].digest` 与 `tarball.sha256` 对照；不必重新下载（`--cache` 命中时不发 blob 请求）。脚本不绑定 Windows：在 Linux 上同样可跑（`--out` 落在 ext4 上时会真的创建符号链接，`--symlink-mode auto` 自动利用这一点）。

### 4.2 导入 WSL 发行版

```powershell
# 干跑：只检查，不改系统
powershell -ExecutionPolicy Bypass -File runtime/wsl/setup.ps1 -DryRun

# 真正导入（默认发行版名 iDroid，默认安装在 %LOCALAPPDATA%\iDroidWin\wsl\iDroid）
powershell -ExecutionPolicy Bypass -File runtime/wsl/setup.ps1

# 指定 tar / 名字 / 安装位置，或替换同名发行版（会先 unregister，破坏该发行版数据）
powershell -ExecutionPolicy Bypass -File runtime/wsl/setup.ps1 `
    -RootfsTar runtime/wsl/out/idroid-rootfs.tar -Distro iDroid -InstallDir D:\wsl\iDroid
powershell -ExecutionPolicy Bypass -File runtime/wsl/setup.ps1 -Replace
```

它实际执行的唯一改动型命令是：

```
wsl.exe --import iDroid <installDir> <rootfs.tar> --version 2
```

之后逐条校验 `uname -m`（必须 `aarch64`）、`uname -r`、`id -u`、`getconf PAGESIZE`、`/usr/local/bin/{ikernel,fwprep}` 是否存在，并把 `run.sh`/`probe.sh` 复制到发行版内的 `/opt/idroid/idroid-run`、`/opt/idroid/idroid-probe`（Windows 路径经 `/mnt/c/...` 传入）。

**它不会**：启用 Windows 功能、运行 `wsl --install`、`wsl --update`、改注册表、改 `.wslconfig`、动别的发行版。缺少 WSL 时只打印“请在有管理员权限的窗口里执行 `wsl --install --no-distribution`”并退出码 4。tar 不存在、不是 tar/gzip、安装目录在网络盘上、磁盘不足，都会先失败而不是导入一半。

### 4.3 首次准备固件（rootfs 未初始化时）

镜像里没有 Apple 固件（`Dockerfile:5-6`）。`run.sh` 用与 `docker/entrypoint.sh:15` 相同的两个标记判断“root 是否已初始化”：

```
$IDROID_ROOT/.system-volume           # System 卷
$IDROID_ROOT/private/var/.data-volume # Data 卷
```

缺任一个就准备，两种方式（对应 `entrypoint.sh:24-29`）：

```sh
# 1) 已有固件目录（~11 GB 的 IPSW 成员），从镜像内下载：
python3 /opt/idroid/docker/fetch-firmware.py --device iPhone14,7 --out /data/firmware

# 2) 或直接用本地 .ipsw
/opt/idroid/idroid-run --local-ipsw /data/firmware/iPhone14,7_xxx.ipsw

# 两种都会执行：
fwprep install -firmware /data/firmware -root /data/root \
      -ikernel /usr/local/bin/ikernel -device iPhone14,7
```

注意：`fwprep install` 的最后一步会用 `ikernel` 跑固件自带的 `/sbin/newfs_apfs` 来格式化 `/dev/disk0s1`（`tools/fwprep/data.go:233-270`，见 `PORTING_AUDIT.md` §5）。**这一步成功本身就已经证明 ikernel 能在这个内核上启动**；如果它失败，`run.sh` 会说明“这不是缺文件，而是内核/CPU 问题”，并指向 `probe.sh`。

空间与时间：固件 ~11 GB，解包 root ~28 GB（`PORTING_AUDIT.md` §6），需要 ≥ 50 GB 空闲；解包是 CPU/IO 密集，几十秒到几分钟。`run.sh` 会在开始前用 `df` 检查并在不足时以退出码 5 失败。

### 4.4 启动

```powershell
wsl -d iDroid -u root -e /bin/sh -c /opt/idroid/idroid-run
```

`run.sh` 依次做：架构检查 → 挂载/确认 `/proc`、`/sys`、`/dev`（缺就 `mount -t proc proc /proc` 等，失败则说明原因）→ seccomp 检查 → 定位 `ikernel`/`fwprep`（`/opt/idroid`、`/usr/local/bin`、`PATH`）→ root 标记检查/必要时准备 → `exec ikernel …`。

默认命令行等价于：

```
ikernel --root /data/root --panel-port 27042 --refresh 60 /sbin/launchd
```

环境变量：`IDROID_ROOT`、`IDROID_FIRMWARE`、`IDROID_DATA`、`IDROID_PANEL_PORT`、`IDROID_REFRESH`、`IDROID_DEVICE`、`IDROID_IKERNEL`、`IDROID_FWPREP`、`IDROID_ARGS`（额外 ikernel 选项，空白分隔）、`IDROID_LOCAL_IPSW`、`IDROID_KEEP_FIRMWARE`、`IDROID_FORCE_PREP`。

常用形式：

```sh
/opt/idroid/idroid-run --check                     # 只检查，不准备、不启动
/opt/idroid/idroid-run --no-prep                   # 已有 root 时跳过准备（没 root 直接失败）
/opt/idroid/idroid-run --panel-port 0              # 关闭面板链路
IDROID_ARGS="--log missing --log trap" /opt/idroid/idroid-run
/opt/idroid/idroid-run -- /usr/local/bin/foundation  # 换 guest 程序（默认 /sbin/launchd）
```

端口：面板 `27042`，音频 `27043`（面板端口 +1）。WSL2 的 localhost 转发通常让 Windows 侧直接 `127.0.0.1:27042` 可用；若被防火墙/NAT 模式拦住，见 §6。

停止：`Ctrl+C` 会杀掉前台 `ikernel`；或者从 Windows `wsl --terminate iDroid`。再次启动前建议先终止上一次（`probe.sh` 会把仍被占用的 27042/27043 判为硬失败，因为两次启动会共用同一份内核内存文件）。

### 4.5 探测

```powershell
wsl -d iDroid -u root -e /bin/sh -c /opt/idroid/idroid-probe
# 或从源码目录：bash runtime/wsl/probe.sh [--soft] [--json]
```

输出项与判定：

| 检查 | 硬失败条件 |
| --- | --- |
| `uname -srm`、`uname -m` | `uname -m` 不是 `aarch64`/`arm64` |
| 内核版本 | 与 PAC 组合判断：PAC CPU 上 `prctl(60)` 不可用即硬失败；无 PAC 则只需 ≥ 5.10 |
| `/proc/cpuinfo` 的 `atomics`/`lse` | 都没有（LSE 不模拟） |
| `/proc/cpuinfo` 的 `paca`/`pacg` | 有 PAuth 但 `prctl(PR_PAC_SET_ENABLED_KEYS)` 失败 |
| `getconf PAGESIZE` | **只告警**：4 KiB 是预期值，其他值属于待测风险（`PORTING_AUDIT.md` §8.3） |
| seccomp：`/proc/sys/kernel/seccomp/actions_avail` 含 `trap` | 缺文件或缺 `trap` |
| seccomp：能装 filter（C 探针）+ `SECCOMP_RET_TRAP` 的 `SIGSYS` 真的到达 handler | 安装失败，或 filter 装上了但 SIGSYS 没到 |
| `memfd_create`、`MAP_SHARED` 跨 `fork` 可见、`MAP_FIXED` | 前两项失败即硬失败；`MAP_FIXED` 失败只告警 |
| `/proc`、`/dev/null` | 缺 `/proc` 或缺 `/dev/null` |
| RAM | < 8 GiB（`--soft` 时降级为告警） |
| 磁盘（`$IDROID_DATA` 所在卷） | < 50 GB（`--soft` 时降级） |
| 27042 / 27043 | 已被占用（上一次没退干净） |

`PR_PAC_SET_ENABLED_KEYS` 的 C 探针只有在**存在 C 编译器**时才跑：Debian 的 slim 镜像不自带 `gcc`。装了 `apt-get install -y gcc` 之后，探针会调用与 ikernel 完全相同的 `prctl(60, 0xf, 0, 0, 0)` + `prctl(61)` 回读，并额外验证 no_new_privs → `seccomp(SECCOMP_SET_MODE_FILTER)` → `getpid` 触发 `SIGSYS` 这一整条路径。没有编译器时脚本会明确说“只能做文件级可用性检查，不能证明 filter 装得上”，而不是给出假结论。

`--soft` 只把 RAM/磁盘/Kernel 版本这类“资源与版本下限”降级为告警，架构、`/proc`、seccomp、memfd/LSE 永远是硬失败。

## 5. 预期性能

- **指令执行**：ARM64 Windows 上的 WSL2 原生跑 arm64 Linux，`ikernel` 与 iOS 用户态同架构，**没有指令翻译**（`WINDOWS_ARCHITECTURE.md` §2 方案 E1）。这是本目录与 x64 上 QEMU TCG（方案 E2）的本质差别：后者是全系统模拟，速度是实验性的。
- **进程模型**：每个 iOS 进程就是一个 Linux 进程（`fork`），没有额外抽象层；WSL2 的调度就是宿主调度。
- **面板链路**：TCP 上行帧，CPU 路径封顶 30 FPS（`kernel/hostlink.h:111`）。这是协议上限，不是 WSL 限制；与 Android 在同一量级。
- **首次启动**：新的 Data 卷要迁移 49 个系统应用，`docs/development.md:190-196` 记录为“几分钟”；设备上若窗口在前台会更慢，WSL 侧没有这个放大因素。启动变慢通常是某个 daemon 卡住/崩溃重启，而不是“CPU 不够”。
- **资源建议**：WSL2 默认拿宿主一半内存。`ikernel` 会建 8 GiB 的 `memfd` arena（稀疏），因此建议在 `%USERPROFILE%\.wslconfig` 里给发行版 ≥ 8 GiB：

  ```ini
  [wsl2]
  memory=12GB
  processors=6
  swap=4GB
  ```

  改完 `wsl --shutdown` 生效。
- **磁盘**：VHDX 是动态扩展的，但不会自动缩小；`fwprep` 解包 ~28 GB。要回收空间用 `wsl --manage <distro> --resize` 或重建发行版。

明确不承诺：x64 + QEMU TCG 达到可用交互速度；GPU 硬件加速；音频/传感器/相机完整对等（见 §6）。

## 6. 已知缺口

1. **PAC 与 WSL 内核补丁级别（最大未知）**：`ikernel` 在有 PAuth 的 CPU 上必须能关掉指针认证密钥（`kernel/signals.cpp:317-319`），否则启动即 fatal。这要求内核有 `PR_PAC_SET_ENABLED_KEYS`（Linux 5.13，或 Android 5.10 GKI 回填）。WSL2 的内核是微软自己编的，**本机无法验证**它是否带这个 prctl；`probe.sh` 的 C 探针就是为此写的（需要 `gcc`）。如果 WSL 内核不带，这条路只能换带补丁的自编内核（WSL 支持 `kernel=` 指定），或者退回 E2。
2. **页大小**：WSL2 内核是 4 KiB 页，iOS 假设 16 KiB 页。`run.sh`/`probe.sh` 会报告；4 KiB 宿主 + 16 KiB guest 的组合没有在 ARM64 Windows 上实测过（`PORTING_AUDIT.md` §3.3「待实测」、§8.3）。
3. **WSLg 与音频**：Windows 侧的音频客户端（`IDAU` + PCM，端口 27043）在 `PORTING_AUDIT.md` §3.1 里是「未实现」。WSLg 的 PulseAudio 与 `ikernel` 的音频链路没有关系，不要指望它能“顺便出声”。首版应当明确标注「无音频」。
4. **面板端口转发**：WSL2 默认的 localhost 转发通常让 `127.0.0.1:27042` 直接可用；但 NAT/镜像网络模式、Windows 防火墙规则、以及同一端口被别的进程占用都会让它失败。排查顺序：发行版内 `ss -ltn` 看 27042 是否在听 → Windows `Test-NetConnection 127.0.0.1 -Port 27042` → 防火墙。
5. **Docker 默认 seccomp 不可用**：镜像自带的 `Dockerfile:11-14` 就用 `--security-opt seccomp=unconfined` 运行，因为 `ikernel` 要自己装 filter（`kernel/signals.cpp:697-711`）。WSL2 默认不装 filter，所以没问题；把 rootfs 塞进 Docker/containerd 时要注意这一点。
6. **GPU 零拷贝路径**：Android 的 `AHardwareBuffer`/`SurfaceControl` 路径不可移植（`PORTING_AUDIT.md` §3.1），Windows 侧没有等价实现；首版只有 TCP 面板链路。`ikernel` 的 `--gpu` 需要 `gpu-host` 与 Vulkan/D3D 共享纹理，属于后续独立项目。
7. **符号链接权限**：见 §4.1。只影响在 NTFS 上直接查看 rootfs，不影响 tar 导入。
8. **`/data` 的位置**：放在发行版 ext4 里（默认）。如果把它指向 `/mnt/c/...`，大小写不敏感、符号链接、权限位都会出问题，`fwprep` 解包可能直接失败。
9. **WSL 生命周期**：`wsl --terminate`/`wsl --shutdown` 会直接杀掉 `ikernel`，属于非正常退出；下次启动前 `probe.sh` 会提示端口仍被占用（如果进程没退干净）。没有实现优雅停止的信号转发。
10. **不支持 x64 宿主**：见 §1。这是架构限制，不是配置问题。

## 7. 本机（x64）显式未验证清单

- 没有在 **ARM64 Windows** 上运行过任何一条命令；本机是 x64（`AMD64`，Windows 11 build 26300）。
- `wsl.exe` 存在但 **WSL 未安装**（`wsl --status` 退出码 50，输出“未安装适用于 Linux 的 Windows 子系统”）。
- 因此：没有 `wsl --import` 过；没有在发行版里跑过 `run.sh`/`probe.sh`；没有启动过 `ikernel`。
- 没有下载固件（~11 GB），没有跑过 `fwprep install`，没有 `newfs_apfs` 的实测。
- `probe.sh` 的 C 探针（PAC prctl、seccomp SIGSYS）**没有在 Linux/arm64 上编译运行过**；本机只有 Git Bash（x86_64，无 gcc 进 Linux 语义）。
- 面板链路、音频链路、GPU 路径都没有验证。
- 所有“能启动”“能跑到 SpringBoard”的说法都**不成立**；本目录只交付可复现的准备与探测工具。

## 8. 本机实测记录（证据）

环境：Windows 11 家庭版中文版 build 26300，`PROCESSOR_ARCHITECTURE=AMD64`（x64），15.4 GiB RAM，C: 约 79–109 GB 空闲；Python 3.14.10；`wsl.exe` 存在于 `C:\Windows\System32\wsl.exe` 但 WSL 未安装；Git for Windows `bash.exe` 5.3.15（x86_64-pc-cygwin）；无本地 HTTPS 代理（`127.0.0.1:7890` 未监听）。

### 8.1 `extract-oci.py --dry-run`

```
resolving ghcr.io/tiann/idroid:latest for linux/arm64
authenticating anonymously to ghcr.io (repo tiann/idroid, scope pull)
  manifest latest: 856 bytes, type application/vnd.oci.image.index.v1+json, digest sha256:e32c9a15c7db6bdb1eae1ee4f712b41101a2e3cc6ecb38be4fe0569981b57a56
  image index -> sha256:e1ad477e3eabf1e335bc44e253441d1284daaaacc5bd9af4133dba8de0e14853 application/vnd.oci.image.manifest.v1+json (linux/arm64)
  manifest sha256:e1ad477e3eabf1e335bc44e253441d1284daaaacc5bd9af4133dba8de0e14853: 2005 bytes, type application/vnd.oci.image.manifest.v1+json, digest sha256:e1ad477e3eabf1e335bc44e253441d1284daaaacc5bd9af4133dba8de0e14853
  image config: os=linux architecture=arm64, 13 history entries
    env IDROID_DATA=/data   … IDROID_DEVICE=iPhone14,7   … IDROID_REFRESH=60
DRY RUN - nothing is downloaded and nothing is written.
  layers:        9, 62.52 MiB compressed total
    [0] sha256:7f1aa0b5c351d0542b2066749ed47608e5873bcdd1fd14f4df6f0a05cac02f8e  26.84 MiB
    [1] sha256:2fd6502bbd92adf12a77633aadb451484749abff9c6706ac447bdff176e3d517  32.03 MiB
    [2] sha256:ea984fce92a09b2dab3366b28a7859cb2abb9ef95a2836c819b9e57fb05ecedd  0.65 MiB
    [3] sha256:fad1f98f434b112bd08abb379054afd3f9d63a3c6862c8c836f91f205b7196d6  2.94 MiB
    [4] sha256:1267d6ff539c447c64ea97418a020298169f57b8b4dff2b50ad4d1ecd30201af  0.01 MiB
    [5] sha256:62f0b4534d1a9e680d96eab057bfe360e0a7c1f41c1114a019e42df91b1695ae  0.01 MiB
    [6] sha256:27d46a554b3a5d8f1f374ba72a85dc620b623808bd9eb7834d371c012926dcf0  0.00 MiB
    [7] sha256:142583f8dc47b891148d78a712ca898d1573c089eb2f8b59cf8823b9dd74e3f2  0.01 MiB
    [8] sha256:60e44e8ad47c36bab8f55a327ccd0efbf067d71bd77bb8cc108d7aa74300cc1f  0.01 MiB
```

Config digest：`sha256:df3cc71a075e9e8665cb74cd2d359f33532af7010eeae476292212d05a435910`（4011 字节）。

真实的拉取、层校验、rootfs 与 tar 产物见下一节（同一台机器、同一条命令，只差 `--out/--tar`）。

### 8.2 真实拉取：层校验、rootfs 与 tar 产物

命令（本机实际执行；`--cache` 让中断后可从断点继续）：

```powershell
python runtime/wsl/extract-oci.py `
    --out runtime/wsl/out/rootfs `
    --tar runtime/wsl/out/idroid-rootfs.tar `
    --cache $env:TEMP\idroid-wsl-cache `
    --manifest runtime/wsl/out/oci-manifest.json
```

9 个层全部下载后逐层校验并应用（下面是首次冷拉取日志的关键行，行内时间来自真实传输；第 1 层开头是从上一次被中断的 `.part` 续传的）：

```
layer 1/9 sha256:7f1aa0b5…: downloading 26.84 MiB
    layer 1/9: resuming at 18.00 MiB of 26.84 MiB
  verified sha256 sha256:7f1aa0b5c351d0542b2066749ed47608e5873bcdd1fd14f4df6f0a05cac02f8e, 26.84 MiB in 218.7s
    layer 1/9 applied in 3.6s: +3262 files, +451 dirs, +505 symlinks, 2 hardlinks, 0 whiteouts, 0 opaque
  verified sha256 sha256:2fd6502bbd92adf12a77633aadb451484749abff9c6706ac447bdff176e3d517, 32.03 MiB in 367.3s
    layer 2/9 applied in 4.1s: +3556 files, +527 dirs, +372 symlinks, 1 hardlinks, 0 whiteouts, 0 opaque
  verified sha256 sha256:ea984fce92a09b2dab3366b28a7859cb2abb9ef95a2836c819b9e57fb05ecedd, 0.65 MiB in 13.1s
    layer 3/9 applied in 0.0s: +1 files, +0 dirs, +0 symlinks, 0 hardlinks, 0 whiteouts, 0 opaque
  verified sha256 sha256:fad1f98f434b112bd08abb379054afd3f9d63a3c6862c8c836f91f205b7196d6, 2.94 MiB in 61.9s
    layer 4/9 applied in 0.0s: +1 files, +0 dirs, +0 symlinks, 0 hardlinks, 0 whiteouts, 0 opaque
  verified sha256 sha256:1267d6ff… (0.01 MiB, 1.2s)   → +1 files, +1 dirs
  verified sha256 sha256:62f0b453… (0.01 MiB, 1.1s)   → +1 files
  verified sha256 sha256:27d46a55… (0.00 MiB, 1.0s)   → +1 files, +2 dirs
  verified sha256 sha256:142583f8… (0.01 MiB, 2.1s)   → +3 files, +1 dirs
  verified sha256 sha256:60e44e8a… (0.01 MiB, 1.5s)   → +3 files
```

层 digest 与大小（`--dry-run` 与真实拉取一致，全部通过 `sha256` 校验）：

| # | digest | 大小 | 首轮下载耗时 |
| --- | --- | --- | --- |
| 1 | `sha256:7f1aa0b5c351d0542b2066749ed47608e5873bcdd1fd14f4df6f0a05cac02f8e` | 26.84 MiB | 218.7 s（含 18 MiB 续传） |
| 2 | `sha256:2fd6502bbd92adf12a77633aadb451484749abff9c6706ac447bdff176e3d517` | 32.03 MiB | 367.3 s |
| 3 | `sha256:ea984fce92a09b2dab3366b28a7859cb2abb9ef95a2836c819b9e57fb05ecedd` | 0.65 MiB | 13.1 s |
| 4 | `sha256:fad1f98f434b112bd08abb379054afd3f9d63a3c6862c8c836f91f205b7196d6` | 2.94 MiB | 61.9 s |
| 5 | `sha256:1267d6ff539c447c64ea97418a020298169f57b8b4dff2b50ad4d1ecd30201af` | 0.01 MiB | 1.2 s |
| 6 | `sha256:62f0b4534d1a9e680d96eab057bfe360e0a7c1f41c1114a019e42df91b1695ae` | 0.01 MiB | 1.1 s |
| 7 | `sha256:27d46a554b3a5d8f1f374ba72a85dc620b623808bd9eb7834d371c012926dcf0` | 0.00 MiB | 1.0 s |
| 8 | `sha256:142583f8dc47b891148d78a712ca898d1573c089eb2f8b59cf8823b9dd74e3f2` | 0.01 MiB | 2.1 s |
| 9 | `sha256:60e44e8ad47c36bab8f55a327ccd0efbf067d71bd77bb8cc108d7aa74300cc1f` | 0.01 MiB | 1.5 s |

最终一次运行（层全部命中缓存，因此下载 0 字节）的完整摘要：

```
rootfs:  C:\deepseekharnessWORKPLACE\idroid-win\runtime\wsl\out\rootfs
  files 6829, dirs 982, symlinks 877 (on disk 0, manifest-only 877), hardlinks 3, bytes 209.13 MiB
  whiteouts applied 0, opaque dirs 0, device nodes skipped 0
  usr/local/bin/ikernel: 1425832 bytes, sha256 sha256:50065b935..., AArch64
  bin/sh present: True
  fwprep present: True
tarball: …\out\idroid-rootfs.tar (214.16 MiB, sha256 sha256:e09dedf4aa1273afa4f00816eb518d26de1aa712cb2ccd9dd64125a795bdc248)
  tar entries: 8676 (982 dirs, 6814 files, 877 symlinks, 3 hardlinks)
  tar usr/local/bin/ikernel: 1425832 bytes, mode 0o755, elf AArch64
  tar bin entry: {'entry': 'bin', 'linkname': 'usr/bin'}
manifest: …\out\oci-manifest.json
total 13.6s (download 0.0s, apply 8.1s)
```

独立复核（另写脚本，不复用提取器的自检代码）：

| 事实 | 结果 |
| --- | --- |
| `usr/local/bin/ikernel` | 1 425 832 字节，mode 0755，`sha256:50065b9353d4f87dbfc621263100ad7503c3e6f0756dbeb1481f7363ed21fad3` |
| ikernel ELF 头 | `7f 45 4c 46`、class 2（ELF64）、data 1（小端）、type 2（ET_EXEC）、machine **0xB7（AArch64）** |
| `usr/local/bin/fwprep` | 7 403 544 字节，mode 0755，`sha256:1F1EE990A45B6484500084AA8DCE4B072B97F394EC252E0B75C07F1BB79CD3CC`，机器码 0xB7 |
| tar 里的关键条目 | `bin -> usr/bin`、`lib -> usr/lib`、`sbin -> usr/sbin`、`etc/os-release -> ../usr/lib/os-release`、`usr/bin/sh -> dash`、`usr/bin/dash` 133 640 字节 mode 0755、`opt/idroid/docker/entrypoint.sh` 存在 |
| tar 内 `usr/local/bin/ikernel` 内容哈希 | 与磁盘/rootfs 里的同一文件一致（`50065b93…`） |
| rootfs 目录 | 6817 个文件 + 980 个目录 = 211.73 MiB（6814 个普通文件 + 3 个硬链接成员；877 个符号链接只在 manifest/tar 里；`Pod`/`pod`、`Sys`/`sys` 两对在 NTFS 上合并） |
| 目录与 tar 的一致性 | tar 的 6814 个普通文件 **没有一个**在磁盘上缺失（差异全由符号链接与 2 对大小写合并解释） |
| 可复现性 | 修 `%3A` 转义前后两次生成的 tar，sha256 完全相同（`e09dedf4…`），因为 tar 由 manifest + 字节合成 |
| 第三方 tar 实现 | Windows 自带 `bsdtar 3.8.9 / libarchive 3.8.9` 能完整列出 8676 个条目（`tar -tf` 退出码 0），第一个条目是目录 `boot/`，没有绝对路径、没有 `..` 条目 |

产物清单：

```
runtime/wsl/out/rootfs/                    211.73 MiB  解包目录（6817 文件 / 980 目录）
runtime/wsl/out/idroid-rootfs.tar          214.16 MiB  wsl --import 用裸 tar，sha256 e09dedf4aa12…
runtime/wsl/out/oci-manifest.json          5.5 KiB     层 digest、计数、校验结果
```

（`runtime/wsl/out/cache/` 是另一个运行层进程在 0:54 创建的层缓存目录，不是本目录产物，未触碰。）


### 8.3 `extract-oci.py --selftest`（离线，25 项）

```
$ python runtime/wsl/extract-oci.py --selftest
overlay engine self-test (no network, no registry)
  PASS  meta has usr/local/bin/ikernel
  PASS  ikernel mode recorded 0o755
  PASS  setuid bit preserved on usr/bin/tool - mode 0o4755
  PASS  whiteout removed etc/stale.conf
  PASS  whiteout kept etc/keep.conf
  PASS  opaque dir cleared child
  PASS  opaque dir kept fresh file
  PASS  regular file replaced a directory - opt/flipdir inside removed: True
  PASS  symlink bin -> usr/bin recorded - usr/bin
  PASS  path through symlink resolved to usr/bin/through-symlink - canonical(bin/through-symlink)='usr/bin/through-symlink'
  PASS  nested relative symlink /usr/bin/sh -> dash resolved inside its directory - canonical(usr/bin/sh)='usr/bin/dash'
  PASS  bin/sh resolves through two symlinks to usr/bin/dash - canonical(bin/sh)='usr/bin/dash'
  PASS  symlink target with '..' resolves (usr/lib/up -> ../bin/dash) - canonical(usr/lib/up)='usr/bin/dash'
  PASS  symlink target escaping the root is refused - a symlink target escapes the root: 'usr/lib/../../
  PASS  hardlink recorded
  PASS  symlinks manifest-only counted - 5 manifest-only
  PASS  path traversal rejected - layer 1: refusing path traversal in layer entry: '../escaped'
  PASS  tarball symlink entries emitted - 5 symlinks
  PASS  tarball hardlink entries emitted - 1 hardlinks
  PASS  tarball carries ikernel - {"name": "usr/local/bin/ikernel", "size": 64, "mode": "0o755", …}
  PASS  tarball bin is symlink to usr/bin
  PASS  tarball has usr/bin/through-symlink
  PASS  tarball twin2 is a hardlink - usr/bin/twin
  PASS  tarball mode of usr/bin/tool is 0o4755 - 0o4755
  PASS  tarball etc/stale.conf gone
SELFTEST PASSED
```

其中 3 项是真实拉取暴露出来的回归测试：`/usr/bin/sh -> dash` 这类**同目录内相对符号链接**最初被错误地按根目录解析（导致 `/bin/sh` 被判成缺失，本次马拉松就是被这个检查拦住的）；`..` 目标与“目标逃出根目录”也是那时补的。

### 8.4 语法检查（Git for Windows bash 5.3.15）

```
$ bash -n runtime/wsl/run.sh    → exit 0
$ bash -n runtime/wsl/probe.sh  → exit 0
```

`setup.ps1` 用 PowerShell 5.1 的 AST parser 解析通过（3612 tokens，0 错误）。

### 8.5 `probe.sh` 在非 arm64 上的干净失败（本机唯一可执行的宿主）

```
== platform
  uname -srm: MINGW64_NT-10.0-26300 3.6.10-5a1665c8.x86_64 x86_64
  [FAIL] machine is x86_64, not arm64: … (WSL2 on x64 Windows is x86_64, qemu-user is not a workaround)
== seccomp availability (file-based)
  [FAIL] no /proc/sys/kernel/seccomp/actions_avail: this kernel does not expose seccomp filters …
== summary
  5 passed, 5 warnings, 2 failures
HARD PREREQUISITES FAILED (2). iDroid cannot boot on this runtime as it is;
$ echo $?
1
```

（x86_64 上 `getconf PAGESIZE` 为 65536，只作为告警；`/proc`、`/dev/null`、RAM、磁盘等能读到的项正常报告。）

### 8.6 `run.sh` 的错误路径

```
$ bash runtime/wsl/run.sh --help        → exit 0（打印用法）
$ bash runtime/wsl/run.sh --nonsense    → exit 2  idroid-run: error: unknown option: --nonsense
$ bash runtime/wsl/run.sh --check       → exit 3
  idroid-run: error: uname -m reports x86_64, not aarch64. The iDroid image and ikernel are arm64
  binaries; WSL2 on x64 Windows is x86_64 and cannot run them without qemu-user, which
  breaks the svc/seccomp model (docs/PORTING_AUDIT.md section 1.6). …
```

### 8.7 `setup.ps1` 的五条路径（PowerShell 5.1）

| 场景 | 命令 | 退出码 | 关键输出 |
| --- | --- | --- | --- |
| 本机真实（x64） | `-DryRun` | **2** | `[fail] host architecture is X64, not Arm64`，并说明“WSL2 on x64 Windows runs an x86_64 Linux kernel…QEMU（E2）是 x64 的运行时”，末行 `Nothing was changed.` |
| 架构门强制为 Arm64、真实 `wsl.exe` 未安装 | `-DryRun` | **4** | `[fail] wsl.exe --status failed (exit 50): 未安装适用于 Linux 的 Windows 子系统…` 并打印 `wsl --install --no-distribution` 指引与 `This script does not enable Windows features…` |
| 桩：WSL 2.6.1、无同名发行版、20 MiB gzip tar | `-DryRun -RootfsTar …` | **0** | 打印计划：`wsl.exe --import iDroid C:\Users\…\iDroidWin\wsl\iDroid …\idroid-rootfs.tar --version 2` 与 `helpers: runtime/wsl/{run.sh,probe.sh} -> /opt/idroid/{idroid-run,idroid-probe}` |
| 桩：发行版 `iDroid` 已存在 | `-DryRun` | **7** | `[fail] a WSL distribution named 'iDroid' already exists`（提示 `-Replace`/`-Distro`） |
| tar 不存在 | `-DryRun -RootfsTar …\does-not-exist.tar.gz` | **5** | `[fail] rootfs tarball not found` + 生成命令 |

（“桩”指用同名函数返回预设的 `wsl.exe --status/--version/--list` 输出，其它逻辑与真实脚本一致；真实 WSL 不存在，无法执行导入。）

`wsl.exe` 的输出在重定向时是 UTF-16LE。`setup.ps1` 的 `ConvertFrom-WslBytes` 会按 BOM/空字节分布判断编码；用真实 `wsl.exe` 验证：

```
$ wsl.exe --status → exitcode 50
  stderr = [未安装适用于 Linux 的 Windows 子系统。可通过运行 “wsl.exe --install” 进行安装。
            有关详细信息，请访问 https://aka.ms/wslinstall]
```

直接 `& wsl.exe` 在控制台里会显示成乱码，走 `setup.ps1` 的封装后中文正确解码——这也是“为什么不能只看 `$LASTEXITCODE`”的例子。

### 8.8 网络实测（解释为什么脚本要并发 + 续传）

- 单连接从 `ghcr.io` 取 blob：约 **36 KiB/s**（1 MiB Range 用 28.5 s）。
- 10 路并发 256 KiB Range：约 **79 KiB/s** 聚合（单连接受限明显）。
- 冷拉取实测：62.52 MiB 的 9 层里，剩下的约 47 MiB 用了约 11 分钟（单层最慢 367 s / 32 MiB），走的就是 `--parallel 10 --chunk-size 2`。
- 第一次真实拉取时，单连接的 26.84 MiB 层在 **20 MiB 处被对端断开**（由 size/sha256 校验发现），最初的实现因此丢掉整个 `.part`；现在的实现是“分段 Range + `.part.done` 记账 + 整文件哈希”，重跑从断点继续（§8.2 第 1 行的 `resuming at 18.00 MiB` 就是证据）。
- 结论（也是默认值的理由）：`--parallel 4` 起步够用，受限链路可以拉到 8–16；`--chunk-size 2` 让“断一次”最多损失 2 MiB。

### 8.9 本机没有做、也不该由本机做的事

- 没有执行 `wsl --import`：本机 WSL 未安装，且架构是 x64。
- 没有在导入后的发行版里运行 `run.sh`/`probe.sh`。
- 没有下载或解包任何 Apple 固件（本目录不包含、也不生成固件；`runtime/wsl/out/` 里只有 Debian rootfs 与 `ikernel`/`fwprep`，都不是 Apple 的东西）。
- 没有启动 `ikernel`，因此没有任何“启动成功”“到 SpringBoard”的结论。

## 9. 与其它运行层/文档的关系

- **不改 `src/`**：本目录只做“把镜像变成 rootfs、把 rootfs 变成 WSL 发行版、在发行版里准备并启动”。`ikernel`、`fwprep`、guest 组件与上游同一份代码。
- **x64 走 `runtime/qemu`（方案 E2）**，本目录不参与。QEMU 侧可以直接用 `extract-oci.py --out/--tar/--cache` 的产物，避免重复实现拉取与校验（§4.1 末尾）。
- **镜像 digest 会变**：`--ref latest` 解析到的 index digest 是 `sha256:e32c9a15…`（2026-12-12）；要可复现就固定 `--ref sha256:<image-manifest-digest>`（`oci-manifest.json` 的 `manifestDigest`）。镜像更新后层数与大小都会变，本文档的层表只对本次 digest 有效。
- **对应关系**：`PORTING_AUDIT.md` §6 的硬前提 ↔ `probe.sh` 的检查项 ↔ `run.sh` 的启动前检查；`WINDOWS_ARCHITECTURE.md` §4.2 的 E1 ↔ 本目录。
- 维护：改 `run.sh` 的默认端口/参数时同步改 `setup.ps1` 的提示与本文档 §4.4；改探测项时同步 §4.5 的判定表。
