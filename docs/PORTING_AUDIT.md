# iDroid Windows 移植审计报告

- 对象：`https://github.com/tiann/iDroid`，commit `45d4d3555579f8559c50af30fed0b27c101c5cef`（`Known issues and the bug form name v0.5 (#531)`，2026-12-11）。
- 审计分支：`windows-port`（从上游 `main` 的该提交创建；审计结论以 `45d4d35` 为准）。
- 详细分模块证据：`docs/audit/01-kernel.md`、`02-app-build.md`、`03-fwprep-guest-gpu.md`、`04-runtime-tests.md`。
- 状态图例：**已验证** = 本机实际运行/测试通过；**已编译** = 产生产物但未做功能验证；**已审计** = 代码与文档证据充分，未实测；**不可行** = 现有机制下没有可靠实现路径；**未实现** = 尚未开始。

## 1. 结论先行

1. **iDroid 不是模拟器，也不做指令翻译。** 它把未修改的 iOS（arm64e）用户态直接跑在手机 CPU 上，用一个用户态程序 `ikernel` 顶替 XNU：映射 dyld shared cache、`dyld` 和目标 Mach-O，然后把 guest 的 `svc #0x80` 接管为 BSD/Mach/IOKit 调用。没有 CPU 模拟，也没有 hypervisor（`README.md:22-27`、`docs/architecture.md:6-16`）。
2. **`ikernel` 不是 Android 库，而是 Linux 程序。** 它只依赖 Linux 内核语义：`seccomp`/`SIGSYS`、`fork`、按地址的 `mmap(MAP_FIXED)`、`memfd` 共享内存、共享 `futex`、`/proc`、`epoll`/`eventfd`、`AF_UNIX`+`SO_PEERCRED`。全目录没有 JNI、`AHardwareBuffer`、`ANativeWindow`、`android/log.h`（`docs/audit/01-kernel.md` 的 grep 结果）。Android 专属面只有 4 项：应用沙箱、`/dev/socket/dnsproxyd`、bionic 的 `x18`/`TPIDR_EL0` 约定、外层 seccomp 策略。
3. **trap 是双路径，seccomp 只是兜底。** 加载期把 `libsystem_kernel.dylib` 和 `dyld` 里的 `svc #0x80` 改写成 `b trampoline`，直接进用户态 `idroid_fast_svc_entry`（`kernel/loader.cpp:455-535`、`:750-773`；`kernel/entry.S:78-181`）；残余 `svc` 才由 `seccomp(SECCOMP_RET_TRAP)` + `SIGSYS` 接住（`kernel/signals.cpp:697-711`）。过滤器按 `seccomp_data.instruction_pointer` 的高 32 位判断是否落在 guest 区间，而不是按系统调用号。
4. **每个 iOS 进程是一个真实 Linux 进程。** `proc::fork()` 直接调用 `::fork()`（`kernel/proc.cpp:53`、`:622-679`）；子进程继承 guest 地址空间、全部 `MAP_FIXED` 映射、8 GiB `memfd` arena 的同一虚拟地址、fd 表、256 KiB 的线程宿主块。这个模型是 `launchd` 拉起几百个 daemon 的基础。
5. **因此，原生 Win32 进程不可能直接承载当前 `ikernel`。** 缺三件语义级能力：按 IP 的同步 syscall 拦截、`fork` 的地址空间/共享映射/fd 继承、可改写寄存器并重试同一条指令的 `SIGSEGV`/`SIGBUS`。把它们逐个替换成 Windows API 不是“移植”，而是重写内核模型（`docs/audit/01-kernel.md`）。
6. **qemu-user 也不能透明承载。** guest 的 `svc` 在到达宿主内核前已被 QEMU 解码，seccomp 看到的 `instruction_pointer` 是 QEMU 自己的 PC；`prctl(PR_PAC_SET_ENABLED_KEYS)`、`process_vm_readv`、`pidfd_getfd`、`/proc` 语义也全部错位。**只有全系统模拟（QEMU `-M virt` + arm64 Linux）能提供真实的 Linux 内核。**
7. **Windows 上的可行架构是混合式**：Windows 原生前端/管理 + Linux arm64 运行层 + （仅在 x86_64 主机上）ARM64 全系统模拟。ARM64 Windows 的 WSL2 可以原生跑 arm64 Linux，这是性能与稳定性最好的 Windows 路径；x64 Windows 只能用 QEMU TCG 全系统模拟，功能上可行、速度上实验性。**本机已实测到 iOS launchd 与面板链路（见 §10 与 `docs/WINDOWS_RUNTIME_EVIDENCE.md`），但尚未到达 SpringBoard。** 详见 `docs/WINDOWS_ARCHITECTURE.md`。
8. **固件准备可以部分原生化。** `fwprep` 的 `registry`、`cache`、`job` 已在本机 Windows x64 编译并测试通过；`data` 唯一不可原生的步骤是调用 `ikernel` 跑固件自带的 `/sbin/newfs_apfs` 来格式化 `/dev/disk0s1`（`tools/fwprep/data.go:233-270`）；`install` 还受 Windows 符号链接权限限制。

## 2. 运行机制（实际调用链）

```
Windows 启动器
  └─ 运行层（WSL2 arm64 / QEMU arm64 Linux VM / 远程 arm64 主机）
       └─ ikernel --root <rootfs> --panel-port 27042 --refresh 60 /sbin/launchd
            ├─ install_seccomp()：按 IP 把 guest svc 变成 SIGSYS（兜底）
            ├─ 映射 dyld shared cache / dyld / launchd，改写热路径 svc 为 trampoline
            ├─ fork 出 launchd；launchd 只读 /System/Library/xpc/launchd.plist
            ├─ 每个 iOS 进程 = 一个 Linux 进程，共享 8 GiB memfd arena
            ├─ 127.0.0.1:27042 面板链路：IDFB/IDPW/IDSR ↓，IDTC/IDKY/IDCR/IDSN/IDDM/IDNP ↑
            └─ 127.0.0.1:27043 音频链路：IDAU + PCM
```

面板链路的完整线格式见 `kernel/hostlink.h:8-59`，已有三份独立实现可交叉验证：Android 的 `app/.../PanelLink.java`、`tools/panel.py`、`docker/web-panel.py`。帧是 16 字节头（`IDFB`、宽、高、序号）+ `w*h*4` 的 RGBA8；CPU 路径封顶 30 FPS（`kernel/hostlink.h:111`）。

## 3. 平台依赖审计

### 3.1 Android / Java 层（`app/`）

| 模块 | 原平台依赖 | 实际功能 | Windows 方案 | 难度 | 状态 |
| --- | --- | --- | --- | --- | --- |
| Activity/生命周期 | `MainActivity`、`onNewIntent`、`configChanges`（`MainActivity.java:59,91,281-305`） | 一座“手机”的全部前台状态 | Win32/WinForms 窗口 + 状态机 | 低 | 已审计 |
| Surface 呈现 | `SurfaceView`、`lockHardwareCanvas`（`PanelView.java:240-266,407-431`） | 把链路帧画到面板矩形 | 子 HWND + GDI/D3D 位图绘制 | 低 | 已审计 |
| 零拷贝 display link | `AHardwareBuffer`、`ASurfaceControl`、`SCM_RIGHTS`（`app/jni/display.c:150-232,295-327`） | GPU 路径把 swapchain image 直接挂 layer | 需 Vulkan external memory / D3D shared texture，且改 host 协议 | 高 | 未实现 |
| 触摸输入 | `MotionEvent`、历史采样、纳秒时间戳（`PanelView.java:851-942`） | 5 指触摸 → `IDTC` + `IDTM` | `WM_POINTER`/鼠标；历史采样用 `GetPointerFrameInfoHistory` | 中 | 未实现 |
| 键盘/音量/返回 | `dispatchKeyEvent`、`OnBackInvokedDispatcher`（`MainActivity.java:144-212`） | 音量→iOS 音量；Back→Home | 键盘映射 + 右键/Esc | 低 | 未实现 |
| 传感器 | `SensorManager` + 旋转矢量（`MotionSensors.java:42-185`） | 加速度/陀螺/磁力→`IDSN`，姿态→`IDDM` | PC 无硬件：UI 模拟或关闭 | 中 | 未实现 |
| 音频 | `AudioTrack`、`setPlaybackRate`（`AudioLink.java:72-118`） | 播放 `IDAU` PCM，漂移补偿 | WASAPI 环形缓冲 + 重采样；需自建微调 | 中 | 未实现 |
| 电池/音量/振动 | `BatteryManager`、`AudioManager`、`Vibrator`（`BatteryLink.java:60-134` 等） | 40 字节 `IDBT`、`IDVL`、振动波形 | `GetSystemPowerStatus`；振动可省略 | 低 | 未实现 |
| IPA 安装 | `Intent.ACTION_VIEW/SEND`、`Installer.java`（`AndroidManifest.xml:68-99`） | 解包 `.ipa` 到 inbox，唤醒 guest daemon | 文件关联 + 拖放；写共享目录 | 中 | 未实现 |
| 进程管理 | `ProcessBuilder` + `libikernel.so`、`/proc`（`Kernel.java:62-98,336-402`） | 启动 ikernel、清理上次 boot | 运行层监督进程；Windows 侧只监督 VM/WSL | 中 | 未实现 |
| 私有存储 | `Context.getFilesDir()`（`Device.java:86-91`） | root/firmware/log/socket 全在 app 私有目录 | `%LOCALAPPDATA%\iDroidWin` | 低 | 已审计 |

### 3.2 Linux 内核依赖（`kernel/`）

| 能力 | 证据（file:line） | 用途 | Windows 原生等价物 | 结论 |
| --- | --- | --- | --- | --- |
| `seccomp` + `SIGSYS` | `signals.cpp:697-711`；`main.cpp:65-81` | 按指令地址捕获残余 `svc #0x80` | 无 | 必须 Linux |
| `fork` | `proc.cpp:49-60,622-679` | 继承地址空间、共享 arena、fd 表、线程宿主块 | `CreateProcess` 不继承地址空间 | 必须 Linux |
| `mmap(MAP_FIXED)` | `vm.cpp`、`memobj.cpp:963-1026`（31 处） | 把 guest 段/共享缓存/内存对象放到固定地址 | `MapViewOfFile3(MEM_REPLACE_PLACEHOLDER)` 部分等价，但需逐处重构 | 必须 Linux |
| `memfd_create` + `MAP_SHARED` | `shm.cpp:161-171` | 8 GiB 跨进程内核状态 arena | `CreateFileMapping` 可做，但 fork 继承是前提 | 依赖 fork |
| 共享 `futex` | `shm.cpp:120-157`（29 处） | arena 内锁/等待 | `WaitOnAddress` 可映射单进程，跨进程语义需重写 | 高难度 |
| `prctl(PR_PAC_SET_ENABLED_KEYS)` | `signals.cpp:317-319` | 关掉 arm64e 指针认证密钥 | 无 | 必须 Linux ≥5.13 |
| `/proc` | `scripts/device.sh:71-94`；`main.cpp` 等 28 处 | 进程发现、fd/exe 查询 | `EnumProcesses`/`QueryFullProcessImageName` 可替代宿主脚本，但 kernel 内部路径需改 | 中 |
| `epoll`/`eventfd` | `kevent.cpp:333-370,548-549` | kqueue 后端 | IOCP 可做，但需重写事件循环 | 高 |
| `AF_UNIX` + `SO_PEERCRED` | `bsd_net.cpp:818`；hostlink 电池/音量 | 本机 IPC 与 UID 校验 | 命名管道 + 句柄继承（无 UID） | 中 |

### 3.3 ARM64 硬件能力

| 能力 | 要求 | 证据 | QEMU TCG | 结论 |
| --- | --- | --- | --- | --- |
| LSE 原子指令 | 必须有 | `KNOWN-ISSUES.md:64`（官方明确不软件模拟） | 可模拟 | TCG 可跑但慢 |
| PAuth/arm64e | 有 PAuth 时须能关密钥；无 PAuth 时用改写+软件兜底 | `signals.cpp:317`；`isa_compat.cpp:231-259` | 可模拟指令，但 `prctl(60)` 需真实 Linux 内核 | 全系统 VM 可满足 |
| RCpc / JSCVT | 缺失时 fwprep 改写 + 软件模拟 | `cache.go` 的 `-ldar`/`-nopauth`；`isa_compat.cpp` | 可模拟 | 可跑 |
| NEON/SIMD、内存模型 | 标准 arm64 | 全仓库 | 可模拟 | 可跑 |
| 页大小 | iOS 16 KiB 语义 | `docs/audit/01-kernel.md` 待实测项 | 宿主页大小需核对 | 风险项 |

## 4. 模块移植表（总表）

| 模块 | 原平台依赖 | 实际功能 | Windows 移植方式 | 难度 | 状态 |
| --- | --- | --- | --- | --- | --- |
| `ikernel` 入口/trap | Linux seccomp/SIGSYS + 信号栈 | 接管 guest svc，分发 BSD/Mach | **不重写**；跑在 Linux arm64 运行层 | 极高 | 已审计 |
| `loader`/`commpage` | Linux `mmap`、ELF/Mach-O 解析 | 映射 shared cache、dyld、可执行文件 | 随 kernel 留在 Linux 层 | 高 | 已审计 |
| `proc`/`threads` | Linux `fork`、futex、信号 | 进程/线程/workqueue | 随 kernel 留在 Linux 层 | 极高 | 已审计 |
| `vm`/`memobj`/`shm` | `mmap(MAP_FIXED)`、memfd | guest 地址空间、共享 arena | 随 kernel 留在 Linux 层 | 极高 | 已审计 |
| BSD/Mach/IPC/IOKit | Linux fd/socket/eventfd 等 | XNU 语义 | 随 kernel 留在 Linux 层 | 极高 | 已审计 |
| `hostlink` 面板/音频 | Linux TCP/Unix socket | 帧、输入、音频 | **Windows 客户端重写**（协议固定） | 中 | 已审计 |
| Android app | Android SDK/JNI | 手机替身 | **Windows 启动器重写** | 中 | 进行中 |
| `fwprep` | Go + cgo LZFSE；`ikernel` 仅 `data` 用 | 固件准备 | Windows 原生编译（`data` 留给运行层） | 中 | **已编译/部分测试** |
| `guest/audio` | iOS SDK/arm64e | 扬声器驱动 | 可选；无则无声 | 高 | 未实现 |
| `guest/dns` | iOS SDK/arm64e | DNS 桥 | 可选 | 中 | 未实现 |
| `guest/installer` | iOS SDK/arm64e | IPA 安装 daemon | 可选 | 中 | 未实现 |
| `gpu-host` | Android AHardwareBuffer/Vulkan | Metal→Vulkan | 首启不需要；CPU 渲染兜底 | 高 | 未实现 |
| `tests/host` | NDK 静态 arm64 | kernel 单元测试 | 在 Linux 运行层跑 | 低 | 已审计 |
| `tests/guest`/`abi` | iOS SDK/arm64e + XNU 记录 | 行为验收 | 在运行层跑 | 中 | 已审计 |

## 5. fwprep Windows 原生化（已实测）

本机环境：Windows 11 x64、Go 1.27.3、mingw-w64 gcc 16.2.0、CGO 开启、`GOPROXY=https://goproxy.cn,direct`。

| 子命令 | Windows x64 结论 | 证据/阻塞 |
| --- | --- | --- |
| `registry` | **可原生运行** | 纯 Go + cgo LZFSE；合成 DeviceTree 实测生成 `registry.bin` |
| `cache` / `-patch-only` | **可原生运行** | 唯一阻塞 `syscall.Mmap`；已用 `CreateFileMapping`/`MapViewOfFile` 替换 |
| `job` | **可原生运行** | 纯 Go；合成 root 实测写出 `disabled.plist` |
| `data` | **部分** | 除 `makeDisk` 外可跑；`makeDisk` 需要 `ikernel` 执行 `/sbin/newfs_apfs`（`data.go:258-261`） |
| `install` | **部分** | AEA/APFS 解包 + cache/registry 可跑；`prepareData` 需 ikernel，解包需符号链接权限 |
| `ls`/`extract`/`decrypt` | **可运行**（extract 受符号链接限制） | `image.go:115-149,291-310` |
| `camera` | **可运行** | 纯 Go + 已存在的 registry |

源码改动（分支 `windows-port`）：
- `tools/fwprep/mmap_unix.go` / `mmap_windows.go`：把共享可写映射抽象成 `mapFile`；
- `tools/fwprep/localfd_unix.go` / `localfd_windows.go`：Android 的 `SCM_RIGHTS` 传递在 Windows 上显式不可用，改为传路径；
- `launchd_test.go`：Windows 无 POSIX 目录写位，跳过该权限语义测试；
- `cache.go`：移除 Unix-only 的 `syscall` 映射调用。

验证结果：`go build` 成功（约 17.9 MB）；`go test ./...` 全部通过（`idroid/tools/fwprep` 与 `aea`）；`go vet` 仅 `unsafeptr` 对 `MapViewOfFile` 地址转换的已知提示（非默认 `go test` 检查项）。

**不能把“EXE 生成成功”当成移植完成**：`data`/`install` 的固件产出仍必须在 Linux arm64 运行层里完成（或复用已生成的 `disks/disk0s1`）。

## 6. 运行层与测试矩阵

| 宿主 | 官方支持 | 证据 | Windows 对应 |
| --- | --- | --- | --- |
| arm64 Android app | 一等 | `README.md:22-105`、`KNOWN-ISSUES.md:58-65` | 不适用 |
| arm64 Linux 本机 | `IDROID_TARGET=local` | `scripts/device.sh:32-34` | WSL2 arm64（ARM64 Windows） |
| Docker `linux/arm64` | 支持 | `Dockerfile:1-19,65-75`、`README.md:108-127` | WSL2 内 Podman/Docker 或直接跑 |
| Apple Silicon Docker | 支持 | `README.md:110-111` | 不适用 |
| x86_64 Linux | 仅交叉编译 | `.github/workflows/test.yml:7` | 不能原生运行 |
| **x86_64 Windows** | **不支持** | 全仓库无 WSL/QEMU 字样 | QEMU 全系统 TCG，实验性 |
| **ARM64 Windows** | 未声明，但结构上可行 | WSL2 原生 arm64 Linux + 官方 Linux 运行路径 | 推荐 |

启动硬前提（缺一即失败，不是“变慢”）：arm64 + LSE、Linux ≥5.13（或 5.10+PAC prctl 回填）、可安装 seccomp filter 且 SIGSYS 可达、`memfd`+跨 fork 共享映射+共享 futex、固定地址 `mmap`、POSIX 语义文件系统与 `/proc`、8 GB 内存、≥50 GB 磁盘。

## 7. 可复用与不可复用清单

**可复用（平台无关或易抽象）**
- `kernel/gen/trap_names.inc`（659 项）、`gen/mig_names.inc`（367 项）、219 个 BSD `case B_*`、47 个 Mach trap；
- `ipc.cpp`/`mig.cpp` 的 Mach 语义、`iokit.cpp` 的 registry 匹配、`loader.cpp` 的 Mach-O/dyld cache 解析；
- `tools/fwprep` 的 AEA/APFS/shared-cache/registry/launchd 逻辑；
- 面板/音频线协议与 `tools/panel.py`、`docker/web-panel.py` 的参考实现；
- 全部 iOS guest 组件（在运行层里原样使用）。

**不可复用（必须 Linux 内核）**
- seccomp/SIGSYS trap、fork 进程模型、`MAP_FIXED` 地址空间、memfd arena、共享 futex、PAC 密钥 prctl、`/proc` 路径；
- 因此 `ikernel` 本身不在 Windows 上重写，而是整机放进 Linux arm64 运行层。

## 8. 主要风险

1. **x64 TCG 性能**：全系统模拟 arm64 后，iOS 首启可能从几十秒变成数十分钟到数小时；是否能在合理时间到达 SpringBoard 必须实测，不能承诺。
2. **PAuth/prctl**：QEMU 客户机内核必须是真实 Linux ≥5.13 且带 PAC 支持；WSL2 内核版本需实测。
3. **页大小/文件系统语义**：iOS 16 KiB 页假设、大小写敏感、符号链接、稀疏文件在 NTFS/9p/WSL2 上的差异。
4. **显示链路**：Android 的零拷贝路径不可移植；首版只能走 TCP 面板链路（≤30 FPS），GPU 路径需要后续单独设计。
5. **音频/传感器/相机**：Windows 无对应硬件语义，首版可缺失，但必须明说。
6. **符号链接权限**：Windows 原生 `fwprep install` 需要 Developer Mode 或管理员；否则只能在 WSL/Linux 内准备 rootfs。

## 9. Windows 运行层实测状态（2026-12-12）

在 x64 Windows 上用 QEMU 11.1.4（MSYS2 ucrt64，TCG）完成了以下实测，详细日志见 `docs/WINDOWS_RUNTIME_EVIDENCE.md`：

| 阶段 | 结果 | 证据 |
| --- | --- | --- |
| QEMU 在 Windows 上运行 | 通过 | `qemu-system-aarch64 --version` = 11.1.4 |
| Alpine arm64 Linux 启动 | 通过 | `runtime/vm/alpine-probe.log`：6.12.115 aarch64，CPU 暴露 LSE/PAuth/RCpc/JSCVT，seccomp `trap` 可用 |
| iDroid Debian/arm64 rootfs | 通过 | `alpine-chroot2.log`：Debian 12 bookworm；`ikernel`/`fwprep` 打印 usage |
| 固件下载/CRC | 通过 | `firmware-download.log`：3 个成员，约 11 GB |
| `fwprep install` + `newfs_apfs` | 通过 | `ios-install.log`：`step data`、`step done`；`disk0s1` 137 GB sparse |
| iOS launchd | **通过** | `ios-boot4.log`：`Early boot complete. Continuing system boot.`；`panel link on 0.0.0.0:27042` |
| iOS 启动画面（Apple logo） | **通过** | `docs/images/windows-ios-boot-logo.png`；Windows 启动器截图 `docs/images/windows-launcher-ios-boot.png`，1170×2532 |
| SpringBoard / runningboardd / backboardd 进程 | **通过（spawn/exec）** | `ios-boot15-load.log`：`posix_spawn` + `exec ... SpringBoard/runningboardd/backboardd` |
| SpringBoard 主屏幕 | **未达到** | 启动画面后停在 `seq=3`，无后续 `IDFB` 帧；PAuth/XPC 问题已通过 `pauth=off` + `nopauth` cache 消除 |

状态判定：**Windows 已经真实显示 iOS 启动画面，SpringBoard 进程也已启动，但主屏幕未出现**。阻塞从“XPC abort”缩小到“启动画面之后的显示/启动阶段”，不是 Windows 启动器或固件准备问题。

## 10. 审计边界
- 所有“已审计”项均给出文件/行号；未实测项在 `docs/audit/*.md` 的“无法确认”小节单列。
- 上游 `src/` 的原始提交未被改写；Windows 改动在 `windows-port` 分支，可随时 diff/回退。
