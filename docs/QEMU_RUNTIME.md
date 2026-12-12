# iDroid Windows — QEMU 运行层（x64 Windows 兜底路径）

- 依据：`docs/PORTING_AUDIT.md`（结论 6/7）、`docs/WINDOWS_ARCHITECTURE.md`（E2 运行层）。
- 代码：`runtime/qemu/**`（脚本/日志）、`runtime/image/**`（OCI 与 cpio 工具）、`runtime/vm/**`（镜像产物，不入库）。
- 状态图例：**已实测** = 本机跑过并有命令输出；**已实现** = 代码在但未跑全流程；**未验证** = 缺前置条件。

---

## 1. 这个运行层负责什么

iDroid 的 `ikernel` 是静态 arm64 **Linux** 程序，依赖 `seccomp`/`SIGSYS`、`fork`、`mmap(MAP_FIXED)`、`memfd` 共享 arena、共享 `futex`、`prctl(PR_PAC_SET_ENABLED_KEYS)` 与 `/proc`（`docs/PORTING_AUDIT.md` §3.2）。Windows 内核没有这些语义，所以 x64 Windows 上唯一功能正确的做法是把**真实 Linux 内核**放进虚拟机：

```
Windows 启动器 iDroidWin.exe
  └─ powershell -File runtime\qemu\start.ps1 -MemoryMb .. -Cpus .. -PanelPort ..
       └─ qemu-system-aarch64.exe -M virt -cpu max   （TCG 全系统模拟，无硬件加速）
            └─ arm64 Linux 6.12 (Alpine virt) + iDroid rootfs
                 └─ ikernel --panel-port 27042 /sbin/launchd
       ↑ guest 27042 → 127.0.0.1:<PanelPort>（slirp hostfwd）
       ↑ QEMU monitor 127.0.0.1:<PanelPort+1000>（启动器发 system_powerdown 软关机）
```

`start.ps1` 的参数与端口布局是对 `windows/iDroidWin/RuntimeManager.cs` 的硬约定，已按该文件实现。

---

## 2. 当前真实状态（逐项，都有证据）

| 能力 | 状态 | 证据 |
| --- | --- | --- |
| 取得可用 `qemu-system-aarch64.exe`（用户级、免安装、免管理员） | **已实测** | `QEMU emulator version 11.1.4`（MSYS2 ucrt64 11.1.4-1，解包在 `runtime/qemu/vendor/msys2/`）；另有 npm 11.0.2 备份 `vendor/npm/`，输出 `QEMU emulator version 11.0.2` |
| Alpine aarch64 virt 内核 / initramfs / modloop | **已实测** | `vmlinuz-virt` 9,642,496 B sha256 `ebf299aa…`；`initramfs-virt` 8,922,335 B sha256 `0f7da92c…`；`modloop-virt` 16,412,672 B sha256 `fb554a77…`（TUNA 镜像） |
| 无显示 arm64 Linux 启动（TCG） | **已实测** | 串口：`[ 10.131920] Mounting boot media: failed.` → `initramfs emergency recovery shell launched` → `~ #` |
| 串口交互（expect 驱动） | **已实测** | `~ # uname -a` → `Linux (none) 6.12.115-0-virt #1-Alpine SMP PREEMPT_DYNAMIC 2026-11-01 10:34:06 aarch64 Linux`；`nproc` → `2`；`MemTotal: 2019392 kB` |
| iDroid 需要的 CPU 特性（LSE / PAuth） | **已实测** | `/proc/cpuinfo` Features 含 `atomics`（LSE，`KNOWN-ISSUES.md:64` 要求）与 `paca pacg`（PAuth，`kernel/signals.cpp:317` 需要），另含 `jscvt lrcpc` |
| 面板端口映射 + QEMU monitor | **已实测** | `start.ps1` 集成测试：`panel 27042 listening : True`、`monitor 28042 listening: True`；向 monitor 写 `system_powerdown` 得到 `QEMU 11.1.4 monitor - type 'help' for more information` |
| 启动器契约（`-MemoryMb -Cpus -PanelPort`，monitor=PanelPort+1000） | **已实测** | `start.ps1 -PrintOnly` 生成完整参数（见 §4.2） |
| iDroid OCI 根文件系统（不用 Docker） | **已实测** | `ghcr.io/tiann/idroid:latest` → `linux/arm64` manifest `sha256:e1ad477e…`，9 层 65,553,075 B；并行分片拉取 1083 s，逐层 sha256 校验 → `runtime/vm/idroid-rootfs.tar` 224,563,200 B / 8676 条目（6829 文件、1032 目录、877 符号链接、0 whiteout） |
| **iDroid rootfs 在 guest 内启动** | **已实测** | `rootfs_to_cpio.py` 转 cpio.gz 后 boot，guest 内是镜像自带的 Debian 12 dash：`PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"`；`/usr/local/bin/{ikernel,fwprep}` 均 `7f 45 4c 46 02 01`（ELF64 aarch64） |
| 持久 ext4 根盘（`start.ps1` 的引导目标） | **已实现，未跑完** | `install-rootfs.ps1`；Alpine initramfs 无 e2fsprogs，需 guest `apk add e2fsprogs` 后再 `mkfs.ext4`（见 §6） |
| iOS `launchd`/SpringBoard 启动 | **未验证** | 需要 iOS 固件（`fwprep install`，约 11 GB）产出 firmware root + `/sbin/launchd`；本机没有固件 |

> 关键区分：**“QEMU 能跑 arm64 Linux / iDroid 用户空间” ≠ “iDroid 能启动 iOS”**。上表只证明前者；后者仍是 `docs/WINDOWS_ARCHITECTURE.md` P7 的待办。

---

## 3. QEMU 获取：四个渠道的实测对比

全部在本机（Windows 11 x64、15.4 GB RAM、C 盘 101 GB 空闲）实测；速率是实测区间。

### 3.1 官方渠道 `qemu.weilnetz.de` —— 不可行

`winget` 与 `scoop` 最终都指向同一个 NSIS 安装包：

```powershell
winget show --id SoftwareFreedomConservancy.QEMU --exact
#   Version: 11.1.0
#   Installer Url: https://qemu.weilnetz.de/w64/2026/qemu-w64-setup-20260811.exe
#   Installer SHA256: f98a8aeb5f7faea9765b6dee28316c266cd179d80354a2fed8e50176f9a2e59f
Get-Content "$env:USERPROFILE\scoop\buckets\main\bucket\qemu.json"   # 同一个 weilnetz URL
```

实测：`qemu-w64-setup-20261205.exe` = **205,312,144 B（196 MiB）**，该主机只有 **约 11 KiB/s**（22.8 s 拿到 0.25 MiB）→ 全程 **约 5.2 小时**。仓库里的 `tools/qemu-setup.exe.part`（9,479,729 B，`MZ` 头）就是这条路上的半成品。**放弃。**

### 3.2 MSYS2 官方镜像 —— 实际主路径

MSYS2 `ucrt64` 仓库提供同源 QEMU（11.1.4-1）的 pacman 包，可直接解包，无需安装器：

```powershell
python runtime\qemu\fetch_qemu_msys2.py --dest runtime\qemu\vendor\msys2 `
    --json-out runtime\qemu\logs\qemu-fetch.json
```

实测速率（同一机器同一时段，Range 取前 4 MiB）：

| 镜像 | 速率 |
| --- | --- |
| `mirrors.tuna.tsinghua.edu.cn/msys2/mingw/ucrt64/` | **2.4–4.8 MiB/s**（qemu 包 58.4 MiB ≈ 15 s） |
| `mirror.sjtu.edu.cn/msys2/mingw/ucrt64/` | 2.5 MiB/s |
| `mirrors.ustc.edu.cn/msys2/mingw/ucrt64/` | 2.6 MiB/s |
| `repo.msys2.org/mingw/ucrt64/` | 兜底 |

包元数据来自 `ucrt64.db`（pacman 的 zstd tar，CPython 3.14 的 `compression.zstd` 直接读），因此 `SHA256SUM`/`CSIZE` 可逐包校验：

```
[msys2] https://mirrors.tuna.tsinghua.edu.cn/msys2/mingw/ucrt64/ ok: 3990 packages, 3990 file lists, 2.0s
[msys2] mingw-w64-ucrt-x86_64-qemu 58.4 MiB
[msys2] mingw-w64-ucrt-x86_64-qemu-common 5.8 MiB
[msys2] mingw-w64-ucrt-x86_64-qemu-image-util 712.2 KiB
```

**两个必须知道的坑（都实测踩过）：**

1. **`-L` 数据目录**。解包树的 QEMU 找不到自己的 `share/qemu`，而 `-M virt` 默认又创建带 option ROM 的 PCI 网卡 → 启动即 `failed to find romfile "efi-virtio.rom"`。
   解决：显式 `-L <…>\ucrt64\share\qemu`，并用 **MMIO 网卡** `-device virtio-net-device`（无需 ROM）。本仓库三个脚本都这样构造。
2. **SDL3 是动态加载的**。它不在 PE 导入表里；缺失时 `--version` 会弹 Windows 加载器模态框 “Failed loading SDL3 library.”，看起来像卡死。`fetch_qemu_msys2.py` 的 `DYNAMIC_RUNTIME_PACKAGES` 固定包含 `mingw-w64-ucrt-x86_64-sdl3`；无显示运行再配 `-nographic`。

### 3.3 npm 自包含包 —— 可用备选（已实测）

`registry.npmjs.org/qemu-portable-win32-x64@0.2.1`（自带 `bin/*.dll` 与 `share/qemu`）：

```powershell
node tools\dl.js https://registry.npmjs.org/qemu-portable-win32-x64/-/qemu-portable-win32-x64-0.2.1.tgz runtime\qemu\vendor\qemu-portable-win32-x64-0.2.1.tgz
tar -xzf runtime\qemu\vendor\qemu-portable-win32-x64-0.2.1.tgz -C runtime\qemu\vendor\npm
```

实测：**90,162,384 B，114 s，峰值 1.3 MiB/s**，sha512 与 registry 元数据一致；`--version` → `QEMU emulator version 11.0.2`。`build-info.json` 记录 `--enable-slirp`、`--disable-gtk --disable-sdl`、`configureArgs` 与源码包 sha256。
**这是第三方 repack**，仅作镜像不可用时的备选；主路径仍是 §3.2 的官方镜像。

### 3.4 GitHub 非官方构建 —— 能拿到但太慢

`xpack-dev-tools/qemu-arm-xpack@v9.2.4-1` 的 `xpack-qemu-arm-9.2.4-1-win32-x64.zip`（40.8 MiB，单文件自包含）：

实测：起步 71 KiB/s（`release-assets.githubusercontent.com`），持续降到 **约 7 KiB/s**，11 分钟只到 4.8 MiB（11.8%）→ 全程约 100 分钟。**已中止。**

### 3.5 结论

| 渠道 | 体积 | 实测速率 | 预计耗时 | 采用 |
| --- | --- | --- | --- | --- |
| weilnetz（winget/scoop 源） | 196 MiB | 11 KiB/s | ~5.2 h | 否 |
| **MSYS2 镜像（TUNA/SJTU/USTC）** | 58 MiB + 依赖 | **2.4–4.8 MiB/s** | **~1–3 min** | **是（主路径）** |
| npm 自包含包 | 90 MiB | 峰值 1.3 MiB/s | 114 s | 备选（已实测可用） |
| GitHub xpack | 40.8 MiB | 7–71 KiB/s | ~100 min | 否 |

---

## 4. 文件与用法

```
runtime/
├─ image/
│  ├─ oci.py                 # 零依赖 OCI 拉取 + 分层展开（whiteout/symlink/hardlink/mode），并行分片
│  └─ rootfs_to_cpio.py      # rootfs tar → newc cpio.gz（RAM 根，无需 ext4）
├─ qemu/
│  ├─ provision.ps1          # host 检查 → QEMU → Alpine → OCI rootfs → 数据盘 → JSON 汇总
│  ├─ start.ps1              # 启动器接口（-MemoryMb -Cpus -PanelPort；monitor=PanelPort+1000）
│  ├─ boot-test.ps1          # 无显示启动 + 串口 expect + transcript 证据
│  ├─ install-rootfs.ps1     # guest 内 mkfs.ext4 + 展开 rootfs → runtime/vm/idroid-root.img
│  ├─ fetch_qemu_msys2.py    # MSYS2 包解析/下载/解包 + PE 导入闭包 + 动态依赖(SDL3)
│  ├─ fetch_alpine.py        # Alpine netboot 三件套（多镜像回退）
│  ├─ expect_serial.py       # 串口 expect 驱动（边收边写 transcript）
│  ├─ qemu-common.ps1        # QEMU 定位 / --version 校验 / qemu-img / 参数转义
│  ├─ vendor/                # 解包后的 QEMU（不入库）
│  └─ logs/                  # provision/start/boot/expect/http 日志 + 串口 transcript
└─ vm/                       # 内核、initramfs、modloop、rootfs tar/cpio、磁盘镜像（不入库）
```

### 4.1 `provision.ps1`

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1
# 跳过已完成项 / 强制重下
... -SkipQemu   ... -SkipAlpine   ... -SkipImage   ... -Force
```

- 每步落到 JSON：`steps[].{name,ok,detail,command,artifacts}`；host/qemu/alpine/rootfs 任一失败 → `"ok": false` 且 **exit 1**，绝不“看起来成功”。
- 只用用户级目录（`runtime/qemu/vendor`、`runtime/vm`），不写 Program Files、不改注册表、不需要管理员。
- 前置检查 Python（需 `compression.zstd`，即 CPython ≥ 3.14）并给可执行修复提示。

实测（rootfs 还没下载完时跑的一次，故意让 rootfs 失败）：

```
[ok    ] host - python 3.14.10 with zstd; Microsoft Windows NT 10.0.26300.0
[ok    ] qemu - QEMU emulator version 11.1.4
[ok    ] vmlinuz-virt 9,642,496 bytes sha256=ebf299aa6829b151...
[ok    ] initramfs-virt 8,922,335 bytes sha256=0f7da92ca19e6b87...
[ok    ] modloop-virt 16,412,672 bytes sha256=fb554a7704d5abbb...
[ok    ] alpine - v3.22 virt kernel+initramfs
[FAILED] rootfs - skipped (-SkipImage); existing tar re-used
[ok    ] datadisk - 8 GiB qcow2 via ...\qemu-img.exe
NOT PROVISIONED - failed steps: rootfs          (exit 1)
```

### 4.2 `start.ps1`（启动器契约）

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File <repo>\runtime\qemu\start.ps1 `
    -MemoryMb 4096 -Cpus 4 -PanelPort 27042
```

实测 `-PrintOnly`（片段）：

```json
{
  "ok": true, "stage": "launch",
  "qemu_version": "QEMU emulator version 11.1.4",
  "panel_port": 27042, "monitor_port": 28042,
  "cmdline": "console=ttyAMA0 loglevel=6 root=/dev/vda rw rootwait init=/sbin/init",
  "qemu_args": "-M virt -cpu max -smp 4 -m 4096 -nographic -no-reboot -monitor tcp:127.0.0.1:28042,server=on,wait=off -serial \"file:...serial-....log\" -D \"...qemu-....log\" -L \"...ucrt64\\share\\qemu\" -kernel \"...vmlinuz-virt\" -initrd \"...initramfs-virt\" -drive \"file=...idroid-root.img,format=raw,if=virtio,cache=writeback\" -netdev \"user,id=net0,hostfwd=tcp:127.0.0.1:27042-:27042\" -device virtio-net-device,netdev=net0 -append \"console=ttyAMA0 loglevel=6 root=/dev/vda rw rootwait init=/sbin/init\""
}
```

- 未准备时明确报错并给可执行修复（exit 1）：
  `"error": "iDroid rootfs disk image missing: …runtime\\vm\\idroid-root.img", "fix": "run runtime\\qemu\\provision.ps1, then runtime\\qemu\\install-rootfs.ps1 …"`
- 启动前检查面板端口与 monitor 端口是否被占用。
- 启动后 30 s 内 QEMU 若退出 → exit 3 并打印 stderr，不让启动器把死进程当 Running。
- 串口写文件而非 stdio，启动器管道保持干净。
- `system_powerdown` 一定能到 monitor（实测回显）；是否真关机取决于 guest 的 init 是否处理 ACPI。空 root 盘时不会，需要启动器 15 s 超时兜底。

### 4.3 `boot-test.ps1`（证据生成）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\boot-test.ps1 `
    -TimeOutSeconds 90 -Command 'uname -a; nproc; head -3 /proc/meminfo'
```

产出 `logs/serial-boot-<ts>.log`（原始字节）+ `.txt`（去 ANSI）+ `boot-test-<ts>.json` + `expect-<ts>.json`。`ok: true` 只在真的匹配到 prompt 时出现，否则 exit 2。
`-Command` 用分号分隔（`powershell.exe -File` 会把逗号数组压成一个 token，脚本里对两种形式都做了兼容）。

### 4.4 `install-rootfs.ps1`（tar → 持久 ext4 根盘）

宿主没有 `mkfs.ext4`，NTFS 也无法忠实表达 Linux rootfs，所以在 VM 内完成：qemu-img 建 raw 盘 → 启 Alpine initramfs（`ip=dhcp`，宿主以 `10.0.2.2:<HttpPort>` 提供 `runtime/vm`）→ guest 内 `apk add e2fsprogs`（若缺）→ `mkfs.ext4 /dev/vda` → `mount` → `wget | tar -x -C /mnt` → 校验 → `poweroff`。
判定依据 transcript：`IDROID-INSTALL-BEGIN/END`、`IDROID-ROOTFS-LOOKS-OK`，出现 `mount failed` 即失败。

**实测细节**：解包 `initramfs-virt`（gzip cpio，解压 23.8 MB / 287 条目）确认它只带 `busybox`、`apk`、`kmod`、`sh`、`nlplug-findfs`、`ssl_client`——**没有 `mkfs.ext4`**。所以该步骤依赖 guest 通过 slirp 装 `e2fsprogs`；装不上就失败并留 transcript。

### 4.5 `rootfs_to_cpio.py`（无需 ext4 的 RAM 根）

```powershell
python runtime\image\rootfs_to_cpio.py --tar runtime\vm\idroid-rootfs.tar --out runtime\vm\idroid-rootfs.cpio.gz
```

把 rootfs tar 转成内核可直接消费的 `newc` cpio.gz（保留 symlink/mode/uid/gid/mtime；hardlink 展开为独立文件；device node 跳过）。配合 `-kernel vmlinuz-virt -initrd idroid-rootfs.cpio.gz -append "console=ttyAMA0 rdinit=/bin/sh"`，**不需要块文件系统**就能起 iDroid 用户空间（root 在内存，写入不持久）。
实现注意：`newc` 头的 6 字节 magic `070701` **不能零填充**，其他字段必须 8 位十六进制；写错会得到 `Initramfs unpacking failed: no cpio magic`。

### 4.6 `runtime/image/oci.py`（共享核心，零依赖）

```powershell
python runtime\image\oci.py selftest
python runtime\image\oci.py inspect --ref ghcr.io/tiann/idroid:latest
python runtime\image\oci.py pull --ref ghcr.io/tiann/idroid:latest --out runtime\vm\idroid-rootfs.tar
python runtime\image\oci.py pull --ref ... --out <dir> --format dir
```

- 只用标准库：`urllib`（匿名 bearer token）、`hashlib`、`tarfile`、`gzip`、`compression.zstd`（3.14+）。
- 校验：manifest digest、每层 blob sha256、合成后的 rootfs。
- 语义：OCI whiteout `.wh.<name>`、opaque `.wh..wh..opq`、symlink、hardlink、mode/mtime/uid/gid；拒绝绝对路径与 `..` 穿越；device node 跳过并计数。
- **并行分片下载**：ghcr 在本网络单连接只有 10–30 KiB/s；4 路 Range 实测聚合 **120–180 KiB/s**（层 2 的 32 MiB 从 &gt;50 min 降到约 8 min）。分片可断点续传，最后整体 sha256 校验。
- `selftest` 覆盖 13 项断言（whiteout/opaque/覆盖/穿越拒绝/mode/symlink/hardlink/dir 输出），本机全 PASS。

---

## 5. 资源需求

| 项 | 值 | 说明 |
| --- | --- | --- |
| 宿主磁盘 | **约 6–8 GB** | MSYS2 解包树实测 **2.9 GB**；npm 备份约 1.2 GB；`runtime/vm` 的 rootfs tar 224 MB + cpio.gz 67 MB + 8 GiB 稀疏根盘 + qcow2 数据盘 |
| 宿主内存 | 建议 ≥ 8 GB | VM 4 GB + QEMU/TCG 代码缓存 1–2 GB |
| 客户机内存 | `-MemoryMb`，默认 4096 | iDroid 需要 8 GiB `memfd` arena 的**地址空间**；实机 4 GB 可启动，多 daemon 建议 6–8 GB。RAM 根模式还要容纳 rootfs（cpio 解压后约 200 MB+） |
| vCPU | `-Cpus`，默认 4 | TCG 下每个 vCPU 是宿主线程，物理核数以内 |
| 网络 | 仅准备阶段 | 运行期面板链路走本机回环（slirp hostfwd），不需要外网 |

---

## 6. 阻塞与未验证（诚实清单）

1. **持久 ext4 根盘尚未产出**：`install-rootfs.ps1` 已实现但没跑完；根因是 Alpine initramfs 不含 e2fsprogs（需 guest 联网 `apk add`）。替代路径**已实测可行**：cpio RAM 根直接从内存起 iDroid 用户空间。`start.ps1` 仍要求 ext4 镜像，所以在 `runtime/vm/idroid-root.img` 出现前它会按设计拒绝启动。
2. **iOS 侧完全未验证**：iDroid 的 Linux 用户空间（Debian 12 + `ikernel`/`fwprep`）已经在 QEMU 里跑起来，但 `/sbin/launchd`、dyld shared cache 等来自 **iOS 固件**，需要先 `fwprep install`（约 11 GB 固件），本机没有。`docs/WINDOWS_ARCHITECTURE.md` P7 的验收（面板首帧、`home-ready`、截图）都还没有证据。
3. **ACPI 关机依赖 guest init**：`system_powerdown` 到 monitor 是确定的（实测回显），但只有 guest 的 init 处理电源键才真正关机；空 root 盘时需要启动器超时兜底。
4. **第三方备选包的供应链**：npm 的 `qemu-portable-win32-x64` 是可用的 repack，但非官方渠道；主路径固定用 MSYS2 官方镜像 + 逐包 sha256。

---

## 7. 性能声明（必须随发布一起说）

- 这是 **QEMU TCG 全系统模拟**：每条 guest 指令由宿主翻译执行，没有硬件加速（x64 宿主的 WHPX 不能加速 arm64 guest）。
- 实测：内核引导到 Alpine initramfs shell 约 **9.6–13.5 s**（2 vCPU / 2 GB）；iDroid cpio 根从启动到 dash 提示符约 **8 s**；交互式 shell 命令响应正常（`uname`/`ls`/`/proc` 读取秒级）。
- cpio RAM 根解压 67 MB 需要额外几秒与约 200 MB 内存。
- **尚未测量** iDroid 自身启动：`ikernel` 要映射 dyld shared cache、fork 上百个 daemon，TCG 下可能是几分钟到数小时（`PORTING_AUDIT.md` §8 最高风险）。在真实测量之前**不承诺 x64 + TCG 达到可交互速度**。
- ARM64 Windows 应优先 WSL2 原生 arm64（`WINDOWS_ARCHITECTURE.md` E1）；本运行层是 x64 兜底。

---

## 8. 复现命令（最短路径）

```powershell
# 0) Windows 10/11 x64，Python >= 3.14（compression.zstd）
python -c "from compression import zstd; print('ok')"

# 1) 准备（QEMU + Alpine + iDroid rootfs + 数据盘）
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1

# 2) 证据 A：Alpine 内核串口启动 + guest 命令
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\boot-test.ps1 `
    -TimeOutSeconds 90 -Command 'uname -a; nproc; head -3 /proc/meminfo'

# 3) 证据 B：iDroid rootfs 直接起（RAM 根，无需 ext4）
python runtime\image\rootfs_to_cpio.py --tar runtime\vm\idroid-rootfs.tar --out runtime\vm\idroid-rootfs.cpio.gz
#   然后用 §10 的 qemu 命令行（-initrd idroid-rootfs.cpio.gz -append "console=ttyAMA0 rdinit=/bin/sh"）

# 4) 持久根盘（一次性，需要 guest 联网装 e2fsprogs）
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\install-rootfs.ps1

# 5) 按启动器契约启动（面板 27042，monitor 28042）
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\start.ps1 `
    -MemoryMb 4096 -Cpus 4 -PanelPort 27042
```

---

## 9. 移植相关的额外结论

- **CPU 特性满足**：`-cpu max` 暴露 `atomics`(LSE) + `paca/pacg`(PAuth) + `jscvt/lrcpc`，正是 `PORTING_AUDIT.md` §3.3 要求的组合；内核 6.12 ≥ 5.13，满足 `prctl(PR_PAC_SET_ENABLED_KEYS)`。
- **镜像内容与架构文档一致**：`/usr/local/bin/ikernel`、`/usr/local/bin/fwprep`、`/opt/idroid/tools/panel.py`、`/opt/idroid/docker/{entrypoint.sh,fetch-firmware.py,web-panel.py}`——即 `WINDOWS_ARCHITECTURE.md` §4.2 描述的 Linux 运行层镜像。
- **面板链路仍是唯一显示路径**：本运行层只做 slirp hostfwd（guest 27042 → 宿主），没有 GPU 零拷贝路径。

---

## 10. iDroid rootfs 在 QEMU 内的实测 transcript

宿主命令：

```powershell
qemu-system-aarch64.exe -M virt -cpu max -smp 2 -m 3072 -nographic -no-reboot -monitor none `
  -serial tcp:127.0.0.1:4590,server=on,wait=off -L "...\ucrt64\share\qemu" `
  -kernel runtime\vm\vmlinuz-virt -initrd runtime\vm\idroid-rootfs.cpio.gz `
  -append "console=ttyAMA0 loglevel=4 rdinit=/bin/sh"
```

guest 串口（`runtime/qemu/logs/serial-idroid-rootfs.txt`，iDroid 镜像自带的 dash，不是 busybox）：

```
/bin/sh: 0: can't access tty; job control turned off
# cat /etc/os-release
PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
# uname -a
Linux (none) 6.12.115-0-virt #1-Alpine SMP PREEMPT_DYNAMIC 2026-11-01 10:34:06 aarch64 GNU/Linux
# ls /
bin  boot  dev  etc  home  lib  media  mnt  opt  proc  root  run  sbin  srv  sys  tmp  usr  var
# ls /usr/local/bin
fwprep   ikernel
# ls -l /usr/local/bin
-rwxr-xr-x 1 root root 7403544 Dec 11 13:36 fwprep
-rwxr-xr-x 1 root root 1425832 Dec 11 14:14 ikernel
# od -An -tx1 -N6 /usr/local/bin/ikernel; od -An -tx1 -N6 /usr/local/bin/fwprep
 7f 45 4c 46 02 01
 7f 45 4c 46 02 01          <- ELF64 little-endian = arm64
# ls /opt/idroid
docker  tools
# ls /opt/idroid/docker /opt/idroid/tools
entrypoint.sh  fetch-firmware.py  web-panel.py    panel.py
```

边界：`/sbin/launchd` 不存在（它来自 iOS 固件，需 `fwprep install`），因此**尚未**执行 `ikernel --root … /sbin/launchd`。

---

## 11. 其它实测输出（可复查）

```
# QEMU
QEMU emulator version 11.1.4
Copyright (c) 2003-2026 Fabrice Bellard and the QEMU Project developers

# Alpine 串口（logs/serial-boot-20261212-010831.txt 摘要）
[   10.131920] Mounting boot media: failed.
initramfs emergency recovery shell launched. Type 'exit' to continue boot
~ # uname -a
Linux (none) 6.12.115-0-virt #1-Alpine SMP PREEMPT_DYNAMIC 2026-11-01 10:34:06 aarch64 Linux
~ # nproc
2
~ # head -3 /proc/meminfo
MemTotal:        2019392 kB
~ # grep -m1 Features /proc/cpuinfo
Features : fp asimd evtstrm aes pmull sha1 sha2 crc32 atomics fphp ... jscvt ... lrcpc ...
           paca pacg ... (LSE 与 PAuth 均在)

# start.ps1 集成测试
panel 27042 listening : True
monitor 28042 listening: True
monitor said: QEMU 11.1.4 monitor - type 'help' for more information
serial log: runtime/qemu/logs/serial-20261212-010517.log (1547 bytes)

# oci.py 拉取汇总
"layers": 9, "files": 6829, "dirs": 1032, "symlinks": 877, "whiteouts": 0,
"elapsed_seconds": 1083.3, "output_bytes": 224563200, "ok": true
```

全部日志在 `runtime/qemu/logs/`；`runtime/vm/` 与 `runtime/qemu/vendor/` 是产物目录（约 6–8 GB），带自忽略 `.gitignore`，不随源码提交。
