# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
    End-to-end UI verification of the iDroid Windows launcher against the mock panel.

.DESCRIPTION
    Starts tests/mock-panel/server.py, points a scratch launcher profile at it with
    IDROIDWIN_DATA (RuntimeMode=remote, PanelPort=<mock>), opens the real launcher
    window, presses Start through the button's click message, waits for the panel
    link, captures the window with PrintWindow, checks the picture is real, then
    sends a real mouse click (SendInput) at the window centre and F11, and checks
    the mock server received the input messages.  A rotation restart runs unless
    -SkipRotation is given.

    This needs an interactive desktop session: the launcher must be able to show a
    window.  When it cannot, the script reports the exact blocker and exits nonzero
    instead of fabricating a screenshot.

    Writes screenshot.png, screenshot-rotated.png, server.log, launcher.log,
    input.jsonl and VERIFY_RESULT.txt next to this script.  Scratch files live under
    tests/mock-panel/.tmp and are removed afterwards unless -KeepTemp is passed.

.PARAMETER Port
    Panel TCP port; 0 (default) lets the mock server choose one and reads it back.

.PARAMETER SkipRotation
    Do not restart the launcher with Rotation=90 for the second screenshot.

.PARAMETER KeepTemp
    Keep tests/mock-panel/.tmp/run-* for debugging (data dir, screen capture).

.PARAMETER LauncherExe
    Explicit path to iDroidWin.exe.  Default: the Release win-x64 build, built with
    dotnet build if it is missing.
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [switch]$SkipRotation,
    [switch]$KeepTemp,
    [string]$LauncherExe = ""
)

$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$ScriptDir = (Resolve-Path -LiteralPath $ScriptDir).Path
$RepoRoot = (Resolve-Path -LiteralPath (Join-Path $ScriptDir "..\..")).Path
$TmpRoot = Join-Path $ScriptDir ".tmp"
$RunDir = Join-Path $TmpRoot ("run-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
$DataDir = Join-Path $RunDir "data"
$InputLog = Join-Path $ScriptDir "input.jsonl"
$ServerPy = Join-Path $ScriptDir "server.py"
$Analyzer = Join-Path $ScriptDir "analyze_shot.py"
$Shot = Join-Path $ScriptDir "screenshot.png"
$ShotB = Join-Path $RunDir "screenshot-b.png"
$ShotRot = Join-Path $ScriptDir "screenshot-rotated.png"
$ResultPath = Join-Path $ScriptDir "VERIFY_RESULT.txt"
$ServerOut = Join-Path $RunDir "server.log"
$ServerErr = Join-Path $RunDir "server.err"
$StatusLog = Join-Path $RunDir "server.events.jsonl"
$ServerLogCopy = Join-Path $ScriptDir "server.log"
$StatusLogCopy = Join-Path $ScriptDir "server.events.jsonl"
$LauncherLogCopy = Join-Path $ScriptDir "launcher.log"

$checks = @()
$exitCode = 0
$server = $null
$launcher = $null
$launcher2 = $null
$serverPort = $Port
$window = [IntPtr]::Zero
$python = $null
$screenInfo = ""
$analysis = $null
$analysisRot = $null
$captureMethod = ""
$clickMessages = @()
$styleBefore = 0
$styleAfter = 0
$styleRestored = 0
$hwndTitle = ""

function Write-HostLine([string]$text) {
    Write-Host $text
}

function Add-Check {
    param(
        [string]$Name,
        [bool]$Ok,
        [string]$Evidence,
        [bool]$Required = $true
    )
    $status = "FAIL"
    if ($Ok) { $status = "PASS" }
    elseif (-not $Required) { $status = "WARN" }
    $script:checks += [pscustomobject]@{
        Name = $Name; Status = $status; Evidence = $Evidence; Required = $Required
    }
    Write-HostLine ("[{0}] {1} - {2}" -f $status, $Name, $Evidence)
}

function Get-FileText([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        try { return [System.IO.File]::ReadAllText($Path) } catch { return "" }
    }
    return ""
}

function Wait-ForPattern {
    param([string]$Path, [string]$Pattern, [int]$TimeoutSec, [int]$Count = 1)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $text = Get-FileText $Path
        if ($text.Length -gt 0) {
            $found = [regex]::Matches($text, $Pattern).Count
            if ($found -ge $Count) { return $true }
        }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function Quote-Arg([string]$Value) {
    if ($Value -match "[\s`"]") { return '"' + $Value.Replace('"', '\"') + '"' }
    return $Value
}

function Write-Config([int]$Rotation) {
    $json = @"
{
  "RuntimeMode": "remote",
  "PanelPort": $serverPort,
  "RemoteHost": "127.0.0.1",
  "Rotation": $Rotation,
  "ScaleMode": "fit",
  "ShowFps": true
}
"@
    [System.IO.File]::WriteAllText((Join-Path $DataDir "config.json"), $json,
        (New-Object System.Text.UTF8Encoding($false)))
}

function Start-LauncherProcess([int]$Rotation) {
    Write-Config $Rotation
    $out = Join-Path $RunDir ("launcher-$Rotation.out")
    $err = Join-Path $RunDir ("launcher-$Rotation.err")
    $old = $env:IDROIDWIN_DATA
    $env:IDROIDWIN_DATA = $DataDir
    try {
        return Start-Process -FilePath $LauncherExe `
            -WorkingDirectory (Split-Path -Parent $LauncherExe) -PassThru `
            -RedirectStandardOutput $out -RedirectStandardError $err
    } finally {
        $env:IDROIDWIN_DATA = $old
    }
}

function Wait-ForWindow([int]$ProcessId, [int]$TimeoutSec = 25) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if ($null -eq $process) { return [IntPtr]::Zero }
        $handle = [IdroidWin32]::FindWindowByPid($ProcessId, "iDroid for Windows")
        if ($handle -ne [IntPtr]::Zero) { return $handle }
        Start-Sleep -Milliseconds 200
    }
    return [IntPtr]::Zero
}

function Start-RemoteRuntime {
    param([IntPtr]$WindowHandle, [string]$LogPath, [int]$TimeoutSec = 15, [int]$Count = 1)
    # Remote mode connects only after Start is clicked; the button is at the far
    # right of the design layout, so invoke the real button through BM_CLICK
    # (SendMessage) and let the app's own Click handler run.
    $startButton = [IdroidWin32]::FindChild($WindowHandle, "Start", $false)
    if ($startButton -eq [IntPtr]::Zero) { return $false }
    [IdroidWin32]::PostButtonClick($startButton) | Out-Null
    return (Wait-ForPattern $LogPath "remote mode: expecting a panel link" $TimeoutSec $Count)
}

function Get-AliveEvidence([object]$Process) {
    if ($null -eq $Process) { return "process is null" }
    try {
        if ($Process.HasExited) { return ("HasExited=True exit_code=" + $Process.ExitCode) }
    } catch { return "process state unreadable" }
    $responding = "?"
    try { $responding = $Process.Responding } catch { }
    return ("pid=" + $Process.Id + " alive, responding=" + $responding)
}

function Get-LauncherLogPath {
    $logDir = Join-Path $DataDir "logs"
    if (-not (Test-Path -LiteralPath $logDir)) { return "" }
    $file = Get-ChildItem -LiteralPath $logDir -Filter "*.log" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($null -eq $file) { return "" }
    return $file.FullName
}

function Invoke-Analyzer([string]$Path, [string]$DiffPath, [string]$Crop) {
    $arguments = @($Analyzer, "--file", $Path)
    if ($DiffPath) { $arguments += @("--diff", $DiffPath) }
    if ($Crop) { $arguments += @("--crop", $Crop) }
    $raw = & $python @arguments 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
    try { return ($raw | Out-String | ConvertFrom-Json) } catch { return $null }
}

function Get-SurfaceCrop([IntPtr]$WindowHandle) {
    # The home page's hint label spans exactly the panel surface horizontally and
    # sits directly below it; its parent is the page panel.  Crop screen coords to
    # window-relative image coordinates so the analyzer measures only the panel.
    $hint = [IdroidWin32]::FindChild($WindowHandle, "Mouse = touch", $true)
    $windowRect = [IdroidWin32]::Rect($WindowHandle)
    if ($hint -eq [IntPtr]::Zero) { return "" }
    $parent = [IdroidWin32]::GetParent($hint)
    if ($parent -eq [IntPtr]::Zero) { return "" }
    $pageRect = [IdroidWin32]::Rect($parent)
    $hintRect = [IdroidWin32]::Rect($hint)
    $left = $pageRect.Left - $windowRect.Left
    $top = $pageRect.Top - $windowRect.Top
    $width = $pageRect.Right - $pageRect.Left
    $height = $hintRect.Top - $pageRect.Top
    if ($width -lt 32 -or $height -lt 32) { return "" }
    return ("{0},{1},{2},{3}" -f $left, $top, $width, $height)
}

function Capture-WindowShot([IntPtr]$WindowHandle, [string]$Path) {
    $info = ""
    $ok = [IdroidWin32]::Capture($WindowHandle, $Path, $true, [ref]$info)
    if (-not $ok) {
        $info2 = ""
        $ok = [IdroidWin32]::Capture($WindowHandle, $Path, $false, [ref]$info2)
        $info = "PrintWindow failed; " + $info2
    }
    return $info
}

function Get-NewInputLines([int]$FromIndex) {
    if (-not (Test-Path -LiteralPath $InputLog)) { return @() }
    $lines = @(Get-Content -LiteralPath $InputLog -ErrorAction SilentlyContinue)
    if ($lines.Count -le $FromIndex) { return @() }
    $result = @()
    for ($i = $FromIndex; $i -lt $lines.Count; $i++) {
        if (-not $lines[$i]) { continue }
        try { $result += ($lines[$i] | ConvertFrom-Json) } catch { }
    }
    return $result
}

function Wait-ForTouchRoundTrip([int]$FromIndex, [int]$TimeoutSec = 6) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $messages = @(Get-NewInputLines $FromIndex)
        $down = @($messages | Where-Object { $_.type -eq "IDTC" -and $_.phase -eq 0 })
        $up = @($messages | Where-Object { $_.type -eq "IDTC" -and $_.phase -eq 2 })
        if ($down.Count -gt 0 -and $up.Count -gt 0) { return ($messages) }
        Start-Sleep -Milliseconds 150
    }
    return @(Get-NewInputLines $FromIndex)
}

function Click-WindowCentre([IntPtr]$WindowHandle) {
    $client = [IdroidWin32]::Client($WindowHandle)
    $point = New-Object IdroidWin32+POINT
    $point.X = [int](($client.Right - $client.Left) / 2)
    $point.Y = [int](($client.Bottom - $client.Top) / 2)
    [IdroidWin32]::ClientToScreen($WindowHandle, [ref]$point) | Out-Null
    [IdroidWin32]::ForceForeground($WindowHandle) | Out-Null
    Start-Sleep -Milliseconds 200
    $moved = [IdroidWin32]::MoveCursor($point.X, $point.Y)
    Start-Sleep -Milliseconds 180
    $down = [IdroidWin32]::MouseButton($true)
    Start-Sleep -Milliseconds 90
    $up = [IdroidWin32]::MouseButton($false)
    return [pscustomobject]@{
        X = $point.X; Y = $point.Y; Moved = $moved; Down = $down; Up = $up
    }
}

function Close-Launcher([object]$Process) {
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            $Process.CloseMainWindow() | Out-Null
            if (-not $Process.WaitForExit(8000)) {
                $Process.Kill() | Out-Null
                $Process.WaitForExit(4000) | Out-Null
            }
        }
    } catch { }
}

function Stop-Server {
    if ($null -ne $script:server) {
        try { if (-not $script:server.HasExited) { Stop-Process -Id $script:server.Id -Force } } catch { }
        try { $script:server.WaitForExit(4000) | Out-Null } catch { }
    }
}

function Write-ResultFile {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("iDroid Windows panel-link UI verification")
    $lines.Add("===========================================")
    $lines.Add("Started:     " + $startedAt.ToString("yyyy-MM-dd HH:mm:ss zzz"))
    $lines.Add("Host:        " + $env:COMPUTERNAME + " (" + [System.Environment]::OSVersion.VersionString + ", PowerShell " + $PSVersionTable.PSVersion + ")")
    $lines.Add("Repo:        " + $RepoRoot)
    $lines.Add("Launcher:    " + $LauncherExe)
    if (Test-Path -LiteralPath $LauncherExe) {
        $lines.Add("Version:     " + (Get-Item -LiteralPath $LauncherExe).VersionInfo.ProductVersion)
    }
    $lines.Add("Python:      " + $python)
    $lines.Add("Screen:      " + $screenInfo)
    $lines.Add("Data dir:    " + $DataDir + "  (IDROIDWIN_DATA; the user's real profile is untouched)")
    $lines.Add("Server:      tests/mock-panel/server.py on 127.0.0.1:" + $serverPort)
    $lines.Add("Window:      hwnd=" + $window + " title='" + $hwndTitle + "'")
    $lines.Add("")
    $lines.Add("Checks:")
    $failed = 0
    foreach ($check in $checks) {
        if ($check.Status -eq "FAIL") { $failed++ }
        $lines.Add(("[{0}] {1} - {2}" -f $check.Status, $check.Name, $check.Evidence))
    }
    $lines.Add("")
    $overall = "PASS"
    if ($failed -gt 0) { $overall = "FAIL" }
    $lines.Add(("Overall:     {0} ({1} checks, {2} failed)" -f $overall, $checks.Count, $failed))
    $lines.Add("")
    if ($null -ne $analysis) {
        $lines.Add("Screenshot analysis (surface crop):")
        $lines.Add("  " + ($analysis | ConvertTo-Json -Compress))
        if ($null -ne $analysis.diff) {
            $lines.Add("  diff: " + ($analysis.diff | ConvertTo-Json -Compress))
        }
    }
    if ($null -ne $analysisRot) {
        $lines.Add("Rotated screenshot analysis:")
        $lines.Add("  " + ($analysisRot | ConvertTo-Json -Compress))
    }
    if ($clickMessages.Count -gt 0) {
        $lines.Add("")
        $lines.Add("Input messages seen by the mock server after the click (" + $clickMessages.Count + "):")
        foreach ($message in $clickMessages) {
            $lines.Add("  " + ($message | ConvertTo-Json -Compress))
        }
    }
    $lines.Add("")
    $lines.Add("Artifacts in " + $ScriptDir + ":")
    $lines.Add("  screenshot.png, screenshot-rotated.png, server.log, server.events.jsonl,")
    $lines.Add("  launcher.log, input.jsonl, VERIFY_RESULT.txt")
    if ($KeepTemp) { $lines.Add("Scratch kept at: " + $RunDir) }
    $lines.Add("")
    $lines.Add("What this does not verify: iOS rendering (there is no iOS or ikernel here),")
    $lines.Add("audio, GPU/Metal, the runtime boot (WSL/QEMU), or real device touches.")
    $lines.Add("")
    $text = [string]::Join([Environment]::NewLine, $lines) + [Environment]::NewLine
    [System.IO.File]::WriteAllText($ResultPath, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------------------
# Win32 helpers (compiled once).  Everything is C# 5 syntax for Windows
# PowerShell 5.1's Add-Type.
# ---------------------------------------------------------------------------
$win32Source = @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;

public static class IdroidWin32
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct HARDWAREINPUT
    {
        public uint uMsg;
        public ushort wParamL;
        public ushort wParamH;
    }

    [StructLayout(LayoutKind.Explicit)]
    public struct INPUTUNION
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
        [FieldOffset(0)] public HARDWAREINPUT hi;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT
    {
        public uint type;
        public INPUTUNION u;
    }

    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hWnd, ref POINT point);
    [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int index);
    [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int command);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetFocus(IntPtr hWnd);
    [DllImport("user32.dll", SetLastError = true)] public static extern uint SendInput(uint count, INPUT[] inputs, int size);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint attach, uint attachTo, bool doAttach);

    public static bool MakeDpiAware()
    {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return true; } catch (Exception) { }
        try { if (SetProcessDPIAware()) return true; } catch (Exception) { }
        return false;
    }

    public static string WindowText(IntPtr hWnd)
    {
        StringBuilder text = new StringBuilder(512);
        GetWindowText(hWnd, text, text.Capacity);
        return text.ToString();
    }

    public static RECT Rect(IntPtr hWnd)
    {
        RECT rect;
        GetWindowRect(hWnd, out rect);
        return rect;
    }

    public static RECT Client(IntPtr hWnd)
    {
        RECT rect;
        GetClientRect(hWnd, out rect);
        return rect;
    }

    public static IntPtr FindWindowByPid(int pid, string wantedTitle)
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            uint windowPid;
            GetWindowThreadProcessId(hWnd, out windowPid);
            if (windowPid != (uint)pid) return true;
            if (!IsWindowVisible(hWnd)) return true;
            string title = WindowText(hWnd);
            if (title == wantedTitle)
            {
                found = hWnd;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static IntPtr FindChild(IntPtr parent, string text, bool prefix)
    {
        IntPtr found = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr hWnd, IntPtr lParam)
        {
            string caption = WindowText(hWnd);
            bool match = prefix ? caption.StartsWith(text, StringComparison.Ordinal)
                                : (caption == text);
            if (match)
            {
                found = hWnd;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static bool PostButtonClick(IntPtr button)
    {
        return PostMessage(button, 0x00F5, IntPtr.Zero, IntPtr.Zero);
    }

    public static IntPtr WindowStyleBits(IntPtr hWnd)
    {
        return GetWindowLongPtr(hWnd, -16);
    }

    public static bool ForceForeground(IntPtr hWnd)
    {
        if (IsIconic(hWnd)) ShowWindow(hWnd, 9); else ShowWindow(hWnd, 5);
        IntPtr foreground = GetForegroundWindow();
        uint foregroundPid;
        uint foregroundThread = GetWindowThreadProcessId(foreground, out foregroundPid);
        uint thisThread = GetCurrentThreadId();
        bool attached = false;
        if (foregroundThread != thisThread && foregroundThread != 0)
        {
            attached = AttachThreadInput(thisThread, foregroundThread, true);
        }
        SetForegroundWindow(hWnd);
        BringWindowToTop(hWnd);
        SetFocus(hWnd);
        if (attached) AttachThreadInput(thisThread, foregroundThread, false);
        return GetForegroundWindow() == hWnd;
    }

    public static bool MoveCursor(int x, int y)
    {
        int left = GetSystemMetrics(76);
        int top = GetSystemMetrics(77);
        int width = GetSystemMetrics(78);
        int height = GetSystemMetrics(79);
        if (width <= 1 || height <= 1) return false;
        int nx = (int)Math.Round((x - left) * 65535.0 / (width - 1));
        int ny = (int)Math.Round((y - top) * 65535.0 / (height - 1));
        INPUT input = new INPUT();
        input.type = 0;
        input.u.mi.dx = nx;
        input.u.mi.dy = ny;
        input.u.mi.dwFlags = 0x0001 | 0x8000 | 0x4000; // MOVE | ABSOLUTE | VIRTUALDESK
        INPUT[] inputs = new INPUT[] { input };
        return SendInput(1, inputs, Marshal.SizeOf(typeof(INPUT))) == 1;
    }

    public static bool MouseButton(bool down)
    {
        INPUT input = new INPUT();
        input.type = 0;
        input.u.mi.dwFlags = down ? 0x0002u : 0x0004u; // LEFTDOWN / LEFTUP
        INPUT[] inputs = new INPUT[] { input };
        return SendInput(1, inputs, Marshal.SizeOf(typeof(INPUT))) == 1;
    }

    public static bool KeyTap(ushort virtualKey, ushort scanCode)
    {
        INPUT down = new INPUT();
        down.type = 1;
        down.u.ki.wVk = virtualKey;
        down.u.ki.wScan = scanCode;
        down.u.ki.dwFlags = 0;
        INPUT up = new INPUT();
        up.type = 1;
        up.u.ki.wVk = virtualKey;
        up.u.ki.wScan = scanCode;
        up.u.ki.dwFlags = 0x0002; // KEYUP
        INPUT[] inputs = new INPUT[] { down, up };
        return SendInput(2, inputs, Marshal.SizeOf(typeof(INPUT))) == 2;
    }

    public static bool Capture(IntPtr hWnd, string path, bool usePrintWindow, out string info)
    {
        info = "";
        RECT rect;
        if (!GetWindowRect(hWnd, out rect))
        {
            info = "GetWindowRect failed";
            return false;
        }
        int width = rect.Right - rect.Left;
        int height = rect.Bottom - rect.Top;
        if (width < 32 || height < 32)
        {
            info = "window too small";
            return false;
        }
        using (Bitmap bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb))
        {
            using (Graphics graphics = Graphics.FromImage(bitmap))
            {
                if (usePrintWindow)
                {
                    IntPtr hdc = graphics.GetHdc();
                    bool ok;
                    try { ok = PrintWindow(hWnd, hdc, 2); }
                    finally { graphics.ReleaseHdc(hdc); }
                    if (!ok) { info = "PrintWindow returned false"; return false; }
                    info = "PrintWindow " + width + "x" + height;
                }
                else
                {
                    graphics.CopyFromScreen(rect.Left, rect.Top, 0, 0, new Size(width, height));
                    info = "CopyFromScreen " + width + "x" + height;
                }
            }
            bitmap.Save(path, ImageFormat.Png);
        }
        return true;
    }
}
'@

Add-Type -AssemblyName System.Drawing
try {
    Add-Type -TypeDefinition $win32Source -ReferencedAssemblies System.Drawing -ErrorAction Stop
} catch {
    Write-HostLine "FATAL: could not compile the Win32 helper: $($_.Exception.Message)"
    exit 3
}
[IdroidWin32]::MakeDpiAware() | Out-Null
$startedAt = Get-Date
Add-Type -AssemblyName System.Windows.Forms
$primary = [System.Windows.Forms.Screen]::PrimaryScreen
$screenInfo = ("{0}x{1} at ({2},{3}), session {4}, interactive {5}" -f
    $primary.Bounds.Width, $primary.Bounds.Height, $primary.Bounds.X, $primary.Bounds.Y,
    (Get-Process -Id $PID).SessionId, [Environment]::UserInteractive)

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
New-Item -ItemType Directory -Path $RunDir -Force | Out-Null
New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
if (Test-Path -LiteralPath $InputLog) { Remove-Item -LiteralPath $InputLog -Force }
if (Test-Path -LiteralPath $Shot) { Remove-Item -LiteralPath $Shot -Force }
if (Test-Path -LiteralPath $ShotRot) { Remove-Item -LiteralPath $ShotRot -Force }

$pythonCommand = Get-Command python -ErrorAction SilentlyContinue
if ($null -eq $pythonCommand) {
    Add-Check "python available" $false "python.exe not found on PATH" $true
    Write-ResultFile
    exit 1
}
$python = $pythonCommand.Source

if (-not (Test-Path -LiteralPath $ServerPy)) {
    Add-Check "mock server present" $false "$ServerPy is missing" $true
    Write-ResultFile
    exit 1
}

if (-not $LauncherExe) {
    $candidate = Join-Path $RepoRoot "windows\iDroidWin\bin\Release\net10.0-windows\win-x64\iDroidWin.exe"
    if (-not (Test-Path -LiteralPath $candidate)) {
        $candidate = Join-Path $RepoRoot "windows\iDroidWin\bin\Release\net10.0-windows\iDroidWin.exe"
    }
    $LauncherExe = $candidate
}
if (-not (Test-Path -LiteralPath $LauncherExe)) {
    Write-HostLine "Launcher not built; running dotnet build (first build only)..."
    $project = Join-Path $RepoRoot "windows\iDroidWin\iDroidWin.csproj"
    & dotnet build $project -c Release -r win-x64 2>&1 | ForEach-Object { Write-HostLine $_ }
    $LauncherExe = Join-Path $RepoRoot "windows\iDroidWin\bin\Release\net10.0-windows\win-x64\iDroidWin.exe"
}
Add-Check "launcher executable found" (Test-Path -LiteralPath $LauncherExe) $LauncherExe $true
if (-not (Test-Path -LiteralPath $LauncherExe)) {
    Write-ResultFile
    exit 1
}

# The real %LOCALAPPDATA%\iDroidWin must never be touched.
Add-Check "scratch data dir under tests/mock-panel/.tmp" `
    ($DataDir.StartsWith($ScriptDir, [System.StringComparison]::OrdinalIgnoreCase)) $DataDir $true

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------
try {
    # 1. Mock panel server (port 0: read the chosen port back from the log).
    $serverArguments = @("-u", (Quote-Arg $ServerPy), "--port", "$Port", "--fps", "10",
        "--log", (Quote-Arg $InputLog), "--status", (Quote-Arg $StatusLog))
    $server = Start-Process -FilePath $python -ArgumentList $serverArguments `
        -WorkingDirectory $ScriptDir -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $ServerOut -RedirectStandardError $ServerErr
    # The server appends one JSONL record per lifecycle event, opening and closing the
    # file each time, so this stays readable while it runs (PowerShell's own stdout
    # redirection is block-buffered and would show nothing until the process exits).
    $listening = Wait-ForPattern $StatusLog '"event": "listening"' 25
    $listenLine = ""
    if (Test-Path -LiteralPath $StatusLog) {
        $listenLine = @(Get-Content -LiteralPath $StatusLog -ErrorAction SilentlyContinue |
            Where-Object { $_ -match '"listening"' } | Select-Object -First 1)
    }
    if ($listenLine) {
        try {
            $listenRecord = $listenLine | ConvertFrom-Json
            $serverPort = [int]$listenRecord.port
        } catch { }
    }
    Add-Check "mock server listening" ($listening -and ($serverPort -gt 0)) `
        ("127.0.0.1:" + $serverPort + "; status record: " + $listenLine) $true
    if (-not $listening -or $serverPort -le 0) {
        $serverErrorText = Get-FileText $ServerErr
        throw ("the mock panel server did not report listening; stderr: " +
            ($serverErrorText -replace "`r?`n", " | "))
    }

    # 2. Launcher with the scratch profile pointed at the mock panel.
    $launcher = Start-LauncherProcess 0
    Add-Check "launcher process started" ($null -ne $launcher) ("pid " + $launcher.Id) $true
    Start-Sleep -Milliseconds 300
    $window = Wait-ForWindow $launcher.Id 25
    if ($window -ne [IntPtr]::Zero) {
        $windowRect = [IdroidWin32]::Rect($window)
        $hwndTitle = [IdroidWin32]::WindowText($window)
        Add-Check "launcher window found" ($hwndTitle -eq "iDroid for Windows") `
            ("hwnd=" + $window + " title='" + $hwndTitle + "' size=" + ($windowRect.Right - $windowRect.Left) + "x" + ($windowRect.Bottom - $windowRect.Top)) $true
        Add-Check "window visible on the desktop" ([IdroidWin32]::IsWindowVisible($window)) `
            ("screen " + $screenInfo) $true
    } else {
        $stdErr = Get-FileText (Join-Path $RunDir "launcher-0.err")
        $stdOut = Get-FileText (Join-Path $RunDir "launcher-0.out")
        $state = "process was not found"
        if ($null -ne $launcher) {
            $launcher.Refresh()
            $state = "HasExited=" + $launcher.HasExited
        }
        Add-Check "launcher window found" $false `
            ("no window titled 'iDroid for Windows'; " + $state + "; stderr=" + ($stdErr -replace "`r?`n", " | ") + "; stdout=" + ($stdOut -replace "`r?`n", " | ")) $true
        throw "the launcher did not create a visible window (no interactive desktop?)"
    }

    # 3. Start the remote runtime through the app's own Start button.
    $launcherLog = Get-LauncherLogPath
    $remoteStarted = Start-RemoteRuntime $window $launcherLog 20
    $launcherLogText = Get-FileText $launcherLog
    $remoteLine = ""
    $remoteMatch = [regex]::Match($launcherLogText, "remote mode: expecting a panel link[^`r`n]*")
    if ($remoteMatch.Success) { $remoteLine = $remoteMatch.Value }
    Add-Check "remote mode started (Start button)" $remoteStarted $remoteLine $true

    $connected = Wait-ForPattern $StatusLog '"event": "client_connected"' 25 1
    $connectLine = ""
    if (Test-Path -LiteralPath $StatusLog) {
        $connectLine = @(Get-Content -LiteralPath $StatusLog -ErrorAction SilentlyContinue |
            Where-Object { $_ -match '"client_connected"' } | Select-Object -First 1)
    }
    Add-Check "launcher connected to the mock panel" $connected ("status record: " + $connectLine) $true

    $linkLogged = Wait-ForPattern $launcherLog "panel link ready" 10 1
    $launcherLogText = Get-FileText $launcherLog
    $linkLine = ""
    $linkMatch = [regex]::Match($launcherLogText, "panel link ready on [^`r`n]*")
    if ($linkMatch.Success) { $linkLine = $linkMatch.Value }
    Add-Check "launcher logged the panel link" $linkLogged $linkLine $true

    $streaming = Wait-ForPattern $StatusLog '"event": "frames"' 15 1
    $frameLine = ""
    if (Test-Path -LiteralPath $StatusLog) {
        $frameLine = @(Get-Content -LiteralPath $StatusLog -ErrorAction SilentlyContinue |
            Where-Object { $_ -match '"event": "frames"' } | Select-Object -First 1)
    }
    Add-Check "server streams IDFB frames" $streaming ("status record: " + $frameLine) $true
    Start-Sleep -Milliseconds 1500

    # 4. Screenshot of the real window.
    $crop = Get-SurfaceCrop $window
    $captureInfo = Capture-WindowShot $window $Shot
    Add-Check "window screenshot captured" ((Test-Path -LiteralPath $Shot) -and ($captureInfo -like "PrintWindow*")) `
        ($captureInfo + "; " + $Shot) $true
    Start-Sleep -Milliseconds 900
    $captureInfoB = Capture-WindowShot $window $ShotB
    $analysis = Invoke-Analyzer $Shot $ShotB $crop
    if ($null -eq $analysis) {
        Add-Check "screenshot measurable" $false "analyze_shot.py failed" $true
    } else {
        $captureMethod = $captureInfo
        $fullRect = [IdroidWin32]::Rect($window)
        $winW = $fullRect.Right - $fullRect.Left
        $winH = $fullRect.Bottom - $fullRect.Top
        $expectedW = $winW
        $expectedH = $winH
        $cropParts = @()
        if ($crop) { $cropParts = $crop.Split(",") }
        if ($cropParts.Count -eq 4) {
            $expectedW = [int]$cropParts[2]
            $expectedH = [int]$cropParts[3]
        }
        Add-Check "screenshot size matches the measured region" `
            (([math]::Abs($analysis.width - $expectedW) -le 1) -and ([math]::Abs($analysis.height - $expectedH) -le 1)) `
            ("analysis " + $analysis.width + "x" + $analysis.height + "; expected " + $expectedW + "x" + $expectedH + " (window " + $winW + "x" + $winH + "; crop '" + $crop + "')") $true
        Add-Check "screenshot is not mostly black" `
            (($analysis.dark_fraction -lt 0.92) -and $analysis.nonempty) `
            ("dark_fraction=" + $analysis.dark_fraction + " distinct=" + $analysis.distinct_colors + " mean_luma=" + $analysis.mean_luma) $true
        Add-Check "screenshot has many distinct colours" ($analysis.distinct_colors -ge 256) `
            ("distinct_colors=" + $analysis.distinct_colors + " (sampled=" + $analysis.distinct_colors_sampled + ")") $true
        Add-Check "white card is rendered by the mock UI" `
            (($analysis.near_white_fraction -ge 0.01) -and ($analysis.max_white_row -ge 120) -and ($analysis.white_rows_ge_100 -ge 40)) `
            ("near_white_fraction=" + $analysis.near_white_fraction + " max_white_row=" + $analysis.max_white_row + " rows>=100=" + $analysis.white_rows_ge_100) $true
        Add-Check "coloured UI elements are rendered" ($analysis.saturated_fraction -ge 0.002) `
            ("saturated_fraction=" + $analysis.saturated_fraction) $true
        $changed = 0
        if ($null -ne $analysis.diff) { $changed = $analysis.diff.changed_fraction }
        Add-Check "frames animate (screenshot differs 0.9 s later)" ($changed -ge 0.001) `
            ("changed_fraction=" + $changed + "; " + ($analysis.diff | ConvertTo-Json -Compress)) $true
    }

    # 5. Real mouse click at the window centre -> IDTC down/up back at the server.
    if (Test-Path -LiteralPath $InputLog) {
        $lineCountBefore = @(Get-Content -LiteralPath $InputLog -ErrorAction SilentlyContinue).Count
    } else {
        $lineCountBefore = 0
    }
    $click = Click-WindowCentre $window
    Add-Check "SendInput mouse click delivered" ($click.Moved -and $click.Down -and $click.Up) `
        ("screen=(" + $click.X + "," + $click.Y + ") MoveCursor=" + $click.Moved + " down=" + $click.Down + " up=" + $click.Up) $true
    $clickMessages = @(Wait-ForTouchRoundTrip $lineCountBefore 6)
    $touchDown = @($clickMessages | Where-Object { $_.type -eq "IDTC" -and $_.phase -eq 0 })
    $touchUp = @($clickMessages | Where-Object { $_.type -eq "IDTC" -and $_.phase -eq 2 })
    $touchTime = @($clickMessages | Where-Object { $_.type -eq "IDTM" })
    Add-Check "mock server received IDTC down and up" `
        (($touchDown.Count -gt 0) -and ($touchUp.Count -gt 0)) `
        (("IDTC down=" + $touchDown.Count + " up=" + $touchUp.Count + " after click; messages: " +
          (($clickMessages | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join " | "))) $true
    Add-Check "touch timestamp IDTM preceded the touch" `
        (($touchTime.Count -gt 0) -and ($touchDown.Count -gt 0) -and
         ($clickMessages.IndexOf($touchTime[0]) -lt $clickMessages.IndexOf($touchDown[0]))) `
        (("IDTM=" + $touchTime.Count + " first at index " + $clickMessages.IndexOf($touchTime[0]) + ", touch at index " + $clickMessages.IndexOf($touchDown[0]))) $true
    if ($touchDown.Count -gt 0 -and $touchUp.Count -gt 0) {
        $down = $touchDown[0]
        $up = $touchUp[0]
        $plausible = ($down.x -ge 0.0) -and ($down.x -le 1.0) -and ($down.y -ge 0.0) -and ($down.y -le 1.0) -and
            ([math]::Abs($down.x - $up.x) -lt 0.05) -and ([math]::Abs($down.y - $up.y) -lt 0.05)
        Add-Check "touch coordinates are plausible" $plausible `
            ("down=(" + $down.x + "," + $down.y + ") up=(" + $up.x + "," + $up.y + ")") $true
    }

    # 6. F11 full screen: style must change, and the app must survive it.
    [IdroidWin32]::ForceForeground($window) | Out-Null
    Start-Sleep -Milliseconds 400
    $foreground = ([IdroidWin32]::GetForegroundWindow() -eq $window)
    $styleBefore = [IdroidWin32]::WindowStyleBits($window).ToInt64()
    $f11Sent = [IdroidWin32]::KeyTap(0x7A, 0x57)   # VK_F11, scan 0x57
    Start-Sleep -Milliseconds 800
    $styleAfter = [IdroidWin32]::WindowStyleBits($window).ToInt64()
    $zoomed = [IdroidWin32]::IsZoomed($window)
    $caption = 0x00C00000
    $wentFull = (($styleAfter -band $caption) -eq 0) -and $zoomed
    Add-Check "F11 entered full screen (window style changed)" ($f11Sent -and $wentFull -and $foreground) `
        ("focused=" + $foreground + " sent=" + $f11Sent + " style 0x" + $styleBefore.ToString("X8") + " -> 0x" + $styleAfter.ToString("X8") + " zoomed=" + $zoomed) $true
    $launcher.Refresh()
    $aliveAfterF11 = -not $launcher.HasExited
    Add-Check "launcher survived F11" $aliveAfterF11 (Get-AliveEvidence $launcher) $true

    [IdroidWin32]::KeyTap(0x7A, 0x57) | Out-Null
    Start-Sleep -Milliseconds 800
    $styleRestored = [IdroidWin32]::WindowStyleBits($window).ToInt64()
    $launcher.Refresh()
    $aliveRestored = -not $launcher.HasExited
    Add-Check "F11 restored the window" ((($styleRestored -band $caption) -ne 0) -and $aliveRestored) `
        ("style back to 0x" + $styleRestored.ToString("X8") + "; " + (Get-AliveEvidence $launcher)) $true

    # 7. Optional rotation restart: same mock panel, launcher reads Rotation=90.
    if (-not $SkipRotation) {
        Close-Launcher $launcher
        $launcher = $null
        $disconnected = Wait-ForPattern $StatusLog '"event": "client_disconnected"' 15 1
        Add-Check "panel link closed on launcher exit" $disconnected `
            ("status records: " + (([regex]::Matches((Get-FileText $StatusLog), '"client_disconnected"')) | Measure-Object).Count + " disconnect(s)") $true

        $launcher2 = Start-LauncherProcess 90
        $window2 = Wait-ForWindow $launcher2.Id 25
        if ($window2 -eq [IntPtr]::Zero) {
            Add-Check "rotated launcher window found" $false "no window after restart with Rotation=90" $true
        } else {
            Add-Check "rotated launcher window found" $true ("hwnd=" + $window2) $true
            $launcherLog2 = Get-LauncherLogPath
            $remoteStarted2 = Start-RemoteRuntime $window2 $launcherLog2 20 2
            Add-Check "second launch started remote mode" $remoteStarted2 "Rotation=90 restart" $true
            $connected2 = Wait-ForPattern $StatusLog '"event": "client_connected"' 25 2
            Add-Check "launcher reconnected after restart" $connected2 `
                ("client connections=" + (([regex]::Matches((Get-FileText $StatusLog), '"client_connected"')) | Measure-Object).Count) $true
            Start-Sleep -Milliseconds 1600
            $crop2 = Get-SurfaceCrop $window2
            $captureInfo2 = Capture-WindowShot $window2 $ShotRot
            Add-Check "rotated screenshot captured" ((Test-Path -LiteralPath $ShotRot) -and ($captureInfo2 -like "PrintWindow*")) `
                ($captureInfo2) $true
            $analysisRot = Invoke-Analyzer $ShotRot "" $crop2
            if ($null -eq $analysisRot) {
                Add-Check "rotated screenshot measurable" $false "analyze_shot.py failed" $false
            } else {
                $rotOk = ($analysisRot.nonempty) -and ($analysisRot.distinct_colors -ge 256) -and
                    ($analysisRot.near_white_fraction -ge 0.01) -and ($analysisRot.saturated_fraction -ge 0.002)
                Add-Check "rotated frames still render the mock UI" $rotOk `
                    ("distinct=" + $analysisRot.distinct_colors + " near_white=" + $analysisRot.near_white_fraction + " saturated=" + $analysisRot.saturated_fraction + " dark=" + $analysisRot.dark_fraction) $false
                if ($null -ne $analysis) {
                    $rotDiff = Invoke-Analyzer $Shot $ShotRot ""
                    $rotChanged = 0
                    if ($null -ne $rotDiff -and $null -ne $rotDiff.diff) { $rotChanged = $rotDiff.diff.changed_fraction }
                    Add-Check "rotation changed the rendered picture" ($rotChanged -ge 0.02) `
                        ("changed_fraction=" + $rotChanged + " (rotated vs 0 deg)") $false
                }
            }
            $launcher2.Refresh()
            Add-Check "rotated launcher survived" (-not $launcher2.HasExited) (Get-AliveEvidence $launcher2) $false
        }
    } else {
        Add-Check "rotation restart" $true "skipped with -SkipRotation" $false
    }
} catch {
    Add-Check "verification run completed" $false $_.Exception.Message $true
} finally {
    Close-Launcher $launcher
    Close-Launcher $launcher2
    Start-Sleep -Milliseconds 300
    Stop-Server
    # Copy evidence out of the scratch dir before removing it.
    if (Test-Path -LiteralPath $ServerOut) {
        try { Copy-Item -LiteralPath $ServerOut -Destination $ServerLogCopy -Force } catch { }
    }
    if (Test-Path -LiteralPath $StatusLog) {
        try { Copy-Item -LiteralPath $StatusLog -Destination $StatusLogCopy -Force } catch { }
    }
    $launcherLogFinal = Get-LauncherLogPath
    if ($launcherLogFinal -and (Test-Path -LiteralPath $launcherLogFinal)) {
        try { Copy-Item -LiteralPath $launcherLogFinal -Destination $LauncherLogCopy -Force } catch { }
    }
    if (-not $KeepTemp) {
        try {
            if (Test-Path -LiteralPath $RunDir) { Remove-Item -LiteralPath $RunDir -Recurse -Force }
            if ((Test-Path -LiteralPath $TmpRoot) -and -not (Get-ChildItem -LiteralPath $TmpRoot -Force -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $TmpRoot -Force
            }
        } catch { }
    }
    Write-ResultFile
}

$failedRequired = @($checks | Where-Object { $_.Required -and $_.Status -ne "PASS" })
if ($failedRequired.Count -gt 0) { $exitCode = 1 }
Write-HostLine ""
Write-HostLine ("Result: " + $ResultPath)
Write-HostLine ("Required checks: " + (@($checks | Where-Object { $_.Required }).Count) + ", failed: " + $failedRequired.Count)
Write-HostLine ("Optional checks: " + (@($checks | Where-Object { -not $_.Required }).Count))
exit $exitCode
