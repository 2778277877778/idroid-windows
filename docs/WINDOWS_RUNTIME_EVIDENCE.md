# Windows 运行层实测证据（QEMU / TCG）

- 主机：Windows 11 x64（Microsoft Windows NT 10.0.26300），Intel Core Ultra 5 225H，15.4 GB RAM。
- 上游：iDroid `45d4d35`，`windows-port` 分支。
- 目的：记录在 **没有 ARM64 硬件** 的 x64 Windows 上，用 QEMU 全系统模拟把 iDroid 的 Linux/arm64 运行层真正跑起来的证据；不把“能启动 Linux”说成“iOS 已启动”。

## 1. QEMU 的获取与可用性

官方 `qemu.weilnetz.de`（winget/Scoop 也指向它）在本机约 11 KiB/s，197 MB 需约 5 小时，放弃。改用 **MSYS2 ucrt64 镜像**（清华 2.4–4.8 MiB/s）下载 `mingw-w64-ucrt-x86_64-qemu` 11.1.4 及其依赖闭包，解压到：

```
runtime/qemu/vendor/msys2/ucrt64/bin/qemu-system-aarch64.exe
runtime/qemu/vendor/msys2/ucrt64/share/qemu/edk2-aarch64-code.fd
```

实测：

```
$ qemu-system-aarch64.exe --version
QEMU emulator version 11.1.4
Copyright (c) 2003-2026 Fabrice Bellard and the QEMU Project developers
```

两个非显然的坑（已写入 `runtime/qemu/provision.ps1`）：
- QEMU 需要 `-L <prefix>/share/qemu` 才能找到固件；
- **SDL3 是运行时 dlopen 的**，缺 `SDL3.dll` 时 `--version` 会弹出一个模态 “Error: Failed loading SDL3 library.” 窗口，看起来像挂起。补 `mingw-w64-ucrt-x86_64-sdl3` 后正常。

## 2. arm64 Linux 启动（Alpine 6.12.115）

命令（见 `tools/qemu_serial.py`）：

```
qemu-system-aarch64 -M virt -cpu max -m 4096 -smp 4 \
  -kernel runtime/vm/vmlinuz-virt -initrd runtime/vm/initramfs-virt \
  -append "console=ttyAMA0,115200 quiet modloop=http://10.0.2.2:8000/modloop-virt" \
  -drive file=runtime/vm/disk0.img,if=virtio,format=raw \
  -netdev user,id=n0 -device virtio-net-device,netdev=n0 \
  -display none -serial tcp:127.0.0.1:4455,server=on,wait=off
```

串口证据（`runtime/vm/alpine-probe.log`）：

```
~ # uname -a
Linux (none) 6.12.115-0-virt #1-Alpine SMP PREEMPT_DYNAMIC 2026-11-01 10:34:06 aarch64 Linux
~ # grep -m1 Features /proc/cpuinfo
Features : fp asimd ... atomics ... jscvt ... lrcpc ... paca pacg ... sve2 ...
~ # cat /proc/sys/kernel/seccomp/actions_avail
kill_process kill_thread trap errno user_notif trace log allow
~ # free -m
              total        used        free
Mem:           3918          43        3850
```

结论：
- QEMU TCG 的 `-cpu max` 向 guest 暴露了 **LSE（atomics）**、**PAuth（paca/pacg）**、**RCpc（lrcpc）**、**JSCVT**，覆盖 iDroid README 的 CPU 下限；
- 内核支持 `SECCOMP_RET_TRAP`，即 `ikernel` 的 SIGSYS 兜底路径有可用的内核语义；
- 这是“全系统模拟”，不是 qemu-user：guest 的 `svc` 由 guest Linux 内核处理，不存在审计中否决的 qemu-user 语义错位。

## 3. iDroid 的 Debian/arm64 用户态

从 `ghcr.io/tiann/idroid:latest` 的 `linux/arm64` 镜像提取 rootfs（无 Docker；直接读 OCI 层）：

- 9 层，62.52 MiB 压缩，逐层 SHA-256 校验；
- 解出 **6817 个文件 / 980 个目录 / 877 个符号链接**，rootfs tar 224,563,200 B；
- `usr/local/bin/ikernel` 1,425,832 B，ELF64 LE `ET_EXEC`，machine `0xB7`（AArch64），mode 0755；
- `usr/local/bin/fwprep` 7,403,544 B，AArch64；
- rootfs 内的 `/etc/os-release` 为 `Debian GNU/Linux 12 (bookworm)`。

在 QEMU guest 中把该 tar 解到 ext4 虚拟盘（`/dev/vda`，64 GiB raw），加载 modloop 里的 `ext4.ko` 后 chroot：

```
~ # chroot /mnt /bin/sh -c "uname -a; head -2 /etc/os-release; /usr/local/bin/fwprep 2>&1 | head -3"
Linux (none) 6.12.115-0-virt ... aarch64 GNU/Linux
PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
NAME="Debian GNU/Linux"
usage: fwprep install -firmware DIR -root DIR -ikernel PATH [-device MODEL]
...
~ # chroot /mnt /usr/local/bin/ikernel
usage: ikernel --root DIR [--log ...] [--panel-port N] [--refresh HZ] ... /guest/program
```

这证明：**iDroid 自己的 arm64 Linux 程序在 Windows x64 + QEMU TCG 下真实执行了**，包括动态链接、Debian 用户态和参数解析；不是“编译通过”。

## 4. 固件

`src/docker/fetch-firmware.py` 从 Apple CDN 下载并逐成员 CRC32 校验：

| 成员 | 字节 |
| --- | --- |
| `DeviceTree.d27ap.im4p` | 51,568 |
| `141-09773-235.dmg.aea` | 2,415,919,104 |
| `141-10327-223.dmg.aea` | 8,388,608,000 |

日志：`runtime/vm/firmware-download.log`，末尾 `all firmware members ready.`。下载速率约 7–12 MiB/s。

guest 内经 `10.0.2.2` HTTP 从宿主读取固件：2.4 GB 用时 **47.8 s**（约 50 MiB/s），说明 QEMU slirp 不是瓶颈。

## 5. fwprep install（已完成）

`fwprep install -firmware /data/firmware -root /data/root -ikernel /usr/local/bin/ikernel -keep` 在 Debian arm64 chroot 内完成，日志 `runtime/vm/ios-install.log`：

```
progress 14012773952 228716      # 系统卷 + cryptex 解包（约 14 GB，22.8 万文件）
progress 82 82                   # shared cache 补丁
step registry
step data
step done
__IDROID_DONE_0__
```

产物：

```
/mnt/data/disks/disk0s1                 137438953472 bytes  (sparse APFS image)
/mnt/data/root/.system-volume           0
/mnt/data/root/private/var/.data-volume 0
```

关键意义：`step data` 内部由 `fwprep` 执行 `ikernel --scratch ... /sbin/newfs_apfs ...`（`src/tools/fwprep/data.go:258`），它在 QEMU TCG 下**成功执行并完成 APFS 格式化**；这同时验证了 arm64 guest 执行、`prctl(PR_PAC_SET_ENABLED_KEYS)`、SIGSYS 路径和 `newfs_apfs` 的 guest 运行。

## 6a. Windows 上第一次显示 iOS 画面（2026-12-12）

在这一步之前，宿主一直“连上了 27042 但没有帧”。根因不是 ikernel 没画，而是两个网络问题：

1. ikernel 的 panel link 默认只绑 `127.0.0.1`；QEMU 的 `hostfwd` 转发到 guest 的 `10.0.2.15:27042`，到不了 loopback。修复：guest 里设 `IDROID_PANEL_BIND=0.0.0.0`。
2. Debian slim rootfs 没有 `ip` 命令，init 里的 `ip link/addr` 静默失败，eth0 没有地址，QEMU 的 hostfwd 到不了 guest。修复：在自定义 initramfs 里、`insmod virtio_net` **之后**用 busybox 配置 `eth0`（10.0.2.15/24，默认路由 10.0.2.2）。

修复后，Windows 侧第一次收到真实 iOS 帧：

```
power on=1 refresh=60
sensor 5 interval 1 us
frame 1170x2532 seq=3 bytes=11849760
saved docs/images/windows-ios-boot-logo.png
```

画面是 **iOS 启动时的 Apple logo**（1170×2532，四边黑边），不是模拟图。证据文件：[windows-ios-boot-logo.png](images/windows-ios-boot-logo.png)。后续 20+ 分钟反复探测都停在 seq=3，没有新的帧，也没有主屏幕；说明 boot 仍停在早期画面阶段（SpringBoard/backboardd 在该轮日志中已 spawn，但未接管显示）。

同一画面已经通过 **Windows 启动器**（remote 模式，连接 127.0.0.1:27042）显示出来：启动器状态栏为 `connected 0 fps 1170x2532`，画面为 Apple logo。截图证据：[windows-launcher-ios-boot.png](images/windows-launcher-ios-boot.png)。这是“Windows 前端 + 真实 iOS 帧”的端到端证据，但仍是启动画面，不是 SpringBoard 主屏幕。



## 6b. iOS launchd 启动（已到达）

用一个最小的自定义 initramfs（`tools/make_initramfs.py`）把 virtio/ext4 模块内置，挂载 `/dev/vda` 后 chroot，执行：

```
/usr/local/bin/ikernel -e CA_DISABLE_ASYNCHRONOUS=1 \
  --root /data/root --panel-port 27042 --refresh 60 /sbin/launchd
```

串口日志（`runtime/vm/ios-boot4.log` / `ios-boot5.log`）：

```
Code: /System/Library/xpc/launchd.plist Sig: /System/Library/xpc/launchd.plist.sig
cdhash: {...} is trusted
Sending validated cache to launchd
Cache sent to launchd successfully
com.apple.xpc.launchd|... (boot) <Notice>: Early boot complete. Continuing system boot.
ikernel: panel link on 127.0.0.1:27042
```

宿主侧 `Get-NetTCPConnection -LocalPort 27042` 显示 QEMU 在监听（hostfwd 生效）。**这是 iOS 用户空间真实启动到 launchd 的证据**，不是“Linux 能跑”或“二进制能执行”。

## 7. 当前阻塞：SpringBoard 未呈现

在 `-cpu max,pauth=off` + `fwprep cache -nopauth` + 移除 chronod/installd job 的组合下，launchd 已经真实 spawn 了系统关键进程。`--log load` 的证据（`runtime/vm/ios-boot15-load.log`）：

```
posix_spawn /System/Library/CoreServices/SpringBoard.app/SpringBoard: ...
exec /System/Library/CoreServices/SpringBoard.app/SpringBoard: dyld ...
posix_spawn /usr/libexec/runningboardd: ...
exec /usr/libexec/runningboardd: dyld ...
posix_spawn /usr/libexec/backboardd: ...
exec /usr/libexec/backboardd: dyld ...
ikernel: panel link on 127.0.0.1:27042
IOKit property PanelLayout of disp0: not found
```

也就是说：**SpringBoard、runningboardd、backboardd 都已被 launchd 启动并进入 dyld**，面板链路也已监听；但 20 分钟后仍没有新的 `IDFB` 帧，`panel_probe` 超时。backboardd 在初始化显示时查询 `disp0` 的 `PanelLayout`/`IOMFB*` 属性，其中 `PanelLayout` 为 `not found`，随后没有 scanout。最新的 `--log load,missing` 运行（`runtime/qemu/logs/serial-20261212-071014.log`）进一步确认：SpringBoard/backboardd 各 `exec` 2 次、`guest process ends` 为 0、没有 `XPC API Misuse`。

通过 guest 内 Python 诊断 shell（`runtime/vm/guest_shell.py`，hostfwd 127.0.0.1:2323，仅调试用）读取 `/proc`，确认这些进程仍然存活：

| PID | 进程 | 状态 | 线程数 | wchan |
| --- | --- | --- | --- | --- |
| 678 | SpringBoard | S (sleeping) | 13 | `futex_wait_queue` |
| 679 | runningboardd | S (sleeping) | 15 | `futex_wait_queue` |
| 686 | backboardd | S (sleeping) | 26 | `futex_wait_queue` |

`kill -30 678`（iDroid 的 dump-stacks 约定）也把 SpringBoard 各线程的 PC/LR 打到串口，例如主线程 `pc 0x23c53eae8 lr 0x18c39f058 x16 544`。用 `src/kernel/gen/trap_names.inc` 对 x16 解码：

- SpringBoard 主线程 `x16=544` → `ulock_wait2`；x0=`0x1ede31958`，与线程 1893 等的是同一个 ulock；另一线程 `x16=368` → `workq_kernreturn`。
- backboardd 的线程 `x16=-47` → `mach_msg2_trap`（Mach 消息等待）。
- 也就是说：**SpringBoard 在等一个 ulock，backboardd 在等 Mach 消息**，两者都没有崩溃；这更像 XPC/Mach 唤醒链没有走通，而不是渲染代码本身崩溃。

guest 内还能看到 `/proc/678/task/*/syscall` 的 futex 地址（多个线程等待 `0x1ede31958` 等），可作为下一步定位持锁线程的入口。ipsw 的符号化目录已通过 guest HTTP 拉到宿主（`runtime/vm/dyldcache`，82 个文件、6.25 GB），但 `ipsw dyld a2s` 需要同目录的 `.symbols` sidecar，当前固件缓存没有，暂未完成函数名解析。

已排除的变量（每次都是同一崩溃点或同一阶段）：

| 变量 | 结果 |
| --- | --- |
| 4 CPU / 1 CPU | 都复现 → 不是 TCG SMP 竞争 |
| QEMU 11.1.4 / 11.0.2 | 都复现 → 不是单个 QEMU 版本 |
| 8 GB / 12 GB guest RAM | 都复现 → 不是内存不足 |
| `-cpu max,sve=off` | 复现 → 不是 SVE 路径 |
| `-e CA_DISABLE_ASYNCHRONOUS=1` | 复现 |
| `--log missing` | 启动期有 `map_with_linking_np`、`necp_session_open`、`__disable_threadsignal` 等 ENOSYS，但关键进程仍能 spawn |
| `-cpu max,pauth=off` | 消除 chronod/lockdownd 的 libxpc abort；SpringBoard/backboardd 得以 spawn |
| 禁用 lockdownd | SpringBoard 仍 spawn；重新启用后仍在验证 |

- 结论：**launchd 与 SpringBoard 进程已启动，但显示/呈现阶段未完成**。当前最可疑的是显示服务：`PanelLayout of disp0` 缺失导致 backboardd 无法建立 scanout，而不是启动器或固件下载问题。
- 下一步：检查 `fwprep registry` 生成的 display 节点属性，确认 `PanelLayout`/`IOMFB*` 是否应该由 `add_virtual_services` 合成；或者在真实 arm64 Linux/WSL2 上复跑，判断是否 QEMU 特有。

## 8. 状态表

| 目标 | 状态 | 证据 |
| --- | --- | --- |
| Windows 启动器、面板客户端 | 已测试 | `tests/mock-panel/VERIFY_RESULT.txt`（32 项） |
| QEMU 在 Windows 上可运行 | 已测试 | `qemu-system-aarch64 --version` 11.1.4 |
| arm64 Linux 启动 | 已测试 | `alpine-probe.log` |
| iDroid Debian/arm64 用户态 | 已测试 | `alpine-chroot2.log`；ikernel/fwprep usage |
| 固件下载/CRC | 已测试 | `firmware-download.log` |
| fwprep install + newfs_apfs | 已测试 | `ios-install.log`；`step done` |
| launchd 启动 | **已测试** | `ios-boot4.log`；`Early boot complete` |
| **iOS 启动画面（Apple logo）** | **已测试（Windows 收到真实帧）** | `panel-first.png`；`docs/images/windows-ios-boot-logo.png`（1170×2532，seq=3） |
| SpringBoard / runningboardd / backboardd 进程 | **已测试（spawn/exec）** | `ios-boot15-load.log`：`posix_spawn` + `exec ... SpringBoard/runningboardd/backboardd` |
| SpringBoard 主屏幕（后续 `IDFB` 帧） | **未达到** | 启动画面之后 20+ 分钟仍停在 seq=3；无新的帧 |
| GPU / 音频 / 传感器 | 未实现 | 见 `KNOWN_ISSUES_WINDOWS.md` |

## 9. 复现

```
# 1) QEMU + Alpine + 依赖（首次；幂等）
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1

# 2) 固件（宿主，约 11 GB，CRC32 校验）
python src\docker\fetch-firmware.py --device iPhone14,7 --out runtime\vm\firmware

# 3) 准备 ext4 根盘（首次；见 runtime/vm/install-ios.cmds）
#    已生成的 runtime/vm/disk0.img 含 Debian rootfs 与 /data/root，不随仓库分发。

# 4) 启动（launcher 也调用同一脚本）
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\start-idroid.ps1 `
  -MemoryMb 8192 -Cpus 4 -PanelPort 27042
```

证据文件：`runtime/vm/alpine-probe.log`、`alpine-chroot2.log`、`ios-install.log`、`ios-boot4.log`、`ios-boot5.log`、`firmware-download.log`、`tests/mock-panel/VERIFY_RESULT.txt`。

