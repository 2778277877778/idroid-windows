# Building iDroid for Windows

This document covers the Windows-native build of the iDroid port in this checkout:

- `src/tools/fwprep` - the Go firmware-preparation tool, built with cgo (LZFSE) against
  mingw-w64 gcc;
- `windows/iDroidWin` - the .NET 10 WinForms launcher, published as a framework-dependent
  single file for `win-x64`;
- `windows/tests` - the launcher's headless protocol/config test runner (when present);
- a portable package and zip assembled from those artifacts.

Everything is driven by three scripts under `scripts/` and writes its evidence under `out/`.
The build scripts never write to `dist/` (that directory is owned by the release process).

## 1. Prerequisites

| Requirement | Version used and verified here | Notes / install |
| --- | --- | --- |
| Windows | Windows 10 Home China 26H2, build 26300.10075, x64 | Windows 10 or Windows 11, x64. WinForms needs the Desktop runtime/targeting pack. |
| Go | `go1.27.3 windows/amd64` | Go 1.26 or newer (fwprep's `go.mod` declares `go 1.26.0`). Install from <https://go.dev/dl/> or `winget install GoLang.Go`; open a new terminal afterwards. |
| .NET SDK | SDK `10.0.403`; `Microsoft.WindowsDesktop.App 10.0.14` | .NET 10 SDK from <https://dotnet.microsoft.com/download/dotnet/10.0> or `winget install Microsoft.DotNet.SDK.10`. The SDK carries the Desktop runtime needed to run `--selftest`. The launcher targets `net10.0-windows`. |
| mingw-w64 gcc | `gcc.exe` 16.2.0 (MinGW-W64 x86_64-ucrt-posix-seh, Brecht Sanders r3), target `x86_64-w64-mingw32` | A real 64-bit mingw-w64 GCC is required for the cgo build. `winget install BrechtSanders.WinLibs.POSIX.UCRT`, or MSYS2 `pacman -S mingw-w64-ucrt-x86_64-gcc`. Put `gcc.exe` on `PATH`; MSVC `cl.exe` is not supported. |
| PowerShell | Windows PowerShell `5.1.26100.10068` (Desktop) | The scripts work with Windows PowerShell 5.1 and PowerShell 7.x. Use `-ExecutionPolicy Bypass` if the machine blocks unsigned scripts. |
| aarch64-w64-mingw32-gcc | not installed here | Optional, only for the arm64 fwprep build. Without a *real* aarch64 cross-compiler the build script skips arm64 and claims no byte of it. |
| objdump | present via mingw-w64 | Optional in `package-windows.ps1`: when found, it checks `fwprep.exe` for non-system DLL imports and records them. |

Sanity checks:

```powershell
go version
dotnet --version
dotnet --list-runtimes | Select-String Microsoft.WindowsDesktop.App
gcc --version
gcc -dumpmachine          # must print x86_64-w64-mingw32 (or x86_64-*-mingw32)
```

If `gcc -dumpmachine` prints `i686-...` (32-bit) or anything that is not an
`x86_64-...mingw32` target, the cgo link will fail or produce unusable objects; install
the 64-bit mingw-w64 toolchain instead.

## 2. Build, test and package

Run from the repository root (or anywhere: the scripts resolve the repository from their
own location). Each script sets `$ErrorActionPreference = 'Stop'`, quotes paths with spaces,
uses timeouts, and exits nonzero on failure.

```powershell
# Build fwprep.exe (windows/amd64, cgo) and the launcher; run fwprep tests and the
# launcher --selftest; write out\build-report.txt.
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-windows.ps1

# Run fwprep tests, the launcher --selftest, and windows\tests when present;
# write out\test-report.txt. Exits nonzero if anything fails.
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\test-windows.ps1

# Build (unless -SkipBuild), stage out\package\iDroidWin-<version>-win-x64\ and zip it;
# write out\package-report.txt. dist\ is never touched.
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\package-windows.ps1
```

PowerShell 7 works the same way (`pwsh -NoProfile -File scripts\build-windows.ps1`).

### 2.1 `build-windows.ps1` parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-Configuration` | `Release` | Passed to `dotnet publish` (`Debug`/`Release`). |
| `-SkipFwprep` | off | Skip the fwprep build, smoke test and Go tests. |
| `-SkipLauncher` | off | Skip the launcher publish and `--selftest`. |
| `-GoProxy` | `https://goproxy.cn,direct` | `GOPROXY` for the Go commands; override with `https://proxy.golang.org,direct` or a corporate proxy. |
| `-CgoCompiler` | `gcc` | C compiler used for cgo (`CC`); must be 64-bit mingw-w64 gcc. |

### 2.2 What the scripts run

`build-windows.ps1`:

1. Checks `go`, `dotnet` (SDK 10+, `Microsoft.WindowsDesktop.App` 10.x) and `gcc`
   (target `x86_64-*-mingw32`), printing versions and failing with install hints.
2. Builds fwprep with:
   `CGO_ENABLED=1 GOOS=windows GOARCH=amd64 CC=<gcc> GOPROXY=<proxy> go build -trimpath -buildvcs=false -o out\bin\fwprep.exe .`
   (working directory `src\tools\fwprep`), then verifies the artifact exists and runs it with
   no arguments, expecting the usage text on stderr and exit code 2.
3. Attempts an arm64 build (`GOARCH=arm64`, `CC=aarch64-w64-mingw32-gcc`) **only if** that
   compiler is found; otherwise records SKIP. A x86_64 gcc is never substituted.
4. Runs `go test ./... -count=1` in `src\tools\fwprep`.
5. Publishes the launcher with:
   `dotnet publish windows\iDroidWin\iDroidWin.csproj -c Release -r win-x64 -o out\launcher --self-contained false --nologo -v minimal -p:OutputPath=<repo>\out\msbuild\launcher\`
   The `OutputPath` redirect keeps MSBuild's intermediate output out of
   `windows\iDroidWin\bin`, where a running launcher would lock `iDroidWin.exe`.
6. Runs `out\launcher\iDroidWin.exe --selftest` through `System.Diagnostics.Process`
   (the launcher is a GUI-subsystem WinExe, so a plain shell invocation does not block),
   waits for the process and for `selftest-result.txt`, and requires exit code 0 plus a
   `PASS` line.
7. Writes `out\build-report.txt` with tool versions, every command line, working
   directories, start/finish timestamps, real exit codes, durations, captured output tails,
   artifact sizes, SHA-256 hashes and the PASS/FAIL/SKIP summary.

`test-windows.ps1`:

1. Runs `go test ./... -count=1` in `src\tools\fwprep`.
2. Runs `out\launcher\iDroidWin.exe --selftest`; if the launcher is missing it publishes it
   first (and records that setup step).
3. When `windows\tests` exists, runs its own `run-tests.ps1` harness (it is a console test
   runner, not an xUnit project, so `dotnet test` alone would only build it). If the
   directory exists without `run-tests.ps1`, it falls back to `dotnet test` for projects
   with a test SDK, or `dotnet run` for console runners.
4. Writes `out\test-report.txt`, prints per-step PASS/FAIL/SKIP and exits 1 if anything
   failed.

`package-windows.ps1`:

1. Runs `build-windows.ps1` in a child PowerShell process (unless `-SkipBuild`), so the
   packaged binaries are the ones just built and tested.
2. Requires `out\launcher\iDroidWin.exe` and `out\bin\fwprep.exe` on disk.
3. Replaces `out\package\iDroidWin-<version>-win-x64\` with:
   `iDroidWin.exe`, `fwprep.exe`, `BUILD-INFO.txt`, `docs\` (all Markdown under `docs/`,
   including `docs\audit\`), and `runtime\` if runtime scripts ever appear
   (`scripts\runtime\` or `scripts\run-runtime.ps1`, `start-runtime.ps1`,
   `idroid-run.ps1`).
4. Checks fwprep's PE imports with `objdump -p` when available and fails if a
   `libwinpthread`/`libgcc`/`libstdc++`/`libssp` DLL is required.
5. Creates `out\iDroidWin-<version>-win-x64.zip`, verifies required entries with
   `System.IO.Compression.ZipFile`, records the zip SHA-256 and writes
   `out\package-report.txt`.

### 2.3 Portability of the built binaries

- `fwprep.exe` is a cgo/Go binary that imports only `KERNEL32.dll` and UCRT
  `api-ms-win-crt-*` DLLs (checked with `objdump -p` during packaging); no
  `libwinpthread-1.dll`, `libgcc_s_seh-1.dll` or `libstdc++-6.dll` is required.
- `iDroidWin.exe` is **not** self-contained: it is a framework-dependent single file and
  needs the .NET 10 Desktop Runtime (`Microsoft.WindowsDesktop.App` 10.x) on the target
  machine. `SelfContained=false` is set in `windows/iDroidWin/iDroidWin.csproj`.

## 3. Outputs

```
out\
  bin\fwprep.exe                  fwprep, windows/amd64, cgo
  bin\arm64\fwprep.exe            only when a real aarch64-w64-mingw32-gcc was used
  launcher\iDroidWin.exe          published launcher (plus .pdb)
  launcher\selftest-*.txt         selftest start/result files
  msbuild\launcher\               redirected MSBuild intermediate output
  package\iDroidWin-0.1.0-win-x64\
  iDroidWin-0.1.0-win-x64.zip
  build-report.txt
  test-report.txt
  package-report.txt
```

Reports are overwritten on every run, so they always describe the latest run. Example
summary lines:

```text
== results ==
PASS  fwprep build (amd64): out\bin\fwprep.exe, 17.32 MiB
PASS  fwprep smoke test (usage on stderr, exit code 2)
PASS  fwprep tests: 2 package(s) ok
SKIP  fwprep arm64 build (aarch64-w64-mingw32-gcc not found)
PASS  launcher publish: out\launcher\iDroidWin.exe, 234.8 KiB
PASS  launcher selftest (exit 0, PASS)
summary: 5 passed, 0 failed, 1 skipped
RESULT: SUCCESS
```

```text
RESULT: PASS
aggregate: 3 passed, 0 failed, 0 skipped
```

```text
RESULT: SUCCESS
zip: out\iDroidWin-0.1.0-win-x64.zip (size and SHA-256 in out\package-report.txt)
zip contents verified: 4 required entry/entries present
```

Example values above come from the recorded run; `out\build-report.txt`,
`out\test-report.txt` and `out\package-report.txt` always carry the current numbers.

A `RESULT: SUCCESS`/`PASS` line is only printed after the corresponding artifact was found
on disk (`Get-ArtifactInfo` checks existence and size) and the command's real exit code was
0. A missing or zero-length artifact makes the step fail even if the build command said 0.

## 4. Recorded status

Status legend: **Built** = artifact exists on disk; **Tested** = a command was run here and
its exit code/output are in the reports; **Unverified** = not exercised in this checkout.

Recorded on 2026-12-12 on Windows 10 x64, Go 1.27.3, .NET SDK 10.0.403,
mingw-w64 gcc 16.2.0. Sizes and hashes below are recorded evidence; sources in this port
are still changing, so the authoritative current values are always in
`out\build-report.txt`, `out\test-report.txt` and `out\package-report.txt`.

| Area | Status | Evidence |
| --- | --- | --- |
| fwprep.exe, Windows x64, cgo | **Built and tested** | `out\bin\fwprep.exe` (about 18.2 MB; exact size and SHA-256 in the build report), `go test ./...` 2/2 packages ok, usage smoke test exit 2 |
| fwprep, Windows arm64 | **Unverified / not built** | `aarch64-w64-mingw32-gcc` not found; the build script recorded SKIP, produced no arm64 file and does not claim one |
| Launcher publish (`win-x64`) | **Built and tested** | `out\launcher\iDroidWin.exe` (about 235 KiB; exact size in the build report), `--selftest` exit 0 with `PASS` |
| Launcher headless protocol/config tests | **Tested** | `windows/tests\run-tests.ps1`: 16/16 tests passed; `out\test-report.txt` |
| Portable package + zip | **Built and verified** | `out\package\iDroidWin-0.1.0-win-x64\` (15 files), `out\iDroidWin-0.1.0-win-x64.zip` (15 entries; exact size and SHA-256 in the package report), no mingw runtime DLL imports |
| fwprep `install` on real firmware (rootfs, AEA/APFS, symlinks) | **Unverified** | No firmware/IPSW on this machine; `install` also needs symlink privilege (see §5) |
| fwprep `data` natively on Windows | **Unsupported natively / unverified** | `src/tools/fwprep/data.go` executes `ikernel`/`newfs_apfs`; run this step inside the Linux runtime |
| Runtime layer (WSL2 arm64 / QEMU arm64, ikernel, iOS boot) | **Unverified** | No arm64 Linux runtime or firmware here; see `docs\WINDOWS_ARCHITECTURE.md` and `docs\WINDOWS_DEPLOY.md` |
| ARM64 Windows build host | **Unverified** | Scripts require x86_64 mingw-w64 gcc; only x64 Windows was exercised |
| ZIP/report reproducibility | **Tested by rerunning** | Scripts can be run repeatedly; `out\package` and the zip are replaced, reports overwritten |

## 5. Windows caveats

### 5.1 Go modules: TLS interception and the module proxy

- The default `GOPROXY` passed by the scripts is `https://goproxy.cn,direct`, which works on
  networks where `proxy.golang.org` is slow or blocked. Override it with
  `-GoProxy https://proxy.golang.org,direct` or a corporate proxy URL.
- A TLS-intercepting proxy produces errors such as
  `x509: certificate signed by unknown authority` or
  `tls: failed to verify certificate`. Install the proxy's CA certificate in the Windows
  certificate store, or set `GONOSUMDB`/`GOINSECURE` **only** for trusted internal modules.
- `GOTOOLCHAIN=auto` downloads a newer toolchain when `go.mod` requires one; on offline or
  filtered networks this fails. Install the requested Go version, or pin
  `GOTOOLCHAIN=local` and a matching SDK.
- The first build downloads modules into `%USERPROFILE%\go\pkg\mod`; later builds are
  offline-capable. Corporate antivirus can slow this down substantially.

### 5.2 cgo needs a real 64-bit mingw-w64 gcc

- `fwprep` depends on cgo (LZFSE). The Microsoft C compiler, clang-cl without mingw
  headers, and 32-bit (`i686`) mingw-w64 gcc are not usable. The build script checks
  `gcc -dumpmachine` and stops with an actionable message unless it matches
  `x86_64-...mingw32`.
- If several gcc installations are on `PATH`, pass the intended one with
  `-CgoCompiler C:\toolchains\mingw64\bin\gcc.exe`.
- `gcc` must be reachable by the Go process; the scripts set `CC` (and `CXX` when `g++.exe`
  is found) explicitly instead of relying on a shell profile.

### 5.3 Symlink privilege during `fwprep install`

`fwprep install` restores a firmware root that contains symbolic links. On Windows,
creating symlinks requires `SeCreateSymbolicLinkPrivilege`: run elevated or enable
Developer Mode (`Settings > System > For developers > Developer Mode`). Without it,
`install` fails with a privilege error (often surfaced as `EPERM`, `privilege not held`,
or "A required privilege is not held by the client"). The package ships `fwprep.exe` but
does not change this OS policy.

### 5.4 `fwprep data` is part of the Linux runtime

The `data` step calls `ikernel` and the firmware's `/sbin/newfs_apfs` to format
`/dev/disk0s1`; it cannot run as a native Win32 step. On Windows the supported design is to
run `fwprep data` inside the arm64 Linux runtime (WSL2 on ARM64 Windows, or QEMU system
aarch64 on x64 Windows). Native Windows handles `install` (except `data`), `cache`,
`registry` and `job`.

### 5.5 No arm64 cgo cross-compiler by default

Building `GOARCH=arm64` for Windows with cgo requires a real
`aarch64-w64-mingw32-gcc` (for example a llvm-mingw distribution that provides that driver)
plus `CGO_ENABLED=1`. The x86_64 mingw-w64 gcc cannot emit arm64 objects; pointing `CC` at
it fails with assembler errors on `gcc_arm64.S`. `build-windows.ps1` attempts the arm64
build only when such a compiler is on `PATH`, and otherwise records SKIP without producing
or claiming an arm64 binary.

### 5.6 GUI-subsystem launcher and `--selftest`

- `iDroidWin.exe` is built as `WinExe` (GUI subsystem), so a shell does not block on it.
  The scripts start it with `System.Diagnostics.Process`, wait for exit with a timeout, and
  then wait for `selftest-result.txt` next to the executable (the selftest writes
  `selftest-start.txt` and `selftest-result.txt`). A `PASS` requires exit code 0 and a
  `PASS` line in that file.
- `Start-Process -Wait` was observed to hang for this GUI executable in a non-interactive
  shell; the scripts deliberately do not use it.
- `--selftest` needs the .NET 10 Desktop Runtime; the SDK installed for building includes it.

### 5.7 Running launcher instances lock the executable

Windows locks a running `.exe`. If a launcher instance is running from `out\launcher`,
`package-windows.ps1`/`build-windows.ps1` cannot replace it and the scripts fail with the
PID(s) and the exact directory. Close that instance and rerun. To reduce the problem for
instances started from `windows\iDroidWin\bin`, the launcher publish redirects MSBuild's
intermediate output to `out\msbuild\launcher` instead of writing to the project's `bin`.

### 5.8 Shell compatibility, execution policy, paths

- Scripts parse and run with Windows PowerShell 5.1 and PowerShell 7.x. They are ASCII-only
  so 5.1's ANSI default cannot corrupt them; reports are written as UTF-8 without BOM.
- If script execution is blocked, use
  `powershell -NoProfile -ExecutionPolicy Bypass -File ...` (the documented commands) or
  change the machine policy deliberately.
- Paths with spaces are quoted; the scripts work from any current directory. UNC paths and
  paths containing shell metacharacters are not specifically tested.
- Long repository paths can hit MSBuild/zip path limits. Prefer a short repository path.

### 5.9 Antivirus, SmartScreen and first-run cost

Freshly built, unsigned single-file executables are sometimes scanned for several seconds
or quarantined by endpoint protection. Add an exclusion for the repository's `out`
directory if builds or the selftest are slow or mysteriously fail. `--selftest` makes no
network connections beyond `127.0.0.1` and does not need iOS or firmware.

### 5.10 .NET restore and offline builds

`dotnet publish` restores from NuGet during the first run. On an offline machine, populate
the NuGet cache first or point the build at an internal feed; the launcher has no
third-party NuGet dependencies, so a warm SDK install is usually sufficient.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `'go' was not found on PATH` | Go not installed or new terminal not opened | Install Go 1.26+ and reopen the terminal. |
| `Go 1.26 or newer is required` | Older Go selected | Install a newer Go or fix `PATH` order. |
| `The Go toolchain must be a Windows build` | WSL/Linux `go` on PATH | Put the Windows Go distribution first on `PATH`. |
| `dotnet --version` < 10 | .NET 8/9 SDK selected (or `global.json` pins it) | Install .NET 10 SDK and check `global.json`. |
| `Microsoft.WindowsDesktop.App 10.x is not installed` | Runtime missing (SDK-only or stripped install) | Install the .NET 10 Desktop Runtime (x64). |
| `gcc ... targets "i686-w64-mingw32"` | 32-bit mingw-w64 | Install/point `-CgoCompiler` at the x86_64 mingw-w64 gcc. |
| cgo link errors mentioning `gcc_arm64.S` | x86_64 gcc used for `GOARCH=arm64` | Install a real `aarch64-w64-mingw32-gcc`; do not point arm64 at x86_64 gcc. |
| `MSB3027`/`MSB3021`, file locked by `iDroidWin` | Launcher running from the publish target | Close that launcher and rerun; the scripts report the PID. |
| `x509: certificate signed by unknown authority` | TLS-intercepting proxy | Trust the proxy CA or use an allowed proxy/mirror (`-GoProxy`). |
| `fwprep install` privilege error | Symlink privilege missing | Enable Developer Mode or run elevated; see §5.3. |
| Selftest times out | Desktop runtime missing/corrupt, or process blocked | Run `out\launcher\iDroidWin.exe --selftest` manually and inspect `out\launcher\selftest-result.txt`. |
| Report says FAIL but the build log looked fine | Artifact missing/zero length or nonzero exit code was masked | Read the report's `exit:` line and artifact section; the scripts do not infer success from log text. |

## 7. Reproducing the recorded evidence

```powershell
# 1. Build (fwprep + launcher) and run both smoke checks.
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-windows.ps1

# 2. Run the test surface (fwprep tests, launcher selftest, windows\tests harness).
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\test-windows.ps1

# 3. Package (runs the build again) and verify zip contents/hashes.
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\package-windows.ps1

# Evidence:
Get-Content out\build-report.txt
Get-Content out\test-report.txt
Get-Content out\package-report.txt
Get-FileHash out\bin\fwprep.exe, out\launcher\iDroidWin.exe, out\iDroidWin-0.1.0-win-x64.zip
```

`dist\` is intentionally left untouched by these scripts; release zips there are produced by
the separate release process.
