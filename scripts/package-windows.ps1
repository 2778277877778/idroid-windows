#Requires -Version 5.1
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds the portable Windows package and zip, and writes out/package-report.txt:
#   out/package/iDroidWin-<version>-win-x64/
#       iDroidWin.exe, fwprep.exe, BUILD-INFO.txt, docs/, runtime/ (when present)
#   out/iDroidWin-<version>-win-x64.zip
#
# The script never writes to dist/ (another process owns that directory). Running it
# again replaces only its own out/package and zip artifacts.
#
# Usage (from any directory):
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/package-windows.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/package-windows.ps1 -SkipBuild

[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Release')][string]$Configuration = 'Release',
    [switch]$SkipBuild,
    [string]$GoProxy = 'https://goproxy.cn,direct',
    [string]$CgoCompiler = 'gcc'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'common.ps1')

$reportPath = Join-Path $OutRoot 'package-report.txt'
$launcherExe = Join-Path $OutRoot 'launcher\iDroidWin.exe'
$fwprepExe = Join-Path $OutRoot 'bin\fwprep.exe'
$packageRoot = Join-Path $OutRoot 'package'
$buildScript = Join-Path $PSScriptRoot 'build-windows.ps1'

New-Item -ItemType Directory -Force -Path $OutRoot | Out-Null

$report = New-Object 'System.Collections.Generic.List[string]'
$summary = New-Object 'System.Collections.Generic.List[string]'
$script:passes = 0
$script:failures = 0
$script:skips = 0
$fatal = $null
$toolchain = $null
$canPackage = $true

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

$report.Add('iDroid Windows package report')
$report.Add(('=' * 72))
$report.Add('generated: ' + (Get-Timestamp))
$report.Add('host: ' + (Get-WindowsDescription))
$report.Add('shell: ' + (Get-HostShellDescription))
$report.Add('repo: ' + $RepoRoot)
$report.Add('configuration: ' + $Configuration)
$report.Add(('options: SkipBuild={0} GoProxy={1} CgoCompiler={2}' -f $SkipBuild.IsPresent, $GoProxy, $CgoCompiler))
$report.Add('dist/: not touched by this script')
$report.Add('')

try {
    if (-not $SkipBuild) {
        Write-Step 'Checking prerequisites before building'
        $report.Add('== prerequisites ==')
        try {
            $toolchain = Assert-Toolchain -GoProxy $GoProxy -CgoCompiler $CgoCompiler
            foreach ($line in (Get-ToolchainReportLines -Toolchain $toolchain)) { $report.Add('  ' + $line) }
            Write-Ok $toolchain.GoVersionText
        } catch {
            $fatal = $_.Exception.Message
            $report.Add('  FAIL: ' + $fatal)
            Add-Fail ('prerequisites: ' + $fatal)
            $canPackage = $false
        }
    } else {
        $report.Add('== prerequisites ==')
        $report.Add('  SKIPPED: -SkipBuild uses the artifacts already under out/.')
    }

    if (($null -eq $fatal) -and $canPackage) {
        if ($SkipBuild) {
            Write-Step 'Skipping build (-SkipBuild)'
            $report.Add('')
            $report.Add('== build ==')
            $report.Add('SKIPPED by -SkipBuild: packaging the existing artifacts under out/.')
            Add-Skip 'build-windows.ps1 (-SkipBuild)'
        } else {
            Write-Step 'Running scripts/build-windows.ps1'
            $report.Add('')
            $report.Add('== build ==')
            try {
                $hostExe = Get-HostExecutable
                $buildArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $buildScript, '-Configuration', $Configuration, '-GoProxy', $GoProxy, '-CgoCompiler', $CgoCompiler)
                $buildEnv = @{
                    DOTNET_CLI_UI_LANGUAGE = 'en'
                    DOTNET_NOLOGO          = '1'
                    NO_COLOR               = '1'
                }
                $buildRec = Invoke-Native -Label 'build-windows.ps1' -FilePath $hostExe -Arguments $buildArguments -WorkingDirectory $RepoRoot -Environment $buildEnv -TimeoutSeconds 2400
                Add-CommandRecord -Report $report -Indent '  ' -Title 'build-windows.ps1' -Record $buildRec -MaxLines 40
                if ((-not $buildRec.TimedOut) -and ($buildRec.ExitCode -eq 0)) {
                    Add-Pass ('build-windows.ps1 (exit 0); see ' + (Get-RelativePath -Path (Join-Path $OutRoot 'build-report.txt')))
                } else {
                    Add-Fail ('build-windows.ps1 failed (exit ' + $buildRec.ExitCode + '); package not created')
                    $canPackage = $false
                }
            } catch {
                Add-Fail ('build-windows.ps1 error: ' + $_.Exception.Message)
                $report.Add('  exception: ' + $_.Exception.ToString())
                $canPackage = $false
            }
        }
    }

    if ($null -eq $fatal) {
        $missing = New-Object 'System.Collections.Generic.List[string]'
        if (-not (Test-Path -LiteralPath $launcherExe -PathType Leaf)) { $missing.Add((Get-RelativePath -Path $launcherExe)) }
        if (-not (Test-Path -LiteralPath $fwprepExe -PathType Leaf)) { $missing.Add((Get-RelativePath -Path $fwprepExe)) }
        if ($missing.Count -gt 0) {
            Add-Fail ('package inputs missing: ' + ($missing -join ', ') + '. Run scripts/build-windows.ps1 (or omit -SkipBuild).')
            $canPackage = $false
        }
    }

    if (($null -eq $fatal) -and $canPackage) {
        $version = Get-ProjectVersion
        $stageName = 'iDroidWin-' + $version + '-win-x64'
        $stageDir = Join-Path $packageRoot $stageName
        $zipPath = Join-Path $OutRoot ($stageName + '.zip')

        Write-Step 'Staging the portable layout'
        $report.Add('')
        $report.Add('== package layout ==')
        if (Test-Path -LiteralPath $packageRoot) { Remove-Item -LiteralPath $packageRoot -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

        $launcherArtifact = Get-ArtifactInfo -Path $launcherExe
        $fwprepArtifact = Get-ArtifactInfo -Path $fwprepExe
        Copy-Item -LiteralPath $launcherExe -Destination (Join-Path $stageDir 'iDroidWin.exe') -Force
        Copy-Item -LiteralPath $fwprepExe -Destination (Join-Path $stageDir 'fwprep.exe') -Force
        $report.Add('  staged iDroidWin.exe from ' + (Get-RelativePath -Path $launcherExe) + ' (' + $launcherArtifact.Human + ')')
        $report.Add('  staged fwprep.exe   from ' + (Get-RelativePath -Path $fwprepExe) + ' (' + $fwprepArtifact.Human + ')')

        $docsSource = Join-Path $RepoRoot 'docs'
        $docsStage = Join-Path $stageDir 'docs'
        $docsIncluded = New-Object 'System.Collections.Generic.List[string]'
        if (Test-Path -LiteralPath $docsSource -PathType Container) {
            New-Item -ItemType Directory -Force -Path $docsStage | Out-Null
            foreach ($doc in (Get-ChildItem -LiteralPath $docsSource -Filter *.md -File | Sort-Object Name)) {
                Copy-Item -LiteralPath $doc.FullName -Destination (Join-Path $docsStage $doc.Name) -Force
                $docsIncluded.Add($doc.Name)
            }
            $auditSource = Join-Path $docsSource 'audit'
            if (Test-Path -LiteralPath $auditSource -PathType Container) {
                Copy-Item -LiteralPath $auditSource -Destination $docsStage -Recurse -Force
                foreach ($auditDoc in (Get-ChildItem -LiteralPath (Join-Path $docsStage 'audit') -File | Sort-Object Name)) {
                    $docsIncluded.Add(('audit\' + $auditDoc.Name))
                }
            }
        }
        if ($docsIncluded.Count -eq 0) {
            Add-Skip 'docs (no Markdown files found under docs\)'
        } else {
            Add-Pass ('docs: ' + $docsIncluded.Count + ' file(s) under package\docs')
            $report.Add('  docs included:')
            foreach ($name in $docsIncluded) { $report.Add('    ' + $name) }
        }

        $runtimeIncluded = New-Object 'System.Collections.Generic.List[string]'
        $runtimeSource = Join-Path $PSScriptRoot 'runtime'
        if (Test-Path -LiteralPath $runtimeSource -PathType Container) {
            Copy-Item -LiteralPath $runtimeSource -Destination (Join-Path $stageDir 'runtime') -Recurse -Force
            $runtimeIncluded.Add('scripts\runtime\')
        }
        foreach ($name in @('run-runtime.ps1', 'start-runtime.ps1', 'idroid-run.ps1', 'iDroidRun.ps1')) {
            $source = Join-Path $PSScriptRoot $name
            if (Test-Path -LiteralPath $source -PathType Leaf) {
                $runtimeStage = Join-Path $stageDir 'runtime'
                New-Item -ItemType Directory -Force -Path $runtimeStage | Out-Null
                Copy-Item -LiteralPath $source -Destination $runtimeStage -Force
                $runtimeIncluded.Add('scripts\' + $name)
            }
        }
        if ($runtimeIncluded.Count -eq 0) {
            Add-Skip 'runtime scripts (none found under scripts\; the runtime layer is not implemented yet)'
            $report.Add('  runtime scripts: none found (checked scripts\runtime\ and known run-*.ps1 names)')
        } else {
            Add-Pass ('runtime scripts: ' + ($runtimeIncluded -join ', '))
            $report.Add('  runtime included:')
            foreach ($name in $runtimeIncluded) { $report.Add('    ' + $name) }
        }

        $importNote = 'not checked (objdump not found)'
        $objdumpPath = Find-ToolPathSilent -Name 'objdump'
        if (-not [string]::IsNullOrEmpty($objdumpPath)) {
            $importRec = Invoke-Native -Label 'objdump -p (fwprep imports)' -FilePath $objdumpPath -Arguments @('-p', $fwprepExe) -WorkingDirectory $RepoRoot -TimeoutSeconds 60
            $dllNames = @()
            if ((-not $importRec.TimedOut) -and ($importRec.ExitCode -eq 0)) {
                $dllNames = @($importRec.StandardOutput -split "`r?`n" | Where-Object { $_ -match 'DLL Name:\s*(.+)$' } | ForEach-Object { $Matches[1].Trim() } | Sort-Object -Unique)
            }
            if ($dllNames.Count -eq 0) {
                Add-Skip 'fwprep import check (objdump produced no DLL names)'
            } else {
                $report.Add('  fwprep imported DLLs: ' + ($dllNames -join ', '))
                $unexpected = @($dllNames | Where-Object { $_ -match '^(libwinpthread|libgcc|libstdc\+\+|libssp)' })
                if ($unexpected.Count -eq 0) {
                    Add-Pass 'fwprep imports: no mingw runtime DLL dependencies'
                    $importNote = 'no mingw runtime DLL dependencies (imports: ' + ($dllNames -join ', ') + ')'
                } else {
                    Add-Fail ('fwprep depends on non-system DLLs: ' + ($unexpected -join ', ') + '; the package would not be portable as-is')
                    $importNote = 'unexpected DLLs: ' + ($unexpected -join ', ')
                }
            }
        }

        $buildInfoLines = New-Object 'System.Collections.Generic.List[string]'
        $buildInfoLines.Add('iDroid for Windows portable package')
        $buildInfoLines.Add('version: ' + $version)
        $buildInfoLines.Add('packaged: ' + (Get-Timestamp))
        $buildInfoLines.Add('configuration: ' + $Configuration)
        $buildInfoLines.Add('')
        $buildInfoLines.Add(('launcher: iDroidWin.exe  {0:N0} bytes  sha256 {1}' -f $launcherArtifact.Length, $launcherArtifact.Sha256))
        $buildInfoLines.Add(('fwprep:   fwprep.exe    {0:N0} bytes  sha256 {1}' -f $fwprepArtifact.Length, $fwprepArtifact.Sha256))
        $buildInfoLines.Add('')
        $buildInfoLines.Add('launcher requirements: Windows 10/11 x64 with the .NET 10 Desktop Runtime')
        $buildInfoLines.Add('(Microsoft.WindowsDesktop.App 10.x). The executable is a framework-dependent single file.')
        $buildInfoLines.Add('fwprep requirements: Windows 10/11 x64. Import check: ' + $importNote + '.')
        $buildInfoLines.Add('Runtime layer: see docs\BUILD_WINDOWS.md and docs\WINDOWS_ARCHITECTURE.md.')
        $buildInfoLines.Add('Build/test/package reports stay in the repository out\ directory, not in this package.')
        [System.IO.File]::WriteAllText((Join-Path $stageDir 'BUILD-INFO.txt'), (($buildInfoLines -join "`r`n") + "`r`n"), $Utf8NoBom)

        $stageFiles = @(Get-ChildItem -LiteralPath $stageDir -Recurse -File | Sort-Object FullName)
        $stageBytes = [long]0
        foreach ($file in $stageFiles) { $stageBytes += [long]$file.Length }
        $report.Add('')
        $report.Add(('  layout: out\package\{0}\  ({1} files, {2})' -f $stageName, $stageFiles.Count, (Format-Bytes -Bytes $stageBytes)))
        foreach ($file in $stageFiles) {
            $relative = $file.FullName.Substring($stageDir.Length).TrimStart([char[]]@('\', '/'))
            $report.Add(('    {0}  {1:N0} bytes' -f $relative, $file.Length))
        }
        Add-Pass ('package layout: out\package\' + $stageName)

        foreach ($required in @('iDroidWin.exe', 'fwprep.exe', 'BUILD-INFO.txt')) {
            $requiredPath = Join-Path $stageDir $required
            if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
                Add-Fail ('package layout is missing ' + $required)
                $canPackage = $false
            }
        }
        $buildWindowsDoc = Join-Path $docsSource 'BUILD_WINDOWS.md'
        if (Test-Path -LiteralPath $buildWindowsDoc -PathType Leaf) {
            if (-not (Test-Path -LiteralPath (Join-Path $docsStage 'BUILD_WINDOWS.md') -PathType Leaf)) {
                Add-Fail 'package layout is missing docs\BUILD_WINDOWS.md'
                $canPackage = $false
            }
        }

        if ($canPackage) {
            Write-Step 'Creating the zip archive'
            $report.Add('')
            $report.Add('== zip ==')
            if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
            try {
                Compress-Archive -Path $stageDir -DestinationPath $zipPath -CompressionLevel Optimal -Force
                $zipArtifact = Get-ArtifactInfo -Path $zipPath
                if (($null -ne $zipArtifact) -and ($zipArtifact.Length -gt 0)) {
                    Add-Pass ('zip: ' + (Get-RelativePath -Path $zipPath) + ', ' + $zipArtifact.Human)
                    $report.Add('  artifact: ' + $zipArtifact.Path)
                    $report.Add(('  size: {0:N0} bytes   modified: {1}' -f $zipArtifact.Length, $zipArtifact.LastWriteTime))
                    $report.Add('  sha256: ' + $zipArtifact.Sha256)

                    $entryNames = New-Object 'System.Collections.Generic.List[string]'
                    $entriesReadable = $false
                    try {
                        try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch { }
                        $archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
                        try {
                            foreach ($entry in $archive.Entries) {
                                $entryNames.Add(($entry.FullName -replace '\\', '/'))
                            }
                            $entriesReadable = $true
                        } finally {
                            $archive.Dispose()
                        }
                    } catch {
                        $report.Add('  warning: could not enumerate zip entries: ' + $_.Exception.Message)
                    }
                    if ($entriesReadable) {
                        $requiredEntries = @(
                            ($stageName + '/iDroidWin.exe'),
                            ($stageName + '/fwprep.exe'),
                            ($stageName + '/BUILD-INFO.txt')
                        )
                        if (Test-Path -LiteralPath $buildWindowsDoc -PathType Leaf) {
                            $requiredEntries += ($stageName + '/docs/BUILD_WINDOWS.md')
                        }
                        $missingEntries = @($requiredEntries | Where-Object { -not ($entryNames -contains $_) })
                        $report.Add(('  zip entries: {0}' -f $entryNames.Count))
                        foreach ($entryName in ($entryNames | Sort-Object)) { $report.Add('    ' + $entryName) }
                        if ($missingEntries.Count -eq 0) {
                            Add-Pass ('zip contents verified: ' + $requiredEntries.Count + ' required entry/entries present')
                        } else {
                            Add-Fail ('zip is missing entries: ' + ($missingEntries -join ', '))
                        }
                    } else {
                        Add-Skip 'zip entry verification (archive reader unavailable)'
                    }
                } else {
                    Add-Fail 'zip creation did not produce out\' + $stageName + '.zip on disk'
                }
            } catch {
                Add-Fail ('zip creation failed: ' + $_.Exception.Message)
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
if (($null -ne $fatal) -or ($script:failures -gt 0)) {
    $resultText = 'FAIL'
    $exitCode = 1
} elseif ($script:passes -eq 0) {
    $resultText = 'SKIPPED (nothing packaged)'
}
$report.Add('RESULT: ' + $resultText)
$report.Add('report: ' + $reportPath)
Write-ReportFile -Path $reportPath -Lines $report

Write-Section ('RESULT: ' + $resultText)
Write-Host ('Report: ' + $reportPath)
exit $exitCode
