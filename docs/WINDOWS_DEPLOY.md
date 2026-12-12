# iDroid Windows 部署指南

把一套可运行的 iDroid 固件根（rootfs）部署到 Windows 上的 Linux/ARM64 运行层，并让启动器
`iDroidWin.exe` 连上它的面板链路。两条路径：

- **A. ARM64 Windows + WSL2**：WSL2 里的原生 arm64 Linux，零指令翻译；理论上最快最稳。
- **B. x64 Windows + QEMU**：QEMU 全系统 TCG 模拟 arm64 Linux；语义正确，速度实验性。

> **证据边界（2026-12-12 更新）。** x64 Windows + QEMU 路径已实测到：QEMU 11.1.4 启动 Alpine
> arm64 Linux → 启动 iDroid 的 Debian arm64 用户态 → `fwprep install` 完成（含 `newfs_apfs`）→
> **iOS launchd 启动**（`Early boot complete`）与面板链路监听。**SpringBoard 未到达**：`chronod`/
> `lockdownd` 在 libxpc 中 abort（`XPC API Misuse`），4 CPU/1 CPU 均复现。完整日志与命令见
> `docs/WINDOWS_RUNTIME_EVIDENCE.md`；ARM64 Windows + WSL2 路径仍只有脚本与静态验证，无实机记录。
> 不要把本节前面的话读成“iOS 主屏幕已跑起来”。2026-12-12 的进一步实测：修复 panel link 绑定
> （`IDROID_PANEL_BIND=0.0.0.0`）和 guest eth0 配置后，Windows 启动器已经能显示真实 iOS
> 启动画面（Apple logo，1170×2532，见 `docs/images/windows-launcher-ios-boot.png`）；
> SpringBoard 主屏幕仍未出现，boot 停在启动画面。

路径约定：`kernel/…`、`tools/…`、`scripts/…`、`docker/…`、`spikes/…` 指 `src/` 下的上游源码；
`windows/iDroidWin/…` 指启动器；`docs/…` 指本仓库文档。

## 0. 前置条件

| 项 | 路径 A | 路径 B |
| --- | --- | --- |
| Windows | 11 ARM64，虚拟化开启 | 10/11 x64，虚拟化开启（WHPX 可选） |
| 运行层 | WSL2（`wsl --version` 可用） | `qemu-system-aarch64.exe`（QEMU ≥ 8） |
| 客户机 | aarch64，内存 **8 GB**，磁盘 **50 GB** | aarch64（`-cpu max`），内存 **8 GB**，qcow2 ≥ 60 GB |
| 启动器 | **.NET 10 Desktop Runtime**（`iDroidWin.csproj:5,20`）；无需管理员 | 同左 |

共同硬门槛（不满足即**失败**，不是变慢）：arm64 + LSE、Linux ≥5.13（或 5.10 + PAC prctl 回填）、
能装 seccomp filter 且 `SIGSYS` 可达、`memfd` + 跨 fork 共享映射、固定地址 `mmap`、
POSIX 语义文件系统 + `/proc`（`docs/audit/04-runtime-tests.md` 第 2 节）。
内存门槛来自 `ikernel` 启动即建 8 GiB 虚拟 arena（`src/kernel/shm.cpp:27`）；磁盘门槛来自
11.4 GB 固件 + 约 22 GB root（`docs/audit/04-runtime-tests.md` 第 2 节）。

## 1. 路径 A：ARM64 Windows + WSL2

### A.1 确认宿主与发行版

```powershell
[System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture   # 期望 Arm64
wsl --version
wsl --install -d Ubuntu-24.04            # 方式 1：直接用 Ubuntu（ARM64 上即 arm64 镜像）
# 方式 2：导入成启动器默认名 iDroid
wsl --import iDroid C:\wsl\iDroid C:\wsl\idroid-arm64-rootfs.tar.gz --version 2
wsl -l -v                                # 期望 VERSION 2
wsl -d iDroid -- uname -m                # 期望 aarch64
wsl -d iDroid -- getconf PAGESIZE        # 期望 4096；16 KiB guest 语义的冲突见 K-9
```

`RuntimeManager.cs:76-81` 会在 x64 上直接拒绝 WSL 模式：x64 的 WSL2 是 x86_64 内核，跑不了 arm64。

### A.2 给 WSL2 留内存

`%USERPROFILE%\.wslconfig`，改完 `wsl --shutdown` 生效：

```ini
[wsl2]
memory=12GB
swap=2GB
# 若 Windows 侧连不上 127.0.0.1:27042，再试 mirrored（见 A.6）
# networkingMode=mirrored
```

WSL2 默认内存上限约为主机的一半（`docs/audit/04-runtime-tests.md` 第 8 节第 6 条）。

### A.3 工具链、构建与安装

```bash
# 在 wsl -d iDroid 里执行
sudo apt-get update
sudo apt-get install -y git cmake ninja-build g++ python3 ca-certificates curl
go version          # 必须 ≥ 1.26（src/tools/fwprep/go.mod:3）；发行版常更旧，用官方 tarball

cd /opt/idroid/src
cmake -S . -B build-linux -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build-linux
install -m 0755 build-linux/ikernel /usr/local/bin/ikernel    # 路径是硬要求，见下

cd tools/fwprep && CGO_ENABLED=1 go build -trimpath -o /usr/local/bin/fwprep .
```

- `ikernel` 是普通静态 Linux 程序，`gcc` 直接可编（上游 Docker 就是这么做的，`src/Dockerfile:21-28`；
  `-static` 见 `src/CMakeLists.txt:49`），**不需要 Android NDK**。
- `fwprep` 的 `registry` 用到 cgo LZFSE（`tools/fwprep/registry.go:16`），所以要 `g++`/`gcc`。
- **必须装在 `/usr/local/bin/ikernel`**：启动器 `Stop` 用
  `pkill -TERM -f '/usr/local/bin/ikernel'`（`RuntimeManager.cs:179`），路径不同就匹配不到，只能等 15 秒强杀。

### A.4 取固件并准备 rootfs

```bash
cd /opt/idroid/src && mkdir -p /opt/idroid/firmware
python3 docker/fetch-firmware.py --device iPhone14,7 --out /opt/idroid/firmware   # 三成员，约 11.4 GB

fwprep install -firmware /opt/idroid/firmware -root /opt/idroid/root \
  -ikernel /usr/local/bin/ikernel -device iPhone14,7
# 已有完整 IPSW（11,435,790,353 B）时改用 -local-ipsw，从 stdin 喂入：
# fwprep install -local-ipsw -firmware /opt/idroid/firmware -root /opt/idroid/root \
#   -ikernel /usr/local/bin/ikernel -device iPhone14,7 < iPhone14,7_27.2.1_24B156_Restore.ipsw
```

它做四件事：解 System 卷（8,388,608,000 B）与 cryptex（2,415,919,104 B）、通过 `ikernel` 跑固件的
`/sbin/newfs_apfs` 造 128 GiB 稀疏镜像、准备 shared cache、写 `registry.bin` 与 launchd 作业缓存
（`tools/fwprep/install.go:119-173`、`data.go:233-271`）。

要点：

- 磁盘镜像在 **root 的父目录**：`/opt/idroid/disks/disk0s1`（`data.go:234-235`），逻辑 128 GiB
  （`data.go:246`）。必须在 ext4 上（稀疏）；**不要放在 `/mnt/c`**——NTFS 上实测未标 sparse 时按
  逻辑长度处理（`docs/audit/03-fwprep-guest-gpu.md` 第 7 节 #6）。
- 镜像已存在时 `data` 会短路跳过 `ikernel`（`data.go:236-238`），但 offset 32 处必须是 `NXSB`，
  否则镜像被删并报错（`data.go:263-271`）；不要靠「建个空文件」骗过它。
- `install` 默认删掉 AEA 镜像与 `.key`；要重跑加 `-keep`。

### A.5 run 脚本与启动器设置

启动器默认执行 `bash -lc "exec /opt/idroid/run.sh"`（`Config.cs:12`、`RuntimeManager.cs:100-102`），
**不传参数、不设环境变量**，端口必须写在脚本里并与设置一致：

```sh
#!/bin/sh
# /opt/idroid/run.sh
set -eu
# guest 默认只绑 127.0.0.1（src/kernel/hostlink.cpp:316-327 的 IDROID_PANEL_BIND）
# export IDROID_PANEL_BIND=0.0.0.0     # WSL2 localhost 转发失败时再试（未验证）
exec /usr/local/bin/ikernel --root /opt/idroid/root \
  --panel-port 27042 --refresh 60 /sbin/launchd
```

```bash
chmod 0755 /opt/idroid/run.sh
```

| 启动器设置 | 填什么 | 约束 |
| --- | --- | --- |
| Runtime mode | `wsl` 或 `auto` | `Config.cs:10`；`auto` 在 ARM64 上选 wsl |
| WSL distribution | `iDroid`，或你实际的名字（如 `Ubuntu-24.04`） | `wsl -l -q` 精确匹配（`RuntimeManager.cs:82-89`） |
| Panel port | `27042`，与 `run.sh` 一致 | `Config.cs:16` |
| VM memory / CPUs | WSL 模式不使用（只给 QEMU） | `RuntimeManager.cs:74-135` |

`--panel-port 0` 关闭链路；`--refresh` 只改 Core Animation 节拍与屏幕刷新请求，**不**突破
30 FPS 上限（`src/kernel/hostlink.h:111`）。

### A.6 首启、验证与关闭

```bash
# 1. 能力探针（最便宜的门禁）：LSE / RCpc / PAuth 关钥 / 固定地址 mmap / memfd+fork+futex / seccomp 按 IP
gcc -O1 -static src/spikes/p0probe.c -o /tmp/p0probe && /tmp/p0probe
#    期望各项 ok；"PAC keys disabled: ok"；seccomp 段打印 trapped=1 且 host getpid 仍可用

# 2. rootfs 自洽
test -f /opt/idroid/root/.system-volume && test -f /opt/idroid/root/private/var/.data-volume
test -f /opt/idroid/root/sbin/launchd && test -f /opt/idroid/disks/disk0s1

# 3. 手动跑一遍（也可直接点启动器 Start）
/opt/idroid/run.sh        # 约 20 秒后 27042 开始监听（src/docs/development.md:105-106）

# 4. 面板链路（另开一个 WSL 终端；panel.py 只用标准库）
ss -ltnp | grep 27042
python3 /opt/idroid/src/tools/panel.py shot /tmp/first.png
```

Windows 侧：`Test-NetConnection 127.0.0.1 -Port 27042`；或点 `Start`，顶栏应停在 `Running`，
画面区左上角出现 `connected N fps`。

关闭：启动器 `Stop`（内部 `pkill -TERM`）→ 等 `Stopped` → 可选 `wsl --shutdown`。
不要 `wsl --terminate` 正在 boot 的实例：guest APFS 可能留脏状态，boot 期 `fsck` 行为无证据
（`docs/audit/03-fwprep-guest-gpu.md` 第 8 节 #1）。

## 2. 路径 B：x64 Windows + QEMU

### B.1 现实检查

- 纯软件模拟；只有 `-cpu max` 才带 LSE/PAuth/RCpc（`docs/audit/04-runtime-tests.md` 第 8 节第 3 条）。
- 真机基线「首启约 40 秒到 Home Screen」（`src/KNOWN-ISSUES.md:52-54`）；TCG 下无任何实测，
  **首启可能到小时级**，不能承诺可交互。
- 本仓库**没有** `runtime\qemu\start.ps1`（`windows/iDroidWin/` 下只有 `.cs` 与 `app.manifest`），
  所以启动器 QEMU 模式当前直接抛 `QEMU runtime is not provisioned: … is missing`
  （`RuntimeManager.cs:108-113`）。要么按 B.4 自己写，要么走 §5 的手动回退。

### B.2 装 QEMU 与 guest

```powershell
winget install SoftwareFreedomConservancy.QEMU
qemu-system-aarch64 --version
qemu-img create -f qcow2 C:\idroid\idroid-arm64.qcow2 80G

# 安装 arm64 Ubuntu Server（用 QEMU 自带的 edk2-aarch64-code.fd 引导）
qemu-system-aarch64 -M virt -cpu max -smp 4 -m 8192 `
  -drive if=pflash,format=raw,readonly=on,file=edk2-aarch64-code.fd `
  -drive if=pflash,format=raw,file=C:\idroid\edk2-arm-vars.fd `
  -drive file=C:\idroid\idroid-arm64.qcow2,if=virtio,format=qcow2 `
  -cdrom C:\idroid\ubuntu-24.04-live-server-arm64.iso `
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 -nographic
```

### B.3 guest 内准备

与 §A.3–§A.5 **完全相同**：同一份 `src/`、同一个 `fwprep install`、同一个 `run.sh`。
差别只在网络：guest 里没有 WSL 的 localhost 转发，端口靠 QEMU 命令行映射（B.4）。

### B.4 运行参数与 `start.ps1` 契约（未验证）

启动器只做两件事：`Start` 执行脚本；`Stop` 连 `面板端口+1000` 的 QEMU monitor 发
`system_powerdown`（`RuntimeManager.cs:204-222`）。所以脚本必须转发 host 的
`127.0.0.1:<PanelPort>` 到 guest 的 27042，并在 `127.0.0.1:<PanelPort+1000>` 暴露 monitor：

```powershell
# 放在 exe 同目录的 runtime\qemu\start.ps1（Config.cs:13 的默认相对路径），必须是前台运行
param([int]$MemoryMb = 8192, [int]$Cpus = 4, [int]$PanelPort = 27042)
& "$PSScriptRoot\qemu-system-aarch64.exe" -M virt -cpu max -smp $Cpus -m $MemoryMb `
  -drive if=pflash,format=raw,readonly=on,file="$PSScriptRoot\edk2-aarch64-code.fd" `
  -drive if=pflash,format=raw,file="$PSScriptRoot\edk2-arm-vars.fd" `
  -drive file="C:\idroid\idroid-arm64.qcow2",if=virtio,format=qcow2 `
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PanelPort-:27042" -device virtio-net-pci,netdev=n0 `
  -monitor "tcp:127.0.0.1:$($PanelPort + 1000),server,nowait" `
  -display none -serial "tcp:127.0.0.1:$($PanelPort + 1001),server,nowait"
```

启动器设置：Runtime mode `qemu`、Panel port `27042`、VM memory **8192**、VM CPUs `4`。
`RuntimeManager.cs:139-160` 靠子进程存活判断状态，脚本不要 `Start-Process` 后立刻退出。
验证与 §A.6 相同（`uname -m`、`p0probe`、`Test-NetConnection 127.0.0.1 -Port 27042`）。

## 3. 启动器必须被告知的依赖

| 依赖 | 默认值 / 位置 | 不满足的后果 | 证据 |
| --- | --- | --- | --- |
| WSL 发行版存在 | `iDroid` | `Start` 报错并列出实际发行版 | `Config.cs:11`；`RuntimeManager.cs:82-89` |
| 运行命令 | `/opt/idroid/run.sh` | `No such file` 进日志 | `Config.cs:12`；`RuntimeManager.cs:100-102` |
| `ikernel` 在 `/usr/local/bin/ikernel` | 固定路径 | `Stop` 匹配不到，15 秒后强杀 | `RuntimeManager.cs:179` |
| 面板端口一致 | `27042` | 一直 `Runtime up, waiting for panel` | `Config.cs:16`；`MainForm.cs:445-494` |
| guest 面板监听 | `127.0.0.1:27042`，boot 后约 20 秒 | Windows 侧连接被拒 | `hostlink.h:66`；`docs/development.md:105-106` |
| QEMU 脚本 | `<exe 目录>\runtime\qemu\start.ps1` | 抛「not provisioned」 | `RuntimeManager.cs:108-113` |
| QEMU monitor | `面板端口 + 1000` | 停止退化为强杀 | `RuntimeManager.cs:204-222` |
| 客户机内存 | ≥ 8192 MB | arena/进程树 OOM | `shm.cpp:27` |

启动器**不**消费：本地 IPSW 路径（只记录，`MainForm.cs:188-198`）、`panel.port` 文件（不读）、
`--refresh`（不传）、GPU/音频/传感器 socket（不存在）。
另：`Config.cs:14` 默认 `VmMemoryMb = 4096`，低于 8 GB 门槛（设置页允许 2048–12288，
`MainForm.cs:251-254`）——**部署时改成 8192**。

## 4. 验收清单

| 步骤 | 命令 / 观察 | 期望 | 强度 |
| --- | --- | --- | --- |
| 启动器协议 | `iDroidWin.exe --selftest` | exe 旁 `selftest-result.txt` 末行 `PASS` | **实测**（仓库有产物） |
| fwprep 在 Windows 编译 | `CGO_ENABLED=1 CC=gcc go build` | 约 18 MB，直接打印 usage | **实测**（写作时 18,038,119 B；源码仍有改动，尺寸会变。另有 `build/fwprep.exe`） |
| fwprep 单测 | `go test ./...` | 全过；Windows 跳过 1 个 POSIX 权限测试 | **实测**（写作时 36 passed / 1 skipped） |
| 目标 host 能力 | `/tmp/p0probe` | 各项 `ok` | 未实测 |
| `ikernel` 可跑 guest | `fwprep install` 的 disk 步骤 | `disks/disk0s1` offset 32 = `NXSB` | 未实测 |
| 到 SpringBoard | 面板收到 `IDFB`、`frames > 0` | 截图 | **未实测，无任何证据** |

## 5. 手动回退路径（不经过启动器，未验证）

```powershell
# WSL2：等价于启动器的 Start
wsl -d iDroid -- bash -lc "exec /opt/idroid/run.sh"
# 看画面 / 点一下（panel.py 只用标准库）
wsl -d iDroid -- bash -lc "python3 /opt/idroid/src/tools/panel.py shot /tmp/shot.png"
wsl -d iDroid -- bash -lc "python3 /opt/idroid/src/tools/panel.py tap 200 400"
# 停
wsl -d iDroid -- bash -lc "pkill -TERM -f /usr/local/bin/ikernel"
```

QEMU 用 B.4 那条命令直接在前台跑；先 guest 内 `poweroff` 再 Ctrl+C 更安全。
上游的 arm64 Linux Docker 路径（`docker run --platform linux/arm64 --security-opt seccomp=unconfined …`，
`src/README.md:110-121`）只能当**对照基线**：要求 arm64 宿主，x64 Windows 上不适用
（`docs/audit/02-app-build.md` 第 4 节）。

## 6. 容量与时间预算

| 项 | 数值 | 来源 |
| --- | --- | --- |
| 固件成员 | 11,435,790,353 B（≈11.4 GB） | `install.go:17-26`；`FirmwareDownloader.cs:18-23` |
| 解包后 System / cryptex | 7.8 GiB / 2.25 GiB | 同上 |
| `disk0s1` | 逻辑 128 GiB，须稀疏 | `data.go:246` |
| AEA 解密缓存 | `(NumCPU*8+32) MiB` | `image.go:62` |
| 真机基线：准备 / 首启 / 热启 | ≈2 min / ≈40 s / <1 min | `src/KNOWN-ISSUES.md:52-54` |
| WSL2（ARM64） | 无实测 | — |
| QEMU TCG | 无实测，预期放大一个数量级以上 | `docs/audit/04-runtime-tests.md` 第 8 节 |

## 7. 失败与「仅仅变慢」的分界

| 现象 | 判定 | 依据 |
| --- | --- | --- |
| `prctl(60)` 失败 / `seccomp: …` | **失败**（fatal） | `signals.cpp:317-319,707-710` |
| 宿主 seccomp 拦了 `ikernel` 的 syscall | **失败**，退出码 126 | `main.cpp:65-72` |
| 固定地址 mmap / memfd 失败 | **失败** | `shm.cpp:162-165` |
| 没装 `ikernel` 就想造盘 | **失败**（镜像缺失或非 `NXSB`） | `data.go:258-271` |
| guest 二进制未 ad-hoc 签名 | **失败**（dyld 拒载） | `docs/development.md`「Unsigned guest binaries」 |
| 无 GPU | 仅变慢（CPU 渲染） | `src/README.md:49-51` |
| 无音频 / DNS / 安装器 | 功能缺失，不阻断 boot | `scripts/install-*.sh` 的软失败 |

## 8. 明确未验证的事

1. WSL2-ARM 上 arm64 是否真的零翻译（`docs/audit/04-runtime-tests.md` 第 8 节 #6）。
2. WSL2 内核是否带 `PR_PAC_SET_ENABLED_KEYS`；必须用 `p0probe` 实测，失败即 fatal（K-10）。
3. 4 KiB 宿主页 × 16 KiB guest 语义下的 `vm`/shared cache 行为（同上 #1）。
4. WSL2 localhost 转发到 guest 的 `127.0.0.1` 监听：失败时改 `IDROID_PANEL_BIND=0.0.0.0`
   或开 `networkingMode=mirrored`（均为未验证的规避）。
5. QEMU 全链路：没有脚本、没有启动记录、没有耗时数据。
6. `fwprep install` 在真实固件上的 Windows 原生可行性：解包受符号链接权限限制，造盘必须靠
   `ikernel`（K-4、K-5）。
