# iDroid for Windows

仓库：<https://github.com/2778277877778/idroid-windows>（源码快照 + Windows 启动器 + 文档 + 运行时脚本）

上游：<https://github.com/tiann/iDroid>，commit `45d4d35`（`windows-port` 分支；fwprep 的 Windows 改动已提交 `e53fcd5`）。
本仓库不包含 Apple 固件、iOS rootfs、`disk0.img`、QEMU/MSYS2 二进制或构建产物；固件由 `src/docker/fetch-firmware.py` 从 Apple CDN 下载，许可责任在使用者。

## 现状（2026-12-12）

| 目标 | 状态 | 证据 |
| --- | --- | --- |
| 完整源码审计 | 完成 | `docs/PORTING_AUDIT.md`、`docs/audit/01-04` |
| Windows 架构决策 | 完成 | `docs/WINDOWS_ARCHITECTURE.md` |
| `fwprep` Windows 原生编译/测试 | 通过 | `src/tools/fwprep` `go test ./...`；`build/fwprep.exe` |
| Windows 启动器（窗口/输入/全屏/DPI/旋转/配置/日志/固件下载） | 已编译、已测试 | `windows/iDroidWin`；`windows/tests` 16/16 |
| 面板协议客户端 | 已测试 | `tests/mock-panel/VERIFY_RESULT.txt`（32 项，真实窗口+截图+输入回环） |
| QEMU 在 Windows 上运行 | 已测试 | `runtime/qemu/vendor/.../qemu-system-aarch64.exe` 11.1.4 |
| arm64 Linux 启动 | 已测试 | `runtime/vm/alpine-probe.log` |
| iDroid Debian/arm64 用户态 | 已测试 | `runtime/vm/alpine-chroot2.log` |
| 固件下载 + `fwprep install`（含 `newfs_apfs`） | 已测试 | `runtime/vm/ios-install.log` |
| **iOS launchd 启动 + 面板链路监听** | **已测试** | `runtime/vm/ios-boot4.log`：`Early boot complete`、`panel link on 0.0.0.0:27042` |
| **iOS 启动画面（Apple logo）** | **已测试（真实帧）** | [windows-ios-boot-logo.png](docs/images/windows-ios-boot-logo.png)；`panel-first.png` 1170×2532 |
| **Windows 启动器显示该画面** | **已测试（remote 模式截图）** | [windows-launcher-ios-boot.png](docs/images/windows-launcher-ios-boot.png) |
| **SpringBoard/backboardd 进程启动** | **已测试（spawn/exec）** | `runtime/vm/ios-boot15-load.log` |
| **SpringBoard 主屏幕** | **未呈现** | 启动画面后停在 seq=3；无后续 `IDFB` 帧 |
| GPU 零拷贝 / 音频 / 传感器 / IPA 安装 | 未实现 | `docs/KNOWN_ISSUES_WINDOWS.md` |

**一句话**：Windows 启动器、固件准备和 arm64 Linux 运行层已经真实跑通；**Windows 上已经显示出 iOS 启动时的 Apple logo**，SpringBoard/backboardd 进程也已 spawn，但 SpringBoard 主屏幕尚未呈现（启动画面后停在 seq=3）。没有把“启动画面”包装成“主屏幕”。

![Windows 启动器显示真实 iOS 启动画面（Apple logo）](docs/images/windows-launcher-ios-boot.png)

## 快速开始

发布包（GitHub Releases）：
- [iDroid-Windows-0.1.0-x64.zip](https://github.com/2778277877778/idroid-windows/releases/download/v0.1.0-windows/iDroid-Windows-0.1.0-x64.zip)
- [iDroid-Windows-0.1.0-arm64.zip](https://github.com/2778277877778/idroid-windows/releases/download/v0.1.0-windows/iDroid-Windows-0.1.0-arm64.zip)

1. 运行启动器（需要 .NET 10 Desktop Runtime；发布包为 self-contained）：
   ```
   dist\iDroid-Windows-0.1.0-x64.zip  解压后 iDroidWin.exe
   ```
2. 运行层（x64 Windows，实验性）：
   ```
   powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1
   python src\docker\fetch-firmware.py --device iPhone14,7 --out runtime\vm\firmware
   powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\start-idroid.ps1
   ```
   `runtime\vm\disk0.img` 是已准备的 64 GiB ext4 根盘（Debian 12 + `/data/root`），体积大，不随 zip 分发；重建步骤见 `docs/WINDOWS_DEPLOY.md`。
3. 启动器设置 `Runtime mode = qemu`（或 `auto`），面板端口 27042；Start 后连接 `runtime\qemu\start-idroid.ps1`。

## 构建与测试

```powershell
# fwprep（Go + cgo；需要 mingw-w64 gcc）
cd src\tools\fwprep
$env:GOPROXY="https://goproxy.cn,direct"; $env:CGO_ENABLED="1"; $env:CC="gcc"
go build -o ..\..\..\build\fwprep.exe .
go test ./...

# 启动器
dotnet build windows\iDroidWin\iDroidWin.csproj -c Release

# 启动器协议/配置测试（16 项）+ 内置模拟面板 selftest
powershell -NoProfile -ExecutionPolicy Bypass -File windows\tests\run-tests.ps1

# 真实窗口 UI 验证（模拟面板、截图、SendInput 点击、F11、旋转）
powershell -NoProfile -ExecutionPolicy Bypass -File tests\mock-panel\verify.ps1
```

报告：`out/build-report.txt`、`out/test-report.txt`、`windows/tests/TEST_RESULTS.txt`、`tests/mock-panel/VERIFY_RESULT.txt`。

## 目录

| 路径 | 内容 |
| --- | --- |
| `src/` | 上游 iDroid（`windows-port` 分支，fwprep Windows 适配已提交） |
| `windows/iDroidWin/` | Windows 启动器（WinForms，面板客户端、运行时管理、固件下载） |
| `windows/tests/` | 启动器协议/配置测试（16 项） |
| `windows/package/`、`dist/` | 单文件发布与 zip、SHA-256、RELEASE.txt |
| `runtime/qemu/` | QEMU 获取/启动脚本、MSYS2 vendor、日志 |
| `runtime/wsl/` | WSL2 arm64 导入/运行脚本、OCI 提取器 |
| `runtime/vm/` | Alpine 内核/initramfs、已准备的 `disk0.img`、固件、串口日志（大文件不随包） |
| `docs/` | 审计、架构、部署、用户指南、已知问题、运行证据 |
| `tools/` | `qemu_serial.py`、`qemu_ios.py`、`panel_probe.py`、`extract-oci.py`、`make_initramfs.py` |

## 关键文档

- [移植审计](docs/PORTING_AUDIT.md)
- [Windows 架构](docs/WINDOWS_ARCHITECTURE.md)
- [运行层实测证据](docs/WINDOWS_RUNTIME_EVIDENCE.md)
- [部署指南](docs/WINDOWS_DEPLOY.md)
- [用户指南](docs/USER_GUIDE.md)
- [已知问题](docs/KNOWN_ISSUES_WINDOWS.md)
- [兼容性矩阵](docs/COMPATIBILITY.md)

## 已知边界

- x64 Windows 只能全系统模拟 arm64（QEMU TCG），速度实验性；ARM64 Windows + WSL2 才是零翻译路径（脚本已备，未实机验证）。
- 当前 SpringBoard 阻塞在启动画面之后：SpringBoard/backboardd 进程已 spawn，但没有后续 `IDFB` 帧；不是启动器或固件准备问题。
- GPU 零拷贝、音频、传感器、相机、IPA 安装未实现；首启走 CPU 渲染。
- 不包含 Apple 固件；不声称与 Apple/Google 有关联。
