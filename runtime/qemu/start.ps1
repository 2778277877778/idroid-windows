# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
Starts the iDroid QEMU runtime: a headless arm64 Linux VM that hosts ikernel.

.DESCRIPTION
This is the script the Windows launcher spawns
(powershell.exe -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\start.ps1
 -MemoryMb <n> -Cpus <n> -PanelPort <n>), so it must stay Windows PowerShell 5.1
compatible and must never require elevation.

Contract with the launcher (see windows/iDroidWin/RuntimeManager.cs):
  * guest TCP 27042 (ikernel's panel link) is forwarded to 127.0.0.1:<PanelPort>
  * the QEMU monitor listens on 127.0.0.1:<PanelPort+1000>; the launcher writes
    "system_powerdown" there for an ACPI shutdown before it falls back to a kill
  * serial console goes to a file under runtime/qemu/logs, never to stdio, so the
    launcher's pipes stay clean
  * exit code 0 only when QEMU actually started and later exited on its own

Prerequisites are produced by runtime\qemu\provision.ps1 (Alpine kernel/initramfs,
iDroid rootfs disk image). Missing prerequisites are reported as a concrete command
to run, not as a generic failure.
#>
[CmdletBinding()]
param(
    [int]$MemoryMb = 4096,
    [int]$Cpus = 4,
    [int]$PanelPort = 27042,
    [string]$QemuDir = '',
    [string]$VmDir = '',
    # Raw ext4 image built from the OCI rootfs (provision.ps1 / install-rootfs.ps1).
    [string]$RootfsImage = '',
    [string]$DataDisk = '',
    [string]$Init = '/sbin/init',
    [string]$SerialLog = '',
    [string]$QemuLog = '',
    [int]$StartTimeoutSeconds = 30,
    [switch]$PrintOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qemu-common.ps1')

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not $VmDir) { $VmDir = Join-Path $root 'runtime\vm' }
$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if (-not $SerialLog) { $SerialLog = Join-Path $logDir "serial-$stamp.log" }
if (-not $QemuLog) { $QemuLog = Join-Path $logDir "qemu-$stamp.log" }

function Fail([string]$Message, [string]$Fix) {
    $payload = [ordered]@{
        ok = $false; stage = 'start'; error = $Message; fix = $Fix; panel_port = $PanelPort
    }
    Write-Host ($payload | ConvertTo-Json)
    Write-Host "ERROR: $Message" -ForegroundColor Red
    if ($Fix) { Write-Host "FIX:   $Fix" -ForegroundColor Yellow }
    exit 1
}

# ---- prerequisites ---------------------------------------------------------
$qemu = Find-QemuExe -QemuDir $QemuDir
if (-not $qemu) {
    Fail 'QEMU is not provisioned (qemu-system-aarch64.exe not found).' `
        'powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1'
}
$ver = Test-QemuExe -Exe $qemu
if (-not $ver.ok) {
    Fail "qemu-system-aarch64.exe is not runnable: $($ver.error)" `
        're-run runtime\qemu\provision.ps1 (a missing dynamically loaded DLL such as SDL3 causes this)'
}

$kernel = Join-Path $VmDir 'vmlinuz-virt'
$initrd = Join-Path $VmDir 'initramfs-virt'
if (-not (Test-Path -LiteralPath $kernel)) {
    Fail "guest kernel missing: $kernel" 'run runtime\qemu\provision.ps1'
}
if (-not (Test-Path -LiteralPath $initrd)) {
    Fail "guest initramfs missing: $initrd" 'run runtime\qemu\provision.ps1'
}

if (-not $RootfsImage) { $RootfsImage = Join-Path $VmDir 'idroid-root.img' }
if (-not $DataDisk) { $DataDisk = Join-Path $VmDir 'idroid-data.qcow2' }

if (-not (Test-Path -LiteralPath $RootfsImage)) {
    $hint = 'run runtime\qemu\provision.ps1, then runtime\qemu\install-rootfs.ps1 to build the ext4 image'
    if (Test-Path -LiteralPath (Join-Path $VmDir 'idroid-rootfs.tar')) {
        Fail "iDroid rootfs tar exists but no ext4 disk image ($RootfsImage)." `
            'powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\install-rootfs.ps1'
    }
    Fail "iDroid rootfs disk image missing: $RootfsImage" $hint
}

if (-not (Get-FreeTcpPort -Preferred $PanelPort)) {
    Fail "panel port 127.0.0.1:$PanelPort is already in use." 'stop the other runtime or choose a different panel port'
}
$monitorPort = $PanelPort + 1000
if (-not (Get-FreeTcpPort -Preferred $monitorPort)) {
    Fail "QEMU monitor port 127.0.0.1:$monitorPort is already in use." 'stop the other runtime or choose a different panel port'
}

# QEMU needs its data dir explicitly for a vendor tree; without -L the default
# virtio-net-pci option ROM cannot be resolved and QEMU aborts at startup.
$share = $null
$qemuDirResolved = Split-Path -Parent $qemu
foreach ($c in @(
        (Join-Path (Split-Path -Parent $qemuDirResolved) 'share\qemu'),
        (Join-Path $qemuDirResolved 'share\qemu'))) {
    if (Test-Path -LiteralPath (Join-Path $c 'efi-virtio.rom')) { $share = $c; break }
}

$driveArgs = @()
$driveArgs += ('-drive "file=' + $RootfsImage + ',format=raw,if=virtio,cache=writeback"')
$hasData = $false
if (Test-Path -LiteralPath $DataDisk) {
    $hasData = $true
    $driveArgs += ('-drive "file=' + $DataDisk + ',format=qcow2,if=virtio,cache=writeback"')
}

$cmdline = @(
    'console=ttyAMA0'
    'loglevel=6'
    'root=/dev/vda'
    'rw'
    'rootwait'
    "init=$Init"
) -join ' '

$argList = New-Object System.Collections.ArrayList
[void]$argList.Add('-M virt')
[void]$argList.Add('-cpu max')
[void]$argList.Add("-smp $Cpus")
[void]$argList.Add("-m $MemoryMb")
[void]$argList.Add('-nographic')
[void]$argList.Add('-no-reboot')
[void]$argList.Add("-monitor tcp:127.0.0.1:$monitorPort,server=on,wait=off")
[void]$argList.Add('-serial "file:' + $SerialLog + '"')
[void]$argList.Add('-D "' + $QemuLog + '"')
if ($share) { [void]$argList.Add('-L "' + $share + '"') }
[void]$argList.Add('-kernel "' + $kernel + '"')
[void]$argList.Add('-initrd "' + $initrd + '"')
foreach ($d in $driveArgs) { [void]$argList.Add($d) }
# guest 27042 (panel link) -> 127.0.0.1:<PanelPort>; the MMIO virtio NIC is used
# because the PCI one would need an option ROM from the data dir.
[void]$argList.Add('-netdev "user,id=net0,hostfwd=tcp:127.0.0.1:' + $PanelPort + '-:27042"')
[void]$argList.Add('-device virtio-net-device,netdev=net0')
[void]$argList.Add('-append "' + $cmdline + '"')
$argString = $argList -join ' '

$info = [ordered]@{
    ok = $true
    stage = 'launch'
    qemu = $qemu
    qemu_version = $ver.firstLine
    kernel = $kernel
    initramfs = $initrd
    rootfs_image = $RootfsImage
    data_disk = $(if ($hasData) { $DataDisk } else { $null })
    memory_mb = $MemoryMb
    cpus = $Cpus
    panel_port = $PanelPort
    monitor_port = $monitorPort
    serial_log = $SerialLog
    qemu_log = $QemuLog
    datadir = $share
    cmdline = $cmdline
    qemu_args = $argString
}

if ($PrintOnly) {
    $info['print_only'] = $true
    Write-Host ($info | ConvertTo-Json)
    exit 0
}

Write-Step 'qemu' "$qemu ($($ver.firstLine))"
Write-Step 'vm' "$MemoryMb MiB, $Cpus vCPU, rootfs $RootfsImage"
Write-Step 'ports' "panel 127.0.0.1:$PanelPort -> guest 27042, monitor 127.0.0.1:$monitorPort"
Write-Step 'logs' "serial $SerialLog, qemu $QemuLog"

# The launcher reads this line to learn the ports; keep it machine-parseable.
Write-Host ($info | ConvertTo-Json -Compress)

$proc = Start-Process -FilePath $qemu -ArgumentList $argString -NoNewWindow -PassThru `
    -RedirectStandardOutput (Join-Path $logDir "qemu-$stamp.stdout.log") `
    -RedirectStandardError (Join-Path $logDir "qemu-$stamp.stderr.log")

# Give QEMU a moment: an immediate exit means the command line or the image is wrong,
# and the launcher must not report "Running" for a dead process.
$deadline = (Get-Date).AddSeconds($StartTimeoutSeconds)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 400
    if ($proc.HasExited) {
        $err = ''
        $errPath = Join-Path $logDir "qemu-$stamp.stderr.log"
        if (Test-Path -LiteralPath $errPath) { $err = (Get-Content -LiteralPath $errPath -Raw) }
        Write-Host "QEMU exited during startup (code $($proc.ExitCode))" -ForegroundColor Red
        Write-Host $err
        exit 3
    }
    # The panel port only starts listening once the guest brings its NIC up; a running
    # QEMU with a closed port is normal for the first seconds, so do not gate on it.
    if ((Test-Path -LiteralPath $SerialLog) -and ((Get-Item -LiteralPath $SerialLog).Length -gt 200)) { break }
}

Write-Step 'running' "qemu pid $($proc.Id)"
if (-not $proc.WaitForExit()) { }   # block: the launcher supervises this process
Write-Step 'exit' "qemu exited with code $($proc.ExitCode)"
exit 0
