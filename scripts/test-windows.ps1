#Requires -Version 5.1
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Runs the Windows test surface of the iDroid port and writes out/test-report.txt:
#   - fwprep Go tests (src/tools/fwprep, cgo, host architecture);
#   - the launcher's headless --selftest (publishes out/launcher first if missing);
#   - windows/tests projects with "dotnet test", when that directory exists;
#   - aggregate PASS/FAIL and a nonzero exit code when anything failed.
#
# Usage (from any directory):
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-windows.ps1
#   pwsh -File scripts/test-windows.ps1 -Configuration Release

[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Release')][string]$Configuration = 'Release',
    [string]$GoProxy = 'https://goproxy.cn,direct',
    [string]$CgoCompiler = 'gcc'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'common.ps1')

$reportPath = Join-Path $OutRoot 'test-report.txt'
$launcherDir = Join-Path $OutRoot 'launcher'
$launcherExe = Join-Path $launcherDir 'iDroidWin.exe'
$testsDir = Join-Path $RepoRoot 'windows\tests'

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

$report.Add('iDroid Windows test report')
$report.Add(('=' * 72))
$report.Add('generated: ' + (Get-Timestamp))
$report.Add('host: ' + (Get-WindowsDescription))
$report.Add('shell: ' + (Get-HostShellDescription))
$report.Add('repo: ' + $RepoRoot)
$report.Add('configuration: ' + $Configuration)
$report.Add(('options: GoProxy={0} CgoCompiler={1}' -f $GoProxy, $CgoCompiler))
$report.Add('')

try {
    Write-Step 'Checking prerequisites (Go, .NET SDK and Desktop runtime, mingw-w64 gcc)'
    $report.Add('== prerequisites ==')
    try {
        $toolchain = Assert-Toolchain -GoProxy $GoProxy -CgoCompiler $CgoCompiler
        foreach ($line in (Get-ToolchainReportLines -Toolchain $toolchain)) { $report.Add('  ' + $line) }
        Write-Ok $toolchain.GoVersionText
        Write-Ok ('dotnet SDK ' + $toolchain.DotnetSdkVersion + ', Microsoft.WindowsDesktop.App ' + $toolchain.DesktopRuntimeVersion)
        Write-Ok ('gcc ' + $toolchain.GccVersionLine + ' target ' + $toolchain.GccTarget)
    } catch {
        $fatal = $_.Exception.Message
        $report.Add('  FAIL: ' + $fatal)
        Add-Fail ('prerequisites: ' + $fatal)
    }

    if ($null -eq $fatal) {
        Write-Step 'Running fwprep Go tests'
        $report.Add('')
        $report.Add('== fwprep tests ==')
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

        Write-Step 'Running the launcher selftest'
        $report.Add('')
        $report.Add('== launcher selftest ==')
        if (-not (Test-Path -LiteralPath $launcherExe -PathType Leaf)) {
            Write-Step 'Launcher executable is missing; publishing it before the selftest'
            $report.Add('  out\launcher\iDroidWin.exe is missing; publishing it first.')
            try {
                $setupRec = Publish-Launcher -Toolchain $toolchain -Configuration $Configuration -OutputDir $launcherDir
                Add-CommandRecord -Report $report -Indent '  ' -Title 'dotnet publish (win-x64, setup)' -Record $setupRec.Record -MaxLines 40
                if ($setupRec.Succeeded) {
                    Add-Pass ('launcher setup publish: out\launcher\iDroidWin.exe, ' + $setupRec.Artifact.Human)
                } else {
                    Add-Fail ('launcher setup publish failed: exit ' + $setupRec.Record.ExitCode + ', no usable iDroidWin.exe')
                }
            } catch {
                Add-Fail ('launcher setup publish error: ' + $_.Exception.Message)
                $report.Add('  exception: ' + $_.Exception.ToString())
            }
        }
        if (Test-Path -LiteralPath $launcherExe -PathType Leaf) {
            try {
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
            } catch {
                Add-Fail ('launcher selftest error: ' + $_.Exception.Message)
                $report.Add('  exception: ' + $_.Exception.ToString())
            }
        } else {
            Add-Skip 'launcher selftest (no launcher executable to test)'
        }

        Write-Step 'Running windows/tests (project harness when available)'
        $report.Add('')
        $report.Add('== windows/tests ==')
        if (-not (Test-Path -LiteralPath $testsDir -PathType Container)) {
            $report.Add('  windows\tests does not exist in this checkout; nothing to run.')
            Add-Skip 'windows/tests (windows\tests does not exist)'
        } else {
            $testEnv = @{
                DOTNET_CLI_UI_LANGUAGE            = 'en'
                DOTNET_NOLOGO                     = '1'
                DOTNET_CLI_TELEMETRY_OPTOUT       = '1'
                DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
                NO_COLOR                          = '1'
            }
            $harness = Join-Path $testsDir 'run-tests.ps1'
            if (Test-Path -LiteralPath $harness -PathType Leaf) {
                # windows/tests is a console test runner, not an xUnit project: "dotnet test"
                # would only build it. Run the project's own harness so the protocol and
                # config tests actually execute and write TEST_RESULTS.txt.
                Write-Step 'Running windows\tests\run-tests.ps1'
                try {
                    $harnessRec = Invoke-Native -Label 'windows/tests run-tests.ps1' -FilePath (Get-HostExecutable) -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $harness, '-Configuration', $Configuration) -WorkingDirectory $testsDir -Environment $testEnv -TimeoutSeconds 1800
                    Add-CommandRecord -Report $report -Indent '  ' -Title 'windows\tests\run-tests.ps1' -Record $harnessRec -MaxLines 80
                    $resultsFile = Join-Path $testsDir 'TEST_RESULTS.txt'
                    $selftestFile = Join-Path $testsDir 'SELFTEST_RESULTS.txt'
                    $resultsPresent = Test-Path -LiteralPath $resultsFile -PathType Leaf
                    $selftestPresent = Test-Path -LiteralPath $selftestFile -PathType Leaf
                    $report.Add('  TEST_RESULTS.txt: ' + (Get-RelativePath -Path $resultsFile) + ' (exists: ' + $resultsPresent + ')')
                    $report.Add('  SELFTEST_RESULTS.txt: ' + (Get-RelativePath -Path $selftestFile) + ' (exists: ' + $selftestPresent + ')')
                    if ($resultsPresent) {
                        $resultsText = [System.IO.File]::ReadAllText($resultsFile)
                        $summaryLine = @($resultsText -split "`r?`n" | Where-Object { $_ -match '^SUMMARY:' }) | Select-Object -First 1
                        if (-not [string]::IsNullOrWhiteSpace($summaryLine)) { $report.Add('  results summary: ' + $summaryLine) }
                        $report.Add('  results tail:')
                        Add-OutputTail -Report $report -Indent '    ' -Text $resultsText -MaxLines 25
                    }
                    if ((-not $harnessRec.TimedOut) -and ($harnessRec.ExitCode -eq 0) -and $resultsPresent) {
                        Add-Pass 'windows/tests: run-tests.ps1 (exit 0, TEST_RESULTS.txt written)'
                    } elseif ($harnessRec.TimedOut) {
                        Add-Fail 'windows/tests: run-tests.ps1 timed out'
                    } elseif ($harnessRec.ExitCode -ne 0) {
                        Add-Fail ('windows/tests: run-tests.ps1 exited ' + $harnessRec.ExitCode)
                    } else {
                        Add-Fail 'windows/tests: run-tests.ps1 exited 0 but wrote no TEST_RESULTS.txt'
                    }
                } catch {
                    Add-Fail ('windows/tests harness error: ' + $_.Exception.Message)
                    $report.Add('  exception: ' + $_.Exception.ToString())
                }
            } else {
                $projects = @(Get-ChildItem -LiteralPath $testsDir -Recurse -Filter *.csproj -File -ErrorAction SilentlyContinue | Sort-Object FullName)
                if ($projects.Count -eq 0) {
                    $report.Add('  windows\tests exists but contains no .csproj project.')
                    Add-Skip 'windows/tests (no .csproj and no run-tests.ps1 found)'
                } else {
                    foreach ($project in $projects) {
                        $relative = Get-RelativePath -Path $project.FullName
                        $projectText = [System.IO.File]::ReadAllText($project.FullName)
                        $isTestProject = (($projectText -match 'Microsoft\.NET\.Test\.Sdk') -or ($projectText -match '<IsTestProject>\s*true\s*</IsTestProject>'))
                        $isExe = ($projectText -match '<OutputType>\s*Exe\s*</OutputType>')
                        try {
                            if ($isTestProject) {
                                $dotnetTestRec = Invoke-Native -Label ('dotnet test ' + $project.Name) -FilePath $toolchain.DotnetPath -Arguments @('test', $project.FullName, '-c', $Configuration, '--nologo', '-v', 'minimal') -WorkingDirectory $RepoRoot -Environment $testEnv -TimeoutSeconds 1800
                                Add-CommandRecord -Report $report -Indent '  ' -Title ('dotnet test ' + $relative) -Record $dotnetTestRec -MaxLines 60
                                if ((-not $dotnetTestRec.TimedOut) -and ($dotnetTestRec.ExitCode -eq 0)) {
                                    Add-Pass ('windows/tests: ' + $relative)
                                } elseif ($dotnetTestRec.TimedOut) {
                                    Add-Fail ('windows/tests timed out: ' + $relative)
                                } else {
                                    Add-Fail ('windows/tests failed (exit ' + $dotnetTestRec.ExitCode + '): ' + $relative)
                                }
                            } elseif ($isExe) {
                                $runRec = Invoke-Native -Label ('dotnet run ' + $project.Name) -FilePath $toolchain.DotnetPath -Arguments @('run', '--project', $project.FullName, '-c', $Configuration, '--nologo') -WorkingDirectory $RepoRoot -Environment $testEnv -TimeoutSeconds 1800
                                Add-CommandRecord -Report $report -Indent '  ' -Title ('dotnet run ' + $relative) -Record $runRec -MaxLines 60
                                if ((-not $runRec.TimedOut) -and ($runRec.ExitCode -eq 0)) {
                                    Add-Pass ('windows/tests: ' + $relative + ' (console runner)')
                                } elseif ($runRec.TimedOut) {
                                    Add-Fail ('windows/tests timed out: ' + $relative)
                                } else {
                                    Add-Fail ('windows/tests failed (exit ' + $runRec.ExitCode + '): ' + $relative)
                                }
                            } else {
                                Add-Skip ('windows/tests project without a test SDK or Exe output: ' + $relative)
                            }
                        } catch {
                            Add-Fail ('windows/tests error (' + $relative + '): ' + $_.Exception.Message)
                            $report.Add('  exception: ' + $_.Exception.ToString())
                        }
                    }
                }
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
$report.Add(('aggregate: {0} passed, {1} failed, {2} skipped' -f $script:passes, $script:failures, $script:skips))

$exitCode = 0
$resultText = 'PASS'
if (($null -ne $fatal) -or ($script:failures -gt 0)) {
    $resultText = 'FAIL'
    $exitCode = 1
}
$report.Add('RESULT: ' + $resultText)
$report.Add('report: ' + $reportPath)
Write-ReportFile -Path $reportPath -Lines $report

Write-Section ('RESULT: ' + $resultText)
Write-Host ('Report: ' + $reportPath)
exit $exitCode
