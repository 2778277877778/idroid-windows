#!/usr/bin/env pwsh
# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
    Imports the iDroid arm64 Linux rootfs into WSL2 as a distribution.

.DESCRIPTION
    iDroid's ikernel is a static arm64 Linux program that needs a real Linux kernel
    (seccomp/SIGSYS, fork, mmap(MAP_FIXED), memfd, shared futex, prctl(PR_PAC_SET_ENABLED_KEYS),
    /proc). On ARM64 Windows, WSL2 runs arm64 Linux natively, so an imported arm64 rootfs is
    the recommended runtime. On x64 Windows WSL2 is x86_64: it cannot execute arm64 binaries
    without binfmt/qemu-user, and qemu-user breaks the svc/seccomp model (docs/PORTING_AUDIT.md
    section 1.6). This script therefore refuses to pretend on x64 and points at the QEMU
    system-emulation path instead.

    The script only inspects the machine and, when everything is in place, runs
    `wsl.exe --import`. It never enables Windows features, never installs WSL, never
    changes system settings and never touches an existing distribution unless -Replace
    is given explicitly.

    Exit codes:
      0  imported (or -DryRun: all prerequisites satisfied)
      1  unexpected error
      2  wrong host architecture (WSL2 here cannot run arm64 Linux)
      3  wsl.exe not found
      4  WSL not installed / not usable
      5  rootfs tarball missing or not a tarball
      6  import failed
      7  target distribution already exists
      8  prerequisite failed in -DryRun (see the [fail] lines)

.PARAMETER Distro
    WSL distribution name to create (default: iDroid).

.PARAMETER RootfsTar
    The tarball produced by runtime/wsl/extract-oci.py.
    Default: <repo>\dist\idroid-rootfs.tar.gz

.PARAMETER InstallDir
    Where WSL stores the distribution's ext4.vhdx.
    Default: %LOCALAPPDATA%\iDroidWin\wsl\<Distro>

.PARAMETER Version
    WSL filesystem version passed to --import (default 2; only 2 is supported by iDroid).

.PARAMETER DryRun
    Run every check, print the exact import command, change nothing.

.PARAMETER Replace
    If a distribution with this name already exists, unregister it first
    (destroys that distribution's data). Off by default.

.EXAMPLE
    pwsh -File runtime/wsl/setup.ps1 -DryRun

.EXAMPLE
    pwsh -File runtime/wsl/setup.ps1 -RootfsTar C:\idroid\idroid-rootfs.tar.gz
#>
[CmdletBinding()]
param(
    [string]$Distro = 'iDroid',
    [string]$RootfsTar = '',
    [string]$InstallDir = '',
    [ValidateSet(1, 2)][int]$Version = 2,
    [switch]$DryRun,
    [switch]$Replace
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ------------------------------------------------------------------ presentation

$script:Failures = New-Object System.Collections.Generic.List[string]
$script:Warnings = New-Object System.Collections.Generic.List[string]
$script:WslPath = $null

function Write-Head([string]$Text) {
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Write-Ok([string]$Text) {
    Write-Host "  [ok]   $Text" -ForegroundColor Green
}

function Write-Warn2([string]$Text) {
    $script:Warnings.Add($Text) | Out-Null
    Write-Host "  [warn] $Text" -ForegroundColor Yellow
}

function Write-Fail([string]$Text) {
    $script:Failures.Add($Text) | Out-Null
    Write-Host "  [fail] $Text" -ForegroundColor Red
}

function Write-Info([string]$Text) {
    Write-Host "         $Text" -ForegroundColor DarkGray
}

function ConvertFrom-WslBytes {
    <# wsl.exe writes UTF-16LE when its stdout/stderr are redirected. Decode accordingly. #>
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return '' }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return [Text.Encoding]::Unicode.GetString($Bytes, 2, $Bytes.Length - 2)
    }
    $limit = [Math]::Min($Bytes.Length - 1, 400)
    $nulOdd = 0
    $nulEven = 0
    for ($i = 0; $i -le $limit; $i++) {
        if ($Bytes[$i] -eq 0) {
            if ($i % 2 -eq 1) { $nulOdd++ } else { $nulEven++ }
        }
    }
    if ($nulOdd -ge 4 -and $nulOdd -gt $nulEven) {
        return [Text.Encoding]::Unicode.GetString($Bytes)
    }
    return [Text.Encoding]::UTF8.GetString($Bytes)
}

function Quote-Argument([string]$Value) {
    if ($null -eq $Value) { return '""' }
    if ($Value -notmatch '[\s"]' -and $Value.Length -gt 0) { return $Value }
    $quoted = $Value -replace '(\\*)"', '$1$1\"'
    $quoted = $quoted -replace '(\\+)$', '$1$1'
    return '"' + $quoted + '"'
}

function Invoke-Wsl {
    <# Runs wsl.exe, decodes its UTF-16 output, and returns exit code + text. Never throws
       for a non-zero exit: callers decide whether that is expected. #>
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [int]$TimeoutSeconds = 120
    )
    $outFile = [IO.Path]::GetTempFileName()
    $errFile = [IO.Path]::GetTempFileName()
    $outStream = $null
    $errStream = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:WslPath
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.Arguments = ($Arguments | ForEach-Object { Quote-Argument $_ }) -join ' '
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        if (-not $proc.Start()) {
            throw "cannot start $($script:WslPath)"
        }
        $outStream = [IO.File]::Create($outFile)
        $errStream = [IO.File]::Create($errFile)
        $stdoutTask = $proc.StandardOutput.BaseStream.CopyToAsync($outStream)
        $stderrTask = $proc.StandardError.BaseStream.CopyToAsync($errStream)
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill() } catch { }
            try { $stdoutTask.Wait(3000) | Out-Null } catch { }
            try { $stderrTask.Wait(3000) | Out-Null } catch { }
            try { $outStream.Dispose() } catch { }
            try { $errStream.Dispose() } catch { }
            $outStream = $null
            $errStream = $null
            return [pscustomobject]@{
                ExitCode  = 124
                StdOut    = ConvertFrom-WslBytes ([IO.File]::ReadAllBytes($outFile))
                StdErr    = "timed out after ${TimeoutSeconds}s"
                TimedOut  = $true
            }
        }
        try { $stdoutTask.Wait(5000) | Out-Null } catch { }
        try { $stderrTask.Wait(5000) | Out-Null } catch { }
        # Close our own handles before reading, so buffered bytes reach the file.
        try { $outStream.Dispose() } catch { }
        try { $errStream.Dispose() } catch { }
        $outStream = $null
        $errStream = $null
        $stdout = ConvertFrom-WslBytes ([IO.File]::ReadAllBytes($outFile))
        $stderr = ConvertFrom-WslBytes ([IO.File]::ReadAllBytes($errFile))
        return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $stdout; StdErr = $stderr; TimedOut = $false }
    } finally {
        if ($outStream) { try { $outStream.Dispose() } catch { } }
        if ($errStream) { try { $errStream.Dispose() } catch { } }
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-WslPath {
    <# C:\a\b -> /mnt/c/a/b (default WSL automount). Returns $null for paths it cannot map. #>
    param([string]$WindowsPath)
    $full = [IO.Path]::GetFullPath($WindowsPath)
    if ($full -notmatch '^([A-Za-z]):\\(.*)$') { return $null }
    $drive = $Matches[1].ToLowerInvariant()
    $rest = $Matches[2] -replace '\\', '/'
    return "/mnt/$drive/$rest"
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Get-Architecture {
    <# RuntimeInformation works on Windows PowerShell 5.1 and PowerShell 7+. #>
    try {
        $arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
        switch ("$arch") {
            'Arm64' { return 'Arm64' }
            'X64'   { return 'X64' }
            'X86'   { return 'X86' }
            default { return "$arch" }
        }
    } catch {
        $envArch = $env:PROCESSOR_ARCHITECTURE
        if ($envArch) {
            switch ($envArch.ToUpperInvariant()) {
                'ARM64' { return 'Arm64' }
                'AMD64' { return 'X64' }
                'X86'   { return 'X86' }
                default { return $envArch }
            }
        }
        return 'Unknown'
    }
}

function Get-FreeSpaceGB([string]$Path) {
    try {
        $full = [IO.Path]::GetFullPath($Path)
        $probe = $full
        while ($probe -and -not (Test-Path -LiteralPath $probe)) {
            $parent = Split-Path -Parent $probe
            if (-not $parent -or $parent -eq $probe) { break }
            $probe = $parent
        }
        if (-not $probe) { $probe = $full }
        $root = [IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $probe).Path)
        $di = New-Object System.IO.DriveInfo($root)
        return [Math]::Round($di.AvailableFreeSpace / 1GB, 1)
    } catch {
        return $null
    }
}

function Get-TotalRamGB {
    try {
        $bytes = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
        return [Math]::Round($bytes / 1GB, 1)
    } catch {
        try {
            $bytes = (Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop |
                Measure-Object -Property Capacity -Sum).Sum
            return [Math]::Round($bytes / 1GB, 1)
        } catch {
            return $null
        }
    }
}

function Get-RepoRoot {
    # runtime/wsl/setup.ps1 -> repository root (the directory that holds docs/, src/, runtime/)
    return (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
}

function Format-Bytes([long]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes bytes"
}

# ------------------------------------------------------------------------ main

Write-Host 'iDroid WSL2 runtime setup' -ForegroundColor White
Write-Host '-------------------------' -ForegroundColor DarkGray
if ($DryRun) { Write-Info 'dry run: no import will be performed' }

$repoRoot = Get-RepoRoot
if (-not $RootfsTar) {
    # Preferred locations, in order: what extract-oci.py writes by default, then dist/.
    $outDir = Join-Path (Join-Path $repoRoot 'runtime') 'wsl'
    $outDir = Join-Path $outDir 'out'
    $candidates = @(
        (Join-Path $outDir 'idroid-rootfs.tar'),
        (Join-Path $outDir 'idroid-rootfs.tar.gz'),
        (Join-Path (Join-Path $repoRoot 'dist') 'idroid-rootfs.tar'),
        (Join-Path (Join-Path $repoRoot 'dist') 'idroid-rootfs.tar.gz')
    )
    $RootfsTar = $candidates[0]
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $RootfsTar = $candidate; break }
    }
}
if (-not $InstallDir) { $InstallDir = Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'iDroidWin') 'wsl') $Distro }

Write-Head 'Host'
$arch = Get-Architecture
$os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
$osName = if ($os) { "$($os.Caption) build $($os.BuildNumber)" } else { [Environment]::OSVersion.VersionString }
Write-Info "OS:    $osName"
Write-Info "arch:  $arch"
Write-Info "admin: $(Test-IsAdmin)"

$ramGB = Get-TotalRamGB
if ($null -ne $ramGB) {
    Write-Info "RAM:   $ramGB GiB"
    if ($ramGB -lt 8) {
        Write-Warn2 "only $ramGB GiB of RAM: ikernel maps an 8 GiB shared arena, so a boot will be slow or fail. 8 GiB is the documented minimum, 16 GiB is comfortable."
    } else {
        Write-Ok "RAM $ramGB GiB (ikernel needs >= 8 GiB)"
    }
} else {
    Write-Warn2 'could not read installed RAM (Get-CimInstance unavailable); cannot verify the 8 GiB minimum'
}

Write-Head 'Architecture'
if ($arch -ne 'Arm64') {
    Write-Fail "host architecture is $arch, not Arm64"
    Write-Host ''
    Write-Host '  WSL2 on x64 Windows runs an x86_64 Linux kernel and x86_64 userland.' -ForegroundColor Yellow
    Write-Host '  The iDroid rootfs and ikernel are arm64 Linux ELF binaries; they cannot execute' -ForegroundColor Yellow
    Write-Host '  there. Running them under qemu-user is not a workaround: QEMU decodes the guest' -ForegroundColor Yellow
    Write-Host '  svc itself, so seccomp sees QEMU''s instruction pointer, and' -ForegroundColor Yellow
    Write-Host '  prctl(PR_PAC_SET_ENABLED_KEYS)/fork//proc semantics no longer line up with what' -ForegroundColor Yellow
    Write-Host '  ikernel expects (docs/PORTING_AUDIT.md sections 1 and 3.2).' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  On this machine the supported runtime is full-system ARM64 emulation:' -ForegroundColor Yellow
    Write-Host '    QEMU (qemu-system-aarch64, -M virt -cpu max) running a real arm64 Linux' -ForegroundColor Yellow
    Write-Host '    kernel, as described in docs/WINDOWS_ARCHITECTURE.md section 4.2 (E2).' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  Nothing was changed. This script did not enable features or install WSL.' -ForegroundColor DarkGray
    exit 2
}
Write-Ok 'host is ARM64: WSL2 runs arm64 Linux natively, with no instruction translation'

Write-Head 'WSL2'
$wslCmd = Get-Command -Name wsl.exe -ErrorAction SilentlyContinue
if (-not $wslCmd) {
    $wslCmd = Get-Command -Name wsl -ErrorAction SilentlyContinue
}
if (-not $wslCmd) {
    Write-Fail 'wsl.exe was not found on PATH'
    Write-Info 'WSL is a Windows optional feature; install it manually from an elevated prompt:'
    Write-Info '  wsl --install --no-distribution   (then reboot if asked)'
    Write-Info 'This script does not install WSL or enable Windows features on your behalf.'
    exit 3
}
$script:WslPath = $wslCmd.Source
Write-Info "wsl.exe: $($script:WslPath)"

$status = Invoke-Wsl -Arguments @('--status') -TimeoutSeconds 60
$statusText = (($status.StdOut + "`n" + $status.StdErr) -replace "`0", '').Trim()
if ($status.ExitCode -ne 0) {
    Write-Fail "wsl.exe --status failed (exit $($status.ExitCode)): $statusText"
    if ($statusText -match 'wsl\.exe --install|not installed|optional component') {
        Write-Info 'WSL2 is not installed. From an elevated prompt run:'
        Write-Info '  wsl --install --no-distribution'
        Write-Info 'then reboot if Windows asks. Importing the iDroid rootfs needs that step first.'
    }
    Write-Info 'This script does not enable Windows features, install WSL, or modify the system.'
    exit 4
}

$wslVersionText = $null
$ver = Invoke-Wsl -Arguments @('--version') -TimeoutSeconds 60
if ($ver.ExitCode -eq 0) {
    $wslVersionText = (($ver.StdOut + "`n" + $ver.StdErr) -replace "`0", '').Trim()
    $versionLine = ($wslVersionText -split "`r?`n" | Where-Object { $_ -match '^WSL' } | Select-Object -First 1)
    if (-not $versionLine) {
        $versionLine = ($wslVersionText -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    }
    if ($versionLine) { Write-Ok "WSL: $($versionLine.Trim())" }
    $kernelLine = ($wslVersionText -split "`r?`n" | Where-Object { $_ -match '^Kernel' } | Select-Object -First 1)
    if ($kernelLine) { Write-Info $kernelLine.Trim() }
    $storeLine = ($wslVersionText -split "`r?`n" | Where-Object { $_ -match 'WSLg|Windows version' } | Select-Object -First 2)
    foreach ($line in $storeLine) { Write-Info $line.Trim() }
    $parsed = $null
    if ($versionLine -match '(\d+)\.(\d+)\.(\d+)') {
        $parsed = [version]("{0}.{1}.{2}" -f $Matches[1], $Matches[2], $Matches[3])
    }
    if ($parsed -and $parsed -lt [version]'2.0.0') {
        Write-Warn2 "WSL $parsed is old; --import with --version 2 works, but updating (wsl --update) is recommended"
    }
} else {
    Write-Warn2 "wsl.exe --version failed (exit $($ver.ExitCode)); this is a Windows build where --version is unavailable. Treating --status as the WSL presence signal."
}

$list = Invoke-Wsl -Arguments @('--list', '--quiet') -TimeoutSeconds 60
$listText = (($list.StdOut + "`n" + $list.StdErr) -replace "`0", '').Trim()
$existing = @()
if ($list.ExitCode -eq 0) {
    # --quiet prints one distribution name per line, with no localized header.
    $existing = @($listText -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    Write-Ok ("WSL is installed; {0} distribution(s) registered: {1}" -f $existing.Count,
        ($(if ($existing.Count) { $existing -join ', ' } else { '(none)' })))
} else {
    Write-Fail "wsl.exe --list --quiet failed (exit $($list.ExitCode)): $listText"
    exit 4
}

if ($existing -contains $Distro) {
    if ($Replace) {
        Write-Warn2 "distribution '$Distro' exists and -Replace was given: it will be unregistered first"
    } else {
        Write-Fail "a WSL distribution named '$Distro' already exists"
        Write-Info 'Use -Replace to delete and re-import it, or -Distro <otherName>.'
        Write-Info "  wsl --unregister $Distro     # destroys that distribution's files"
        exit 7
    }
}

# --------------------------------------------------------------- rootfs tarball

Write-Head 'Rootfs tarball'
$tarFull = $RootfsTar
if (-not [IO.Path]::IsPathRooted($tarFull)) {
    $tarFull = [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $tarFull))
}
Write-Info "tarball:  $tarFull"
if (-not (Test-Path -LiteralPath $tarFull -PathType Leaf)) {
    Write-Fail "rootfs tarball not found: $tarFull"
    Write-Info 'Build it with:'
    Write-Info '  python runtime/wsl/extract-oci.py --out runtime/wsl/out/rootfs --tar runtime/wsl/out/idroid-rootfs.tar'
    Write-Info '(or --tar-gz for a compressed one; both are accepted by wsl --import)'
    exit 5
}
$tarItem = Get-Item -LiteralPath $tarFull
Write-Ok "found $(Format-Bytes $tarItem.Length) ($($tarItem.Name))"
if ($tarItem.Length -lt 16MB) {
    Write-Warn2 'this tarball is much smaller than the expected ~60 MiB rootfs; is it complete?'
}
$stream = [IO.File]::OpenRead($tarFull)
try {
    $magic = New-Object byte[] 4
    $read = $stream.Read($magic, 0, 4)
    $stream.Position = 257
    $ustar = New-Object byte[] 8
    $read2 = $stream.Read($ustar, 0, 8)
} finally {
    $stream.Dispose()
}
if ($read -ge 2 -and $magic[0] -eq 0x1F -and $magic[1] -eq 0x8B) {
    Write-Ok 'header looks like a gzip-compressed tarball (1f 8b)'
    $tarOptionText = 'tar.gz'
} elseif ($read2 -ge 8 -and [Text.Encoding]::ASCII.GetString($ustar, 0, 5) -eq 'ustar') {
    Write-Ok 'header looks like an uncompressed tar (ustar at offset 257)'
    $tarOptionText = 'tar'
} else {
    Write-Fail 'this is neither a gzip stream nor a tar archive; refusing to import it'
    Write-Info 'Re-create it with runtime/wsl/extract-oci.py (--tar-gz or --tar).'
    exit 5
}

# ---------------------------------------------------------------- install dir

Write-Head 'Install location'
$installFull = $InstallDir
if (-not [IO.Path]::IsPathRooted($installFull)) {
    $installFull = [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $installFull))
}
Write-Info "directory: $installFull"
if ($installFull.StartsWith('\\')) {
    Write-Fail 'the install location is a UNC/network path; WSL stores its ext4.vhdx on a local volume'
    exit 5
}
$rootPath = [IO.Path]::GetPathRoot($installFull)
if ($rootPath) {
    $driveType = $null
    try { $driveType = (New-Object System.IO.DriveInfo($rootPath)).DriveType } catch { }
    if ($driveType -and "$driveType" -eq 'Network') {
        Write-Fail "drive $rootPath is a network drive; WSL needs a local volume"
        exit 5
    }
}
$freeGB = Get-FreeSpaceGB $installFull
if ($null -ne $freeGB) {
    Write-Info "free space on $rootPath : $freeGB GiB"
    # The import itself needs roughly twice the tarball size (tar -> ext4.vhdx); a real
    # boot additionally needs the ~11 GB firmware and a ~28 GB unpacked root, which
    # PORTING_AUDIT.md section 6 puts at >= 50 GB.
    $importGB = [Math]::Ceiling(($tarItem.Length / 1GB) * 2) + 2
    if ($freeGB -lt $importGB) {
        Write-Fail "not enough free space to import: about $importGB GiB needed, $freeGB GiB free on $rootPath"
        exit 5
    }
    if ($freeGB -lt 50) {
        Write-Warn2 "only $freeGB GiB free: the import fits, but a real boot also needs the ~11 GB firmware and a ~28 GB unpacked root (50 GB is the documented minimum)"
    } else {
        Write-Ok "free space $freeGB GiB covers the VHDX, the firmware and the unpacked root"
    }
} else {
    Write-Warn2 "could not determine free space for $rootPath"
}

# ------------------------------------------------------------------ import

$importArgs = @('--import', $Distro, $installFull, $tarFull, '--version', "$Version")
$importCommand = "wsl.exe " + (($importArgs | ForEach-Object { Quote-Argument $_ }) -join ' ')

Write-Head 'Plan'
Write-Info "distro:      $Distro"
Write-Info "filesystem:  WSL$Version"
Write-Info "rootfs tar:  $tarFull ($tarOptionText)"
Write-Info "install dir: $installFull"
Write-Info "command:     $importCommand"
Write-Info "helpers:     runtime/wsl/{run.sh,probe.sh} -> /opt/idroid/{idroid-run,idroid-probe}"
if ($Warnings.Count -gt 0) {
    Write-Head 'Warnings'
    foreach ($w in $Warnings) { Write-Host "  [warn] $w" -ForegroundColor Yellow }
}
if ($Failures.Count -gt 0) {
    Write-Head 'Result'
    Write-Host "  $($Failures.Count) prerequisite(s) failed; nothing was imported." -ForegroundColor Red
    exit 8
}
if ($DryRun) {
    Write-Head 'Result'
    Write-Ok 'all prerequisites satisfied (dry run: nothing imported)'
    Write-Info 'Next: run without -DryRun to import, then boot with runtime/wsl/run.sh inside WSL:'
    Write-Info "  wsl -d $Distro -u root -e /bin/sh -c 'mkdir -p /data && /opt/idroid/idroid-run'"
    exit 0
}

Write-Head 'Importing'
if ($Replace -and ($existing -contains $Distro)) {
    $unreg = Invoke-Wsl -Arguments @('--unregister', $Distro) -TimeoutSeconds 600
    if ($unreg.ExitCode -ne 0) {
        Write-Fail "wsl --unregister $Distro failed (exit $($unreg.ExitCode)): $($unreg.StdErr.Trim())"
        exit 6
    }
    Write-Ok "unregistered the previous '$Distro'"
}
if (-not (Test-Path -LiteralPath $installFull)) {
    New-Item -ItemType Directory -Path $installFull -Force | Out-Null
    Write-Ok "created $installFull"
}
$started = Get-Date
$import = Invoke-Wsl -Arguments $importArgs -TimeoutSeconds 1800
$elapsed = [Math]::Round(((Get-Date) - $started).TotalSeconds, 1)
$importText = (($import.StdOut + "`n" + $import.StdErr) -replace "`0", '').Trim()
if ($importText) { Write-Info $importText }
if ($import.ExitCode -ne 0) {
    Write-Fail "wsl --import failed (exit $($import.ExitCode)) after $elapsed s"
    Write-Info 'Common causes: the tarball is not a tar archive, not enough disk space,'
    Write-Info 'or the install directory is on a network/removable volume.'
    exit 6
}
Write-Ok "import finished in $elapsed s"

function Invoke-Guest {
    <# Runs one shell command as root inside the distro and returns the decoded result. #>
    param([Parameter(Mandatory = $true)][string]$Command, [int]$TimeoutSeconds = 180)
    $args = @('-d', $Distro, '-u', 'root', '-e', '/bin/sh', '-c', $Command)
    return Invoke-Wsl -Arguments $args -TimeoutSeconds $TimeoutSeconds
}

Write-Head 'Verifying the imported distribution'
$checkFailed = $false
$uname = Invoke-Guest -Command 'uname -m'
$unameText = (($uname.StdOut + "`n" + $uname.StdErr) -replace "`0", '').Trim()
if ($unameText -eq 'aarch64') {
    Write-Ok "uname -m: $unameText"
} else {
    Write-Fail "uname -m: expected aarch64, got '$unameText' (exit $($uname.ExitCode))"
    $checkFailed = $true
}
$kernel = Invoke-Guest -Command 'uname -r'
Write-Ok ("kernel: " + ((($kernel.StdOut + $kernel.StdErr) -replace "`0", '').Trim()))

$uid = Invoke-Guest -Command 'id -u'
$uidText = (($uid.StdOut + $uid.StdErr) -replace "`0", '').Trim()
if ($uidText -eq '0') { Write-Ok 'running as uid 0 (root)' }
else { Write-Warn2 "default command runs as uid '$uidText'; iDroid expects root" }

$pageSize = Invoke-Guest -Command 'getconf PAGESIZE'
Write-Ok ("page size: " + ((($pageSize.StdOut + $pageSize.StdErr) -replace "`0", '').Trim()))

$binaries = Invoke-Guest -Command 'ls -l /usr/local/bin/ikernel /usr/local/bin/fwprep'
$binText = (($binaries.StdOut + "`n" + $binaries.StdErr) -replace "`0", '').Trim()
if ($binaries.ExitCode -eq 0) {
    Write-Ok 'ikernel and fwprep are present:'
    foreach ($line in ($binText -split "`r?`n")) { if ($line.Trim()) { Write-Info $line.Trim() } }
} else {
    Write-Fail "ikernel/fwprep missing in the imported rootfs: $binText"
    $checkFailed = $true
}

# --------------------------------------------------------- guest helper scripts

Write-Head 'Installing the guest entry points'
$scripts = @(
    @{ Source = (Join-Path $PSScriptRoot 'run.sh'); Dest = '/opt/idroid/idroid-run'; Mode = '755' },
    @{ Source = (Join-Path $PSScriptRoot 'probe.sh'); Dest = '/opt/idroid/idroid-probe'; Mode = '755' }
)
$scriptInstallOk = $true
$installCommands = New-Object System.Collections.Generic.List[string]
foreach ($item in $scripts) {
    if (-not (Test-Path -LiteralPath $item.Source -PathType Leaf)) {
        Write-Fail "missing $($item.Source) in this checkout"
        $scriptInstallOk = $false
        continue
    }
    $wslSource = ConvertTo-WslPath $item.Source
    if (-not $wslSource) {
        Write-Fail "cannot map $($item.Source) to a WSL path"
        $scriptInstallOk = $false
        continue
    }
    $cmd = "mkdir -p /opt/idroid && cp -f '$wslSource' '$($item.Dest)' && chmod $($item.Mode) '$($item.Dest)'"
    $installCommands.Add($cmd) | Out-Null
    $result = Invoke-Guest -Command $cmd
    $text = (($result.StdOut + "`n" + $result.StdErr) -replace "`0", '').Trim()
    if ($result.ExitCode -eq 0) {
        Write-Ok "$($item.Dest) <- $($item.Source)"
        if ($text) { Write-Info $text }
    } else {
        Write-Fail "could not install $($item.Dest): $text"
        $scriptInstallOk = $false
    }
}
if (-not $scriptInstallOk) {
    Write-Info 'You can copy them by hand from Windows, e.g.:'
    foreach ($cmd in $installCommands) { Write-Info "  wsl -d $Distro -u root -e /bin/sh -c `"$cmd`"" }
}

Write-Head 'Result'
if ($checkFailed) {
    Write-Fail "the imported distribution is not usable for iDroid"
    exit 6
}
Write-Ok "imported '$Distro' at $installFull"
if ($scriptInstallOk) {
    Write-Ok 'guest entry points installed: /opt/idroid/idroid-run, /opt/idroid/idroid-probe'
}
Write-Info ''
Write-Info 'This does NOT prove iDroid boots. Firmware still has to be downloaded and prepared'
Write-Info 'inside the distribution (about 11 GB of IPSW members, and ~28 GB unpacked root).'
Write-Info 'Next steps:'
Write-Info "  wsl -d $Distro -u root -e /bin/sh -c /opt/idroid/idroid-probe   # hard prerequisites (seccomp, LSE, PAC, memfd)"
Write-Info "  wsl -d $Distro -u root -e /bin/sh -c /opt/idroid/idroid-run    # prepare rootfs (fwprep install) then exec ikernel"
Write-Info "  panel frames: 127.0.0.1:27042 from Windows (WSL2 localhost forwarding), audio: 27043"
exit 0
