#Requires -Version 5.1
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds the Windows pieces of the iDroid port and writes out/build-report.txt:
#   - fwprep.exe for windows/amd64 with CGO_ENABLED=1 and mingw-w64 gcc; an arm64
#     build is attempted only when a real aarch64-w64-mingw32-gcc exists;
#   - the WinForms launcher (win-x64, framework-dependent single file, out/launcher);
#   - fwprep's Go tests and the launcher's headless --selftest;
#   - a report with every command, tool version, exit code, artifact size and time.
#
# Usage (from any directory):
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/build-windows.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/build-windows.ps1 -SkipFwprep
#   pwsh -File scripts/build-windows.ps1 -GoProxy https://proxy.golang.org,direct

[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Release')][string]$Configuration = 'Release',
    [switch]$SkipFwprep,
    [switch]$SkipLauncher,
    [string]$GoProxy = 'https://goproxy.cn,direct',
    [string]$CgoCompiler = 'gcc'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'common.ps1')

$reportPath = Join-Path $OutRoot 'build-report.txt'
$fwprepDir = Join-Path $RepoRoot 'src\tools\fwprep'
$fwprepExe = Join-Path $OutRoot 'bin\fwprep.exe'
$arm64Exe = Join-Path $OutRoot 'bin\arm64\fwprep.exe'
$launcherDir = Join-Path $OutRoot 'launcher'

New-Item -ItemType Directory -Force -Path $OutRoot | Out-Null

$report = New-Object 'System.Collections.Generic.List[string]'
$summary = New-Object 'System.Collections.Generic.List[string]'
$script:passes = 0
$script:failures = 0
$script:skips = 0
$fatal = $null
$toolchain = $null

function Add-Pass {
    param([string]$Text)
    $script:passes++
    $summary.Add('PASS  ' + $Text)
    Write-Ok $Text
}

function Add-Fail {
    param([string]$Text)
    $script:failures++
    $summary.Add('FAIL  ' + $Text)
    Write-Fail $Text
}

function Add-Skip {
    param([string]$Text)
    $script:skips++
    $summary.Add('SKIP  ' + $Text)
    Write-Warn $Text
}

$report.Add('iDroid Windows build report')
$report.Add(('=' * 72))
$report.Add('generated: ' + (Get-Timestamp))
$report.Add('host: ' + (Get-WindowsDescription))
$report.Add('shell: ' + (Get-HostShellDescription))
$report.Add('repo: ' + $RepoRoot)
$report.Add('configuration: ' + $Configuration)
$report.Add(('options: SkipFwprep={0} SkipLauncher={1} GoProxy={2} CgoCompiler={3}' -f $SkipFwprep.IsPresent, $SkipLauncher.IsPresent, $GoProxy, $CgoCompiler))
$report.Add('')

try {
    Write-Step 'Checking prerequisites (Go, .NET SDK and Desktop runtime, mingw-w64 gcc)'
    $report.Add('== prerequisites ==')
    try {
        $toolchain = Assert-Toolchain -GoProxy $GoProxy -CgoCompiler $CgoCompiler
        $toolchainLines = Get-ToolchainReportLines -Toolchain $toolchain
        foreach ($line in $toolchainLines) { $report.Add('  ' + $line) }
        Write-Ok $toolchain.GoVersionText
        Write-Ok ('dotnet SDK ' + $toolchain.DotnetSdkVersion + ', Microsoft.WindowsDesktop.App ' + $toolchain.DesktopRuntimeVersion)
        Write-Ok ('gcc ' + $toolchain.GccVersionLine + ' target ' + $toolchain.GccTarget)
    } catch {
        $fatal = $_.Exception.Message
        $report.Add('  FAIL: ' + $fatal)
        Add-Fail ('prerequisites: ' + $fatal)
    }

    if ($null -eq $fatal) {
        if ($SkipFwprep) {
            Write-Step 'Skipping fwprep (-SkipFwprep)'
            $report.Add('')
            $report.Add('== fwprep (windows/amd64, cgo) ==')
            $report.Add('SKIPPED by -SkipFwprep: no fwprep build, smoke test or Go test was run.')
            Add-Skip 'fwprep build and tests (-SkipFwprep)'
        } else {
            Write-Step 'Building fwprep.exe for windows/amd64 with CGO_ENABLED=1'
            $report.Add('')
            $report.Add('== fwprep (windows/amd64, cgo) ==')
            try {
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $fwprepExe) | Out-Null
                if (Test-Path -LiteralPath $fwprepExe) { Remove-Item -LiteralPath $fwprepExe -Force }
                $goEnv = Get-GoBuildEnvironment -Toolchain $toolchain -GoProxy $GoProxy -Arch 'amd64'
                $buildRec = Invoke-Native -Label 'fwprep go build (amd64)' -FilePath $toolchain.GoPath -Arguments @('build', '-trimpath', '-buildvcs=false', '-o', $fwprepExe, '.') -WorkingDirectory $fwprepDir -Environment $goEnv -TimeoutSeconds 1800
                Add-CommandRecord -Report $report -Indent '  ' -Title 'go build (amd64)' -Record $buildRec -MaxLines 40
                $fwprepArtifact = Get-ArtifactInfo -Path $fwprepExe
                $buildOk = ((-not $buildRec.TimedOut) -and ($buildRec.ExitCode -eq 0) -and ($null -ne $fwprepArtifact) -and ($fwprepArtifact.Length -gt 0))
                if ($buildRec.TimedOut) {
                    Add-Fail 'fwprep build (amd64) timed out'
                } elseif ($buildRec.ExitCode -ne 0) {
                    Add-Fail ('fwprep build (amd64) exited ' + $buildRec.ExitCode)
                } elseif ($null -eq $fwprepArtifact) {
                    Add-Fail 'fwprep build (amd64) reported success but out\bin\fwprep.exe is not on disk'
                } else {
                    Add-Pass ('fwprep build (amd64): out\bin\fwprep.exe, ' + $fwprepArtifact.Human)
                    $report.Add('  artifact: ' + $fwprepArtifact.Path)
                    $report.Add(('  size: {0:N0} bytes   modified: {1}' -f $fwprepArtifact.Length, $fwprepArtifact.LastWriteTime))
                    $report.Add('  sha256: ' + $fwprepArtifact.Sha256)
                }

                if ($buildOk) {
                    $smokeRec = Invoke-Native -Label 'fwprep smoke (no arguments)' -FilePath $fwprepExe -Arguments @() -WorkingDirectory $fwprepDir -TimeoutSeconds 60
                    $report.Add('')
                    $report.Add('-- fwprep smoke test (no arguments must print usage and exit 2) --')
                    Add-CommandRecord -Report $report -Indent '  ' -Title 'fwprep.exe (no arguments)' -Record $smokeRec -MaxLines 10
                    $smokeOk = ((-not $smokeRec.TimedOut) -and ($smokeRec.ExitCode -eq 2) -and ($smokeRec.StandardError -match 'usage: fwprep'))
                    if ($smokeOk) {
                        Add-Pass 'fwprep smoke test (usage on stderr, exit code 2)'
                    } else {
                        $observed = 'no exit code'
                        if (-not $smokeRec.TimedOut) { $observed = [string]$smokeRec.ExitCode }
                        Add-Fail ('fwprep smoke test failed: expected usage exit code 2, got ' + $observed)
                    }
                }
            } catch {
                Add-Fail ('fwprep build (amd64) error: ' + $_.Exception.Message)
                $report.Add('  exception: ' + $_.Exception.ToString())
            }

            Write-Step 'Running fwprep Go tests'
            $report.Add('')
            $report.Add('-- fwprep tests --')
            try {
                $testRec = Invoke-FwprepTests -Toolchain $toolchain -GoProxy $GoProxy
                Add-CommandRecord -Report $report -Indent '  ' -Title 'go test ./... -count=1' -Record $testRec -MaxLines 60
                $okPackages = @($testRec.StandardOutput -split "`r?`n" | Where-Object { $_ -match '^ok\s' })
                $failLines = @(($testRec.StandardOutput + "`n" + $testRec.StandardError) -split "`r?`n" | Where-Object { $_ -match '^FAIL' })
                $testsOk = ((-not $testRec.TimedOut) -and ($testRec.ExitCode -eq 0) -and ($okPackages.Count -ge 1) -and ($failLines.Count -eq 0))
                if ($testsOk) {
                    Add-Pass ('fwprep tests: ' + $okPackages.Count + ' package(s) ok')
                } elseif ($testRec.TimedOut) {
                    Add-Fail 'fwprep tests timed out'
                } elseif ($testRec.ExitCode -ne 0) {
                    Add-Fail ('fwprep tests failed (exit ' + $testRec.ExitCode + ')')
                } else {
                    Add-Fail 'fwprep tests produced no "ok" package line'
                }
            } catch {
                Add-Fail ('fwprep tests error: ' + $_.Exception.Message)
                $report.Add('  exception: ' + $_.Exception.ToString())
            }

            Write-Step 'Checking for an arm64 cgo cross-compiler'
            $report.Add('')
            $report.Add('-- fwprep arm64 (optional; only a real cross-compiler is used) --')
            $armGcc = Find-ToolPathSilent -Name 'aarch64-w64-mingw32-gcc'
            if ([string]::IsNullOrEmpty($armGcc)) {
                Add-Skip 'fwprep arm64 build (aarch64-w64-mingw32-gcc not found)'
                $report.Add('  SKIPPED: aarch64-w64-mingw32-gcc is not on PATH.')
                $report.Add('  No arm64 artifact was produced or claimed.')
                $report.Add('  The x86_64 gcc above cannot build arm64 cgo objects; do not point CC at it for GOARCH=arm64.')
            } else {
                try {
                    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $arm64Exe) | Out-Null
                    if (Test-Path -LiteralPath $arm64Exe) { Remove-Item -LiteralPath $arm64Exe -Force }
                    $armCxx = $null
                    $armDir = Split-Path -Parent $armGcc
                    if (-not [string]::IsNullOrEmpty($armDir)) {
                        $armCandidate = Join-Path $armDir 'aarch64-w64-mingw32-g++.exe'
                        if (Test-Path -LiteralPath $armCandidate -PathType Leaf) { $armCxx = $armCandidate }
                    }
                    if ([string]::IsNullOrEmpty($armCxx)) { $armCxx = Find-ToolPathSilent -Name 'aarch64-w64-mingw32-g++' }
                    $armEnv = @{
                        CGO_ENABLED = '1'
                        GOOS        = 'windows'
                        GOARCH      = 'arm64'
                        CC          = $armGcc
                        GOPROXY     = $GoProxy
                    }
                    if (-not [string]::IsNullOrEmpty($armCxx)) { $armEnv['CXX'] = $armCxx }
                    $armRec = Invoke-Native -Label 'fwprep go build (arm64)' -FilePath $toolchain.GoPath -Arguments @('build', '-trimpath', '-buildvcs=false', '-o', $arm64Exe, '.') -WorkingDirectory $fwprepDir -Environment $armEnv -TimeoutSeconds 1800
                    Add-CommandRecord -Report $report -Indent '  ' -Title 'go build (arm64)' -Record $armRec -MaxLines 40
                    $armArtifact = Get-ArtifactInfo -Path $arm64Exe
                    if ((-not $armRec.TimedOut) -and ($armRec.ExitCode -eq 0) -and ($null -ne $armArtifact) -and ($armArtifact.Length -gt 0)) {
                        Add-Pass ('fwprep build (arm64): out\bin\arm64\fwprep.exe, ' + $armArtifact.Human)
                        $report.Add('  artifact: ' + $armArtifact.Path)
                        $report.Add(('  size: {0:N0} bytes   modified: {1}' -f $armArtifact.Length, $armArtifact.LastWriteTime))
                        $report.Add('  sha256: ' + $armArtifact.Sha256)
                    } elseif ($armRec.TimedOut) {
                        Add-Fail 'fwprep build (arm64) timed out'
                    } else {
                        Add-Fail ('fwprep build (arm64) failed (exit ' + $armRec.ExitCode + ' or missing artifact)')
                    }
                } catch {
                    Add-Fail ('fwprep build (arm64) error: ' + $_.Exception.Message)
                    $report.Add('  exception: ' + $_.Exception.ToString())
                }
            }
        }

        if ($SkipLauncher) {
            Write-Step 'Skipping launcher (-SkipLauncher)'
            $report.Add('')
            $report.Add('== launcher (WinForms, win-x64) ==')
            $report.Add('SKIPPED by -SkipLauncher: no publish and no --selftest was run.')
            Add-Skip 'launcher publish and selftest (-SkipLauncher)'
        } else {
            Write-Step 'Publishing iDroidWin launcher (win-x64, framework-dependent single file)'
            $report.Add('')
            $report.Add('== launcher (WinForms, win-x64) ==')
            try {
                $publishRec = Publish-Launcher -Toolchain $toolchain -Configuration $Configuration -OutputDir $launcherDir
                Add-CommandRecord -Report $report -Indent '  ' -Title 'dotnet publish (win-x64)' -Record $publishRec.Record -MaxLines 40
                if ($publishRec.Succeeded) {
                    Add-Pass ('launcher publish: out\launcher\iDroidWin.exe, ' + $publishRec.Artifact.Human)
                    $report.Add('  artifact: ' + $publishRec.Artifact.Path)
                    $report.Add(('  size: {0:N0} bytes   modified: {1}' -f $publishRec.Artifact.Length, $publishRec.Artifact.LastWriteTime))
                    $report.Add('  sha256: ' + $publishRec.Artifact.Sha256)
                    $report.Add('  MSBuild intermediate output: ' + (Get-RelativePath -Path $publishRec.IntermediateDir) + '\ (outside the project bin, so a running launcher cannot lock it)')
                    $report.Add('  published files:')
                    foreach ($file in (Get-ChildItem -LiteralPath $launcherDir -File | Sort-Object Name)) {
                        $report.Add(('    {0}  {1:N0} bytes' -f $file.Name, $file.Length))
                    }

                    Write-Step 'Running launcher selftest (headless, mock panel server)'
                    $report.Add('')
                    $report.Add('-- launcher --selftest --')
                    $selftestRec = Invoke-LauncherSelfTest -LauncherDir $launcherDir -TimeoutSeconds 120
                    Add-CommandRecord -Report $report -Indent '  ' -Title 'iDroidWin.exe --selftest' -Record $selftestRec.Record -MaxLines 20
                    $startPath = Join-Path $launcherDir 'selftest-start.txt'
                    $startState = 'missing'
                    if (Test-Path -LiteralPath $startPath) { $startState = 'present' }
                    $report.Add('  selftest-start.txt: ' + $startState)
                    $report.Add('  selftest-result.txt: ' + (Get-RelativePath -Path $selftestRec.ResultPath) + ' (exists: ' + $selftestRec.ResultExists + ')')
                    if (-not [string]::IsNullOrWhiteSpace($selftestRec.ResultText)) {
                        $report.Add('  result:')
                        Add-OutputTail -Report $report -Indent '    ' -Text $selftestRec.ResultText -MaxLines 20
                    }
                    if ($selftestRec.Passed) {
                        Add-Pass 'launcher selftest (exit 0, PASS)'
                    } elseif ($selftestRec.Record.TimedOut) {
                        Add-Fail 'launcher selftest timed out'
                    } else {
                        Add-Fail ('launcher selftest failed: exit ' + $selftestRec.Record.ExitCode + ', result file exists=' + $selftestRec.ResultExists)
                    }
                } else {
                    Add-Fail ('launcher publish failed: exit ' + $publishRec.Record.ExitCode + ', no usable out\launcher\iDroidWin.exe')
                    Add-Skip 'launcher selftest (no launcher artifact to test)'
                }
            } catch {
                Add-Fail ('launcher publish error: ' + $_.Exception.Message)
                $report.Add('  exception: ' + $_.Exception.ToString())
            }
        }
    }
} catch {
    Add-Fail ('unexpected error: ' + $_.Exception.Message)
    $report.Add('')
    $report.Add('FATAL: ' + $_.Exception.ToString())
    if ($null -eq $fatal) { $fatal = $_.Exception.Message }
}

$report.Add('')
$report.Add('== results ==')
foreach ($line in $summary) { $report.Add($line) }
$report.Add('')
$report.Add(('summary: {0} passed, {1} failed, {2} skipped' -f $script:passes, $script:failures, $script:skips))

$exitCode = 0
$resultText = 'SUCCESS'
if ($null -ne $fatal) {
    $resultText = 'FAIL (prerequisites)'
    $exitCode = 1
} elseif ($script:failures -gt 0) {
    $resultText = 'FAIL'
    $exitCode = 1
} elseif ($script:passes -eq 0) {
    $resultText = 'SKIPPED (nothing built)'
    $exitCode = 0
}
$report.Add('RESULT: ' + $resultText)
$report.Add('report: ' + $reportPath)
Write-ReportFile -Path $reportPath -Lines $report

Write-Section ('RESULT: ' + $resultText)
Write-Host ('Report: ' + $reportPath)
if ($exitCode -ne 0) {
    Write-Host ('Failed steps: ' + $script:failures + ' (see the report above)') -ForegroundColor Red
}
exit $exitCode
