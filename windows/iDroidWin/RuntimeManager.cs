// SPDX-License-Identifier: GPL-3.0-or-later
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace iDroidWin;

public enum RuntimeState { Stopped, Starting, Running, Stopping, Failed }

/// <summary>
/// Owns the Linux/ARM64 runtime that actually executes ikernel.
/// E1: WSL2 (native arm64 on ARM64 Windows). E2: QEMU system (x64 Windows).
/// The launcher never runs ikernel itself: on Windows there is no Linux kernel to host it.
/// </summary>
public sealed class RuntimeManager : IDisposable
{
    private Process? _process;
    private readonly StringBuilder _tail = new();
    private readonly object _gate = new();

    public RuntimeState State { get; private set; } = RuntimeState.Stopped;
    public string Mode { get; private set; } = "auto";
    public event Action<string>? Output;
    public event Action<RuntimeState>? StateChanged;

    public bool IsRunning
    {
        get
        {
            lock (_gate) return _process is { HasExited: false };
        }
    }

    public static bool IsArm64Windows =>
        RuntimeInformation.OSArchitecture == Architecture.Arm64;

    public static string SuggestedMode => IsArm64Windows ? "wsl" : "qemu";

    public string LastOutput
    {
        get { lock (_gate) return _tail.ToString(); }
    }

    public void Start(AppConfig cfg)
    {
        if (IsRunning) return;
        string mode = cfg.RuntimeMode == "auto" ? SuggestedMode : cfg.RuntimeMode;
        Mode = mode;
        SetState(RuntimeState.Starting);
        try
        {
            switch (mode)
            {
                case "wsl": StartWsl(cfg); break;
                case "qemu": StartQemu(cfg); break;
                case "remote":
                    // Nothing to start: the panel link points at an already-running host.
                    SetState(RuntimeState.Running);
                    Emit($"remote mode: expecting a panel link at {cfg.RemoteHost}:{cfg.PanelPort}");
                    return;
                default:
                    throw new InvalidOperationException($"unknown runtime mode '{mode}'");
            }
            SetState(RuntimeState.Running);
        }
        catch (Exception ex)
        {
            SetState(RuntimeState.Failed);
            Emit("runtime failed to start: " + ex.Message);
            throw;
        }
    }

    private void StartWsl(AppConfig cfg)
    {
        if (!IsArm64Windows)
        {
            throw new InvalidOperationException(
                "WSL2 on an x86_64 PC is an x86_64 Linux, which cannot run iDroid's arm64 iOS user space. " +
                "Use the QEMU runtime on this machine, or run the launcher on ARM64 Windows.");
        }
        var distros = WslDistros();
        if (!distros.Contains(cfg.WslDistro, StringComparer.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException(
                $"WSL distribution '{cfg.WslDistro}' was not found. Installed: " +
                (distros.Count == 0 ? "(none)" : string.Join(", ", distros)) +
                ". Import an arm64 Linux rootfs as that distribution (see docs/WINDOWS_DEPLOY.md).");
        }
        var psi = new ProcessStartInfo("wsl.exe")
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add("-d");
        psi.ArgumentList.Add(cfg.WslDistro);
        psi.ArgumentList.Add("--");
        psi.ArgumentList.Add("bash");
        psi.ArgumentList.Add("-lc");
        psi.ArgumentList.Add("exec " + cfg.WslRunCommand);
        psi.Environment["IDROID_REFRESH"] = cfg.RefreshHz.ToString();
        psi.Environment["IDROID_PANEL_PORT"] = cfg.PanelPort.ToString();
        Launch(psi, "wsl");
    }

    private void StartQemu(AppConfig cfg)
    {
        string script = Path.Combine(AppContext.BaseDirectory, cfg.QemuStartScript);
        if (!File.Exists(script))
        {
            throw new InvalidOperationException(
                $"QEMU runtime is not provisioned: {script} is missing. " +
                "Run runtime\\qemu\\provision.ps1 once (see docs/WINDOWS_DEPLOY.md).");
        }
        var psi = new ProcessStartInfo("powershell.exe")
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = Path.GetDirectoryName(script)!,
        };
        psi.ArgumentList.Add("-NoProfile");
        psi.ArgumentList.Add("-ExecutionPolicy");
        psi.ArgumentList.Add("Bypass");
        psi.ArgumentList.Add("-File");
        psi.ArgumentList.Add(script);
        psi.ArgumentList.Add("-MemoryMb");
        psi.ArgumentList.Add(cfg.VmMemoryMb.ToString());
        psi.ArgumentList.Add("-Cpus");
        psi.ArgumentList.Add(cfg.Cpus.ToString());
        psi.ArgumentList.Add("-PanelPort");
        psi.ArgumentList.Add(cfg.PanelPort.ToString());
        psi.ArgumentList.Add("-RefreshHz");
        psi.ArgumentList.Add(cfg.RefreshHz.ToString());
        Launch(psi, "qemu");
    }

    private void Launch(ProcessStartInfo psi, string label)
    {
        var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
        p.OutputDataReceived += (_, e) => { if (e.Data != null) Emit($"[{label}] {e.Data}"); };
        p.ErrorDataReceived += (_, e) => { if (e.Data != null) Emit($"[{label}!] {e.Data}"); };
        p.Exited += (_, _) =>
        {
            int code = -1;
            try { code = p.ExitCode; } catch { }
            Emit($"[{label}] exited with code {code}");
            lock (_gate)
            {
                if (ReferenceEquals(_process, p))
                {
                    _process = null;
                    if (State != RuntimeState.Stopping) SetState(RuntimeState.Stopped);
                }
            }
        };
        lock (_gate) _process = p;
        if (!p.Start()) throw new InvalidOperationException($"could not start {psi.FileName}");
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
        Emit($"started {label} runtime (pid {p.Id})");
    }

    public void Stop(AppConfig cfg, int timeoutMs = 15000)
    {
        Process? p;
        lock (_gate) p = _process;
        if (p == null)
        {
            SetState(RuntimeState.Stopped);
            return;
        }
        SetState(RuntimeState.Stopping);
        try
        {
            string mode = Mode;
            if (mode == "wsl")
            {
                // Ask the guest's ikernel to stop first; its children are Linux processes.
                RunCapture("wsl.exe", $"-d {cfg.WslDistro} -- bash -lc \"pkill -TERM -f '/usr/local/bin/ikernel' || true\"", 5000);
            }
            else if (mode == "qemu")
            {
                // ACPI power button reaches the guest's init; give it a chance to unmount.
                TryQemuPowerButton(cfg, p);
            }
            if (!p.WaitForExit(timeoutMs))
            {
                Emit("runtime did not stop in time; terminating");
                try { p.Kill(entireProcessTree: true); } catch { }
                p.WaitForExit(5000);
            }
        }
        catch (Exception ex)
        {
            Emit("stop: " + ex.Message);
        }
        finally
        {
            lock (_gate) _process = null;
            SetState(RuntimeState.Stopped);
        }
    }

    private void TryQemuPowerButton(AppConfig cfg, Process p)
    {
        // The provisioned VM exposes QEMU's monitor on a loopback port; if it does not, the
        // supervisor falls back to a clean process-tree kill after the timeout.
        try
        {
            using var c = new System.Net.Sockets.TcpClient();
            var task = c.ConnectAsync("127.0.0.1", cfg.PanelPort + 1000);
            if (!task.Wait(1000)) return;
            using var s = c.GetStream();
            var cmd = Encoding.ASCII.GetBytes("system_powerdown\n");
            s.Write(cmd);
            Emit("sent ACPI power button to the QEMU guest");
        }
        catch
        {
            // Monitor not available; the caller's timeout handles it.
        }
    }

    public static List<string> WslDistros()
    {
        var list = new List<string>();
        try
        {
            var psi = new ProcessStartInfo("wsl.exe")
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                // wsl.exe writes UTF-16LE, including when its output is redirected.
                StandardOutputEncoding = Encoding.Unicode,
                StandardErrorEncoding = Encoding.Unicode,
            };
            psi.ArgumentList.Add("-l");
            psi.ArgumentList.Add("-q");
            using var p = Process.Start(psi);
            if (p == null) return list;
            var stdout = p.StandardOutput.ReadToEndAsync();
            var stderr = p.StandardError.ReadToEndAsync();
            if (!p.WaitForExit(5000))
            {
                try { p.Kill(true); } catch { }
                return list;
            }
            foreach (var raw in (stdout.Result + stderr.Result).Split('\n'))
            {
                var name = raw.Trim().Trim('\0', '\r', ' ');
                if (name.Length > 0 && !name.StartsWith("Windows", StringComparison.OrdinalIgnoreCase)) list.Add(name);
            }
        }
        catch
        {
            // wsl.exe missing or WSL not installed: the caller explains what to install.
        }
        return list;
    }

    public static string RunCapture(string exe, string args, int timeoutMs)
    {
        var psi = new ProcessStartInfo(exe, args)
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
        };
        using var p = Process.Start(psi) ?? throw new InvalidOperationException($"could not start {exe}");
        var stdout = p.StandardOutput.ReadToEndAsync();
        var stderr = p.StandardError.ReadToEndAsync();
        if (!p.WaitForExit(timeoutMs))
        {
            try { p.Kill(true); } catch { }
            throw new TimeoutException($"{exe} {args} timed out");
        }
        return stdout.Result + stderr.Result;
    }

    private void Emit(string line)
    {
        lock (_gate)
        {
            _tail.AppendLine(line);
            if (_tail.Length > 200_000) _tail.Remove(0, _tail.Length - 150_000);
        }
        Log.Write(line);
        Output?.Invoke(line);
    }

    private void SetState(RuntimeState s)
    {
        State = s;
        StateChanged?.Invoke(s);
    }

    public void Dispose()
    {
        try
        {
            var p = _process;
            if (p is { HasExited: false }) p.Kill(entireProcessTree: true);
        }
        catch { }
    }
}
