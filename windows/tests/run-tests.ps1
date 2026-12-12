# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
    Builds and runs the iDroidWin launcher tests and the shipped launcher self-test.

.DESCRIPTION
    Everything is built under windows/tests/artifacts/run-<timestamp>-<pid>/ so this can run
    beside other dotnet builds without touching windows/iDroidWin/bin or obj.  The test
    process gets IDROIDWIN_DATA and IDROIDWIN_TEST_TEMP pointing into the run directory, so
    no test touches the real %LOCALAPPDATA%\iDroidWin.

    Writes windows/tests/TEST_RESULTS.txt (test runner) and
    windows/tests/SELFTEST_RESULTS.txt (launcher --selftest capture).

.PARAMETER Configuration
    Build configuration, Release by default.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\run-tests.ps1

.NOTES
    Compatible with Windows PowerShell 5.1 and PowerShell 7.  If the machine's execution
    policy blocks unsigned scripts, use -ExecutionPolicy Bypass as in the example.
#>
[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Release')]
    [string]$Configuration = 'Release'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$testsDir = $PSScriptRoot
$repoRoot = Split-Path -Parent (Split-Path -Parent $testsDir)
$testsProject = Join-Path $testsDir 'iDroidWin.Tests.csproj'
$launcherProject = Join-Path $repoRoot 'windows\iDroidWin\iDroidWin.csproj'
$artifactsRoot = Join-Path $testsDir 'artifacts'
$runRoot = Join-Path $artifactsRoot ("run-{0}-{1}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID)
$resultsFile = Join-Path $testsDir 'TEST_RESULTS.txt'
$selftestCapture = Join-Path $testsDir 'SELFTEST_RESULTS.txt'

$previousData = $env:IDROIDWIN_DATA
$previousResults = $env:IDROIDWIN_TEST_RESULTS
$previousTemp = $env:IDROIDWIN_TEST_TEMP

New-Item -ItemType Directory -Force -Path $runRoot, (Join-Path $runRoot 'temp'), (Join-Path $runRoot 'data') | Out-Null
$env:IDROIDWIN_DATA = Join-Path $runRoot 'data'
$env:IDROIDWIN_TEST_RESULTS = $resultsFile
$env:IDROIDWIN_TEST_TEMP = Join-Path $runRoot 'temp'
$env:DOTNET_NOLOGO = '1'
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'

function Invoke-DotNetBuild {
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$ArtifactsPath,
        [Parameter(Mandatory)][string]$Label
    )

    Write-Host ''
    Write-Host "== build $Label =="
    & dotnet build $Project -c $Configuration --artifacts-path $ArtifactsPath --nologo -v:m -p:NuGetAudit=false
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet build failed for $Label (exit code $LASTEXITCODE)"
    }
}

function Find-BuiltBinary {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$FileName
    )

    $match = Get-ChildItem -Path $Root -Recurse -File -Filter $FileName -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -eq $match) {
        throw "built binary '$FileName' was not found under $Root"
    }
    return $match
}

$overallExit = 1
try {
    Invoke-DotNetBuild -Project $testsProject -ArtifactsPath (Join-Path $runRoot 'tests-build') -Label 'tests'
    Invoke-DotNetBuild -Project $launcherProject -ArtifactsPath (Join-Path $runRoot 'launcher-build') -Label 'launcher'

    $testExe = Find-BuiltBinary -Root (Join-Path $runRoot 'tests-build\bin') -FileName 'iDroidWin.Tests.exe'
    $launcherExe = Find-BuiltBinary -Root (Join-Path $runRoot 'launcher-build\bin') -FileName 'iDroidWin.exe'

    Write-Host ''
    Write-Host '== shipped launcher --selftest =='
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $launcherExe.FullName
    $startInfo.Arguments = '--selftest'
    $startInfo.UseShellExecute = $false
    $startInfo.WorkingDirectory = $launcherExe.DirectoryName
    $selftestProcess = [System.Diagnostics.Process]::Start($startInfo)
    if (-not $selftestProcess.WaitForExit(30000)) {
        try { $selftestProcess.Kill($true) } catch { }
        throw 'launcher --selftest timed out after 30 seconds'
    }
    $selftestExit = $selftestProcess.ExitCode
    Write-Host "launcher --selftest exit code: $selftestExit"

    $rawSelftestPath = Join-Path $launcherExe.DirectoryName 'selftest-result.txt'
    $rawSelftest = if (Test-Path -LiteralPath $rawSelftestPath) {
        Get-Content -LiteralPath $rawSelftestPath -Raw
    } else {
        ''
    }
    if (Test-Path -LiteralPath $rawSelftestPath) {
        Copy-Item -LiteralPath $rawSelftestPath -Destination (Join-Path $runRoot 'launcher-selftest-result.txt') -Force
    }
    $selftestPassed = $selftestExit -eq 0 -and $rawSelftest -match '(?m)^PASS\s*$'

    $capture = @(
        'iDroidWin shipped launcher --selftest'
        "command: `"$($launcherExe.FullName)`" --selftest"
        "date: $((Get-Date).ToString('o'))"
        "exit code: $selftestExit"
        "result file: $rawSelftestPath"
        '----- selftest-result.txt -----'
        $rawSelftest.TrimEnd()
    ) -join "`r`n"
    Set-Content -LiteralPath $selftestCapture -Value $capture -Encoding utf8
    Write-Host $capture

    Write-Host ''
    Write-Host '== iDroidWin.Tests =='
    & $testExe.FullName
    $testsExit = $LASTEXITCODE
    Write-Host "test runner exit code: $testsExit"

    $rawTestResults = if (Test-Path -LiteralPath $resultsFile) {
        Get-Content -LiteralPath $resultsFile -Raw
    } else {
        ''
    }
    if ($rawTestResults) {
        Write-Host ''
        Write-Host '----- TEST_RESULTS.txt -----'
        Write-Host $rawTestResults
    }
    $testsPassed = $testsExit -eq 0 -and $rawTestResults -match '(?m)^SUMMARY:'

    Write-Host ''
    Write-Host '== summary =='
    Write-Host ("launcher --selftest : {0} (exit {1})" -f $(if ($selftestPassed) { 'PASS' } else { 'FAIL' }), $selftestExit)
    Write-Host ("protocol tests      : {0} (exit {1})" -f $(if ($testsPassed) { 'PASS' } else { 'FAIL' }), $testsExit)
    Write-Host "TEST_RESULTS.txt    : $resultsFile"
    Write-Host "SELFTEST_RESULTS.txt: $selftestCapture"
    Write-Host "artifacts           : $runRoot"

    $overallExit = if ($testsPassed -and $selftestPassed) { 0 } else { 1 }
}
finally {
    $env:IDROIDWIN_DATA = $previousData
    $env:IDROIDWIN_TEST_RESULTS = $previousResults
    $env:IDROIDWIN_TEST_TEMP = $previousTemp
}

exit $overallExit
