# 03 · fwprep / guest / gpu 可移植性审计（commit 45d4d35）

## 0. 基线与方法

- 审计对象：`src/` 的 **commit `45d4d35`**。为不改动 `src/`，构建与测试都在临时副本上做：
  `git show HEAD:tools/fwprep/cache.go` 取回头版本，其余文件从工作区复制。
- **工作区当前已有未提交的并行改动**（`git status`）：`M tools/fwprep/cache.go`、
  `?? localfd_unix.go / localfd_windows.go / mmap_unix.go / mmap_windows.go`。
  这些文件正好在拆本报告独立测出的两个编译阻塞点，属于他人 WIP，**不在 commit 45d4d35 内**。
  本文所有结论以 HEAD 为准；WIP 只在“Windows 方案”列里作为已有进展提及，可信度需另评（见第 8 个待确认项）。
- 实测环境：Windows 11 x64、`go1.27.3 windows/amd64`、`CGO_ENABLED=1`、`CC=gcc`（mingw-w64）；
  Go module cache 已含 `go.mod` 全部依赖（含 `blacktop/lzfse-cgo@v1.3.0`），无需联网即可构建。
- 三种实测手段：
  1. 用 HEAD 内容执行 `go build`，确认编译阻塞点（而不是靠读代码猜）；
  2. 只把 `localfd.go` 与 `mapFile` 换成可移植实现，再跑 `go build` 与 `go test ./...`，
     确认“其余代码是否真的纯 Go”以及“哪些测试能在 Windows 上过”；
  3. 用合成 root/DeviceTree 直接跑 `fwprep data / job / registry`，确认真实运行时行为。
- 所有 `file:line` 都是 commit 45d4d35 的行号；除特别说明外路径相对 `src/`。

## 摘要

**一句话结论：`cache` / `registry` / `job` 可以在 Windows x64 上原生编译并运行；`data` 除了“造磁盘镜像”以外
全部原生可跑，但缺 `ikernel` 就拿不到 `disks/disk0s1`，所以作为“产出一个可启动 root”的一步是 **否**；
`install` 复用同一段 `prepareData`，再加上符号链接权限，因此也是 **否（部分可跑）**。**

| 子命令 | Windows x64 原生？ | 结论与证据 |
| --- | --- | --- |
| `registry` | **是** | 纯 Go + cgo LZFSE。实测对合成 DeviceTree 生成 19,116 B `registry.bin`，退出码 0。只要求有 cgo 工具链 |
| `cache` / `cache -patch-only` | **是（需 1 处替换）** | 唯一编译阻塞是 `syscall.Mmap/Munmap`（`cache.go:726,730`）；换成 `CreateFileMapping/MapViewOfFile` 后其余逻辑纯 Go。注意 `HostOptions()` 在 Windows 恒为 `{false,false}`（`cache.go:598-606`） |
| `job` | **是** | 纯 Go（plist + 文件写）。实测合成 root 退出码 0，写出 `disabled.plist`（9,061 B）与 `disabled.migrated`。手机 root 不会碰 mmap 路径（`refreshWatchCachePatches` 先判 `isWatch`，`cache.go:765-768`） |
| `data` | **否（部分）** | 除 `makeDisk` 外全部可跑：把 `localtime` 符号链接换成普通文件、并让 `disks/disk0s1` 预先存在（`data.go:236-238` 短路）后，用**不存在的** `-ikernel` 实测退出码 0。裸跑在 `data.go:48` 因符号链接权限失败；镜像不存在时 `Truncate(128<<30)` 实测 ENOSPC（`data.go:246`） |
| `install` | **否（部分）** | 组成 = AEA 解密 + APFS 解包 + `prepareCache` + `installRegistry` + `prepareData`（`install.go:119-166`）。前四项可移植；`prepareData` 需要 `ikernel`，解包需要符号链接权限，磁盘镜像需要稀疏文件 |
| `ls` / `extract` / `decrypt` | **是（`extract` 受符号链接限制）** | `ls`/`decrypt` 纯 Go（`image.go:115-149`、`393-411`）；`extract` 写文件、硬链接、符号链接（`image.go:291-310`、`343`） |
| `camera` | **是** | 纯 Go：`encoding/json` + plist + 文件写（`camera.go:24-80`），另需 `registry.bin` 已存在（`camera.go:79`） |

三条最关键的发现：

1. **`newfs_apfs` 不是 fwprep 自己执行的**，而是 fwprep **exec `ikernel`**，把 `/sbin/newfs_apfs` 当 guest 程序交给它跑
   （`data.go:258-259`）。所以 Windows 上 `data` 的失败点不是 APFS 解析，而是“手上没有能在本机跑的 `ikernel`”。
   `ikernel` 是 arm64 + `seccomp` + PAuth 关钥的 Linux/Android 程序（`docs/architecture.md:10-24`），
   Windows x64 不能原生执行——这是本审计**无法用 fwprep 侧改动绕过的上游约束**。
2. **HEAD 在 Windows 上根本编译不过**，且只有 2 个文件、两类符号：`cache.go` 的 `syscall.Mmap` 族与
   `localfd.go` 的 `SCM_RIGHTS` 族。把这两处隔离后，`go build` 与 `go test` 全部可跑（见“测试可运行性”），
   说明**逻辑层是可移植的，阻塞完全集中在平台原语上**。
3. **Windows 的语义差异比 API 差异更麻烦**：`os.Symlink` 需要特权（实测非特权一律
   `ERROR_PRIVILEGE_NOT_HELD`，连“目标存在的相对链接”也失败）、`chmod 0555` 不阻止写入、
   `Truncate(128 GiB)` 在剩余空间不足的卷上直接失败、名字里的 `:` 会静默变成 ADS（数据错位而不是报错）。

## fwprep 依赖清单表

| 功能 | 平台依赖 | 证据(file:line) | Windows 方案 | 难度 |
| --- | --- | --- | --- | --- |
| CLI 分派 | 无 | `main.go:29-61` | 直接可用 | 无 |
| AEA 元数据 / FCS key | 纯 Go（`net/http`、`crypto/hpke`、`crypto/x509`） | `aea/aea.go:8-24`、`59-110`、`171-183` | 可用；只受“能否连 Apple key server”影响，代理走 `ProxyFromEnvironment`（`aea/aea.go:74`） | 低（网络） |
| AEA 随机读（并发解密 + LRU） | 纯 Go（`sync`、`golang-lru`） | `aea/reader.go:46-77`、`80-132` | 可用；缓存预算 `(workers*8+32)<<20`（`image.go:62`），32 核机器约 288 MB | 无 |
| APFS 读取 | 纯 Go：`blacktop/go-apfs v1.0.34`（无 cgo、无 build tag、无 syscall） | `image.go:16-17`、`71-77`；`go.mod:6` | 可用 | 无 |
| 解包权限位 | POSIX `chmod` 语义 | `image.go:343`、`363`、`370-373` | 除只读位外无效果（实测 `chmod 0555` 目录仍可写）。不影响文件内容，只影响 root“像不像真机” | 低 |
| **符号链接** | POSIX `symlink` | `image.go:291-299`；`data.go:46-50` | 需 Developer Mode / `SeCreateSymbolicLinkPrivilege`（实测非特权报 1314）；或改成“链接记录文件 + 读取端解析”。链接**目标字符串可原样保存**：ikernel 在 guest 命名空间自行解析（`kernel/path.cpp:125-137`） | 中 |
| 硬链接 | POSIX `link` | `image.go:353-361`（失败回落 `copyFile`） | 实测 NTFS `os.Link` 可用；不能用时会整份复制（占空间、慢） | 低 |
| 稀疏 128 GiB 磁盘镜像 | `ftruncate` + 文件系统稀疏语义 | `data.go:242-250`（注释即 `// sparse`） | 先 `DeviceIoControl(FSCTL_SET_SPARSE)`（或 `fsutil sparse setflag`）再 `Truncate`；否则实测在剩余 < 128 GiB 的卷上 `ENOSPC`，成功时文件也**未标 sparse**，按逻辑长度复制就是 128 GiB | 中 |
| mmap 共享写回（cache 就地改） | `syscall.Mmap/Munmap` | `cache.go:715-732`（`726`、`730`） | `CreateFileMapping(PAGE_READWRITE)` + `MapViewOfFile`；**不可**改成整文件读入内存（单文件 2–3 GB × `NumCPU` 会爆） | 低（WIP 已做） |
| `/proc/self/auxv`（HWCAP 探测） | Linux procfs | `cache.go:614-626`（`616`） | 读失败即返回 `true`（保守），Windows 无需改动；但 `HostOptions()` 因此恒为 `{false,false}`（`cache.go:598-606`）——给无 PAuth/RCpc 的设备准备 cache 时必须显式 `-nopauth`/`-ldar` | 低 |
| 抽象 Unix socket 传 FD（local IPSW） | `SCM_RIGHTS` / `ParseUnixRights` / `MSG_CTRUNC` | `localfd.go:14-63`（`15`、`34`、`45-46`、`56`） | Windows 无 FD 传递。改走路径；或 `install -local-ipsw` 不带 `-local-ipsw-socket` 时读 `os.Stdin`（`install.go:84-92`），Windows 上把 IPSW 重定向到 stdin 仍然可 seek | 低 |
| 外部程序 `ikernel`（跑 `newfs_apfs`） | arm64 Linux/Android 可执行 | `data.go:258-261` | Windows x64 无法执行；需 WSL/VM/QEMU，或复用已有 `disks/disk0s1`（实测短路），或在 Go 侧实现 APFS 容器格式化 | 高 |
| `cp -c`（APFS clone） | darwin 专属 | `cache.go:809` | 不适用；Windows 走 `copyFile`（`cache.go:812`） | 无 |
| 原子写（temp + rename 覆盖） | POSIX rename 覆盖语义 | `registry.go:776-795` | 实测 Go `os.Rename` 可覆盖已存在目标；目标被其他句柄打开时报 Access denied。建议失败重试或先删再改名 | 低 |
| 文件名合法性 / 大小写 | POSIX 允许任意字节 | `image.go:271-275`（只拒 `/` 与 `\x00`；`267-269` 内部用 `/` 拼名字） | Windows 拒绝 `? * " < > \|`；`a:b` 实测**静默创建 ADS**；大小写不敏感目录会静默覆盖仅大小写不同的两个名字 → 需白名单 + 大小写敏感目录（Win11 可按目录开启） | 中 |
| plist 读/写 | 纯 Go（`blacktop/go-plist`） | `install.go:191-197`；`launchd.go:398-419`；`registry.go:769-774` | 可用 | 无 |
| LZFSE（IM4P `bvx` 载荷） | cgo + C | `registry.go:16`、`175-181` | mingw-w64 实测可编译；或纯 Go LZFSE 解码器；或直接用已解压 DeviceTree（`registry.go:661-674` 接受裸 payload） | 中 |
| DeviceTree 解析 / registry 序列化 | 纯 Go | `registry.go:93-128`、`548-659` | 可用（实测 CLI 生成 `registry.bin`） | 无 |
| identity 文件 | 纯 Go | `identity.go:30-61` | 可用 | 无 |
| 路径拼接 | `filepath.Join` 自动分隔符 | `image.go:277`；`install.go:133-145` | 可用；`extract` 的“相对名”是 `/` 拼的（`image.go:267-269`），只用于报错与 `skip` 判定 | 低 |
| 长路径 | Win32 `MAX_PATH` | —（实测 216 字符路径正常；>260 未验证；Go 内部有 `fixLongPath`） | 建议 root 放浅目录，或统一 `\\?\` 前缀 | 中 |
| 信号 / `os/user` / xattr / `flock` / `Statfs` | **不存在** | 全包 grep 无命中 | 无需改动 | 无 |

补充说明：`fwprep` 只用到 `os`、`os/exec`、`path/filepath`、`regexp`、`syscall`（仅上述两处），
不碰 `/proc` 之外的系统接口；`os.Chmod` 的调用点都带 `\|0o600`（`image.go:343`）或 0755/0777
（`data.go:40-43`），不会把文件意外变成只读（Windows 上只有只读位有意义）。

## 逐文件移植判定

| 文件 | 职责 | Windows 判定 | 依据 |
| --- | --- | --- | --- |
| `main.go` | 子命令分派与 usage | **可移植** | `main.go:29-61`，只用 `fmt`/`os` |
| `install.go` | 编排 install 全流程、本地 IPSW 分支、清理 | **可移植（取决于被调的 3 步）** | `install.go:61-185`；写入 `.system-volume`/`.data-volume` 标记（`168-173`） |
| `image.go` | APFS 解包、硬链接/符号链接、权限位、AEA 打开 | **部分**：写文件可移植；符号链接与名字合法性需处理 | `image.go:181-368`（`291-299`、`301-310`、`343`、`363`、`271-275`） |
| `cache.go` | mmap 就地改写 dyld cache、指令重写、restore 文件 | **需 1 处平台化**（`mapFile`）；其余纯 Go | `cache.go:715-732`；`598-626`；`765-784` |
| `registry.go` | cgo LZFSE + DeviceTree → `registry.bin` | **可移植**（需 cgo 工具链） | `registry.go:16`、`93-128`、`175-181`、`655-659`、`776-795` |
| `registry_migrate.go` | 读回 `registry.bin` 并原地升级服务 | **可移植** | `registry_migrate.go:13-184`，纯字节解析 |
| `data.go` | Data 卷目录/plist、磁盘镜像、disable daemons | **部分**：除 `makeDisk` 全可移植；另有符号链接与稀疏文件两处 | `data.go:23-122`、`233-273`、`280-317` |
| `launchd.go` | launchd 作业缓存裁剪 + iDroid 自带 job | **可移植** | `launchd.go:364-419`、`511-585`、`587-608`，纯 plist/文件 |
| `camera.go` | 相机 profile 改写 + registry 服务注入 | **可移植** | `camera.go:24-224`，`json`/plist/文件 |
| `localipsw.go` | 从本地 IPSW（ZIP）取成员 | **可移植** | `localipsw.go:25-88`，`archive/zip` + `SectionReader` |
| `localfd.go` | 从 Unix socket 收 FD | **阻塞（编译不通过）** | `localfd.go:14-63` |
| `identity.go` | 写 `identity`（型号/面板） | **可移植** | `identity.go:30-61` |
| `util.go` | 1 s tick | **可移植** | `util.go:7` |
| `aea/*` | AEA 解密、HPKE 取钥、随机读 | **可移植** | `aea/aea.go:8-24`、`aea/reader.go:46-111` |

## 各子命令的详细可行性

- **`registry` / `registry -root DIR`**：完全可跑。`-root` 分支先读保留的 DeviceTree、
  比对版本戳（`registry.go:713-741`），必要时用内置服务表重建（`757-767`）；
  没有保留树时走 `migrateRegistry` 原地升级（`registry_migrate.go:120-164`）。
  Windows 上唯一要注意的是：`writeFileAtomic` 的 temp+rename 目标是既有文件
  （`registry.go:776-795`），别让杀毒软件持有句柄。
- **`cache` / `cache -patch-only`**：逻辑全可移植，只差 `mapFile`。三个语义风险：
  ① `HostOptions()` 在 Windows 恒为 `{false,false}`（`cache.go:598-606`），
  给无 PAuth/RCpc 的设备准备 cache 必须显式传 `-nopauth`/`-ldar`；
  ② `prepareCache` 会删除 `.atlas`/`.symbols`/`.map`（`cache.go:639-647`），Windows 上删除失败会更早暴露；
  ③ `-from` 会先复制（`cloneCache`，`786-817`），Windows 没有 clone，等于全量复制数 GB。
- **`data`**：11 个子步骤里只有 `makeDisk`（`52-54`）需要 `ikernel`；
  其余是目录（`26-39`）、`localtime` 链接（`46-50`）、persona（`58-64`）、
  `com.apple.purplebuddy`（`69-74`）、watch 的 `nanobuddy`（`79-84`）、
  `SBDontLockEver` 与 8-bit framebuffer 托管偏好（`90-108`）、
  系统 App 迁移（`109-111`）、迁移标记（`112-114`）、launchd 裁剪（`115-117`）、
  自家 job（`118-120`）、disable daemons（`121`）。
  Windows 上有三处硬点：符号链接（`48`）、稀疏 `Truncate`（`246`）、`ikernel`（`258`）。
- **`job`**：纯 Go 的两步——先 `disableDaemons`（`launchd.go:598`），再 `pruneLaunchdCache`
  （`601`，从 `.orig` 重建并写入自家 job），最后 `refreshWatchCachePatches`（`604`，仅 watch 会碰 mmap）
  与 `ensureOwnJobs`（`607`）。在 Windows 上实测通过。
- **`install`**：等价于“解 System 卷 → 解 OS cryptex → `prepareCache` → `installRegistry` →
  `prepareData`”（`install.go:119-166`），并写两个标记（`169-173`）、
  默认删掉 AEA 镜像与 `.key`（`174-182`）。
  在 Windows 上它会先在 System 卷里遇到第一个符号链接就失败（`image.go:297` 直接返回错误），
  所以“符号链接策略”必须在此之前定下来。
  另外 `-firmware` 目录里的成员来自 `FirmwareDownload.java`（Android 侧按 HTTP range 下载，`install.go:17-26`
  的常量与它绑定）；Windows 启动器要么自己实现下载，要么接受用户提供的本地 IPSW
  （`-local-ipsw`，要求 `ipswSize` 完全一致，`localipsw.go:30-32`）。
- **`ls` / `extract` / `decrypt`**：`ls` 只读；`decrypt` 把 AEA 解成明文文件（`image.go:393-411`）；
  `extract` 与 `install` 走同一 `extract()`，所以同样受符号链接/名字限制。
- **`camera`**：读 `AVCaptureSession.plist`（保留首次的 `.idroid-original`）、
  写入 `ISP.mediacapture`、改 `com.apple.camera.plist`、再改 `registry.bin`（`camera.go:42-79`、`185-224`）。
  纯 Go，Windows 可跑；注意它依赖已存在的 `registry.bin`。

## 外部命令调用清单（exact argv, 条件）

全包只有 **两处** `exec.Command`（grep 确认）：

1. **`ikernel` 跑固件的 `newfs_apfs`** —— `data.go:258-259`，`cmd.Dir = filepath.Dir(root)`（`data.go:260`），
   `CombinedOutput()`（`data.go:261`）：

   ```
   <ikernel> --root <ROOT> --scratch <PARENT>/fwprep-scratch --panel-port 0 \
             /sbin/newfs_apfs -C -v System /dev/disk0s1
   ```

   - **触发条件**：`<PARENT>/disks/disk0s1` 不存在、或存在但大小为 0（`data.go:236-238`）；
     镜像已存在则**整段跳过**（这也是实测 `data` 能在 Windows 上以假 `-ikernel` 跑通的原因）。
   - 配套动作：scratch 先 `RemoveAll` 再 `MkdirAll`（`data.go:253-257`），结束后删除（`262`）；
     成果校验只读镜像 offset 32 处的 `NXSB`（`data.go:263-271`），不是就删镜像并报错（`270`）。
   - `install` 复用同一段：`install.go:163-166` 调 `prepareData(*root, *ikernel, false)`，
     而 `-ikernel` 是必填参数（`install.go:65`、`71-73`）。
   - 语义上 `newfs_apfs` 是 **guest 程序**，由 ikernel 拉起；fwprep 自身既不链接也不解析 APFS 格式化逻辑。

2. **`cp -c`（APFS clone）** —— `cache.go:809`：`exec.Command("cp", "-c", p, to)`，条件是
   `runtime.GOOS == "darwin"` 且本次是 `cache -from SRC DIR`（`cache.go:834-838`）；
   失败即回落到 `copyFile`（`cache.go:812`）。

**明确不存在**的调用：`newfs_apfs` 本体、`hdiutil`、`codesign`、`python`、`xcrun`、`fsck*`。
`hdiutil`/`codesign`/`xcrun` 只出现在 `scripts/*.sh` 与 GPU 脚本里
（例：`scripts/build-audio.sh:11-15`、`scripts/build-installer.sh:12-15`、`scripts/build-gpu.sh:105,123`），
与 fwprep 无关。

## cgo / LZFSE 与构建矩阵

- **唯一 cgo 依赖**：`registry.go:16` 引入 `github.com/blacktop/lzfse-cgo`（`go.mod:8`，v1.3.0）。
  该包把 Apple LZFSE 参考实现的 C 源（`lzfse_*.c/.h`、`lzvn_*`、`libzbitmap.c`）和头文件放在包目录内，
  用 `#cgo CFLAGS: -I${SRCDIR}` 编译；没有 `#ifdef` 平台分支，所以 Android 能编、Windows 用 mingw-w64 也能编。
- **用途只有一处**：IM4P 载荷以 `"bvx"` 开头时 `lzfse.DecodeBuffer`（`registry.go:175-181`），
  即 DeviceTree 的 IM4P 若被压缩才需要；`registry.go:661-674` 的 `readDeviceTree` 也接受裸 DeviceTree。
- **实测**：`CGO_ENABLED=1 CC=gcc go build` 成功（HEAD 内容 + 两处隔离），产物 18,039,203 B，
  `go version -m` 显示 `github.com/blacktop/lzfse-cgo v1.3.0`；在不需要额外 DLL 的情况下
  `fwprep` 能正常启动并打印 usage。其余依赖（`go-apfs`、`go-plist`、`lru`、`xz`、`x/crypto`、`x/sync`）
  均为纯 Go：`go-apfs@v1.0.34` 目录内无 `//go:build`、无 `import "C"`、无 `syscall`。
- **去掉 cgo 的选项**：① 写纯 Go LZFSE 解码（LZFSE + LZVN，约 300–400 行，只需 decode）；
  ② 预处理：把 DeviceTree 先解压成裸 payload 再喂 `registry`。
  若目标只是“能跑”，保留 cgo + mingw 是成本最低的路径。

构建矩阵（`scripts/build-fwprep.sh` 只覆盖前两行；后两行是本次实测/推断）：

| 目标 | 命令要点 | 状态 | 备注 |
| --- | --- | --- | --- |
| `android/arm64`（APK 内 `libfwprep.so`） | `CGO_ENABLED=1 GOOS=android GOARCH=arm64 CC=$NDK/.../aarch64-linux-android29-clang`（`scripts/build-fwprep.sh:17-21`） | 现状 | `HostOptions()` 认 `GOOS=android`（`cache.go:599-601`） |
| `darwin/arm64`（`build/host/fwprep`） | `CGO_ENABLED=1 go build`（`scripts/build-fwprep.sh:25-27`） | 现状 | 默认“全特性 host”，`HostOptions` 全 false |
| `linux/arm64` | 同 host | 现状（`IDROID_TARGET=local` 用它） | `/proc/self/auxv` 决定 `Ldar/NoPauth` |
| `windows/amd64` | `CGO_ENABLED=1 CC=gcc`（mingw-w64） | **HEAD 失败**；隔离 2 处后成功 | 失败符号：`syscall.Mmap/Munmap/PROT_READ/PROT_WRITE/MAP_SHARED`、`syscall.CmsgSpace/ParseSocketControlMessage/SCM_RIGHTS/ParseUnixRights/MSG_CTRUNC/Close(int)` |

## Windows 侧最小改动面（建议）

按“必须改 / 建议改 / 可选”三档列出，均为**设计建议**，不含实现：

- **必须改（否则不编译）**
  1. `cache.go` 的 `mapFile` 抽成平台文件：Unix 用 `syscall.Mmap/MAP_SHARED`，
     Windows 用 `CreateFileMapping(PAGE_READWRITE)` + `MapViewOfFile` + `UnmapViewOfFile`。
     契约必须保持“`fn(b)` 的修改落盘”，且不能退化成整文件读入内存
     （dyld cache 主文件 2–3 GB，`workers = runtime.NumCPU()`，`image.go:33`）。
  2. `localfd.go` 抽成平台文件：Windows 侧返回明确错误，并在 `usage`（`main.go:64-73`）里
     说清“Windows 请用 IPSW 路径或 stdin”。
- **必须改（否则 `data`/`install` 跑不到终点）**
  3. `data.go:46-50` 的 `localtime` 链接与 `image.go:291-299` 的固件符号链接：
     二选一——要求 Developer Mode（检测 `os.Symlink` 失败即给出可读提示），
     或改成“链接记录 + 读取端解析”。后者语义自洽：ikernel 本就在 guest 命名空间解析目标
     （`kernel/path.cpp:125-137`），并不依赖宿主是否把链接做成真链接。
  4. `data.go:242-250`：先标 sparse 再 `Truncate`，并在此之前检查卷可用空间，
     把 ENOSPC 变成“需要至少 128 GiB 可用空间”的可读错误。
  5. `data.go:258-261`：`ikernel` 的定位方式需要显式化（例如新增 `-no-disk` 或
     `-disk-image FILE`），避免“传一个路径但从没被用到”的假依赖。
- **建议改**
  6. `image.go:271-275` 的名字校验加 Windows 非法字符白名单（`<>:"|?*`、保留名 `CON/PRN/AUX/NUL/COM1…`），
     并考虑把 `:` 的情况报错而不是静默变成 ADS。
  7. `image.go:353-361`：硬链接失败回落 `copyFile` 在 Windows 上是常态风险（NTFS 跨卷会失败），
     建议记录“复制了多少份”，否则用户只会觉得“慢且占空间”。
  8. `registry.go:776-795` 的 `writeFileAtomic`：目标被占用时重试几次再报错。
- **可选**
  9. 去掉 cgo：把 `lzfse.DecodeBuffer`（`registry.go:176`）换成纯 Go 解码，或让上游直接提供裸 DeviceTree。
     好处是 Windows 构建不再需要 mingw；坏处是多一份需要测试的二进制格式实现。
  10. `HostOptions()`（`cache.go:598-606`）在非 Linux/Android 上增加“显式必填”校验，
     避免在 Windows 上悄悄用“全特性 host”的假设去准备一台老设备的 cache。

## 测试可运行性

HEAD 在 Windows 上 `go test` 得到的是**编译失败**（同上），不是测试失败。隔离两处阻塞点后实测：

| 测试 | 类型 | Windows 结果 | 说明 |
| --- | --- | --- | --- |
| `cache_test.go` | 纯 Go（合成 cache 头/映射表） | 全部通过 | `TestPlainPauth`、`TestRewriteStubs*`、`TestMalformedCacheHeader/*`、`TestApplyCodePatches` |
| `camera_test.go` | 纯 Go（临时 root） | 通过 | `TestCameraInstallAndUpgrade` |
| `data_test.go` | 纯 Go（`t.TempDir`） | 通过 | `TestStageSystemApps`、`TestMarkMigrated`；不触碰 `makeDisk` |
| `launchd_test.go` | 纯 Go + 1 个 POSIX 语义测试 | **6 通过 / 1 失败** | 失败项 `TestDisableDaemonsPreservesExistingOnFailure`（`launchd_test.go:210-247`）：`os.Geteuid()` 在 Windows 返回 -1 而非 0，故不 skip（`211`）；`chmod 0555` 不阻止写入（`229`），于是“写入必然失败”的前提不成立 |
| `registry_test.go` | 纯 Go（合成 dtree） | 全部通过 | 含 `TestRefreshRegistry`、`TestMigrateLegacyBatteryRegistry/*`、`TestFuseStateIsThePhonesAlone` |
| `localipsw_test.go` | 纯 Go（合成 ZIP） | 通过 | `TestLocalIPSW/{iPhone14,7, Watch7,1}` |
| `localfd_test.go` | **Unix socket + SCM_RIGHTS** | 不可用 | 需 `net.DialUnix`/`WriteMsgUnix`（`localfd_test.go:44`、`54`）；Windows 上应加 build tag 或跳过 |
| `aea/aea_test.go`、`aea/decrypt_test.go` | 纯 Go（mock HTTP、合成 AEA） | 全部通过 | 无固件依赖 |

- 汇总：**36 个顶层测试通过、1 个失败**（不含子测试），失败原因纯属 POSIX 权限语义。
- **没有任何测试需要固件 fixture**：解包/registry/cache 的样本都在测试内合成；
  真正需要固件的是手工命令（`install`/`ls`/`extract`/`cache`/`data`）。
- 因此 Windows 移植的最小验证路径是：`go build` → `go test ./...` → 用真实 root 跑
  `registry`、`job`、`cache -patch-only`，最后才是有固件参与的 `install`/`cache`/`data`。

## 实测记录（命令 + 结果，供复核）

1. HEAD 内容 `go build .`（windows/amd64，cgo 开）→ 失败，错误只落在两个文件：

   ```
   .\cache.go:726:20: undefined: syscall.Mmap
   .\cache.go:726:67: undefined: syscall.PROT_READ
   .\cache.go:726:85: undefined: syscall.PROT_WRITE
   .\cache.go:726:105: undefined: syscall.MAP_SHARED
   .\cache.go:730:16: undefined: syscall.Munmap
   .\localfd.go:34:54: undefined: syscall.CmsgSpace
   .\localfd.go:39:23: undefined: syscall.ParseSocketControlMessage
   .\localfd.go:45:71: undefined: syscall.SCM_RIGHTS
   .\localfd.go:46:25: undefined: syscall.ParseUnixRights
   .\localfd.go:49:20: cannot use fd (variable of type int) as syscall.Handle value ...
   .\localfd.go:56:42: undefined: syscall.MSG_CTRUNC
   ```

   即 **除这两个文件外，包内其余 14 个文件对 windows/amd64 没有编译问题**（不是逐步试出来的：
   Go 会把所有类型错误一次列出，错误集合就是这两者的闭包）。
2. 把 `localfd.go` 换成 `//go:build windows` 的不可用 stub、把 `mapFile` 换成
   “读入—回调—写回”（仅为验证编译与测试，**不是建议实现**）后：`go build` 成功，
   产物 18 MB；`go test ./...` → 36 通过 / 1 失败。
3. `fwprep registry <8 字节合成 dtree> out.bin` → 退出码 0，`out.bin` = 19,116 B。
4. `fwprep job -root <合成 root>` → 退出码 0，生成
   `private/var/db/com.apple.xpc.launchd/{disabled.plist (9,061 B), disabled.migrated}`。
5. `fwprep data -root <合成 root> -ikernel <不存在路径>`，且 `disks/disk0s1` 已存在
   → 先在 `data.go:48` 的 `os.Symlink("/usr/share/zoneinfo/UTC", …)` 处失败
   （`A required privilege is not held by the client.`，即 1314）。
   把该行临时改为写普通文件后重跑 → **退出码 0**，证明 `makeDisk` 因镜像已存在而短路、**没有执行 ikernel**。
6. 删掉 `disks/disk0s1` 再跑 → `truncate …: There is not enough space on the disk.`（`data.go:246`）。
   单独验证：卷剩余 112 GB 时 `Truncate(128 GiB)` 失败；剩余充足时成功但
   `fsutil sparse queryflag` 报 “NOT set as sparse”，`queryAllocRanges` 只分配 4 KB
   （即逻辑 128 GiB、物理近 0，但未标 sparse 的文件被复制/备份时会按 128 GiB 处理）。
7. Go 语义探针（同一台机器、普通用户、无 Developer Mode）：
   `os.Symlink` 三种情形（绝对 dangling / 相对存在 / 相对 dangling）全部 1314 失败；
   `os.Link` 成功；`chmod 0555` 目录内写文件成功；`chmod 0444` 文件后 `O_RDWR` 打开被拒（只读位有效）；
   `os.Rename` 覆盖已存在目标成功，但目标被其他句柄打开时 “Access is denied”；
   名字含 `?`、`*`、`\` 创建失败，名字含 `:` 静默成功（ADS）；216 字符路径正常。

## 产物与格式清单（Windows 启动器需要对齐的字节）

`fwprep` 的产物全部是“路径约定 + 少量自定义格式”，没有数据库、没有注册表，可移植性天然较好。
Windows 侧只要保证同样的布局与字节，`ikernel` 侧无需改动：

| 产物 | 位置 | 格式 | 证据 |
| --- | --- | --- | --- |
| IOKit registry | `<root>/System/Library/Caches/idroid/registry.bin` | `OSSerializeBinary`：4 B 魔数 `0xd3 0 0 0` + 递归 typed value（dict/array/number/symbol/string/data/bool，`sEnd` 位标记末元素） | `registry.go:548-659`、`registry_migrate.go:166-184` |
| registry 版本戳 | 同目录 `registry.version` | 文本，手机 `"6\n"`、watch `"3.1\n"`（改内容必须提版本，否则旧 root 不会重建） | `registry.go:687-700`、`713-741` |
| 保留的 DeviceTree | 同目录 `DeviceTree` | 原始 IM4P 字节 | `registry.go:704-709`、`757-762` |
| identity | 同目录 `identity` | `key=value` 行（machine/board/target_type/hostname/os_version/os_build/panel_*） | `identity.go:30-61` |
| shared cache 补丁还原表 | cache 目录 `idroid-restore`、`idroid-restore-apps` | 首行 `uuid <hex>`，随后每行 `<addr> <word>`（十六进制） | `cache.go:435-479`、`486-521` |
| launchd 作业缓存 | `<root>/System/Library/xpc/launchd.plist`（`.orig` 为固件原样） | binary plist；裁剪 + 注入 `dev.idroid.installd`/`dev.idroid.dns` | `launchd.go:364-419`、`507-585` |
| disable 列表 | `<root>/private/var/db/com.apple.xpc.launchd/disabled.plist` + `disabled.migrated` | XML plist | `data.go:280-317` |
| 磁盘镜像 | `<root>/../disks/disk0s1` | 128 GiB，offset 32 处必须是 `NXSB` | `data.go:233-273`；`kernel/bsd.cpp:85-93` |
| root 标记 | `<root>/.system-volume`、`<root>/private/var/.data-volume` | 空文件 | `install.go:168-173` |
| AEA key 缓存 | 镜像旁边 `<image>.key`（PEM，`0600`） | PEM，避免二次联网 | `image.go:90-113` |

## 资源与性能预算（Windows 侧需要提前告知用户的数字）

| 项 | 数值 | 来源 |
| --- | --- | --- |
| IPSW 下载量（三个成员） | 11,435,790,353 B ≈ 11.4 GB | `install.go:17-26` |
| System 卷（解包后） | 8,388,608,000 B ≈ 7.8 GiB | `install.go:20` |
| OS cryptex（解包后） | 2,415,919,104 B ≈ 2.25 GiB | `install.go:22` |
| 磁盘镜像逻辑大小 | 128 GiB（应 sparse；实测未标 sparse 时按逻辑长度复制） | `data.go:246` |
| AEA 解密缓存 | `(NumCPU*8+32) MiB`（单镜像） | `image.go:62` |
| 解包并发度 | `NumCPU`（每个 worker 一个 `apfs.Reader` + 1 MiB 缓冲） | `image.go:33`、`218-239`、`227` |
| shared cache 改写量级 | 每 CPU 核一个文件并发；`rewriteCode` 逐 4 B 扫描可执行段 | `cache.go:648-671`、`296-357` |

## 与 Android / 设备侧路径的对照（“已知可跑”的参照行为）

同一份 `tools/fwprep` 在设备上有三条真实使用路径，Windows 侧的行为应与它们一致：

1. **安装时**（app）：`SetupActivity`/`FirmwareInstall` 下载三个成员后调 `libfwprep.so install -firmware … -root … -ikernel …`
   （`docs/architecture.md:43-51`；`install.go:7-16` 的注释）；
   IPSW 已在手机本地时走 `-local-ipsw`/`-local-ipsw-socket`（`install.go:66-67`、`80-113`），
   由 app 把已打开的 fd 通过 socket 传进来（`localfd.go:13-14`）。
2. **每次启动前**（app）：`GuestFiles` 把 `guest/audio`、`guest/installer`、`guest/dns`（若构建）拷进 root，
   然后跑 `fwprep registry -root` 与 `fwprep job -root`（`app/.../GuestFiles.java:32-44`、`daemonJobs`、`registry`）。
3. **电脑侧开发**（`IDROID_TARGET=shell|app|local`）：`scripts/prepare-data.sh:25` 跑
   `fwprep data -root … -ikernel …`，`scripts/demo.sh` 额外生成 registry（`docs/building.md:65-78`）；
   `IDROID_TARGET=local` 时用 `build/host/fwprep`（`scripts/prepare-data.sh:15-24`）——
   这条路径最接近“Windows 原生跑 fwprep”的形态，差别只在 `ikernel` 能不能在本机执行。

这三条路径说明：**除了 `makeDisk` 需要 `ikernel`，其余每一步都只是“读固件文件、写宿主文件”**。
因此 Windows 移植的正确切口是“把 `ikernel` 这一步外部化”，而不是重写整个工具。

## guest/ 与 gpu/ 必要性矩阵

判定基准两档：**首启到 SpringBoard（CPU 绘制）** 与 **完整功能**（声音、装 App、GPU 加速）。

| 组件 | 首启必需？ | 完整功能 | 构建 / 运行平台 | 证据 |
| --- | --- | --- | --- | --- |
| `guest/audio`（`iDroidAudio.driver`） | **否** | 喇叭声音必需 | macOS + iOS SDK + `codesign`（`scripts/build-audio.sh:11-15`）；产物拷进 root 的 `/Library/Audio/Plug-Ins/HAL`（`scripts/install-audio.sh:16-19`） | 无此驱动时“iOS has no audio device and plays into nothing”（`scripts/install-audio.sh:9-10`）；驱动把混音写到 `/dev/idroid-audio` → 27043 音频链路（`docs/architecture.md:197-202`；`kernel/hostlink.h:45-52`） |
| `guest/dns`（`idroid-dns`） | **否**（文档明写 optional） | `Network.framework` 域名解析（IPv4） | 同上（`scripts/build-dns.sh:8-10`）；按需注册 launchd job | `docs/architecture.md:178-183`；job 只在 `/usr/libexec/idroid-dns` 存在时加入（`launchd.go:568-583`） |
| `guest/installer`（`idroid-installd`） | **否**（但有风险） | IPA 安装；并写 `kHomeReady` 通知“Home Screen 起来了” | 同上（`scripts/build-installer.sh:12-15`，带 entitlements） | 装 App 流程见 `guest/installer/idroid-installd.m:1-24`；`kHomeReady` 被 `HomeReady.java` 用来结束启动动画。**风险**：`fwprep` 无条件注册该 job（`launchd.go:511-520`、`561-564`），若二进制缺失且 `KeepAlive=true`，launchd 会每 10 s 重启一个立即失败的进程（启动影响未实测） |
| `guest/camera`（`provider.m`、`preview-layer.m`） | 否 | 相机 | 同上；另需 `fwprep camera`（纯 Go，`camera.go:24-80`）+ capabilities JSON | `docs/architecture.md`（app 侧 `CameraLink`、`GuestFiles.camera`） |
| `gpu/host`（`gpu-host`）+ `reims-vgpu`/`metal2vulkan` bundle | **否**（CPU 回落） | 硬件渲染 | **Android 专属**：`gpu/host/gpu-host.cpp:42-60` 用 `dirent/dlfcn/unistd/poll` 与 `sys/{mman,socket,un.h,syscall}.h`；`gpu/host/display_out.hpp:15-17` 用 `android/hardware_buffer.h`、`android/native_window.h`、`media/NdkImageReader.h`；`gpu/env.sh:14-19` 用 NDK clang + `aarch64-linux-android` cargo target | 回落：`docs/architecture.md:26-31`；`gpu/README.md:94-96`（“Where the host does not start … the app boots iOS on the CPU as before”） |
| `gpu/bundle/compat`（IOGPU stub、watch、头文件） | 否 | 同上（bundle 构建缺口） | macOS + Xcode + Metal 编译器（`gpu/README.md:103-110`） | 只解决 bundle 构建 |
| `gpu/record/`、`gpu/tests/`、`gpu/perf/` | 否 | 调试 / 基准 | Android 设备 | `gpu/README.md:35-45`、`137-193` |
| `spikes/p0probe.c` | 否 | —（能力探测） | Linux/Android（`seccomp`、`prctl`、arm64 汇编、`ucontext`；`spikes/p0probe.c:10-25`） | 是“目标 host 必须提供什么”的清单，可作 Windows/WSL 侧自查 |

**CPU 首启路径上真正必需、且 Windows 启动器必须复刻的两处配置**：

1. `codePatches`：把 QuartzCore 的 `AccelServer::renderer()` 改成软件渲染、让 `CAMetalContextCreate()`
   立刻返回 NULL（`cache.go:56-65`）。这是“没有 Metal 设备”时窗口服务器走 CPU 的前提；
   有 GPU host 时 ikernel 在 load 阶段撤回（见 `cache.go:58-61` 注释）。
2. 应用侧在无 GPU 时追加 `--guest-env CA_DISABLE_ASYNCHRONOUS=1`
   （`app/src/dev/idroid/panel/Kernel.java:88-97`，注释说明否则“从 App 回 Home”可能 abort `backboardd`）。

`ikernel` 的启动形状（Windows 启动器要对齐）：
`ikernel --root <ROOT> --battery-socket <PATH> [gpu args] [--guest-env K=V] [--panel-port N]
<ikernel.args 里追加的参数> /sbin/launchd`（`Kernel.java:65-104`）。

## panel / display 主机侧客户端

面板 / 音频 / 电池的**线协议有完整文档**：`kernel/hostlink.h:8-59`
（服务端发 `IDFB` 帧与 `IDPW` 电源、`IDSR` 传感器速率；客户端发 `IDTC` 触摸、`IDTM` 时间基准、
`IDKY` 按键、`IDCR` 滚轮、`IDSN` 传感器样本、48 B `IDDM` device-motion、`IDNP` “不要 GPU host 自己显示的画面”）。
音频在同端口 +1 上（`kernel/hostlink.h:45-52`，16 B `IDAU` 头 + 交错 PCM）；
电池是 Unix socket 上 40 B `IDBT` 记录（`kernel/hostlink.h:53-59`）。

| 客户端 | 形态 | Windows 可复用性 | 证据 |
| --- | --- | --- | --- |
| `tools/panel.py` | Python 3 标准库（`socket/struct/zlib/threading/wave`），273 行 | **可直接用**：无 POSIX 专有调用；`IDROID_PANEL_PORT` 可换端口；`shot/tap/swipe/key/crown/wake/watch/rec/save/sleep/listen` 全在 | `tools/panel.py:23-34`、`110-268`；入口在 `167`；需要 `adb forward tcp:27042`（`tools/panel.py:6`）或本机直连 |
| `docker/web-panel.py` | MJPEG + HTTP 控制面板（自带浏览器 UI），Pillow 依赖 | **最适合做 Windows 启动器前端**：`/api/status`、`/api/touch`、`/api/key`、`/api/swipe`，服务端把 RGBA 帧转 JPEG（宽上限 720） | `docker/web-panel.py:16`、`175-287`、`296-419`；同源校验 `289-322`；`--panel-port` 默认 27042（`422`） |
| `app/…/PanelLink.java`、`PanelView.java`、`DisplayLink.java` | Android Java 参考实现（触摸 → `IDTC`、按键、边缘手势、音量键映射） | 作为**行为规范**参考；输入语义在这里 | `docs/architecture.md:118-136` |
| `tools/display-relay.c` | Android 专属中继：`run-as` 起、`AF_UNIX` + `SOCK_SEQPACKET` + `SCM_RIGHTS` | **不需要也不可移植**：它存在的前提是“不同 uid 的 host 连不上 app 的抽象 socket” | `tools/display-relay.c:5-9`、`28-55`、`63-71` |
| display link（零拷贝显示） | `AHardwareBuffer` 句柄 + `SOCK_SEQPACKET`（`IDBF/IDFR/IDRL/IDSH`） | **Android 专属**；Windows 只能走面板链路（TCP 拷贝路径），并用 `IDNP` 告知服务端不要等 display link 的画面 | `kernel/display_link.h:3-44`；`gpu/host/display_out.hpp:3-30` |
| 电池链路 | Unix socket，40 B 记录 | 若 ikernel 跑在 WSL/VM 里，Windows 侧**无法**直接连 Linux 文件系统里的 Unix socket；需改 TCP/命名管道，或经 WSL 内 helper 转发 | `kernel/hostlink.h:53-59`；`docs/architecture.md:157-160` |

## 建议的分阶段路线（供决策，不是结论）

1. **先做可判定的部分**：把 `mapFile` 与 `localfd` 平台化（就是当前 WIP 在做的事），
   让 `go build`/`go test` 在 Windows 上绿；跑通 `registry`、`job`、`cache -patch-only`。
   这一阶段不依赖 `ikernel`，也不依赖固件以外的任何东西。
2. **再决定 `install`/`data` 的形态**：
   - 方案 A：接受“磁盘镜像在 Linux/Android 侧生成一次”（`data` 用现有镜像短路），
     Windows 只做“解包 + cache + registry + data（除镜像）”。代价：root 不自包含，镜像需要分发。
   - 方案 B：在 Go 侧实现 APFS 容器格式化，替掉 `newfs_apfs` 那一步。代价：要过 boot 期 fsck，
     风险与工作量都最高（`go-apfs` 目前只读）。
   - 方案 C：把 `ikernel` 放进 WSL/VM，`fwprep` 仍在 Windows 原生跑、只在造镜像时把 `ikernel` 交给 WSL 执行。
     代价：路径映射（`/mnt/c/...`）、符号链接与权限语义再次分叉。
3. **符号链接策略要早定**：是要求用户开 Developer Mode（最简单，但要求用户改系统设置），
   还是改成“链接记录 + 读取端解析”（`kernel/path.cpp:125-137` 本来就在 guest 命名空间解析目标，
   所以这条路的语义是自洽的，但需要 Windows 侧 ikernel/loader 配合）。
4. **128 GiB 镜像**：无论哪条路，Windows 上都应先 `FSCTL_SET_SPARSE` 再 `Truncate`，
   并在 `data` 里加“可用空间 < 128 GiB 就早失败并给可读报错”的检查（现在只报 ENOSPC）。

## 风险矩阵

| 风险 | 触发条件 | 影响 | 处置建议 |
| --- | --- | --- | --- |
| 没有可用 `ikernel` | Windows x64 无法执行 arm64+seccomp 二进制 | `data`/`install` 无法产出 `disks/disk0s1` → 启动期 `disk0s1` 打不开 | 见“分阶段路线”的方案 A/B/C；先确认 `kernel/bsd.cpp:85-93` 的无镜像行为是否可接受 |
| 无符号链接特权 | 用户未开 Developer Mode、非管理员 | `install`/`extract` 在第一个链接处中止；`data` 在 `data.go:48` 中止 | 启动时探测能力并给明确提示，或走“链接记录”方案 |
| 名字非法 / 大小写碰撞 | 固件含 `: ? * "`、保留名、仅大小写不同的路径 | 数据错位（ADS）或静默覆盖 → root 内容错误 | 解包前白名单校验 + 大小写敏感目录 + dry-run |
| 磁盘空间 | 卷剩余 < 128 GiB（或未标 sparse） | `Truncate` ENOSPC；或后续复制/备份膨胀到 128 GiB | 先标 sparse + 预检空间 + 明确报错 |
| 长路径 | root 路径嵌套过深 | `>260` 字符时部分 API 失败（未实测） | 浅目录或 `\\?\` 前缀 |
| cgo 工具链缺失 | 机器上没有 gcc/mingw-w64 | `registry`（含 `install`）无法构建 | CI 里显式检查 `CC`；或走纯 Go LZFSE |
| `HostOptions` 误判 | 在 Windows 上为非 PAuth/非 RCpc 设备准备 cache | guest 一跑就 trap，表现为“启动即崩” | 强制显式 `-nopauth`/`-ldar`，或在 Windows 上拒绝默认值 |
| launchd 重启风暴 | 缺 `idroid-installd` 却注册了 `KeepAlive` job | 每 10 s 一个崩溃进程，拖慢启动 | 注册前检查二进制存在，或让 `ownJobs`（`launchd.go:561-585`）对 installer 也做存在性判断（DNS 已经这么做了） |

## 无法确认的问题

1. **没有 `disks/disk0s1` 时能否启动到 SpringBoard**：kernel 只说该 devfs 节点存在但打不开
   （`kernel/bsd.cpp:85-93`）；仓库里找不到 `fsck_apfs`/`apfs_iosd` 的调用点，无法判断 boot 期 fsck
   失败是否阻断启动。这直接决定 Windows 侧“能不能跳过 128 GiB 镜像”。
2. **真实固件根的文件名风险**（大小写碰撞、`? * : "` 等字符、>260 字符路径）：手上没有固件，无法统计；
   代码只有 `image.go:271-275` 的 `/`+NUL 检查。Windows 侧建议先加白名单并 dry-run 一遍。
3. **开启 Developer Mode/特权后 `os.Symlink` 对 dangling 与“Unix 绝对目标”的行为**：本机无该特权，
   三种情形全部 1314 失败，无法测出成功路径（例如是否需要目标存在以判定目录位）。
4. **`Truncate(128 GiB)` + `FSCTL_SET_SPARSE` 在各卷类型（NTFS / ReFS / exFAT / VHDX 挂载）的表现**：
   本机只得到“未标 sparse 时剩余空间不足即 ENOSPC；成功时也只分配 4 KB”。
5. **`bvx` 分支是否真的会被走到**（决定能否彻底去掉 cgo）：取决于本固件 DeviceTree.im4p 是否 LZFSE 压缩。
6. **WIP `mmap_windows.go` 在 2–3 GB dyld cache 上的真实表现**（地址空间、脏页回写、缺 `FlushViewOfFile`
   是否可接受）：未在有固件的 Windows 机器上跑过 `cache`。
7. **`ikernel` 在 Windows 侧的可获得性**：x64 Windows 上的 WSL2 不能原生执行 arm64 二进制；
   QEMU 用户态 + `seccomp` 过滤 + PAuth 关钥三者能否同时成立，本文无法验证。
   这是整个 Windows 移植的**上游约束**，不是 fwprep 能解决的。
8. **未提交 WIP 与 HEAD 的关系**：`cache.go` 的改动（2 增 19 删）加 4 个新文件，正好消掉本文测出的
   两个阻塞点；但其正确性（尤其 `CreateFileMapping` 与 `os.File` 句柄的共享模式、
   `localfd_windows.go` 的“显式不可用”策略是否与调用方契约一致）应按团队评审流程单独验证，
   不应视为本审计的既定结论。
