# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
Boots the provisioned Alpine aarch64 kernel headlessly and captures the serial console.

.DESCRIPTION
This is the reproducible evidence generator for the QEMU runtime: it starts
qemu-system-aarch64 with `-serial tcp:127.0.0.1:<port>,server=on,wait=off`, drives
the console with runtime/qemu/expect_serial.py, and writes the transcript plus the
JSON verdict under runtime/qemu/logs/.

Two modes:
  * default (shell)  - kernel + initramfs only; proves the emulator, the arm64 Linux
                       kernel and a userspace shell come up.
  * -Install         - also serves runtime/vm over HTTP to the guest (slirp gateway
                       10.0.2.2), attaches a raw disk image, and can be used to lay
                       the iDroid rootfs down with mkfs.ext4/mount/tar inside the VM.

Nothing is reported as success unless a prompt or the requested command marker was
actually observed on the console.

.EXAMPLE
pwsh? no - Windows PowerShell:
  powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\boot-test.ps1
  powershell -NoProfile -ExecutionPolicy Bypass -File runtime\qemu\boot-test.ps1 -Command 'uname -a','cat /proc/cpuinfo'
#>
[CmdletBinding()]
param(
    [int]$MemoryMb = 2048,
    [int]$Cpus = 2,
    [int]$SerialPort = 4567,
    [int]$HttpPort = 8000,
    [int]$TimeOutSeconds = 180,
    # Shell commands to run in the guest. Pass an array, or one semicolon-separated
    # string (powershell.exe -File flattens arrays into a single token, so the
    # semicolon form is the reliable one from a command line).
    [string[]]$Command = @(),
    [switch]$Install,
    [int]$DiskGb = 8,
    [string]$DiskImage = '',
    [string]$QemuDir = '',
    [string]$VmDir = '',
    [switch]$WithNetwork,
    [switch]$KeepRunning
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qemu-common.ps1')

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # runtime/qemu -> repo root
if (-not $VmDir) { $VmDir = Join-Path $root 'runtime\vm' }
$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir, $VmDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

function Fail([string]$Message, [string]$Detail) {
    $payload = [ordered]@{ ok = $false; stage = 'preflight'; error = $Message; detail = $Detail }
    Write-Host ($payload | ConvertTo-Json)
    exit 1
}

# ---- preflight -------------------------------------------------------------
$qemu = Find-QemuExe -QemuDir $QemuDir
if (-not $qemu) { Fail 'qemu-system-aarch64.exe not found' 'run runtime\qemu\provision.ps1 first' }
$ver = Test-QemuExe -Exe $qemu
if (-not $ver.ok) { Fail 'qemu-system-aarch64.exe is not runnable' $ver.error }
Write-Step 'qemu' "$qemu ($($ver.firstLine))"

$kernel = Join-Path $VmDir 'vmlinuz-virt'
$initrd = Join-Path $VmDir 'initramfs-virt'
$modloop = Join-Path $VmDir 'modloop-virt'
if (-not (Test-Path -LiteralPath $kernel)) { Fail 'kernel missing' "$kernel - run provision.ps1" }
if (-not (Test-Path -LiteralPath $initrd)) { Fail 'initramfs missing' "$initrd - run provision.ps1" }

# QEMU's data dir (option ROMs, dtbs) is not found automatically for an unpacked
# vendor tree, and `-M virt` creates a default virtio-net-pci NIC whose option ROM
# then cannot be resolved. Both are fixed by -L plus an explicit MMIO NIC.
$shareCandidates = @(
    (Join-Path (Split-Path -Parent (Split-Path -Parent $qemu)) 'share\qemu'),
    (Join-Path (Split-Path -Parent $qemu) 'share\qemu'),
    (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $qemu))) 'share\qemu')
)
$share = $null
foreach ($c in $shareCandidates) { if ($c -and (Test-Path -LiteralPath (Join-Path $c 'efi-virtio.rom'))) { $share = $c; break } }
if (-not $share) {
    foreach ($c in $shareCandidates) { if ($c -and (Test-Path -LiteralPath $c)) { $share = $c; break } }
}
Write-Step 'datadir' ($(if ($share) { $share } else { '(default lookup)' }))

$serialLog = Join-Path $logDir ("serial-{0}-{1}.log" -f $(if ($Install) { 'install' } else { 'boot' }), $stamp)
$qemuOut = Join-Path $logDir "qemu-$stamp.out.log"
$qemuErr = Join-Path $logDir "qemu-$stamp.err.log"

# a listening check: two QEMU instances on one port would silently fail to connect
if (-not (Get-FreeTcpPort -Preferred $SerialPort)) {
    $SerialPort = Get-FreeTcpPort
    Write-Step 'serial' "port 4567 busy; using $SerialPort"
}

$httpProc = $null
$qemuProc = $null
$expectJson = Join-Path $logDir "expect-$stamp.json"

try {
    $args = New-Object System.Collections.ArrayList
    [void]$args.Add('-M virt')
    [void]$args.Add('-cpu max')
    [void]$args.Add("-smp $Cpus")
    [void]$args.Add("-m $MemoryMb")
    [void]$args.Add('-nographic')
    [void]$args.Add('-no-reboot')
    [void]$args.Add('-monitor none')
    [void]$args.Add("-serial tcp:127.0.0.1:$SerialPort,server=on,wait=off")
    if ($share) { [void]$args.Add(('-L "' + $share + '"')) }
    [void]$args.Add(('-kernel "' + $kernel + '"'))
    [void]$args.Add(('-initrd "' + $initrd + '"'))

    # Networking is only wired when something actually needs it: the guest then gets
    # DHCP through slirp, modloop is fetched from the host at 10.0.2.2 (localhost
    # speed), and guest port 27042 is forwarded to the host for the iDroid panel link.
    $useNet = $Install -or $WithNetwork
    # loglevel=7 keeps the full kernel boot log: it is the part of the transcript that
    # proves an arm64 CPU, memory map and virtio devices were actually brought up.
    $appendParts = @('console=ttyAMA0', 'loglevel=7', 'panic=1')
    if ($useNet) {
        [void]$args.Add('-netdev "user,id=net0,hostfwd=tcp:127.0.0.1:27042-:27042"')
        [void]$args.Add('-device virtio-net-device,netdev=net0')
        $appendParts += 'ip=dhcp'
        if (Test-Path -LiteralPath $modloop) {
            $appendParts += "modloop=http://10.0.2.2:$HttpPort/modloop-virt"
        }
    }
    if ($Install) {
        if (-not $DiskImage) { $DiskImage = Join-Path $VmDir 'idroid-root.img' }
        if (-not (Test-Path -LiteralPath $DiskImage)) {
            $qemuImg = Find-QemuImg -QemuExe $qemu
            if (-not $qemuImg) { Fail 'qemu-img missing' 'cannot create the install disk image' }
            Write-Step 'disk' "creating $DiskImage ($DiskGb GiB)"
            & $qemuImg create -f raw $DiskImage "$($DiskGb)G" 2>&1 | ForEach-Object { Write-Host "        $_" }
        }
        [void]$args.Add('-drive "file=' + $DiskImage + ',format=raw,if=virtio,cache=writeback"')
    }
    [void]$args.Add('-append "' + ($appendParts -join ' ') + '"')

    $argString = $args -join ' '
    Write-Step 'qemu-args' $argString

    if ($useNet) {
        Write-Step 'http' "serving $VmDir on http://127.0.0.1:$HttpPort/ (slirp gateway 10.0.2.2)"
        $httpProc = Start-Process -FilePath 'python' -ArgumentList @('-m', 'http.server', "$HttpPort", '--bind', '127.0.0.1') -WorkingDirectory $VmDir -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $logDir "http-$stamp.out.log") -RedirectStandardError (Join-Path $logDir "http-$stamp.err.log")
        Start-Sleep -Seconds 1
    }

    $qemuProc = Start-Process -FilePath $qemu -ArgumentList $argString -NoNewWindow -PassThru -RedirectStandardOutput $qemuOut -RedirectStandardError $qemuErr
    Write-Step 'qemu-pid' $qemuProc.Id
    Start-Sleep -Seconds 4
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
        '--json-out', (ConvertTo-CommandLineArg $expectJson)
    )
    # powershell.exe -File flattens a comma-separated -Command list into one token, so
    # both an array and a semicolon-separated string are accepted here.
    $guestCommands = @()
    foreach ($c in $Command) {
        foreach ($piece in ($c -split ';')) {
            if ($piece.Trim()) { $guestCommands += $piece.Trim() }
        }
    }
    foreach ($c in $guestCommands) { $expectParts += @('--command', (ConvertTo-CommandLineArg $c)) }
    $expectArgString = $expectParts -join ' '
    # Start-Process (not &) because PowerShell 5.1 turns a native command's stderr
    # into an ErrorRecord, which aborts under $ErrorActionPreference='Stop'.
    $expectStdout = Join-Path $logDir "expect-$stamp.out.json"
    $expectStderr = Join-Path $logDir "expect-$stamp.err.log"
    $expectProc = Start-Process -FilePath 'python' -ArgumentList $expectArgString -NoNewWindow -Wait -PassThru -RedirectStandardOutput $expectStdout -RedirectStandardError $expectStderr
    $expectOk = ($expectProc.ExitCode -eq 0)
    if (Test-Path -LiteralPath $expectStdout) { Get-Content -LiteralPath $expectStdout | Write-Host }
    if (-not $expectOk -and (Test-Path -LiteralPath $expectStderr)) {
        Write-Step 'expect-err' ((Get-Content -LiteralPath $expectStderr -Raw).Trim())
    }

    $summary = [ordered]@{
        ok = $expectOk
        mode = $(if ($Install) { 'install' } else { 'shell' })
        qemu = $qemu
        qemu_version = $ver.firstLine
        kernel = $kernel
        initramfs = $initrd
        datadir = $share
        serial_port = $SerialPort
        memory_mb = $MemoryMb
        cpus = $Cpus
        transcript = $serialLog
        transcript_text = ([System.IO.Path]::ChangeExtension($serialLog, '.txt'))
        expect_report = $expectJson
        commands = $guestCommands
        disk_image = $DiskImage
        stamp = $stamp
    }
    $summaryPath = Join-Path $logDir "boot-test-$stamp.json"
    ($summary | ConvertTo-Json) | Set-Content -LiteralPath $summaryPath -Encoding UTF8
    Write-Host ''
    Write-Host ($summary | ConvertTo-Json)
    Write-Step 'verdict' $(if ($expectOk) { 'console reached a prompt' } else { 'NO prompt observed - see transcript' })
    Write-Step 'logs' $logDir
    if ($expectOk) { exit 0 } else { exit 2 }
}
finally {
    if ($qemuProc -and -not $qemuProc.HasExited -and -not $KeepRunning) {
        Write-Step 'cleanup' "stopping qemu pid $($qemuProc.Id)"
        try { $qemuProc.Kill() } catch { }
    }
    if ($httpProc -and -not $httpProc.HasExited) {
        Write-Step 'cleanup' "stopping http server pid $($httpProc.Id)"
        try { $httpProc.Kill() } catch { }
    }
}
