# iDroid Windows 移植架构

- 依据：`docs/PORTING_AUDIT.md` 与 `docs/audit/01-04`（commit `45d4d35`）。
- 目标：在 Windows 10/11 上双击启动，运行 iDroid 支持的 iOS 用户空间，尽可能到达 SpringBoard。
- 非目标：把 `ikernel` 重写成 Win32 内核；用 QEMU 用户态“假装” Linux；把 CPU 模拟、Linux syscall 兼容、Windows API 兼容混为一谈。

## 1. 约束（由源码证据决定，不是偏好）

1. `ikernel` 是静态 arm64 **Linux** 程序，依赖 `seccomp`/`SIGSYS`、`fork`、`mmap(MAP_FIXED)`、`memfd`、共享 `futex`、`prctl(PR_PAC_SET_ENABLED_KEYS)`、`/proc`（`docs/PORTING_AUDIT.md` §1、§3.2）。
2. iOS 用户态是 arm64e，含 LSE 原子指令和 PAC；官方明确 LSE 不做软件模拟（`KNOWN-ISSUES.md:64`），PAuth 需要 Linux 5.13+ 的 `prctl(60)`（`kernel/signals.cpp:317`）。
3. 每个 iOS 进程 = 一个 Linux `fork`，共享 8 GiB `memfd` arena 的同一虚拟地址（`kernel/proc.cpp:53`、`kernel/shm.cpp:161-171`）。
4. 面板/音频通过固定 TCP 协议暴露（`kernel/hostlink.h:8-59`），与前端语言无关。
5. 固件准备 `fwprep install` 的最后一步会 `exec ikernel` 跑 `/sbin/newfs_apfs`（`tools/fwprep/data.go:258-261`）。

第 1-3 条合起来意味着：**任何“Windows 原生跑 ikernel”的方案都必须自带一个 Linux 内核语义层**。与其在 Win32 上重建 fork/seccomp/memfd，不如把真实的 Linux 内核放进运行层。这不是绕过问题，而是选择正确的抽象边界。

## 2. 方案比较

评分 1-5，5 最好。“代码复用”指不改 `ikernel`/`fwprep` 核心逻辑的比例。

| 方案 | 开发难度 | 性能 | 代码复用 | 稳定性 | 维护成本 | 功能完整度 | 结论 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **A. Windows 原生 ikernel + QEMU 用户态 ARM64** | 5（极高） | 2 | 1 | 1 | 5 | 1 | **否决**：qemu-user 的 `svc` 在 QEMU 内被解码，seccomp 看到的是 QEMU 的 PC；`prctl(60)`/`fork`/`/proc` 语义全错位 |
| **B. Windows + WSL2 + Linux ARM64** | 2 | 4-5（仅 ARM64 Windows） | 5 | 4 | 2 | 4 | **采纳为 ARM64 Windows 主路径**：WSL2 在 ARM64 上原生执行 arm64 Linux；在 x64 上 WSL2 是 x86_64，无法原生跑 arm64 |
| **C. Windows + QEMU 完整 ARM64 Linux VM** | 3 | 1-2（TCG） | 5 | 3 | 2 | 4 | **采纳为 x64 Windows 兜底路径**：真实 Linux 内核，功能语义正确；纯软件模拟，慢 |
| **D. Windows 原生兼容层，逐步替换 Linux syscall** | 5（极高） | 4 | 2 | 2 | 5 | 2 | **否决**：等于重写 XNU 替身的进程/内存/IPC 模型，且 `fork` 无等价物 |
| **E. 混合：Windows 前端 + Linux 兼容运行层 + ARM64 模拟器** | 2 | 2-5（取决于宿主） | 5 | 4 | 2 | 4 | **最终选择**：把 B 与 C 统一在一个启动器下，按宿主能力选择运行层 |

**为什么是 E**：
- 它保留 `ikernel` 的原始设计（真实 Linux 内核、真实 fork、真实 seccomp），不需要删除或伪造任何核心功能；
- 它把“Windows 兼容”限制在**前端与生命周期管理**，这是可以可靠实现的；
- ARM64 Windows 上零指令翻译（WSL2 原生 arm64），x64 Windows 上以 QEMU 全系统 TCG 保证功能可用性；
- 同一套启动器/配置/日志/固件管理可同时服务两种运行层，后续可平滑增加“远程 arm64 主机”模式。

**明确不承诺**：x64 + TCG 达到可用交互速度；GPU 硬件加速；音频/传感器/相机完整对等；把 QEMU 的“能启动”说成“iOS 图形功能全部支持”。

## 3. 目标架构

```
┌──────────────────────────────────────────────────────────────┐
│ iDroidWin.exe（Windows 原生，.NET/WinForms）                  │
│  启动/停止 · 固件管理 · 配置 · 日志 · 状态 · 错误报告          │
│  面板客户端：TCP 27042 → RGBA 帧 → 窗口；鼠标/键盘 → IDTC/IDKY │
└───────────────┬──────────────────────────────────────────────┘
                │ 本地回环 / 进程监督
┌───────────────▼──────────────────────────────────────────────┐
│ 运行层（二选一，由启动器探测）                                 │
│  E1: WSL2 arm64（ARM64 Windows）—— 原生 arm64 Linux，无翻译   │
│  E2: QEMU system aarch64（x64 Windows）—— TCG 全系统模拟       │
│      └─ Linux kernel ≥5.13 + arm64 userland                   │
│           └─ ikernel --root … --panel-port 27042 /sbin/launchd│
│                └─ iOS launchd → backboardd → SpringBoard       │
└──────────────────────────────────────────────────────────────┘
```

层次边界：
- **Windows 主机层**：窗口、DPI、输入、配置、日志、进程/VM 生命周期、固件下载与校验。
- **Linux 运行层**：真实内核、`ikernel`、`fwprep data`、iOS 进程树。
- **ARM64 指令层**：E1 无模拟；E2 由 QEMU TCG 模拟（含 LSE/PAuth 指令）。
- **iOS 用户空间层**：未修改的固件与 daemon。

**不要把三层混为一谈**：E2 里“QEMU 能模拟 ARM64 指令”不等于“Linux syscall 兼容”，更不等于“Windows API 兼容”。本架构只在 E2 使用指令模拟；syscall 由 VM 内的真实 Linux 内核提供；Windows API 只出现在启动器里。

## 4. 组件设计

### 4.1 启动器 `iDroidWin.exe`
- .NET 10 WinForms，单文件发布；无管理员权限要求（WSL2 安装/Developer Mode 除外）。
- 页面：主页（状态、启动/停止）、固件（选择 IPSW / 下载 / 校验）、设置（内存、端口、刷新率、旋转、缩放、运行模式）、日志、关于。错误报告 ZIP 是后续项，当前以日志文件夹代替。
- 配置：`%LOCALAPPDATA%\iDroidWin\config.json`；测试可用 `IDROIDWIN_DATA` 重定向；数据：`%LOCALAPPDATA%\iDroidWin\{firmware,root,logs}`。
- 状态机：`Stopped → Preparing → Starting → Running → Stopping → Stopped/Failed`，所有转换写日志。
- 错误报告（后续）：收集最近日志、宿主信息（OS 版本、架构、WSL/QEMU 版本、内存、磁盘）、导出 zip。

### 4.2 运行层管理
- **E1（ARM64 Windows）**
  - 检测 `wsl.exe` 与 `idroid` 发行版；未安装时给出明确的安装/导入步骤（不静默执行系统级安装）。
  - 发行版内运行 `idroid-run` 脚本：校验 rootfs → 可选 `fwprep data` → `exec ikernel … /sbin/launchd`。
  - 面板端口通过 WSL2 的 localhost 转发访问（WSL2 默认支持）。
- **E2（x64 Windows）**
  - 已提供 `runtime\qemu\provision.ps1`（QEMU/Alpine 依赖）与 `runtime\qemu\start-idroid.ps1`（启动已准备的 ext4 根盘、转发 27042/27043、暴露 QEMU monitor）。
  - 2026-12-12 在本机实测：QEMU 11.1.4 TCG → Alpine 6.12.115 arm64 → Debian 12 arm64 → fwprep install → iOS launchd → 面板链路 → **Windows 启动器显示真实 iOS 启动画面（Apple logo，1170×2532）**；SpringBoard/runningboardd/backboardd 已 spawn，但主屏幕尚未出现（停在启动画面）。修复点：panel link 绑 `0.0.0.0`，guest eth0 在 initramfs 里配置。详见 `docs/WINDOWS_RUNTIME_EVIDENCE.md`。
  - 退出时先 `system_powerdown`/串口 `poweroff`，超时再终止，避免磁盘损坏。
- **远程模式（可选）**：配置 `host:port`，直接连接远端面板链路；用于 ARM64 服务器/手机。

### 4.3 面板客户端
- 直连 TCP 27042，不依赖 Python/Pillow。
- 解析 `IDFB/IDPW/IDSR`；把 RGBA8 画到 32bpp DIB，StretchBlt 到窗口（保持宽高比，黑边）。
- 输入：鼠标按下/移动/抬起 → `IDTC`（归一化坐标）；滚轮 → `IDCR`；键盘 → `IDKY`（HID usage）；时间戳 → `IDTM`（`QueryPerformanceCounter` 转纳秒，尽力对齐 `CLOCK_MONOTONIC`）。
- 显示：窗口化/全屏、DPI 感知、旋转（0/90/180/270）、缩放策略；关闭时先发断开并等待运行层停止。
- 音频（后续）：第二个端口 27043，`IDAU` + PCM → WASAPI；首版可明确标注“无音频”。

### 4.4 固件管线
- 下载：按 `docker/fetch-firmware.py` 的同一组 URL/大小做 HTTP Range 断点续传（3 个成员，约 11 GB），校验长度；可选完整 IPSW。
- 准备：优先调用 Windows 原生 `fwprep.exe` 完成 `install`（除 `data` 外）；`data` 在运行层内执行，或复用已存在的 `disks/disk0s1`。
- 兼容：保留 `fwprep` 的 `install/cache/registry/data/job` CLI 语义，不另造一套固件格式。

### 4.5 平台抽象层（宿主侧）
在启动器/工具层定义接口，**不**假装能抽象 `ikernel` 的内核语义。当前实现是具体类（`RuntimeManager`、`PanelClient`、`FirmwareDownloader`）+ 一个进程内模拟服务器的 `--selftest`；下列接口是下一轮重构目标，尚未落地：
- `IRuntime`：`Prepare/Start/Stop/Status/Logs`；实现 `WslRuntime`、`QemuRuntime`、`RemoteRuntime`。
- `IPanelSource`：`Connect/ReadFrame/SendInput`；实现 `TcpPanelSource`、`MockPanelSource`（测试）。
- `IFirmwareStore`：`Download/Verify/Prepare`。
- `IProcessSupervisor`：启动、健康检查、优雅停止、崩溃重启策略。
- 每个接口配单元测试；`MockPanelSource` 让 UI 与协议解析在没有 iOS 的情况下可测。

## 5. 分阶段实施与验收

| 阶段 | 内容 | x64 Windows 可验证 | 验收证据 |
| --- | --- | --- | --- |
| P0 | 审计、架构、任务清单 | 是 | 本文档 + `PORTING_AUDIT.md` |
| P1 | `fwprep` Windows 编译/测试 | 是 | `go build`/`go test` 输出；EXE |
| P2 | 启动器 UI + 配置 + 日志 | 是 | 截图/自动化 UI 冒烟 |
| P3 | 面板客户端 + 模拟服务器 | 是 | 模拟帧显示、输入回环测试 |
| P4 | 运行层 E1（WSL2 arm64） | 仅 ARM64 Windows | `uname -m`=aarch64；ikernel 启动日志 |
| P5 | 运行层 E2（QEMU TCG） | 是（慢） | QEMU 串口日志；Linux 启动；ikernel 启动 |
| P6 | 固件下载/准备 | 是（下载+部分准备） | 文件长度/哈希；`fwprep install` 日志 |
| P7 | iOS 启动到 launchd/SpringBoard | 仅运行层内 | 面板首帧、`home-ready`、截图 |
| P8 | 输入/音频/安装 IPA | 视运行层 | 交互录屏/日志 |
| P9 | 打包、依赖引导、错误报告 | 是 | 安装包 + 使用说明 |

**验收分级**：`已实现`（代码在）、`已编译`（产物在）、`已测试`（有命令与输出）、`未验证`（缺硬件/固件）、`不可行`（有证据）。任何“启动成功”必须附运行层日志 + 面板帧或截图，不能只凭进程存活。

## 6. 风险与缓解

| 风险 | 影响 | 缓解 |
| --- | --- | --- |
| x64 TCG 过慢 | 无法交互 | 明确标注实验性；提供远程 arm64 模式；测量并公开耗时 |
| WSL2 内核缺 PAC prctl | ikernel 启动 fatal | 启动前探测 `prctl(60)`；给出内核升级指引；E2 使用自建内核 |
| WSL2 未安装/版本旧 | E1 不可用 | 启动器检测并给分步引导，不静默改系统 |
| 符号链接权限 | 原生 `fwprep install` 失败 | 优先在 WSL/VM 内准备；或要求 Developer Mode |
| 面板 30 FPS 上限 | 体验受限 | 首版接受；GPU 零拷贝路径作为后续独立项目 |
| NTFS 大小写/非法字符 | 解包失败 | rootfs 放在 WSL ext4/VM 磁盘，不放 NTFS |
| 固件 11 GB 下载 | 首次体验差 | 断点续传、进度、可复用本地 IPSW |

## 7. 与“原版兼容性”的边界

- 运行层内使用的 `ikernel`、`fwprep`、guest 组件与上游同一份代码；Windows 改动仅在宿主工具与启动器。
- 不删除、不空实现任何 iOS 内核功能；不支持的能力（GPU/音频/传感器）在 UI 中明确标注为“未实现/不可用”，而不是伪造成功。
- 上游 Android 路径必须保持可构建：`windows-port` 分支的改动不触碰 `kernel/` 与 `app/`；`fwprep` 的 Unix 实现保留在 `_unix.go` 文件中。
