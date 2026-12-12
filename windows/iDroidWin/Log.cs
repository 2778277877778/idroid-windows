// SPDX-License-Identifier: GPL-3.0-or-later
using System.Text;

namespace iDroidWin;

/// <summary>Thread-safe log sink for the UI and a rotating daily file.</summary>
public static class Log
{
    private static readonly object Gate = new();
    private static string _dir = AppConfig.DefaultDataDir();
    private static string? _path;
    private static readonly List<string> Recent = new();

    public static event Action<string>? Line;

    public static void Init(string dir)
    {
        lock (Gate)
        {
            _dir = dir;
            Directory.CreateDirectory(dir);
            _path = Path.Combine(dir, $"iDroidWin-{DateTime.Now:yyyyMMdd}.log");
        }
    }

    public static void Write(string message)
    {
        var line = $"{DateTime.Now:HH:mm:ss.fff} {message}";
        lock (Gate)
        {
            Recent.Add(line);
            if (Recent.Count > 500) Recent.RemoveRange(0, Recent.Count - 500);
            try
            {
                if (_path == null)
                {
                    Directory.CreateDirectory(_dir);
                    _path = Path.Combine(_dir, $"iDroidWin-{DateTime.Now:yyyyMMdd}.log");
                }
                File.AppendAllText(_path, line + Environment.NewLine, Encoding.UTF8);
            }
            catch
            {
                // Logging must never take the launcher down.
            }
        }
        try { Line?.Invoke(line); } catch { }
    }

    public static string[] Snapshot()
    {
        lock (Gate) return Recent.ToArray();
    }

    public static string LogPath
    {
        get { lock (Gate) return _path ?? Path.Combine(_dir, "iDroidWin.log"); }
    }
}
