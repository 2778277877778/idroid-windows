# SPDX-License-Identifier: GPL-3.0-or-later
# Shared helpers for the iDroid Windows QEMU runtime: locate a usable
# qemu-system-aarch64.exe / qemu-img.exe and validate it by actually running it.
#
# Windows PowerShell 5.1 compatible (the launcher spawns powershell.exe, not pwsh 7),
# so: no ternary operator, no '??', no -AsHashtable, no ConvertFrom-Json -Depth.

$ErrorActionPreference = 'Stop'

# Directories probed when -QemuDir is not supplied. Repo-local vendor first so a
# provisioned checkout always wins over a system installation.
$script:QemuSearchRoots = @(
    (Join-Path $PSScriptRoot 'vendor'),
    $env:IDROID_QEMU_DIR,
    (Join-Path ${env:LOCALAPPDATA} 'Programs\qemu'),
    (Join-Path ${env:LOCALAPPDATA} 'Programs\msys2'),
    (Join-Path ${env:USERPROFILE} 'qemu'),
    'C:\qemu',
    (Join-Path $env:ProgramFiles 'qemu'),
    (Join-Path $env:ProgramFiles 'qemu-ga'),
    (Join-Path ${env:ProgramFiles(x86)} 'qemu')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

function Find-QemuExe {
    <#
    .SYNOPSIS
    Returns the full path of qemu-system-aarch64.exe, or $null.
    .DESCRIPTION
    Order: explicit -QemuDir, PATH, repo vendor tree (including MSYS2 and npm
    layouts produced by fetch_qemu.py), then common user-scope install roots.
    #>
    param([string]$QemuDir)

    $candidates = New-Object System.Collections.ArrayList
    if ($QemuDir) {
        [void]$candidates.Add((Join-Path $QemuDir 'qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $QemuDir 'bin\qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $QemuDir 'ucrt64\bin\qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $QemuDir 'mingw64\bin\qemu-system-aarch64.exe'))
    }
    $onPath = Get-Command 'qemu-system-aarch64.exe' -ErrorAction SilentlyContinue
    if ($onPath) { [void]$candidates.Add($onPath.Source) }
    foreach ($root in $script:QemuSearchRoots) {
        [void]$candidates.Add((Join-Path $root 'qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $root 'bin\qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $root 'ucrt64\bin\qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $root 'mingw64\bin\qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $root 'qemu\bin\qemu-system-aarch64.exe'))
    }
    # Layouts produced by runtime\qemu\fetch_qemu_msys2.py and by an npm bundle:
    # vendor\msys2\ucrt64\bin\... and vendor\npm\package\bin\...
    $vendor = Join-Path $PSScriptRoot 'vendor'
    if (Test-Path -LiteralPath $vendor) {
        [void]$candidates.Add((Join-Path $vendor 'msys2\ucrt64\bin\qemu-system-aarch64.exe'))
        [void]$candidates.Add((Join-Path $vendor 'npm\package\bin\qemu-system-aarch64.exe'))
        foreach ($sub in @('msys2', 'npm')) {
            $d = Join-Path $vendor $sub
            if (Test-Path -LiteralPath $d) {
                Get-ChildItem -LiteralPath $d -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                    [void]$candidates.Add((Join-Path $_.FullName 'ucrt64\bin\qemu-system-aarch64.exe'))
                    [void]$candidates.Add((Join-Path $_.FullName 'bin\qemu-system-aarch64.exe'))
                }
            }
        }
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    # Last resort: bounded recursive scan of the vendor tree (a provisioned checkout may
    # have been unpacked with a different layout).
    if (Test-Path -LiteralPath $vendor) {
        $found = Get-ChildItem -LiteralPath $vendor -Recurse -Filter 'qemu-system-aarch64.exe' -Depth 5 -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Test-QemuExe {
    <#
    .SYNOPSIS
    Runs '<exe> --version' with a hard timeout and returns a result object.
    .DESCRIPTION
    A missing DLL on Windows produces a modal loader dialog instead of a fast
    failure, which looks exactly like a hang. The process is therefore started with
    a timeout and killed afterwards; Timeout=true is reported as a failure.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [int]$TimeoutSeconds = 30
    )
    $result = [ordered]@{
        exe = $Exe; ok = $false; version = $null; firstLine = $null
        exitCode = $null; timedOut = $false; error = $null
    }
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) {
        $result.error = "not found: $Exe"
        return [pscustomobject]$result
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = '--version'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = Split-Path -Parent $Exe
    try {
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $stdoutTask = $p.StandardOutput.ReadToEndAsync()
        $stderrTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
            $result.timedOut = $true
            try { $p.Kill() } catch { }
            $result.error = "timed out after ${TimeoutSeconds}s (usually a missing DLL) "
            return [pscustomobject]$result
        }
        $p.WaitForExit()
        $txt = ($stdoutTask.Result + $stderrTask.Result).Trim()
        $result.version = $txt
        $result.exitCode = $p.ExitCode
        $line = ($txt -split "`r?`n" | Where-Object { $_ } | Select-Object -First 1)
        $result.firstLine = $line
        $result.ok = ($p.ExitCode -eq 0) -and ($txt -match 'QEMU emulator version ([0-9][0-9.]*)')
        if (-not $result.ok -and -not $result.error) { $result.error = "unexpected exit code $($p.ExitCode)" }
    }
    catch {
        $result.error = $_.Exception.Message
    }
    return [pscustomobject]$result
}

function Find-QemuImg {
    param([Parameter(Mandatory = $true)][string]$QemuExe)
    $dir = Split-Path -Parent $QemuExe
    foreach ($name in @('qemu-img.exe', 'qemu-img')) {
        $p = Join-Path $dir $name
        if (Test-Path -LiteralPath $p -PathType Leaf) { return (Resolve-Path -LiteralPath $p).Path }
    }
    $onPath = Get-Command 'qemu-img.exe' -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

function Get-FreeTcpPort {
    param([int]$Preferred = 0)
    if ($Preferred -gt 0) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $client.Connect('127.0.0.1', $Preferred)
            return $false      # something is listening: not free
        }
        catch { return $true }
        finally { $client.Close() }
    }
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    return $port
}

function Write-Step {
    param([string]$Status, [string]$Message)
    Write-Host ("[{0,-6}] {1}" -f $Status, $Message)
}

function ConvertTo-CommandLineArg {
    <#
    .SYNOPSIS
    Quotes one argument for a command line that will be re-parsed by Windows.
    .DESCRIPTION
    Start-Process joins an -ArgumentList array with single spaces and does not quote
    anything, so values containing spaces (paths, kernel cmdlines, shell commands)
    must be quoted here or the child process receives them split.
    #>
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $escaped = $Value -replace '"', '\"'
    return '"' + $escaped + '"'
}
