// SPDX-License-Identifier: GPL-3.0-or-later
using System.Text.Json;

namespace iDroidWin;

/// <summary>Persistent launcher settings. Kept under %LOCALAPPDATA%\iDroidWin by default.</summary>
public sealed class AppConfig
{
    // auto: WSL on ARM64 Windows, QEMU on x64 Windows.
    public string RuntimeMode { get; set; } = "auto"; // auto | wsl | qemu | remote
    public string WslDistro { get; set; } = "iDroid";
    public string WslRunCommand { get; set; } = "/opt/idroid/run.sh";
    public string QemuStartScript { get; set; } = "runtime\\qemu\\start-idroid.ps1";
    public int VmMemoryMb { get; set; } = 8192;
    public int Cpus { get; set; } = 4;
    public int PanelPort { get; set; } = 27042;
    public int RefreshHz { get; set; } = 60;
    public string RemoteHost { get; set; } = "127.0.0.1";
    public int Rotation { get; set; } = 0; // 0, 90, 180, 270
    public string ScaleMode { get; set; } = "fit"; // fit | stretch
    public bool ShowFps { get; set; } = true;
    public string IpswPath { get; set; } = "";
    public string DataDir { get; set; } = DefaultDataDir();

    public static string DefaultDataDir()
    {
        // Tests and portable setups can redirect all state; never let a test touch the
        // user's real %LOCALAPPDATA%\iDroidWin.
        var overridden = Environment.GetEnvironmentVariable("IDROIDWIN_DATA");
        if (!string.IsNullOrWhiteSpace(overridden)) return overridden;
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "iDroidWin");
    }

    public static string ConfigPath => Path.Combine(DefaultDataDir(), "config.json");

    public static AppConfig Load()
    {
        try
        {
            if (File.Exists(ConfigPath))
            {
                var cfg = JsonSerializer.Deserialize<AppConfig>(File.ReadAllText(ConfigPath));
                if (cfg != null)
                {
                    if (string.IsNullOrWhiteSpace(cfg.DataDir)) cfg.DataDir = DefaultDataDir();
                    return cfg;
                }
            }
        }
        catch
        {
            // A broken config must not stop the launcher; defaults are safe.
        }
        return new AppConfig();
    }

    public void Save()
    {
        Directory.CreateDirectory(DefaultDataDir());
        File.WriteAllText(ConfigPath, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
    }

    public string FirmwareDir => Path.Combine(DataDir, "firmware");
    public string RootDir => Path.Combine(DataDir, "root");
    public string LogDir => Path.Combine(DataDir, "logs");

    public void EnsureDirs()
    {
        Directory.CreateDirectory(DataDir);
        Directory.CreateDirectory(FirmwareDir);
        Directory.CreateDirectory(LogDir);
    }
}
