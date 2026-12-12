# iDroid for Windows 使用指南

本文面向「拿到 `iDroidWin.exe` 并使用它」的人，描述启动器实际做了什么、怎么启动、怎么关机、
数据放在哪里，以及**哪些能力根本没有实现**。部署两台机器的细节见
[`WINDOWS_DEPLOY.md`](WINDOWS_DEPLOY.md)，故障清单见 [`KNOWN_ISSUES_WINDOWS.md`](KNOWN_ISSUES_WINDOWS.md)，
逐组件状态见 [`COMPATIBILITY.md`](COMPATIBILITY.md)。

路径约定：`kernel/…`、`tools/fwprep/…`、`docs/…`（不带 `src/` 前缀时）指 `src/` 下的上游源码；
`windows/iDroidWin/…` 指本移植的启动器源码；`docs/…` 指本仓库文档。

> **证据边界（先读这段）。** 本仓库 `docs/` 里**没有任何 iOS 在 Windows 上启动成功的记录**：
> 没有启动日志、没有面板首帧、没有截图。启动器已实现并通过面板协议的模拟服务端测试
> （`windows/iDroidWin/bin/Release/net10.0-windows/win-x64/selftest-result.txt`，`PASS`），
> 但「协议正确」不等于「iOS 能起来」。凡是下文写「应该可以」的地方，都不是实测结论。

## 1. 启动器做什么，不做什么

启动器 `iDroidWin.exe` 是一个 .NET 10 WinForms 程序（`windows/iDroidWin/iDroidWin.csproj:5`，
版本 `0.1.0`）。它只做四件事：

1. **管理一个 Linux/ARM64 运行层的生命周期**：探测宿主架构，选择 WSL2 或 QEMU，启动一个子进程，
   转发它的 stdout/stderr，停止时先礼后兵（`windows/iDroidWin/RuntimeManager.cs:15-16,163-202`）。
2. **当面板链路（panel link）的客户端**：连 TCP `127.0.0.1:27042`，把 `IDFB` 帧画到窗口，
   把鼠标/键盘/滚轮转成 `IDTC`/`IDKY`/`IDCR`/`IDTM`（`windows/iDroidWin/PanelClient.cs:24-31,150-199`）。
3. **下载固件成员**：按与 `docker/fetch-firmware.py` 相同的 URL/长度，用 HTTP Range 断点续传三个成员
   （`windows/iDroidWin/FirmwareDownloader.cs:18-23`）。
4. **存配置、写日志、报状态**：`config.json`、每日日志文件、顶栏状态机。

它**不**做的事（重要，别期待）：

- **不在 Windows 上运行 `ikernel`。** `ikernel` 是静态 arm64 Linux 程序，依赖 `seccomp`/`SIGSYS`、
  `fork`、`mmap(MAP_FIXED)`、`memfd`、共享 `futex`、`prctl(60)`（`docs/audit/01-kernel.md` 第 3 节）。
  Windows 没有等价内核语义，所以它整个待在 Linux 运行层里。
- **不准备 rootfs。** 启动器**从不调用** `fwprep`（源码内 `fwprep` 只出现在界面说明文字里，
  `windows/iDroidWin/MainForm.cs:221-225`）。`install`/`cache`/`registry`/`data`/`job` 都要你在运行层里自己跑，
  命令见 [`WINDOWS_DEPLOY.md`](WINDOWS_DEPLOY.md)。
- **不做图形加速、音频、传感器、相机、IPA 安装、剪贴板**——见第 12 节。

## 2. 运行前提与两种运行模式

| 宿主 | 启动器选择的运行层 | 是否有启动证据 |
| --- | --- | --- |
| **ARM64 Windows**（Windows 11 on ARM） | `wsl`：WSL2 里的原生 arm64 Linux，零指令翻译 | 无。设计上是最优路径（`docs/WINDOWS_ARCHITECTURE.md` 第 2 节方案 B） |
| **x64 Windows** | `qemu`：QEMU 全系统 TCG 模拟 arm64 Linux | 无。**功能可行、速度实验性**（`docs/WINDOWS_ARCHITECTURE.md` 第 2 节方案 C） |

`auto` 模式的判定是纯架构判断：`OSArchitecture == Arm64` 选 `wsl`，否则 `qemu`
（`windows/iDroidWin/RuntimeManager.cs:34-37`）。

另有第三种设置值 **`remote`**：它不启动任何东西，只把面板链路指向 `Remote host`
（`RuntimeManager.cs:56-60`）。适合「Linux 主机已经跑起来，Windows 只当显示器」的场合。

硬件门槛（不满足即**失败**，不是变慢，证据见 `docs/audit/04-runtime-tests.md` 第 2 节）：

| 项 | 数值 | 说明 |
| --- | --- | --- |
| 客户机内存 | **8 GB** | `ikernel` 启动即建 8 GiB 虚拟 arena（`src/kernel/shm.cpp:27`）；按需 touch，但太小会 OOM |
| 可用磁盘 | **50 GB** | 11.4 GB 固件成员 + 约 22 GB root；另有逻辑 128 GiB 的稀疏 `disk0s1`（`src/tools/fwprep/data.go:246`） |
| CPU | arm64 + **LSE 原子指令** | 上游明确不做软件模拟（`src/KNOWN-ISSUES.md:64`） |
| Linux 内核 | **≥5.13**，或 5.10 + PAC prctl 回填 | `prctl(60)` 失败即 fatal（`src/kernel/signals.cpp:317-319`） |
| seccomp | 能装 filter 且 `SIGSYS` 可达 | 失败即 fatal（`signals.cpp:707-710`） |

## 3. 安装与启动

1. **装运行时**：`SelfContained=false`（`iDroidWin.csproj:20`），所以目标机需要
   **.NET 10 Desktop Runtime**。`RuntimeIdentifier` 固定为 `win-x64`（`:21`），因此在 ARM64 Windows 上
   启动器本身以 x64 模拟运行——它只是客户端，这不影响面板链路；要原生 ARM64 构建需自己改 RID。
2. **拿到程序**：`dotnet publish windows\iDroidWin -c Release -r win-x64 --self-contained false`
   产出单文件（`PublishSingleFile=true`，`iDroidWin.csproj:19`）。
3. **双击运行**。不需要管理员权限（`windows/iDroidWin/app.manifest:7`，`asInvoker`）。
4. **自检（可选，无界面）**：`iDroidWin.exe --selftest` 会在 exe 旁写 `selftest-result.txt`，
   内容末行为 `PASS` 或 `FAIL: …`（`windows/iDroidWin/Program.cs:11-14`，`SelfTest.cs:16-141`）。
   它起一个模拟面板服务端，验证帧头解析、RGBA→BGRA 转换、触摸字节序、`IDTM` 时间戳与按键映射。

## 4. 界面

五个页面（左侧导航，`MainForm.cs:143-147`）：

- **Home**：黑底画面区 + 底部提示条。提示条原文：
  `Mouse = touch · wheel = scroll · Esc/right-click = Home · volume keys = iOS volume · F11 = full screen`
  （`MainForm.cs:168`）。画面区左上角叠加 `connected/offline  N fps  WxH`（`PanelSurface.cs:137-142`）。
- **Firmware**：选本地 IPSW、下载三个成员、打开固件文件夹、显示每个成员的存在与字节数。
- **Settings**：运行模式、WSL 发行版名、VM 内存（2048–12288 MB）、VM CPU 数（1–16）、
  面板端口（1024–65535）、旋转（0/90/180/270）、缩放策略（等比/拉伸）、远程主机（`MainForm.cs:246-295`）。
- **Logs**：本次运行的日志（内存里保留最近 500 行）、`Open log folder`、`Copy all`。
- **About**：一段能力与状态说明，以及 `Open data folder`。

顶栏状态文本取自运行层状态机：`Stopped` / `Starting…` / `Running` / `Runtime up, waiting for panel` /
`Stopping…` / `Failed — see log`，后面方括号里是**实际生效**的模式（`MainForm.cs:547-562`）。

默认窗口 1180×760，最小 900×600，`AutoScaleMode = Dpi`（`MainForm.cs:40-43`）。

## 5. 首次固件流程

严格按顺序，缺一步就停在黑屏：

1. **下载**（Firmware 页 → `Download required members (≈11 GB)`）。写入
   `%LOCALAPPDATA%\iDroidWin\firmware\`，先写 `.part` 再改名，支持续传；长度必须精确匹配
   （`FirmwareDownloader.cs:54-109`）。三个成员与期望长度：

   | 成员 | 字节数 |
   | --- | --- |
   | `DeviceTree.d27ap.im4p` | 51,588 |
   | `141-09773-235.dmg.aea`（OS cryptex） | 2,415,919,104 |
   | `141-10327-223.dmg.aea`（System 卷） | 8,388,608,000 |

   「Choose a local IPSW…」按钮目前**只把路径记进配置并显示出来**，下载与准备流程都不消费它
   （`MainForm.cs:188-198,534-545`）——它是一个尚未接线的手柄。
2. **准备 rootfs**（**手动**，在运行层内）：`fwprep install`，它依次解 System 卷、解 cryptex、
   准备 shared cache、生成 `registry.bin`、准备 Data 卷（`src/tools/fwprep/install.go:119-173`）。
   其中格式化 128 GiB 磁盘镜像这一步会通过 `ikernel` 跑固件自带的 `/sbin/newfs_apfs`
   （`data.go:258-261`），所以**必须在 Linux arm64 运行层里做**，在 Windows 原生做不了。
3. **点亮**（Home 页 → `Start`）。启动器每 2 秒试连一次面板端口，连上后开始收帧。
   `backboardd` 大约在 boot 后 20 秒才起监听（`src/docs/development.md:105-106`），
   首次 boot 还要跑 49 个系统 App 的迁移，可能数分钟。
4. **注意 3 分钟窗口**：连不上时启动器最多试 90 次（约 3 分钟）就放弃并显示
   `No panel link. Check the runtime log.`（`MainForm.cs:486-491`）；此后计时器被停掉，
   **不会自己再重连**。恢复办法只有 `Stop` → `Start`（会重启整个运行层）。见
   [`KNOWN_ISSUES_WINDOWS.md`](KNOWN_ISSUES_WINDOWS.md) 的 K-11。

## 6. 窗口、全屏、DPI、旋转

- **全屏**：`F11` 或顶栏 `Full screen` 按钮，切换无边框 + 最大化（`MainForm.cs:576-588,624-632`）。
- **DPI**：进程声明 PerMonitorV2（`iDroidWin.csproj:12`），窗口按 DPI 缩放；
  画面在面板矩形内等比或拉伸绘制（`PanelSurface.cs:91-105`）。
- **比例**：默认 `fit`（保持宽高比、黑边居中）；勾选 `Stretch instead of keeping the aspect ratio` 后铺满。
  放大到不小于原始尺寸时用最近邻，缩小时用双线性（`PanelSurface.cs:122`）。
- **旋转**：0/90/180/270。旋转同时作用于绘制和输入坐标反算——鼠标点哪儿，
  发出去的就是那里（`PanelSurface.cs:145-161`）。旋转只改 Windows 侧的显示与坐标，
  不改 guest 的分辨率，也不改 iOS 的方向状态（没有传感器，见第 12 节）。
- **缩放粒度**：`PanelSurface` 每次收到新尺寸的帧都会重建位图（`PanelSurface.cs:52-58`）。

## 7. 输入映射

| Windows 操作 | 发到 guest 的消息 | 证据 |
| --- | --- | --- |
| 鼠标左键按下/移动/抬起 | `IDTC`（finger 0，phase 0/1/2），坐标归一化到 0..1、左上原点 | `PanelSurface.cs:163-196`；`PanelClient.cs:150-159` |
| 鼠标移出画面区（按住时） | `IDTC` phase 3（cancel） | `PanelSurface.cs:198-206` |
| 鼠标右键 | `IDKY` page `0x0C` usage `0x40` = iOS Home | `PanelSurface.cs:167-172` |
| `Esc` | 同上，Home | `PanelSurface.cs:250` |
| 滚轮 | `IDCR`，一格 = 1.0（`delta/120`） | `PanelSurface.cs:208-212`；`PanelClient.cs:172-179` |
| 音量加/减/静音键 | `IDKY` `0x0C` 的 `0xE9`/`0xEA`/`0xE2` | `PanelSurface.cs:276-278` |
| 字母、数字、小键盘、`F1`–`F12`、方向键、`Enter`/`Back`/`Tab`/`Space`/标点 | `IDKY` page `0x07` 的 HID usage | `PanelSurface.cs:239-275` |
| 浏览器后退键 | Home | `PanelSurface.cs:279` |
| `Sleep` 键 | `0x0C`/`0x30` = 电源 | `PanelSurface.cs:280` |

每次触摸前会先发一条 `IDTM`（`QueryPerformanceCounter` 换算成纳秒，`PanelClient.cs:181-189`），
让 iOS 能算手指速度；按键与滚轮不发时间戳。

限制（都是实现现状，不是 bug 报告）：

- **单指**：只发 finger 0，没有多指手势（上游 app 支持 5 指，`docs/PORTING_AUDIT.md` 3.1 节）。
- **无修饰键**：`Shift`/`Ctrl`/`Alt` 不在映射表里，所以大写字母和快捷键到不了 iOS；
  `CapsLock` 只当普通键发一次 usage（`PanelSurface.cs:265`），不改变后续字母。
- **无输入法（IME）**：中文等需要 IME 的输入无法输入。
- **音量键未必送得到应用**：映射表里有，但 Windows 通常把音量键交给外壳处理；本仓库没有
  「按键确实到达窗口」的实测（`SelfTest.cs:111-116` 只验证映射表本身）。
- **边缘手势要贴边**：iOS 的「上滑回主屏」「下拉控制中心」要求从画面边缘开始拖；
  上游 app 有「边缘带吸附」逻辑（`docs/audit/02-app-build.md` 的 P0 表），本启动器**没有实现**。
- 键盘事件只在画面区获得焦点后发出；点一下画面即可。

## 8. 日志

- 文件：`%LOCALAPPDATA%\iDroidWin\logs\iDroidWin-YYYYMMDD.log`，每日一个，UTF-8，追加写
  （`windows/iDroidWin/Log.cs:20-27,30-58`）。写失败被吞掉，不会拖垮界面。
- 界面：Logs 页实时追加；内存里保留最近 500 行（`Log.cs:44-46`）。
- 运行层输出带前缀转发进同一份日志：`[wsl]`、`[wsl!]`（stderr）、`[qemu]`、`[qemu!]`
  （`RuntimeManager.cs:140-141`）。
- `Copy all` 把文本框内容复制到 **Windows 剪贴板**——这与「iOS 与 Windows 剪贴板互通」无关，后者未实现。

## 9. 安全退出

- **推荐**：先 `Stop`，等状态回到 `Stopped`，再关窗口。
- `Stop` 的顺序：断开面板链路 → 请求运行层停止 → 最多等 15 秒 → 超时则杀整个进程树
  （`RuntimeManager.cs:163-202`）。请求方式按模式不同：
  - WSL：`wsl -d <发行版> -- bash -lc "pkill -TERM -f '/usr/local/bin/ikernel'"`（`:179`）。
    这要求 `ikernel` 确实装在 `/usr/local/bin/ikernel`，否则只能等超时后强杀。
  - QEMU：连 `127.0.0.1:(面板端口+1000)` 的 QEMU monitor，发 `system_powerdown\n`（`:204-222`）。
    这条路径要求运行层真的暴露了 monitor，否则同样退化为强杀。
- **关窗口**等同于 `Stop`，只是预算 6 秒（`MainForm.cs:610-622`）。
- 不建议在任务管理器里直接结束 `wsl.exe`/`qemu-system-aarch64.exe`：guest 的 APFS 磁盘
  可能留下未清理状态。仓库里没有 boot 期 `fsck` 行为的证据
  （`docs/audit/03-fwprep-guest-gpu.md` 第 8 节「无法确认」#1），所以这条是保守建议，不是实测结论。

## 10. 数据位置

| 路径 | 内容 | 证据 |
| --- | --- | --- |
| `%LOCALAPPDATA%\iDroidWin\` | 全部用户数据根 | `Config.cs:24-31` |
| `…\config.json` | 全部设置（含 IPSW 路径、数据目录） | `Config.cs:33,56-60` |
| `…\firmware\` | 三个 IPSW 成员与 `.part` 临时文件 | `Config.cs:62`；`FirmwareDownloader.cs:46,56-57` |
| `…\logs\` | 每日日志 | `Config.cs:64` |
| `…\root\` | **预留**给 guest root 的路径（`Config.cs:63`），启动器自己不创建、不使用；真正的 root 在运行层里 | 同上 |

- 环境变量 **`IDROIDWIN_DATA`** 可以整体改掉数据根，便于便携部署与测试
  （`Config.cs:28-29`）；优先级高于 `%LOCALAPPDATA%`。注意它必须在启动 exe 前设置。
- `config.json` 损坏不会让启动器起不来：解析失败即回落到默认值（`Config.cs:35-54`）。
- **rootfs 不在 Windows 侧**：`/opt/idroid/root`（WSL）或 guest 磁盘里（QEMU），由运行层的
  `fwprep install` 生成；里面包含 Apple 的固件内容，受 Apple 的许可约束。

## 11. 卸载

1. `Stop`，退出启动器。
2. 删启动器目录（exe 与同目录的 `runtime\` 如果存在）。
3. 删 `%LOCALAPPDATA%\iDroidWin`（或 `IDROIDWIN_DATA` 指向的目录）。这包括约 11 GB 的固件成员。
4. ARM64 + WSL2：`wsl --unregister iDroid` 会删掉该发行版的 ext4 虚拟磁盘，
   连同里面的 root、ikernel、固件——这一步不可恢复。若你把发行版装在别的名字下，
   换成那个名字。
5. x64 + QEMU：删掉 guest 的 `qcow2` 磁盘镜像与 UEFI 变量存储；这些通常在你自己建的目录里。
6. 固件是 Apple 的软件，删不删由你（README 已说明：本仓库不含、也不分发 Apple 二进制）。

## 12. 明确未实现（不要当成 bug）

| 能力 | 状态 | 证据 |
| --- | --- | --- |
| **GPU 零拷贝显示链路**（`AHardwareBuffer`/`SOCK_SEQPACKET`/`IDBF`/`IDFR`/`IDRL`/`IDSH`） | 未实现。上游那条路径与 Android 深度绑定，Windows 侧没有等价实现 | `src/kernel/display_link.h:3-44`；`docs/PORTING_AUDIT.md` 3.1 节 |
| **音频**（`IDAU` + PCM，端口 = 面板端口 + 1） | 未实现。启动器只实现面板端口，没有音频客户端 | `src/kernel/hostlink.h:45-51`；`docs/PORTING_AUDIT.md` 3.1 节 |
| **传感器**（`IDSN`/`IDDM`，加速度/陀螺/磁力/姿态） | 未实现。`IDSR` 只被记录进日志，从不发样本 | `MainForm.cs:467`；`hostlink.h:29-41` |
| **相机** | 未实现 | `docs/PORTING_AUDIT.md` 3.1 节 |
| **IPA 安装** | 未实现。没有文件关联、没有拖放、没有 inbox 写入 | 同上 |
| **剪贴板互通** | 未实现 | 同上（`Copy all` 只复制日志文本） |
| **多指触摸 / 边缘带吸附 / 触感 / 电池与音量同步** | 未实现 | `docs/audit/02-app-build.md` 的优先级表 |
| **启动器内准备固件** | 未实现：只下载，不 `fwprep` | `MainForm.cs:221-225` |
| **面板端口自动发现（`panel.port`）与就绪探测** | 未实现：只用设置里的端口；连上即认为就绪，不读 `IDPW` | `PanelClient.cs:50-60`；对照 `docs/audit/02-app-build.md` P0 |
| **`IDNP`（声明不要 GPU 自己显示的画面）** | 协议方法已写（`PanelClient.cs:192-199`），但**从不调用** | 全文件 grep 无调用点 |
| **刷新率设置** | 未实现：`--refresh` 由运行层的启动脚本决定，启动器不传 | `RuntimeManager.cs:74-135` |
| **更新检查、日志 ZIP 导出、诊断页** | 未实现 | 界面只有 Home/Firmware/Settings/Logs/About |

## 13. 排障速查

| 现象 | 先查 |
| --- | --- |
| 顶栏 `Failed — see log` | Logs 页第一段 stderr（`[wsl!]`/`[qemu!]`）；常见是发行版名不存在或 QEMU 脚本缺失 |
| `Runtime up, waiting for panel` 一直不动 | 运行层里 `ikernel` 是否真在跑；端口是否一致（设置里的 `Panel port` 与 `run.sh` 的 `--panel-port`）；guest 是否已到 `backboardd` |
| `No panel link. Check the runtime log.` | 已超过约 3 分钟重试窗口，见 K-11；`Stop` → `Start` 重来 |
| 画面卡在某一帧、fps 显示 0 | 正常：服务端只在画面变化时发帧（`src/kernel/hostlink.h:103-104`） |
| 点击没反应 | 先点一下画面让画面区拿到焦点；再确认不是点在黑边上 |
| 打字没有大写 | 无修饰键（第 7 节），属已知限制 |
| 停止后 `wsl.exe` 还在 | `ikernel` 不在 `/usr/local/bin/ikernel`，`pkill` 匹配不到，只能等 15 秒强杀 |

## 14. 想深入

- 为什么不能在 Windows 原生跑 `ikernel`：`docs/PORTING_AUDIT.md` 第 1、3 节。
- 启动器与运行层的契约、两种部署：`docs/WINDOWS_DEPLOY.md`。
- 已知缺陷与证据：`docs/KNOWN_ISSUES_WINDOWS.md`。
- 每个上游组件的 Windows 状态：`docs/COMPATIBILITY.md`。
