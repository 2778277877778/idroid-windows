# iDroidWin launcher tests

Headless protocol, configuration and key-mapping tests for the Windows launcher
(`windows/iDroidWin`). They exercise the real production source files, not copies:
`PanelClient.cs`, `Config.cs`, `FirmwareDownloader.cs` and `PanelSurface.cs` are linked into
the test assembly with `<Compile Include="..\iDroidWin\..." Link="..." />`.

No iOS, firmware, WSL, QEMU, external network or UI is required.

## Run

```powershell
# From the repository root (or anywhere): builds everything with isolated output paths.
# Works with Windows PowerShell 5.1; -ExecutionPolicy Bypass is needed on machines whose
# policy blocks unsigned scripts.
powershell -NoProfile -ExecutionPolicy Bypass -File windows\tests\run-tests.ps1

# Debug build
powershell -NoProfile -ExecutionPolicy Bypass -File windows\tests\run-tests.ps1 -Configuration Debug

# PowerShell 7, when installed, works the same way:
pwsh -NoProfile -ExecutionPolicy Bypass -File windows\tests\run-tests.ps1

# Just the protocol/config tests (after a normal build)
dotnet run --project windows\tests\iDroidWin.Tests.csproj -c Release
```

`run-tests.ps1` builds both projects under
`windows/tests/artifacts/run-<timestamp>-<pid>/` (`--artifacts-path`), so it can run beside
other dotnet builds without touching `windows/iDroidWin/bin` or `obj`. It then:

1. runs the shipped launcher with `--selftest` (isolated copy) and captures its result in
   `windows/tests/SELFTEST_RESULTS.txt`;
2. runs `iDroidWin.Tests.exe` and writes `windows/tests/TEST_RESULTS.txt` (command, date,
   every test result and the summary);
3. exits `0` only if both pass.

The test process gets `IDROIDWIN_DATA` and `IDROIDWIN_TEST_TEMP` pointing into the run
directory, so the config test cannot touch the real `%LOCALAPPDATA%\iDroidWin`. It also
checks the real profile's existence, timestamp and size are unchanged.

## What is covered

- **IDFB frame decode**: a 2×2 known RGBA frame (red, green, blue, white) arrives as
  BGRA bytes for a 32bpp DIB; width, height, sequence and byte count are checked.
- **IDPW power** and **IDSR sensor rate** decode (on/off values).
- **IDTC touch**: magic, finger, phase, little-endian f32 x/y, exactly 20 bytes per call
  (the mock server also verifies no extra bytes arrive).
- **IDKY key**: usage page, usage, down/up, exactly 20 bytes.
- **IDCR wheel** and **IDTM timestamp**: magic/layout; two consecutive timestamps are
  nonzero and increase.
- **Malformed headers**: zero dimensions and an oversized 16384×16384 IDFB header (1 GiB
  payload) make the client disconnect with an error instead of allocating; the oversized
  case measures managed allocation during rejection. An unknown header magic is rejected.
- **AppConfig**: full round-trip through JSON under a redirected `IDROIDWIN_DATA`, directory
  creation, corrupt-JSON fallback, and proof that the real `%LOCALAPPDATA%` config is
  untouched.
- **PanelSurface.TryMap**: Escape→Home (`0x0C/0x40`), Home, volume up/down (`0x0C/0xE9`,
  `0x0C/0xEA`), letters A/M/Z, all four arrows, and an unmapped key.
- **FirmwareDownloader.Status**: missing, short and full-size members; no download is
  attempted and no `.part` file is created.

## What is not covered

- No iOS runtime, guest firmware, launchd/SpringBoard, or real panel link. The "server" is
  an in-process loopback mock.
- No actual firmware download (the three real members total ~11 GB) and no IPSW parsing.
- No WinForms rendering, input event wiring, window/DPI/rotation behaviour, or UI
  automation. The test project is a console app; it references the Windows Desktop
  framework only because the linked `PanelSurface` derives from
  `System.Windows.Forms.Control`. No window or message loop is created.
- No WSL/QEMU runtime lifecycle, process supervision, logging UI, or audio.

## Known production observation (not fixed here)

The timestamp test asserts the required wire property (nonzero and increasing between two
sends) and passes. The absolute value, however, is not the host's monotonic uptime:
`PanelClient.TimeNow()` computes
`(ulong)(Stopwatch.GetTimestamp() * 1_000_000_000L / Stopwatch.Frequency)`, and the
multiplication overflows `long` once uptime exceeds ~15 minutes. The value becomes a wrapped
quantity spanning the whole `u64` range and dropping to near zero roughly every 31 minutes;
consecutive runs on a host up for ~13 days reported 56 s and 1.84e19 ns. iOS would see input
timestamps jump and wrap. Fix belongs in `windows/iDroidWin/PanelClient.cs` (e.g. use
`UInt128` or split the multiply), which is outside this test project's write scope.

## Layout

| File | Purpose |
| --- | --- |
| `iDroidWin.Tests.csproj` | Console test project (`net10.0-windows`); links production sources |
| `Program.cs` | Entry point, test catalog, `TEST_RESULTS.txt` writer |
| `TestFramework.cs` | Tiny runner, assertions, temp-directory handling |
| `PanelEndpoint.cs` | Loopback mock panel server, header/message capture |
| `PanelClientTests.cs` | IDFB/IDPW/IDSR/IDTC/IDKY/IDCR/IDTM and malformed-header tests |
| `ConfigTests.cs` | `IDROIDWIN_DATA` config round-trip and real-profile isolation |
| `KeyMapTests.cs` | `PanelSurface.TryMap` mappings |
| `FirmwareStatusTests.cs` | `FirmwareDownloader.Status` file states |
| `run-tests.ps1` | Isolated build, launcher selftest, tests, captured output |
| `TEST_RESULTS.txt` | Latest run: command, date, each result, summary |
| `SELFTEST_RESULTS.txt` | Latest launcher `--selftest` capture |
