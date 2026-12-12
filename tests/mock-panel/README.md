# Mock panel end-to-end UI verification

This directory proves that the Windows launcher (`windows/iDroidWin`) and the panel link
documented in `src/kernel/hostlink.h` work end to end **without iOS**: a mock panel server
speaks the protocol, the real launcher window is opened and photographed with Win32
`PrintWindow`, and input is sent with `SendInput` and checked on the server.

There is no iOS user space, no `ikernel`, no WSL/QEMU runtime, no GPU and no audio here.
What runs is the Win32 launcher and its real `PanelClient`/`PanelSurface` code against a
TCP server that pretends to be the phone's framebuffer and digitizer.

## Files

| File | Purpose |
| --- | --- |
| `server.py` | Mock panel server: `IDFB` frames (600×1300 RGBA, 10 FPS), `IDPW` on connect, accepts `IDTC`/`IDKY`/`IDCR`/`IDTM`/`IDNP`/`IDSN`/`IDDM`, logs each client message as JSONL, draws a touch ring at the last touch. Pillow is used when installed; a pure-Python fallback renderer keeps the script dependency-free. |
| `verify.ps1` | The end-to-end test: scratch profile, launch, Start, screenshot (PrintWindow), content checks, real mouse click, F11, optional rotation restart, cleanup, `VERIFY_RESULT.txt`. |
| `analyze_shot.py` | Measures a screenshot: distinct colours, darkness, white-card row profile, saturated pixels, frame-to-frame difference. |
| `screenshot.png` | Real capture of the launcher window showing the mock UI in portrait. |
| `screenshot-rotated.png` | Same after a restart with `Rotation: 90` (also shows the touch ring left by the mouse click). |
| `server.log` | Mock server stdout from the last run (copied out of the scratch dir). |
| `server.events.jsonl` | Machine-readable lifecycle events (listening, client connect/disconnect, frames). |
| `launcher.log` | The launcher's own log from the scratch profile. |
| `input.jsonl` | Every panel input message the launcher sent during the last run. |
| `VERIFY_RESULT.txt` | Last result: each check, its evidence and the screenshot measurements. |

Artifacts are overwritten by each run; `.tmp/` holds disposable scratch data.

## Running it

Requirements:

* an **interactive Windows desktop** (the launcher must be able to show a window and
  `SendInput` must reach the input desktop);
* Python 3 on `PATH` (Pillow is used if present — it is installed in this checkout);
* a built launcher: `windows/iDroidWin/bin/Release/net10.0-windows/win-x64/iDroidWin.exe`
  (the script runs `dotnet build` only if the executable is missing).

```powershell
# from the repository root
powershell -NoProfile -ExecutionPolicy Bypass -File tests/mock-panel/verify.ps1

# faster run without the Rotation=90 restart
powershell -NoProfile -ExecutionPolicy Bypass -File tests/mock-panel/verify.ps1 -SkipRotation

# keep tests/mock-panel/.tmp/run-* for debugging
powershell -NoProfile -ExecutionPolicy Bypass -File tests/mock-panel/verify.ps1 -KeepTemp
```

`-ExecutionPolicy Bypass` is needed because Windows PowerShell blocks unsigned scripts by
default; the file is not signed. The test keeps its state and captures under
`tests/mock-panel/`: the launcher runs with `IDROIDWIN_DATA` pointing at
`tests/mock-panel/.tmp/run-*/data`, so the real `%LOCALAPPDATA%\iDroidWin` is never read or
written. (The only possible write outside this directory is the one-time `dotnet build`
when the executable is missing, which touches the normal `bin/obj` outputs.) Both the port
(0 = ephemeral) and the launcher path (`-LauncherExe`) can be overridden.

The mock server can also be run by hand:

```powershell
python tests/mock-panel/server.py --port 27042 --log input.jsonl --status server.events.jsonl
# then point a launcher at it: RuntimeMode=remote, PanelPort=27042, RemoteHost=127.0.0.1
```

`Ctrl+C` stops the server cleanly. Without Pillow it shrinks the frame to 240×520 and says
so; `--no-pillow` forces that path.

## What is verified

Each line below is a check in `verify.ps1`; the evidence for the last run is in
`VERIFY_RESULT.txt`.

1. **Protocol server** — binds 127.0.0.1, reports `listening` with the chosen port, and
   sends `IDPW` (on, 60 Hz) as the first message to a new client.
2. **Launcher window** — the real `iDroidWin.exe` starts with the scratch profile and
   creates a visible top-level window titled `iDroid for Windows` (1180×760 at the test
   desktop's 150% scaling).
3. **Remote runtime mode** — pressing the app's own Start button (`BM_CLICK` on the real
   button, because its layout is off-screen at this DPI — see below) starts
   `RuntimeMode=remote`, the app logs `remote mode: expecting a panel link`, connects over
   TCP, and logs `panel link ready on 127.0.0.1:<port>`.
4. **Frames** — the server streams `IDFB` frames; the launcher's surface renders them.
   The screenshot is a real `PrintWindow` capture of the window (not a synthetic image),
   saved as `screenshot.png`.
5. **The picture is non-empty and is the mock UI** — measured on the panel surface crop
   (1008×622): ~2570 distinct colours, 3.8% near-white pixels forming a 252-px-wide white
   card on 109 rows, 0.69% saturated pixels, dark fraction 0.78 (the surface letterboxes a
   600×1300 phone frame, so black bars are expected). The second capture 0.9 s later
   differs on ~0.96% of pixels, proving frames are live (clock, moving tile, progress bar).
6. **Real input round-trip** — `SendInput` moves the cursor to the window's client centre
   and clicks. The mock server logs `IDTM` (launcher timestamp) followed by `IDTC` phase 0
   (down) and phase 2 (up) at the same normalised point (0.239, 0.476); the touch ring at
   that point is visible in `screenshot-rotated.png`.
7. **F11** — sent with `SendInput`; the window's `GWL_STYLE` loses `WS_CAPTION`
   (`0x16CF0000 → 0x17010000`) and becomes zoomed, then the second F11 restores the style.
   The process stays alive and responsive.
8. **Rotation** (optional) — the launcher is closed, `Rotation: 90` is written, and it is
   restarted against the same server. It reconnects, the panel is rendered rotated
   (10.4% near-white, 2.1% saturated, 4882 distinct colours), the picture differs from the
   portrait run on 46.6% of pixels, and the process survives.
9. **Cleanup** — both processes are stopped, the scratch data directory is removed unless
   `-KeepTemp` is given, and the server/launcher logs and JSONL input log are kept as
   evidence.

If there is no interactive desktop (Session 0, locked input desktop, no visible window),
the script reports the exact blocker (process state, stderr, window search result) and
exits nonzero. It never fabricates a screenshot.

## What is *not* verified

* **No iOS rendering, no ikernel, no iOS user space.** The picture is the mock server's
  synthetic UI, not a firmware framebuffer. Boot, launchd, backboardd and the real panel
  producer are outside this test.
* **No GPU/Metal** (`reims-vgpu`, `metal2vulkan`), no IOSurface/display-link path.
* **No audio**, battery, volume socket, IPA install, sensors (`IDSR`/`IDSN`/`IDDM`) or
  device-motion path.
* **No WSL/QEMU runtime**: `RuntimeMode=remote` deliberately starts nothing. The WSL/QEMU
  provisioning and ikernel boot are not exercised.
* **No physical touch/digitizer**: the click is a Win32 synthetic mouse event, not a phone
  touch controller; coordinates are the launcher's mapping, not iOS's hit-testing.
* **No long-run stability, performance or memory testing**, no multiple simultaneous
  clients (the server accepts one at a time), no malformed-frame fuzzing beyond the
  launcher's existing size checks.
* Keyboard coverage is limited to F11 (fullscreen). Other key mappings are unit-tested by
  the launcher's own `--selftest`, not end-to-end here.

## Launcher issues observed while testing (outside this test's write scope)

These do not block the verification (the script works around the first one), but they are
real and were visible in this run; the launcher/`src/` files were not modified by this
test.

1. **Top-bar action buttons are laid out outside the window at 150% DPI.** The window is
   1180×760, but the enumerated `Start`/`Stop`/`Full screen` buttons sit at screen
   x≈2549–2835, i.e. far beyond the window's right edge (they are clipped and invisible).
   The status/subtitle labels also overlap. `verify.ps1` therefore starts remote mode with
   `BM_CLICK` sent to the real Start button rather than a mouse click. A fix would be to
   compute the buttons' `Location` from the client size (or dock/flow them) instead of
   `Width - 290` at construction, and give the top bar a layout that scales at 150% DPI.
2. **`PanelClient.TimeNow()` overflows.** It computes
   `Stopwatch.GetTimestamp() * 1_000_000_000L / Stopwatch.Frequency` in 64-bit signed
   arithmetic, which overflows after a few minutes of uptime; the mock log shows `IDTM`
   values near 2^64 (`18446743186955615095`) instead of a small monotonic nanosecond
   count. Divide first (or use `Int128`/`decimal`/`TimeSpan.Ticks` conversion) before the
   multiply.
3. **F11 produces an unmatched key-up.** `ProcessCmdKey` consumes F11 for fullscreen
   before `PanelSurface.OnKeyDown` runs, but `OnKeyUp` still forwards `IDKY` usage page
   0x07 / usage 0x44 with `down=0`. The guest would see a key-up with no key-down. Either
   forward the down before toggling, or suppress both halves for keys consumed as
   shortcuts.

## Notes on the protocol implementation

* Frames are RGBA8, bottom-up row order is irrelevant here because the launcher copies
  rows in order; the mock draws top-down like the documented origin (0,0 top left).
* `IDPW` is sent immediately after accept, before any frame, as the launcher's
  `PowerChanged` handler expects.
* `IDTC` coordinates are normalised 0..1 with the origin top-left, matching
  `PanelSurface.ClientToPanel`; the letterboxed surface makes the client-centre click map
  to x≈0.24, which is expected geometry, not a bug.
* The mock logs `IDTM` before the `IDTC` it stamps, so a test can verify ordering.
* `--no-pillow` keeps a dependency-free path for machines without Pillow (240×520 frames
  drawn with byte slicing and a 3×5 block font).

## Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `无法加载文件 … 未对文件进行数字签名` | Run with `powershell -ExecutionPolicy Bypass -File …` (see above). |
| `no window titled 'iDroid for Windows'` | The session has no interactive desktop, the window is on another desktop, or the launcher crashed; the result file contains process state and the launcher's stderr. |
| Server listening but no client | Remote mode connects only after Start; check that the Start button exists (`FindChild` result) and that the config port matches. |
| Screenshot black | `PrintWindow` was refused (some remote/virtual displays); the script falls back to `CopyFromScreen`, which also needs the window on the visible desktop. |
| Input log empty | The click landed outside the panel surface or the desktop is locked; the check prints the click coordinates and the window rect. |
