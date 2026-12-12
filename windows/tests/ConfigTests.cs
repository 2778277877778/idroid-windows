// SPDX-License-Identifier: GPL-3.0-or-later
using System.Text.Json;

namespace iDroidWin.Tests;

/// <summary>
/// AppConfig persistence, redirected with IDROIDWIN_DATA so the tests never touch the real
/// %LOCALAPPDATA%\iDroidWin.
/// </summary>
internal static class ConfigTests
{
    public static IEnumerable<TestCase> Cases()
    {
        yield return new TestCase("Config_RoundTrip_IDROIDWIN_DATA_NoRealLocalAppDataWrites", ConfigRoundTrip);
    }

    private static string? ConfigRoundTrip()
    {
        using var temp = new TempDirectory("config");
        string? previous = Environment.GetEnvironmentVariable("IDROIDWIN_DATA");
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string realDir = Path.Combine(localAppData, "iDroidWin");
        string realConfig = Path.Combine(realDir, "config.json");
        bool realConfigExisted = File.Exists(realConfig);
        DateTime realConfigStamp = realConfigExisted ? File.GetLastWriteTimeUtc(realConfig) : default;
        long realConfigLength = realConfigExisted ? new FileInfo(realConfig).Length : 0;
        bool realDirExisted = Directory.Exists(realDir);

        try
        {
            Environment.SetEnvironmentVariable("IDROIDWIN_DATA", temp.Path);

            var expected = new AppConfig
            {
                RuntimeMode = "qemu",
                WslDistro = "iDroid-Test",
                WslRunCommand = "/opt/idroid/test-run.sh",
                QemuStartScript = @"runtime\qemu\test.ps1",
                VmMemoryMb = 2048,
                Cpus = 2,
                PanelPort = 27100,
                RemoteHost = "10.1.2.3",
                Rotation = 90,
                ScaleMode = "stretch",
                ShowFps = false,
                IpswPath = @"C:\firmware\iPhone14,7_test.ipsw",
                DataDir = Path.Combine(temp.Path, "data"),
            };

            Check.Equal(temp.Path, AppConfig.DefaultDataDir(), "DefaultDataDir honours IDROIDWIN_DATA");
            expected.Save();

            string expectedConfigPath = Path.Combine(temp.Path, "config.json");
            Check.Equal(expectedConfigPath, AppConfig.ConfigPath, "ConfigPath is under the temp data dir");
            Check.True(File.Exists(expectedConfigPath), $"config.json was not written to {expectedConfigPath}");
            Check.True(
                AppConfig.ConfigPath.StartsWith(temp.Path + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase),
                $"ConfigPath escaped the temp dir: {AppConfig.ConfigPath}");

            var loaded = AppConfig.Load();
            AssertSameConfig(expected, loaded);
            Check.Equal(expected.DataDir, loaded.DataDir, "loaded DataDir (round-trip through JSON)");

            loaded.EnsureDirs();
            Check.True(Directory.Exists(loaded.DataDir), "EnsureDirs creates the data dir");
            Check.True(Directory.Exists(loaded.FirmwareDir), "EnsureDirs creates the firmware dir");
            Check.True(Directory.Exists(loaded.LogDir), "EnsureDirs creates the logs dir");

            // A corrupt config must fall back to defaults rather than throw.
            File.WriteAllText(AppConfig.ConfigPath, "{ this is not valid json");
            var fallback = AppConfig.Load();
            Check.Equal("auto", fallback.RuntimeMode, "corrupt config falls back to RuntimeMode=auto");
            Check.Equal(temp.Path, fallback.DataDir, "corrupt config falls back to the redirected data dir");

            // The real profile must be byte-for-byte untouched.
            Check.Equal(realDirExisted, Directory.Exists(realDir), "real %LOCALAPPDATA%\\iDroidWin directory presence changed");
            Check.Equal(realConfigExisted, File.Exists(realConfig), "real %LOCALAPPDATA%\\iDroidWin\\config.json presence changed");
            if (realConfigExisted)
            {
                Check.Equal(realConfigStamp, File.GetLastWriteTimeUtc(realConfig),
                    "real config last-write time changed");
                Check.Equal(realConfigLength, new FileInfo(realConfig).Length,
                    "real config length changed");
            }

            return $"round-tripped 13 fields in {expectedConfigPath}; real config untouched";
        }
        finally
        {
            Environment.SetEnvironmentVariable("IDROIDWIN_DATA", previous);
        }
    }

    private static void AssertSameConfig(AppConfig expected, AppConfig actual)
    {
        Check.Equal(expected.RuntimeMode, actual.RuntimeMode, "RuntimeMode");
        Check.Equal(expected.WslDistro, actual.WslDistro, "WslDistro");
        Check.Equal(expected.WslRunCommand, actual.WslRunCommand, "WslRunCommand");
        Check.Equal(expected.QemuStartScript, actual.QemuStartScript, "QemuStartScript");
        Check.Equal(expected.VmMemoryMb, actual.VmMemoryMb, "VmMemoryMb");
        Check.Equal(expected.Cpus, actual.Cpus, "Cpus");
        Check.Equal(expected.PanelPort, actual.PanelPort, "PanelPort");
        Check.Equal(expected.RemoteHost, actual.RemoteHost, "RemoteHost");
        Check.Equal(expected.Rotation, actual.Rotation, "Rotation");
        Check.Equal(expected.ScaleMode, actual.ScaleMode, "ScaleMode");
        Check.Equal(expected.ShowFps, actual.ShowFps, "ShowFps");
        Check.Equal(expected.IpswPath, actual.IpswPath, "IpswPath");
        Check.Equal(expected.DataDir, actual.DataDir, "DataDir");
    }
}
