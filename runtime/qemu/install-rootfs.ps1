# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
Turns the pulled iDroid rootfs tar into the ext4 disk image start.ps1 boots.

.DESCRIPTION
The Windows host has no mkfs.ext4, and NTFS cannot represent a Linux rootfs
faithfully (symlinks, modes, ownership). So the conversion runs where the Linux
tooling already is - inside the arm64 VM - using the Alpine netboot initramfs:

  1. qemu-img creates a raw disk of -DiskGb.
  2. QEMU boots the Alpine kernel with that disk as /dev/vda, plus slirp networking.
  3. runtime/qemu/expect_serial.py drives the initramfs shell:
       mkfs.ext4 -F /dev/vda
       mount /dev/vda /mnt
       wget -O - http://10.0.2.2:<HttpPort>/idroid-rootfs.tar | tar -x -C /mnt
       (a few sanity writes, then umount + poweroff)
  4. The transcript proves what happened; the script then verifies the image size and
     reports the command to boot it.

The tar is served to the guest from the host over slirp (10.0.2.2), so a 60+ MiB
rootfs is extracted at local disk speed rather than over the slow WAN link.

This is a one-time step; start.ps1 does not need it again unless the image is rebuilt.
#>
[CmdletBinding()]
param(
    [int]$DiskGb = 8,
    [int]$MemoryMb = 4096,
    [int]$Cpus = 2,
    [int]$HttpPort = 8000,
    [int]$SerialPort = 4599,
    [int]$TimeOutSeconds = 240,
    [int]$ExtractSettleSeconds = 180,
    [string]$RootfsTar = '',
    [string]$DiskImage = '',
    [string]$QemuDir = '',
    [string]$VmDir = '',
    [switch]$PrintOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qemu-common.ps1')

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not $VmDir) { $VmDir = Join-Path $repoRoot 'runtime\vm' }
$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
if (-not $RootfsTar) { $RootfsTar = Join-Path $VmDir 'idroid-rootfs.tar' }
if (-not $DiskImage) { $DiskImage = Join-Path $VmDir 'idroid-root.img' }
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

function Fail([string]$Message, [string]$Fix) {
    Write-Host (( [ordered]@{ ok = $false; stage = 'install-rootfs'; error = $Message; fix = $Fix } ) | ConvertTo-Json)
    Write-Host "ERROR: $Message" -ForegroundColor Red
    if ($Fix) { Write-Host "FIX:   $Fix" -ForegroundColor Yellow }
    exit 1
}

$qemu = Find-QemuExe -QemuDir $QemuDir
if (-not $qemu) { Fail 'qemu-system-aarch64.exe not found' 'run runtime\qemu\provision.ps1 first' }
$ver = Test-QemuExe -Exe $qemu
if (-not $ver.ok) { Fail "QEMU is not runnable: $($ver.error)" 're-run runtime\qemu\provision.ps1' }

$kernel = Join-Path $VmDir 'vmlinuz-virt'
$initrd = Join-Path $VmDir 'initramfs-virt'
if (-not (Test-Path -LiteralPath $kernel)) { Fail "kernel missing: $kernel" 'run runtime\qemu\provision.ps1' }
if (-not (Test-Path -LiteralPath $initrd)) { Fail "initramfs missing: $initrd" 'run runtime\qemu\provision.ps1' }
if (-not (Test-Path -LiteralPath $RootfsTar)) {
    Fail "rootfs tar missing: $RootfsTar" 'run runtime\qemu\provision.ps1 (it pulls ghcr.io/tiann/idroid)'
}
$tarBytes = (Get-Item -LiteralPath $RootfsTar).Length
if ($tarBytes -lt 1MB) { Fail "rootfs tar looks truncated ($tarBytes bytes)" 're-run runtime\qemu\provision.ps1 -Force' }

$qemuImg = Find-QemuImg -QemuExe $qemu
if (-not $qemuImg) { Fail 'qemu-img.exe not found next to QEMU' 'run runtime\qemu\provision.ps1' }

$share = $null
$qemuDirResolved = Split-Path -Parent $qemu
foreach ($c in @((Join-Path (Split-Path -Parent $qemuDirResolved) 'share\qemu'),
        (Join-Path $qemuDirResolved 'share\qemu'))) {
    if (Test-Path -LiteralPath (Join-Path $c 'efi-virtio.rom')) { $share = $c; break }
}

# Guest-side script. Kept on one line per command so the expect driver can send it
# verbatim; busybox echoes plus the transcript are the evidence.
#
# Verified by unpacking runtime/vm/initramfs-virt: the Alpine netboot initramfs only
# ships busybox, apk, kmod, sh, nlplug-findfs and ssl_client - there is NO mkfs.ext4.
# So e2fsprogs is installed first when missing (the guest has slirp networking); if
# that cannot happen the transcript says so and the script fails instead of faking it.
$guestSteps = @(
    'echo IDROID-INSTALL-BEGIN'
    'command -v mkfs.ext4 >/dev/null 2>&1 || apk add --no-cache e2fsprogs'
    'mkfs.ext4 -F -q -L idroid /dev/vda'
    'mkdir -p /mnt'
    'mount /dev/vda /mnt'
    "wget -q -O - 'http://10.0.2.2:$HttpPort/$(Split-Path -Leaf $RootfsTar)' | tar -x -C /mnt"
    'sync'
    'ls /mnt | head -20'
    'test -d /mnt/opt/idroid -o -d /mnt/sbin && echo IDROID-ROOTFS-LOOKS-OK'
    'umount /mnt'
    'echo IDROID-INSTALL-END'
    'poweroff -f'
)

$argParts = @(
    '-M virt', '-cpu max', "-smp $Cpus", "-m $MemoryMb"
    '-nographic', '-no-reboot', '-monitor none'
    "-serial tcp:127.0.0.1:$SerialPort,server=on,wait=off"
)
if ($share) { $argParts += ('-L "' + $share + '"') }
$argParts += ('-kernel "' + $kernel + '"')
$argParts += ('-initrd "' + $initrd + '"')
$argParts += ('-drive "file=' + $DiskImage + ',format=raw,if=virtio,cache=writeback"')
$argParts += '-netdev "user,id=net0"'
$argParts += '-device virtio-net-device,netdev=net0'
$argParts += '-append "console=ttyAMA0 loglevel=7 panic=1 ip=dhcp"'
$argString = $argParts -join ' '

$info = [ordered]@{
    ok = $true; stage = 'plan'; qemu = $qemu; qemu_version = $ver.firstLine
    kernel = $kernel; initramfs = $initrd; rootfs_tar = $RootfsTar
    disk_image = $DiskImage; disk_gb = $DiskGb
    http_port = $HttpPort; serial_port = $SerialPort
    guest_steps = $guestSteps; qemu_args = $argString
}
if ($PrintOnly) { Write-Host ($info | ConvertTo-Json -Depth 4); exit 0 }

if (-not (Get-FreeTcpPort -Preferred $HttpPort)) { Fail "http port $HttpPort is busy" 'choose -HttpPort' }
if (-not (Get-FreeTcpPort -Preferred $SerialPort)) { $SerialPort = Get-FreeTcpPort }

# ---- create the disk -------------------------------------------------------
if (Test-Path -LiteralPath $DiskImage) {
    if ((Get-Item -LiteralPath $DiskImage).Length -lt 1MB) { Remove-Item -LiteralPath $DiskImage -Force }
}
if (-not (Test-Path -LiteralPath $DiskImage)) {
    Write-Step 'disk' "creating raw image $DiskImage ($DiskGb GiB)"
    $createOut = & $qemuImg create -f raw $DiskImage "$($DiskGb)G" 2>&1
    if (-not (Test-Path -LiteralPath $DiskImage)) { Fail "qemu-img create failed: $createOut" 'check disk space' }
}
$diskBytes = (Get-Item -LiteralPath $DiskImage).Length

$serialLog = Join-Path $logDir "serial-install-$stamp.log"
$expectJson = Join-Path $logDir "expect-install-$stamp.json"
$qemuOut = Join-Path $logDir "qemu-install-$stamp.out.log"
$qemuErr = Join-Path $logDir "qemu-install-$stamp.err.log"
$httpProc = $null
$qemuProc = $null

try {
    Write-Step 'http' "serving $VmDir on 127.0.0.1:$HttpPort (guest reaches it as 10.0.2.2)"
    $httpProc = Start-Process -FilePath 'python' -ArgumentList "-m http.server $HttpPort --bind 127.0.0.1" `
        -WorkingDirectory $VmDir -NoNewWindow -PassThru `
        -RedirectStandardOutput (Join-Path $logDir "http-install-$stamp.out.log") `
        -RedirectStandardError (Join-Path $logDir "http-install-$stamp.err.log")
    Start-Sleep -Seconds 1

    Write-Step 'qemu-args' $argString
    $qemuProc = Start-Process -FilePath $qemu -ArgumentList $argString -NoNewWindow -PassThru `
        -RedirectStandardOutput $qemuOut -RedirectStandardError $qemuErr
    Write-Step 'qemu-pid' $qemuProc.Id
    Start-Sleep -Seconds 5
    if ($qemuProc.HasExited) {
        $err = ''
        if (Test-Path -LiteralPath $qemuErr) { $err = (Get-Content -LiteralPath $qemuErr -Raw) }
        Fail 'QEMU exited immediately' $err
    }

    $expectParts = @(
        (ConvertTo-CommandLineArg (Join-Path $PSScriptRoot 'expect_serial.py')),
        '--port', "$SerialPort",
        '--transcript', (ConvertTo-CommandLineArg $serialLog),
        '--expect-timeout', "$TimeOutSeconds",
        '--command-settle', "$ExtractSettleSeconds",
        '--json-out', (ConvertTo-CommandLineArg $expectJson)
    )
    foreach ($step in $guestSteps) {
        $expectParts += @('--command', (ConvertTo-CommandLineArg $step))
    }
    $expectArgString = $expectParts -join ' '
    $expectStdout = Join-Path $logDir "expect-install-$stamp.out.json"
    $expectStderr = Join-Path $logDir "expect-install-$stamp.err.log"
    Write-Step 'guest' "mkfs.ext4 + tar extract over slirp (this is the slow part)"
    $expectProc = Start-Process -FilePath 'python' -ArgumentList $expectArgString -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $expectStdout -RedirectStandardError $expectStderr
    $expectOk = ($expectProc.ExitCode -eq 0)
    if (Test-Path -LiteralPath $expectStdout) { Get-Content -LiteralPath $expectStdout | Write-Host }
    if (-not $expectOk -and (Test-Path -LiteralPath $expectStderr)) {
        Write-Step 'expect-err' ((Get-Content -LiteralPath $expectStderr -Raw).Trim())
    }

    # Give the guest a moment to finish poweroff before the process is reaped.
    if (-not $qemuProc.HasExited) { [void]$qemuProc.WaitForExit(30000) }

    $text = ''
    $textPath = [System.IO.Path]::ChangeExtension($serialLog, '.txt')
    if (Test-Path -LiteralPath $textPath) { $text = Get-Content -LiteralPath $textPath -Raw }
    $sawBegin = $text -match 'IDROID-INSTALL-BEGIN'
    $sawEnd = $text -match 'IDROID-INSTALL-END'
    $sawLooksOk = $text -match 'IDROID-ROOTFS-LOOKS-OK'
    $sawMountFail = $text -match 'mount: mounting /dev/vda on /mnt failed'
    $ok = $expectOk -and $sawBegin -and $sawEnd -and (-not $sawMountFail)

    $summary = [ordered]@{
        ok = $ok
        stage = 'install'
        disk_image = $DiskImage
        disk_bytes = $diskBytes
        rootfs_tar = $RootfsTar
        rootfs_tar_bytes = $tarBytes
        serial_port = $SerialPort
        http_port = $HttpPort
        qemu = $qemu
        transcript = $serialLog
        transcript_text = $textPath
        expect_report = $expectJson
        saw_begin = $sawBegin; saw_end = $sawEnd; rootfs_looks_ok = $sawLooksOk
        mount_failed = $sawMountFail
        guest_steps = $guestSteps
        next = "powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\start.ps1 -PanelPort 27042"
    }
    $summaryPath = Join-Path $logDir "install-rootfs-$stamp.json"
    ($summary | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $summaryPath -Encoding UTF8
    Write-Host ''
    Write-Host ($summary | ConvertTo-Json -Depth 5)
    if ($ok) {
        Write-Host "INSTALLED: $DiskImage (ext4, from $RootfsTar)" -ForegroundColor Green
        exit 0
    }
    Write-Host 'INSTALL FAILED - see transcript' -ForegroundColor Red
    exit 1
}
finally {
    if ($qemuProc -and -not $qemuProc.HasExited) { try { $qemuProc.Kill() } catch { } }
    if ($httpProc -and -not $httpProc.HasExited) { try { $httpProc.Kill() } catch { } }
}
