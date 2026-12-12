# Windows packaging

Builds the Windows release zips for iDroid. Owned by the packaging workstream; it writes
only under `windows/package/**` and `dist/**`.

## Requirements

- .NET 10 SDK (`dotnet` on PATH).
- `build/fwprep.exe` (x64, cgo) already built from the upstream Go sources.
- Python + Pillow only if you want to regenerate the icon (`make_icon.py`). The checked-in
  `idroid.ico` means packaging itself does not need Python.

## Build a release

```powershell
# From the repository root:
pwsh -File windows/package/publish.ps1
```

On hosts where script execution is restricted (for example Windows PowerShell 5.1 with
the default `Restricted`/`RemoteSigned` policy), run it with a process-scoped bypass:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File windows/package/publish.ps1
```

The script itself is compatible with Windows PowerShell 5.1 and PowerShell 7.

This publishes `windows/iDroidWin` self-contained, single-file, for `win-x64` and
`win-arm64`, with isolated MSBuild state under `windows/package/obj/<rid>/` so it can run
beside other builds. Each architecture is staged in `windows/package/stage/<rid>/`, then
zipped to:

- `dist/iDroid-Windows-0.1.0-x64.zip`
- `dist/iDroid-Windows-0.1.0-arm64.zip`

It also writes `dist/SHA256SUMS.txt` and `dist/RELEASE.txt` (sizes, hashes, exact commands,
and evidence from the extracted x64 self-test). The x64 zip is extracted to a temp folder
and verified for real:

- `iDroidWin.exe --selftest` must exit 0 and write `selftest-result.txt` ending in `PASS`.
- `fwprep.exe` with no arguments must print usage and exit 2.

If the x64 self-contained publish cannot restore its runtime packs from nuget.org, the
script falls back to a framework-dependent publish **only for x64** and accepts it only if
the extracted self-test still passes (the .NET 10 Desktop Runtime must be installed). The
fallback is recorded in `dist/RELEASE.txt`. For ARM64 no framework-dependent fallback is
allowed, because that package cannot be executed on an x64 build host; a failed ARM64
publish aborts the release instead of shipping an unverified zip.

Useful switches:

```powershell
pwsh -File windows/package/publish.ps1 -Rid win-x64      # one architecture only
pwsh -File windows/package/publish.ps1 -SkipPublish      # re-zip/re-verify from stage/
pwsh -File windows/package/publish.ps1 -NoZip            # publish + stage only
pwsh -File windows/package/publish.ps1 -SkipVerify       # staging/zip only, no evidence
```

Notes:

- `runtime/` scripts, `docs/USER_GUIDE.md`, `docs/WINDOWS_DEPLOY.md`,
  `docs/KNOWN_ISSUES_WINDOWS.md` and `docs/WINDOWS_ARCHITECTURE.md` are picked up when
  present. From `runtime/`, only portable scripts (`.ps1`, `.cmd`, `.bat`, `.sh`, `.py`,
  max 1 MiB each) are snapshotted once per run; QEMU/MSYS2 vendor trees, OCI caches, logs,
  `__pycache__`, images and other binaries are excluded. Both zips therefore carry the same
  runtime-script snapshot, and `runtime/README-PACKAGED.txt` records what was filtered.
  The x64 `build/fwprep.exe` is snapshotted once and always bundled; if
  `out/bin/fwprep.exe` exists and differs, it is bundled as `tools/fwprep.exe`. No native
  ARM64 fwprep is claimed.
- A short `README-WINDOWS.txt` is generated per architecture with run instructions and the
  honest status ("launcher + protocol tested; iOS boot depends on the runtime layer").

## Icon

`idroid.ico` is original artwork (a neutral smartphone glyph, no Apple logo) with layers
for 16, 24, 32, 48, 64, 128 and 256 px. Regenerate it with:

```powershell
python windows/package/make_icon.py --preview $env:TEMP\idroid-icon-preview.png
```

It is intentionally **not** wired into `windows/iDroidWin/iDroidWin.csproj`; that file is
owned by another workstream. To use the icon today, point a shortcut at
`iDroidWin.exe` and set the shortcut icon to `idroid.ico`, or add
`<ApplicationIcon>idroid.ico</ApplicationIcon>` to the csproj and rebuild. The packaged
copy is shipped next to the exe as `idroid.ico`.
