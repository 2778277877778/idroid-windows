#!/usr/bin/env pwsh
# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
    Build the Windows launcher, stage a portable payload, and produce the release zips.

.DESCRIPTION
    Publishes windows/iDroidWin self-contained as a single file for win-x64 and win-arm64
    (framework-dependent fallback for x64 only, and only if the fallback self-test passes),
    copies fwprep.exe + docs + runtime scripts when present, writes README-WINDOWS.txt and
    PACKAGE-MANIFEST.txt, zips the result into dist/, then verifies the x64 package by
    extracting it to a temp directory and running the real --selftest and fwprep usage
    checks. Finally writes dist/RELEASE.txt and dist/SHA256SUMS.txt.

    Intermediate MSBuild state lives under windows/package/obj/<rid>/, staged payloads under
    windows/package/stage/<rid>/, so this can run alongside other builds in the repo.

.EXAMPLE
    pwsh -File windows/package/publish.ps1

.EXAMPLE
    pwsh -File windows/package/publish.ps1 -Rid win-x64
    # publish/stage one architecture (useful while nuget downloads arm64 runtime packs)

.EXAMPLE
    pwsh -File windows/package/publish.ps1 -SkipPublish
    # re-zip, re-verify and refresh dist/RELEASE.txt from existing staged payloads
#>
[CmdletBinding()]
param(
    [ValidateSet('win-x64', 'win-arm64')]
    [string[]]$Rid = @('win-x64', 'win-arm64'),

    [string]$Version,

    [string]$Dotnet = 'dotnet',

    [switch]$SkipPublish,

    [switch]$SkipVerify,

    [switch]$NoZip
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.IO.Compression | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem | Out-Null

$PackageDir = $PSScriptRoot
$RepoRoot = (Resolve-Path (Join-Path $PackageDir '..\..')).Path
$Csproj = Join-Path $RepoRoot 'windows\iDroidWin\iDroidWin.csproj'
$ObjRoot = Join-Path $PackageDir 'obj'
$StageRoot = Join-Path $PackageDir 'stage'
$DistDir = Join-Path $RepoRoot 'dist'
$BuildFwprep = Join-Path $RepoRoot 'build\fwprep.exe'
$OutBinFwprep = Join-Path $RepoRoot 'out\bin\fwprep.exe'
$RuntimeDir = Join-Path $RepoRoot 'runtime'
$DocsDir = Join-Path $RepoRoot 'docs'
$IconPath = Join-Path $PackageDir 'idroid.ico'
$LogDir = Join-Path $ObjRoot 'logs'
$PayloadSnapshotDir = Join-Path $ObjRoot 'payload'
$FwprepSnapshot = Join-Path $PayloadSnapshotDir 'fwprep.exe'
$OutFwprepSnapshot = Join-Path $PayloadSnapshotDir 'fwprep-out.exe'
$RuntimeSnapshotDir = Join-Path $PayloadSnapshotDir 'runtime'
$RuntimeSnapshotMeta = Join-Path $PayloadSnapshotDir 'runtime-snapshot.json'

$script:CommandLog = New-Object System.Collections.Generic.List[string]

function Write-Step([string]$Message) {
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Note([string]$Message) {
    Write-Host "    $Message" -ForegroundColor DarkGray
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-PeMachine([string]$Path) {
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $br = New-Object System.IO.BinaryReader($fs)
        if ($br.ReadUInt16() -ne 0x5A4D) { return $null }
        $fs.Position = 0x3C
        $peOffset = $br.ReadInt32()
        if ($peOffset -le 0 -or $peOffset -gt ($fs.Length - 6)) { return $null }
        $fs.Position = $peOffset
        if ($br.ReadUInt32() -ne 0x00004550) { return $null }
        return $br.ReadUInt16()
    }
    finally {
        $fs.Dispose()
    }
}

function Get-MachineName([int]$Machine) {
    switch ($Machine) {
        0x8664 { return 'x64' }
        0xAA64 { return 'arm64' }
        0x014C { return 'x86' }
        default { return ('0x{0:X4}' -f $Machine) }
    }
}

function ConvertTo-MSBuildPath([string]$Path) {
    $p = $Path.Replace('\', '/')
    if (-not $p.EndsWith('/')) { $p += '/' }
    return $p
}

function Quote-Arg([string]$Arg) {
    if ($Arg -match '[\s"]') {
        return '"' + ($Arg.Replace('"', '\"')) + '"'
    }
    return $Arg
}

function Invoke-Tool {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Label,
        [int]$TimeoutSec = 1800
    )

    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $safeLabel = ($Label -replace '[^\w.-]', '_')
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $stdout = Join-Path $LogDir "$safeLabel-$stamp.out.log"
    $stderr = Join-Path $LogDir "$safeLabel-$stamp.err.log"
    $quotedArgs = ($Arguments | ForEach-Object { Quote-Arg $_ }) -join ' '
    $commandLine = (Quote-Arg $Exe) + ' ' + $quotedArgs
    $script:CommandLog.Add($commandLine)

    # System.Diagnostics.Process is used instead of Start-Process because Windows PowerShell
    # 5.1 leaves Process.ExitCode empty when Start-Process is not called with -Wait, and -Wait
    # cannot enforce a timeout. The async readers prevent pipe-buffer deadlocks.
    $starts = New-Object System.Diagnostics.ProcessStartInfo
    $starts.FileName = $Exe
    $starts.Arguments = $quotedArgs
    $starts.WorkingDirectory = $RepoRoot
    $starts.UseShellExecute = $false
    $starts.CreateNoWindow = $true
    $starts.RedirectStandardOutput = $true
    $starts.RedirectStandardError = $true
    $starts.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $starts.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $starts
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $finished = $proc.WaitForExit($TimeoutSec * 1000)
    if (-not $finished) {
        try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
        [void]$proc.WaitForExit(5000)
        $tail = ''
        try { $tail = $errTask.Result } catch { }
        if ($tail.Length -gt 3000) { $tail = $tail.Substring($tail.Length - 3000) }
        throw "$Label timed out after ${TimeoutSec}s. stderr tail:`n$tail"
    }

    $outText = ''
    $errText = ''
    try { $outText = $outTask.Result } catch { }
    try { $errText = $errTask.Result } catch { }
    if ($null -eq $outText) { $outText = '' }
    if ($null -eq $errText) { $errText = '' }
    $exitCode = $proc.ExitCode
    $proc.Dispose()

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($stdout, $outText, $utf8)
    [System.IO.File]::WriteAllText($stderr, $errText, $utf8)

    return [pscustomobject]@{
        ExitCode  = $exitCode
        StdOut    = $outText
        StdErr    = $errText
        Output    = ($outText + $errText)
        Command   = $commandLine
        StdOutLog = $stdout
        StdErrLog = $stderr
    }
}

function Remove-SafeDirectory([string]$Path, [string]$AllowedPrefix) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    $prefixResolved = (Resolve-Path -LiteralPath $AllowedPrefix).Path
    if (-not $resolved.StartsWith($prefixResolved, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to remove '$resolved': outside allowed prefix '$prefixResolved'"
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

function Publish-Launcher {
    param(
        [Parameter(Mandatory = $true)][string]$RidName,
        [Parameter(Mandatory = $true)][bool]$SelfContained
    )

    $mode = if ($SelfContained) { 'self-contained' } else { 'framework-dependent' }
    $intermediate = Join-Path $ObjRoot $RidName
    $baseOutput = Join-Path $intermediate 'bin'
    $publishDir = Join-Path $StageRoot $RidName
    $intermediateArg = ConvertTo-MSBuildPath $intermediate
    $baseOutputArg = ConvertTo-MSBuildPath $baseOutput
    $publishDirArg = ConvertTo-MSBuildPath $publishDir

    New-Item -ItemType Directory -Force -Path $intermediate, $baseOutput | Out-Null
    if (Test-Path -LiteralPath $publishDir) {
        Remove-SafeDirectory -Path $publishDir -AllowedPrefix $StageRoot
    }
    New-Item -ItemType Directory -Force -Path $publishDir | Out-Null

    $commonProps = @(
        "-p:SelfContained=$($SelfContained.ToString().ToLowerInvariant())",
        "-p:RuntimeIdentifier=$RidName",
        "-p:BaseIntermediateOutputPath=$intermediateArg",
        "-p:BaseOutputPath=$baseOutputArg",
        # Relocating BaseIntermediateOutputPath stops the SDK from excluding the project's
        # original windows/iDroidWin/obj, whose generated AssemblyInfo.cs would otherwise be
        # globbed as source and cause CS0579 duplicate-attribute errors. Keep those paths out
        # explicitly; this is a build-time property only and does not edit the project.
        '-p:DefaultExcludesInProjectFolder=obj\**'
    )

    Write-Step "Restoring $RidName ($mode)"
    $restoreArgs = @('restore', $Csproj, '-r', $RidName, '--nologo') + $commonProps
    $restore = Invoke-Tool -Exe $Dotnet -Arguments $restoreArgs -Label "restore-$RidName-$mode" -TimeoutSec 1800
    Write-Note "restore log: $($restore.StdOutLog)"
    if ($restore.ExitCode -ne 0) {
        $tail = $restore.Output
        if ($tail.Length -gt 4000) { $tail = $tail.Substring($tail.Length - 4000) }
        throw "dotnet restore failed for $RidName ($mode), exit $($restore.ExitCode):`n$tail"
    }

    Write-Step "Publishing iDroidWin $RidName ($mode, single file)"
    $publishArgs = @(
        'publish', $Csproj, '-c', 'Release', '-r', $RidName, '--no-restore', '--nologo',
        '-p:PublishSingleFile=true',
        '-p:IncludeNativeLibrariesForSelfExtract=true',
        '-p:DebugType=None',
        '-p:DebugSymbols=false',
        "-p:Version=$Version",
        "-p:PublishDir=$publishDirArg"
    ) + $commonProps
    $publish = Invoke-Tool -Exe $Dotnet -Arguments $publishArgs -Label "publish-$RidName-$mode" -TimeoutSec 1800
    Write-Note "publish log: $($publish.StdOutLog)"
    if ($publish.ExitCode -ne 0) {
        $tail = $publish.Output
        if ($tail.Length -gt 4000) { $tail = $tail.Substring($tail.Length - 4000) }
        throw "dotnet publish failed for $RidName ($mode), exit $($publish.ExitCode):`n$tail"
    }

    $exe = Join-Path $publishDir 'iDroidWin.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "Publish for $RidName completed but produced no iDroidWin.exe in $publishDir"
    }
    # Release packages do not need debug symbols; they should not be produced, but remove any.
    Get-ChildItem -LiteralPath $publishDir -Filter '*.pdb' -File -ErrorAction SilentlyContinue |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }

    $modeJson = [ordered]@{
        rid             = $RidName
        mode            = $mode
        self_contained  = $SelfContained
        version         = $Version
        published_utc   = (Get-Date).ToUniversalTime().ToString('o')
        restore_command = $restore.Command
        command         = $publish.Command
    }
    $modePath = Join-Path $intermediate 'PUBLISH-MODE.json'
    $modeJson | ConvertTo-Json | Set-Content -LiteralPath $modePath -Encoding utf8

    return [pscustomobject]@{
        Rid            = $RidName
        Mode           = $mode
        SelfContained  = $SelfContained
        PublishDir     = $publishDir
        Exe            = $exe
        PublishCommand = $publish.Command
        RestoreCommand = $restore.Command
        ModeJson       = $modePath
    }
}

function Get-PublishInfo {
    param([Parameter(Mandatory = $true)][string]$RidName)

    $publishDir = Join-Path $StageRoot $RidName
    $exe = Join-Path $publishDir 'iDroidWin.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "No staged launcher for $RidName at $publishDir. Run without -SkipPublish first."
    }
    $modePath = Join-Path (Join-Path $ObjRoot $RidName) 'PUBLISH-MODE.json'
    if (-not (Test-Path -LiteralPath $modePath)) {
        throw "Missing $modePath; cannot state how $RidName was published. Re-run the publish step."
    }
    $state = Get-Content -LiteralPath $modePath -Raw | ConvertFrom-Json
    $restoreCommand = '(not recorded in this run)'
    if ($state.PSObject.Properties.Name -contains 'restore_command') {
        $restoreCommand = [string]$state.restore_command
    }
    return [pscustomobject]@{
        Rid            = $RidName
        Mode           = [string]$state.mode
        SelfContained  = [bool]$state.self_contained
        PublishDir     = $publishDir
        Exe            = $exe
        PublishCommand = [string]$state.command
        RestoreCommand = $restoreCommand
        ModeJson       = $modePath
    }
}

function New-ReadmeWindows {
    param(
        [Parameter(Mandatory = $true)][string]$RidName,
        [Parameter(Mandatory = $true)][string]$Mode,
        [string[]]$RuntimeFiles = @(),
        [string[]]$DocFiles = @(),
        [bool]$ExtraFwprep = $false
    )

    $arch = if ($RidName -eq 'win-arm64') { 'arm64' } else { 'x64' }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("iDroid for Windows $Version - $arch package")
    $lines.Add('=' * (34 + $arch.Length))
    $lines.Add('')
    $lines.Add('WHAT THIS IS')
    $lines.Add('- A Windows launcher for iDroid, plus the native x64 firmware-preparation CLI (fwprep).')
    $lines.Add('- iDroid runs the original iOS user space on top of a Linux ARM64 runtime layer')
    $lines.Add('  (WSL2 with an ARM64 Linux distro on ARM64 Windows, or QEMU system emulation')
    $lines.Add('  on x64 Windows). That runtime layer is a separate deliverable.')
    $lines.Add('')
    $lines.Add('HONEST STATUS')
    $lines.Add('- iDroidWin.exe: built and self-tested. "iDroidWin.exe --selftest" exercises the')
    $lines.Add('  real panel-protocol client against a mock server and writes selftest-result.txt')
    $lines.Add('  next to the exe. The x64 package was extracted and self-tested before release')
    $lines.Add('  (see dist/RELEASE.txt in the repository).')
    $lines.Add('- fwprep.exe: native x64 build of the upstream Go tool. registry, cache and job')
    $lines.Add('  paths were exercised on Windows x64; the data path needs ikernel and therefore')
    $lines.Add('  runs inside the Linux ARM64 runtime layer.')
    $lines.Add('- NOT included and NOT verified here: the Linux/ARM64 runtime layer, iOS boot,')
    $lines.Add('  SpringBoard, display/input/audio. iOS boot depends on the runtime layer.')
    $lines.Add('- No iOS firmware is bundled. Firmware download/preparation is user-driven.')
    $lines.Add('- The icon is original artwork (a generic phone glyph); no Apple artwork is used.')
    $lines.Add('')
    $lines.Add('HOW TO RUN')
    $lines.Add('1. Extract this zip to a writable folder. No admin rights are needed for the launcher.')
    $lines.Add('2. Start iDroidWin.exe. The launcher opens with status, firmware and log panels;')
    $lines.Add('   it expects the panel protocol on 127.0.0.1:27042 (configurable).')
    $lines.Add('3. Self-check without a runtime:')
    $lines.Add('     iDroidWin.exe --selftest')
    $lines.Add('   Expected: exit code 0 and "PASS" in selftest-result.txt next to the exe.')
    $lines.Add('4. Firmware preparation (native steps that do not need ikernel):')
    $lines.Add('     fwprep.exe')
    $lines.Add('   prints usage and exits 2. Example:')
    $lines.Add('     fwprep.exe cache -patch-only -ldar -nopauth ROOT_DIR')
    $lines.Add('     fwprep.exe registry DEVICETREE OUT.bin')
    $lines.Add('   Use the Linux runtime for the data step and for a full install.')
    $lines.Add('')
    $lines.Add("PACKAGE MODE: $Mode .NET 10 single-file build")
    if ($Mode -eq 'framework-dependent') {
        $lines.Add('- This package needs the .NET 10 Desktop Runtime (x64) installed on the target')
        $lines.Add('  machine. It was published framework-dependent as a fallback because the')
        $lines.Add('  self-contained runtime packs could not be used; the fallback passed the')
        $lines.Add('  self-test on the build machine (see dist/RELEASE.txt).')
    }
    else {
        $lines.Add('- Self-contained: the .NET runtime is bundled, so no separate .NET install is')
        $lines.Add('  required. Native libraries are extracted to a temp folder on first start.')
    }
    if ($arch -eq 'arm64') {
        $lines.Add('')
        $lines.Add('ARM64 PACKAGE NOTES')
        $lines.Add('- iDroidWin.exe is a native arm64 build (PE machine 0xAA64).')
        $lines.Add('- fwprep.exe in this package is the x64 build. There is no native arm64 fwprep')
        $lines.Add('  in this release and no such claim is made. Windows 11 ARM64 runs x64 binaries')
        $lines.Add('  through its built-in x64 emulation (Prism), so fwprep.exe is expected to run')
        $lines.Add('  there, but it was not executed on ARM64 hardware for this release build.')
        $lines.Add('- On ARM64 Windows the runtime layer of choice is WSL2 with an ARM64 Linux distro.')
    }
    if ($RuntimeFiles.Count -gt 0) {
        $lines.Add('')
        $lines.Add('RUNTIME SCRIPTS INCLUDED')
        foreach ($f in $RuntimeFiles) { $lines.Add("  runtime/$f") }
        $lines.Add('These are a development snapshot from runtime/ at packaging time; QEMU/MSYS2')
        $lines.Add('vendor payloads, OCI caches, logs and images were excluded. iOS boot was not')
        $lines.Add('verified from this snapshot - see runtime/README-PACKAGED.txt.')
    }
    else {
        $lines.Add('')
        $lines.Add('RUNTIME SCRIPTS: none bundled in this build (runtime/ was absent at packaging')
        $lines.Add('time). iOS boot cannot work from this zip alone.')
    }
    $lines.Add('')
    $lines.Add('DOCS IN THIS ZIP')
    if ($DocFiles.Count -gt 0) {
        foreach ($f in $DocFiles) { $lines.Add("  $f") }
    }
    else {
        $lines.Add('  (no user guide/deployment docs were present at packaging time)')
    }
    $lines.Add('  LICENSE - upstream iDroid license (GPL-3.0-or-later)')
    $lines.Add('')
    $lines.Add('ICON')
    $lines.Add('  idroid.ico is shipped as an asset with 16-256 px layers. It is not embedded into')
    $lines.Add('  iDroidWin.exe yet (the csproj change is owned separately). To use it now, create a')
    $lines.Add('  shortcut to iDroidWin.exe and set its icon to idroid.ico, or add')
    $lines.Add('  <ApplicationIcon>idroid.ico</ApplicationIcon> to iDroidWin.csproj and rebuild.')
    if ($ExtraFwprep) {
        $lines.Add('')
        $lines.Add('NOTE: tools/fwprep.exe is a second, different fwprep build (from out/bin).')
        $lines.Add('      The root fwprep.exe is the primary build/fwprep.exe payload.')
    }
    $lines.Add('')
    $lines.Add('REPRODUCE')
    $lines.Add('  In the repository: pwsh -File windows/package/publish.ps1')
    $lines.Add('  See windows/package/README.md for options and dist/RELEASE.txt for the evidence')
    $lines.Add('  recorded for this exact package.')
    $lines.Add('')
    $lines.Add('Source: https://github.com/tiann/iDroid (windows-port branch)')
    return ($lines -join "`r`n") + "`r`n"
}

function New-RuntimeSnapshot {
    # runtime/ is owned by another workstream and may contain huge/machine-specific
    # artifacts (QEMU/MSYS2 vendor trees, OCI caches, downloaded images) and may be edited
    # concurrently. Snapshot the portable scripts once per packaging run so both zips get
    # identical bytes.
    $meta = [ordered]@{
        snapshot_utc    = (Get-Date).ToUniversalTime().ToString('o')
        runtime_present = (Test-Path -LiteralPath $RuntimeDir)
        files_seen      = 0
        files_excluded  = 0
        files_included  = @()
        skipped         = @()
    }
    if (Test-Path -LiteralPath $RuntimeSnapshotDir) {
        Remove-SafeDirectory -Path $RuntimeSnapshotDir -AllowedPrefix $PayloadSnapshotDir
    }
    if (-not $meta.runtime_present) {
        $meta | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $RuntimeSnapshotMeta -Encoding utf8
        return [pscustomobject]$meta
    }

    $runtimeRootFull = (Resolve-Path -LiteralPath $RuntimeDir).Path
    $allowedExt = @('.ps1', '.cmd', '.bat', '.sh', '.py')
    $blockedSegments = @('vendor', '.oci-cache', '__pycache__', '.cache', 'logs', 'node_modules',
        'out', 'rootfs', 'firmware', 'modloop-extract')
    $allRuntimeFiles = @(Get-ChildItem -LiteralPath $RuntimeDir -Recurse -File -ErrorAction SilentlyContinue)
    $meta.files_seen = $allRuntimeFiles.Count

    $selected = New-Object System.Collections.Generic.List[object]
    foreach ($file in $allRuntimeFiles) {
        $rel = $file.FullName.Substring($runtimeRootFull.Length + 1).Replace('\', '/')
        $segments = $rel -split '/'
        $blocked = $false
        foreach ($seg in $segments) {
            if ($blockedSegments -contains $seg) { $blocked = $true; break }
        }
        if ($blocked) { continue }
        if ($allowedExt -notcontains $file.Extension.ToLowerInvariant()) { continue }
        if ($file.Length -gt 1MB) {
            $meta.skipped += "$rel (too large: $($file.Length) bytes)"
            continue
        }
        $selected.Add([pscustomobject]@{ Rel = $rel; FullName = $file.FullName; Length = $file.Length }) | Out-Null
    }

    if ($selected.Count -gt 0) {
        New-Item -ItemType Directory -Force -Path $RuntimeSnapshotDir | Out-Null
        $copied = New-Object System.Collections.Generic.List[string]
        foreach ($item in $selected) {
            $dest = Join-Path $RuntimeSnapshotDir $item.Rel
            try {
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
                Copy-Item -LiteralPath $item.FullName -Destination $dest -Force
                $copied.Add($item.Rel) | Out-Null
            }
            catch {
                $meta.skipped += "$($item.Rel) (copy failed: $($_.Exception.Message -replace '\r?\n', ' '))"
            }
        }
        $meta.files_included = @($copied | Sort-Object)
    }
    $meta.files_excluded = $meta.files_seen - $meta.files_included.Count
    $meta | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $RuntimeSnapshotMeta -Encoding utf8
    return [pscustomobject]$meta
}

function Add-PackagePayload {
    param([Parameter(Mandatory = $true)]$Info)

    $ridName = $Info.Rid
    $stage = $Info.PublishDir
    $extraFwprep = $false

    # Remove previously staged payload items so repeated packaging cannot leave stale files,
    # but never touch the published iDroidWin.exe.
    foreach ($name in @('README-WINDOWS.txt', 'PACKAGE-MANIFEST.txt', 'fwprep.exe', 'idroid.ico',
            'LICENSE', 'TRADEMARKS.md', 'docs', 'runtime', 'tools')) {
        $candidate = Join-Path $stage $name
        if (Test-Path -LiteralPath $candidate) {
            $resolved = (Resolve-Path -LiteralPath $candidate).Path
            if ($resolved.StartsWith($stage, [System.StringComparison]::OrdinalIgnoreCase) -and $resolved -ne (Join-Path $stage 'iDroidWin.exe')) {
                Remove-Item -LiteralPath $resolved -Recurse -Force
            }
        }
    }

    # fwprep (x64) is required for both packages. Use the snapshot taken once at the start of
    # this packaging run so x64 and arm64 receive byte-identical tools even if another
    # workstream rebuilds build/fwprep.exe while we are packaging.
    if (-not (Test-Path -LiteralPath $FwprepSnapshot)) {
        throw "Missing fwprep snapshot $FwprepSnapshot (source $BuildFwprep)."
    }
    Copy-Item -LiteralPath $FwprepSnapshot -Destination (Join-Path $stage 'fwprep.exe') -Force
    $primaryFwprepHash = Get-Sha256 (Join-Path $stage 'fwprep.exe')
    $primaryFwprepBytes = (Get-Item -LiteralPath (Join-Path $stage 'fwprep.exe')).Length

    $outFwprepHash = $null
    $outFwprepBytes = 0
    if (Test-Path -LiteralPath $OutFwprepSnapshot) {
        $secondaryHash = Get-Sha256 $OutFwprepSnapshot
        if ($secondaryHash -ne $primaryFwprepHash) {
            New-Item -ItemType Directory -Force -Path (Join-Path $stage 'tools') | Out-Null
            Copy-Item -LiteralPath $OutFwprepSnapshot -Destination (Join-Path $stage 'tools\fwprep.exe') -Force
            $extraFwprep = $true
            $outFwprepHash = $secondaryHash
            $outFwprepBytes = (Get-Item -LiteralPath $OutFwprepSnapshot).Length
            Write-Note "out/bin/fwprep.exe differs from build/fwprep.exe; bundled as tools/fwprep.exe"
        }
        else {
            Write-Note "out/bin/fwprep.exe is identical to build/fwprep.exe; not duplicated"
        }
    }

    Copy-Item -LiteralPath $IconPath -Destination (Join-Path $stage 'idroid.ico') -Force

    $license = Join-Path $RepoRoot 'src\LICENSE'
    if (Test-Path -LiteralPath $license) {
        Copy-Item -LiteralPath $license -Destination (Join-Path $stage 'LICENSE') -Force
    }
    else {
        Write-Warning "src/LICENSE not found; package will lack the upstream license."
    }
    $trademarks = Join-Path $RepoRoot 'src\TRADEMARKS.md'
    if (Test-Path -LiteralPath $trademarks) {
        Copy-Item -LiteralPath $trademarks -Destination (Join-Path $stage 'TRADEMARKS.md') -Force
    }

    $docNames = @()
    foreach ($docName in @('USER_GUIDE.md', 'WINDOWS_DEPLOY.md', 'KNOWN_ISSUES_WINDOWS.md', 'WINDOWS_ARCHITECTURE.md')) {
        $doc = Join-Path $DocsDir $docName
        if (Test-Path -LiteralPath $doc) {
            New-Item -ItemType Directory -Force -Path (Join-Path $stage 'docs') | Out-Null
            Copy-Item -LiteralPath $doc -Destination (Join-Path $stage "docs\$docName") -Force
            $docNames += "docs/$docName"
        }
    }
    $imagesDir = Join-Path $DocsDir 'images'
    if (Test-Path -LiteralPath $imagesDir) {
        New-Item -ItemType Directory -Force -Path (Join-Path $stage 'docs\images') | Out-Null
        Get-ChildItem -LiteralPath $imagesDir -File | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $stage "docs\images\$($_.Name)") -Force
            $docNames += "docs/images/$($_.Name)"
        }
    }

    $runtimeRel = @()
    $snapshot = $script:RuntimeSnapshot
    $runtimeTotal = [int]$snapshot.files_seen
    $runtimeExcluded = [int]$snapshot.files_excluded
    $runtimeIncluded = @($snapshot.files_included)
    if (-not $snapshot.runtime_present) {
        Write-Note "runtime/ absent at packaging time; package will not include runtime scripts"
    }
    elseif ($runtimeIncluded.Count -gt 0) {
        New-Item -ItemType Directory -Force -Path (Join-Path $stage 'runtime') | Out-Null
        Copy-Item -Path (Join-Path $RuntimeSnapshotDir '*') -Destination (Join-Path $stage 'runtime') -Recurse -Force
        $runtimeRel = $runtimeIncluded
        $snapshotLines = New-Object System.Collections.Generic.List[string]
        $snapshotLines.Add('RUNTIME SCRIPTS PACKAGED (development snapshot)')
        $snapshotLines.Add('')
        $snapshotLines.Add("snapshot_utc: $($snapshot.snapshot_utc)")
        $snapshotLines.Add("runtime_files_seen: $runtimeTotal")
        $snapshotLines.Add("files_excluded_from_package: $runtimeExcluded")
        $snapshotLines.Add('excluded_content: QEMU/MSYS2 vendor trees, OCI caches, logs, __pycache__,')
        $snapshotLines.Add('  downloaded images/binaries, and any non-script file. The runtime workstream')
        $snapshotLines.Add('  owns the real runtime distribution; this folder is a convenience snapshot.')
        $snapshotLines.Add('')
        $snapshotLines.Add('included:')
        foreach ($rel in $runtimeRel) { $snapshotLines.Add("  runtime/$rel") }
        $snapshotLines.Add('')
        $snapshotLines.Add('No iOS boot, SpringBoard, display, input or audio was verified from this')
        $snapshotLines.Add('snapshot. Treat it as source/scripts only, not a tested runtime bundle.')
        [System.IO.File]::WriteAllText((Join-Path $stage 'runtime\README-PACKAGED.txt'),
            (($snapshotLines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        $runtimeRel += 'README-PACKAGED.txt'
        Write-Note "bundled $($runtimeRel.Count) runtime script(s); excluded $runtimeExcluded of $runtimeTotal runtime files"
    }
    else {
        Write-Note "runtime/ has $runtimeTotal files but none are portable scripts; nothing bundled"
    }

    $readme = New-ReadmeWindows -RidName $ridName -Mode $Info.Mode -RuntimeFiles $runtimeRel `
        -DocFiles $docNames -ExtraFwprep $extraFwprep
    [System.IO.File]::WriteAllText((Join-Path $stage 'README-WINDOWS.txt'), $readme, (New-Object System.Text.UTF8Encoding($false)))

    # Manifest over everything except itself.
    $manifestLines = New-Object System.Collections.Generic.List[string]
    $manifestLines.Add("iDroid for Windows $Version - $ridName - package manifest")
    $manifestLines.Add("published_mode=$($Info.Mode)")
    $manifestLines.Add("generated_utc=$((Get-Date).ToUniversalTime().ToString('o'))")
    $manifestLines.Add('')
    $manifestLines.Add("relative_path`tbytes`tsha256")
    $stageFull = (Resolve-Path -LiteralPath $stage).Path
    Get-ChildItem -LiteralPath $stage -Recurse -File | Sort-Object FullName | ForEach-Object {
        $rel = $_.FullName.Substring($stageFull.Length + 1).Replace('\', '/')
        if ($rel -ne 'PACKAGE-MANIFEST.txt') {
            $manifestLines.Add("$rel`t$($_.Length)`t$(Get-Sha256 $_.FullName)")
        }
    }
    [System.IO.File]::WriteAllText((Join-Path $stage 'PACKAGE-MANIFEST.txt'), (($manifestLines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))

    return [pscustomobject]@{
        ExtraFwprep     = $extraFwprep
        Runtime         = $runtimeRel
        RuntimeTotal    = $runtimeTotal
        RuntimeExcluded = $runtimeExcluded
        Docs            = $docNames
        FwprepSha256    = $primaryFwprepHash
        FwprepBytes     = $primaryFwprepBytes
        FwprepSource    = $BuildFwprep
        ToolsFwprepSha  = $outFwprepHash
        ToolsFwprepSize = $outFwprepBytes
    }
}

function New-PackageZip {
    param([Parameter(Mandatory = $true)]$Info)

    $suffix = $Info.Rid -replace '^win-', ''
    $zipName = "iDroid-Windows-$Version-$suffix.zip"
    $zipPath = Join-Path $DistDir $zipName
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }

    # Build entries by hand with forward-slash relative paths. Windows PowerShell's
    # ZipFile.CreateFromDirectory writes backslashes into entry names, which is not the ZIP
    # convention and breaks extraction on non-Windows tools.
    $stageRoot = (Resolve-Path -LiteralPath $Info.PublishDir).Path
    $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in @(Get-ChildItem -LiteralPath $stageRoot -Recurse -File | Sort-Object FullName)) {
            $rel = $file.FullName.Substring($stageRoot.Length + 1).Replace('\', '/')
            $entry = $archive.CreateEntry($rel, [System.IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime = [System.DateTimeOffset]$file.LastWriteTime
            $entryStream = $entry.Open()
            try {
                $fileStream = [System.IO.File]::OpenRead($file.FullName)
                try { $fileStream.CopyTo($entryStream) }
                finally { $fileStream.Dispose() }
            }
            finally { $entryStream.Dispose() }
        }
    }
    finally {
        $archive.Dispose()
    }

    return [pscustomobject]@{
        Path   = $zipPath
        Name   = $zipName
        Bytes  = (Get-Item -LiteralPath $zipPath).Length
        Sha256 = Get-Sha256 $zipPath
    }
}

function Test-Package {
    param(
        [Parameter(Mandatory = $true)]$Info,
        [Parameter(Mandatory = $true)]$Zip
    )

    $result = [ordered]@{
        Rid         = $Info.Rid
        Zip         = $Zip.Name
        Entries     = @()
        Machine     = ''
        MachineName = ''
        Mode        = $Info.Mode
        SelfTest    = 'not run (non-x64 host cannot execute this package)'
        Fwprep      = 'not run (non-x64 host cannot execute this package)'
        Notes       = @()
    }

    $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('idroid-win-verify-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    try {
        [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip.Path, $tempRoot)
        $extracted = Get-ChildItem -LiteralPath $tempRoot -Recurse -File
        $result.Entries = @($extracted | ForEach-Object {
                $_.FullName.Substring($tempRoot.Length + 1).Replace('\', '/')
            } | Sort-Object)

        foreach ($required in @('iDroidWin.exe', 'fwprep.exe', 'README-WINDOWS.txt', 'LICENSE', 'idroid.ico', 'PACKAGE-MANIFEST.txt')) {
            if (-not (Test-Path -LiteralPath (Join-Path $tempRoot $required))) {
                throw "Package $($Zip.Name) is missing required entry '$required'"
            }
        }

        $exe = Join-Path $tempRoot 'iDroidWin.exe'
        $machine = Get-PeMachine $exe
        if ($null -eq $machine) { throw "iDroidWin.exe in $($Zip.Name) is not a PE image" }
        $result.Machine = ('0x{0:X4}' -f $machine)
        $result.MachineName = Get-MachineName $machine
        $expectedMachine = if ($Info.Rid -eq 'win-arm64') { 0xAA64 } else { 0x8664 }
        if ($machine -ne $expectedMachine) {
            throw "iDroidWin.exe in $($Zip.Name) has PE machine $($result.Machine) ($($result.MachineName)); expected $(('0x{0:X4}' -f $expectedMachine))"
        }

        $fwprepMachine = Get-PeMachine (Join-Path $tempRoot 'fwprep.exe')
        if ($fwprepMachine -ne 0x8664) {
            throw "fwprep.exe in $($Zip.Name) is not x64 (machine 0x$('{0:X4}' -f $fwprepMachine))"
        }

        if ($Info.SelfContained) {
            if ((Get-Item -LiteralPath $exe).Length -lt 20MB) {
                throw "Self-contained package launcher is only $((Get-Item -LiteralPath $exe).Length) bytes; single-file bundling looks wrong."
            }
        }

        $readmeText = Get-Content -LiteralPath (Join-Path $tempRoot 'README-WINDOWS.txt') -Raw
        if ($readmeText -notmatch 'iOS boot depends on the runtime') {
            throw "README-WINDOWS.txt in $($Zip.Name) does not state the runtime dependency honestly."
        }
        if ($Info.Rid -eq 'win-arm64') {
            if ($readmeText -notmatch 'x64 emulation') {
                throw "ARM64 README-WINDOWS.txt does not explain the x64 fwprep emulation note."
            }
            $result.Notes += 'ARM64 launcher verified as native arm64 PE; fwprep.exe verified as x64; README documents x64 emulation.'
        }
        else {
            # The only execution evidence that matters: run the shipped binary from the zip.
            $selftestOut = Join-Path $tempRoot 'selftest-result.txt'
            if (Test-Path -LiteralPath $selftestOut) { Remove-Item -LiteralPath $selftestOut -Force }
            Write-Step "Running extracted x64 launcher self-test"
            $proc = Start-Process -FilePath $exe -ArgumentList '--selftest' -Wait -PassThru
            $exitCode = $proc.ExitCode
            if (-not (Test-Path -LiteralPath $selftestOut)) {
                throw "iDroidWin.exe --selftest produced no selftest-result.txt (exit $exitCode)"
            }
            $selftestText = Get-Content -LiteralPath $selftestOut -Raw
            $trimmed = $selftestText.TrimEnd()
            if ($exitCode -ne 0 -or -not $trimmed.EndsWith('PASS')) {
                throw "Self-test FAILED: exit=$exitCode result:`n$selftestText"
            }
            $result.SelfTest = 'PASS (exit 0) from the extracted x64 zip'
            $result['SelfTestText'] = $selftestText

            Write-Step "Running extracted fwprep.exe usage check"
            $fwOut = Join-Path $tempRoot 'fwprep.stdout.txt'
            $fwErr = Join-Path $tempRoot 'fwprep.stderr.txt'
            $fw = Start-Process -FilePath (Join-Path $tempRoot 'fwprep.exe') -NoNewWindow -Wait -PassThru `
                -RedirectStandardOutput $fwOut -RedirectStandardError $fwErr
            $usage = (Get-Content -LiteralPath $fwOut -Raw -ErrorAction SilentlyContinue) +
                (Get-Content -LiteralPath $fwErr -Raw -ErrorAction SilentlyContinue)
            if ($null -eq $usage) { $usage = '' }
            if ($fw.ExitCode -ne 2 -or $usage -notmatch 'usage: fwprep') {
                throw "fwprep usage check failed: exit=$($fw.ExitCode) output:`n$usage"
            }
            $result.Fwprep = 'usage printed, exit 2 (as expected) from the extracted x64 zip'
            $result['FwprepText'] = $usage
        }
    }
    finally {
        Remove-SafeDirectory -Path $tempRoot -AllowedPrefix ([System.IO.Path]::GetTempPath())
    }
    return [pscustomobject]$result
}

function Write-ReleaseNotes {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$Packages,
        [Parameter(Mandatory = $true)][hashtable]$VerifyResults,
        [string[]]$FallbackNotes = @()
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("iDroid for Windows $Version -- release evidence")
    $lines.Add('=' * 72)
    $lines.Add("generated_utc : $((Get-Date).ToUniversalTime().ToString('o'))")
    $lines.Add("host_os       : $([System.Runtime.InteropServices.RuntimeInformation]::OSDescription)")
    $lines.Add("host_arch     : $($env:PROCESSOR_ARCHITECTURE)")
    $lines.Add("dotnet_sdk    : $(try { (& $Dotnet --version 2>$null).Trim() } catch { 'unknown' })")
    $lines.Add("repo_root     : $RepoRoot")
    $lines.Add("version       : $Version")
    $lines.Add('')
    $lines.Add('PACKAGES')
    foreach ($p in $Packages) {
        $lines.Add("  dist/$($p.Zip.Name)")
        $lines.Add("    bytes  : $($p.Zip.Bytes)")
        $lines.Add("    sha256 : $($p.Zip.Sha256)")
        $lines.Add("    mode   : $($p.Info.Mode)")
        $lines.Add("    launcher_sha256 : $(Get-Sha256 (Join-Path $p.Info.PublishDir 'iDroidWin.exe'))")
        $lines.Add("    fwprep_sha256   : $($p.Payload.FwprepSha256)")
        $lines.Add('')
    }
    $lines.Add('PACKAGE CONTENTS')
    foreach ($p in $Packages) {
        $stageFull = (Resolve-Path -LiteralPath $p.Info.PublishDir).Path
        $lines.Add("  [$($p.Zip.Name)]")
        Get-ChildItem -LiteralPath $stageFull -Recurse -File | Sort-Object FullName | ForEach-Object {
            $rel = $_.FullName.Substring($stageFull.Length + 1).Replace('\', '/')
            $lines.Add(("    {0,-46} {1,12} bytes" -f $rel, $_.Length))
        }
        $lines.Add('')
    }
    $lines.Add('PUBLISH COMMANDS')
    foreach ($p in $Packages) {
        $lines.Add("  [$($p.Info.Rid)] mode=$($p.Info.Mode)")
        $lines.Add("    $($p.Info.RestoreCommand)")
        $lines.Add("    $($p.Info.PublishCommand)")
        $lines.Add('')
    }
    if ($FallbackNotes.Count -gt 0) {
        $lines.Add('PUBLISH FALLBACKS')
        foreach ($n in $FallbackNotes) { $lines.Add("  - $n") }
        $lines.Add('')
    }
    $first = $Packages[0]
    $lines.Add('EXTERNAL PAYLOAD PROVENANCE')
    $lines.Add("  fwprep primary : build/fwprep.exe (snapshotted to windows/package/obj/payload/fwprep.exe)")
    $lines.Add("                   bytes=$($first.Payload.FwprepBytes) sha256=$($first.Payload.FwprepSha256)")
    if ($first.Payload.ExtraFwprep) {
        $lines.Add("  fwprep tools   : out/bin/fwprep.exe bundled as tools/fwprep.exe")
        $lines.Add("                   bytes=$($first.Payload.ToolsFwprepSize) sha256=$($first.Payload.ToolsFwprepSha)")
    }
    else {
        $lines.Add('  fwprep tools   : no differing out/bin/fwprep.exe was present; not duplicated')
    }
    $lines.Add('  Both architecture zips use the same snapshotted fwprep bytes.')
    $lines.Add('')
    $lines.Add('RUNTIME SCRIPT SNAPSHOT')
    $lines.Add("  runtime/ files seen at snapshot : $($first.Payload.RuntimeTotal)")
    $lines.Add("  portable scripts included       : $(@($first.Payload.Runtime).Count) file(s)")
    $lines.Add("  excluded (vendor/cache/log/bin) : $($first.Payload.RuntimeExcluded)")
    foreach ($rel in $first.Payload.Runtime) { $lines.Add("    runtime/$rel") }
    $lines.Add('')
    $lines.Add('VERIFICATION (from the extracted zip, not the build tree)')
    foreach ($key in @('win-x64', 'win-arm64')) {
        if (-not $VerifyResults.ContainsKey($key)) { continue }
        $v = $VerifyResults[$key]
        $lines.Add("  [$($v.Zip)]")
        $lines.Add("    launcher_pe_machine : $($v.Machine) ($($v.MachineName))")
        if ($v.Rid -eq 'win-x64') {
            $lines.Add('    selftest command    : iDroidWin.exe --selftest')
            $lines.Add('    selftest expected   : exit 0 and selftest-result.txt ending in PASS')
        }
        $lines.Add("    selftest            : $($v.SelfTest)")
        if ($v.Rid -eq 'win-x64') {
            $lines.Add('    fwprep command      : fwprep.exe (no arguments)')
            $lines.Add('    fwprep expected     : usage text, exit 2')
        }
        $lines.Add("    fwprep              : $($v.Fwprep)")
        if ($v.PSObject.Properties.Name -contains 'SelfTestText') {
            $lines.Add('    selftest-result.txt:')
            foreach ($l in ($v.SelfTestText -split "`r?`n")) { $lines.Add("      $l") }
        }
        if ($v.PSObject.Properties.Name -contains 'FwprepText') {
            $lines.Add('    fwprep output (first lines):')
            ($v.FwprepText -split "`r?`n" | Select-Object -First 4) | ForEach-Object { $lines.Add("      $_") }
        }
        $lines.Add("    entries             : $($v.Entries.Count)")
        $lines.Add('')
    }
    $lines.Add('BLOCKERS / LIMITATIONS (read before calling this a full release)')
    $lines.Add('- Launcher + panel protocol: tested. iOS boot is NOT tested and cannot be tested')
    $lines.Add('  from this package alone: the Linux/ARM64 runtime layer is a separate deliverable.')
    if (Test-Path -LiteralPath $RuntimeDir) {
        $lines.Add('- runtime/ scripts were present and the portable scripts are bundled (see package')
        $lines.Add('  contents). QEMU/MSYS2 vendor payloads, OCI caches, images and logs are excluded;')
        $lines.Add('  this is a development snapshot, not a verified runtime distribution.')
    }
    else {
        $lines.Add('- runtime/ was absent at packaging time, so no runtime scripts are bundled and')
        $lines.Add('  iOS boot cannot work from this zip alone.')
    }
    $missingDocs = @()
    foreach ($docName in @('USER_GUIDE.md', 'WINDOWS_DEPLOY.md', 'KNOWN_ISSUES_WINDOWS.md')) {
        if (-not (Test-Path -LiteralPath (Join-Path $DocsDir $docName))) { $missingDocs += $docName }
    }
    if ($missingDocs.Count -gt 0) {
        $lines.Add("- Not present at packaging time: docs/$($missingDocs -join ', docs/').")
    }
    $lines.Add('- fwprep.exe is x64 only. No native arm64 fwprep exists in this release; the')
    $lines.Add('  arm64 package relies on Windows 11 ARM64 x64 emulation for that tool.')
    $lines.Add('- Self-contained runtime packs (Microsoft.NETCore.App.Runtime /')
    $lines.Add('  Microsoft.WindowsDesktop.App.Runtime) restore from nuget.org. Restore timings and')
    $lines.Add('  results are captured in windows/package/obj/logs/.')
    $lines.Add('- No iOS firmware is downloaded or bundled; firmware preparation is user-driven.')
    $lines.Add('- The icon is not embedded in the exe (csproj ownership is separate); idroid.ico is')
    $lines.Add('  shipped as an asset, see README-WINDOWS.txt.')
    $lines.Add('')
    $lines.Add('REPRODUCE')
    $lines.Add('  pwsh -File windows/package/publish.ps1')
    $lines.Add('  (optionally -Rid win-x64 or -SkipPublish; see windows/package/README.md)')
    $lines.Add('')
    $lines.Add('Source: https://github.com/tiann/iDroid (windows-port branch), GPL-3.0-or-later.')
    $text = ($lines -join "`r`n") + "`r`n"
    $path = Join-Path $DistDir 'RELEASE.txt'
    [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

Write-Host "iDroid for Windows packaging" -ForegroundColor Green
Write-Note "repo: $RepoRoot"
Write-Note "package dir: $PackageDir"

$dotnetCmd = Get-Command $Dotnet -ErrorAction SilentlyContinue
if (-not $dotnetCmd) { throw "dotnet not found on PATH (looked for '$Dotnet')." }
if (-not (Test-Path -LiteralPath $Csproj)) { throw "Launcher project not found: $Csproj" }
if (-not (Test-Path -LiteralPath $IconPath)) {
    throw "Icon asset missing: $IconPath (run: python windows/package/make_icon.py)"
}
if (-not (Test-Path -LiteralPath $BuildFwprep)) {
    throw "fwprep.exe missing: $BuildFwprep (build it before packaging)"
}

if (-not $Version) {
    $versionMatch = Select-String -LiteralPath $Csproj -Pattern '<Version>([^<]+)</Version>'
    if ($versionMatch) { $Version = $versionMatch.Matches[0].Groups[1].Value } else { $Version = '0.1.0' }
}
Write-Note "version: $Version"

New-Item -ItemType Directory -Force -Path $ObjRoot, $StageRoot, $DistDir, $LogDir, $PayloadSnapshotDir | Out-Null

# Snapshot external payloads once so every architecture in this run receives the same bytes.
if (Test-Path -LiteralPath $FwprepSnapshot) { Remove-Item -LiteralPath $FwprepSnapshot -Force }
Copy-Item -LiteralPath $BuildFwprep -Destination $FwprepSnapshot -Force
if (Test-Path -LiteralPath $OutFwprepSnapshot) { Remove-Item -LiteralPath $OutFwprepSnapshot -Force }
if (Test-Path -LiteralPath $OutBinFwprep) {
    Copy-Item -LiteralPath $OutBinFwprep -Destination $OutFwprepSnapshot -Force
}
Write-Note "fwprep snapshot: $(Get-Sha256 $FwprepSnapshot) ($((Get-Item -LiteralPath $FwprepSnapshot).Length) bytes) from build/fwprep.exe"

$script:RuntimeSnapshot = New-RuntimeSnapshot
Write-Note ("runtime snapshot: {0} script(s) included of {1} runtime files ({2} excluded)" -f `
        @($script:RuntimeSnapshot.files_included).Count, $script:RuntimeSnapshot.files_seen, $script:RuntimeSnapshot.files_excluded)

$packages = New-Object System.Collections.ArrayList
$verifyResults = @{}
$fallbackNotes = New-Object System.Collections.Generic.List[string]

foreach ($ridName in $Rid) {
    Write-Step "Preparing $ridName"

    $info = $null
    if ($SkipPublish) {
        $info = Get-PublishInfo -RidName $ridName
        Write-Note "reusing staged publish: $($info.PublishDir) ($($info.Mode))"
    }
    else {
        try {
            $info = Publish-Launcher -RidName $ridName -SelfContained $true
        }
        catch {
            $selfContainedError = $_.Exception.Message
            if ($ridName -eq 'win-x64') {
                Write-Warning "Self-contained publish failed; trying framework-dependent fallback."
                Write-Note $selfContainedError
                $fallbackNotes.Add("win-x64 self-contained publish failed, framework-dependent fallback used. Error: $($selfContainedError -replace '\r?\n', ' ')")
                $info = Publish-Launcher -RidName $ridName -SelfContained $false
                $fallbackNotes.Add('win-x64 fallback must pass the extracted --selftest before the zip is accepted; that check runs below.')
            }
            else {
                Write-Warning "Self-contained publish failed for $ridName. No framework-dependent fallback is allowed for ARM64 because it cannot be executed on this host."
                throw "Package $ridName cannot be produced: $selfContainedError"
            }
        }
    }

    $payload = Add-PackagePayload -Info $info
    $zip = $null
    if (-not $NoZip) {
        $zip = New-PackageZip -Info $info
        Write-Note "zip: $($zip.Path) ($($zip.Bytes) bytes, sha256 $($zip.Sha256))"
        if (-not $SkipVerify) {
            $verification = Test-Package -Info $info -Zip $zip
            $verifyResults[$ridName] = $verification
            Write-Note "verification: selftest=$($verification.SelfTest); fwprep=$($verification.Fwprep)"
        }
    }

    $packages.Add([pscustomobject]@{
            Info    = $info
            Zip     = $zip
            Payload = $payload
        }) | Out-Null
}

if (-not $NoZip) {
    if (-not $SkipVerify -and -not $verifyResults.ContainsKey('win-x64')) {
        throw 'Verification was skipped for win-x64; refusing to write release notes for an unverified package.'
    }

    Write-Step 'Writing dist/RELEASE.txt and dist/SHA256SUMS.txt'
    $releasePath = Write-ReleaseNotes -Packages $packages -VerifyResults $verifyResults -FallbackNotes $fallbackNotes.ToArray()

    $sums = New-Object System.Collections.Generic.List[string]
    foreach ($p in $packages) {
        $sums.Add("$($p.Zip.Sha256) *$($p.Zip.Name)")
    }
    $sums.Add("$(Get-Sha256 $releasePath) *RELEASE.txt")
    [System.IO.File]::WriteAllText((Join-Path $DistDir 'SHA256SUMS.txt'), (($sums -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))

    Write-Step 'Release summary'
    foreach ($p in $packages) {
        Write-Host ("  {0}  {1,12:N0} bytes  {2}" -f $p.Zip.Name, $p.Zip.Bytes, $p.Zip.Sha256) -ForegroundColor White
    }
    Write-Host "  RELEASE.txt -> $releasePath" -ForegroundColor White
}
else {
    Write-Step 'Staging complete (-NoZip): no zips, no verification, no release notes.'
}

Write-Host ''
Write-Host 'Done.' -ForegroundColor Green
