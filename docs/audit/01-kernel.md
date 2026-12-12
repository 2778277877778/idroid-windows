# 01 — ikernel Windows 移植审计

- **对象**：`C:\deepseekharnessWORKPLACE\idroid-win\src`（iDroid），commit `45d4d35`（`git log -1` = `Known issues and the bug form name v0.5 (#531)`）。检出分支实际是 **`windows-port`**（HEAD 仍为 `45d4d35`），而不是任务描述的 `main`。
- **仓库现状（与本审计无关，但值得知道）**：`git status` 显示 `tools/fwprep/` 下已有未提交的 Windows 改动——修改了 `cache.go`，并新增 `localfd_windows.go`、`mmap_windows.go`、`localfd_unix.go`、`mmap_unix.go`。`mmap_windows.go` 用 `CreateFileMapping`/`MapViewOfFile` 实现 `mapFile`，正是本审计建议的“用 section 替代 `mmap`”路线；这说明移植工作已在**宿主工具层**起步，而 `kernel/` 尚无任何 Windows 代码。这些文件不是本审计产生的。
- **范围（只读）**：`kernel/` 全部 `.cpp/.h/.S`（59 个文件、约 22,273 行，另有 `kernel/gen/` 的 740 + 1,193 行生成表）、`CMakeLists.txt`、`spikes/p0probe.c`、`scripts/build.sh`。
- **方法**：先读 `AGENTS.md`、`docs/architecture.md`；随后从唯一入口 `main()`（`kernel/main.cpp:76-192`）出发，沿真实调用点逐个追到实现，不按文件名推断职责。所有判断标注 `file:line`。
- **交叉验证**：`spikes/p0probe.c` 是仓库自带的能力探针，独立实现了本审计关心的两件事——按 IP 的 seccomp `SECCOMP_RET_TRAP` + `SIGSYS` 改寄存器（`spikes/p0probe.c:81-113`）、`memfd` + `fork` + 跨进程 futex（`:115-143`）。它不参与构建（`CMakeLists.txt` 未列），但可用来在目标宿主上复现结论。
- **被测二进制形态**：`CMakeLists.txt:13-49` 链接 `-static`，NDK 工具链 `arm64-v8a / android-33`（`scripts/build.sh:7-11`），编译期 `-fno-exceptions -fno-rtti -fno-stack-protector`（`CMakeLists.txt:10-11`）。这些选项本身说明它假设自己运行在一个“根内核”之上，而不是作为一个普通应用库被加载。
- **未做**：没有修改 `src/` 下任何文件；未在真机/模拟器上运行（因此所有“需实测”项单列在末节）。

---

## 摘要

- **ikernel 不是“内核库”，而是“进程内的 XNU 个性”**：每个 iOS 进程就是一个 Linux 进程（`kernel/proc.cpp:49-60`、`:622-679`），跨进程内核状态放在一个 8 GiB 的 `memfd` 共享 arena 里（`kernel/shm.cpp:27`、`:161-171`），靠 `fork` 继承同一虚拟地址。
- **陷入机制是双路径**：约 99% 的 `svc #0x80` 在镜像映射期被改写成 `b trampoline`，直接跳进用户态 `idroid_fast_svc_entry`（`kernel/loader.cpp:455-535`、`:750-773`，`kernel/entry.S:78-181`）；**只有剩余 svc 才走 seccomp + SIGSYS**（`kernel/signals.cpp:697-711`）。这决定了 Windows 移植的真实工作量——不是“重写 seccomp”，而是“把已有的改写机制从 2 个镜像扩到全部镜像”。
- **seccomp 过滤器按指令地址（而不是系统调用号）判定**：取 `seccomp_data.instruction_pointer` 的高 32 位，用两条 `JGE` 判 `[0x100000000, 0x1800000000)`，命中返回 `SECCOMP_RET_TRAP`（`kernel/signals.cpp:699-705`）。Windows 没有等价机制：既没有“按 IP 拦截 syscall”，也没有 `SIGSYS` 这种可改写 `ucontext` 的同步异常。
- **Linux 专有依赖集中在 8 类原语**，且是“语义级”而非“调用级”依赖：`fork`/`wait4`、按地址的 `mmap`/`mremap`（`MAP_FIXED` 31 处）、`memfd_create`、`futex`（19 处）、`seccomp`+`SIGSYS`、`/proc`（18 处字符串路径）、`epoll`/`eventfd`（kqueue 后端）、`AF_UNIX`+`SO_PEERCRED`（23/4 处）。
- **ARM64 面要求 LSE 原子、NEON、PAuth（且必须能关掉地址密钥）、RCpc、JSCVT**。关密钥靠 `prctl(60)`（`kernel/signals.cpp:317`）——纯 Linux 内核特性；无 PAuth 的 CPU 用 fwprep 预改写 + `isa_compat.cpp` 软件模拟兜底（`kernel/isa_compat.cpp:231-259`）。**LSE 是硬门槛，仓库自己写明不做软件模拟**（`KNOWN-ISSUES.md:64`）。
- **原生 Win32 进程不可能直接承载当前设计**，三处语义缺失各自独立致命：(1) 无按地址的同步 syscall 拦截；(2) 无 `fork`（客户机地址空间、共享缓存映射、trampoline 页、fd 表全部靠 `fork` 隐式继承）；(3) 无 `SIGSEGV`/`SIGBUS` 的“可改写寄存器并重试同一条指令”模型（`kernel/signals.cpp:591-602`）。
- **qemu-user 不能透明承载**：guest 的 `svc` 在到达宿主内核前已被 qemu 解码，过滤器看到的 `instruction_pointer` 是 qemu 自己的 PC；`seccomp(2)`、`prctl(60)`、`process_vm_readv`、`pidfd_getfd`、`/proc` 语义也都失真。详见专节。
- **kernel 自身零 Android 框架依赖**：全目录没有 JNI、`AHardwareBuffer`、`ANativeWindow`、`android/log.h`、`__system_property`（grep 无命中）。Android 专有面只有 4 项：应用沙箱假设、`/dev/socket/dnsproxyd`、bionic 的 `x18`/`TPIDR_EL0` 平台约定、以及外层 seccomp 策略（`kernel/main.cpp:65-72`）。`AHardwareBuffer`/`Surface` 在 `app/` 与 `gpu-host`，kernel 侧的边界是 `kernel/display_link.h`。
- **可移植资产比预期多**：`gen/trap_names.inc`（659 项）、`gen/mig_names.inc`（367 项）、`bsd*.cpp` 的 219 个 `case B_*`、`mach.cpp` 的 47 个 trap、`ipc.cpp`/`mig.cpp` 的 Mach 语义、`iokit.cpp` 的 registry 匹配、`loader.cpp` 的 Mach-O/dyld-cache 解析——只依赖 `shm`/`vm`/`file` 抽象，与宿主 OS 无关。
- **现实路径**：把 seccomp 换成“全量 svc 改写 + VEH 兜底”，把 `fork` 换成“显式 handoff 的 `CreateProcess` 协议”，把 `ucontext` 换成 `CONTEXT`+`SetThreadContext`。单进程跑一个 iOS 二进制可行；跑完整 `launchd` 生态（512 项进程表 `kernel/proc.cpp:47`、`posix_spawn` 的 fd 继承、`wait4`、`kill`）是量级性障碍。
- **状态口径**：下述 20 个子系统在 Linux/Android 上**全部已实现且被真实调用点使用**；Windows 侧**全部未移植**——仓库里没有任何 `#ifdef _WIN32`、没有 CMake 平台分支、也没有 OS 抽象接口层（`CMakeLists.txt` 全文只有一条 Android 工具链路径）。

---

## 调用链追踪（子系统实际做什么）

> 每条链都是“入口 → 实现 → 副作用”，用于替代按文件名归类。

**1. 入口 / trap / seccomp**
`main()`（`kernel/main.cpp:76`）→ 参数解析（`:95-139`）→ `log_init()`（`:145`）→ `path::set_root()`（`:147`）→ 清理 `.ikernel-shm`（`:156-168`）→ `shm::init()`（`:169`）→ `battery::init()`（`:170`）→ `ipc::init(first_pid)`（`:177`）→ `proc::init_first()`（`:178`）→ `vm::reserve_all()`（`:184`）→ `install_signal_handlers()`（`:185`）→ `install_seccomp()`（`:186`）→ `proc::exec_image()`（`:191`）→ `idroid_enter_guest_regs()`（`kernel/entry.S:34`）。
之后每次 guest `svc`：要么 trampoline → `idroid_fast_svc_entry`（`entry.S:78`）→ `idroid_fast_svc_dispatch`（`kernel/signals.cpp:569`），要么 `SIGSYS` → `idroid_signal_entry`（`entry.S:186`）→ `idroid_signal_dispatch`（`signals.cpp:575`）；两条都汇入 `trap::dispatch()`（`kernel/trap.cpp:53`）：`x16 < 0` → `mach()`（`:89`），`x16 > 0` → `bsd()`（`:108`），`0x80000000` → 平台调用（`:66-80`），`-3/-4` → ARM time trap（`:61-65`）。

**2. 信号**
`install_signal_handlers()`（`signals.cpp:683-695`）为 `SIGSYS/SIGSEGV/SIGBUS/SIGILL/SIGTRAP/SIGFPE` 装同一个 `SA_SIGINFO|SA_ONSTACK|SA_NODEFER` 入口，另装 `SIGPWR(30)` 与 `SIGRT(63)`（`signals.h:64`、`:72`）。handler 入口先从 `sp` 掩出 256 KiB 对齐的 `ThreadHost`（`entry.S:194-199`），校验 magic `"DIOR"`（`entry.S:196-198`，`signals.h:14`），恢复 host 的 `x18`/`TPIDR_EL0`，再调 C++。每条线程的块由 `thread_prepare()`（`signals.cpp:277-321`）建立：`mmap` 2×256 KiB、对齐、`sigaltstack`、关 PAC 密钥。

**3. proc / fork**
`bsd(B_fork)`（`kernel/bsd.cpp:1395`）→ `proc::fork()`（`proc.cpp:622`）：先在共享 arena 里占进程表 slot、分配 guest pid、建 Mach task（`ipc::task_create_for_spawn`，`:631`），再 `fork_guest()`（`:49-60`，真实 `::fork()` 在 `:53`）；父进程写回 `host_pid` 返回，子进程 `become_task` + 六个 `reset_after_fork`（`:666-672`）。`posix_spawn`（`:391-617`）同构，但额外解析 `_posix_spawn_args_desc` 的 file actions（`:576-613`）、port actions（`:526-541`）、persona（`:444-450`）、sandbox container（`:409-443`）。

**4. 线程**
`bsd(B_bsdthread_create)`（`bsd.cpp:1585`）→ `threads::bsdthread_create()`（`threads.cpp:397`）→ 组 `GuestRegs`（`pc = thread_start`）→ `spawn()`（`:385-394`）→ `create_host_thread()`（`signals.cpp:47-56`）→ `host_thread_main`（`threads.cpp:46-69`）→ `thread_prepare()` → `idroid_enter_guest_regs()`。workqueue 走 `workq_kernreturn`（`:442-472`）：`WQOPS_THREAD_RETURN` 等 op 通过 `park_worker()`（`:311-343`）改写保存的 `ucontext` 来“重启” `_pthread_wqthread`，而不是返回。

**5. VM / memobj / shm**
`bsd(B_mmap)`（`bsd.cpp:1290`）→ `do_mmap()`（`:268-317`）：`vm::allocate()` 选地址 → `mmap(MAP_FIXED)` → `vm::mark()`。Mach 侧 `M__kernelrpc_mach_vm_allocate_trap`（`kernel/mach.cpp:193`）→ `vm::map_anon()`（`vm.cpp:306-336`）。有内存对象时 `memobj::map_entry()`（`memobj.cpp:963-1026`）先 `vm::map_anon(PROT_NONE)` 占位，再 `mmap(entry_file, MAP_FIXED)` 覆盖。`shm::init()`（`shm.cpp:161-171`）建 arena；`shm::make<T>()` 在 `proc.cpp:220`、`ipc.cpp:1565-1567`、`iosurface.cpp:342`、`memobj.cpp:142`、`iokit.cpp:1913`、`gpu.cpp:440` 分配所有内核表。

**6. BSD 系统调用**
`bsd()`（`bsd.cpp:988-1698`）是 107 个大 case，未命中的转发给 `net_call()`（`bsd_net.cpp:848`）、`fs_call()`（`bsd_fs.cpp:710`）、`misc_call()`（`bsd_misc.cpp:220`），最后 `ILOG(kMissing)` + `ENOSYS`（`bsd.cpp:1689-1696`）。注意 `B_sigaction/B_sigprocmask/__sigwait` 是**空实现**（`:1455-1460`：返回成功但不记录），`B_sigsuspend` 永久 futex 等待（`:1450-1453`）——**guest 信号投递本来就没有实现**，这一点对移植是减负项。

**7. BSD fd / fs / net / proc / sysctl**
`B_getdirentries64` → `bsd_fd::getdirentries64()`（`bsd_fd.cpp:21-71`，自解析 `linux_dirent64` 并重排成 Darwin `struct dirent`）；`fs_call()` 里的 `getattrlist/setattrlist`（`bsd_fs.cpp:276`、`:524`）把 `stat` 拼成 XNU 的 attribute buffer；`net_call()` 把 Darwin socket 语义映射到 Linux socket（`bsd_net.cpp:848-958`）；`sysctl()`（`bsd_sysctl.cpp:313-389`）查静态表 + `kern.proc.pid` 动态拼 `kinfo_proc`；`proc_info`（`bsd_proc.cpp:56`）拼 `proc_bsdinfo`。

**8. Mach IPC / MIG**
`M_mach_msg2_trap`（`mach.cpp:207`）/`M_mach_msg_trap`（`:208-223`）→ `ipc::mach_msg()`（`ipc.cpp:2527-2589`）→ `copyin_msg()` 解析消息头、descriptor、OOL 数据（`:1031-1136`）→ `enqueue()`（`:710-771`）→ 接收方 `receive()`（`:1321-1405`）或 `mach_msg` 同步等待；若目标端口是内核对象（`kobject_of`），`ipc.cpp:2570` 调 `mig::serve()`（`mig.cpp:274`）→ `iokit::serve()` / `iosurface::trap()`。端口表按 task 分片（`ipc.cpp:261-305`），task 在 `fork` 时新建（`:1584-1605`）。

**9. kevent**
`bsd(B_kqueue)`（`bsd.cpp:1578`）→ `kevent::kqueue_create()`（`kevent.cpp:1376-1391`）：分配 slot + `eventfd()`。`bsd(B_kevent_qos)` → `kevent::kevent()`（`:1423`）→ `apply()`（`:637-767`）→ `attach_knote()` + `epoll_arm()`（`:559-564`）→ `epoll_ctl`。就绪由 `epoll_main`（`:333-370`）发现 → `activate()`（`:247-265`）→ 对该 kqueue 的 `eventfd` 做 `futex`/写唤醒，并把 `kevent_qos` 的 data 区排好。EVFILT_PROC 的更新来自 `proc_main`（`:527-543`）+ `proc::event_state`。

**10. IOKit**
`mach(M_iokit_user_client_trap)`（`mach.cpp:332`）→ `iokit::user_client_trap()`（`iokit.cpp:1933-1942`）→ 只对 `IOSurfaceRoot` 转发到 `iosurface::trap()`（`iosurface.cpp:481`），其余 `kIOReturnUnsupported`。真正的属性/方法走 MIG：`iokit::serve()`（`iokit.cpp:1944-2676`）处理 `io_object_get_class`(2800)、`io_service_match_property_table`(2844/2882)、`io_connect_method` 等。registry 来自 `System/Library/Caches/idroid/registry.bin`（`:634-643`），树是运行时合成的（`add_virtual_services`/`add_network_stack`/`add_smc`/`add_haptics`，`:476-620`）。

**11. IOSurface**
`iosurface::trap()`（`iosurface.cpp:481`）→ create/lookup → `attach()`（`:190-226`）：`open(.ikernel-shm/iosurface-<id>)` + `ftruncate` + `vm::allocate(kHeapRangeLo)` + `mmap(MAP_SHARED|MAP_FIXED)`；若走 GPU 的 surface RAM 则用 `gpu::surface_ram()` 拿到的 fd（`:199`）。释放走 `drop_global()`（`:239-274`），`fallocate(PUNCH_HOLE)` 归还物理页（`:270`）。应答是 0x88 + 0x98×planes 的自定义布局（`:278-299`）。

**12. loader / commpage / codesign**
`proc::exec_image()`（`proc.cpp:254-329`）→ `loader::reset_and_map_shared_cache()`（`loader.cpp:644`）→ `commpage::install()`（`kernel/commpage.cpp:86`）→ `loader::map_executable()`（`loader.cpp:801`）→ `map_macho()`（`:692-799`）→ `build_stack()`（`:804-866`）→ `loader::map_dylinker()`（`:802`）→ `idroid_enter_guest_regs(pc = dyld entry)`（`proc.cpp:325-328`）。共享缓存映射时顺带做 `patch_shared_cache_fast_svc()`（`:455-535`）、dynamic region 伪造（`:163-188`）、音频库时钟常量替换（`set_counter_rate`，`:285-332`）。`codesign::csops()`（`kernel/codesign.cpp:189-240`）不是验证，而是**伪造一个“hardened 平台二进制”的回答**（`:196-202`）。

**13. hostlink / display / audio**
第一次有进程以 event-service 客户端打开某个 `IOHIDEventService` 时（`iokit.cpp:2335-2347`）：注册 `hostlink::set_input_sink(input_from_host)` 并 `hostlink::start()`（`:2345-2346`）；若该服务是 consumer page，还会为该进程起一个 `deliver_buttons` 线程（`:2338-2344`）。framebuffer 一侧更早：`hostlink::set_scanout(front_lock, front_unlock)`（`:1092`）。`listen_main`（`hostlink.cpp:328-359`）在 `127.0.0.1:27042` 上收连接（`IDROID_PANEL_BIND` 可改，`:315-326`），每连接一线程；帧从 `scan()`（`:171-241`）读 guest framebuffer 后按 `IDFB` 发出，触摸/按键/传感器进来后经 `input_from_host()` 注入 IOKit HID 队列。音频是第二端口 + `/dev/idroid-audio`（`hostlink.h:119`，`hostlink.cpp:537-566`）。

**14. GPU transport**
`main()` 里 `gpu::use_host(socket)`（`main.cpp:183`）→ 记录 host socket（`gpu.cpp:444-471`）。之后 `iokit::serve()` 的 GPU 相关 selector → `gpu::method()`（`gpu.cpp:554-678`）→ `take_connection()`（`:249-287`，每调用一条 `SOCK_SEQPACKET` 连接）→ `exchange()`（`:201-246`）→ `sendmsg/recvmsg` + `SCM_RIGHTS` 传 fd。surface 内存是 host 给的 region fd，`mmap` 到 `g_window` 里的固定偏移（`:373-374`、`:416-417`）。

**15. ISA 兼容**
`SIGILL` 且 `si_code == ILL_ILLOPC` → `isa_compat::emulate()`（`signals.cpp:629-631` → `isa_compat.cpp:231-259`）：先处理 `CNTVCT/CNTFRQ/CNTPCT`（宿主要求 EL0 访问，Android 常不开放），再按 `getauxval` 缺失的能力位分派 `FJCVTZS`/`PACGA`/`LDAPR`/`PAC*`。操作数读取用 `process_vm_readv` 以免在 handler 里二次 fault（`:158`、`:185`）。

**16. battery**
`battery::init()`（`main.cpp:170`，**在第一个 fork 之前**）→ `hostlink::serve_battery()`（`main.cpp:172`，`hostlink.cpp:785-855`）→ 客户端写入 40 字节报告 → `battery::report()`（`battery.cpp:97`）→ 共享 arena 的 generation++ → `watch_main`（`:59-78`）调 `ipc::io_interest_notify()` 给注册过的 IOKit 客户端。首读最多等 2 秒（`:86-95`）。

**17. path**
所有 fs 入口都过 `path::resolve()`（`kernel/path.cpp:81-148`）：逐段拼 guest 路径、`..`/`.` 要求前项是目录（`ENOTDIR`）、最多 32 层符号链接（`ELOOP`）、`/dev/*` 直接透传给宿主（`:141-144`），其余加 `g_root` 前缀（`:39-45`）。

**18. log**
`log_init()`（`log.cpp:43-60`）把 stderr 复制成 `kLogFd`（`dup3`），若 stderr 是普通文件则用 `O_APPEND` 重新打开，避免 guest 的 `seek`/`O_TRUNC` 破坏内核输出（`bsd.cpp:214-218` 专门拦 `O_TRUNC`）。`fatal()` = 打日志 + `_exit(134)`（`log.cpp:86-93`）。

---

## 依赖清单

> 「原平台依赖」列给出证据位置；「实际功能」来自上面的调用链，不是文件名推断；「难度」为移植到原生 Win32 的工程量（极高 > 高 > 中高 > 中 > 低）；「状态」= 当前仓库在该平台上的实现状态。

| 模块 | 原平台依赖（证据） | 实际功能（调用点证据） | Windows 移植方式 | 难度 | 状态 |
| --- | --- | --- | --- | --- | --- |
| 入口 / trap / seccomp | `seccomp(SECCOMP_SET_MODE_FILTER, TSYNC)` + `SECCOMP_RET_TRAP`（`kernel/signals.cpp:697-711`）；`SIGSYS`（`:622-628`）；`prctl(PR_SET_NO_NEW_PRIVS)`（`:707`）；arm64 `ucontext_t` 偏移 `static_assert`（`kernel/signals.h:45-49`）；`msr tpidr_el0` 与 `x18` 交换（`kernel/entry.S:37`、`:128-130`） | guest 线程进入/退出（`entry.S:34-69`）；保存 31 GPR + `q0..q31` + `nzcv`（`entry.S:82-121`）；按 `x16` 分派 BSD/Mach/平台调用（`kernel/trap.cpp:53-122`）；写回 `x0/x1` 并用 `pstate` bit 29 表示 carry（`trap.cpp:113-121`） | 无 seccomp/SIGSYS；须把**全部** `svc #0x80` 站点改写为对用户态 dispatcher 的调用（现有实现只覆盖 `libsystem_kernel.dylib` 与 `dyld`，`kernel/loader.cpp:469-470`），残余站点靠 VEH(非法指令) 或硬件断点兜底；`ucontext`→`CONTEXT` | 极高 | 未移植 |
| 信号 | `sigaction(SA_SIGINFO\|SA_ONSTACK\|SA_NODEFER)`（`kernel/signals.cpp:683-695`）；`sigaltstack` 256 KiB 对齐块（`:307-310`）；内部信号 `SIGPWR=30`、`SIGRT=63`（`kernel/signals.h:64`、`:72`）；`tgkill`（`signals.cpp:89`、`:187`） | 缺指令模拟入口、CoW 写保护恢复、guest CAS 故障隔离、线程 suspend/get_state、`kill -30` 栈回溯（`signals.cpp:575-643`）；`park()` 用 futex 让线程站住（`:138-151`） | VEH（`ACCESS_VIOLATION`/`ILLEGAL_INSTRUCTION`/`SINGLE_STEP`）+ `SetThreadContext`；suspend 需自建协议（`SuspendThread` 不能保证不中断在持锁区，代码用 `call_state` 刻意规避，`:156-165`） | 高 | 未移植 |
| proc / fork | `fork(2)`（`kernel/proc.cpp:53`）；`waitpid`/`waitid(WNOWAIT)`（`:799`、`:366`）；`prctl(PR_SET_NAME)`（`:272`）；`/proc/<pid>/stat` 轮询（`:863`）；`access`/`dup2`/`setsid`（`:395`、`:596`、`:614`） | `posix_spawn`（persona/sandbox/file actions/port actions，`:391-617`）、`execve`（`:682-703`）、`fork`（`:622-679`）、`wait4`（`:786-823`）、`kill`（`:826-877`）、孤儿回收（`:350-387`）；512 项进程表在共享 arena（`:47`、`:83-89`） | 无 `fork`：`CreateProcess` + 显式 handoff（共享缓存重映射、fd 表重建、`ThreadHost` 重建）；`wait4`→`WaitForSingleObject`+退出码缓存；`kill`→`TerminateProcess`（guest 信号本就没实现，`kernel/bsd.cpp:1455-1460`） | 极高 | 未移植 |
| 线程 | `pthread_create`（`kernel/threads.cpp:254`、`:392`）；`pthread_exit`（`:438`）；`gettid`（`:300`、`:432`）；`pause()`（`:435`）；futex（`:235`、`:289`） | `bsdthread_create/terminate`（`:397-439`）；workqueue worker 池与准入（`:99-127`）；`workq_kernreturn` 的 4 类返回语义（`:442-472`）；worker 栈在 guest 地址空间（`:204-215`） | `CreateThread` + 显式栈；worker/workloop 调度可原样复用；`gettid()==getpid()` 的主线程 park（`:432-436`）需换成等价写法 | 中 | 未移植 |
| VM / memobj / shm | `mmap(MAP_FIXED, MAP_NORESERVE)`（`kernel/vm.cpp:291-292`、`:329`）；`MAP_FIXED_NOREPLACE`（`:146-147`）；`mprotect`（`:344`、`:358`、`:411`）；`mremap(MREMAP_FIXED)`（`:367`、`:430`）；`memfd_create`+`ftruncate`（`:398-400`、`kernel/shm.cpp:162-163`）；`madvise(MADV_REMOVE/FREE)`（`shm.cpp:218`、`:230`，`kernel/bsd.cpp:1368`、`:1383`）；`/proc/<pid>/maps`（`kernel/memobj.cpp:187`、`:325`） | 4–96 GiB 客户机地址预留（`vm.cpp:145-153`）、16 KiB 页位图分配器（`:210-284`）、memory entry 用 `mem-<id>` 文件跨进程重开（`memobj.cpp:145-164`）、CoW 快照（`:566-616`）、`make_shareable`/`share_at` 二次映射（`vm.cpp:395-432`） | `VirtualAlloc2(MEM_RESERVE_PLACEHOLDER)`+`MapViewOfFile3(MEM_REPLACE_PLACEHOLDER)` 替代 `mmap(MAP_FIXED)`；`CreateFileMapping` 替代 `memfd`；映射扫描→`VirtualQueryEx`+`GetMappedFileName`；改代码→`VirtualProtect`+`FlushInstructionCache` | 高 | 未移植 |
| BSD syscall 分派 | 直接把 Linux ABI 当后端：`open/stat/ioctl(0x5413,0x541B,FICLONE)`（`kernel/bsd.cpp:1219`、`:1235`、`kernel/bsd_fs.cpp:220`）、`fcntl`、`mincore`/`madvise`/`msync`（`bsd.cpp:1343`、`:1368`、`:1389`）、`getrandom`（`:1405`）、`getrlimit/setrlimit`（`:1446`）、`process_vm_readv/writev`（`:510`、`:1324`） | 219 个 `case B_*`（`bsd.cpp` 107 + `bsd_fs.cpp` 55 + `bsd_net.cpp` 13 + `bsd_misc.cpp` 44）；errno/carry 双约定；`*_nocancel` 别名；未实现项 `ILOG(kMissing)`+`ENOSYS`（`bsd.cpp:1689-1696`） | 逐 case 换 Win32/NT API；语义层（结构体布局、errno 映射、`darwin.h`）可复用 | 高 | 未移植 |
| BSD fd / fs | `getdents64` 自解析（`kernel/bsd_fd.cpp:33`）；`renameat2(RENAME_NOREPLACE)`（`kernel/bsd_fs.cpp:788`、`:1101`）；`copy_file_range`（`:227`）；`ioctl(FICLONE)`（`:220`）；**`/proc/self/fd/N` 当路径句柄**（`:107`、`:526`、`:1019`，`kernel/bsd.cpp:75`、`:116`、`:1122`）；xattr（`bsd.cpp:1546`）；`statfs`（`bsd_fs.cpp:80`） | `getdirentries64`（`bsd_fd.cpp:21-71`）、`getattrlist/setattrlist`（`bsd_fs.cpp:276`、`:524`）、`clonefile` 树拷贝（`:185-264`）、mount 表（`:60-64`）、`/dev` 直通（`kernel/path.cpp:141-144`） | `NtQueryDirectoryFile`、`GetFileInformationByHandleEx`、`FILE_ID_INFO`、`SetFileInformationByHandle`；`/proc/self/fd/N`→`GetFinalPathNameByHandle`（并需自建“句柄路径”语义） | 高 | 未移植 |
| BSD net | `socket/socketpair/connect/bind/getsockopt(SO_DOMAIN,SO_TYPE,SO_PEERCRED)`（`kernel/bsd_net.cpp:71`、`:392`、`:855`）；`eventfd` 充当 `PF_SYSTEM` 惰性 fd（`:385`、`kernel/bsd.cpp:953`）；**Android 专有 `/dev/socket/dnsproxyd`**（`bsd_net.cpp:818`） | Darwin Internet socket 语义、`connectx`/NECP 空实现（`bsd_net.cpp:864-899`）、监听 socket 仅回环（`docs/architecture.md:183-185`）、DNS 优先走 Android 解析器并回退 `/etc/resolv.conf`（`bsd_net.cpp:798-846`） | Winsock2 + `AF_UNIX`（Win10+）；`dnsproxyd`→`DnsQuery`；`eventfd`→事件对象 | 中高 | 未移植 |
| BSD proc / sysctl / misc | `sysconf(_SC_NPROCESSORS_CONF)`（`kernel/bsd_sysctl.cpp:45`）；`sysinfo`（`:46`）；`process_vm_readv`（`:257`）；`pidfd_open`/`pidfd_getfd`（`kernel/bsd_misc.cpp:126-128`）；`/proc/<pid>/fd`（`:133`） | `proc_info`/`proc_info_extended_id`（`kernel/bsd_proc.cpp:56`）、`sysctl` 静态+dyn 表（`bsd_sysctl.cpp:313`、`:390`）、persona/`fileport`（`bsd_misc.cpp:145`、`:97-143`）、`kern.proc.pid` 的 `kinfo_proc`（`bsd_sysctl.cpp:270`） | `GetSystemInfo`/`GlobalMemoryStatusEx`/`NtQuerySystemInformation`；`fileport` 跨进程取 fd→`DuplicateHandle` | 中高 | 未移植 |
| Mach IPC / MIG | 共享 arena + futex（`kernel/ipc.cpp:1406-1409`）；`pthread` 后台线程（`:1466`、`:1521`）；`clock_gettime(CLOCK_MONOTONIC)`（`:1325`、`:1860`） | port/right/message/port set/`mk_timer`/`eventlink`/semaphore/voucher（`ipc.cpp:2031-2660`）；`mach_msg`/`mach_msg2`（`kernel/mach.cpp:58-112`、`:207-223`）；47 个 mach trap（`mach.cpp:116-337`）；MIG 例程 367 名（`kernel/gen/mig_names.inc`，`kernel/mig.cpp:274`） | **移植面最小**：只依赖 shm+futex+clock；协议与语义零改动 | 中 | 未移植 |
| kevent | `eventfd` 作 kqueue 的 fd（`kernel/kevent.cpp:1381`）；`epoll_create1/epoll_ctl/epoll_wait`（`:548`、`:326-330`、`:336`）；`ioctl(FIONREAD)`（`:800`）；`futex_call`（`:158-161`，`kernel/lock.h:19`） | `kqueue`/`kevent`/`kevent64`/`kevent_qos`/`kevent_id`/`kqueue_workloop_ctl`（`kevent.cpp:1376-1421`）；EVFILT_READ/WRITE/SOCK/PROC/TIMER/USER/WORKLOOP；workloop drain-lock 与 watchdog（`:414-455`）；一个 fd 只能注册一次 epoll，故自行合并事件（`:314-331`） | 事件对象 + `WaitForMultipleObjects`/IOCP；`epoll` 的“fd 唯一注册”模型要重写为“每 knote 一个等待” | 高 | 未移植 |
| IOKit | 读 `registry.bin`（`kernel/iokit.cpp:634-643`）；共享 arena（`:1913`、`:2676`）；pthread（`:1243`、`:2340`）；hostlink 回调（`:1092`、`:2345-2346`） | 设备树→IOKit 树（`:454-620`）、属性序列化（`:244-293`）、匹配/迭代器（`:816-885`）、user client 方法表（`:1944-2676`）、HID 注入（`:1382-1805`）、swap/present（`:1054-1258`） | 逻辑层可复用；只有“硬件来源”（HID、display、SMC、电池）需换接入层 | 中 | 未移植 |
| IOSurface | `open/ftruncate/mmap(MAP_SHARED, MAP_FIXED)`（`kernel/iosurface.cpp:207-217`）；`fallocate(PUNCH_HOLE)`（`:270`）；GPU surface RAM 的 fd 来自 `SCM_RIGHTS`（`:199`、`kernel/gpu.cpp:233`） | surface 表在共享 arena（`:239-274`）、每 surface 一个 `iosurface-<id>` 文件（`:288`）、`IOSurfaceRoot` 的 `IOConnectTrap`（`kernel/iokit.cpp:1939`）、create/lookup 的 0x88+0x98×n 应答（`iosurface.cpp:278-299`） | `CreateFileMapping`+`MapViewOfFile3`；跨进程传 section 用 `DuplicateHandle` | 中 | 未移植 |
| loader / commpage / codesign | `mmap(MAP_PRIVATE, MAP_FIXED)` 映射 dyld cache 与 Mach-O（`kernel/loader.cpp:111-112`、`:744-745`、`:779-780`）；`mprotect` 改代码（`:775`、`kernel/vm.cpp:358`）；`__builtin___clear_cache`（`loader.cpp:424`、`vm.cpp:372`）；`getauxval(AT_HWCAP/HWCAP2)`（`kernel/commpage.cpp:43`、`kernel/isa_compat.cpp:203`）；`sysconf`/`sysinfo`（`commpage.cpp:95`、`:98`） | 共享缓存多文件映射与 RO/RX 段跨 exec 保留（`loader.cpp:37-40`、`:644-671`）、伪造 dyld dynamic region（`:163-188`）、svc/tpidr 改写与 trampoline（`:455-535`）、Mach-O 段映射（`:692-799`）、初始栈（`:804-866`）、commpage 内容（`commpage.cpp:86-136`）、`csops` 假签名（`kernel/codesign.cpp:189-240`） | `MapViewOfFileEx`/`MapViewOfFile3`+`VirtualProtect`+`FlushInstructionCache`；`HWCAP`→`IsProcessorFeaturePresent` | 中 | 未移植 |
| hostlink / display / audio | TCP `127.0.0.1:27042`（`kernel/hostlink.cpp:328-359`、`:315-326`）；Unix socket（音量/电池/相机/触觉，`:541`、`:785`、`kernel/bsd.cpp:150`、`:190`）；`SO_PEERCRED` 校验 uid（`hostlink.cpp:402`、`bsd.cpp:159`）；`poll`（`hostlink.cpp:384`）；`CLOCK_MONOTONIC`（`:166`）；`arm_neon.h` BGRA 重排（`:184-214`） | 面板帧/触摸/按键/滚轮/传感器（协议见 `kernel/hostlink.h:8-60`）、音频 27043（`hostlink.cpp:436-566`）、音量设备（`:733`）、电池 gauge（`:379-419`） | Winsock + 命名管道/`AF_UNIX`；NEON 在 arm64 Windows 可保留（`vqtbl1q_u8` 有等价实现） | 中低 | 未移植 |
| GPU transport | `AF_UNIX SOCK_SEQPACKET` + `sendmsg/recvmsg` + `SCM_RIGHTS` 传 fd（`kernel/gpu.cpp:183-197`、`:201-246`、`:233`）；`mmap` 共享 region（`:373-374`、`:416-417`） | client 握手、每调用一条连接、surface RAM 共享、present/event，协议在 `kernel/gpu_link.h`（`gpu.cpp:249-816`） | 命名管道 + `DuplicateHandle`；`gpulink` 协议层零改动 | 中 | 未移植 |
| ISA 兼容 | `SIGILL` 分发（`kernel/signals.cpp:629-632`）；`getauxval`（`kernel/isa_compat.cpp:203`）；`process_vm_readv` 读操作数（`:158`、`:185`）；`fp_context` 解析 `mcontext.__reserved`（`:26-38`） | 软件模拟 `FJCVTZS`（`:42-81`）、`PACGA`（`:85-113`）、`LDAPR`（`:173-198`）、`PAC*/AUT*/XPACI/RETAA/BRAA/LDRAA`（`:121-168`）；`CNTVCT/CNTFRQ/CNTPCT` 重定向（`:219-244`） | VEH(非法指令) 可承载；ISA 检测换 `IsProcessorFeaturePresent`；`process_vm_readv`→`ReadProcessMemory(GetCurrentProcess())` | 中 | 未移植 |
| battery | 共享 arena + futex（`kernel/battery.cpp:30`、`:62`、`:107`）；`pthread`（`:130`）；hostlink Unix socket + `SO_PEERCRED`（`kernel/hostlink.cpp:379-419`） | 电量报告共享（`battery.cpp:97-119`）、IOKit 兴趣通知（`:59-78`、`:121-141`）、`fork` 前加锁协议（`:143-151`） | 逻辑可复用，仅换 socket/线程原语 | 低 | 未移植 |
| path | `realpath`（`kernel/path.cpp:52`、`:65`）；`lstat/readlink/stat`（`:113`、`:125`、`:75`）；guest→host 前缀拼接（`:39-45`）；`/dev` 直通（`:141-144`） | 客户机路径解析：`.`/`..` 的 `ENOTDIR` 语义、32 跳符号链接上限、`chdir`（`:71-148`）——`open`/`stat`/`exec` 的公共前置 | Windows 无 `/proc/self/fd`、无“绝对路径即客户机前缀”模型；需重写（`GetFullPathName` + 自建解析） | 中 | 未移植 |
| log | `/proc/self/fd/2` 反查路径（`kernel/log.cpp:47`）；`dup3`（`:54`、`:59`）；`O_APPEND`（`:52`） | 把 stderr 复制成 `kLogFd` 并避免 guest `seek` 破坏（`log.cpp:43-60`）；`is_log_file` 防 guest `O_TRUNC` 掉内核日志（`kernel/bsd.cpp:214-218`） | `GetFinalPathNameByHandle` + 重新 `CreateFile`；`SetHandleInformation` | 低 | 未移植 |

---

## 子系统 × 平台原语矩阵

这张表用于排期：每一列是一个必须被替代的宿主原语，`●` = 该子系统直接依赖，`○` = 间接依赖（通过 `shm`/`vm` 抽象）。它显示 **`fork` 与 `mmap(MAP_FIXED)` 是覆盖面最广的两个原语**——这也是为什么“只替换 seccomp”不足以完成移植。

| 子系统 | fork/wait | mmap(MAP_FIXED) | memfd | futex | seccomp/SIGSYS | signal+ucontext | /proc | epoll/eventfd | AF_UNIX/PEERCRED |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 入口 / trap | ○ | ○ | ○ | ○ | ● | ● | | | |
| 信号 | | ○ | | ● | ● | ● | ● | | |
| proc / fork | ● | ○ | | ● | | ○ | ● | | |
| 线程 | ● | ● | | ● | | ● | | | |
| VM / memobj / shm | ● | ● | ● | ● | | ● | ● | | |
| BSD syscall | ○ | ○ | | ● | | ○ | ● | | ○ |
| BSD fd / fs | | ○ | | | | | ● | | |
| BSD net | | | | | | | | ● | ● |
| BSD proc / sysctl | ○ | | | | | | ● | | |
| Mach IPC / MIG | ○ | ○ | ○ | ● | | | | | |
| kevent | ○ | | | ● | | | | ● | |
| IOKit | ○ | ○ | ○ | ● | | | | | ● |
| IOSurface | ○ | ● | ○ | ● | | | | | ● |
| loader / commpage | ○ | ● | | | | | | | |
| hostlink / audio | ○ | | | | | | | | ● |
| GPU transport | ○ | ● | ○ | ● | | | | | ● |
| ISA 兼容 | | ○ | | | ● | ● | | | |
| battery | ○ | | ○ | ● | | | | | ● |
| path | | | | | | | ● | | |
| log | | | | | | | ● | | |

---

## Android 专有依赖（这一层比 Linux 层薄得多）

先给结论：**kernel 目录里没有 JNI、没有 `AHardwareBuffer`、没有 `ANativeWindow`、没有 `android/log.h`、没有 `__system_property_get`、没有 `dlopen`**（对 `AHardwareBuffer|ANativeWindow|android/log|JNI|getprop|__system_property|/data/data|/data/local/tmp` 全目录 grep 无命中）。`AHardwareBuffer` 只作为**协议描述**出现在 `kernel/display_link.h:5`、`:16`（“the app passes a buffer handle over a Unix socket, as `AHardwareBuffer_sendHandleToUnixSocket` writes it”），实现在 `app/` 与 `gpu-host`。

| Android 专有面 | 证据 | 对 Windows 的影响 |
| --- | --- | --- |
| 应用沙箱：无 root、单 uid、数据目录 0700 | `docs/architecture.md:33-36`；`main.cpp:149-155`（socket 放在 root 旁边，“its directory being 0700”） | Windows 无等价“同 uid 即同信任域”的假设；`SO_PEERCRED` 的 uid 校验要改为 token/SID 校验（`bsd.cpp:159`、`hostlink.cpp:402`） |
| 外层 seccomp 策略（app 自带的 filter） | `main.cpp:65-72` 的 `host_rejects_syscall`：宿主 filter 拒绝某系统调用时打印并 `_exit(126)` | Windows 无 seccomp，这一层自然消失；但反过来说明 ikernel 需要“能装 filter 的宿主” |
| bionic 平台约定：`x18` = shadow call stack、`TPIDR_EL0` = bionic TLS | `kernel/entry.S:9-13`、`:124-130`；`signals.h:25`（`host_tpidr`） | Windows/ARM64 的 `x18` 是 TEB；语义要在新的平台约定下重新设计（见末节第 5 项） |
| `/dev/socket/dnsproxyd`（Android netd） | `bsd_net.cpp:818`（`sockaddr_un server{AF_UNIX, "/dev/socket/dnsproxyd"}`） | 换 `DnsQuery`/`getaddrinfo` |
| `/proc` 在 app 沙箱下的可见性限制（SELinux） | `memobj.cpp:145-146` 注释：别的进程的 `memfd` 无法经 `/proc` 重开，所以 entry 用文件承载 | Windows 上要彻底换掉这条设计（section 名 + `DuplicateHandle`） |
| 应用私有目录里的 socket（面板/音量/电池/相机/触觉） | `main.cpp:149-155`、`hostlink.h:53`、`bsd.cpp:148-150`、`:186-190` | 换命名管道；`SO_PEERCRED` → `GetNamedPipeClientProcessId` |
| Android 的 `HWCAP` 组合（`paca`/`pacg` 缺失的机型） | `commpage.cpp:42-73`、`isa_compat.cpp:202-213`、`KNOWN-ISSUES.md:69-70` | Windows/ARM64 的 `IsProcessorFeaturePresent` 覆盖面不同，需重测能力矩阵 |

---

## 构建系统与工具链（`CMakeLists.txt` / `scripts/build.sh`）

- **单一目标、单一 ABI**：`add_executable(ikernel ...)`（`CMakeLists.txt:13`）+ `target_link_options(ikernel PRIVATE -static)`（`:49`）；`project(idroid LANGUAGES CXX ASM)`（`:4`）；`scripts/build.sh:8-11` 固定 `-DCMAKE_TOOLCHAIN_FILE=$NDK/.../android.toolchain.cmake -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-33`。没有平台分支、没有可选后端、没有 feature 探测——**移植时必须先引入的正是这三样**。
- **`.S` 是本项目最硬的工具链约束**：`kernel/entry.S` 用 GNU 汇编语法（`.globl`、`.type`、`.size`、`.p2align`、`.section .note.GNU-stack`），并由 clang 集成汇编器在 CMake 的 `ASM` 语言下编译。`MSVC cl.exe` 无法编译这种 `.S`；Windows 侧要么用 `clang-cl`/`clang -target aarch64-pc-windows-msvc`（保留集成汇编器），要么把 `entry.S` 改成 `__attribute__((naked))` 的 C 函数或 MASM `.asm`——后者要重写 241 行的寄存器保存/恢复，风险最高。
- **编译选项的移植映射**：`-fno-exceptions -fno-rtti`（`:10`）→ clang-cl `/EHs-c-`、`/GR-`；`-fno-stack-protector`、`-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0`（`:11`）→ `/GS-`、`_FORTIFY_SOURCE=0`。注意 `-fno-stack-protector` 对 host 侧代码是安全弱化，移植时应重新评估（guest 代码不走它）。
- **没有 `-march`/`-mcpu`/LTO/PCH**：代码的 ARM64 特性全部来自 `asm volatile`（`mrs cntvct_el0` 等，见 ARM64 表）与 `<arm_neon.h>` intrinsics，编译器不会自行生成越界指令——**这对移植是有利的**：不需要重新标定 codegen 目标，只需保证 `entry.S` 与 inline asm 的目标三元组一致。
- **产物形态被外部依赖**：`build/android/ikernel` 这个静态、无动态依赖的单文件被 `scripts/run.sh`/`boot.sh`/`test-guest.sh` 与 `app/` 直接执行（`docs/development.md:31-38`）。Windows 侧若改成 `.exe` + 运行时依赖，会破坏“把二进制塞进 `files/dev/` 直接跑”的迭代方式。

---

## Linux 系统调用 / 特性清单

计数为 `kernel/*.cpp,*.h,*.S` 中该模式的匹配行数（含注释），用于判断耦合面积而非精确调用次数。

| 特性 | 计数 | 代表调用点（file:line） | 用途 |
| --- | --- | --- | --- |
| `SYS_futex` | 19 | `kernel/shm.cpp:120`、`kernel/bsd.cpp:490`、`:932`、`kernel/signals.cpp:132`、`kernel/vm.cpp:422`、`kernel/lock.h:19` | shared arena 锁、psynch/ulock 后端、线程 park、`share_at` 等待 |
| `fork` | 1 处真实调用 | `kernel/proc.cpp:53`（`fork_guest`） | 每个 guest 进程 |
| `waitpid` / `waitid` | 2 | `kernel/proc.cpp:799`、`:366` | `wait4`、孤儿回收（`WNOWAIT`） |
| `mmap` | 39 | `kernel/vm.cpp:146`、`:291`、`:329`、`kernel/loader.cpp:111`、`:744`、`kernel/iosurface.cpp:215`、`kernel/gpu.cpp:373`、`kernel/shm.cpp:164` | 客户机地址空间全部映射 |
| `MAP_FIXED` | 31 | `kernel/vm.cpp:292`、`:417`、`kernel/memobj.cpp:593`、`:1005`、`kernel/loader.cpp:168`、`:813` | 把 guest 页放到 guest 地址 |
| `mprotect` | 25 | `kernel/vm.cpp:344`、`:358`、`kernel/commpage.cpp:131-132`、`kernel/loader.cpp:775` | 保护切换、写代码、commpage 只读 |
| `mremap(MREMAP_FIXED)` | 2 | `kernel/vm.cpp:367`、`:430` | `write_code` 的原子替换、`share_at` 二次映射 |
| `munmap` | 12 | `kernel/vm.cpp:368`、`kernel/signals.cpp:258`、`kernel/loader.cpp:417` | 释放、线程栈回收 |
| `SYS_memfd_create` | 2 | `kernel/shm.cpp:162`（8 GiB arena）、`kernel/vm.cpp:398`（`make_shareable`） | 匿名共享内存 |
| `ftruncate` | 8 | `kernel/shm.cpp:163`、`kernel/memobj.cpp:269`、`kernel/iosurface.cpp:208` | arena/entry/surface 定长 |
| `madvise` | 8 | `kernel/shm.cpp:218`、`:230`（`MADV_REMOVE`）、`kernel/bsd.cpp:1368`（`MADV_DONTNEED`）、`:1383`（`MADV_FREE`） | 归还物理页、`MADV_ZERO/FREE` 语义 |
| `mincore` | 5 | `kernel/bsd.cpp:1343` | `mincore(2)`（sqlite 用） |
| `msync` | 1 | `kernel/bsd.cpp:1389` | `msync` |
| `SYS_seccomp` | 1 | `kernel/signals.cpp:709` | 安装 IP 过滤器（`TSYNC`） |
| `prctl` | 6 | `kernel/signals.cpp:317`（`PR_PAC_SET_ENABLED_KEYS=60`）、`:707`（`NO_NEW_PRIVS`）、`kernel/proc.cpp:272`（`PR_SET_NAME`） | 关 PAC 密钥、允许装 filter、改线程名 |
| `sigaltstack` | 6 | `kernel/signals.cpp:310` | 每线程 256 KiB 备选栈 |
| `SYS_tgkill` | 3 | `kernel/signals.cpp:89`、`:187`、`:537` | 探活、suspend、dump |
| `kill` / `raise` | 3 | `kernel/proc.cpp:857`、`kernel/trap.cpp:128` | guest `kill(2)`、崩溃自杀 |
| `process_vm_readv/writev` | 10 | `kernel/signals.cpp:344`、`kernel/isa_compat.cpp:158`、`:185`、`kernel/bsd.cpp:510`、`:1324`、`kernel/bsd_sysctl.cpp:257` | 在信号处理器里安全读写 guest 内存（不触发 fault） |
| `SYS_pidfd_open` / `pidfd_getfd` | 2 | `kernel/bsd_misc.cpp:126-128` | 跨进程 `fileport_makefd` |
| `SYS_getdents64` | 3 | `kernel/bsd_fd.cpp:33`、`kernel/bsd_fs.cpp:1152`、`kernel/signals.cpp:529` | 目录读取、`/proc/self/task` 遍历 |
| `SYS_renameat2` | 2 | `kernel/bsd_fs.cpp:788`、`:1101` | `renamex_np(RENAME_NOREPLACE)` |
| `SYS_copy_file_range` / `FICLONE` | 2 | `kernel/bsd_fs.cpp:227`、`:220` | `clonefile` 零拷贝 |
| `ioctl` | 9 | `kernel/bsd.cpp:1219`（`TIOCGWINSZ`）、`:1235`（`FIONREAD`）、`kernel/kevent.cpp:800`、`kernel/bsd.cpp:1244-1284`（DKIOC*） | 终端/管道/磁盘语义 |
| `fcntl` | 60 | `kernel/bsd.cpp:342-441`、`kernel/bsd_misc.cpp:100`（`F_DUPFD_CLOEXEC, 2000`） | Darwin `fcntl` 全表、高位内部 fd |
| `eventfd` | 7 | `kernel/kevent.cpp:1381`、`kernel/bsd_net.cpp:385`、`kernel/bsd.cpp:953` | kqueue 句柄、`PF_SYSTEM` 惰性 fd |
| `epoll_*` | 19 | `kernel/kevent.cpp:548`、`:326-330`、`:336` | kqueue 的 READ/WRITE/SOCK 就绪 |
| `socketpair` / `AF_UNIX` | 6 / 23 | `kernel/bsd_net.cpp:392`、`kernel/hostlink.cpp:541`、`kernel/gpu.cpp:184` | 本地 IPC、GPU/音频/触觉链路 |
| `SO_PEERCRED` | 4 | `kernel/bsd.cpp:159`、`:197`、`kernel/hostlink.cpp:402` | 校验对端 uid（相机/触觉/电池） |
| `sendmsg/recvmsg` + `SCM_RIGHTS` | 3 / 8 | `kernel/gpu.cpp:209`、`:229-233` | 传 fd（surface RAM、GPU region） |
| `pthread_create` | 8 处 | `kernel/kevent.cpp:549-551`、`kernel/ipc.cpp:1466`、`:1521`、`kernel/hostlink.cpp:351` | 内核自身的后台线程 |
| `clock_gettime` | 18 | `kernel/commpage.cpp:127`、`kernel/vm.cpp:389`、`kernel/ipc.cpp:1325` | 单调/实时时钟 |
| `nanosleep` / `usleep` | 4 | `kernel/mach.cpp:235`、`kernel/bsd.cpp:1613`、`kernel/proc.cpp:872` | 定时 trap、`__semwait_signal`、SIGKILL 后等僵尸 |
| `getrandom` | 4 | `kernel/bsd.cpp:1405`、`kernel/isa_compat.cpp:208` | `getentropy`、软件 PACGA 密钥 |
| `getauxval(AT_HWCAP/HWCAP2)` | 3 | `kernel/commpage.cpp:43`、`kernel/isa_compat.cpp:203`、`kernel/signals.cpp:317` | 能力位、PAuth 判定 |
| `sysconf` / `sysinfo` | 5 / 9 | `kernel/commpage.cpp:95`、`:98`、`kernel/bsd_sysctl.cpp:45` | CPU 数、内存大小 |
| `/proc` 路径 | 18 | `/proc/self/fd/N`（`kernel/bsd.cpp:75`、`kernel/bsd_fs.cpp:526`）、`/proc/self/task`（`kernel/signals.cpp:527`）、`/proc/<pid>/stat`（`kernel/shm.cpp:76`、`kernel/proc.cpp:863`）、`/proc/<pid>/maps`（`kernel/memobj.cpp:187`、`:325`、`kernel/mig.cpp:593`） | 句柄反查路径、线程遍历、锁属主存活、映射扫描 |
| `fallocate(PUNCH_HOLE)` | 3 | `kernel/bsd.cpp:1278`、`kernel/iosurface.cpp:270` | `DKIOCUNMAP`、surface 内存归还 |
| `xattr` | 18 | `kernel/bsd.cpp:1546`（`user.com.apple.rootless`）、`kernel/darwin.cpp:145-160` | Apple 扩展属性映射 |
| `statfs/stat/lstat/fstat` | 17 / 多 | `kernel/bsd_fs.cpp:80`、`kernel/darwin.cpp:96-130` | 文件/卷信息 |
| `sched_yield` | 5 | `kernel/bsd.cpp:524`、`kernel/mach.cpp:253`、`kernel/signals.cpp:85` | 自旋让出、`swtch` |

---

## ARM64 特性清单

| 特性 | 代码中的要求（file:line） | 用法 | QEMU TCG 能否模拟 | 备注 |
| --- | --- | --- | --- | --- |
| **LSE 原子**（`LDADD/LDCLR/SWP/CAS`） | `KNOWN-ISSUES.md:64` 明列为**硬性要求**并拒绝软件模拟；guest 代码本身含约百万条 | 全部 iOS 固件用户态代码 | 是（TCG 已实现 FEAT_LSE） | TCG 只保证单指令原子性，跨线程前进性弱于真机 |
| **LL/SC**（`LDAXR/STLXR/CLREX`） | `kernel/entry.S:220-239`（`idroid_guest_cas32`）、`kernel/shm.cpp` 的 `std::atomic` | guest CAS 故障隔离、arena 锁 | 是 | 与 LSE 混用需注意 QEMU 的 exclusive monitor 语义 |
| **PAuth**（`PACIA/AUTIA/XPACI/PACGA/LDRAA/BRAA/RETAA`） | `kernel/signals.cpp:317`（`prctl(60)` 关地址密钥，失败即 `fatal`）；`kernel/isa_compat.cpp:121-168`（软件模拟） | 让“已签名指针”当普通指针用 | 指令集：是；**`prctl(60)`：否** | 无 PAuth 的宿主走 fwprep `-nopauth` 预改写 + `isa_compat` 兜底（`docs/architecture.md:19-24`） |
| **RCpc**（`LDAPR`） | `kernel/isa_compat.cpp:173-198`、`:256-257` | 弱化版 acquire load | 是 | fwprep 在无 RCpc 的宿主把 `LDAPR` 改 `LDAR` |
| **JSCVT**（`FJCVTZS`） | `kernel/isa_compat.cpp:42-81`、`:246-247` | JS 的 double→int32 精确转换 | 是 | 软件实现含 FPCR 异常标志处理 |
| **NEON / SIMD** | `kernel/entry.S:104-121`（保存 `q0..q31`）、`kernel/hostlink.cpp:184-214`（`vqtbl1q_u8`） | guest SIMD 上下文、面板像素 BGRA 重排 | 是 | 上下文切换必须整块保存 512 B |
| **内存模型 / 顺序** | `kernel/trap.cpp:113-121`（carry 位）、`kernel/shm.cpp:93-129`（acquire/release 自旋锁） | Darwin 的 carry 错误约定、跨进程 arena 锁 | 是（TCG 的 `membarrier` 语义弱，需实测） | guest 侧假设 ARMv8 RCpc |
| **内联汇编 / 系统寄存器** | `kernel/signals.cpp:295`（`mov %0, x18`）、`:298`（`mrs tpidr_el0`）；`kernel/commpage.cpp:28`、`:34`；`kernel/shm.cpp:63`、`:68`、`:110`（`cntvct/cntfrq`、`yield`）；`kernel/isa_compat.cpp:221`、`:227` | 线程指针交换、时间基准、自旋提示 | 是 | 但 `TPIDR_EL0`/`x18` 的**平台约定**不可移植 |
| **用户态上下文切换** | `kernel/entry.S:34-69`、`:78-181`、`:186-208` | 手工保存/恢复 31 GPR + `q0..q31` + `nzcv` + `sp` | 是 | 完全在用户态完成，不依赖内核——这是它能跑在普通 app 内的关键 |
| **平台寄存器约定** | `x18` = guest thread pointer，`TPIDR_EL0` = `ThreadHost*`（`entry.S:9-13`、`signals.h:13-38`）；host 值存在 `ThreadHost`（`entry.S:128-130`） | 每线程 256 KiB 对齐块，靠 `sp` 掩码找到（`signals.cpp:323-327`） | 指令可模拟，**约定不可移植** | Android/arm64 把 `x18` 留给平台；Windows/ARM64 用它放 TEB |
| **16 KiB guest 页 vs 4 KiB host 页** | `kernel/vm.h:11`、`kernel/bsd.cpp:1330-1351` | 分配器按 16 KiB 记账，映射按 host 页 | 是 | 需实测（末节第 8 项） |

---

## seccomp 陷入机制深挖

### 安装（`kernel/signals.cpp:697-711`，原文）

```cpp
void install_seccomp() {
  // Trap every syscall whose pc is in [kGuestLo, kGuestHi): the guest's code.
  struct sock_filter f[] = {
      BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, instruction_pointer) + 4),
      BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, static_cast<uint32_t>(vm::kGuestLo >> 32), 0, 2),
      BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, static_cast<uint32_t>(vm::kGuestHi >> 32), 1, 0),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_TRAP),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog prog = {sizeof f / sizeof f[0], f};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) fatal("no_new_privs");
  // TSYNC: every thread of the process gets the filter.
  if (syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &prog) != 0)
    fatal("seccomp: %s", strerror(errno));
}
```

逐条读：

1. 第 1 条只加载 `instruction_pointer` 的**高 32 位**（`+4`，小端），因为 `BPF_LD|BPF_W` 只有 32 位，无法做 64 位比较。
2. `kGuestLo = 0x100000000`（4 GiB，`kernel/vm.h:12`）、`kGuestHi = 0x1800000000`（96 GiB，`vm.h:15`）。高 32 位分别是 `0x4` 与 `0x18`——两者低 32 位均为 0，所以“比较高 32 位”恰好等价于比区间，没有精度损失。
3. 区间内 → `SECCOMP_RET_TRAP`；区间外 → `SECCOMP_RET_ALLOW`。**因此 ikernel 自己的系统调用（代码在普通低地址映射）全部放行，只有 guest 代码里的 `svc` 被拦。**
4. `PR_SET_NO_NEW_PRIVS` 是 unprivileged 进程装 filter 的前提；`TSYNC` 让已存在的所有线程拿到同一 filter（否则 `pthread_create` 出来的线程会漏）。
5. `signals.h:45-49` 的 `static_assert` 把 arm64 `ucontext_t` 的 `uc_mcontext`@176、`regs`@8、`sp`@256、`pc`@264、`pstate`@272 固化——**这段代码的正确性依赖 Linux arm64 `mcontext_t` 的二进制布局**。

### 处理（`kernel/signals.cpp:621-643`，原文）

```cpp
  switch (sig) {
    case SIGSYS: {
      ThreadHost* th = current_thread();
      if (th) call_enter(th, uc);
      trap::dispatch(uc);
      if (th) call_leave(th, uc);
      return;
    }
    case SIGILL:
      if (si->si_code == ILL_ILLOPC && isa_compat::emulate(uc)) return;
      if (emulate_sysreg(uc)) return;
      crash_report(sig, si, uc, "illegal instruction");
      break;
```

`trap::dispatch`（`kernel/trap.cpp:53-122`）从 `uc->uc_mcontext` 取 `x16` 作调用号：负数→Mach（`:81-95`），正数→BSD（`:96-121`）；BSD 返回时写 `x[0]`、`x[1]` 并按 `r.err` 置/清 `pstate` 的 bit 29（carry）。**handler 返回后内核已让 PC 越过 `svc`，因此不需要手工 `pc += 4`**——`spikes/p0probe.c:73-79`、`:109-111` 是这个机制的独立验证：在 `SIGSYS` 里改 `u->uc_mcontext.regs[0] = 42`，被调用的 guest 代码直接返回 42。

`install_signal_handlers`（`signals.cpp:683-695`）用同一个 `idroid_signal_entry`（`kernel/entry.S:186-208`）承载 `SIGSYS/SIGSEGV/SIGBUS/SIGILL/SIGTRAP/SIGFPE`，另装 `SIGPWR(30)`（`kill -30` 栈回溯）与 `SIGRT(63)`（Mach `thread_suspend`）。`SA_ONSTACK` 是必需的：handler 要在切栈之前先从 `sp` 掩出 `ThreadHost`（`entry.S:194-199`、`signals.cpp:323-327`）。

### 它不是唯一路径（关键事实）

`kernel/loader.cpp:455-535` 的 `patch_shared_cache_fast_svc()` 在共享缓存映射后扫描 `libsystem_kernel.dylib` 与 `dyld` 的 `__TEXT`，把每条 `svc #0x80`（且下一条是 `ret/retab/retaa/b.lo/b.hs`，`loader.cpp:348-354`）改写成 `b <trampoline>`。trampoline 页（`:384-431`）保存 `x15`、把返回 PC 写进 `fast_uc.pc`（`:420`）、把 `x16` 存进 `ThreadHost`，然后 `br` 到 `idroid_fast_svc_entry`——**完全在用户态完成一次系统调用**，不经过 seccomp。独立 `/usr/lib/dyld` 在映射时同样处理（`:750-773`）。同一轮扫描还把 `mrs xN, tpidr_el0` 改成 `mov xN, xzr`（`:500-502`），因为 guest 模式下 `TPIDR_EL0` 必须存放 `ThreadHost*`。

**含义**：seccomp 是“兜底 + 缺指令点”，不是主路径。Windows 移植的最小可行方案正是把这条改写路径从 2 个镜像推广到全部镜像（`loader.cpp` 已有完整 Mach-O 遍历与 `encode_b` 距离检查），而不是去模拟 seccomp。

### qemu-user 为什么不能透明承载

1. **过滤器看到的是 qemu 的 PC，不是 guest 的 PC。** seccomp 由宿主内核在**执行 `syscall` 指令的那个线程**上判定，`seccomp_data.instruction_pointer` 是宿主线程 PC。qemu-user 下 guest 的 `svc` 在 qemu 的译码循环里被消费，随后由 qemu 自己发起宿主系统调用；过滤器比对的地址落在 qemu 的代码段，与 `[4 GiB, 96 GiB)` 无交集——要么全放行（Darwin 调用号被当作 Linux 调用号执行），要么在 qemu 恰好映射到该区间时全 trap。**没有一个取值能让“只有 guest 的 svc 被拦”成立。**
2. **guest 的 `svc` 根本到不了内核。** qemu-user 自己实现 syscall 翻译，`seccomp(2)` 不在其翻译表里（预期 `ENOSYS`，需实测），因此 `install_seccomp()` 会走到 `fatal("seccomp: ...")`（`signals.cpp:709-710`）。
3. **`SIGSYS`/`ucontext` 的主体不同。** ikernel 的前提是“信号帧里的 `mcontext` 就是 guest 的寄存器”（`signals.h:13-50`、`entry.S:186-208`、`fast_uc`）。qemu-user 下 guest 寄存器活在 qemu 的 `CPUArchState` 里，宿主 `ucontext` 是 qemu 自己的；即便 qemu 为 guest 合成信号帧，那也是“guest 装的 handler”路径，而不是“ikernel 改写宿主 `ucontext` 后继续执行”的路径。
4. **`prctl(60)` 不存在。** `signals.cpp:317-319` 在 `AT_HWCAP & HWCAP_PACA` 为真且 `prctl` 失败时直接 `fatal`；qemu-user 的 `prctl` 只实现少数选项，`PR_PAC_SET_ENABLED_KEYS` 预期 `EINVAL`，而 `-cpu max` 通常上报 `HWCAP_PACA` → 必然 fatal。
5. **支撑性系统调用会失真**：`process_vm_readv`（在 handler 里“不触发 fault 地读 guest 内存”，`signals.cpp:344`、`isa_compat.cpp:158`）、`pidfd_getfd`（`bsd_misc.cpp:126`）、`/proc/<pid>/maps` 里出现 `mem-<id>`（`memobj.cpp:187-215`）、`/proc/self/task` 的 tid 语义（`signals.cpp:527-540`）——在 qemu-user 下要么未实现，要么反映 qemu 自己的地址空间布局。
6. **“纯用户态 fast path”反而会工作，这是危险之处**：trampoline 与 `idroid_fast_svc_entry` 不依赖任何内核特性（`entry.S:78-181`），所以程序能跑一段；一旦碰到未被改写的 `svc`（corecrypto、程序自身、ISA 兜底路径），就以 Darwin 调用号当 Linux 调用号执行——行为不可预测，且无法用过滤器纠正。

补充证据：仓库自己对“外层还有 seccomp”是敏感的——`kernel/main.cpp:65-72` 专门装 `SIGSYS` 处理器，只为在**宿主** filter 拒绝某系统调用时打印一行再 `_exit(126)`；`README.md:116-117` 的 Docker 说明也要求 `--security-opt seccomp=unconfined`。

---

## 进程与内存模型深挖

### fork：进程即 Linux 进程

`kernel/proc.cpp:49-60` 是唯一的 `fork` 包装：

```cpp
pid_t fork_guest() {
  battery::before_fork();
  hostlink::battery_before_fork();
  hostlink::volume_before_fork();
  pid_t child = ::fork();
  ...
```

`posix_spawn`（`proc.cpp:391-617`）与 `fork`（`:622-679`）都是“**先在共享 arena 里把子进程的 pid / 进程表 slot / Mach task slot 建好，再 `fork`**”，子进程侧只做“重设子系统状态”：

- `ipc::become_task(slot)`（`:566`、`:666`）——换到新 task 的端口名字空间；
- `threads::reset_after_fork()`、`kevent::reset_after_fork()`、`gpu::reset_after_fork()`、`iosurface::reset_after_fork()`、`iokit::reset_after_fork()`、`trap::reset_sync_after_fork()`（`:567-572`、`:667-672`）——**因为 `fork` 只保留调用线程**，所有“别的线程可能正持锁”的进程内状态都必须重置（`kernel/shm.cpp:268-275` 的注释明确了这一点）；
- `threads_retired_reset()`（`signals.cpp:268-275`）清 live 表与 retired 锁。

`wait4`/`kill` 直接映射宿主语义：`waitpid`（`proc.cpp:799`）、`waitid(WNOWAIT)`（`:366`，让 guest 的 `wait4` 去收尸）、`kill`（`:857`）。`kill(SIGKILL)` 之后还轮询 `/proc/<pid>/stat` 等僵尸（`:861-873`），因为父进程要靠 `EVFILT_PROC` 才知道子进程死了。

**依赖 fork 的隐含契约**（Windows 上都必须显式重建）：

| 被继承的东西 | 证据 |
| --- | --- |
| 客户机地址空间（共享缓存 RO/RX 段、trampoline 页、commpage、所有 `MAP_FIXED` 映射） | `kernel/loader.cpp:37-40`（注释：RO/RX 段跨 `exec_image` 保留）、`:644-671` |
| 8 GiB 共享 arena 的同一虚拟地址 | `kernel/shm.h:4`（注释：made by the first process, inherited by `fork` at the same address）、`kernel/shm.cpp:161-171` |
| fd 表（含 `kLogFd`、`fileport` 的 `F_DUPFD_CLOEXEC, 2000` 高位 fd） | `kernel/log.cpp:54`、`kernel/bsd_misc.cpp:100` |
| 每线程 `ThreadHost` 块与 `sigaltstack` | `kernel/signals.cpp:277-321` |
| seccomp filter 与信号处理器 | `signals.cpp:685-711`（`fork` 后仍有效，无需重装） |

### 共享 arena

`kernel/shm.cpp:27`：`kArenaSize = 8ull << 30`；`:161-171` 用 `memfd_create("ikernel-shared", MFD_CLOEXEC)` + `ftruncate` + `mmap(MAP_SHARED|MAP_NORESERVE)`，`close(fd)` 后靠映射存活。分配器是 16 个 size class + 大块页运行 + bump（`:24-50`、`:173-211`），锁是**跨进程 futex 锁**：

- `Lock::lock()`（`shm.cpp:89-131`）用 `FUTEX_WAIT` 的 timeout 周期性检查“持锁者是否还活着”，靠 `/proc/<tid>/stat` 的 `Z/X` 状态判断（`:72-85`、`:122-129`）——**这是“进程被 SIGKILL 时不会把整个系统锁死”的唯一机制**。
- 所有内核对象都是 `shm::make<T>()`：进程表（`proc.cpp:220`）、端口名表/反向表/IPC（`ipc.cpp:1565-1567`）、surface 表（`iosurface.cpp:342`）、memory entry 表（`memobj.cpp:142`）、按钮/运动共享（`iokit.cpp:1913`、`:2676`）、GPU 表（`gpu.cpp:440`、`:468`）；电池报告是 `shm::alloc`+placement new（`battery.cpp:83`）。

### MAP_FIXED 与客户机地址空间

- 启动时一次性 `mmap(0x100000000, 0x1700000000, PROT_NONE, MAP_FIXED_NOREPLACE|MAP_NORESERVE)`（`kernel/vm.cpp:146-150`），失败即 `fatal`（`:148-150`）；**整个 guest 地址空间是宿主进程里一段保留的虚拟地址**，不是模拟器翻译出来的。
- 之后所有 guest 映射都在其中 `MAP_FIXED` 放页：dyld cache（`loader.cpp:111-112`）、Mach-O 段（`:744-745`、`:779-780`）、匿名页（`vm.cpp:329`）、memory entry（`memobj.cpp:1005`）、IOSurface（`iosurface.cpp:215`）、GPU 窗口（`gpu.cpp:373-374`、`:416-417`）、线程栈（`threads.cpp:208`）。
- `write_code`（`vm.cpp:353-374`）为改 guest 代码，先试 `mprotect(RWX)`；不行就“复制到新页 → `mprotect(RX)` → `mremap(MREMAP_FIXED)` 一歩换掉”（`:362-370`），因为**其他线程可能正在这些页里跑**。这是 `mremap` 不可替代的用法。
- 写时复制：`memobj::begin_cow_guard` 把页降为只读（`memobj.cpp:566-580`），guest 一写就 `SIGSEGV`，`signals.cpp:593-595` 调 `memobj::on_write_fault`（`memobj.cpp:636-651`）恢复可写并重试指令；`vm::write_held`（`vm.cpp:434-439`）处理 `make_shareable` 期间的写故障（2 秒时间窗避免误判）。

### 对 Win32 的含义（具体，不笼统）

1. **没有 `fork`**：客户机进程与共享缓存的绑定是 `fork` 免费给的。Windows 等价物是 `CreateProcess` + 全新映像，子进程必须自己做：`VirtualAlloc2` 预留 4–96 GiB、重新 `MapViewOfFile3` 全部 dyld cache 段、重建 trampoline 页、重建 fd→HANDLE 表、重建 `ThreadHost`。**`proc.cpp:567-572` 的“reset after fork”要变成“bootstrap after exec”，512 进程的 `launchd` 冷启动会因此慢一个量级。**
2. **没有按地址的同步 syscall 拦截**：Windows/ARM64 上 `svc` 是内核入口（`KiSystemService`），x8 即调用号。ikernel 的 guest 在 `svc` 前把 Darwin 调用号放在 `x16`、`x8` 往往非 0 → 若未改写就执行 `svc`，进入的是 Windows 的系统调用分发，**不是一个可被 VEH 捕获的用户态异常**。这比“没有 seccomp”更硬：**必须保证 100% 的 svc 站点被改写**，否则行为未定义。
3. **没有 `ucontext` 语义**：`CONTEXT` 有 `Pc/Sp/X0..X28/Fp/Lr`（arm64），VEH 可改，这部分**可映射**；但“改寄存器后重试同一条指令”需要 `EXCEPTION_CONTINUE_EXECUTION`，对访问违例可用，**没有 `uc_mcontext` 一致性保证**，必须实测。
4. **`/proc` 全部消失**：`memobj` 的 GC 依赖 `/proc/<pid>/maps` 里出现 `/.ikernel-shm/mem-N`（`memobj.cpp:187-215`），`shm` 的死锁恢复依赖 `/proc/<tid>/stat`（`shm.cpp:76-85`），`bsd.cpp` 的 `F_GETPATH`/`*at` 依赖 `/proc/self/fd/N`（`bsd.cpp:75`）。Windows 侧分别是 `VirtualQueryEx`+`GetMappedFileName`、`OpenThread`+`GetExitCodeThread`、`GetFinalPathNameByHandle`——**都能做，但要逐处替换而非集中抽象**。
5. **fd 是整数还是句柄**：ikernel 里 guest 的 fd **就是**宿主 fd（`bsd.cpp:240-244` 直接返回 `open()` 结果；`log.cpp:54` 用 `dup3` 固定 `kLogFd`；`bsd_misc.cpp:100` 保留 `≥2000` 区间）。Windows 的 `HANDLE` 不可当整数用，必须引入 fd 表；这会波及 `bsd_fd.cpp`、`kevent.cpp`（`eventfd` 当 kqueue 句柄）、`bsd_net.cpp`、`iosurface.cpp`、`gpu.cpp` 的每一处 fd 传递。

---

## 可在 Windows 原生复用 vs 必须运行在 Linux 内核之上

### A. 可复用（依赖只落在 `shm`/`vm`/`file`/`clock` 四个抽象上）

- **`kernel/gen/trap_names.inc`（659 项）、`kernel/gen/mig_names.inc`（367 项）**：纯查表（`kernel/trap.cpp:42-51`、`kernel/mig.cpp:40-46`）。
- **`kernel/ipc.cpp`**：端口/权利/消息/port set/`mk_timer`/`eventlink`/semaphore/voucher 的完整语义（`:2031-2660`），只用 `shm::*`、`futex_call`、`clock_gettime`。
- **`kernel/mig.cpp`**：MIG 请求解析与例程实现（`:245-274`），`host_info`/`task_info`（`:167-244`）。
- **`kernel/iokit.cpp`**：registry 反序列化/属性匹配/迭代器/user client 方法表（`:244-2676`）——只有“硬件数据从哪来”需换。
- **`kernel/kevent.cpp` 的语义层**：knote 状态机、`EVFILT_*`、workloop drain-lock 与 watchdog（`:414-455`、`:768-1072`）；**只有 `epoll`/`eventfd` 后端**（`:333-370`、`:1381`）要重写。
- **`kernel/threads.cpp` 的调度层**：worker 池、constrained/overcommit 准入、`workq_kernreturn` 语义（`:99-127`、`:442-472`）；只有 `pthread_*` 需替换。
- **`kernel/bsd*.cpp` 的 ABI 层**：结构体布局、errno/carry 映射、`darwin.h`/`darwin.cpp` 的 `stat64` 转换（`darwin.cpp:96-130`、`:236`）、`getattrlist` 位图（`bsd_fs.cpp:175-184`、`:276-476`）。
- **`kernel/codesign.cpp`**：Mach-O 签名/entitlement 解析与 `csops` 答复（`:53-118`、`:189-240`）——它**本来就**是“假签名”，与内核无关。
- **`kernel/loader.cpp` 的格式层**：dyld cache 头解析（`:92-157`）、dynamic region 伪造（`:163-188`）、Mach-O 段映射（`:692-799`）、trampoline 生成（`:384-431`）、`rewrite_tpidrro`（`:672-690`）——**除 `mmap/mprotect` 调用本身**。
- **`kernel/isa_compat.cpp` 的指令语义**：`jscvt`/`pacga`/`ldapr`/`address_pac` 的算法（`:42-198`）——只把“故障捕获”和“读内存”两处替换。
- **`kernel/hostlink.h` / `kernel/gpu_link.h` / `kernel/display_link.h`**：协议定义零改动即可复用。
- **`kernel/battery.cpp`、`kernel/identity.cpp`、`kernel/path.cpp`（解析部分）、`kernel/log.cpp`（格式化部分）、`kernel/lock.h`（`Lock` 语义）**：逻辑可复用。
- **`kernel/shm.cpp` 的分配器**（size class + 大块页运行，`:24-50`、`:173-239`）：只把 `memfd_create` 换 `CreateFileMapping`，`madvise(MADV_REMOVE)` 换 `VirtualFree(MEM_DECOMMIT)`。

### B. 必须 Linux 内核之下（无等价语义，只能改写设计）

- **`install_seccomp()` 全函数**（`signals.cpp:697-711`）与 `SIGSYS` 分支（`:622-628`）：无 seccomp、无 `SIGSYS`、无按 IP 的 syscall 拦截。**这一项直接否定“透明承载”。**
- **故障重试模型**：`vm::write_held`（`vm.cpp:434-439`）、`memobj::on_write_fault`（`memobj.cpp:636-651`）、`idroid_guest_cas32` 的故障隔离（`entry.S:220-239` + `signals.cpp:596-602`）——依赖“`SIGSEGV` 时能拿到 fault 地址、改寄存器、重试同一条指令”。
- **`fork`/`wait4`/`kill`/`tgkill`**：`proc.cpp:53`、`:366`、`:799`、`:826-877`，`signals.cpp:89`、`:187`。
- **`prctl`**：`PR_PAC_SET_ENABLED_KEYS`（`signals.cpp:317`，无它则 PAuth 机器上必 `fatal`）、`PR_SET_NAME`（`proc.cpp:272`）、`PR_SET_NO_NEW_PRIVS`（`signals.cpp:707`）。
- **`memfd_create` 的匿名共享内存**（`shm.cpp:162`、`vm.cpp:398`）：section 对象语义接近，但“`fork` 后同一地址 + `MFD_CLOEXEC` + `ftruncate` 后立即 `mmap`”这一组合要重写。
- **`mmap(MAP_FIXED)` / `mremap(MREMAP_FIXED)` 的地址语义**（31 + 2 处）：尤其 `vm.cpp:367`、`:430` 的“把已存在页原子换到指定地址”，Windows 上是 `MapViewOfFile3(MEM_REPLACE_PLACEHOLDER)`，需 `MEM_RESERVE_PLACEHOLDER` 预先切分，粒度与 16 KiB 页假设都要重验。
- **`process_vm_readv/writev`**（`signals.cpp:344`、`isa_compat.cpp:158`、`:185`、`bsd.cpp:510`、`:1324`、`bsd_sysctl.cpp:257`）：作用是“在 handler 里不触发 fault 地探/读 guest 内存”。`ReadProcessMemory(GetCurrentProcess(), …)` 近似，但**错误语义（部分读/`EFAULT` 判定）不同**。
- **`/proc` 的四处语义**：句柄→路径（`bsd.cpp:75`）、线程枚举（`signals.cpp:527`）、线程存活（`shm.cpp:76`）、映射扫描（`memobj.cpp:187`）。
- **`epoll` + `eventfd`**（`kevent.cpp:548`、`:326-336`、`:1381`）：`eventfd` 被当成“可 `poll` 的 kqueue 句柄”直接返回给 guest 当 fd 用——Windows 没有“可 `poll` 的 fd”这一概念。
- **`SO_PEERCRED` 的 uid 校验**（`bsd.cpp:159`、`:197`、`hostlink.cpp:402`）：Windows 要用命名管道 + `GetNamedPipeClientProcessId` + token 检查。
- **Android 专有**：`/dev/socket/dnsproxyd`（`bsd_net.cpp:818`）、应用沙箱假设（`docs/architecture.md:33-36`）、外层 seccomp 策略（`main.cpp:65-72`）、SELinux 对 `/proc/<other-pid>` 的限制（`memobj.cpp:145-146` 注释）。

### C. 移植分层建议（按“先证明可行性，再谈完整”）

1. **第 0 层（不改代码即可验证）**：写一个 Windows/ARM64 的探针，只测三件事——裸 `svc #0x80` 是否进 VEH、`x18`/`TPIDR_EL0` 能否长期持有自定义值、`VirtualAlloc2` 能否在 `0x100000000`–`0x1800000000` 预留。这三项任一失败，后续讨论都不成立。
2. **第 1 层（纯用户态可跑）**：把 `loader.cpp` 的 svc 改写扩到全部镜像 + `entry.S` 的 fast-svc 路径 + `ipc/mig/iokit/kevent` 语义层 + `shm` 分配器（换 section）。此层不依赖任何 Linux 特性，产出是“能跑一个 iOS 二进制”的验证原型。
3. **第 2 层（进程模型）**：用显式 handoff 的 `CreateProcess` 替代 `fork`，用 fd 表替代“宿主 fd 即 guest fd”，用 VEH 替代 `SIGSEGV` 重试。此层决定能否跑 `launchd` 生态。
4. **第 3 层（外设）**：`hostlink`/`gpu` 的 socket → 命名管道，`SO_PEERCRED` → token，`dnsproxyd` → `DnsQuery`。工作量分散但风险低。

---

## 无法确认 / 需要实测的问题

1. **`SIGSYS` 之后 PC 是否总已越过 `svc`。** 代码没有显式 `pc += 4`（`trap.cpp:108-121` 只写 `x0/x1/pstate`），依赖内核在 `SECCOMP_RET_TRAP` 时的行为；`spikes/p0probe.c:109-111` 在同一台机器上验证过，但不同内核版本/不同 Android GKI 分支是否一致未验证。**若不前进就是死循环**——移植到任何新宿主时必须第一个测。
2. **app 进程内能否装第二个 seccomp filter。** Android 应用进程本身已带 filter；`TSYNC` + 嵌套 filter 在 `android-33` 上的行为、以及 `SECCOMP_RET_TRAP` 是否被外层 `SECCOMP_RET_KILL` 抢先，需在目标设备实测（`main.cpp:65-72` 的注释表明作者遇到过“宿主 filter 拒绝系统调用”的情况）。
3. **qemu-user 的具体缺口清单。** 本文判定 `seccomp(2)` 预期 `ENOSYS`、`prctl(PR_PAC_SET_ENABLED_KEYS)` 预期 `EINVAL`、`process_vm_readv`/`pidfd_getfd` 预期不可用，但**均未在本机验证**（当前会话语境为 Windows，无法运行 aarch64 qemu-user）。用 `spikes/p0probe.c` 在 `qemu-aarch64` 下重跑即可定论。
4. **Windows/ARM64 上 `svc #0x80` 的内核行为。** 是否被当作非法指令（VEH 可捕获）、还是进入 `KiSystemService` 并按 x8 分发（不可捕获），决定“漏改写站点”的后果。需在 arm64 Windows 上用裸 `svc #0x80` 实测。
5. **Windows/ARM64 的 `x18`（TEB）与 `TPIDR_EL0` 能否被用户态改写并长期保持。** ikernel 的整个线程模型建立在“`x18` 存 guest TP、`TPIDR_EL0` 存 `ThreadHost*`”之上（`entry.S:9-13`、`signals.h:13-38`）。Windows 把 `x18` 用作 TEB，用户态改写是否会被系统调用/异常路径恢复，需实测。
6. **4–96 GiB 的固定预留能否在 Windows 上成立。** 取决于用户态 VA 上限与 `MEM_RESERVE_PLACEHOLDER` 的可用区间；需实测 `VirtualAlloc2` 在 `0x100000000`–`0x1800000000` 的成功率，以及是否与系统 DLL/栈/PEB 冲突。
7. **`prctl(60)` 在 5.10 GKI 后端口上的可用性边界。** `KNOWN-ISSUES.md:65` 说“5.10 + backport 可以”，但 `signals.cpp:317-319` 的判定是二值（成功/`fatal`），没有降级路径；哪些厂商内核真带 backport 未验证。
8. **16 KiB guest 页与 4 KiB host 页在全部 `mprotect`/`mremap`/`mincore` 组合下的正确性。** `vm.h:11` 与 `bsd.cpp:1330-1351` 有显式处理，但仓库没有针对性测试证据；逐 host 页探测（`:1341-1347`）在部分映射时会给出 `mapped=false`，与 XNU 的差异未验证。
9. **`fd` 数值 == 宿主 fd 这一假设的影响面。** `bsd.cpp:240-244`、`log.cpp:54`、`bsd_misc.cpp:100` 都依赖它；哪些 guest 程序会检查 fd 具体数值（而非只用 `fcntl`）未知，这决定 Windows 侧 fd 表能否“任意分配”。
10. **`gpu-host` / 面板链路在 Windows 上的性能是否可接受。** `hostlink` 走 TCP 回环、`gpu` 走 `SOCK_SEQPACKET`（`gpu.cpp:184`）；Windows 的命名管道/回环吞吐与延迟未测，而 `docs/architecture.md:190-202` 说明帧率直接受这条链路约束。
11. **`isa_compat` 的模拟覆盖率。** 它只处理 `LDRAA/LDRAB` 的“无 LDR 等价形式”这一种（`isa_compat.cpp:144-168`），`docs/architecture.md:20-24` 称其为 experimental；在“完全没有 PAuth 的宿主”上需要补多少未量化。
12. **共享缓存改写与代码完整性的一致性。** `loader.cpp:195-212`、`:223-284` 在内存里回写被 fwprep 改过的字；Windows 上若引入 CFG/CET 或代码完整性校验，改写 `__TEXT` 可能被拒绝，需实测。
