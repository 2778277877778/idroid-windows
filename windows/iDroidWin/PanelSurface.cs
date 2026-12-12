// SPDX-License-Identifier: GPL-3.0-or-later
using System.ComponentModel;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

namespace iDroidWin;

/// <summary>
/// Draws panel frames with letterboxing, DPI-aware scaling and rotation, and turns mouse,
/// wheel and keyboard input into the panel link's touch/key messages.
/// </summary>
public sealed class PanelSurface : Control
{
    private readonly object _gate = new();
    private Bitmap? _bitmap;
    private int _panelWidth;
    private int _panelHeight;
    private readonly HashSet<Keys> _keysDown = new();
    private bool _mouseDown;
    private string _placeholder = "No panel link yet";
    private int _fps;
    private bool _connected;

    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public int Rotation { get; set; } // 0, 90, 180, 270
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public bool ShowFps { get; set; } = true;

    public event Action<int, int, float, float>? Touch; // finger, phase (0 down, 1 move, 2 up, 3 cancel), x, y
    public event Action<int, int, bool>? Key;           // HID usage page, usage, down
    public event Action<float>? Wheel;

    public PanelSurface()
    {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.UserPaint | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
        BackColor = Color.Black;
        TabStop = true;
    }

    public void SetConnected(bool connected, string? text = null)
    {
        _connected = connected;
        if (text != null) _placeholder = text;
        Invalidate();
    }

    public void SetFrame(FrameData frame)
    {
        lock (_gate)
        {
            if (_bitmap == null || _panelWidth != frame.Width || _panelHeight != frame.Height)
            {
                _bitmap?.Dispose();
                _bitmap = new Bitmap(frame.Width, frame.Height, PixelFormat.Format32bppRgb);
                _panelWidth = frame.Width;
                _panelHeight = frame.Height;
            }
            var data = _bitmap.LockBits(new Rectangle(0, 0, frame.Width, frame.Height),
                ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
            try
            {
                int stride = data.Stride;
                int rowBytes = frame.Width * 4;
                if (stride == rowBytes)
                {
                    Marshal.Copy(frame.Pixels, 0, data.Scan0, rowBytes * frame.Height);
                }
                else
                {
                    for (int y = 0; y < frame.Height; y++)
                    {
                        Marshal.Copy(frame.Pixels, y * rowBytes, data.Scan0 + y * stride, rowBytes);
                    }
                }
            }
            finally
            {
                _bitmap.UnlockBits(data);
            }
        }
        Invalidate();
    }

    public void SetFps(int fps)
    {
        _fps = fps;
        if (ShowFps) Invalidate(new Rectangle(8, 8, 120, 24));
    }

    private (float width, float height) DestSize()
    {
        if (_panelWidth == 0 || _panelHeight == 0) return (0, 0);
        bool swapped = Rotation == 90 || Rotation == 270;
        float availW = ClientSize.Width;
        float availH = ClientSize.Height;
        if (availW <= 0 || availH <= 0) return (0, 0);
        float panelW = swapped ? _panelHeight : _panelWidth;
        float panelH = swapped ? _panelWidth : _panelHeight;
        float sx = availW / panelW;
        float sy = availH / panelH;
        if (ScaleModeStretch) return (_panelWidth * sx, _panelHeight * sy);
        float s = Math.Min(sx, sy);
        return (_panelWidth * s, _panelHeight * s);
    }

    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public bool ScaleModeStretch { get; set; }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        g.Clear(Color.Black);
        lock (_gate)
        {
            if (_bitmap != null)
            {
                var (dw, dh) = DestSize();
                var state = g.Save();
                g.TranslateTransform(ClientSize.Width / 2f, ClientSize.Height / 2f);
                g.RotateTransform(Rotation);
                g.InterpolationMode = dw >= _panelWidth ? InterpolationMode.NearestNeighbor : InterpolationMode.HighQualityBilinear;
                g.PixelOffsetMode = PixelOffsetMode.Half;
                g.DrawImage(_bitmap, -dw / 2f, -dh / 2f, dw, dh);
                g.Restore(state);
            }
            else
            {
                using var font = new Font("Segoe UI", 12f);
                using var brush = new SolidBrush(Color.FromArgb(200, 200, 200));
                var text = _placeholder;
                var size = g.MeasureString(text, font);
                g.DrawString(text, font, brush, (ClientSize.Width - size.Width) / 2, (ClientSize.Height - size.Height) / 2);
            }
        }

        if (ShowFps)
        {
            using var font = new Font("Consolas", 9f);
            using var brush = new SolidBrush(Color.FromArgb(180, 200, 255, 200));
            g.DrawString($"{( _connected ? "connected" : "offline")}  {_fps} fps  {_panelWidth}x{_panelHeight}", font, brush, 8, 8);
        }
    }

    private bool ClientToPanel(Point p, out float x, out float y)
    {
        x = y = 0;
        var (dw, dh) = DestSize();
        if (dw <= 0 || dh <= 0) return false;
        double cx = ClientSize.Width / 2.0, cy = ClientSize.Height / 2.0;
        double dx = p.X - cx, dy = p.Y - cy;
        double rad = -Rotation * Math.PI / 180.0;
        double rx = dx * Math.Cos(rad) - dy * Math.Sin(rad);
        double ry = dx * Math.Sin(rad) + dy * Math.Cos(rad);
        double u = rx / (dw / 2.0);
        double v = ry / (dh / 2.0);
        if (Math.Abs(u) > 1.0 || Math.Abs(v) > 1.0) return false;
        x = (float)Math.Clamp((u + 1.0) / 2.0, 0, 1);
        y = (float)Math.Clamp((v + 1.0) / 2.0, 0, 1);
        return true;
    }

    protected override void OnMouseDown(MouseEventArgs e)
    {
        base.OnMouseDown(e);
        Focus();
        if (e.Button == MouseButtons.Right)
        {
            Key?.Invoke(0x0C, 0x40, true); // Home
            Key?.Invoke(0x0C, 0x40, false);
            return;
        }
        if (e.Button != MouseButtons.Left) return;
        if (!ClientToPanel(e.Location, out float x, out float y)) return;
        _mouseDown = true;
        Capture = true;
        Touch?.Invoke(0, 0, x, y);
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        if (!_mouseDown) return;
        if (!ClientToPanel(e.Location, out float x, out float y)) return;
        Touch?.Invoke(0, 1, x, y);
    }

    protected override void OnMouseUp(MouseEventArgs e)
    {
        base.OnMouseUp(e);
        if (!_mouseDown || e.Button != MouseButtons.Left) return;
        _mouseDown = false;
        Capture = false;
        if (ClientToPanel(e.Location, out float x, out float y)) Touch?.Invoke(0, 2, x, y);
        else Touch?.Invoke(0, 3, 0.5f, 0.5f); // released outside the panel: cancel, not a tap
    }

    protected override void OnMouseLeave(EventArgs e)
    {
        base.OnMouseLeave(e);
        if (_mouseDown)
        {
            _mouseDown = false;
            Touch?.Invoke(0, 3, 0.5f, 0.5f); // cancel
        }
    }

    protected override void OnMouseWheel(MouseEventArgs e)
    {
        base.OnMouseWheel(e);
        Wheel?.Invoke(e.Delta / 120f);
    }

    protected override bool IsInputKey(Keys keyData) => true;

    protected override void OnKeyDown(KeyEventArgs e)
    {
        base.OnKeyDown(e);
        if (TryMap(e.KeyCode, out int page, out int usage))
        {
            // Auto-repeat must not produce repeated down events, and a key whose down was
            // consumed elsewhere (F11 for full screen) must not produce an unmatched up.
            if (_keysDown.Add(e.KeyCode)) Key?.Invoke(page, usage, true);
            e.Handled = true;
            e.SuppressKeyPress = true;
        }
    }

    protected override void OnKeyUp(KeyEventArgs e)
    {
        base.OnKeyUp(e);
        if (TryMap(e.KeyCode, out int page, out int usage) && _keysDown.Remove(e.KeyCode))
        {
            Key?.Invoke(page, usage, false);
            e.Handled = true;
            e.SuppressKeyPress = true;
        }
    }

    protected override void OnLostFocus(EventArgs e)
    {
        base.OnLostFocus(e);
        foreach (var key in _keysDown.ToArray())
        {
            if (TryMap(key, out int page, out int usage)) Key?.Invoke(page, usage, false);
        }
        _keysDown.Clear();
        if (_mouseDown)
        {
            _mouseDown = false;
            Touch?.Invoke(0, 3, 0.5f, 0.5f);
        }
    }

    /// <summary>Maps Windows virtual keys to the HID usages iOS consumes (consumer page 0x0C for phone keys).</summary>
    public static bool TryMap(Keys key, out int page, out int usage)
    {
        page = 0x07;
        usage = 0;
        if (key >= Keys.A && key <= Keys.Z) { usage = 0x04 + (key - Keys.A); return true; }
        if (key >= Keys.D0 && key <= Keys.D9) { usage = 0x1E + (key - Keys.D0); return true; }
        if (key >= Keys.NumPad0 && key <= Keys.NumPad9) { usage = 0x62 + (key - Keys.NumPad0); return true; }
        if (key >= Keys.F1 && key <= Keys.F12) { usage = 0x3A + (key - Keys.F1); return true; }
        switch (key)
        {
            case Keys.Enter: usage = 0x28; return true;
            case Keys.Escape: page = 0x0C; usage = 0x40; return true; // iOS Home
            case Keys.Back: usage = 0x2A; return true;
            case Keys.Tab: usage = 0x2B; return true;
            case Keys.Space: usage = 0x2C; return true;
            case Keys.OemMinus: usage = 0x2D; return true;
            case Keys.Oemplus: usage = 0x2E; return true;
            case Keys.OemOpenBrackets: usage = 0x2F; return true;
            case Keys.OemCloseBrackets: usage = 0x30; return true;
            case Keys.OemBackslash: usage = 0x31; return true;
            case Keys.OemSemicolon: usage = 0x33; return true;
            case Keys.OemQuotes: usage = 0x34; return true;
            case Keys.Oemtilde: usage = 0x35; return true;
            case Keys.Oemcomma: usage = 0x36; return true;
            case Keys.OemPeriod: usage = 0x37; return true;
            case Keys.OemQuestion: usage = 0x38; return true;
            case Keys.CapsLock: usage = 0x39; return true;
            case Keys.Insert: usage = 0x49; return true;
            case Keys.Home: usage = 0x4A; return true;
            case Keys.PageUp: usage = 0x4B; return true;
            case Keys.Delete: usage = 0x4C; return true;
            case Keys.End: usage = 0x4D; return true;
            case Keys.PageDown: usage = 0x4E; return true;
            case Keys.Right: usage = 0x4F; return true;
            case Keys.Left: usage = 0x50; return true;
            case Keys.Down: usage = 0x51; return true;
            case Keys.Up: usage = 0x52; return true;
            case Keys.VolumeUp: page = 0x0C; usage = 0xE9; return true;
            case Keys.VolumeDown: page = 0x0C; usage = 0xEA; return true;
            case Keys.VolumeMute: page = 0x0C; usage = 0xE2; return true;
            case Keys.BrowserBack: page = 0x0C; usage = 0x40; return true;
            case Keys.Sleep: page = 0x0C; usage = 0x30; return true; // power
            default: return false;
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            lock (_gate)
            {
                _bitmap?.Dispose();
                _bitmap = null;
            }
        }
        base.Dispose(disposing);
    }
}
