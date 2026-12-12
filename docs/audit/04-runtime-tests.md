# 04 · iDroid 运行时、启动前提与测试体系审计

> 对象：`src/` @ commit `45d4d35`（README 锁定 iOS 27.2.1 / `24B156` / `iPhone14,7`）。
> 范围：`docs/`（含 `docs/gpu/`）、`tests/`（`guest`、`abi`、`host`）、`KNOWN-ISSUES.md`、`CONTRIBUTING.md`、`TRADEMARKS.md`、`site/`、`.github/`、`docker/`、`scripts/{boot,run,prepare-data,test-*,demo}.sh`。
> 方法：只读静态审计；不运行、不改动 `src/`。标记 ✅=仓库直接证据；◐=据代码/脚本推断；❓=仓库内无法确认。

---

## 摘要

1. **支持面只有 arm64。** 仓库中从不支持 x86_64 执行，也从未出现 `WSL`、`QEMU`、`TCG`、`Rosetta` 任何字样（全仓 grep 仅命中 `x86-64` 作为 CI 交叉编译宿主，`.github/workflows/test.yml:7`）。脚本自身用 `uname -sm` 拒绝非 `Linux aarch64`（`scripts/device.sh:32-34`）。
2. 运行时模型是「**原生 arm64 用户态 + 自建 XNU 替身**」：`ikernel` 用 seccomp 按**指令指针**把 guest 区间内的 `svc #0x80` 变成 `SECCOMP_RET_TRAP`，在 SIGSYS 中冒充 XNU 作答（`docs/architecture.md:10`、`kernel/signals.cpp:697-710`）。因此**没有任何指令翻译层**，也不存在「x86 上慢一点但能跑」的官方语义。
3. 真正的硬门槛只有六条：**LSE 原子指令**、**arm64 Linux ≥5.13（或无 PAuth 的 5.10 + PAC prctl 回填）**、**可安装 seccomp filter 并收到 SIGSYS**、**`memfd_create` + 跨 fork `MAP_SHARED` + 共享 futex**、**固定地址 mmap（shared cache 基址 / guest 区间）**、**POSIX 语义文件系统 + `/proc`**。其余（GPU、音频、DNS、IPA 安装器、传感器、锁屏、Setup Assistant）皆可裁剪。
4. **固件准备本身就会执行 guest 代码**：`fwprep install` → `prepareData` → `makeDisk` 会以 `ikernel ... /sbin/newfs_apfs` 格式化 `/dev/disk0s1`（`tools/fwprep/install.go:164`、`tools/fwprep/data.go:233-270`）。所以 Docker 首次启动就已经是一次**集成级验收**，而不是「先准备、后验证」。
5. Windows 结论（详见第 7 节）：**x86_64 Windows 只能做到第 1–5 阶段**（交叉编译、模块单测编译、固件获取与解析、部分 rootfs 解包）；**任何启动证据都必须在 ARM64 Windows（WSL2 原生 arm64 Linux 或 Docker Desktop arm64）或 QEMU 全系统 TCG 上取得**。qemu-user 路径不可行（seccomp 以宿主 PC 判定、PAC prctl 语义错位）。

---

## 官方支持矩阵

| host | 证据 | 说明 |
| --- | --- | --- |
| **arm64 Android 应用**（`dev.idroid.panel`） | `README.md:53-105`、`KNOWN-ISSUES.md:58-65`、`site/llms.txt:16-20` | 一等公民。无 root、无刷机；app 进程以自身 UID 派生约 210 个 guest 进程（`scripts/demo.sh` 注释）。 |
| **arm64 Android 模拟器** | `docs/development.md:38`（“Both physical arm64 phones and the arm64 Android emulator work (the emulator renders on the CPU)”) | 官方明示可用；CPU 渲染；app 窗口在前台时首次 boot 约慢 3×（`docs/development.md`，「First boot of a new Data volume」）。 |
| **arm64 Linux 本机**（`IDROID_TARGET=local`） | `docs/development.md:57-70`、`scripts/device.sh:6-9,32-34`、`.github/workflows/test.yml` 的 `local`/`guest` job（`runs-on: ubuntu-24.04-arm`） | 只支持 `run.sh`/`test-guest.sh`/`test-host.sh`/`prepare-data.sh`；文档明确「Booting the full system, the app and the GPU scripts still take a device」。 |
| **Docker `linux/arm64`（arm64 Linux 主机）** | `README.md:110-125`、`Dockerfile:1-19,65-75`、`docker-compose.yml`、`.github/workflows/docker.yml`（`platforms: linux/arm64`，`runs-on: ubuntu-24.04-arm`） | 要求 `--security-opt seccomp=unconfined`、≥8 GB 给 Docker、约 40 GB 磁盘；镜像不含固件。 |
| **Apple Silicon Mac（OrbStack / Docker Desktop / Colima）** | `README.md:110-111`、`Dockerfile:2-3` | 即「arm64 Linux Docker VM」；macOS 本身**不是**受支持的执行宿主。 |
| **macOS + Xcode（仅构建/对照）** | `docs/building.md`「Build requirements」、`scripts/build-guest.sh`（`xcrun -sdk iphoneos clang -arch arm64e`）、`scripts/test-abi.sh:30`（XNU 模式要 `Darwin arm64`） | 只产 guest 产物与 XNU 基准记录；不 boot iOS。 |
| **x86_64 Linux** | `.github/workflows/test.yml:7` 注释；`build` job `runs-on: ubuntu-24.04` 只编译 | **仅交叉编译宿主**（NDK 无 arm64 Linux host 工具链，故在 x86 上编译、搬到 arm64 runner 运行）。 |
| **x86_64 Windows / ARM64 Windows / WSL2 / QEMU** | 全仓库 0 处提及（grep `WSL|QEMU|TCG|Rosetta|amd64` 无命中） | **不受支持，也无任何官方指引**；本审计第 7 节给出的是「移植验收计划」，不是官方能力。 |

补充：`site/index.html` 与 `site/llms.txt` 只宣传 Android（`llms.txt` 完全未提 Docker），Docker 支持只在 `README.md`/`Dockerfile`/CI 里出现 —— 面向用户的「官方支持」口径是 Android 优先。

---

## 启动时序与硬性前提

### 时序（从零到 Home Screen）

1. **主机自检（无脚本，靠文档）**：`uname -m` 为 `aarch64`；`/proc/cpuinfo` 的 `Features` 含 `lse`；内核 ≥5.13（或无 PAuth 的 5.10 + 回填）；8 GB 内存；40–50 GB 空闲。CI 在 arm64 runner 上打印 `uname -srm`、`getconf PAGESIZE`、`Features`、`CPU part`（`.github/workflows/test.yml`，`local` job「Runner」步骤），但**不判定**，只留证。
2. **取固件**：`docker/fetch-firmware.py` 用 HTTP Range 只取 3 个成员（`DEVICES` 表：`DeviceTree.d27ap.im4p` 51,588 B；`141-09773-235.dmg.aea` 2,415,919,104 B；`141-10327-223.dmg.aea` 8,388,608,000 B），或用完整 IPSW（11.4 GB，URL 见 `test.yml` 的 `IPSW_URL`）。
3. **`fwprep install`**：AEA 解密 + 直接读 APFS，解出 System volume 与 OS cryptex；随后 `install.go:164` 调 `prepareData`。
4. **`fwprep data` → `makeDisk`**：`exec.Command(ikernel, "--root", root, "--scratch", scratch, "--panel-port", "0", "/sbin/newfs_apfs", "-C", "-v", "System", "/dev/disk0s1")`（`tools/fwprep/data.go:258-259`）——**第一次 guest 执行**，需要能跑起来的 `ikernel`。
5. **`fwprep cache`**：shared cache 在 slide 0 重定位、重写 `TPIDR_EL0` 读、按 CPU 能力选择 `-ldar`/`-nopauth`、套 `codePatches`；产物在 `root/private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/`（`docs/architecture.md`「Shared cache」）。
6. **`fwprep registry`**：device tree → `root/System/Library/Caches/idroid/{registry.bin,registry.version,DeviceTree}`（`scripts/boot.sh:29-34`、`scripts/demo.sh`）。
7. **`fwprep data`（Data volume）**：建 `private/var` 目录、persona manifest、Setup Assistant 完成态、关闭缺失硬件的 daemon、`SBDontLockEver`、稀疏 APFS `/dev/disk0s1`，写 `.data-volume` 标记；`IDROID_LOCKSCREEN=1` 可保留锁屏（`docs/development.md`「Data volume」）。
8. **`fwprep job`**：把 iDroid 自己的 daemon 写进 launchd 的 job 缓存 `root/System/Library/xpc/launchd.plist`（`docs/development.md`「launchd job cache」、`docker/entrypoint.sh` 的 `REFRESH_JOBS`）。
9. **启动命令**：`ikernel --root root [--panel-port 27042] [--refresh 60] /sbin/launchd`（`scripts/boot.sh:45`；`docker/entrypoint.sh` 末尾为 `--root "$ROOT_DIR" --panel-port … --refresh … /sbin/launchd`）。
10. **ikernel 自举**：先装 SIGSYS 兜底 handler（`kernel/main.cpp:65-81`），再 `install_seccomp()`（`PR_SET_NO_NEW_PRIVS` + `seccomp(SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC)`，IP 落在 guest 区间返回 `SECCOMP_RET_TRAP`，`kernel/signals.cpp:697-710`）；有 PAuth 的 CPU 上先 `prctl(60 /*PR_PAC_SET_ENABLED_KEYS*/, 0xf, …)`（`signals.cpp:317-319`）；建 8 GiB `memfd` 共享 arena 并 `MAP_SHARED|MAP_NORESERVE`（`kernel/shm.cpp:162-165`）；然后 map shared cache + `dyld` + `/sbin/launchd` 进 guest（`docs/architecture.md:8-16`）。
11. **launchd**：只从 `/System/Library/xpc/launchd.plist` 读 job（`docs/development.md`、`AGENTS.md`「launchd job cache」）→ 拉起 `backboardd` 等；panel link 在 boot 后**约 20 秒**可连（`docs/development.md:106`）。
12. **SpringBoard**：iOS Home Screen；第一帧经 panel link（或硬件渲染时经 display relay）。`fwprep data` 默认无锁屏，侧键不锁（`docs/architecture.md`「The Android app」）。
13. **预期耗时**：准备固件约 2 分钟（`KNOWN-ISSUES.md:52`）；设备上首次 boot 约 40 秒到 Home Screen，之后 <1 分钟（`KNOWN-ISSUES.md:53`）；README 口径「首次几分钟、之后 <1 分钟」（`README.md:104-105`）；app 内首次 boot 约 10 分钟 + 一次性 23 GB 拷贝约 2 分钟（`scripts/demo.sh` 注释）；超过数分钟仍未到 Home Screen 即视为卡死（`KNOWN-ISSUES.md:54`）。watchdog 在 10 / 60 / 240 / 300 秒处开火（`docs/development.md`「Slow boots」）。

### 硬性前提（不满足即启动失败，而非变慢）

| 前提 | 证据 | 失败表现 |
| --- | --- | --- |
| **LSE 原子指令**（`cas`/`ldadd` 等） | `KNOWN-ISSUES.md:64`（“will not be supported”，iOS 约有百万条）、`site/llms.txt:16` | 明确不支持；软件模拟被判「太慢」，官方不做 |
| **Linux ≥5.13**，或 5.10 + PAC key-control prctl 回填；无 PAuth 的 CPU 可用 5.10 | `KNOWN-ISSUES.md:65`、`README.md:87`、`signals.cpp:317-319`（失败即 `fatal` 并提示需要 5.13/回填） | 立即 fatal 退出 |
| **可安装 seccomp filter**（TSYNC）且 SIGSYS 能送达 | `signals.cpp:697-710`（失败 `fatal("seccomp: …")`） | 启动即失败；Docker 因此要求 `seccomp=unconfined`（`Dockerfile:12`、`README.md:117`、`docker-compose.yml`） |
| **宿主不得拦截 ikernel 自己要用的 syscall** | `kernel/main.cpp:65-70`：收到 SIGSYS 时打印 `the host's seccomp filter rejects system call N` 并 `_exit(126)` | 退出码 **126**，日志一行，极易被误判为「不明崩溃」 |
| **`memfd_create` + 跨 fork 共享映射 + 共享 futex** | `kernel/shm.cpp:162-165`（`memfd_create("ikernel-shared", MFD_CLOEXEC)`、`ftruncate(8 GiB)`、`MAP_SHARED|MAP_NORESERVE`；`futex` 不带 `_PRIVATE`，`shm.cpp:120-157`）；`spikes/p0probe.c:probe_memory` 专门验证 | `/dev/shm` 不参与；tmpfs 不是前提 ◐ |
| **固定地址 mmap 可用**：shared cache 基址 `0x180000000`、guest 区间 `0x100000000`–`0x1000000000`、`8–64 GiB` 预留 | `spikes/p0probe.c:probe_memory`（`MAP_FIXED_NOREPLACE`）；`docs/architecture.md` 的 loader 描述 | 映射失败 → 加载阶段即死 |
| **`/proc` 可读**（本 UID 的进程） | `scripts/device.sh:71-94`（`dstop`/`dsystem`/`dkill` 全走 `ps -o pid= -u`、`readlink /proc/$p/exe`）、`scripts/guest-ps.sh`、`scripts/kill-guests.sh` | 脚本层失效；ikernel 自身依赖 ❓ |
| **POSIX 语义文件系统**（权限位、符号链接、大小写敏感、稀疏文件、`xattr` 语义由 ikernel 模拟） | `tests/host/pathtest.cpp`、`xattrtest.cpp`、`stattest.cpp`、`fdtest.cpp`；`tools/fwprep/data.go` 的稀疏镜像 | NTFS/9p/drvfs 不满足 → 见第 8 节风险 |
| **内存 8 GB** | `README.md:88`、`KNOWN-ISSUES.md:66`；arena 8 GiB 虚拟、按需 touch（`shm.cpp:27` 注释） | OOM / arena 申请失败 |
| **磁盘 ≥40 GB**（IPSW 11.4 + root 22 + volume） | `test.yml` guest job「Room for the firmware」（IPSW 11.4 GB、root 22 GB，“-ge 40”）；`README.md:89` 设备口径 50 GB | `fwprep install` 中途 ENOSPC |
| **无需 root、无需 CAP、无需 namespace** | `README.md`（无 root）；`docker/` 无 `--privileged`/`--pid`/`--ipc`；脚本无 `unshare/setns` | 反向证据：权限不是门槛；门槛是上面那条 seccomp |
| **端口** `27042`（panel）、`27043`（audio） | `docs/development.md`「Panel link & audio link」；`hostlink.cpp:314-327`（默认 `127.0.0.1`，`IDROID_PANEL_BIND` 可改） | 端口被占 → 日志 `panel link: cannot listen`，不致命但无画面 |

---

## ikernel CLI / 环境变量 / rootfs 布局

### CLI（`kernel/main.cpp:96-138`，文档表见 `docs/development.md`「ikernel CLI options」）

| 选项 | 作用 | 备注 |
| --- | --- | --- |
| `--root DIR` | 固件根 | 必填；末尾是 guest 程序路径 + 参数 |
| `--log trap,missing,load,vm,path,enter,caller,frames` | 追踪掩码 | `frames` 每秒记录 swap 数与等待时长 |
| `--only PROG,…` | 仅追踪这些程序 | 与 `--log trap` 配合才能看到 guest stderr |
| `--guest-env K=V` / `-e K=V` | 给 guest 环境变量 | `OS_ACTIVITY_DT_MODE=1` 把 `os_log` 引到 stderr |
| `--probe ADDR[:HITS[:REG:OFF[:OFF2]]]`、`--probe-after N` | 命中地址时打印寄存器/内存 | 调试用 |
| `--poke ADDR=INSN` | 改写 32 位指令 | 调试用 |
| `--panel-port N` | panel link 端口，`0` 关闭 | Docker/测试常用 `0` 或 `27042` |
| `--refresh HZ` | 面板刷新率，默认 60 | Docker `IDROID_REFRESH` |
| `--scratch DIR` | 本次运行的 arena 目录 | 同 root 上并行跑第二个系统必需 |
| `--gpu SOCKET`、`--gpu-not PROG`、`--gpu-record FILE` | 硬件渲染 / 排除程序 / 用录制回答 | 无 GPU 时不传 |
| `--battery-socket PATH` | 电量上报 socket | 仅 app；Docker 不传 |
| `--pid N` | 起始 pid | ❓ 语义未在文档说明 |
| `--display …` | 显示 relay 命令 | 由 `app/.../Gpu.java:101` 与 `scripts/boot-gpu.sh` 传入，**未出现在 usage 串**（`main.cpp:42-46`） |

> 注意：`usage()` 串与实际解析不同步（`--display`、`--pid`、`-e`、`--probe` 等未列出）；排障时应以 `main.cpp` 的解析为准。

### 环境变量

| 变量 | 作用域 | 依据 |
| --- | --- | --- |
| `IDROID_TARGET` = `shell` / `app` / `local` | 所有脚本 | `scripts/device.sh:19-34`；`shell`=`/data/local/tmp/idroid`，`app`=app 私有目录，`local`=本机 |
| `IDROID_LOCAL_DIR` | `local` | `device.sh:36`，默认 `work/local` |
| `IDROID_LOCKSCREEN=1` | `prepare-data.sh` | 保留锁屏（默认关） |
| `ANDROID_SERIAL` | adb 目标 | 默认 `emulator-5554` |
| `ANDROID_HOME` / `ANDROID_NDK` | 构建 | NDK 29（`test.yml` `NDK_VERSION: 29.0.14206865`） |
| `IDROID_PANEL_BIND` | **ikernel 读取** | `hostlink.cpp:314-327`；Docker 镜像设为 `0.0.0.0`，否则只绑 `127.0.0.1` |
| `IDROID_PANEL_PORT` | `tools/panel.py` | 默认 27042 |
| `IDROID_DATA` / `IDROID_DEVICE` / `IDROID_WEB_PORT` / `IDROID_REFRESH` / `IDROID_KEEP_FIRMWARE` / `IDROID_ARGS` | Docker | `Dockerfile:65-70`、`docker/entrypoint.sh` |
| `HOST_FLAGS` / `HOST_ENV` / `IKERNEL_ENV` / `REFRESH` / `DISPLAY_LINK` / `GPU_SOCKET` / `TURNIP` / `RVG_COMMITTED_METALLIBS` | GPU 调试 | `scripts/boot-gpu.sh`、`gpu/README.md` |

### rootfs 布局（`$D` = `/data/local/tmp/idroid`、app `files/` 或 `work/local`）

```
$D/ikernel                     # ikernel（app 目标是 lib/arm64/libikernel.so）
$D/root/                       # --root
  .system-volume               # 标记：System volume 已就绪（demo.sh / entrypoint.sh）
  sbin/launchd                 # 第一个 guest 程序
  System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e*   # 准备过的缓存
  System/Library/Caches/idroid/{registry.bin,registry.version,DeviceTree}
  System/Library/xpc/launchd.plist                                  # launchd 唯一 job 来源
  System/Library/Extensions/reims-graphics.bundle                   # 可选（GPU）
  Library/Audio/Plug-Ins/HAL/iDroidAudio.driver                     # 可选（音频）
  usr/libexec/{idroid-dns,idroid-installd}                          # 可选
  usr/local/bin/*                                                   # 测试程序（run.sh 推入）
  private/var/...  private/var/.data-volume                          # Data volume
  private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld  # 主缓存位置
  dev/disk0s1                                                       # 稀疏 APFS，guest newfs_apfs 格式化
$D/disks/  $D/logs/  $D/run/   # 数据盘、日志、--scratch（device.sh 注释）
```

---

## 测试体系拆解（host / guest / abi）

### `scripts/test-host.sh` —— ikernel 自身代码的单元/多进程测试

- 用 NDK 交叉编译 5 个 C++：`locktest`（`kernel/shm.cpp`，锁与「持锁进程被杀后恢复」）、`pathtest`（`kernel/path.cpp`+`darwin.cpp`）、`fdtest`（`bsd_fd.cpp`+`darwin.cpp`+`path.cpp`）、`stattest`、`xattrtest`；统一 `--target=aarch64-linux-android33 -static -fno-exceptions -fno-rtti`（`test-host.sh:20-29`）。
- 有 NDK 则编译；无 NDK 且 `TARGET=local` 时复用别处构建的 `build/host/*`；`local` 下还用 `CXX_HOST` 追加编译 `fdtest`/`xattrtest`（说明这两者**不依赖 Android/arm64**，`test-host.sh:37-45`）。
- 运行顺序：`pathtest` → `fdtest` → `stattest` → `xattrtest` → `locktest`；`locktest` 打印 `done` 即通过（`test-host.sh:56-64`）。非 `local` 时 push 到 `/data/local/tmp/idroid/` 执行。
- 需要：NDK（仅编译）；执行需要能跑 arm64 Linux 静态二进制。

### `scripts/test-guest.sh` —— 37 个自检 guest 程序

- 默认列表 37 个：`foundation spawn fork xpcreply xpcburst manyports portsets surfacetiles bigdir volattr pwritev setattrlist clone mementry mainpanel workloops workloop_sync bootfixes killed mincore persona settid isa portchurn devid workgroup remapshare vmcopy sendonce machnotify rwlock condtarget semshare surfaceport network hidmotion timebase`。
- 每个都通过 `scripts/run.sh /usr/local/bin/<t>` 跑，**一次 ikernel 启动一个测试**，`grep -q '^done$'` 判定；不带参数时最后再跑一次 `test-host.sh` 并同样 `grep done`（`test-guest.sh:15-30`）。
- 需要 fixtures：`build/android/ikernel`、`build/guest/*`（iOS SDK/arm64e）、一份可启动的 rootfs（shared cache + registry + Data volume + `/sbin/launchd`）。个别测试需要更多：`surfaceport`/`surfacetiles` 需 IOSurface，`mainpanel` 需 `IOMobileFramebufferShim` 服务，`persona` 需 persona/Keybag，`network` 只需 loopback（外部 HTTP 需额外传端口），`hidmotion` 需 motion 服务在 registry 中。

### `scripts/test-abi.sh` —— 与真实 XNU 逐行比对

- 测试源码 `tests/abi/*.c`（8 个：`deadname mincore portsets semaphore setattrlist sockopt vmcopy_eof volattr`）**不断言**，只记录 `@ key: value`（`tests/abi/README.md`）。
- 同一源码编译两次（`build-guest.sh`）：`xcrun -sdk iphoneos clang -arch arm64e` → `build/guest/abi-*`；`xcrun -sdk macosx clang -arch arm64` → `build/abi/xnu/*`。
- 默认模式：用 `run.sh` 在 ikernel 下跑，抽取 `@ ` 行，与 `tests/abi/expected/*.txt` 比对；`tests/abi/deviations.txt` 列出「有意不同」并双向校验（列了却没差异也算失败）。`xnu`/`record` 模式需 `Darwin arm64`（`test-abi.sh:30`）。
- 需要：Mac + Xcode（产物与记录）、arm64 执行环境（ikernel 侧）。CI 每次 PR 都跑（`xnu` 在 Mac job，ikernel 侧在 arm64 runner）。

### 可运行性矩阵

| 组件 | 依赖 | x86_64 Windows | ARM64 Windows(WSL2 原生) | arm64 Linux |
| --- | --- | --- | --- | --- |
| `bash -n` 脚本语法检查 | bash 3.2 | ✅（Git Bash/WSL） | ✅ | ✅ |
| `scripts/build.sh`（ikernel） | NDK 29（Windows 宿主可用）+ CMake/Ninja | ✅ 交叉编译 | ✅ | ✅ |
| `scripts/test-host.sh build` | 同上 | ✅ 编译 | ✅ | ✅ |
| `scripts/test-host.sh` 运行 | arm64 Linux 执行 | ❌ | ✅ | ✅ |
| 手工编译并跑 `pathtest/fdtest/stattest/xattrtest`（x86_64 Linux） | host c++ | ❌（无 Linux） | ⚠️ WSL2 x86_64 上可试，需绕开脚本 | ✅（仅 `fdtest/xattrtest` 有官方路径） |
| `locktest` | fork + memfd + 跨进程锁 | ❌ | ✅ | ✅ |
| `tools/fwprep` 构建 + `go test ./...` | Go 1.26 + cgo(LZFSE) | ⚠️ 需 mingw/或 WSL2 | ✅ | ✅ |
| `docker/fetch-firmware.py` | Python 3 + Apple CDN(Range) | ✅ | ✅ | ✅ |
| `fwprep install`（解包） | Go + 11.4 GB 磁盘 | ⚠️ 解包可，**格式化磁盘不可**（见下） | ✅ | ✅ |
| `fwprep data` / `install` 的 `newfs_apfs` | **能跑的 ikernel** | ❌ | ✅ | ✅ |
| `scripts/build-guest.sh` | macOS + Xcode | ❌ | ❌ | ❌ |
| `test-guest.sh`（37 项） | 上面全部 + rootfs | ❌ | ✅ | ✅ |
| `test-abi.sh`（ikernel 侧 / xnu 侧） | rootfs+arm64 / macOS arm64 | ❌ / ❌ | ✅ / ❌ | ✅ / ❌ |
| `tools/panel.py`、`docker/web-panel.py` | Python3(+Pillow) + 活的 panel link | ⚠️ 可运行但无链路 | ✅ | ✅ |
| `scripts/abi-compare.py`、`bench-compare.py`、`triage-log.sh` | 文本处理 / POSIX sh | ✅ | ✅ | ✅ |

### 什么才算「Windows 移植」的真实验收证据

交叉编译成功、x86 上跑通文本工具、`fwprep` 解包成功，**都不构成启动证据**。可采信的最小证据集：

1. `build/android/ikernel` 为 `ELF 64-bit LSB, ARM aarch64, statically linked`；
2. `fwprep install` 走到 `newfs_apfs` 成功并生成 `root/private/var/.data-volume` 与 `root/dev/disk0s1`；
3. `ikernel --root … --panel-port 0 --log load,missing /usr/local/bin/hello` 打印 `hello from iOS libSystem…` 且退出码 0；
4. `foundation` 打印 7 行 + `done`；`test-guest.sh` 的 37 项与 `test-abi.sh` 的 8 项逐项 ok；
5. 完整 boot：`boot.log` 出现 `panel link on …:27042`、panel 客户端收到 `frames > 0`、`scripts/triage-log.sh` 无 crash-loop、10/60/240/300 秒 watchdog 未触发；
6. 与基线（同版本在 arm64 Android 或 arm64 Linux 上）对比的耗时表。

---

## 最小启动路径与可裁剪组件

| 组件 | 是否必需 | 证据 | 去掉的后果 |
| --- | --- | --- | --- |
| shared cache（已 patch）+ `dyld` + `/sbin/launchd` | **必需** | `docs/architecture.md:8-16`；`boot.sh:45` | 无法进入 guest |
| `registry.bin`（device tree 编译产物） | **必需** | `boot.sh:29-34`、`demo.sh`；`gpu/README.md` 的 `RgfxAccelerator` 也来自它 | IOKit 无设备，boot 早期失败 |
| Data volume（含 `/dev/disk0s1`） | **必需** | `prepare-data.sh`、`data.go` | daemon 无 `/private/var` 可写；`fsck` 失败 |
| launchd job 缓存 | **必需**（对自定义 daemon） | `docs/development.md`；`fwprep job` | 自建 daemon 不被加载（放 `LaunchDaemons` 会被忽略） |
| GPU / Metal bundle | 可选 | `README.md`（“otherwise iOS falls back to CPU rendering”）、`gpu/README.md`「What does not work yet」 | 变 CPU 渲染，**更慢但能起**；Docker 镜像默认无 GPU |
| 音频驱动 `iDroidAudio.driver` | 可选 | `scripts/install-audio.sh`（缺则打印 “no sound” 并 `exit 0`） | 无声，不影响 boot |
| `idroid-installd` | 可选 | `scripts/install-installer.sh`（缺则提示） | 不能装 IPA |
| `idroid-dns` | 可选 | `scripts/install-dns.sh`（缺则提示）；`tests/guest/network.c` 只用 loopback | `Network.framework` 域名解析失败；TCP/loopback 不受影响 |
| motion 传感器 / HID | app-only | `app/.../MotionSensors.java`；`tools/panel.py` 注释「this has no sensors to send samples of」 | 无重力/姿态，锁屏方向不转；boot 不受影响 |
| 电量 socket | app-only | `--battery-socket` 仅 `Kernel.java:67` 传；文档说「配置了才等 2 秒」 | 不传即不等 |
| 触感 / display relay | app-only | `HapticLink.java`、`Gpu.java:101` | 无触感、帧走 panel link（拷贝） |
| 锁屏 | 默认关 | `fwprep data` 的 `SBDontLockEver`；`IDROID_LOCKSCREEN=1` 保留 | 保留则需 `panel.sh wake` 解锁（`gpu/README.md`） |
| Setup Assistant | 默认已完成 | `fwprep data` | 否则首次 boot 停在引导 |
| 缺硬件 daemon | 默认关闭 | `fwprep data` | 否则 crash-loop，拖慢 boot |
| Apple Watch 支持 | 可选 | `docs/architecture.md`「A second device」 | 与手机 boot 无关 |

**最小 boot 命令**（Docker 的 `entrypoint.sh` 恰好就是这条的最小化）：

```sh
ikernel --root "$ROOT" --panel-port 27042 --refresh 60 /sbin/launchd
```

加任意 panel 客户端（`docker/web-panel.py` 或 `tools/panel.py`）即可看到 Home Screen；不需要 GPU、音频、DNS、安装器、传感器、电池、触感、锁屏。

### 失败 / 仅仅变慢 的分界

| 现象 | 判定 | 依据 |
| --- | --- | --- |
| 缺 LSE | **不可能**（官方明确不支持） | `KNOWN-ISSUES.md:64` |
| `PR_PAC_SET_ENABLED_KEYS` 失败 | **不可能**（fatal） | `signals.cpp:317-319` |
| seccomp filter 装不上 / 宿主拦截 | **不可能**（fatal / exit 126） | `signals.cpp:707-710`、`main.cpp:65-70` |
| 固定地址 mmap 失败、memfd 失败 | **不可能** | `shm.cpp:162-165`、`p0probe.c` |
| shared cache 未 patch / UUID 不匹配 | **不可能**（加载即崩） | `docs/architecture.md`、`fwprep cache` |
| 缺 `registry.bin`/`launchd.plist`/`disk0s1` | **不可能** | 上表 |
| guest 二进制未 ad-hoc 签名 | **不可能**（dyld 拒绝） | `docs/development.md`「Unsigned guest binaries」 |
| NTFS/9p 上的 rootfs | **不可能**（语义不符） | `tests/host/*` 的 stat/xattr/path 语义 ◐ |
| 无 GPU | 仅变慢 | CPU 渲染，文档明示可回退 |
| 无音频/DNS/安装器/传感器 | 功能缺失 | 各 `install-*.sh` 的软失败 |
| 首次 boot 迁移 49 个系统 app | 仅变慢（数分钟） | `docs/development.md`；模拟器 ×3 |
| 全系统 TCG 模拟 | 仅变慢（数量级） | 第 8 节 |
| daemon crash-loop | 表现为「慢」 | `docs/development.md`「Slow boots」 |

---

## Windows 分层验收计划（10 阶段）

> 阶段 1–3 = compile，4–6 = module，7–10 = integration。除注明外，命令都在 **WSL2 的 Linux shell** 里执行（原生 Windows `pwsh` 跑不了这些 POSIX 脚本：`device.sh` 依赖 `ps`/`readlink /proc`/`md5`/`cmp`/`tar`）。`$REPO` 指仓库根（建议放在 WSL2 的 ext4 内，不要放 `/mnt/c`）。

**环境前提（先做一次，决定后面能做几阶段）**

```sh
wsl --install -d Ubuntu-24.04            # x86_64 Windows：只能做 1–5 + 6 的一部分
# ARM64 Windows：Docker Desktop (WSL2 backend) + docker run --platform linux/arm64
# 或 QEMU 全系统：qemu-system-aarch64 -M virt -cpu max -m 8192 ...
```

| # | 阶段 | 命令（在 WSL2 bash 中） | 期望证据 | x64 Windows 可行性 |
| --- | --- | --- | --- | --- |
| 1 | 编译 ikernel | `export ANDROID_NDK=$HOME/ndk/29.0.14206865; bash scripts/build.sh` | `build/android/ikernel`；`file` 显示 `ELF 64-bit LSB … ARM aarch64, statically linked`；`readelf -l` 无 `INTERP` | ✅ 可做（NDK 支持 Windows 宿主） |
| 2 | 模块单测编译 | `bash scripts/test-host.sh build` | `build/host/{locktest,pathtest,fdtest,stattest,xattrtest}` 五个 aarch64 静态 ELF | ✅ 可做 |
| 3 | 模块单测执行 | `IDROID_TARGET=local bash scripts/test-host.sh`（需 arm64 Linux）；x86 上退化为手工：`c++ -std=gnu++20 -O2 -fno-exceptions -fno-rtti tests/host/pathtest.cpp kernel/path.cpp kernel/darwin.cpp -o /tmp/pathtest && /tmp/pathtest` | 五个测试全部打印 `done`（`locktest` 末行 `done`） | ⚠️ 部分：WSL2 x86_64 上可试手工编译；脚本路径硬编码 `aarch64-linux-android33` |
| 4 | fwprep 构建 + Go 测试 | `bash scripts/build-fwprep.sh host`；`(cd tools/fwprep && go vet ./... && go test ./...)` | `build/host/fwprep` 可执行；`go test` ok | ✅（cgo 需 mingw，或直接在 WSL2 里装 gcc） |
| 5 | 固件获取与解析 | `python3 docker/fetch-firmware.py --device iPhone14,7 --out work/fw` 或 `curl -C - -o work/fw.ipsw "$IPSW_URL"` | 三个成员尺寸与 `DEVICES` 一致（51,588 / 2,415,919,104 / 8,388,608,000），CRC 校验通过 | ✅ 可做（11.4 GB 网络+磁盘） |
| 6 | rootfs 组装 | `build/host/fwprep install -firmware work/fw -root work/local/root -ikernel build/android/ikernel -device iPhone14,7` | 成功：`root/System` 完整、`root/private/var/.data-volume`、`root/dev/disk0s1`、`fwprep install` 退出 0 | ⚠️ **解包可、格式化不可**：`install.go:164 → data.go:258` 要 `exec ikernel … /sbin/newfs_apfs`，x86_64 上 `exec format error`。得到的是「半成品 rootfs」，不能 boot |
| 7 | ikernel 启动冒烟 | `build/android/ikernel --root work/local/root --panel-port 0 --log load,missing /usr/local/bin/hello` | `hello from iOS libSystem: pid …, argc 1, argv[0] /usr/local/bin/hello`；退出 0。失败时按日志定位：`the host's seccomp filter rejects system call N`（126）/ PAC 5.13 提示 / `shared arena: memfd` / mmap 失败 | ❌ 需 arm64 执行（WSL2-ARM 或 QEMU 全系统） |
| 8 | 单 guest 程序（Foundation/GCD/runloop） | `IDROID_TARGET=local bash scripts/run.sh /usr/local/bin/foundation` | 7 行输出（`1 foundation`…`7 serial queue`）+ `done` | ❌ 同上 |
| 9 | 测试套件 + ABI | `IDROID_TARGET=local bash scripts/test-guest.sh`（37 项）；`bash scripts/test-abi.sh`（8 项）；`python3 scripts/bench-compare.py …` | 37×`ok`、8 组 ABI 逐行一致（除 `deviations.txt`）、bench 表；`triage-log.sh` 计数为 0/可解释 | ❌ 同上；ABI 的 `xnu` 对照组还需要 macOS arm64 |
| 10 | 完整 boot 到 SpringBoard | `docker run --rm -it --platform linux/arm64 --security-opt seccomp=unconfined -p 127.0.0.1:8080:8080 -v idroid-data:/data ghcr.io/tiann/idroid:latest`；或 `IDROID_TARGET=local` 下 `ikernel --root … --panel-port 27042 --refresh 60 /sbin/launchd` | `boot.log` 含 `panel link on …:27042`；`curl -s 127.0.0.1:8080/api/status` 的 `frames > 0`；截图见 Home Screen；`triage-log.sh boot.log` 无 crash-loop；首 boot 与热 boot 耗时（对照 `KNOWN-ISSUES.md:52-54` 的 2 min / 40 s / <1 min）；10/60/240/300 s watchdog 未触发 | ❌ 仅 arm64（WSL2-ARM/Docker-ARM 原生，或 QEMU 全系统 TCG） |

**判定口径**：每个阶段都必须产出**可复核的原始证据**（文件 + 退出码 + 日志片段），且写入审计记录；阶段 6 在 x86_64 上的「半成品」不得计入通过。

---

## 风险清单（QEMU TCG / WSL2 专章）

1. **qemu-user 不可用（结论性）**：ikernel 的正确性建立在「seccomp 用 `instruction_pointer` 判定 guest 区间」之上（`signals.cpp:700-704`、`p0probe.c` 的同一构造）。qemu-user 下被执行的是 qemu 进程本身，`seccomp_data.instruction_pointer` 是 qemu 的 PC，过滤器语义整体错位；`PR_PAC_SET_ENABLED_KEYS` 也会落到 qemu 的 prctl 模拟上。**因此只有 `qemu-system-aarch64` 全系统 TCG 这一条模拟路径。**
2. **TCG 性能**：仓库无任何 TCG 数据（按审计要求标注为推断）。boot 40 s、首 boot 约 10 分钟（app 内）这两条基线在 TCG 下预计放大一个数量级以上，首 boot 可能到小时级；`--refresh`/`frames` 日志会放大 IO。**必须用「相对基线」而不是绝对秒数判定**。
3. **TCG CPU 特性**：需 `-cpu max` 才有 LSE / PAuth / RCpc。若 CPU 模型缺 PAuth，会走 `fwprep cache -nopauth` + `kernel/isa_compat.cpp` 的软件陷阱路径，文档自述「experimental」（`docs/architecture.md:18-20`）→ 可能能跑但未验证。
4. **WSL2 内核配置未知**：`CONFIG_ARM64_PTR_AUTH`、seccomp、memfd、`MAP_FIXED_NOREPLACE`、`/proc`、pids 上限都是配置项。**必须先用 `spikes/p0probe.c` 在目标 WSL2 里跑一遍**（它逐项打印 LSE/RCpc/PAuth/`prctl(60)`/固定地址 mmap/memfd+futex/seccomp-trap），这是最便宜的门禁。
5. **WSL2 文件系统**：`/mnt/c`（drvfs/9p）不满足 POSIX 语义（权限位、大小写、符号链接、稀疏文件、`xattr`），rootfs 必须放在 ext4 VHD（`~/idroid`）；22 GB root + 11 GB IPSW 也要放在那里。
6. **WSL2 内存**：默认上限约为 Windows 内存的一半；arena 是 8 GiB 虚拟（按需 touch，`shm.cpp:27`）+ 22 GB rootfs 页缓存 + ~210 进程 → 建议 `.wslconfig` 给 12 GB 以上。
7. **Docker Desktop 的默认 seccomp profile**：仓库明确要求 `seccomp=unconfined`（`Dockerfile:12`、`README.md:117`、`docker-compose.yml`）。具体拦的是哪条 syscall 文档未写（❓），但 ikernel 装 filter 失败即 `fatal`（`signals.cpp:709-710`），所以这条不能省。
8. **脚本可移植性**：`device.sh` 依赖 `ps -o pid= -u`、`readlink /proc/$p/exe`、`md5`/`md5sum`、`cmp`、`tar`、POSIX `sh`；`docker/entrypoint.sh` 是 bash + 数组。**原生 Windows 无法直接运行**，移植要么全走 WSL2，要么重写这些脚本（重写则失去与上游脚本证据的可比性）。
9. **时基抖动**：`tests/guest/timebase.c` 断言 `hw.tbfrequency == 24 MHz`、`numer*3 == denom*125`，并用 ±1000 µs 容差对齐墙钟。TCG 下调度抖动可能造成**假失败**，需在 TCG 上单独复测该项。
10. **端口/绑定**：panel link 默认 `127.0.0.1`（`hostlink.cpp:314-327`）。容器内要靠镜像的 `IDROID_PANEL_BIND=0.0.0.0` 才能被 `-p` 发布；Windows 侧还需注意端口占用与防火墙。
11. **没有 Xcode**：`tests/guest`、`guest/audio|dns|installer`、Metal bundle 都只能由 macOS 构建（`build-guest.sh`）。Windows 侧只能用 CI 的 `guest` artifact，或放弃音频/安装器/GPU 相关阶段。
12. **签名**：guest 二进制必须 ad-hoc 签名才对 dyld 可见（`docs/development.md`）；Windows 上无 `codesign`，只能复用 macOS 产物。

---

## 无法确认的问题

1. **页面大小**：CI 打印 `getconf PAGESIZE` 但不判定；iOS 为 16 KiB 页，Linux 宿主 4 KiB 时 ikernel 如何处理，文档未说明。WSL2 通常 4 KiB → **必须实测**（影响 `vm`/`mach_vm_*`/shared cache 映射）。
2. **Docker 默认 seccomp 具体拦截项**：文档只要求 `unconfined`，未给被拦 syscall。
3. **ikernel 自身是否依赖 `/proc`**：脚本层大量依赖；内核层未见文档说明（本审计未读 `kernel/` 全部源码）。
4. **`--display` / `--pid` / `-e` 的精确语义**：`usage()` 未列，仅见实现解析与 app 侧调用。
5. **QEMU TCG 是否如实暴露 LSE/PAuth**（`-cpu max` 的理论行为无仓库证据）。
6. **WSL2-ARM 上 `linux/arm64` 是否真的零翻译**：取决于 Windows 11 ARM 版本 + Docker Desktop/WSL2 内核，仓库无任何 WSL 说明。
7. **首次 boot 在无 GPU/无传感器的 Docker 里的实测耗时**：README 只给设备数据，未给容器数据。
8. **40 GB 是否覆盖「IPSW + root + 新 Data volume」同时存在**：`entrypoint.sh` 默认不删 IPSW（`IDROID_KEEP_FIRMWARE=0` 时由 `fwprep install` 决定），CI 的 40 GB 判定是在「IPSW 已删、root 已建」之后。
9. **`docker-compose.yml` 的 `IDROID_BIND_HOST` 注释**暗示按 loopback 发布，但容器内 web 面板硬编码 `--listen-host 0.0.0.0`（`entrypoint.sh`）；两者组合下的可达性未在仓库中测试。
10. **Windows 上 `fwprep install` 的纯 Go 部分**（AEA/APFS 解析）是否真的与平台无关：代码看起来可移植，但未在 Windows 上验证过（CI 只在 Linux 上跑 `go test`）。

---

### 审计边界与工作区状态

- 本审计只读，**未改动 `src/` 任何文件**；结论钉在 commit `45d4d3555579f8559c50af30fed0b27c101c5cef`（“Known issues and the bug form name v0.5 (#531)”）。
- 审计期间在 `src/` 观察到**非本审计产生的未提交改动**：`M tools/fwprep/cache.go`，新增 `tools/fwprep/{localfd_unix.go,localfd_windows.go,mmap_unix.go,mmap_windows.go}`。从命名看，这是在为 `fwprep` 增加 Windows 的 `mmap`/本地 fd 垫片，可能直接影响第 6 阶段（`fwprep install` 的纯 Go 部分能否在 x86_64 Windows 上跑通）与第 5 阶段的可行性判断。**本文件的第 6 阶段结论只对 `45d4d35` 成立**；若该改动落地，需要重跑第 5–6 阶段并更新结论。
- 同理，任何「Windows 端口」的验收记录都必须写明所测 commit 与是否有未提交改动，否则证据不可复现。

### 附：与 app 侧运行时参数的交叉核对（供 05 号审计对照）

| 能力 | app 传入的参数（证据） | Docker 传入 | 差异后果 |
| --- | --- | --- | --- |
| `--root` | `Kernel.java:65` | ✅ | 一致 |
| `--panel-port` | `Kernel.java:87`（可被 `files/ikernel.args` 覆盖） | ✅ | 一致 |
| `--refresh` | `Gpu.java:330`（取屏幕最快刷新率） | ✅（`IDROID_REFRESH`，默认 60） | Docker 固定 60 |
| `--scratch` | app 用 `files/dev` 下的独立目录 | ❌ | 单实例，无并行 |
| `--battery-socket` | `Kernel.java:67` | ❌ | 无电量数据 |
| `--display`（relay） | `Gpu.java:101` / `boot-gpu.sh` | ❌ | 帧只走 panel link（有拷贝、≤30 FPS on CPU 路径） |
| `--gpu` / `--gpu-not` / `--guest-env` | `Gpu.java:317-325` | ❌（仅 `IDROID_ARGS` 可手加） | 无硬件渲染；CA 的那些关闭开关在 Docker 也没意义 |
| 音频/触感/传感器/IPA | app 侧 Java 链路（`AudioLink`/`HapticLink`/`MotionSensors`/`Installer`） | 只能挂载 guest 侧驱动（audio/dns/installer），**无 sensors/haptics/battery** | Docker 是「最小可 boot」形态 |
