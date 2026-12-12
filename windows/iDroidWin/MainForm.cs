// SPDX-License-Identifier: GPL-3.0-or-later
using System.Diagnostics;
using System.Drawing;
using System.Windows.Forms;

namespace iDroidWin;

public sealed class MainForm : Form
{
    private readonly AppConfig _cfg = AppConfig.Load();
    private readonly RuntimeManager _runtime = new();
    private readonly PanelSurface _surface = new();
    private readonly Label _status = new();
    private readonly Label _hint = new();
    private readonly RichTextBox _logBox = new();
    private readonly System.Windows.Forms.Timer _statusTimer = new();
    private readonly System.Windows.Forms.Timer _connectTimer = new();
    private PanelClient? _panel;
    private Panel? _homePage;
    private Button _startButton = new();
    private Button _stopButton = new();
    private int _connectAttempts;
    private bool _stopping;

    // Settings widgets.
    private ComboBox _modeCombo = new();
    private TextBox _distroText = new();
    private NumericUpDown _memNum = new();
    private NumericUpDown _cpusNum = new();
    private NumericUpDown _portNum = new();
    private ComboBox _rotationCombo = new();
    private CheckBox _stretchCheck = new();
    private TextBox _remoteText = new();
    private Label _firmwareStatus = new();
    private Button _downloadButton = new();

    public MainForm()
    {
        Text = "iDroid for Windows";
        MinimumSize = new Size(900, 600);
        Size = new Size(1180, 760);
        StartPosition = FormStartPosition.CenterScreen;
        AutoScaleMode = AutoScaleMode.Dpi;
        KeyPreview = true;

        _cfg.EnsureDirs();
        Log.Init(_cfg.LogDir);
        Log.Line += OnLogLine;
        Log.Write($"iDroid for Windows {Application.ProductVersion}; OS={Environment.OSVersion}; arch={System.Runtime.InteropServices.RuntimeInformation.OSArchitecture}");
        Log.Write($"data dir: {_cfg.DataDir}");

        BuildUi();
        WireRuntime();
        WirePanel();

        _statusTimer.Interval = 1000;
        _statusTimer.Tick += (_, _) => UpdateStatus();
        _statusTimer.Start();
        _connectTimer.Interval = 2000;
        _connectTimer.Tick += async (_, _) => await TryConnectAsync();

        UpdateStatus();
        ShowPage(_homePage!);
    }

    private void BuildUi()
    {
        var top = new TableLayoutPanel
        {
            Dock = DockStyle.Top,
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            ColumnCount = 3,
            RowCount = 2,
            BackColor = Color.FromArgb(24, 24, 28),
            Padding = new Padding(12, 6, 12, 6),
        };
        top.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        top.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        top.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        top.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        top.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        var title = new Label
        {
            Text = "iDroid",
            ForeColor = Color.White,
            Font = new Font("Segoe UI Semibold", 16f),
            AutoSize = true,
            Margin = new Padding(0),
        };
        var subtitle = new Label
        {
            Text = "iOS user space on a Linux/ARM64 runtime",
            ForeColor = Color.FromArgb(160, 160, 170),
            AutoSize = true,
            Margin = new Padding(2, 0, 0, 0),
        };
        _status.ForeColor = Color.FromArgb(180, 220, 180);
        _status.Dock = DockStyle.Fill;
        _status.TextAlign = ContentAlignment.MiddleCenter;
        _status.AutoSize = false;
        _status.Margin = new Padding(12, 0, 12, 0);
        _startButton.Text = "Start";
        _startButton.AutoSize = true;
        _startButton.AutoSizeMode = AutoSizeMode.GrowAndShrink;
        _startButton.MinimumSize = new Size(88, 34);
        _startButton.Padding = new Padding(10, 0, 10, 0);
        _startButton.Margin = new Padding(4);
        _startButton.Click += async (_, _) => await StartAsync();
        _stopButton.Text = "Stop";
        _stopButton.AutoSize = true;
        _stopButton.AutoSizeMode = AutoSizeMode.GrowAndShrink;
        _stopButton.MinimumSize = new Size(88, 34);
        _stopButton.Padding = new Padding(10, 0, 10, 0);
        _stopButton.Margin = new Padding(4);
        _stopButton.Enabled = false;
        _stopButton.Click += (_, _) => StopRuntime();
        var full = new Button
        {
            Text = "Full screen",
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            MinimumSize = new Size(96, 34),
            Padding = new Padding(10, 0, 10, 0),
            Margin = new Padding(4),
        };
        full.Click += (_, _) => ToggleFullScreen();
        var buttons = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill,
            FlowDirection = FlowDirection.RightToLeft,
            WrapContents = false,
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            Margin = new Padding(0),
            Padding = new Padding(0),
        };
        buttons.Controls.Add(full);
        buttons.Controls.Add(_stopButton);
        buttons.Controls.Add(_startButton);
        top.Controls.Add(title, 0, 0);
        top.Controls.Add(subtitle, 0, 1);
        top.Controls.Add(_status, 1, 0);
        top.SetRowSpan(_status, 2);
        top.Controls.Add(buttons, 2, 0);
        top.SetRowSpan(buttons, 2);

        var nav = new FlowLayoutPanel
        {
            Dock = DockStyle.Left,
            Width = 150,
            FlowDirection = FlowDirection.TopDown,
            WrapContents = false,
            Padding = new Padding(8),
            BackColor = Color.FromArgb(32, 32, 38),
        };
        var content = new Panel { Dock = DockStyle.Fill, BackColor = Color.FromArgb(18, 18, 22) };

        _homePage = BuildHomePage();
        var firmwarePage = BuildFirmwarePage();
        var settingsPage = BuildSettingsPage();
        var logsPage = BuildLogsPage();
        var aboutPage = BuildAboutPage();
        foreach (var p in new[] { _homePage, firmwarePage, settingsPage, logsPage, aboutPage })
        {
            p.Dock = DockStyle.Fill;
            p.Visible = false;
            content.Controls.Add(p);
        }

        void NavButton(string text, Panel page)
        {
            var b = new Button
            {
                Text = text,
                Width = 130,
                Height = 40,
                FlatStyle = FlatStyle.Flat,
                ForeColor = Color.White,
                BackColor = Color.FromArgb(44, 44, 52),
                TextAlign = ContentAlignment.MiddleLeft,
                Padding = new Padding(10, 0, 0, 0),
                Margin = new Padding(0, 0, 0, 6),
            };
            b.FlatAppearance.BorderSize = 0;
            b.Click += (_, _) => ShowPage(page);
            nav.Controls.Add(b);
        }
        NavButton("Home", _homePage);
        NavButton("Firmware", firmwarePage);
        NavButton("Settings", settingsPage);
        NavButton("Logs", logsPage);
        NavButton("About", aboutPage);

        Controls.Add(content);
        Controls.Add(nav);
        Controls.Add(top);
    }

    private Panel BuildHomePage()
    {
        var page = new Panel { BackColor = Color.Black };
        _surface.Dock = DockStyle.Fill;
        _surface.Rotation = _cfg.Rotation;
        _surface.ScaleModeStretch = _cfg.ScaleMode == "stretch";
        _surface.ShowFps = _cfg.ShowFps;
        _surface.SetConnected(false, "Runtime stopped — press Start");
        _hint.Dock = DockStyle.Bottom;
        _hint.Height = 26;
        _hint.TextAlign = ContentAlignment.MiddleLeft;
        _hint.Padding = new Padding(8, 0, 0, 0);
        _hint.ForeColor = Color.FromArgb(170, 170, 180);
        _hint.BackColor = Color.FromArgb(24, 24, 28);
        _hint.Text = "Mouse = touch · wheel = scroll · Esc/right-click = Home · volume keys = iOS volume · F11 = full screen";
        page.Controls.Add(_surface);
        page.Controls.Add(_hint);
        return page;
    }

    private Panel BuildFirmwarePage()
    {
        var page = new Panel { Padding = new Padding(24), BackColor = Color.FromArgb(24, 24, 28) };
        var layout = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 2 };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 180));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

        void Row(string label, Control control)
        {
            layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            layout.Controls.Add(new Label { Text = label, ForeColor = Color.Gainsboro, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 8, 8, 8) });
            layout.Controls.Add(control);
        }

        var choose = new Button { Text = "Choose a local IPSW…", AutoSize = true };
        choose.Click += (_, _) =>
        {
            using var dlg = new OpenFileDialog { Filter = "iOS firmware (*.ipsw)|*.ipsw|All files (*.*)|*.*" };
            if (dlg.ShowDialog(this) == DialogResult.OK)
            {
                _cfg.IpswPath = dlg.FileName;
                _cfg.Save();
                UpdateFirmwareStatus();
            }
        };
        _downloadButton.Text = "Download required members (≈11 GB)";
        _downloadButton.AutoSize = true;
        _downloadButton.Click += async (_, _) => await DownloadFirmwareAsync();

        var open = new Button { Text = "Open firmware folder", AutoSize = true };
        open.Click += (_, _) => OpenFolder(_cfg.FirmwareDir);

        _firmwareStatus.ForeColor = Color.Gainsboro;
        _firmwareStatus.AutoSize = true;
        _firmwareStatus.MaximumSize = new Size(700, 0);

        Row("Local IPSW", choose);
        Row("Download", _downloadButton);
        Row("Folder", open);
        Row("Status", _firmwareStatus);
        var note = new Label
        {
            Dock = DockStyle.Top,
            Height = 150,
            ForeColor = Color.FromArgb(170, 170, 180),
            Padding = new Padding(0, 16, 0, 0),
            Text = "Firmware preparation: the Windows fwprep can unpack AEA/APFS, prepare the shared cache, "
                 + "build the IOKit registry and write launchd jobs. The final Data-volume step runs the firmware's "
                 + "newfs_apfs through ikernel, which needs the Linux/ARM64 runtime; it runs automatically on first boot "
                 + "inside WSL2/QEMU. On an x64 PC, QEMU TCG is experimental and may take a long time.",
        };
        page.Controls.Add(note);
        page.Controls.Add(layout);
        UpdateFirmwareStatus();
        return page;
    }

    private Panel BuildSettingsPage()
    {
        var page = new Panel { Padding = new Padding(24), BackColor = Color.FromArgb(24, 24, 28) };
        var layout = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 2 };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 200));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 320));

        void Row(string label, Control control)
        {
            layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            layout.Controls.Add(new Label { Text = label, ForeColor = Color.Gainsboro, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 8, 8, 8) });
            layout.Controls.Add(control);
        }

        _modeCombo.Items.AddRange(new object[] { "auto", "wsl", "qemu", "remote" });
        _modeCombo.SelectedItem = _cfg.RuntimeMode;
        _modeCombo.Width = 200;
        _distroText.Text = _cfg.WslDistro;
        _distroText.Width = 200;
        _memNum.Minimum = 2048;
        _memNum.Maximum = 12288;
        _memNum.Increment = 512;
        _memNum.Value = Math.Clamp(_cfg.VmMemoryMb, 2048, 12288);
        _memNum.Width = 120;
        _cpusNum.Minimum = 1;
        _cpusNum.Maximum = 16;
        _cpusNum.Value = Math.Clamp(_cfg.Cpus, 1, 16);
        _portNum.Minimum = 1024;
        _portNum.Maximum = 65535;
        _portNum.Value = Math.Clamp(_cfg.PanelPort, 1024, 65535);
        var refreshNum = new NumericUpDown { Minimum = 30, Maximum = 120, Value = Math.Clamp(_cfg.RefreshHz, 30, 120), Width = 120 };
        _rotationCombo.Items.AddRange(new object[] { 0, 90, 180, 270 });
        _rotationCombo.SelectedItem = _cfg.Rotation;
        _stretchCheck.Text = "Stretch instead of keeping the aspect ratio";
        _stretchCheck.Checked = _cfg.ScaleMode == "stretch";
        _remoteText.Text = _cfg.RemoteHost;
        _remoteText.Width = 200;

        var save = new Button { Text = "Save settings", AutoSize = true };
        save.Click += (_, _) =>
        {
            _cfg.RuntimeMode = _modeCombo.SelectedItem?.ToString() ?? "auto";
            _cfg.WslDistro = _distroText.Text.Trim();
            _cfg.VmMemoryMb = (int)_memNum.Value;
            _cfg.Cpus = (int)_cpusNum.Value;
            _cfg.PanelPort = (int)_portNum.Value;
            _cfg.RefreshHz = (int)refreshNum.Value;
            _cfg.Rotation = (int)(_rotationCombo.SelectedItem ?? 0);
            _cfg.ScaleMode = _stretchCheck.Checked ? "stretch" : "fit";
            _cfg.RemoteHost = _remoteText.Text.Trim();
            _cfg.Save();
            _surface.Rotation = _cfg.Rotation;
            _surface.ScaleModeStretch = _cfg.ScaleMode == "stretch";
            Log.Write("settings saved");
            MessageBox.Show(this, "Settings saved.", "iDroid", MessageBoxButtons.OK, MessageBoxIcon.Information);
        };

        Row("Runtime mode", _modeCombo);
        Row("WSL distribution (ARM64)", _distroText);
        Row("VM memory (MB)", _memNum);
        Row("VM CPUs", _cpusNum);
        Row("Panel port", _portNum);
        Row("Refresh cap (Hz)", refreshNum);
        Row("Rotation", _rotationCombo);
        Row("Scaling", _stretchCheck);
        Row("Remote host", _remoteText);
        Row("", save);

        var note = new Label
        {
            Dock = DockStyle.Top,
            Height = 110,
            ForeColor = Color.FromArgb(170, 170, 180),
            Padding = new Padding(0, 16, 0, 0),
            Text = "auto: WSL2 on ARM64 Windows (native arm64, recommended), QEMU system on x64 Windows "
                 + "(software ARM64 emulation, experimental). QEMU needs 4-8 GB of guest RAM; leave the host enough "
                 + "to breathe. The panel port is the ikernel --panel-port; the launcher connects to it over loopback.",
        };
        page.Controls.Add(note);
        page.Controls.Add(layout);
        return page;
    }

    private Panel BuildLogsPage()
    {
        var page = new Panel { Padding = new Padding(16), BackColor = Color.FromArgb(24, 24, 28) };
        _logBox.Dock = DockStyle.Fill;
        _logBox.ReadOnly = true;
        _logBox.BackColor = Color.FromArgb(12, 12, 14);
        _logBox.ForeColor = Color.FromArgb(210, 210, 215);
        _logBox.Font = new Font("Consolas", 9f);
        _logBox.WordWrap = false;
        var bar = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 40 };
        var open = new Button { Text = "Open log folder", AutoSize = true };
        open.Click += (_, _) => OpenFolder(_cfg.LogDir);
        var copy = new Button { Text = "Copy all", AutoSize = true };
        copy.Click += (_, _) => Clipboard.SetText(_logBox.Text);
        bar.Controls.Add(open);
        bar.Controls.Add(copy);
        page.Controls.Add(_logBox);
        page.Controls.Add(bar);
        foreach (var line in Log.Snapshot()) _logBox.AppendText(line + Environment.NewLine);
        return page;
    }

    private Panel BuildAboutPage()
    {
        var page = new Panel { Padding = new Padding(24), BackColor = Color.FromArgb(24, 24, 28) };
        var text = new Label
        {
            Dock = DockStyle.Fill,
            ForeColor = Color.Gainsboro,
            Font = new Font("Segoe UI", 10f),
            Text =
                "iDroid for Windows — launcher and panel client\r\n\r\n" +
                "iDroid runs an unmodified iOS user space natively on arm64. On Windows the iOS user space " +
                "cannot run as a Win32 process: ikernel needs a real Linux kernel (fork, seccomp/SIGSYS, " +
                "memfd, MAP_FIXED). This launcher therefore drives a Linux/ARM64 runtime:\r\n" +
                "  • ARM64 Windows: WSL2 (native arm64 Linux, no CPU translation)\r\n" +
                "  • x64 Windows: QEMU system emulation (functional, slow, experimental)\r\n\r\n" +
                "The panel client implements iDroid's documented link (kernel/hostlink.h): IDFB/IDPW/IDSR " +
                "in, IDTC/IDKY/IDCR/IDTM out. GPU display link, audio, sensors and IPA install are not yet " +
                "implemented in this launcher; they are reported as unavailable rather than stubbed.\r\n\r\n" +
                "Status legend: implemented / compiled / tested / unverified. This build is implemented and " +
                "compiled; the protocol is tested against a mock panel server. iOS boot evidence depends on " +
                "the runtime and host architecture.",
        };
        var btn = new Button { Text = "Open data folder", AutoSize = true, Dock = DockStyle.Bottom };
        btn.Click += (_, _) => OpenFolder(_cfg.DataDir);
        page.Controls.Add(text);
        page.Controls.Add(btn);
        return page;
    }

    private void WireRuntime()
    {
        _runtime.Output += line => BeginInvoke(() =>
        {
            _logBox.AppendText(line + Environment.NewLine);
        });
        _runtime.StateChanged += s => BeginInvoke(() =>
        {
            _startButton.Enabled = s is RuntimeState.Stopped or RuntimeState.Failed;
            _stopButton.Enabled = s is RuntimeState.Running or RuntimeState.Starting;
            UpdateStatus();
        });
    }

    private void WirePanel()
    {
        _surface.Touch += (finger, phase, x, y) =>
        {
            try
            {
                _panel?.TimeNow();
                _panel?.Touch(finger, phase, x, y);
            }
            catch (Exception ex) { Log.Write("input: " + ex.Message); }
        };
        _surface.Key += (page, usage, down) =>
        {
            try { _panel?.Key(page, usage, down); }
            catch (Exception ex) { Log.Write("key: " + ex.Message); }
        };
        _surface.Wheel += amount =>
        {
            try { _panel?.Wheel(amount); }
            catch (Exception ex) { Log.Write("wheel: " + ex.Message); }
        };
    }

    private async Task StartAsync()
    {
        if (_runtime.IsRunning) return;
        _cfg.Save();
        _connectAttempts = 0;
        try
        {
            _runtime.Start(_cfg);
            _startButton.Enabled = false;
            _stopButton.Enabled = true;
            _surface.SetConnected(false, "Starting runtime…");
            _connectTimer.Start();
            Log.Write($"runtime mode: {_runtime.Mode}");
            UpdateStatus();
        }
        catch (Exception ex)
        {
            _connectTimer.Stop();
            Log.Write("start failed: " + ex.Message);
            MessageBox.Show(this, ex.Message, "iDroid could not start", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
        await Task.CompletedTask;
    }

    private void StopRuntime()
    {
        if (_stopping) return;
        _stopping = true;
        try
        {
            _connectTimer.Stop();
            DisconnectPanel();
            _surface.SetConnected(false, "Stopping…");
            _runtime.Stop(_cfg);
        }
        finally
        {
            _stopping = false;
            _startButton.Enabled = true;
            _stopButton.Enabled = false;
            _surface.SetConnected(false, "Runtime stopped — press Start");
            UpdateStatus();
        }
    }

    private async Task TryConnectAsync()
    {
        if (_panel?.Connected == true) return;
        if (!_runtime.IsRunning && _cfg.RuntimeMode != "remote" && _runtime.State != RuntimeState.Running)
        {
            return;
        }
        _connectAttempts++;
        string host = _cfg.RuntimeMode == "remote" ? _cfg.RemoteHost : "127.0.0.1";
        try
        {
            var client = new PanelClient();
            client.FrameReceived += f => BeginInvoke(() =>
            {
                _surface.SetFrame(f);
                _surface.SetConnected(true);
            });
            client.PowerChanged += (on, hz) => BeginInvoke(() =>
            {
                Log.Write($"panel power {(on ? "on" : "off")} refresh {hz} Hz");
                if (!on) _surface.SetConnected(false, "Panel is off");
            });
            client.SensorRate += (sensor, us) => Log.Write($"sensor {sensor} interval {us} us");
            client.Disconnected += reason => BeginInvoke(() =>
            {
                Log.Write("panel disconnected: " + reason);
                DisconnectPanel();
                _surface.SetConnected(false, "Panel link closed — waiting for the runtime");
                if (_runtime.IsRunning) _connectTimer.Start();
            });
            client.Note += s => Log.Write(s);
            client.Connect(host, _cfg.PanelPort);
            _panel = client;
            _connectTimer.Stop();
            _surface.SetConnected(true);
            Log.Write($"panel link ready on {host}:{_cfg.PanelPort}");
        }
        catch (Exception ex)
        {
            if (_connectAttempts % 5 == 0)
                Log.Write($"waiting for panel link on {host}:{_cfg.PanelPort} ({ex.Message})");
            if (_connectAttempts > 90) // ~3 minutes
            {
                _connectTimer.Stop();
                _surface.SetConnected(false, "No panel link. Check the runtime log.");
                Log.Write("gave up waiting for the panel link");
            }
        }
        await Task.CompletedTask;
    }

    private void DisconnectPanel()
    {
        var p = _panel;
        _panel = null;
        try { p?.Dispose(); } catch { }
    }

    private async Task DownloadFirmwareAsync()
    {
        _downloadButton.Enabled = false;
        using var cts = new CancellationTokenSource();
        try
        {
            var dl = new FirmwareDownloader();
            dl.Note += s => BeginInvoke(() =>
            {
                Log.Write("firmware: " + s);
                _firmwareStatus.Text = s;
            });
            dl.Progress += (name, done, total) => BeginInvoke(() =>
            {
                _firmwareStatus.Text = $"{name}: {done:N0} / {total:N0} bytes ({(total == 0 ? 0 : done * 100.0 / total):F1}%)";
            });
            await dl.DownloadAllAsync(_cfg.FirmwareDir, cts.Token);
            MessageBox.Show(this, "Firmware members downloaded and length-checked.", "iDroid", MessageBoxButtons.OK, MessageBoxIcon.Information);
        }
        catch (Exception ex)
        {
            Log.Write("firmware download failed: " + ex.Message);
            MessageBox.Show(this, ex.Message, "Download failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
        finally
        {
            _downloadButton.Enabled = true;
            UpdateFirmwareStatus();
        }
    }

    private void UpdateFirmwareStatus()
    {
        var lines = new List<string>();
        if (!string.IsNullOrEmpty(_cfg.IpswPath))
            lines.Add(File.Exists(_cfg.IpswPath) ? $"IPSW: {_cfg.IpswPath}" : $"IPSW (missing): {_cfg.IpswPath}");
        foreach (var m in FirmwareDownloader.PhoneMembers)
        {
            var (present, size) = FirmwareDownloader.Status(_cfg.FirmwareDir, m);
            lines.Add($"{m.Name}: {(present ? $"{size:N0} bytes" : "missing")} (expected {m.Size:N0})");
        }
        _firmwareStatus.Text = string.Join(Environment.NewLine, lines);
    }

    private void UpdateStatus()
    {
        string st = _runtime.State switch
        {
            RuntimeState.Running => _panel?.Connected == true ? "Running" : "Runtime up, waiting for panel",
            RuntimeState.Starting => "Starting…",
            RuntimeState.Stopping => "Stopping…",
            RuntimeState.Failed => "Failed — see log",
            _ => "Stopped",
        };
        _status.Text = $"{st}   [{(_cfg.RuntimeMode == "auto" ? RuntimeManager.SuggestedMode : _cfg.RuntimeMode)}]";
        if (_panel?.Connected == true)
        {
            _surface.SetFps(_panel.FramesPerSecond);
        }
    }

    private void ShowPage(Panel page)
    {
        var parent = page.Parent;
        if (parent != null)
        {
            foreach (Control c in parent.Controls)
                c.Visible = ReferenceEquals(c, page);
        }
        page.Visible = true;
        if (ReferenceEquals(page, _homePage)) _surface.Focus();
    }

    private void ToggleFullScreen()
    {
        if (FormBorderStyle == FormBorderStyle.None)
        {
            FormBorderStyle = FormBorderStyle.Sizable;
            WindowState = FormWindowState.Normal;
        }
        else
        {
            FormBorderStyle = FormBorderStyle.None;
            WindowState = FormWindowState.Maximized;
        }
    }

    private void OnLogLine(string line)
    {
        if (IsDisposed) return;
        try
        {
            if (InvokeRequired) BeginInvoke(() => OnLogLine(line));
            else
            {
                _logBox.AppendText(line + Environment.NewLine);
            }
        }
        catch { }
    }

    private static void OpenFolder(string path)
    {
        Directory.CreateDirectory(path);
        Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true });
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        try
        {
            _statusTimer.Stop();
            _connectTimer.Stop();
            DisconnectPanel();
            using var cts = new CancellationTokenSource(8000);
            _runtime.Stop(_cfg, 6000);
        }
        catch { }
        base.OnFormClosing(e);
    }

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
    {
        if (keyData == Keys.F11)
        {
            ToggleFullScreen();
            return true;
        }
        return base.ProcessCmdKey(ref msg, keyData);
    }
}
