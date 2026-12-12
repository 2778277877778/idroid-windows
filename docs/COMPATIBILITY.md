# iDroid 组件的 Windows 兼容性

按**证据**而不是按「应该能行」列状态：每个上游组件在本移植里到底是什么程度，以及凭什么这么说。
路径约定：`kernel/…`、`tools/…`、`guest/…`、`gpu/…`、`tests/…`、`scripts/…` 指 `src/` 下的上游源码；
`windows/iDroidWin/…` 指启动器；`docs/…` 指本仓库文档。

## 0. 图例

| 状态 | 含义（严格口径） |
| --- | --- |
| **implemented** | 代码在，逻辑完整；不等于能跑 |
| **compiled** | 本机产出了二进制（给出尺寸/路径） |
| **tested** | 有命令、有输出、可复核；注明测的是协议/合成输入还是真实固件 |
| **unverified** | 代码看起来可行，但仓库里**没有**运行证据；写成结论就是过度声明 |
| **not possible** | 有证据表明在当前机制下无法实现（给出原因，不是"还没做"） |

两条硬规矩：

1. **没有 iOS 启动证据。** 本仓库 `docs/` 内不存在任何一次 Windows 上 boot 到 SpringBoard 的日志、
   面板帧或截图。凡是与 guest 运行相关的行，最高只到 `unverified`。
2. **产物存在 ≠ 功能验证。** `fwprep.exe` 能跑单测，不等于它能解真实 IPSW；面板协议自测通过，
   不等于 iOS 的画面能过来。

## 1. 基线与分支

| 项 | 值 | 证据 |
| --- | --- | --- |
| 上游提交 | `45d4d3555579f8559c50af30fed0b27c101c5cef`（`Known issues and the bug form name v0.5 (#531)`） | `git -C src rev-parse HEAD` |
| 工作分支 | `windows-port`（HEAD 仍指向上述提交） | `git -C src rev-parse --abbrev-ref HEAD` |
| 未提交改动 | 仅 `tools/fwprep/`，见下表 | `git -C src status --porcelain` |
| 启动器 | `windows/iDroidWin/`，**不在 `src/` 的 Git 树内**（仓库根没有 `.git`） | 目录清单 |

`windows-port` 分支的改动（全部在 `tools/fwprep/`，**`kernel/` 与 `app/` 一行未改**）：

> 下表是写作时的快照。同一工作区里该目录仍有并发改动的痕迹（例如 `main.go` 与新增的 `doctor*.go`），
> 所以「为什么能在 Windows 编译」看下面这几项，**完整清单以 `git status` 为准**。

| 文件 | 改动 | 目的 |
| --- | --- | --- |
| `tools/fwprep/cache.go` | 删掉 `syscall` 依赖，`mapFile` 移出 | `syscall.Mmap` 在 windows/amd64 不存在，原文件无法编译 |
| `tools/fwprep/mmap_unix.go`（新） | `syscall.Mmap`/`Munmap` 实现 | Unix 保持原语义 |
| `tools/fwprep/mmap_windows.go`（新） | `CreateFileMapping`+`MapViewOfFile` | 提供"共享可写映射"，让 `fn(b)` 的修改落盘 |
| `tools/fwprep/localfd.go`（删） | 拆成平台文件 | 原文件用 `SCM_RIGHTS`，Windows 无此机制 |
| `tools/fwprep/localfd_unix.go`（新） | 原 `SCM_RIGHTS` 实现 | 上游 Android 路径不变 |
| `tools/fwprep/localfd_windows.go`（新） | 直接返回"Windows 不支持"，提示改用 IPSW 路径 | **显式不可用，而不是伪造成功** |
| `tools/fwprep/launchd_test.go` | 加 `runtime.GOOS == "windows"` 跳过 | Windows 没有 POSIX 目录写位，`chmod 0555` 不阻止写入 |
| `tools/fwprep/localfd_test.go` | 加 `//go:build !windows` | 测试需要 `net.DialUnix` |

设计边界：Windows 改动只在宿主工具与启动器；运行层用的 `ikernel`、`fwprep`、guest 组件与上游同一份代码
（`docs/WINDOWS_ARCHITECTURE.md` §7）。

## 2. 总矩阵

| 组件 | 上游位置 | Windows 状态 | 说明 | 证据 |
| --- | --- | --- | --- | --- |
| `ikernel` | `kernel/`（59 文件，约 2.2 万行） | **not possible**（原生）/ **unverified**（运行层内） | 依赖 seccomp/SIGSYS、fork、`MAP_FIXED`、memfd、共享 futex、`prctl(60)`；只能在 Linux arm64 里跑 | `docs/audit/01-kernel.md` 第 3、4 节；`docs/PORTING_AUDIT.md` §1 |
| Android 前端 `app/` | `app/`（`dev.idroid.panel`） | **not possible** | `SurfaceView`/`AHardwareBuffer`/`SensorManager`/`AudioTrack` 全无 Windows 等价物；由启动器替代 | `docs/PORTING_AUDIT.md` 3.1 节 |
| 启动器外壳（窗口/生命周期/配置/日志） | `windows/iDroidWin/` | **compiled**，**unverified** | 有产物；从未在有运行层的机器上端到端跑过 | `bin/Release/net10.0-windows/iDroidWin.exe`（162,304 B）、`…/win-x64/iDroidWin.exe`（162,816 B） |
| 面板链路客户端 | `windows/iDroidWin/PanelClient.cs` | **tested**（对模拟服务端） | 帧头、RGBA→BGRA、触摸字节序、`IDTM`、按键映射逐项断言 | `…/win-x64/selftest-result.txt`：`PASS` |
| 输入/画面呈现 | `PanelSurface.cs` | **compiled**，**unverified** | 单指触摸、滚轮、键映射、旋转、DPI、全屏；对真实 guest 未验证 | `PanelSurface.cs:145-283` |
| 固件下载 | `FirmwareDownloader.cs` | **compiled**，**unverified** | URL/长度与 `docker/fetch-firmware.py` 一致；本次未真的下 11.4 GB | `FirmwareDownloader.cs:18-23,54-109` |
| 运行层管理 | `RuntimeManager.cs` | **compiled**，**unverified** | WSL/QEMU/remote 三态；QEMU 脚本缺失（K-12） | `RuntimeManager.cs:44-135` |
| `fwprep` | `tools/fwprep/`（Go + cgo） | **compiled** + **tested**（单测与合成输入） | 见 §4 | `build/fwprep.exe`；本次复核构建 18,038,119 B |
| `guest/` 组件 | `guest/{audio,dns,installer,camera}` | **not possible**（构建） | 只能 macOS + iOS SDK + `codesign` 构建；运行时可原样拷进 root | `docs/audit/02-app-build.md` 构建矩阵 |
| GPU | `gpu/` | **not possible** | `gpu-host` 直接 `#include <android/hardware_buffer.h>`；Metal bundle 需 Xcode | `docs/audit/03-fwprep-guest-gpu.md` 第 10 节 |
| 测试 `tests/host` | `tests/host/` | **not possible**（原生）/ **unverified**（运行层） | 需 arm64 Linux 执行（`locktest` 还要 fork+memfd） | `docs/audit/04-runtime-tests.md` 第 4 节 |
| 测试 `tests/guest`、`tests/abi` | `tests/guest/`、`tests/abi/` | **unverified** | guest 侧需 macOS 构建；abi 的 XNU 记录也需 macOS arm64 | 同上 |
| 构建脚本 `scripts/*.sh` | `scripts/` | **not possible**（原生） | 依赖 `ps`/`readlink /proc`/`md5`/`cmp`/`tar` 与 POSIX sh | `docs/audit/04-runtime-tests.md` 第 8 节 #8 |

## 3. `ikernel` 子系统

上游全部已实现并被真实调用点使用；Windows 侧**没有任何** `#ifdef _WIN32`、CMake 平台分支或 OS 抽象层
（`docs/audit/01-kernel.md` 摘要）。此表只回答"能不能搬"：

| 子系统 | 能否在 Windows 原生复用 | 关键阻塞（`file:line`） | 状态 |
| --- | --- | --- | --- |
| 入口/trap/seccomp | 否 | `signals.cpp:697-711`、`entry.S:78-181`：无按 IP 的同步 syscall 拦截、无 `SIGSYS` | not possible |
| 信号与故障重试 | 否 | `signals.cpp:591-643`、`entry.S:186-208`：需要 `ucontext` 可改写并重试同一条指令 | not possible |
| 进程/线程（fork） | 否 | `proc.cpp:53,622-679`：无 `fork`，地址空间/共享映射/fd 表继承无等价物 | not possible |
| VM/memobj/shm | 否 | `vm.cpp:146-150`、`memobj.cpp:963-1026`、`shm.cpp:161-171`：`MAP_FIXED` + memfd + 跨进程 futex | not possible |
| BSD/Mach/IPC/MIG/IOKit | 语义可复用，宿主原语不可 | `bsd*.cpp`、`ipc.cpp`、`mig.cpp`、`iokit.cpp`：落到 fd/socket/eventfd/proc | unverified |
| loader/commpage/codesign | 格式层可复用 | `loader.cpp:455-535`、`commpage.cpp:86-136`：映射与改码依赖 `mmap/mprotect` | unverified |
| `isa_compat` | 语义可复用 | `isa_compat.cpp:231-259`：`SIGILL` 分发 + `process_vm_readv` | unverified |
| hostlink 面板/音频 | 协议可复用 | `hostlink.h:8-59`：TCP/Unix socket 与 `SO_PEERCRED` | unverified |
| GPU transport | 否 | `gpu.cpp:183-246`：`SOCK_SEQPACKET` + `SCM_RIGHTS` | not possible |
| ISA 硬门槛 | 否 | `KNOWN-ISSUES.md:64`：LSE 不做软件模拟 | not possible（无 LSE 的宿主） |

结论与 `docs/PORTING_AUDIT.md` 一致：`ikernel` 不重写，整机放进 Linux arm64 运行层。

## 4. `fwprep` 子命令（Windows 侧实测/未实测）

本机环境：Windows 11 x64、Go 1.27.3、mingw-w64 gcc、`CGO_ENABLED=1`、`.NET SDK 10.0.403`。

| 子命令 | Windows 状态 | 证据 / 说明 |
| --- | --- | --- |
| 构建 `windows/amd64` | **tested** | `go build` 成功，18,038,119 B，直接打印 usage；仓库另有 `build/fwprep.exe`（17,900,903 B） |
| `go test ./...` | **tested**（写作时） | 36 passed / 1 skipped / 0 failed（跳过的是 POSIX 目录写位测试）；`aea` 子包一起通过。该目录仍在改动，复跑以 `go test ./...` 为准 |
| `registry` | **tested**（合成 DeviceTree） | 退出 0，产出 `registry.bin` 19,116 B（`docs/audit/03-fwprep-guest-gpu.md` 第 7 节 #3） |
| `job` | **tested**（合成 root） | 退出 0，写出 `disabled.plist` 9,061 B（同上 #4） |
| `cache` / `-patch-only` | **unverified** | 单测通过；真实 2–3 GB dyld cache 的 `MapViewOfFile` 行为未测（`mmap_windows.go`） |
| `data` | **unverified** | 合成 root 上被 `data.go:48` 的符号链接挡下；造盘需 `ikernel`（K-4、K-5） |
| `install` | **unverified** | 解包在 `image.go:297` 的符号链接处中止；`makeDisk` 需 `ikernel` |
| `ls` / `extract` / `decrypt` | **unverified** | 纯 Go，可移植；`extract` 同样受符号链接限制；无固件实测 |
| `camera` | **unverified** | 纯 Go，但需要已存在的 `registry.bin` |
| `-local-ipsw-socket` | **not possible** | Windows 无 `SCM_RIGHTS`；`localfd_windows.go` 显式返回错误，提示改用 IPSW 路径 |

口径提醒：`docs/PORTING_AUDIT.md` §5 写的是"`data`/`install` 除某一步外可跑"，那是修掉符号链接**之后**
的剩余阻塞；在默认 Windows 配置下实测是"第一步就中止"。按证据应读作 **unverified**。

## 5. guest 组件与 GPU

| 组件 | 构建 | 运行 | 启动器是否消费 | 说明 |
| --- | --- | --- | --- | --- |
| `guest/audio`（`iDroidAudio.driver`） | **not possible**（macOS/Xcode） | unverified | 否：无 `IDAU` 客户端 | 无此驱动时 iOS "plays into nothing"（`scripts/install-audio.sh:9-10`） |
| `guest/dns`（`idroid-dns`） | **not possible** | unverified | 否 | 缺则 `Network.framework` 域名解析失败；loopback 不受影响 |
| `guest/installer`（`idroid-installd`） | **not possible** | unverified | 否：无 IPA 安装 UI | 缺二进制但 launchd job 仍注册时可能每 10 秒重启（`launchd.go:511-520`） |
| `guest/camera` | **not possible** | unverified | 否 | 还需 `fwprep camera` 与 capabilities JSON |
| `gpu/host` + Metal bundle | **not possible** | unverified | 否 | 回落路径是 CPU 渲染（`src/README.md:49-51`），Windows 本来就只走 CPU |
| GPU 零拷贝显示链路 | **not possible** | — | 否 | `AHardwareBuffer` 句柄协议，Windows 无等价物（`kernel/display_link.h:3-44`） |

首启到 SpringBoard 并不需要上表任何一项（`docs/audit/04-runtime-tests.md` 第 5 节"最小启动路径"）；
需要的是 shared cache、`registry.bin`、Data 卷（含 `disks/disk0s1`）、launchd job 缓存。

## 6. 面板链路：协议 vs 启动器实现

协议定义：`src/kernel/hostlink.h:8-59`；服务端由 guest 的 `backboardd` 在 boot 后约 20 秒起监听。

| 消息 | 方向 | 启动器实现 | 证据 |
| --- | --- | --- | --- |
| `IDFB`（w,h,seq + RGBA8 载荷） | server→client | **tested**（含尺寸上限与 RGBA→BGRA） | `PanelClient.cs:71-88`；`SelfTest.cs:44-58,92-99` |
| `IDPW`（电源, 刷新率） | server→client | **tested**（解析并记日志） | `PanelClient.cs:89-94`；`SelfTest.cs:53-57,101` |
| `IDSR`（传感器速率） | server→client | 解析但**只记日志**，不发样本 | `PanelClient.cs:95-100`；`MainForm.cs:467` |
| `IDTC`（触摸） | client→server | **tested**（finger 0、phase、归一化坐标） | `PanelClient.cs:150-159`；`SelfTest.cs:75-82` |
| `IDKY`（按键） | client→server | **tested**（映射表）+ 未验证（真实投递） | `PanelClient.cs:161-170`；`SelfTest.cs:111-116` |
| `IDCR`（滚轮） | client→server | **implemented**，未单独断言 | `PanelClient.cs:172-179` |
| `IDTM`（时间戳） | client→server | **tested**（在触摸前发送；自测只断言其非零） | `PanelClient.cs:181-189`；`SelfTest.cs:66-72` |
| `IDSN` / `IDDM`（传感器样本） | client→server | 方法不存在 | — |
| `IDNP`（不要 GPU 自己显示的画面） | client→server | 方法存在，**从未调用** | `PanelClient.cs:192-199` |
| 音频 `IDAU`（端口 +1） | server→client | 未实现 | `hostlink.h:45-51` |

`selftest-result.txt` 的实际内容（可复核）：`frame: 2x2 seq=7 firstB=0 firstG=0 firstR=255`、
`power: on=True hz=60`、`time: 549172019891 ns`、`touch: magic=0x43544449 finger=0 phase=1 x=0.250 y=0.750`、
末行 `PASS`。

一处文案不一致：About 页写成 `IDTC/IDKY/IDCR/IDNM`（`MainForm.cs:350`），协议里没有 `IDNM`，
出站时间戳是 `IDTM`（`hostlink.h:21-25`）。以协议为准。

## 7. 与上游一致性边界

- **不删除、不空实现任何 iOS 内核功能**：`kernel/` 与 `app/` 在 `windows-port` 上零改动
  （`git status` 只列 `tools/fwprep/`）。
- **`fwprep` 仍是固件准备的唯一真源**：范围为 `install/cache/registry/data/job/…`，Windows 侧没有另造格式
  （`AGENTS.md`「Keep `tools/fwprep` as the single source of truth」）。
- **不支持的能力显式声明**：启动器 About 页与 `docs/USER_GUIDE.md` 第 12 节逐项列出 GPU/音频/传感器/
  相机/IPA/剪贴板未实现，而不是画个假的成功状态。
- **上游 Android 路径必须仍可构建**：`fwprep` 的 Unix 实现保留在 `_unix.go`，Android 侧的
  `-local-ipsw-socket` 语义未改（`localfd_unix.go`）。

## 8. 证据索引

| 证据 | 位置 | 能证明什么 |
| --- | --- | --- |
| 分支与基线 | `git -C src rev-parse HEAD` → `45d4d355…`；分支 `windows-port` | 审计结论对应的代码 |
| 未提交改动 | `git -C src status --porcelain`；写作时全部落在 `tools/fwprep/`（快照见 §1，且仍有并发改动） | 分支改动的真实范围 |
| 启动器协议自测 | `windows/iDroidWin/bin/Release/net10.0-windows/win-x64/selftest-result.txt` | 面板收发字节正确（对模拟服务端） |
| 启动器产物 | `…/bin/Release/net10.0-windows/win-x64/iDroidWin.exe`（162,816 B） | 已编译（框架依赖，`SelfContained=false`） |
| `fwprep` 产物 | `build/fwprep.exe`（17,900,903 B）；本次复核构建 18,038,119 B | Windows 原生可编译可运行 |
| `fwprep` 测试 | `go test ./...` → `ok idroid/tools/fwprep`、`ok …/aea`；`-v` 计数 36 pass / 1 skip | 纯 Go 逻辑与平台无关部分可信 |
| 逐模块审计 | `docs/audit/01-kernel.md`、`02-app-build.md`、`03-fwprep-guest-gpu.md`、`04-runtime-tests.md` | 所有 `file:line` 的出处 |
| 架构取舍 | `docs/WINDOWS_ARCHITECTURE.md` 第 2 节（方案比较与否决理由） | 为什么不是原生 Win32、不是 qemu-user |

## 9. 明确未验证的清单

1. `ikernel` 在本仓库**没有产物**：`build/` 下只有 `fwprep.exe`；未交叉编译、未在运行层跑过。
2. 面板链路从未连接过真实 `ikernel`（只有模拟服务端）。
3. 固件下载从未对 Apple CDN 实际执行（只验证了 URL/长度常量）。
4. `fwprep cache` 从未处理过真实 2–3 GB dyld cache（Windows 侧映射实现）。
5. `fwprep install`/`data` 从未在真实固件上走完（符号链接 + `ikernel` 两处硬阻塞）。
6. `guest/`、GPU、`tests/guest`、`tests/abi` 全部需要 macOS 产物，Windows 上无法构建。
7. ARM64 Windows 上 WSL2 的 arm64 原生性、PAC `prctl`、4 KiB 页语义：均无实测
   （`docs/audit/04-runtime-tests.md` 第 8 节）。
8. 任何"启动到 Home Screen"的说法都缺少日志与截图，不应出现在结论里。
