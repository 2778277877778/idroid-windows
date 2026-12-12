# iDroid Windows 已知问题

按证据记录在 Windows 上会挡住或拖慢 iDroid 的现象。每条给：症状 / 原因（尽量带 `file:line`）/
规避 / 状态。路径约定：`kernel/…`、`tools/…`、`scripts/…`、`spikes/…` 指 `src/` 下的上游源码；
`windows/iDroidWin/…` 指启动器；`docs/…` 指本仓库文档。

**状态图例**

| 状态 | 含义 |
| --- | --- |
| `open` | 确认存在，且没有在代码里修掉；只能靠规避或等待 |
| `unverified` | 很可能存在/很可能不存在，但仓库里**没有**实测证据，不能写成结论 |
| `fixed` | 已在 `windows-port` 分支或启动器里处理（会指出处理点） |
| `ruled-out` | 结论性排除：不是缺陷，而是这条路根本不通（有证据） |

先说一句总的口径：**本仓库没有任何一次 iOS 在 Windows 上启动成功的证据**。所以下面没有
「启动到第几屏卡住」这类条目——那些需要有人真的跑起来才能写。

## K-1 x64 上的 QEMU TCG 又慢又实验性

- **状态**：`open`（无实测数据）
- **症状**：x64 Windows 只能全系统模拟 arm64。客户机能启动、可能能跑，但交互速度不可预期。
- **原因**：iDroid 不做指令翻译，guest 的 arm64 代码要在 QEMU TCG 里逐条译码
  （`docs/WINDOWS_ARCHITECTURE.md` 第 2 节方案 C：性能评分 1–2）。真机基线是「首启约 40 秒到
  Home Screen、之后 <1 分钟」（`src/KNOWN-ISSUES.md:52-54`），TCG 下仓库没有任何对照数据。
- **规避**：
  1. 能用 ARM64 Windows + WSL2 就别用 QEMU（零翻译，`docs/WINDOWS_DEPLOY.md` §1）；
  2. 用 `--remote` 思路：把 Linux/arm64 主机留在别处，Windows 只当面板客户端
     （`RuntimeManager.cs:56-60`）；
  3. 把首启耗时分阶段测（准备 / boot / Home Screen），不要用绝对秒数判定"卡死"。
- **证据**：`docs/audit/04-runtime-tests.md` 第 8 节第 2 条（明确写"仓库无任何 TCG 数据，标注为推断"）。

## K-2 qemu-user 不能承载 ikernel（结论性）

- **状态**：`ruled-out`
- **症状**：有人会想 `qemu-aarch64` 用户态 + 原生 Windows `ikernel`，这条路走不通。
- **原因**：`ikernel` 的陷入机制建立在「seccomp 用 `instruction_pointer` 判断 svc 是否落在 guest 区间」
  （`src/kernel/signals.cpp:697-711`，区间 `0x100000000`–`0x1800000000`）。qemu-user 下执行的是
  QEMU 自己的进程，`seccomp_data.instruction_pointer` 是 QEMU 的 PC，过滤器语义整体错位；
  另外 `prctl(60 /*PR_PAC_SET_ENABLED_KEYS*/)`（`signals.cpp:317-319`）、`process_vm_readv`、
  `pidfd_getfd`、`/proc` 语义也都失真。更糟的是"纯用户态 fast path"能跑一段（`src/kernel/entry.S:78-181`
  不依赖内核特性），会给人"能跑"的错觉，直到遇到未改写的 `svc`。
- **规避**：只有 `qemu-system-aarch64` 全系统 TCG 这一条模拟路（`docs/WINDOWS_DEPLOY.md` §2）。
- **证据**：`docs/audit/01-kernel.md`「qemu-user 为什么不能透明承载」全节；`docs/audit/04-runtime-tests.md` 第 8 节第 1 条。

## K-3 x64 Windows 的 WSL2 不能跑 arm64

- **状态**：`fixed`（启动器直接拒绝并解释）
- **症状**：在 x64 机器上选 `wsl`，一点 `Start` 就报错，不发车。
- **原因**：WSL2 的架构跟随宿主——x64 Windows 上的 WSL2 是 x86_64 Linux 内核，不能原生执行
  arm64 的 `ikernel` 与 iOS 用户态；也没有官方 arm64 发行版可装。
- **处理**：`RuntimeManager.cs:76-81` 检测 `OSArchitecture == Arm64`，否则抛出
  "WSL2 on an x86_64 PC is an x86_64 Linux…Use the QEMU runtime on this machine, or run the launcher on ARM64 Windows."
- **规避**：x64 上用 QEMU（K-1），或换 ARM64 机器。
- **证据**：`docs/WINDOWS_ARCHITECTURE.md` 第 2 节方案 B 的结论列。

## K-4 符号链接权限会打断原生 `fwprep install` / `data`

- **状态**：`open`
- **症状**：在默认配置（未开开发者模式、非管理员）的 Windows 上：
  - `fwprep install` 在 System 卷遇到第一个符号链接就失败：`image.go:297` 的 `os.Symlink` 返回
    `A required privilege is not held by the client.`（Win32 1314）；
  - `fwprep data` 更早失败：`data.go:48` 建 `/var/db/timezone/localtime` 链接即 1314。
- **原因**：Windows 创建符号链接需要 `SeCreateSymbolicLinkPrivilege`（管理员）或开发者模式；
  实测三种 `os.Symlink` 情形（绝对悬空 / 相对存在 / 相对悬空）全部 1314，
  `os.Link` 硬链接反而成功（`docs/audit/03-fwprep-guest-gpu.md` 第 7 节 #7）。
- **规避**：
  1. **首选**：把 `fwprep install` 放进 Linux 运行层跑（`docs/WINDOWS_DEPLOY.md` §A.4），
     那里 links 是普通操作；
  2. 开 Windows 开发者模式或提权后再跑原生 `fwprep`（**未验证**成功路径：开特权后 dangling target
     的行为本仓库没测过，`docs/audit/03-fwprep-guest-gpu.md` 第 8 节 #3）；
  3. 改用"链接记录 + 读取端解析"（`kernel/path.cpp:125-137` 本来就在 guest 命名空间解析目标），
     但这需要改 fwprep 与消费端，属未开工设计。
- **注意口径**：`docs/PORTING_AUDIT.md` §5 把 `data`/`install` 写成"除某一步外可跑"，
  但实测是"在符号链接处就中止"。两者不冲突（说的是"修掉符号链接之后"的剩余阻塞），
  但按实测口径应理解为：**默认 Windows 上这两条都跑不到终点**。
- **证据**：`docs/audit/03-fwprep-guest-gpu.md` 第 5 节（逐子命令）、第 7 节实测 #5。

## K-5 `fwprep data` 的造盘步骤必须调用 `ikernel`

- **状态**：`open`（设计约束，不是缺陷）
- **症状**：只想要 rootfs、不想装 Linux 运行层时，`disks/disk0s1` 造不出来，boot 期磁盘打不开。
- **原因**：`makeDisk` 用 `exec.Command(ikernel, "--root", root, "--scratch", …, "--panel-port", "0",
  "/sbin/newfs_apfs", "-C", "-v", "System", "/dev/disk0s1")`（`tools/fwprep/data.go:258-261`），
  即"用 `ikernel` 跑固件自带的 `newfs_apfs`"。`install` 也复用同一段（`install.go:163-166`），
  且 `-ikernel` 是必填参数（`install.go:65,71-73`）。
- **规避**：
  1. 在 Linux/arm64 运行层里跑一次，之后把 `disks/disk0s1` 当既有产物复用——
     镜像存在时 `data` 会短路跳过 `ikernel`（`data.go:236-238`）；
  2. 不要指望 Windows 原生 `fwprep` 独立完成"从零到可 boot 的 root"。
- **证据**：`docs/audit/03-fwprep-guest-gpu.md` 第 4 节；`docs/PORTING_AUDIT.md` §5。

## K-6 面板链路封顶 30 FPS

- **状态**：`open`（设计上限）
- **症状**：画面能到 30 FPS 左右就上不去了；`--refresh 120` 也没用。
- **原因**：`kMaxFps = 30` 是 kernel 常量（`src/kernel/hostlink.h:111`，注释：`at most kMaxFps times a second`）。
  `--refresh` 只改 Core Animation 的节拍与请求的屏幕刷新率（`src/kernel/main.cpp:121-128`）。
  Android 上能超过它是因为走了零拷贝 display link（GPU host 自己下屏），而 Windows 侧**没有**实现那条链路。
- **规避**：无。想更快只能另做 GPU 显示链路（`docs/WINDOWS_ARCHITECTURE.md` §4.3 把它列为"后续"）。
- **证据**：`docs/audit/02-app-build.md`「帧与消息」合计；`docs/PORTING_AUDIT.md` 第 2 节。

## K-7 没有 GPU 加速、音频、传感器（启动器侧）

- **状态**：`open`（未实现，已在界面标注）
- **症状**：画面走 CPU 绘制 + 回环 TCP 拷贝；没有声音；iOS 不知道设备朝向，不自动旋转；
  音量/电池不会双向同步。
- **原因**：
  - GPU：上游零拷贝显示链路依赖 `AHardwareBuffer` + `SOCK_SEQPACKET` + `SCM_RIGHTS`
    （`src/kernel/display_link.h:3-44`、`docs/PORTING_AUDIT.md` 3.1 节），Windows 无对应实现；
    `gpu-host` 本身还直接依赖 `android/hardware_buffer.h`（`docs/audit/03-fwprep-guest-gpu.md` 第 10 节）。
  - 音频：`IDAU` + PCM 在面板端口 +1（`src/kernel/hostlink.h:45-51`），启动器没有音频客户端。
  - 传感器：`IDSR` 只被写进日志，从不发 `IDSN`/`IDDM`（`windows/iDroidWin/MainForm.cs:467`）。
- **规避**：接受 CPU 渲染与无声；需要声音只能等 guest 音频驱动 + Windows 播放端补齐。
- **证据**：`docs/USER_GUIDE.md` 第 12 节；`windows/iDroidWin/MainForm.cs:342-355`（About 页自述）。

## K-8 杀毒软件会拖慢大固件解包

- **状态**：`unverified`
- **症状**：`fwprep install` 解 8.4 GB 卷时明显变慢，或偶发 "文件被占用" 类错误。
- **原因**：解包是海量小文件 + 硬链接/符号链接 + 原子 rename（`image.go:291-310`、`image.go:353-361`、
  `registry.go:776-795`）。实时扫描会逐个拦截；审计里已有一条相关提醒：`writeFileAtomic` 的
  temp+rename 目标可能被杀软持句柄（`docs/audit/03-fwprep-guest-gpu.md` 第 3 节）。
- **规避**：把固件与 root 目录加入排除项；或直接在 WSL2/VM 的 ext4 里跑（推荐，顺带绕开 K-9）。
- **注意**：本仓库**没有**做过"开/关 Defender 的耗时对比"。这是按机制推断，不是测量结果。
- **证据**：`docs/audit/03-fwprep-guest-gpu.md` 第 3 节、第 7 节 #7（名字/权限语义的实测环境）。

## K-9 NTFS 大小写不敏感与非法字符

- **状态**：`open`（部分规避）
- **症状**：解包后文件被静默覆盖、路径错位、或某些名字创建失败。
- **原因**：`image.go:274` 只检查 `/` 与 NUL（`strings.ContainsAny(ent.Name, "/\x00")`），
  而 NTFS 上：`?`、`*`、`\` 创建失败；**`:` 会静默变成 ADS**（`docs/audit/03-fwprep-guest-gpu.md`
  第 7 节 #7 实测）；仅大小写不同的两个路径会互相覆盖。固件里是否真出现这类名字**未知**
  （`docs/audit/03-fwprep-guest-gpu.md` 第 8 节 #2：手上没有固件，无法统计）。
- **规避**：root 与固件都放在 WSL2 的 ext4（或 VM 磁盘）里，别放 `/mnt/c`；必须在 NTFS 上做时，
  先加白名单校验并 dry-run。
- **证据**：`docs/audit/03-fwprep-guest-gpu.md` 第 5 节"名字非法/大小写碰撞"、第 8 节 #2。

## K-10 WSL2 内核是否支持 PAC 关钥（`prctl(60)`）必须实测

- **状态**：`unverified`
- **症状**：如果 WSL2 内核没有 `PR_PAC_SET_ENABLED_KEYS`，`ikernel` 在带 PAuth 的 CPU 上**启动即 fatal**：
  `PR_PAC_SET_ENABLED_KEYS needs Linux 5.13 or later, or a kernel with the backport`。
- **原因**：`signals.cpp:317-319` 的判定是二值——`prctl(60, 0xf)` 失败且 `HWCAP_PACA` 置位就 fatal，
  **没有降级路径**。WSL2 的内核配置（`CONFIG_ARM64_PTR_AUTH` 等）随 Windows 版本变化。
- **规避**：部署前先跑 `spikes/p0probe.c`（它专门打印 `PAC keys disabled: ok` 或错误码），
  别等 boot 到一半才发现；必要时升级/更换 WSL2 内核。
- **证据**：`docs/audit/04-runtime-tests.md` 第 8 节第 4 条；`docs/audit/01-kernel.md` 第 8 节 #7。

## K-11 面板连接窗口约 3 分钟，之后不会自动重连

- **状态**：`open`（启动器行为）
- **症状**：首次 boot 超过 3 分钟时，画面一直黑、顶栏停在 `Runtime up, waiting for panel` 或
  `No panel link. Check the runtime log.`，即使 iOS 后来起来了也不会自己接上。
- **原因**：`TryConnectAsync` 每 2 秒试一次，`_connectAttempts > 90` 就停表并放弃
  （`windows/iDroidWin/MainForm.cs:445-494`，`:486-491`）；重连计时器只在 `Start` 或链路被动断开时重启。
  首次 boot 要迁移 49 个系统 App，可能远超声明的 40 秒（`docs/development.md`「First boot of a new Data volume」）。
- **规避**：等运行层日志显示面板端口已监听后 `Stop` → `Start`；或先用 `remote` 模式把客户端指向
  已跑起来的 host。QEMU 下这条尤其容易踩（K-1）。
- **证据**：`MainForm.cs:445-494`；`docs/development.md:105-106`（面板在 boot 约 20 秒后开始服务）。

## K-12 启动器没有 QEMU 运行层脚本

- **状态**：`open`
- **症状**：x64 上点 `Start` 直接报 `QEMU runtime is not provisioned: …\runtime\qemu\start.ps1 is missing`。
- **原因**：`RuntimeManager.cs:106-135` 只负责 `powershell.exe -File <脚本> -MemoryMb -Cpus -PanelPort`，
  而 `windows/iDroidWin/` 目录里没有 `runtime\`；`docs/WINDOWS_ARCHITECTURE.md` §4.2 把它当成
  "随包/按需下载"的一部分，实现尚未落地。
- **规避**：按 `docs/WINDOWS_DEPLOY.md` §B.4 的契约自己写一个（接受三个参数、前台运行、
  monitor 在 `PanelPort+1000`），或走 §5 的手动回退命令。
- **证据**：`RuntimeManager.cs:108-113`；仓库目录清单（`windows/iDroidWin/` 仅 `.cs` 与 `app.manifest`）。

## K-13 默认 VM 内存 4096 MB 低于 8 GB 门槛

- **状态**：`open`（配置默认值）
- **症状**：QEMU 下用默认设置启动，可能在 boot 中因内存不足失败或极慢。
- **原因**：`AppConfig.VmMemoryMb = 4096`（`windows/iDroidWin/Config.cs:14`），而 `ikernel` 启动即建
  8 GiB arena（`src/kernel/shm.cpp:27`），README 要求 8 GB（`src/README.md:88`）。
  设置页虽然允许到 12288（`MainForm.cs:251-254`），但默认值没有跟着改。
- **规避**：部署时把 VM memory 设为 **8192**（`docs/WINDOWS_DEPLOY.md` §B.4）。
- **证据**：`Config.cs:14`；`docs/WINDOWS_ARCHITECTURE.md` §4.3（"QEMU needs 4-8 GB"）。

## K-14 128 GiB 磁盘镜像在 NTFS 上不稀疏

- **状态**：`open`
- **症状**：Windows 原生跑 `fwprep data` 时，`Truncate(128 GiB)` 直接 ENOSPC；或在空间够的卷上
  成功但 **未标 sparse**，之后复制/备份按 128 GiB 处理。
- **原因**：`data.go:246` 的 `f.Truncate(128 << 30)` 注释写 "sparse"，但代码没有先
  `FSCTL_SET_SPARSE`。实测：卷余 112 GB 时失败；余量足够时 `fsutil sparse queryflag` 报
  "NOT set as sparse"，`queryAllocRanges` 只分配 4 KB（`docs/audit/03-fwprep-guest-gpu.md` 第 7 节 #6）。
- **规避**：在 ext4（WSL2/VM）里造盘；或在 NTFS 上先手工标 sparse 再跑，并预留 128 GiB 的逻辑空间。
- **证据**：`data.go:242-250`；`docs/audit/03-fwprep-guest-gpu.md` 第 7 节 #6、第 8 节 #4。

## K-15 输入只有单指、无修饰键、无 IME、无边缘带吸附

- **状态**：`open`（实现范围）
- **症状**：不能双指缩放；大写字母与 Ctrl 快捷键到不了 iOS；中文打不进去；
  iOS 的"上滑回主屏/下拉控制中心"要精确贴边才可能触发。
- **原因**：启动器只发 finger 0（`windows/iDroidWin/PanelSurface.cs:163-196`）；
  `TryMap` 没有 `Shift`/`Ctrl`/`Alt`（`PanelSurface.cs:239-283`）；
  上游 app 的边缘带吸附逻辑（`docs/audit/02-app-build.md` P0 表）没有移植。
- **规避**：只做单指操作；需要键盘输入时用 iOS 屏幕键盘；需要回主屏用 `Esc`/右键。
- **证据**：`docs/USER_GUIDE.md` 第 7 节；`windows/iDroidWin/SelfTest.cs:111-116`（只验证映射表）。

## K-16 "选择本地 IPSW"未接线；不读 `panel.port`

- **状态**：`open`
- **症状**：选了本地 IPSW 之后没有任何后续动作；若运行层把面板端口挪到了别的值，
  启动器仍然连设置里的端口。
- **原因**：`IpswPath` 只被保存与显示，下载与准备流程都不读（`MainForm.cs:188-198`、`534-545`）；
  `PanelClient.Connect(host, cfg.PanelPort)` 直接用设置值，没有读 Android 侧的 `files/panel.port`
  发现机制（对照 `docs/audit/02-app-build.md` 的 P0 行）。
- **规避**：固件用 `docs/WINDOWS_DEPLOY.md` 的命令手工准备；端口冲突时手动改设置并保持与
  `run.sh` 一致。
- **证据**：`MainForm.cs:188-198`；`Config.cs:16`；`PanelClient.cs:50-60`。

## K-17 QEMU TCG 下 iOS 启动画面可显示，但 SpringBoard 主屏幕未出现

- **状态**：`open`（阻塞主屏幕）
- **症状**：`ikernel` 启动后串口显示 `launchd ... Early boot complete. Continuing system boot.`
  与 `ikernel: panel link on 0.0.0.0:27042`；Windows 侧已经能收到真实 iOS 帧
  （`frame 1170x2532 seq=3`，Apple logo，见 `docs/images/windows-ios-boot-logo.png`）。
  `--log load` 还能看到 `posix_spawn`/`exec` 启动 `SpringBoard`、`runningboardd`、
  `backboardd`。但启动画面之后 20+ 分钟仍停在 `seq=3`，没有后续帧、没有主屏幕。
  早期用 `-cpu max`（PAuth 开）时还会有 `chronod`/`lockdownd` 的 `XPC API Misuse`
  abort；改用 `-cpu max,pauth=off` + `fwprep cache -nopauth` 后该 abort 消失。
- **进程状态**：通过 guest 内调试 shell 读取 `/proc`：SpringBoard (pid 678, 13 线程)、
  runningboardd (679, 15)、backboardd (686, 26) 均为 `S (sleeping)`，wchan 都是
  `futex_wait_queue`；`kill -30 678` 能打出各线程 PC/LR。用 `trap_names.inc` 解码：
  SpringBoard 主线程 `x16=544` = `ulock_wait2`（等 `0x1ede31958` 这个 ulock），
  backboardd 线程 `x16=-47` = `mach_msg2_trap`。即 **SpringBoard 等锁、backboardd 等
  Mach 消息**，不是进程崩溃。
- **原因**：PAuth 已确认是一个因素：`-cpu max,pauth=off` 让 chronod/lockdownd 的 XPC abort
  消失；再配合 `fwprep cache -nopauth` 重写 shared cache、移除 chronod/installd job 后，
  SpringBoard/backboardd 能启动并存活，但停在启动画面，等待某个 futex/XPC 事件。
  其余已排除：4 CPU/1 CPU、QEMU 11.1.4/11.0.2、8 GB/12 GB guest RAM、`sve=off`、
  `CA_DISABLE_ASYNCHRONOUS=1`、`disabled.plist` 禁用 job（launchd 仍启动 chronod）。
  `--log missing` 显示启动期有 `map_with_linking_np`、`necp_session_open`、
  `__disable_threadsignal` 等 ENOSYS，但 abort 前没有新的缺失 syscall。不是 Windows
  启动器或固件准备的问题（`fwprep install` 的 `step data`/`step done` 已成功）。
- **规避**：无（当前无法进入主屏幕）。把同一 `disk0.img` 放到 ARM64 Windows + WSL2 或真实
  arm64 Linux 上启动，可判断是否 TCG 特有；当前 `disk0.img` 使用 nopauth cache，启动时必须
  `-cpu max,pauth=off`（`start-idroid.ps1` 已默认）。
- **证据**：`docs/WINDOWS_RUNTIME_EVIDENCE.md` §6-7；`runtime/vm/ios-boot4.log` 到
  `ios-boot14-nojobs.log`；`runtime/vm/disable-jobs.log`、`cache-nopauth.log`、
  `remove-jobs2.log`、`ios-boot10-missing.log`。

## 不是问题（口径澄清）

- **画面卡住不动、fps 掉到 0**：服务端只在画面变化时发帧（`src/kernel/hostlink.h:103-104`），
  静止桌面就是没有帧，不是链路坏。
- **Wi-Fi 显示关闭、无蜂窝**：上游已知，iOS 仍通过宿主的连接上网（`src/KNOWN-ISSUES.md:40-42`）。
- **没有锁屏、侧键不锁**：`fwprep data` 默认写 `SBDontLockEver`（`docs/development.md`「Data volume」），
  要保留加 `IDROID_LOCKSCREEN=1`。
- **首次 boot 慢但最终到 Home**：上游判据是"数分钟仍未到即卡死"（`src/KNOWN-ISSUES.md:54`）；
  QEMU 下这条判据不适用（K-1）。

## 怎么报告

给三样东西：`%LOCALAPPDATA%\iDroidWin\logs\iDroidWin-YYYYMMDD.log` 的相关片段、
运行层自己的日志（`ikernel` 的 stderr / QEMU 串口）、以及你实际执行的命令与设置值
（发行版名、面板端口、VM 内存）。没有这三样，无法判断是工程问题还是环境问题。
