# SPDX-License-Identifier: GPL-3.0-or-later
#
# Shared helpers for the iDroid Windows build scripts:
#   scripts/build-windows.ps1, scripts/test-windows.ps1, scripts/package-windows.ps1
#
# Dot-source this file; do not run it directly. It is compatible with Windows
# PowerShell 5.1 and PowerShell 7.x. The scripts deliberately stay ASCII-only so
# that Windows PowerShell 5.1, which assumes the ANSI code page for BOM-less
# script files, parses them correctly.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$CommonScriptDir = $PSScriptRoot
$RepoRoot = Split-Path -Parent $CommonScriptDir
$OutRoot = Join-Path $RepoRoot 'out'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-Timestamp {
    return (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
}

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host $Text -ForegroundColor Cyan
}

function Write-Step {
    param([string]$Text)
    Write-Host ('==> ' + $Text) -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Text)
    Write-Host ('    ' + $Text) -ForegroundColor Green
}

function Write-Warn {
    param([string]$Text)
    Write-Host ('    ' + $Text) -ForegroundColor Yellow
}

function Write-Fail {
    param([string]$Text)
    Write-Host ('    ' + $Text) -ForegroundColor Red
}

function Format-Bytes {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB ({1:N0} bytes)' -f ($Bytes / 1GB), $Bytes) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MiB ({1:N0} bytes)' -f ($Bytes / 1MB), $Bytes) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KiB ({1:N0} bytes)' -f ($Bytes / 1KB), $Bytes) }
    return ('{0:N0} bytes' -f $Bytes)
}

function Remove-Ansi {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $esc = [char]27
    return [regex]::Replace($Text, [regex]::Escape([string]$esc) + '\[[0-9;?]*[ -/]*[@-~]', '')
}

# Quotes one argument for ProcessStartInfo.Arguments. Arguments containing whitespace or
# double quotes are wrapped; backslashes before an embedded quote and a trailing backslash
# run are doubled so the Windows command-line parser keeps them literal (important for
# paths with spaces and for -p:OutputPath=<dir>\ arguments).
function Quote-Arg {
    param([string]$Arg)
    if ([string]::IsNullOrEmpty($Arg)) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg
    if ($escaped.Contains('"')) {
        $escaped = $escaped -replace '(\\*)"', '$1$1\"'
    }
    if ($escaped -match '\\+$') {
        $escaped = $escaped -replace '(\\+)$', '$1$1'
    }
    return '"' + $escaped + '"'
}

function Resolve-ToolPath {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Hint = ''
    )
    if ([string]::IsNullOrWhiteSpace($Name)) { throw ('Empty tool name. ' + $Hint) }
    if ($Name -match '[\\/]') {
        if (-not (Test-Path -LiteralPath $Name -PathType Leaf)) {
            throw ("'{0}' was not found. {1}" -f $Name, $Hint)
        }
        return (Resolve-Path -LiteralPath $Name).Path
    }
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd) {
        throw ("'{0}' was not found on PATH. {1}" -f $Name, $Hint)
    }
    return [string]$cmd.Source
}

function Find-ToolPathSilent {
    param([string]$Name)
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd) { return $null }
    return [string]$cmd.Source
}

function Get-HostGoArch {
    $arch = [string]$env:PROCESSOR_ARCHITECTURE
    switch ($arch.ToUpperInvariant()) {
        'AMD64' { return 'amd64' }
        'ARM64' { return 'arm64' }
        'X86' { return '386' }
        default { return 'amd64' }
    }
}

function Get-HostShellDescription {
    $edition = [string]$PSVersionTable.PSEdition
    if ([string]::IsNullOrEmpty($edition)) { $edition = 'Desktop' }
    $product = 'PowerShell'
    if ($edition -eq 'Desktop') { $product = 'Windows PowerShell' }
    return ('{0} {1} ({2})' -f $product, $PSVersionTable.PSVersion, $edition)
}

function Get-WindowsDescription {
    try {
        $key = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $name = [string]$key.ProductName
        $display = ''
        if ($null -ne $key.PSObject.Properties['DisplayVersion']) { $display = [string]$key.DisplayVersion }
        $build = ''
        if ($null -ne $key.PSObject.Properties['CurrentBuild']) { $build = [string]$key.CurrentBuild }
        $ubr = ''
        if ($null -ne $key.PSObject.Properties['UBR']) { $ubr = [string]$key.UBR }
        $version = $build
        if (-not [string]::IsNullOrEmpty($ubr)) { $version = $build + '.' + $ubr }
        return ('{0} {1} (build {2})' -f $name, $display, $version).Trim()
    } catch {
        return ('Windows ' + [Environment]::OSVersion.VersionString)
    }
}

function Get-HostExecutable {
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        $candidate = Join-Path $PSHOME 'powershell.exe'
    } else {
        $candidate = Join-Path $PSHOME 'pwsh.exe'
    }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    return (Get-Process -Id $PID).Path
}

function Get-RelativePath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return '' }
    $full = $Path
    try { $full = (Resolve-Path -LiteralPath $Path).Path } catch { }
    if ($full.StartsWith($RepoRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($RepoRoot.Length).TrimStart([char[]]@('\', '/'))
    }
    return $full
}

# Runs one external program and returns its real exit code, captured output, timing
# and timeout state. Uses System.Diagnostics.Process rather than Start-Process so
# that WinExe child processes (the WinForms launcher) are waited for reliably and
# the exit code is observable.
function Invoke-Native {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = '',
        [hashtable]$Environment = @{},
        [int]$TimeoutSeconds = 900
    )

    if ([string]::IsNullOrEmpty($WorkingDirectory)) { $WorkingDirectory = $RepoRoot }
    if (-not (Test-Path -LiteralPath $WorkingDirectory -PathType Container)) {
        throw ("Working directory '{0}' does not exist for {1}." -f $WorkingDirectory, $Label)
    }

    $exe = $FilePath
    if (Test-Path -LiteralPath $FilePath -PathType Leaf) {
        $exe = (Resolve-Path -LiteralPath $FilePath).Path
    } else {
        throw ("Executable '{0}' was not found for {1}." -f $FilePath, $Label)
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = (@($Arguments) | ForEach-Object { Quote-Arg ([string]$_) }) -join ' '
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $Utf8NoBom
    $psi.StandardErrorEncoding = $Utf8NoBom
    foreach ($key in $Environment.Keys) {
        $psi.EnvironmentVariables[[string]$key] = [string]$Environment[$key]
    }
    $display = ('"{0}" {1}' -f $psi.FileName, $psi.Arguments).TrimEnd()

    $startedAt = Get-Timestamp
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = $null
    $stdout = ''
    $stderr = ''
    $timedOut = $false
    $exitCode = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $timeoutMs = [int]$TimeoutSeconds * 1000
        if ($timeoutMs -le 0) { $timeoutMs = 900000 }
        $finished = $proc.WaitForExit($timeoutMs)
        if (-not $finished) {
            $timedOut = $true
            try { $proc.Kill() } catch { }
            try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
        } else {
            $exitCode = $proc.ExitCode
            $proc.WaitForExit()
        }
        try {
            if ($outTask.Wait(5000)) { $stdout = [string]$outTask.Result }
        } catch {
            $stdout = '(stdout could not be read: ' + $_.Exception.Message + ')'
        }
        try {
            if ($errTask.Wait(5000)) { $stderr = [string]$errTask.Result }
        } catch {
            $stderr = '(stderr could not be read: ' + $_.Exception.Message + ')'
        }
    } finally {
        if ($null -ne $proc) { try { $proc.Dispose() } catch { } }
        $sw.Stop()
    }

    return [pscustomobject]@{
        Label            = $Label
        CommandLine      = $display
        FilePath         = $exe
        Arguments        = (@($Arguments) -join ' ')
        WorkingDirectory = $WorkingDirectory
        StartedAt        = $startedAt
        FinishedAt       = (Get-Timestamp)
        DurationMs       = [long]$sw.ElapsedMilliseconds
        ExitCode         = $exitCode
        TimedOut         = $timedOut
        Succeeded        = ((-not $timedOut) -and ($exitCode -eq 0))
        StandardOutput   = $stdout
        StandardError    = $stderr
        Environment      = $Environment
    }
}

function Get-ArtifactInfo {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $null }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $file = Get-Item -LiteralPath $Path
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    return [pscustomobject]@{
        Path          = $file.FullName
        Length        = [long]$file.Length
        Human         = (Format-Bytes -Bytes ([long]$file.Length))
        LastWriteTime = $file.LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ss')
        Sha256        = $hash
    }
}

function Add-OutputTail {
    param(
        [System.Collections.Generic.List[string]]$Report,
        [string]$Indent,
        [string]$Text,
        [int]$MaxLines = 40
    )
    $clean = Remove-Ansi -Text $Text
    if ([string]::IsNullOrWhiteSpace($clean)) {
        $Report.Add($Indent + '(no output)')
        return
    }
    $lines = @($clean -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
    if ($lines.Count -gt $MaxLines) {
        $Report.Add(('{0}... {1} earlier line(s) omitted ...' -f $Indent, ($lines.Count - $MaxLines)))
        $lines = $lines[($lines.Count - $MaxLines)..($lines.Count - 1)]
    }
    foreach ($line in $lines) {
        $Report.Add($Indent + $line)
    }
}

function Add-CommandRecord {
    param(
        [System.Collections.Generic.List[string]]$Report,
        [string]$Indent,
        [string]$Title,
        $Record,
        [int]$MaxLines = 40
    )
    $Report.Add($Indent + $Title)
    $Report.Add($Indent + '  cmd: ' + $Record.CommandLine)
    $Report.Add($Indent + '  cwd: ' + $Record.WorkingDirectory)
    $Report.Add(('{0}  started: {1}  finished: {2}' -f $Indent, $Record.StartedAt, $Record.FinishedAt))
    if ($Record.TimedOut) {
        $Report.Add($Indent + ('  exit: TIMEOUT (killed after {0:N1}s; no exit code)' -f ($Record.DurationMs / 1000.0)))
    } else {
        $Report.Add($Indent + ('  exit: {0}   duration: {1:N2}s' -f $Record.ExitCode, ($Record.DurationMs / 1000.0)))
    }
    if (-not [string]::IsNullOrWhiteSpace($Record.StandardOutput)) {
        $Report.Add($Indent + '  stdout:')
        Add-OutputTail -Report $Report -Indent ($Indent + '    ') -Text $Record.StandardOutput -MaxLines $MaxLines
    }
    if (-not [string]::IsNullOrWhiteSpace($Record.StandardError)) {
        $Report.Add($Indent + '  stderr:')
        Add-OutputTail -Report $Report -Indent ($Indent + '    ') -Text $Record.StandardError -MaxLines ([Math]::Max(5, [int]($MaxLines / 2)))
    }
}

function Write-ReportFile {
    param(
        [string]$Path,
        [System.Collections.Generic.List[string]]$Lines
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $text = ($Lines -join "`r`n") + "`r`n"
    [System.IO.File]::WriteAllText($Path, $text, $Utf8NoBom)
}

function Get-ToolchainReportLines {
    param($Toolchain)
    $cxx = '(not found; C-only cgo)'
    if (-not [string]::IsNullOrEmpty($Toolchain.CxxPath)) { $cxx = $Toolchain.CxxPath }
    return @(
        ('go: {0}  [{1}]' -f $Toolchain.GoVersionText, $Toolchain.GoPath),
        ('dotnet SDK: {0}  [{1}]' -f $Toolchain.DotnetSdkVersion, $Toolchain.DotnetPath),
        ('desktop runtime: Microsoft.WindowsDesktop.App {0}' -f $Toolchain.DesktopRuntimeVersion),
        ('gcc: {0}  target {1}  [{2}]' -f $Toolchain.GccVersionLine, $Toolchain.GccTarget, $Toolchain.GccPath),
        ('cxx: {0}' -f $cxx),
        ('windows: {0}' -f $Toolchain.WindowsDescription),
        ('host go arch: {0}' -f $Toolchain.HostGoArch)
    )
}

function Assert-Toolchain {
    param(
        [string]$GoProxy = 'https://goproxy.cn,direct',
        [string]$CgoCompiler = 'gcc'
    )

    if ([Environment]::OSVersion.Version.Major -lt 10) {
        throw ('Windows 10 or Windows 11 is required; this host reports Windows {0}. See docs/BUILD_WINDOWS.md.' -f [Environment]::OSVersion.Version)
    }

    $goHint = 'Install Go 1.26 or newer from https://go.dev/dl/ (or run "winget install GoLang.Go"), then open a new terminal.'
    $goPath = Resolve-ToolPath -Name 'go' -Hint $goHint
    $goVersionRec = Invoke-Native -Label 'go version' -FilePath $goPath -Arguments @('version') -WorkingDirectory $RepoRoot -TimeoutSeconds 60
    if ($goVersionRec.ExitCode -ne 0) {
        throw ('"go version" failed with exit code {0}: {1}' -f $goVersionRec.ExitCode, $goVersionRec.StandardError.Trim())
    }
    $goVersionText = $goVersionRec.StandardOutput.Trim()
    if ($goVersionText -notmatch 'go(\d+)\.(\d+)') {
        throw ('Could not parse the Go version from: "{0}". {1}' -f $goVersionText, $goHint)
    }
    $goMajor = [int]$Matches[1]
    $goMinor = [int]$Matches[2]
    if (($goMajor -lt 1) -or (($goMajor -eq 1) -and ($goMinor -lt 26))) {
        throw ('Go 1.26 or newer is required (fwprep go.mod declares go 1.26.0); found "{0}". {1}' -f $goVersionText, $goHint)
    }
    if ($goVersionText -notmatch 'windows/') {
        throw ('The Go toolchain must be a Windows build; "go version" reports "{0}". Install the Windows Go distribution.' -f $goVersionText)
    }

    $dotnetHint = 'Install the .NET 10 SDK from https://dotnet.microsoft.com/download/dotnet/10.0 (or run "winget install Microsoft.DotNet.SDK.10").'
    $dotnetPath = Resolve-ToolPath -Name 'dotnet' -Hint $dotnetHint
    $sdkRec = Invoke-Native -Label 'dotnet --version' -FilePath $dotnetPath -Arguments @('--version') -WorkingDirectory $RepoRoot -TimeoutSeconds 60
    if ($sdkRec.ExitCode -ne 0) {
        throw ('"dotnet --version" failed with exit code {0}: {1}' -f $sdkRec.ExitCode, $sdkRec.StandardError.Trim())
    }
    $sdkVersion = $sdkRec.StandardOutput.Trim()
    if ($sdkVersion -notmatch '^(\d+)\.') {
        throw ('Could not parse the .NET SDK version from: "{0}". {1}' -f $sdkVersion, $dotnetHint)
    }
    if ([int]$Matches[1] -lt 10) {
        throw ('.NET 10 SDK or newer is required (the launcher targets net10.0-windows); found SDK {0}. {1}' -f $sdkVersion, $dotnetHint)
    }

    $rtRec = Invoke-Native -Label 'dotnet --list-runtimes' -FilePath $dotnetPath -Arguments @('--list-runtimes') -WorkingDirectory $RepoRoot -TimeoutSeconds 60
    if ($rtRec.ExitCode -ne 0) {
        throw ('"dotnet --list-runtimes" failed with exit code {0}. {1}' -f $rtRec.ExitCode, $dotnetHint)
    }
    $desktopRuntime = $null
    $runtimeMatches = [regex]::Matches($rtRec.StandardOutput, '(?m)^Microsoft\.WindowsDesktop\.App (\d+)\.(\d+)\.(\d+)')
    foreach ($match in $runtimeMatches) {
        if ([int]$match.Groups[1].Value -ge 10) {
            $desktopRuntime = $match.Groups[1].Value + '.' + $match.Groups[2].Value + '.' + $match.Groups[3].Value
        }
    }
    if ([string]::IsNullOrEmpty($desktopRuntime)) {
        throw ('The Microsoft.WindowsDesktop.App 10.x runtime is not installed; the framework-dependent launcher cannot run or pass --selftest. Install the .NET 10 Desktop Runtime (x64) from https://dotnet.microsoft.com/download/dotnet/10.0 ("winget install Microsoft.DotNet.DesktopRuntime.10").')
    }

    $gccHint = 'Install a 64-bit mingw-w64 GCC: "winget install BrechtSanders.WinLibs.POSIX.UCRT" or MSYS2 "pacman -S mingw-w64-ucrt-x86_64-gcc"; make sure gcc.exe is on PATH. The Microsoft C compiler cannot be used for this cgo build.'
    $gccPath = Resolve-ToolPath -Name $CgoCompiler -Hint $gccHint
    $gccVersionRec = Invoke-Native -Label 'gcc --version' -FilePath $gccPath -Arguments @('--version') -WorkingDirectory $RepoRoot -TimeoutSeconds 60
    if ($gccVersionRec.ExitCode -ne 0) {
        throw ('"gcc --version" failed with exit code {0}. {1}' -f $gccVersionRec.ExitCode, $gccHint)
    }
    $gccFirstLine = @($gccVersionRec.StandardOutput -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 }) | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($gccFirstLine)) { $gccFirstLine = 'unknown GCC version' }
    $targetRec = Invoke-Native -Label 'gcc -dumpmachine' -FilePath $gccPath -Arguments @('-dumpmachine') -WorkingDirectory $RepoRoot -TimeoutSeconds 60
    if ($targetRec.ExitCode -ne 0) {
        throw ('"gcc -dumpmachine" failed with exit code {0}. {1}' -f $targetRec.ExitCode, $gccHint)
    }
    $gccTarget = $targetRec.StandardOutput.Trim()
    if ($gccTarget -notmatch '^x86_64-.*mingw32') {
        throw ('gcc at "{0}" targets "{1}", not x86_64-w64-mingw32. fwprep uses cgo and needs a 64-bit mingw-w64 compiler; a 32-bit or non-mingw gcc produces unusable objects. {2}' -f $gccPath, $gccTarget, $gccHint)
    }

    $cxxPath = $null
    $gccDir = Split-Path -Parent $gccPath
    if (-not [string]::IsNullOrEmpty($gccDir)) {
        $candidate = Join-Path $gccDir 'g++.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $cxxPath = $candidate }
    }
    if ([string]::IsNullOrEmpty($cxxPath)) { $cxxPath = Find-ToolPathSilent -Name 'g++' }

    return [pscustomobject]@{
        GoPath                = $goPath
        GoVersionText         = $goVersionText
        GoMajor               = $goMajor
        GoMinor               = $goMinor
        DotnetPath            = $dotnetPath
        DotnetSdkVersion      = $sdkVersion
        DesktopRuntimeVersion = $desktopRuntime
        GccPath               = $gccPath
        GccVersionLine        = [string]$gccFirstLine
        GccTarget             = $gccTarget
        CxxPath               = $cxxPath
        WindowsDescription    = (Get-WindowsDescription)
        HostGoArch            = (Get-HostGoArch)
        GoProxy               = $GoProxy
        CgoCompiler           = $CgoCompiler
    }
}

function Get-GoBuildEnvironment {
    param(
        $Toolchain,
        [string]$GoProxy,
        [string]$Arch = 'amd64',
        [string]$Compiler = '',
        [string]$Cxx = ''
    )
    if ([string]::IsNullOrEmpty($Compiler)) { $Compiler = $Toolchain.GccPath }
    $envs = @{
        CGO_ENABLED = '1'
        GOOS        = 'windows'
        GOARCH      = $Arch
        CC          = $Compiler
        GOPROXY     = $GoProxy
    }
    if ([string]::IsNullOrEmpty($Cxx)) { $Cxx = [string]$Toolchain.CxxPath }
    if (-not [string]::IsNullOrEmpty($Cxx)) { $envs['CXX'] = $Cxx }
    return $envs
}

function Invoke-FwprepTests {
    param($Toolchain, [string]$GoProxy)
    $dir = Join-Path $RepoRoot 'src\tools\fwprep'
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'go.mod') -PathType Leaf)) {
        throw ('fwprep go.mod was not found under {0}.' -f $dir)
    }
    $envs = @{
        CGO_ENABLED = '1'
        GOOS        = 'windows'
        GOARCH      = $Toolchain.HostGoArch
        CC          = $Toolchain.GccPath
        GOPROXY     = $GoProxy
    }
    if (-not [string]::IsNullOrEmpty($Toolchain.CxxPath)) { $envs['CXX'] = $Toolchain.CxxPath }
    return Invoke-Native -Label 'fwprep go test' -FilePath $Toolchain.GoPath -Arguments @('test', './...', '-count=1') -WorkingDirectory $dir -Environment $envs -TimeoutSeconds 1800
}

function Get-RunningLauncherProcesses {
    param([string]$Directory)
    $found = @()
    foreach ($proc in @(Get-Process -Name 'iDroidWin' -ErrorAction SilentlyContinue)) {
        $processPath = $null
        try { $processPath = $proc.Path } catch { }
        if (-not [string]::IsNullOrEmpty($processPath)) {
            if ($processPath.StartsWith($Directory, [System.StringComparison]::OrdinalIgnoreCase)) {
                $found += [pscustomobject]@{ Id = $proc.Id; Path = $processPath }
            }
        }
    }
    return $found
}

function Publish-Launcher {
    param($Toolchain, [string]$Configuration, [string]$OutputDir)
    $project = Join-Path $RepoRoot 'windows\iDroidWin\iDroidWin.csproj'
    if (-not (Test-Path -LiteralPath $project -PathType Leaf)) {
        throw ('Launcher project was not found: {0}' -f $project)
    }
    # MSBuild's intermediate output normally lands in windows/iDroidWin/bin, where a
    # running launcher instance locks iDroidWin.exe. Redirect it under out/ so a build
    # can proceed while an older instance is open (only the publish target itself must
    # not be the directory that instance runs from).
    $intermediateDir = Join-Path $OutRoot 'msbuild\launcher'
    $running = @(Get-RunningLauncherProcesses -Directory $OutputDir)
    if ($running.Count -gt 0) {
        $pids = (($running | ForEach-Object { [string]$_.Id }) -join ', ')
        throw ("iDroidWin is running from '{0}' (PID(s): {1}). Close the launcher and rerun; Windows locks a running executable, so it cannot be replaced." -f $OutputDir, $pids)
    }
    if (Test-Path -LiteralPath $OutputDir) {
        Remove-Item -LiteralPath $OutputDir -Recurse -Force
    }
    if (Test-Path -LiteralPath $intermediateDir) {
        Remove-Item -LiteralPath $intermediateDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
    $arguments = @('publish', $project, '-c', $Configuration, '-r', 'win-x64', '-o', $OutputDir, '--self-contained', 'false', '--nologo', '-v', 'minimal', ('-p:OutputPath=' + $intermediateDir + '\'))
    $envs = @{
        DOTNET_CLI_UI_LANGUAGE             = 'en'
        DOTNET_NOLOGO                      = '1'
        DOTNET_CLI_TELEMETRY_OPTOUT        = '1'
        DOTNET_SKIP_FIRST_TIME_EXPERIENCE  = '1'
        NO_COLOR                           = '1'
    }
    $record = Invoke-Native -Label ('dotnet publish ' + $Configuration) -FilePath $Toolchain.DotnetPath -Arguments $arguments -WorkingDirectory $RepoRoot -Environment $envs -TimeoutSeconds 1800
    $exe = Join-Path $OutputDir 'iDroidWin.exe'
    $artifact = Get-ArtifactInfo -Path $exe
    $succeeded = ((-not $record.TimedOut) -and ($record.ExitCode -eq 0) -and ($null -ne $artifact) -and ($artifact.Length -gt 0))
    return [pscustomobject]@{
        Record          = $record
        OutputDir       = $OutputDir
        IntermediateDir = $intermediateDir
        ExePath         = $exe
        Artifact        = $artifact
        Succeeded       = $succeeded
    }
}

function Invoke-LauncherSelfTest {
    param(
        [string]$LauncherDir,
        [int]$TimeoutSeconds = 120
    )
    $exe = Join-Path $LauncherDir 'iDroidWin.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        throw ('Launcher executable was not found: {0}. Build it with scripts/build-windows.ps1 first.' -f $exe)
    }
    foreach ($name in @('selftest-start.txt', 'selftest-result.txt')) {
        $stale = Join-Path $LauncherDir $name
        if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Force }
    }
    $envs = @{ DOTNET_CLI_UI_LANGUAGE = 'en' }
    $record = Invoke-Native -Label 'launcher --selftest' -FilePath $exe -Arguments @('--selftest') -WorkingDirectory $LauncherDir -Environment $envs -TimeoutSeconds $TimeoutSeconds
    $resultPath = Join-Path $LauncherDir 'selftest-result.txt'
    # The launcher is a GUI-subsystem WinExe: the parent shell does not block on it,
    # so wait for the result file the selftest writes next to the executable.
    $deadline = (Get-Date).AddSeconds(15)
    while ((-not (Test-Path -LiteralPath $resultPath)) -and ((Get-Date) -lt $deadline)) {
        Start-Sleep -Milliseconds 200
    }
    $exists = Test-Path -LiteralPath $resultPath
    $text = ''
    if ($exists) { $text = [System.IO.File]::ReadAllText($resultPath) }
    $hasPass = ($text -match '(?m)^PASS\s*$')
    $hasFail = ($text -match '(?m)^FAIL')
    $passed = ((-not $record.TimedOut) -and ($record.ExitCode -eq 0) -and $exists -and $hasPass -and (-not $hasFail))
    return [pscustomobject]@{
        Record       = $record
        ResultPath   = $resultPath
        ResultExists = $exists
        ResultText   = $text
        Passed       = $passed
    }
}

function Get-ProjectVersion {
    $csproj = Join-Path $RepoRoot 'windows\iDroidWin\iDroidWin.csproj'
    if (Test-Path -LiteralPath $csproj -PathType Leaf) {
        $text = [System.IO.File]::ReadAllText($csproj)
        $match = [regex]::Match($text, '<Version>\s*([^<]+?)\s*</Version>')
        if ($match.Success) { return $match.Groups[1].Value.Trim() }
    }
    return '0.0.0-local'
}
