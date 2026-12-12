# 02 · Android App 与构建体系审计（`app/` / `scripts/` / `Dockerfile` / CI）

审计对象：`C:\deepseekharnessWORKPLACE\idroid-win\src`，commit `45d4d35`。
范围：`app/`（Java + JNI + manifest + res）、`scripts/`、根 `CMakeLists.txt`、`Dockerfile`、`docker/`、`.github/workflows/`。
阅读顺序：`AGENTS.md` → `docs/architecture.md` → `docs/building.md` → `docs/development.md`（已读）。

---

## 摘要

1. **app 的本质是「一台手机的替身」**：它把 `ikernel`（`libikernel.so`）当可执行文件 `fork/exec`，把 iOS 的每个进程变成自己进程的子进程（同 UID、同 sandbox），并在自己窗口里扮演面板、触摸屏、传感器、扬声器、振动器、电池表、相机（`docs/architecture.md:33-36`）。
2. **前端与内核之间只有「链接（link）」**，没有 Android Binder/Service 边界：面板链路是 `127.0.0.1:27042` 的裸 TCP（`kernel/hostlink.h:8-43`），音频是 `PORT+1`（`kernel/hostlink.h:45-51`），其余（电池/音量/振动/相机/固件安装描述符）都是 **Unix domain socket**，路径放在 app 私有 `files/` 下（`app/src/.../BatteryLink.java:42-44`、`VolumeLink.java:64`、`HapticLink.java:53-57`、`CameraLink.java:73-77`）。
3. **协议文档足以重写一个 Windows 客户端**：帧、电源、传感器速率、触摸、按键、滚轮、传感器样本、设备运动全部小端定长、魔数自描述（`kernel/hostlink.h:8-43`），且有 `PanelLink.java`、`tools/panel.py`、`docker/web-panel.py` 三份独立实现可交叉验证。真正的难点不在协议，而在 **零拷贝显示链路**（`AHardwareBuffer` + `ASurfaceControl`，`app/jni/display.c`）与 **音频漂移补偿**（`AudioLink.java:85-118`）。
4. **致命约束：`ikernel` 不能在 Windows 上运行**。它是静态链接的 **arm64 Linux ELF**，依赖 `seccomp` 陷阱、`fork`、`prctl(PR_PAC_SET_ENABLED_KEYS)`、`pidfd_getfd`（`CMakeLists.txt:13-49`，`scripts/build.sh:7-11`，`Setup.java:135-152`）。因此 Windows 侧只有两条路：
   - **A. 远程客户端**（推荐、可先做）：Windows 只实现「面板链路客户端 + 启动/管理远端 host」，iOS 跑在 arm64 Linux（WSL2 arm64 / ARM 服务器 / Docker 容器 / 真机 Android）上。
   - **B. 真移植**：重写 ikernel 的 Linux 依赖层为 Windows 等价物（`fork`→`CreateProcess`、`seccomp`→VEH/单步、共享 arena→section、Unix socket→命名管道）。工作量与风险都远超「前端」范畴，本次审计不建议。
5. **构建面结论**：APK 全链路（`aapt2/javac/d8/apksigner` + NDK + Go）在 **POSIX shell** 下完成，没有 Gradle（`scripts/build-apk.sh`）；CI 只在 macOS（`xcode-27`）与 Ubuntu（x64/arm64）上跑（`.github/workflows/apk.yml:32`、`test.yml:51,114`、`docker.yml:47`）。**Windows 上唯一「不可替代」的环节是 iOS SDK 侧**（`guest/`、Metal bundle、`tests/guest`，`scripts/build-guest.sh:26-27`、`build-gpu.sh:54`）。
6. **Docker / Web viewer 可复用但有损**：`docker/web-panel.py` 是纯 HTTP（**没有 WebSocket**），帧走 `multipart/x-mixed-replace` MJPEG，输入走 `fetch POST`（`web-panel.py:56,215-231,386-414`）。它丢掉了传感器、音频、display link、零拷贝；其价值是「协议参考实现」而非「产品级 viewer」。

---

## Android API 依赖表

状态含义：`已确认`=代码明确且行为清楚；`可用替代`=Windows 有等价物；`需重写`=有等价物但语义差异大；`不可移植`=Windows 无对应或成本不可接受。

| 模块 | 原平台依赖 | 实际功能 | Windows 替代方案 | 难度 | 状态 |
| --- | --- | --- | --- | --- | --- |
| 应用入口/生命周期 | `Activity`（`MainActivity.java:59,281,287,305,436`、`onNewIntent:91`、`onWindowFocusChanged:294`） | 单 Activity 承载整台手机；配置变更自行处理（manifest `configChanges`） | Win32 窗口 + 自管状态机；等价 | 低 | 可用替代 |
| 设置/引导页 | `SettingsActivity.java:33`、`SetupActivity.java:40`（`Step` 枚举 6 步） | 首次运行引导、设备/GPU/后台限制/固件检查 | WinUI XAML 多页 | 低 | 可用替代 |
| 屏幕呈现 | `SurfaceView` + `SurfaceHolder` + `lockHardwareCanvas`（`PanelView.java:46,240-266,407,431`） | 把链接帧画到面板矩形，居中、按比例、黑边 | `SwapChainPanel`/子 HWND + D3D11/D2D；等价 | 低 | 可用替代 |
| 零拷贝显示 | `ANativeWindow_fromSurface`、`ASurfaceControl_createFromWindow`、`ASurfaceTransaction_*`、`AHardwareBuffer`（`app/jni/display.c:326-327,150-175,232`） | GPU 路径下把 guest 的 swapchain image 直接挂成 layer，不经 bitmap | 需重写为 **Vulkan external memory / D3D11 shared texture**，且需在 host 侧改协议（`display_link.h` 传的是 AHardwareBuffer handle） | 高 | 需重写 |
| 显示链路（传输） | Unix `SOCK_SEQPACKET` + `SCM_RIGHTS` fd 传递（`display.c:295,208-227`） | 每帧一条 `IDFR` 包 + sync fence fd；回送 `IDRL` | AF_UNIX 可用但 fd 传递语义不同；或改 TCP+显式帧完成 ACK | 高 | 需重写 |
| 刷新率 | `Display.Mode`/`preferredDisplayModeId`（`PanelView.java:606-630`）、`ASurfaceTransaction_setFrameRateWithChangeStrategy`（`display.c:84-95`）、`DisplayManager.getSupportedModes`（`Gpu.java:328-330`） | 让屏幕与 iOS 的绘制节拍同频（如 120Hz；`--refresh`） | DXGI `IDXGISwapChain::Present(DXGI_PRESENT_...)` + `IDXGIOutput::WaitForVBlank`；VRR 另说 | 中 | 需重写 |
| 定时/动画 | `Choreographer.postFrameCallback`（`PanelView.java:133-137,492`、`WatchCase.java:632`） | 开机动画与擦除淡入的逐帧驱动 | `CompositionTarget::Rendering` / 定时器+vsync | 低 | 可用替代 |
| 输入：触摸 | `MotionEvent`（`PanelView.java:851-868,870-942`），含 **历史采样** `getHistoricalX/Y`（`:908-917`）与纳秒时间戳（`:682-688`） | 5 指（`MAX_FINGERS:68`）归一化坐标 + `IDTM` 时间 | Win32 `WM_POINTER`/原始输入；鼠标→单指、触摸屏直通；历史采样需要 `GetPointerFrameInfoHistory` | 中 | 可用替代 |
| 输入：边缘带 | `getResources().getDisplayMetrics().ydpi`（`PanelView.java:700-709`，`RIM_MM=5`） | 靠近上下缘的落点吸附到面板边缘（iOS 的 Home/控制中心靠「从玻璃外来」判定） | 用 `GetDpiForWindow`+物理尺寸换算，语义需重调 | 中 | 需重写 |
| 输入：按键 | `dispatchKeyEvent`（`MainActivity.java:189-212`）+ HID usage 表（`PanelLink.java:35,37`） | 音量键→iOS 音量；Power/Home；手表 Digital Crown | 键盘映射（Volume Up/Down、Home、Esc=Home、F 键自定义） | 低 | 可用替代 |
| 输入：返回手势 | `OnBackInvokedDispatcher` / `OnBackAnimationCallback` / `BackEvent`（`MainActivity.java:144-179`）、pre-14 用 `ACTION_CANCEL` 猜边缘（`PanelView.java:825-848`） | 左缘= iOS 边缘返回（跟随手指），右缘/按钮= Home | 无系统手势；用鼠标左缘拖动模拟、Esc/右键=Home | 中 | 需重写 |
| 沉浸式全屏 | `WindowInsetsController.hide(systemBars)`（`MainActivity.java:262-267`）、legacy `SYSTEM_UI_FLAG_*`（`:270-278`）、`setDecorFitsSystemWindows(false)`（`:71`） | 隐藏状态栏/导航栏、短暂 peek 后 2s 再隐藏（`:24,226-240`） | 无边框窗口全屏；无需 peek 逻辑 | 低 | 可省略 |
| 刘海/挖孔 | `layoutInDisplayCutoutMode`（`MainActivity.java:214-222`） | 允许画进 cutout | 无对应概念 | 低 | 可省略 |
| 常亮 | `FLAG_KEEP_SCREEN_ON`（`MainActivity.java:67`） | 跟随 iOS 电源状态前先保活 | `SetThreadExecutionState(ES_DISPLAY_REQUIRED)` | 低 | 可用替代 |
| 传感器 | `SensorManager` + `SensorEventListener`（`MotionSensors.java:42,60-83,99-108`），`TYPE_GAME_ROTATION_VECTOR`（`:46`）、`TYPE_GYROSCOPE`/`LINEAR_ACCELERATION`（`:47-48`）、`getQuaternionFromVector`（`:134`） | 加速度/陀螺/磁力→`IDSN`；姿态融合→`IDDM`；重力→`IDSN orientation`（`:158-185`） | PC 无此硬件：UI 开关 + 键盘模拟倾斜，或接 Windows Sensor API（少见）；也可完全关闭（iOS 自动锁屏旋转会停） | 中 | 需重写 |
| 音频输出 | `AudioTrack`（`AudioLink.java:72-83`）、`setPlaybackRate` 漂移修正（`:109-115`）、80ms 缓冲目标（`:85`） | 播放 `IDAU` 后的 PCM，丢/补保持低延迟 | WASAPI shared/exclusive 环形缓冲 + 重采样；`setPlaybackRate`（变速不变调）无对应，需自建微调 | 中 | 需重写 |
| 音量/铃声 | `AudioManager`（`MainActivity.java:73-74,425-433`）、`RINGER_MODE_CHANGED_ACTION`（`:338-341`）、`AudioDeviceCallback`（`:336,400-403`） | iOS 音量 ↔ 系统媒体音量；静音/振动 = 静音开关合上 | WASAPI `ISimpleAudioVolume`（仅本进程会话）；「铃声模式」用设置项模拟 | 中 | 需重写 |
| 振动 | `Vibrator`/`VibrationEffect`（`Haptics.java:52,60-102,25`）、预定义 tap（`:83-89`）、`HapticFeedbackConstants`（`WatchCase.java:564`） | iOS 用波形表达触感，app 反向识别为 tap/长振（`HapticLink.java:20-26`） | 无马达；可做「视觉/声音反馈」或忽略 | 低 | 可省略 |
| 剪贴板 | `ClipboardManager.setPrimaryClip`（`SetupActivity.java:265,306`） | 只用于把 `adb` 命令复制给用户 | Win32 剪贴板；等价 | 低 | 可用替代 |
| 电池 | `BatteryManager` + sticky `ACTION_BATTERY_CHANGED`（`BatteryLink.java:60-68,97-134`）、`EXTRA_CYCLE_COUNT`（`:117`） | 40 字节 `IDBT` 记录→iOS powerd | `GetSystemPowerStatus`（无温度/电流/循环数，填 -1 即可） | 低 | 可用替代 |
| 前台服务/通知 | `Service` + `startForeground` + `NotificationChannel`（`DownloadService.java:25,43,68,117-156`） | 固件下载/安装离开界面继续 | 无「前台服务」概念；托盘图标 + 无窗口后台线程 | 低 | 可用替代 |
| 唤醒/网络锁 | `PowerManager.WakeLock`、`WifiManager.WifiLock`（`DownloadService.java:75-78`） | 下载期间不休眠 | `SetThreadExecutionState`；网络锁不需要 | 低 | 可用替代 |
| 网络（下载） | `HttpURLConnection` + `Range`（`FirmwareDownload.java:16,36-40,65-67`） | 6 并发、32MiB 分块、断点续传、CRC 校验，约 11GB | WinHTTP/libcurl；逻辑可原样照搬 | 低 | 可用替代 |
| 网络（更新） | `HttpURLConnection` + `org.json`（`UpdateCheck.java:35,168-178`） | GitHub Releases API 检查新版本 | 同左 | 低 | 可用替代 |
| 进程管理 | `ProcessBuilder` + `nativeLibraryDir/lib*.so`（`Kernel.java:62-98`、`Gpu.java:88-103`、`FirmwareInstall.java:103`）、`/proc` 扫描 + `readlink exe` + `killProcess`（`Kernel.java:336-402`） | 启动 ikernel/gpu-host/fwprep；清理上一次 boot 的残留进程 | `CreateProcess` + `EnumProcesses`/`QueryFullProcessImageName`；等价 | 中 | 可用替代 |
| 私有存储 | `Context.getFilesDir()`（`Device.java:86-91`） | 全部数据（root/firmware/日志/socket），无外部存储权限 | `%LOCALAPPDATA%\iDroid`；无 scoped storage 问题 | 低 | 可用替代 |
| 权限 | manifest `CAMERA`/`INTERNET`/`VIBRATE`/`POST_NOTIFICATIONS` 等（`AndroidManifest.xml:7-20`）；运行时申请（`MainActivity.java:406-410`） | 相机、网络、振动、通知 | 无运行时权限模型（相机需 Windows 隐私设置） | 低 | 可省略 |
| 文件观察 | `FileObserver`（`HomeReady.java:50-56`） | 监听 `root/private/var/idroid/home-ready` → 面板结束开机动画 | `ReadDirectoryChangesW` 或轮询 mtime | 低 | 可用替代 |
| IPC：Unix socket | `LocalSocket`/`LocalServerSocket`（`HapticLink.java:55-58`、`BatteryLink.java:176`、`VolumeLink.java:64`、`CameraLink.java:73-77`）、`getPeerCredentials().getUid()` 校验（`HapticLink.java:93`、`BatteryLink.java:177`、`FirmwareInstall.java:193`） | 电池/音量/振动/相机/本地 IPSW 的 fd 交接 | 命名管道；UID 校验→同一用户/句柄继承 | 中 | 需重写 |
| IPC：fd 传递 | `LocalSocket.setFileDescriptorsForSend` + `SCM_RIGHTS`（`FirmwareInstall.java:181-201`） | 把已授权的 IPSW fd 交给 `fwprep` | `DuplicateHandle` + 继承句柄 | 中 | 需重写 |
| Intent：装 IPA | manifest `ACTION_SEND`/`SEND_MULTIPLE`/`VIEW` + 5 种 MIME（`AndroidManifest.xml:68-99`）、`InstallActivity.java:20-58`、`Installer.java:63-103` | 分享/打开 `.ipa` → 解包 `Payload/` 到 `root/private/var/mobile/Media/iDroidInbox`，写 `.wake` FIFO 唤醒 guest daemon | 文件关联（`.ipa`）+ 拖放；写 inbox + 命名管道唤醒（host 在 Linux 侧时需走共享目录/SSH） | 中 | 需重写 |
| ContentProvider | `LogProvider.java:21-54`（只读 `ParcelFileDescriptor`） | 把日志 ZIP 分享给别的 app | 无对应；直接「另存为」 | 低 | 可省略 |
| 相机 | Camera2 + `ImageReader`（`CameraLink.java:17-18`）+ `LocalSocket` 流（`:102-123`，首字节为镜头号） | 把 Android 相机喂给 iOS 的 `cameracaptured` | Media Foundation + 自定义管道；仅在需要 guest 相机时 | 高 | 可省略 |
| 无障碍/其他 | `Os.stat/readlink/kill/prctl/symlink/rename`（`Kernel.java:358-372`、`GuestFiles.java:99-108`、`Setup.java:144`） | 进程可按 UID 过滤；时区软链；PAuth 探测 | 等价 Win32 API（符号链接需特权→改为复制） | 中 | 需重写 |

补充结论：**app 完全没有使用** `MANAGE_EXTERNAL_STORAGE`、scoped storage、`MediaStore`、`WebView`、`ClipboardManager` 读写 iOS 剪贴板、`SensorManager` 之外的系统服务；manifest 只有 8 个权限（`AndroidManifest.xml:7-20`），`targetSdkVersion=33`、`minSdkVersion=26`（`:6`），`extractNativeLibs=true`（`:26`，native lib 必须落盘才能 exec）。

---

## 面板链路协议（足以实现 Windows 客户端）

### 端口与拓扑

| 链路 | 端点 | 服务者 | 证据 |
| --- | --- | --- | --- |
| 面板（帧/输入/传感器） | TCP `127.0.0.1:27042`，`listen(4)`，多客户端 | 拥有 framebuffer 的 guest 进程（`backboardd`），约 boot 后 20s 起 | `kernel/hostlink.cpp:337,343`；`kernel/hostlink.h:42-43`；`docs/development.md:105-107` |
| 音频 | TCP `127.0.0.1:27043`（= 面板端口 +1），`listen(1)` | `audiomxd`（打开 `/dev/idroid-audio` 时） | `hostlink.cpp:448,453`；`hostlink.h:45-51` |
| 音量 | `files/volume.sock`（AF_UNIX，`--root` 的父目录） | 打开 `/dev/idroid-volume` 的进程 | `kernel/main.cpp:151-154`；`VolumeLink.java:64` |
| 电池 | `files/battery.sock`（AF_UNIX） | `launchd`（第一个进程，最早起来） | `hostlink.h:53-60`；`BatteryLink.java:42-44`；`Kernel.java:67-68` |
| 振动 | `files/haptic.sock`（AF_UNIX `SOCK_SEQPACKET`） | app 自己监听，guest 驱动连入 | `HapticLink.java:53-58` |
| 相机 | `files/camera.sock`（AF_UNIX `SOCK_STREAM`） | app 自己监听 | `CameraLink.java:73-77,102-108` |

端口可被挪走：app 在 boot 前探测 `27042/27043` 是否可 bind，冲突则试 `27044+` 起的偶数对（`Kernel.java:270-296`），并把结果写 `files/panel.port`（`:299-324`）；`ikernel.args` 里的 `--panel-port` 优先级最高，`0` 表示关闭链路（`:246-263`，`main.cpp:119`）。**客户端连接前应先读 `panel.port`（若存在）。**

### 帧与消息（全部小端）

服务端 → 客户端（16 字节定长头 + 可选载荷）：

| magic | 字段 | 载荷 | 语义 |
| --- | --- | --- | --- |
| `IDFB` `0x42464449` | width, height, sequence | `width*height*4` 字节 **RGBA** | 画面变化时才发；CPU 路径最多 30 FPS（`hostlink.h:103-111`）；app 拒绝 >8192 的尺寸（`PanelLink.java:188`） |
| `IDPW` `0x57504449` | on, refresh_hz, 0 | — | 面板电源；**新客户端收到的第一条**（`PanelLink.java:23`，`Kernel.java:227-240` 用它判断「有系统在跑」）；第三字是 iOS 的绘制上限帧率（0=未告知） |
| `IDSR` `0x52534449` | sensor, 间隔微秒, 0 | — | iOS 要求某传感器按此频率采样；`sensor` ∈ {1 accel, 2 gyro, 3 mag, 4 device motion, 5 orientation}（`hostlink.h:71`） |

客户端 → 服务端（20 字节，`IDDM` 为 48 字节）：

| magic | 布局 | 语义 |
| --- | --- | --- |
| `IDTC` `0x43544449` | finger, phase, f32 x, f32 y | 触摸；`phase` 0=down 1=move 2=up 3=cancel；x/y 为 0..1、左上原点（`PanelLink.java:99-105`，`hostlink.h:19-20`） |
| `IDTM` `0x4D544449` | u64 nanos（CLOCK_MONOTONIC）, u64 0 | 之后的事件发生在何时；**不给则按到达时间**。手指速度由它决定（`hostlink.h:21-25`） |
| `IDKY` `0x594B4449` | usage_page, usage, down, 0 | 按键；`0x0C`(Consumer) 配 `0x30` Power / `0xE9` Vol+ / `0xEA` Vol- / `0x40` Home；`0x0B`(Telephony) 配 `0x2E` = 铃声开关（`PanelLink.java:35-37,132-144`） |
| `IDCR` `0x52434449` | f32 turn, 0,0,0 | 滚轮（手表 Digital Crown），正值向下（`PanelLink.java:147-149`） |
| `IDSN` `0x4E534449` | sensor, f32 x,y,z | 样本：accel（g，面朝上 z=-1）、gyro（rad/s）、mag（µT）、orientation（x=UIDeviceOrientation 1..6，y/z=0）（`hostlink.h:29-34`；`MotionSensors.java:105-107,179`） |
| `IDDM` `0x4D444449` | 4×f32 姿态四元数(x,y,z,w)、3×f32 角速度、3×f32 用户加速度、u32 0 = 48B | 设备运动（`PanelLink.java:117-123`；`hostlink.h:35-38`） |
| `IDNP` `0x504E4449` | 1, 0,0,0 | 「我不需要 GPU host 自己显示的那些帧」——display link 可用时由 app 发出（`PanelLink.java:174`） |

关键实现细节（复刻时最容易错）：

- **`IDTM` 只在时间戳变化时发**，后续 `IDTC`/`IDSN` 复用它（`PanelLink.java:99-103,125-130`）。时钟是 **CLOCK_MONOTONIC 纳秒**，Android 的 `SensorEvent.timestamp`（elapsedRealtimeNanos）需要按偏移换算（`MotionSensors.java:101-103`）。Windows 的 `QueryPerformanceCounter` 与 host 的 CLOCK_MONOTONIC 不同源 —— 若 host 在远端，**必须**在客户端与 host 之间建立基准（见「无法确认的问题」#4）。
- **背压**：采样队列 >8 时丢弃非 orientation 样本（`PanelLink.java:111,118`）。客户端也应这样自我限流。
- **重连**：断开后 500ms 重试，重连后清空发送队列、清零时间基准、重发 `IDNP` 与铃声状态（`PanelLink.java:159-213`）。
- **帧速率上限 30 FPS 写死在 kernel**（`kMaxFps = 30`，`hostlink.h:111`）；`--refresh` 影响的是 Core Animation 节拍与 Android 屏幕模式，不是这个上限（`main.cpp:121-128`）。
- **音频链路**：连上先收 16 字节头 `IDAU 0x55414449`、采样率、声道数、位深（必须 bits=16，channels 1..2，rate 8000..192000，`AudioLink.java:66-68`），随后是**无边界**的交错 PCM，只在有声音时发送；落后超过 100ms 直接丢弃整周期（`AudioLink.java:99-105`，`hostlink.h:45-51`）。参考实现可读 `tools/panel.py:114-160`（会补静音并写 WAV）。
- **display link（零拷贝）**：AF_UNIX `SOCK_SEQPACKET` 抽象命名 `idroid-display`，host→app 用 `IDBF`（buffer id + w/h，紧接 `AHardwareBuffer_sendHandleToUnixSocket`）与 `IDFR`（id + sequence + fence fd），app→host 回 `IDRL`（已下屏）与 `IDSH`（1/0 是否有 surface）（`kernel/display_link.h:9-26`；`app/jni/display.c:198-287`）。**这一层与 Android 深度绑定，Windows 必须换实现或放弃。**

---

## 启动流程时序（app → ikernel → launchd → SpringBoard）

```
MainActivity.onCreate                    MainActivity.java:59
 ├─ Setup.needed()?  → SetupActivity, finish               :61-65
 ├─ BatteryLink.start()  (注册 ACTION_BATTERY_CHANGED)     :66 / BatteryLink.java:46-70
 ├─ KEEP_SCREEN_ON / cutout / immersive                    :67-83
 ├─ PanelView + PanelLink（此时未连接）                     :75-77
 ├─ Installer.handle(intent)（被 .ipa 唤醒时）              :86
 └─ UpdateCheck.onLaunch()                                 :87
MainActivity.onStart（线程 "boot"）                        :305-330
 ├─ Setup.firstBoot()：root/private/var/mobile/Library/SpringBoard/IconState.plist 是否存在  Setup.java:77-80
 └─ Kernel.boot(app)                                      Kernel.java:48-107
      ├─ hasFirmware(): root/sbin/launchd 存在？           :43-45
      ├─ savedPort() ← files/panel.port                    :303-311
      ├─ panelAnswers(): 连 127.0.0.1:port，读 4 字节 == 'IDPW'? 已有系统→直接 RUNNING  :227-240
      ├─ killAll(): /proc 按 st_uid 过滤 → readlink exe → kill libikernel.so / libgpuhost.so  :336-402
      ├─ 读 files/ikernel.args（一行一参数）、--panel-port 覆盖、freePorts()  :58-60,246-296
      ├─ HomeReady.forget()（删 root/private/var/idroid/home-ready）  :61
      ├─ GuestFiles.install(root)                          GuestFiles.java:32-47
      │    ├─ assets/audio → root/Library/Audio/Plug-Ins/HAL/iDroidAudio.driver
      │    ├─ assets/daemons → root/usr/libexec（idroid-installd, idroid-dns）
      │    ├─ libfwprep.so job -root      （launchd 作业缓存，幂等）  :174-193
      │    ├─ 写 Managed Preferences 的 CAEnableDeepFramebuffer=false   :149-167
      │    ├─ 时区软链 /var/db/timezone/localtime                       :89-112
      │    ├─ libfwprep.so registry -root [dtree]                      :119-138
      │    └─ libfwprep.so camera …（有 assets/camera 时）              :49-79
      ├─ Gpu.start()：解包 reims-graphics.bundle→root/…/Extensions/，
      │   起 gpu-host [--driver|--env TU_DEBUG=noubwc] -v [--mode WxH]
      │        --display libidroidrelay.so @dev.idroid.panel.gpu
      │   等日志出现 "gpu-host: listening on …"（15s 超时）→ 返回 ikernel 选项  Gpu.java:66-123
      └─ ProcessBuilder 组装并启动（cwd = files/，stdout+stderr → files/ikernel.log）  :93-99
           <libs>/libikernel.so --root files/root
             --battery-socket files/battery.sock
             [--gpu @dev.idroid.panel.gpu --gpu-not cameracaptured
              --guest-env CA_DISABLE_PRECOMPILED_PIPELINES=1 … ×5]
             [--guest-env CA_DISABLE_ASYNCHRONOUS=1（仅 CPU 路径、仅手机）]  :74-85
             [--panel-port N（非默认时）]  :86-89
             [files/ikernel.args 的其余选项]  :90
             [/sbin/launchd 或 files/ikernel.run 的内容]  :91-92
面板链路随 boot 启动（仅 state != FAILED 且 port>0）        MainActivity.java:311-330
 ├─ link.start(port)；sound.start(port+1)                 :316-317
 ├─ HomeReady.start()（FileObserver 等 home-ready）        :319 / HomeReady.java:47-58
 ├─ CameraLink / HapticLink / VolumeLink / 铃声广播         :331-341
 └─ watchBoot()：5 分钟内若首进程退出→面板显示 Kernel.why()   :363-381
ikernel 内部（不在本次范围，仅结论）
 ├─ 映射 dyld shared cache（cryptex 优先）、dyld、/sbin/launchd，进入 guest  docs/architecture.md:8-16
 ├─ launchd fork 出各 daemon；每个 iOS 进程 = 一个 Linux 进程（同 UID）
 ├─ backboardd 起 hostlink::start() → 27042 开始服务（约 20s）  docs/development.md:105
 ├─ audiomxd 打开 /dev/idroid-audio → 27043 开始服务（有声音时才有数据）
 └─ guest/installer 的 daemon 在 SpringBoard 就绪后写 root/private/var/idroid/home-ready
面板结束开机动画                                            HomeReady.java:65-67 → PanelView.onReady()
 └─ 规则：ready 后若 300ms 无新帧、或 1500ms 内帧在动、或 3000ms 一帧没有 → 苹果 logo 已消失
                                                             PanelView.java:517-528
```

固件与目录布局（全部在 app 私有目录，`Device.home()`，`Device.java:86-91`；手表在 `files/watch/`）：

```
files/
├─ root/                        # iOS root（≈28GB，docs/development.md:41）
│   ├─ sbin/launchd             # hasFirmware 的判据
│   ├─ private/var/idroid/home-ready
│   └─ private/var/mobile/Media/iDroidInbox/   # IPA 入口 + .wake FIFO
├─ root.new/                    # 安装暂存，成功后 rename 覆盖 root（FirmwareInstall.java:72-74,154-155）
├─ firmware/                    # *.part + *.part.chunks；完成后 NAME
├─ ikernel.args / ikernel.run   # 一行一参数；调试用（Kernel.java:179-195）
├─ ikernel.log                  # ikernel stdout+stderr（Kernel.java:97）
├─ gpu-host.log / gpu-probe.log / fwprep*.log
├─ panel.port                   # 仅在非默认端口时存在
├─ setup-by-script / setup-ignore-space / no-gpu / device / watch-on-charger
└─ *.sock                       # battery / volume / haptic / camera
```

日志读取：`Kernel.why()` 取 `ikernel.log` 最后 64KiB，匹配 `guest breakpoint|exits, status|panic|abort`，优先 launchd 行（`Kernel.java:145-173`）。`LogShare` 打包 6 个日志 + 3 个 args 文件 + logcat 环形缓冲 + iOS CrashReporter 最新 30 个（`LogShare.java:30-36,117-157`）。

IPA 安装：`Installer` 只解 `Payload/`（`Installer.java:112-127`），写 `NAME.part` 后整目录 rename，再向 `.wake` FIFO 写一个字节（`O_WRONLY|O_NONBLOCK`，无人读则失败但 daemon 启动时会自查，`Installer.java:140-152`）。**注意只有未加密的 app 能跑**（`docs/architecture.md:167-171`）。

---

## 构建矩阵表

| 组件 | 工具链 | 宿主 OS | 可在 Windows 上构建？ | 证据 |
| --- | --- | --- | --- | --- |
| `ikernel` | NDK 29 clang + CMake + Ninja，`-static`，`arm64-v8a`/`android-33` | macOS / Linux | **可交叉编译**（NDK 有 Windows 预编译工具链，脚本本身是 POSIX sh，需 Git Bash/WSL 或改写）；**不可在本机运行** | `scripts/build.sh:7-11`；`CMakeLists.txt:6-11,48-49` |
| `fwprep`（Android） | Go + cgo（LZFSE），`CC=aarch64-linux-android29-clang`，`GOOS=android` | 任意有 Go 的机器 | 可能，但未验证（cgo 交叉 + Windows 路径） | `scripts/build-fwprep.sh:15-22` |
| `fwprep`（host） | `CGO_ENABLED=1 go build` | 构建机自身 | 可能（需 C 工具链），未验证；Docker 路径里在 Linux 构建 | `build-fwprep.sh:24-27`；`Dockerfile:30-47` |
| `tools/fwprep` 的 AEA/APFS 解包 | Go 模块 `blacktop/go-apfs`、`lzfse-cgo` | 同上 | 与上同 | `Dockerfile:32-35` |
| APK（Java + res + dex + 签名） | `aapt2/javac/d8/zipalign/apksigner` + JDK，**无 Gradle** | POSIX shell + Android SDK | 可能（SDK 工具本身有 Windows 版），但脚本用了 `find/ls -V/sed/awk/zip`，需 Git Bash 与改写 | `scripts/build-apk.sh:1-42,132-137` |
| `libidroidpanel.so`（display JNI） | NDK clang，`-landroid -lnativewindow -llog` | 同上 | 与 ikernel 同（可编不可用） | `build-apk.sh:36-40`；`app/jni/display.c:9-25` |
| `libidroidrelay.so` | NDK clang `-fPIE -pie` | 同上 | 同上 | `build-apk.sh:41` |
| `guest/audio`（iDroidAudio.driver） | iOS SDK clang，`arm64e` | **仅 macOS + Xcode** | **不可** | `scripts/build-audio.sh`；`docs/building.md:8-9` |
| `guest/dns`、`guest/installer` | iOS SDK，`arm64e` | 仅 macOS | **不可** | `build-dns.sh`、`build-installer.sh`；`docs/building.md:27-37` |
| `tests/guest`、`tests/abi`(guest 侧) | `xcrun -sdk iphoneos clang -arch arm64e` | 仅 macOS | **不可** | `scripts/build-guest.sh:26-27,35` |
| Metal bundle（`reims-graphics.bundle`） | `xcrun clang++ -arch arm64e`，链接私有 IOGPU 桩 | 仅 macOS | **不可** | `build-gpu.sh:13-18,54,92-118` |
| `gpu-host` + `libreims_vgpu.so` | NDK clang / Rust `aarch64-linux-android`（cargo） | 任意有 rustup+NDK | 可能（cargo 可交叉），脚本是 bash，未验证 | `build-gpu.sh:7-12,33-45,132-145` |
| Turnip / `libidroid_vulkan.so` | Meson + bison/flex/glslang + NDK | Linux/macOS（CI 用 brew） | 可能但成本高，未验证 | `build-gpu.sh:21-27,233-271`；`apk.yml:134-139` |
| Docker 镜像 | Docker buildx，`linux/arm64` 基镜像（`gcc:14`、`golang:1.26`、`debian:bookworm-slim`） | arm64 Linux | **仅当 Windows 是 ARM64 且 Docker/WSL2 可跑 arm64 容器**；x64 需 QEMU 模拟（不实用） | `Dockerfile:21,30,49`；`docker.yml:47`；`docker-compose.yml:7` |
| Web viewer | `python3` + `Pillow` | 任意 | **可以**（Python 跨平台） | `docker/web-panel.py:16`；`Dockerfile:50-55` |
| CI 全链路 | macOS `xcode-27` + Ubuntu `ubuntu-24.04(-arm)` | 无 Windows runner | **无 Windows 验证面** | `.github/workflows/apk.yml:32`；`test.yml:51,114`；`docker.yml:47` |

APK 内 native 库清单（`lib/arm64-v8a/`，`build-apk.sh:33-78`）：`libikernel.so`、`libidroidpanel.so`、`libidroidrelay.so`、`libfwprep.so`、可选 `libgpuhost.so`、`libreims_vgpu.so`、`libreims_vgpu_compile.so`、`libvulkan_freedreno.so`、`libidroid_vulkan.so`。`assets/`：`gpu/`（或 `gpu-watch/`）、`audio/`、`daemons/`、`camera/`、`LICENSE`、`NOTICES.txt`。

关键点：**把可执行文件塞进 `lib*.so` 是这套设计的基石**——`extractNativeLibs=true`（`AndroidManifest.xml:26`）+ `nativeLibraryDir` 可执行（`Kernel.java:62`、`build-apk.sh:4,34`）。Windows 无此限制，直接放 `.exe` 即可。

`run-as` 与 phantom 限制只属于 Android 开发体验：`IDROID_TARGET=app` 用 `run-as dev.idroid.panel` 在 app 数据目录里执行新编的 ikernel（`scripts/device.sh:44-55`，`docs/development.md:50-53`）；phantom 限制用 `device_config activity_manager max_phantom_processes` 抬高（`scripts/demo.sh:26-30`，`Setup.java:210-249`）。Windows 前端**不需要**这两个概念（但若 host 是 Android 真机则仍需要）。

---

## Docker / Web viewer 复用评估

**镜像内容**（`Dockerfile`）：三阶段 → ① `gcc:14` 编 `ikernel`（`:21-28`）；② `golang:1.26` 编 `fwprep` 并收集 `NOTICES.txt`（`:30-47`）；③ `debian:bookworm-slim` + `ca-certificates/python3/python3-pil/tini`，拷入 `ikernel`、`fwprep`、`tools/panel.py`、`docker/`（`:49-63`）。环境变量 `IDROID_DATA=/data`、`IDROID_DEVICE=iPhone14,7`、`IDROID_PANEL_PORT=27042`、`IDROID_WEB_PORT=8080`、`IDROID_REFRESH=60`（`:65-70`），`VOLUME /data`，`EXPOSE 8080 27042 27043`，入口 `tini -g -- entrypoint.sh`（`:72-75`）。**镜像不含任何 Apple 二进制**，首次启动才下载（`Dockerfile:4-6`）。

**entrypoint 行为**（`docker/entrypoint.sh`）：

1. `root/.system-volume` 或 `root/private/var/.data-volume` 缺失 → 有本地 `*.ipsw` 则 `fwprep install -local-ipsw … < IPSW`，否则 `fetch-firmware.py` 下载后 `fwprep install`（`:15-30`）。
2. 可选挂载 `/opt/idroid/guest/{idroid-dns,idroid-installd,iDroidAudio.driver}` → 拷进 root，`fwprep job` 刷新作业缓存（`:32-59`）。
3. `IDROID_WEB_PORT != 0` 时后台起 `web-panel.py --panel-host 127.0.0.1 --panel-port 27042 --listen 0.0.0.0 --listen-port 8080`（`:61-67`）。
4. `exec ikernel --root /data/root --panel-port … --refresh … [IDROID_ARGS] /sbin/launchd`（`:69-74`）。

**web-panel.py 协议**：`ThreadingHTTPServer`，HTTP/1.1，**无 WebSocket**。

| 方法 | 路径 | 内容 |
| --- | --- | --- |
| GET | `/` | 内嵌 HTML（`<img src="/stream.mjpg">` + 5 个按钮） |
| GET | `/api/status` | `{connected, power, width, height, frames}` JSON（1s 轮询） |
| GET | `/frame.jpg` | 最近一帧 JPEG |
| GET | `/stream.mjpg` | `multipart/x-mixed-replace; boundary=frame`，条件变量驱动 |
| POST | `/api/touch` | `{phase,x,y}` → `IDTC`（finger 固定 1） |
| POST | `/api/key` | `{name}` ∈ power/volup/voldown/home → `IDKY` 按下+60ms 抬起 |
| POST | `/api/swipe` | `{x0,y0,x1,y1,duration}` → 60Hz 插值 `IDTC` |

实现细节：帧解码后 `convert("RGB")`，宽度 >720 时缩到 720 再 JPEG q=82（`:215-231`）；POST 有同源校验（`Sec-Fetch-Site`/`Origin`/`Referer` + `Content-Type: application/json`，`:289-321`）；桥接线程断线 1s 重连（`:205-244`）。**不发送传感器、不播音频、不接 display link、无剪贴板。**

**能否嵌进 WebView2**：可以，但只值得当作「第 0 天验证」：

- 纯 HTTP + `<img>` MJPEG 在 Chromium 内核仍可渲染；`/api/status` 与 `POST /api/touch` 都是普通 `fetch`。
- 风险：`multipart/x-mixed-replace` 属遗留特性，Chromium 版本策略可能变动；页面已提供 `/frame.jpg` 轮询兜底，可自行换成 `requestAnimationFrame` 拉取。
- 性能：720px 宽 + JPEG 重编码 + 单向 MJPEG，实际 <15 FPS，输入延迟叠加两层缓冲，**不适合作为正式方案**。
- 结论：**把 `web-panel.py` 当协议参考实现与冒烟测试器**；Windows 正式实现直接在 C#/C++ 里做「面板链路客户端 + D3D 纹理上传」（约 300 行），既省掉 Python/PIL 依赖，也避免 MJPEG 画质与延迟损失。若需要「浏览器里也能看」，再按上面表格重写一个 WS/流式端点。

---

## Windows 启动器功能清单与优先级

前提：**本地不跑 ikernel**。启动器分两层——`Host`（arm64 Linux：Docker/WSL2/真机，跑 ikernel + fwprep）与 `Client`（Windows GUI，跑面板链路）。P0/P1 可在 Client 侧独立完成并用 `docker run` 的 host 验证。

| 优先级 | 功能 | 依据 | 说明 |
| --- | --- | --- | --- |
| **P0** | 主机连接配置（地址/端口、`panel.port` 发现、就绪探测 `IDPW`） | `Kernel.java:227-240`、`:299-324` | 探测必须「读到 4 字节 == `IDPW`」，仅连通不算就绪（Frida 也占 27042，见 `:221-226`） |
| **P0** | 帧接收与呈现（RGBA→纹理，等比居中，黑边，`IDPW.on=false` 时黑屏） | `PanelLink.java:188-193`、`PanelView.java:269-315` | 支持 8192 上限与尺寸变化时重建纹理 |
| **P0** | 鼠标→触摸（左键=单指，坐标归一化，`IDTM` 时间戳） | `PanelView.java:870-942`、`PanelLink.java:99-105` | 高频 move 需合并且保留按下/抬起顺序（参考 `web-panel.py:103-117`） |
| **P0** | 键盘映射（Esc/右键=Home、音量±、电源、可选 F11 全屏） | `MainActivity.java:189-212`、`PanelLink.java:35-37` | Home = `IDKY 0x0C/0x40` |
| **P0** | 边缘带（窗口上下沿 5mm 吸附到面板边） | `PanelView.java:700-709` | 否则 iOS 的「上滑回主屏/下拉控制中心」失效 |
| **P0** | 自动重连 + 状态提示 + 失败原因（读远端 `ikernel.log` 尾部） | `PanelLink.java:198-212`、`Kernel.java:145-173` | 与 Android 的 `showFailure` 等价 |
| **P1** | 音频播放（`IDAU` + PCM，WASAPI 环形缓冲，丢/补策略） | `AudioLink.java:52-134` | 目标 80ms 前置缓冲（`:85`）、落后 >100ms 丢弃（`:99-105`）；WASAPI 无 `setPlaybackRate`，用重采样或跳帧 |
| **P1** | 音量双向同步 + 静音开关 | `MainActivity.java:385-397,425-433`、`PanelLink.java:142-144` | 音量走 `volume.sock`（只读 iOS 值），回写走 `IDKY 0x0B/0x2E` |
| **P1** | 日志面板（`ikernel.log`/`gpu-host.log` tail、复制、导出 ZIP） | `LogShare.java:30-36` | host 在容器时用 `docker exec`/挂载卷读取 |
| **P1** | 固件管理（下载/校验/安装/进度） | `FirmwareDownload.java:36-40,65-67`、`FirmwareInstall.java:36,103-116` | **建议直接在 host 侧执行**（`fwprep install`），Windows 只做 UI 与进度解析（`step/progress/error` 行，`:122-146`） |
| **P1** | IPA 安装（拖放 `.ipa` → inbox + `.wake`） | `Installer.java:76-103` | host 是 Linux 容器时需共享卷或 SSH；语义等价于「解 `Payload/`」 |
| **P1** | 首次运行检查清单（CPU/内核/内存/磁盘/GPU 探测） | `SetupActivity.java:40`、`Setup.java:99-162`、`Gpu.java:134-165` | 变成「远端环境诊断」，用 `docker exec` 采集 |
| **P2** | 传感器注入（用鼠标/键盘模拟倾斜、或用 PC 传感器） | `MotionSensors.java:158-185` | 影响 iOS 自动旋转与部分游戏；无传感器时 iOS 保持当前朝向 |
| **P2** | 设备运动（`IDDM`） | `MotionSensors.java:120-148` | 仅少数 app 使用；可只发 `IDSN orientation` |
| **P2** | 刷新率/VRR 配合（`IDPW` 第三字） | `PanelView.java:606-630` | Windows 侧用 present interval；`--refresh` 在 host 侧设 |
| **P2** | 零拷贝显示（Vulkan external memory / shared texture） | `app/jni/display.c`、`kernel/display_link.h` | 需改 host 协议，工作量最大，收益是 >30FPS 与低 CPU |
| **P2** | 多实例/多 host 管理、设备切换（手机/手表） | `SettingsActivity.java:142-153`、`Device.java:19-36` | 手表需额外表壳 UI（`WatchCase.java`，仅 P3） |
| **P3** | 手表表壳、Digital Crown（`IDCR`）、振动、相机、剪贴板 | `WatchCase.java`、`PanelLink.java:147-149`、`Haptics.java`、`CameraLink.java` | 长尾功能 |
| **不做** | 沉浸式栏隐藏、刘海适配、`run-as`、phantom 限制、ContentProvider 分享、通知渠道 | `MainActivity.java:252-278`、`AndroidManifest.xml:56-64` | 无 Windows 对应，或只对 Android host 有意义 |

---

## 无法确认的问题

1. **帧的像素语义**：线协议只说 `RGBA`（`hostlink.h:9-10`），app 直接 `copyPixelsFromBuffer` 到 `ARGB_8888` bitmap（`PanelView.java:583-586`），而 `hostlink.h:109` 又允许内部为 `BGRA8` 或 `RGBA16F`。**是否预乘 alpha、行序是否 top-down、16F 是否会真的出现在链路上**，代码里没有正面说明；需要抓一次真实帧（`tools/panel.py shot`）比对。
2. **`IDTM` 的时钟基准**：协议要求 CLOCK_MONOTONIC 纳秒（`hostlink.h:21-23`）。本地 Docker 客户端可用 `clock_gettime` 换算，但**跨机器（Windows 客户端 + Linux host）时如何建立基准**没有任何实现或文档；是否可以直接发 0（「按到达时间」）而不影响手势识别，需要实测。
3. **`IDNP` 的粒度**：`hostlink.h:39-41` 说「哪个客户端要哪些画面」，但服务端是共享的还是按客户端分别发送，代码里没有结论；若同一系统同时接 Windows 与 `panel.py`，行为未知。
4. **30 FPS 上限能否绕过**：`kMaxFps = 30`（`hostlink.h:111`）是 kernel 常量，`--refresh` 只改 CA 节拍与屏幕模式（`main.cpp:121-128`）。**GPU 路径下帧是否完全走 display link（因而没有 30 FPS 限制）**，只能从 `PanelLink.java:173-174`、`Gpu.java:315-331` 推断，未实测。
5. **音量 socket 路径疑似不一致**：`MainActivity.java:334` 用 `getFilesDir()/volume.sock`，而 ikernel 是「`--root` 的父目录 + `/volume.sock`」（`main.cpp:151-154`）。手表时 root 在 `files/watch/root`（`Device.java:86-91`），于是 socket 落在 `files/watch/volume.sock`，与 app 监听的路径不符；电池 socket 却是 home-aware 的（`BatteryLink.java:42-44` + `Kernel.java:67-68`）。**手表音量同步是否本就失效**，无法从静态代码断言。
6. **Docker 在 Windows 上的可行性**：镜像只有 `linux/arm64`（`Dockerfile:12-14`、`docker.yml:47`）。ARM64 Windows + WSL2 理论上可原生跑，但**本仓库没有任何 Windows/WSL 验证**；x64 Windows 只能 QEMU 模拟，而 ikernel 依赖 `seccomp`/`prctl`/PAuth 探测，模拟器行为未知。
7. **`fwprep install` 在 Windows 上是否可运行**：它要解 AEA（Apple 加密归档，密钥嵌在 URL 里）与 APFS，并用固件自带的 `newfs_apfs` 生成稀疏镜像（`docs/architecture.md:44-66`）。这些步骤是否能在 Windows 文件系统上完成（稀疏文件、硬链接、符号链接、大小写敏感），代码无法回答。
8. **`multipart/x-mixed-replace` 在 WebView2 中的当前支持状态**：属外部事实，本次未验证；`/frame.jpg` 是现成的兜底路径（`web-panel.py:347-357`）。
9. **音频实际参数**：`hostlink.h` 说 48kHz/16bit（`:47-48`），`AudioLink` 却接受 8k–192k、1–2 声道（`:66-68`）。驱动真实上报值未知；立体声还是单声道会影响 Windows 混音布局。
10. **振动记录格式**：`HapticLink.java:20-26` 只说「16bit、48kHz、单声道，每个 IO 周期一条记录，最多 4096 字节」，`hostlink.h` 里只有一句提及；**没有形式化帧格式**，若要复刻触感需另读 `HapticDetector.java`/`guest/audio`（不在本次范围）。
11. **IPA inbox 的目录契约**：app 把 IPA 的 `Payload/` 整棵树写进 `root/private/var/mobile/Media/iDroidInbox/<yyyyMMdd-HHmmss-SSS>/`，先写成 `.part` 再 rename，最后向 `.wake` FIFO 写一个字节（`Installer.java:77-103,112-127`）。**guest 侧 daemon 期望的是「时间戳目录 + 内含 `Payload/*.app`」还是「直接的 `.app` 目录」**，需要读 `guest/installer/idroid-installd.m`（不在本次范围）；这直接决定 Windows 侧重写安装器时的落盘布局。
12. **首次 boot 的时长与"卡住"判据**：文档说首次约 10 分钟、之后 1 分钟内到 Home（`docs/development.md:192-194`），Watchdog 在 10/60/240/300s（`AGENTS.md:123-125`）。Windows 端的超时与提示阈值需要实测确定。
