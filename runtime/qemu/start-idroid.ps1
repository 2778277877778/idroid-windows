# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
Starts the prepared iDroid arm64 VM (QEMU TCG) with the iDroid launcher's interface.

.DESCRIPTION
This is the runtime the Windows launcher spawns:
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\start-idroid.ps1 `
      -MemoryMb 8192 -Cpus 4 -PanelPort 27042 -RefreshHz 60

It expects the provisioned artifacts under runtime\vm:
  vmlinuz-virt, idroid-initramfs.gz, disk0.img
`disk0.img` is the ext4 disk with the Debian arm64 rootfs and the prepared iOS root
(/data/root) produced by fwprep install. It is not in git; see docs/WINDOWS_DEPLOY.md.

Guest TCP 27042 (ikernel's panel link) is forwarded to 127.0.0.1:<PanelPort>; the QEMU
monitor listens on 127.0.0.1:<PanelPort+1000>. Serial output goes to a log file.
#>
[CmdletBinding()]
param(
    [int]$MemoryMb = 8192,
    [int]$Cpus = 4,
    [int]$PanelPort = 27042,
    [int]$RefreshHz = 60,
    [string]$Cpu = 'max,pauth=off',
    [switch]$DebugShell,
    [string]$QemuDir = '',
    [string]$VmDir = '',
    [switch]$PrintOnly
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSCommandPath
$root = Split-Path -Parent (Split-Path -Parent $here)
if (-not $VmDir) { $VmDir = Join-Path $root 'runtime\vm' }
$logDir = Join-Path $here 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

function Fail([string]$Message, [string]$Fix) {
    Write-Host ("{""ok"":false,""stage"":""start"",""error"":""" + $Message.Replace('"','\"') + """}")
    Write-Host "ERROR: $Message" -ForegroundColor Red
    if ($Fix) { Write-Host "FIX:   $Fix" -ForegroundColor Yellow }
    exit 1
}

$exeNames = @('qemu-system-aarch64.exe')
$qemu = $null
if ($QemuDir) {
    $candidate = Join-Path $QemuDir 'qemu-system-aarch64.exe'
    if (Test-Path -LiteralPath $candidate) { $qemu = (Resolve-Path -LiteralPath $candidate).Path }
}
if (-not $qemu) {
    $candidates = @(
        (Join-Path $here 'vendor\msys2\ucrt64\bin\qemu-system-aarch64.exe'),
        (Join-Path $root 'runtime\qemu\vendor\msys2\ucrt64\bin\qemu-system-aarch64.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { $qemu = (Resolve-Path -LiteralPath $c).Path; break }
    }
}
if (-not $qemu) {
    $cmd = Get-Command qemu-system-aarch64.exe -ErrorAction SilentlyContinue
    if ($cmd) { $qemu = $cmd.Source }
}
if (-not $qemu) {
    Fail 'QEMU is not provisioned (qemu-system-aarch64.exe not found).' `
        'powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\provision.ps1'
}

$kernel = Join-Path $VmDir 'vmlinuz-virt'
$initrd = Join-Path $VmDir 'idroid-initramfs.gz'
$disk = Join-Path $VmDir 'disk0.img'
foreach ($p in @($kernel, $initrd, $disk)) {
    if (-not (Test-Path -LiteralPath $p)) {
        Fail "runtime artifact missing: $p" 'run runtime\qemu\provision.ps1 and fwprep install (docs/WINDOWS_DEPLOY.md)'
    }
}

$qemuPrefix = Split-Path -Parent (Split-Path -Parent $qemu)
$share = Join-Path $qemuPrefix 'share\qemu'
$serialLog = Join-Path $logDir "serial-$stamp.log"
$qemuLog = Join-Path $logDir "qemu-$stamp.log"
$monitorPort = $PanelPort + 1000

$netdev = "user,id=n0,hostfwd=tcp:127.0.0.1:$PanelPort-:27042,hostfwd=tcp:127.0.0.1:$($PanelPort+1)-:27043"
if ($DebugShell) { $netdev += ",hostfwd=tcp:127.0.0.1:2323-:2323" }
$qargs = @(
    '-M', 'virt',
    '-cpu', $Cpu,
    '-m', "$MemoryMb",
    '-smp', "$Cpus",
    '-L', $share,
    '-kernel', $kernel,
    '-initrd', $initrd,
    '-append', '"console=ttyAMA0,115200 quiet"',
    '-drive', "file=$disk,if=none,id=d0,format=raw,cache=writeback",
    '-device', 'virtio-blk-device,drive=d0',
    '-netdev', $netdev,
    '-device', 'virtio-net-device,netdev=n0',
    '-display', 'none',
    '-monitor', "tcp:127.0.0.1:$monitorPort,server=on,wait=off",
    '-serial', "file:$serialLog",
    '-serial', 'tcp:127.0.0.1:4457,server=on,wait=off'
)

if ($PrintOnly) {
    Write-Host ($qemu + ' ' + ($qargs -join ' '))
    exit 0
}

$env:PATH = (Split-Path -Parent $qemu) + ';' + $env:PATH
Write-Host "starting iDroid VM: $qemu"
Write-Host "panel 127.0.0.1:$PanelPort -> guest 27042; monitor 127.0.0.1:$monitorPort; serial $serialLog"
$p = Start-Process -FilePath $qemu -ArgumentList $qargs -PassThru -RedirectStandardError $qemuLog -RedirectStandardOutput ($qemuLog + '.out')
Start-Sleep -Seconds 2
if ($p.HasExited) {
    $tail = ''
    if (Test-Path -LiteralPath $qemuLog) { $tail = (Get-Content -LiteralPath $qemuLog -Tail 20 | Out-String) }
    Fail "QEMU exited immediately (code $($p.ExitCode)). $tail" 'check the serial log and docs/QEMU_RUNTIME.md'
}
Write-Host "QEMU pid $($p.Id); waiting for it to exit"
$p.WaitForExit()
exit $p.ExitCode




