// SPDX-License-Identifier: GPL-3.0-or-later
using System.Windows.Forms;

namespace iDroidWin;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Contains("--selftest", StringComparer.OrdinalIgnoreCase))
        {
            return SelfTest.Run();
        }
        try
        {
            ApplicationConfiguration.Initialize();
            Application.Run(new MainForm());
            return 0;
        }
        catch (Exception ex)
        {
            // A GUI app has no console; keep the failure where a user can find it.
            string dir = Environment.GetEnvironmentVariable("IDROIDWIN_DATA")
                ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "iDroidWin");
            try
            {
                Directory.CreateDirectory(dir);
                File.WriteAllText(Path.Combine(dir, "startup-error.txt"),
                    DateTime.Now.ToString("O") + Environment.NewLine + ex);
            }
            catch
            {
            }
            MessageBox.Show("iDroid could not start:" + Environment.NewLine + Environment.NewLine + ex.Message,
                "iDroid for Windows", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}
