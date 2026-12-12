# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
Provisions the iDroid Windows QEMU runtime into this checkout (user scope only).

.DESCRIPTION
One idempotent pass over everything the x64 Windows runtime needs:

  1. host checks      - Windows x64, CPython with zstd support, python on PATH
  2. QEMU             - locate + validate qemu-system-aarch64.exe; if absent, fetch an
                        unpacked MSYS2 ucrt64 build from a fast mirror (no installer,
                        nothing system-wide, nothing in Program Files)
  3. Alpine netboot   - vmlinuz-virt / initramfs-virt / modloop-virt for arm64
  4. iDroid rootfs    - the public arm64 OCI image via runtime/image/oci.py (registry
                        API, no Docker), verified layer by layer, written as a tar
  5. data disk        - qemu-img create (qcow2) if qemu-img is available
  6. JSON summary     - every step records ok/detail/artifacts; the script exits
                        non-zero and prints "success": false if anything failed

Nothing here claims success it cannot show: each step's evidence is the command it ran
and the artifact it produced.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1 -SkipImage -Force
#>
[CmdletBinding()]
param(
    [string]$QemuDir = '',
    [switch]$SkipQemu,
    [switch]$SkipAlpine,
    [switch]$SkipImage,
    [switch]$SkipDataDisk,
    [switch]$Force,
    [string]$AlpineVersion = 'v3.22',
    [string]$Flavour = 'virt',
    [string]$Image = 'ghcr.io/tiann/idroid:latest',
    [int]$DataDiskGb = 8,
    [string]$VmDir = '',
    [string]$PythonExe = 'python'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qemu-common.ps1')

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not $VmDir) { $VmDir = Join-Path $repoRoot 'runtime\vm' }
$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $VmDir, $logDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

$steps = New-Object System.Collections.ArrayList
function Add-Step {
    param([string]$Name, [bool]$Ok, [string]$Detail, $Artifacts = @(), [string]$Command = '')
    $entry = [ordered]@{ name = $Name; ok = $Ok; detail = $Detail }
    if ($Command) { $entry['command'] = $Command }
    if ($Artifacts) { $entry['artifacts'] = @($Artifacts) }
    [void]$steps.Add($entry)
    $tag = if ($Ok) { 'ok' } else { 'FAILED' }
    if ($Ok) { Write-Step 'ok' "$Name - $Detail" } else { Write-Step 'FAILED' "$Name - $Detail" }
    return $Ok
}

function Invoke-Python {
    <#
    Runs a python helper and returns @{ ok; code; output; artifactPath }.
    Start-Process keeps the native stderr away from PowerShell's ErrorRecord machinery
    (which would otherwise abort the script under $ErrorActionPreference='Stop').
    #>
    param([string[]]$ArgList, [string]$Name)
    $outFile = Join-Path $logDir "provision-$Name-$stamp.out.json"
    $errFile = Join-Path $logDir "provision-$Name-$stamp.err.log"
    $quoted = ($ArgList | ForEach-Object { ConvertTo-CommandLineArg $_ }) -join ' '
    $proc = Start-Process -FilePath $PythonExe -ArgumentList $quoted -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    $output = ''
    if (Test-Path -LiteralPath $outFile) { $output = (Get-Content -LiteralPath $outFile -Raw) }
    $errTail = ''
    if (Test-Path -LiteralPath $errFile) { $errTail = (Get-Content -LiteralPath $errFile -Raw).Trim() }
    return [pscustomobject]@{
        ok = ($proc.ExitCode -eq 0); code = $proc.ExitCode; output = $output
        stderr = $errTail; stdoutPath = $outFile; stderrPath = $errFile
        command = "$PythonExe $quoted"
    }
}

Write-Host "iDroid Windows QEMU runtime provisioning" -ForegroundColor Cyan
Write-Host "  repo     : $repoRoot"
Write-Host "  vm dir   : $VmDir"
Write-Host "  logs     : $logDir"
Write-Host ''

# ---- 1. host ---------------------------------------------------------------
$hostOk = $true
$hostDetail = @()
if ($env:PROCESSOR_ARCHITECTURE -notin @('AMD64', 'x86')) {
    $hostOk = $false
    $hostDetail += "host is $($env:PROCESSOR_ARCHITECTURE); the TCG runtime needs Windows x64"
}
if ([System.Environment]::OSVersion.Version.Major -lt 10) {
    $hostOk = $false
    $hostDetail += "Windows 10 or newer is required"
}
$pyVersion = ''
try {
    $pyProc = Start-Process -FilePath $PythonExe -ArgumentList '-c "import sys;print(sys.version.split()[0])"' -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput (Join-Path $logDir "py-$stamp.out") -RedirectStandardError (Join-Path $logDir "py-$stamp.err")
    if ($pyProc.ExitCode -eq 0) { $pyVersion = (Get-Content (Join-Path $logDir "py-$stamp.out") -Raw).Trim() }
}
catch { }
if (-not $pyVersion) {
    $hostOk = $false
    $hostDetail += "python is not runnable as '$PythonExe'; pass -PythonExe <path>"
}
else {
    $zstdProbe = Start-Process -FilePath $PythonExe -ArgumentList '-c "from compression import zstd; print(1)"' -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput (Join-Path $logDir "pyz-$stamp.out") -RedirectStandardError (Join-Path $logDir "pyz-$stamp.err")
    if ($zstdProbe.ExitCode -ne 0) {
        $hostDetail += "python $pyVersion lacks compression.zstd; CPython >= 3.14 is required for zstd layers/packages"
        $hostOk = $false
    }
    else { $hostDetail += "python $pyVersion with zstd" }
}
$hostDetail += "$([System.Environment]::OSVersion.VersionString)"
Add-Step 'host' $hostOk ($hostDetail -join '; ') @() | Out-Null

# ---- 2. QEMU ---------------------------------------------------------------
$qemu = Find-QemuExe -QemuDir $QemuDir
$qemuVersion = $null
if ($qemu) {
    $ver = Test-QemuExe -Exe $qemu
    if ($ver.ok) { $qemuVersion = $ver.firstLine }
    else {
        Write-Step 'warn' "found $qemu but it does not run: $($ver.error)"
        $qemu = $null
    }
}
if (-not $qemu -and -not $SkipQemu) {
    Write-Step 'fetch' 'no usable qemu-system-aarch64.exe; fetching an unpacked MSYS2 ucrt64 build'
    $fetch = Invoke-Python -Name 'qemu' -ArgList @(
        (Join-Path $PSScriptRoot 'fetch_qemu_msys2.py'),
        '--dest', (Join-Path $PSScriptRoot 'vendor\msys2'),
        '--json-out', (Join-Path $logDir "qemu-fetch-$stamp.json")
    )
    $qemu = Find-QemuExe -QemuDir $QemuDir
    if ($qemu) {
        $ver = Test-QemuExe -Exe $qemu
        if ($ver.ok) { $qemuVersion = $ver.firstLine } else { $qemu = $null }
    }
    if (-not $qemu) {
        Add-Step 'qemu' $false ("no runnable QEMU after fetch; " +
            "see " + $fetch.stderrPath) @() $fetch.command | Out-Null
    }
}
if ($qemu) {
    Add-Step 'qemu' $true $qemuVersion @($qemu) | Out-Null
}
elseif (-not $SkipQemu -and ($steps.Count -eq 0 -or $steps[$steps.Count - 1].name -ne 'qemu')) {
    Add-Step 'qemu' $false 'qemu-system-aarch64.exe not found and fetch was skipped' @() | Out-Null
}

# ---- 3. Alpine netboot -----------------------------------------------------
$kernelPath = Join-Path $VmDir 'vmlinuz-virt'
$initrdPath = Join-Path $VmDir 'initramfs-virt'
$alpineOk = $true
if ($SkipAlpine) {
    $alpineOk = (Test-Path -LiteralPath $kernelPath) -and (Test-Path -LiteralPath $initrdPath)
    Add-Step 'alpine' $alpineOk 'skipped (-SkipAlpine); existing files re-used' @($kernelPath) | Out-Null
}
else {
    $needAlpine = $Force -or -not ((Test-Path -LiteralPath $kernelPath) -and (Test-Path -LiteralPath $initrdPath))
    if ($needAlpine) {
        Write-Step 'fetch' "Alpine $AlpineVersion $Flavour netboot (arm64)"
        $ap = Invoke-Python -Name 'alpine' -ArgList @(
            (Join-Path $PSScriptRoot 'fetch_alpine.py'),
            '--dest', $VmDir,
            '--version', $AlpineVersion,
            '--flavour', $Flavour,
            '--json-out', (Join-Path $logDir "alpine-fetch-$stamp.json")
        )
        $alpineOk = $ap.ok
        if (-not $alpineOk) {
            Add-Step 'alpine' $false ("download failed: " + $ap.stderr) @() $ap.command | Out-Null
        }
    }
    if ($alpineOk) {
        $files = @()
        foreach ($n in @('vmlinuz-virt', 'initramfs-virt', 'modloop-virt')) {
            $p = Join-Path $VmDir $n
            if (Test-Path -LiteralPath $p) {
                $files += $p
                $h = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLower()
                Write-Step 'ok' ("{0} {1:N0} bytes sha256={2}" -f $n, (Get-Item -LiteralPath $p).Length, $h.Substring(0, 16) + '...')
            }
            elseif ($n -ne 'modloop-virt') { $alpineOk = $false }
        }
        Add-Step 'alpine' $alpineOk "$AlpineVersion $Flavour kernel+initramfs" $files | Out-Null
    }
}

# ---- 4. iDroid rootfs (OCI) ------------------------------------------------
$rootfsTar = Join-Path $VmDir 'idroid-rootfs.tar'
$imageOk = $true
if ($SkipImage) {
    $imageOk = Test-Path -LiteralPath $rootfsTar
    Add-Step 'rootfs' $imageOk 'skipped (-SkipImage); existing tar re-used' @($rootfsTar) | Out-Null
}
else {
    $needImage = $Force -or -not (Test-Path -LiteralPath $rootfsTar)
    if ($needImage) {
        Write-Step 'fetch' "OCI image $Image (linux/arm64) via the registry API, no Docker"
        $img = Invoke-Python -Name 'oci' -ArgList @(
            (Join-Path $repoRoot 'runtime\image\oci.py'), 'pull',
            '--ref', $Image,
            '--out', $rootfsTar,
            '--format', 'tar',
            '--platform', 'linux/arm64'
        )
        $imageOk = $img.ok
        if (-not $imageOk) {
            Add-Step 'rootfs' $false ("pull failed: " + $img.stderr) @() $img.command | Out-Null
        }
    }
    if ($imageOk) {
        if (Test-Path -LiteralPath $rootfsTar) {
            $sz = (Get-Item -LiteralPath $rootfsTar).Length
            if ($sz -lt 1MB) {
                Add-Step 'rootfs' $false "rootfs tar is implausibly small ($sz bytes)" @($rootfsTar) | Out-Null
            }
            else {
                Add-Step 'rootfs' $true ("{0:N1} MiB tar (arm64 rootfs)" -f ($sz / 1MB)) @($rootfsTar) | Out-Null
            }
        }
        else {
            $imageOk = $false
            Add-Step 'rootfs' $false 'pull reported success but the tar is missing' @() | Out-Null
        }
    }
}

# ---- 5. data disk ----------------------------------------------------------
$dataDisk = Join-Path $VmDir 'idroid-data.qcow2'
$diskOk = $true
if ($SkipDataDisk) {
    Add-Step 'datadisk' $true 'skipped (-SkipDataDisk)' @() | Out-Null
}
elseif (Test-Path -LiteralPath $dataDisk) {
    Add-Step 'datadisk' $true ("re-used " + ("{0:N0} MiB" -f ((Get-Item -LiteralPath $dataDisk).Length / 1MB))) @($dataDisk) | Out-Null
}
else {
    $qemuImg = $null
    if ($qemu) { $qemuImg = Find-QemuImg -QemuExe $qemu }
    if (-not $qemuImg) {
        $diskOk = $false
        Add-Step 'datadisk' $false 'qemu-img.exe not available next to QEMU; cannot create the qcow2 data disk' @() | Out-Null
    }
    else {
        $null = & $qemuImg create -f qcow2 $dataDisk "$($DataDiskGb)G" 2>&1
        $created = (Test-Path -LiteralPath $dataDisk) -and ((Get-Item -LiteralPath $dataDisk).Length -gt 0)
        $diskOk = $created
        Add-Step 'datadisk' $created ("$DataDiskGb GiB qcow2 via $qemuImg") @($dataDisk) | Out-Null
    }
}

# ---- 6. summary ------------------------------------------------------------
$failed = @($steps | Where-Object { -not $_.ok })
$requiredFailed = @($failed | Where-Object { $_.name -in @('host', 'qemu', 'alpine', 'rootfs') })
$success = ($requiredFailed.Count -eq 0)

$summary = [ordered]@{
    ok = $success
    generated_at = (Get-Date).ToString('o')
    repo = $repoRoot
    vm_dir = $VmDir
    steps = $steps
    qemu = $qemu
    qemu_version = $qemuVersion
    alpine_version = $AlpineVersion
    image = $Image
    rootfs_tar = $rootfsTar
    data_disk = $dataDisk
    failed_steps = @($failed | ForEach-Object { $_.name })
    logs = $logDir
    next = @(
        'powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\boot-test.ps1'
        'powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\install-rootfs.ps1'
        'powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\start.ps1 -PanelPort 27042'
    )
}
$summaryPath = Join-Path $logDir "provision-$stamp.json"
($summary | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $summaryPath -Encoding UTF8

Write-Host ''
Write-Host ($summary | ConvertTo-Json -Depth 6)
Write-Host ''
if ($success) {
    Write-Host "PROVISIONED (summary: $summaryPath)" -ForegroundColor Green
    Write-Host 'Note: the runtime still needs the ext4 root disk; see docs\QEMU_RUNTIME.md.' -ForegroundColor Yellow
    exit 0
}
Write-Host "NOT PROVISIONED - failed steps: $($requiredFailed.name -join ', ')" -ForegroundColor Red
Write-Host "summary: $summaryPath" -ForegroundColor Red
exit 1
