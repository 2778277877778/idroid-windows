// SPDX-License-Identifier: GPL-3.0-or-later
using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Text;

namespace iDroidWin;

/// <summary>
/// Headless verification of the panel protocol without iOS: a mock panel server sends a
/// known frame and power message, the real PanelClient decodes it, then the client's touch
/// is checked byte-for-byte. Run with --selftest; the result is written next to the exe.
/// </summary>
internal static class SelfTest
{
    public static int Run()
    {
        var log = new StringBuilder();
        try
        {
            File.WriteAllText(Path.Combine(AppContext.BaseDirectory, "selftest-start.txt"), "started " + DateTime.Now.ToString("O"));
            log.AppendLine("start");
            using var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start();
            int port = ((IPEndPoint)listener.LocalEndpoint).Port;
            log.AppendLine($"mock panel listening on 127.0.0.1:{port}");

            var frameSeen = new ManualResetEventSlim();
            var touchChecked = new ManualResetEventSlim();
            string? error = null;

            var server = Task.Run(() =>
            {
                try
                {
                    using var c = listener.AcceptTcpClient();
                    using var s = c.GetStream();
                    // 2x2 frame: red, green, blue, white, as RGBA8.
                    byte[] pixels =
                    {
                        255, 0, 0, 255,
                        0, 255, 0, 255,
                        0, 0, 255, 255,
                        255, 255, 255, 255,
                    };
                    var hdr = new byte[16];
                    BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(0), 0x42464449); // IDFB
                    BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(4), 2);
                    BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(8), 2);
                    BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(12), 7);
                    s.Write(hdr);
                    s.Write(pixels);
                    var pw = new byte[16];
                    BinaryPrimitives.WriteUInt32LittleEndian(pw.AsSpan(0), 0x57504449); // IDPW
                    BinaryPrimitives.WriteUInt32LittleEndian(pw.AsSpan(4), 1);
                    BinaryPrimitives.WriteUInt32LittleEndian(pw.AsSpan(8), 60);
                    s.Write(pw);
                    s.Flush();

                    var msg = new byte[20];
                    uint magic = 0;
                    for (int i = 0; i < 4; i++)
                    {
                        ReadExactly(s, msg, 20);
                        magic = BinaryPrimitives.ReadUInt32LittleEndian(msg.AsSpan(0));
                        if (magic == 0x4D544449) // IDTM: the timestamp precedes the touch
                        {
                            ulong ns = BinaryPrimitives.ReadUInt64LittleEndian(msg.AsSpan(4));
                            log.AppendLine($"time: {ns} ns");
                            if (ns == 0) error = "timestamp was zero";
                            continue;
                        }
                        break;
                    }
                    int finger = (int)BinaryPrimitives.ReadUInt32LittleEndian(msg.AsSpan(4));
                    int phase = (int)BinaryPrimitives.ReadUInt32LittleEndian(msg.AsSpan(8));
                    float x = BinaryPrimitives.ReadSingleLittleEndian(msg.AsSpan(12));
                    float y = BinaryPrimitives.ReadSingleLittleEndian(msg.AsSpan(16));
                    log.AppendLine($"touch: magic=0x{magic:X8} finger={finger} phase={phase} x={x:F3} y={y:F3}");
                    if (magic != 0x43544449 || finger != 0 || phase != 1 || Math.Abs(x - 0.25f) > 0.001 || Math.Abs(y - 0.75f) > 0.001)
                        error = "touch message mismatch";
                    touchChecked.Set();
                }
                catch (Exception ex)
                {
                    error = ex.Message;
                    touchChecked.Set();
                }
            });

            using var client = new PanelClient();
            client.FrameReceived += f =>
            {
                log.AppendLine($"frame: {f.Width}x{f.Height} seq={f.Sequence} firstB={f.Pixels[0]} firstG={f.Pixels[1]} firstR={f.Pixels[2]}");
                if (f.Width != 2 || f.Height != 2 || f.Sequence != 7) error = "frame header mismatch";
                // RGBA red (255,0,0) must become BGRA (0,0,255) in memory.
                if (f.Pixels[0] != 0 || f.Pixels[1] != 0 || f.Pixels[2] != 255 || f.Pixels[3] != 255)
                    error = "RGBA->BGRA conversion mismatch";
                frameSeen.Set();
            };
            client.PowerChanged += (on, hz) => log.AppendLine($"power: on={on} hz={hz}");
            client.Note += m => log.AppendLine(m);
            client.Connect("127.0.0.1", port);
            if (!frameSeen.Wait(5000)) throw new TimeoutException("no frame received");
            client.TimeNow();
            client.Touch(0, 1, 0.25f, 0.75f);
            if (!touchChecked.Wait(5000)) throw new TimeoutException("mock server did not receive touch");
            server.Wait(3000);

            // Key mapping is part of the wire contract; test the phone keys and Home.
            if (!PanelSurface.TryMap(Keys.Escape, out int p1, out int u1) || p1 != 0x0C || u1 != 0x40)
                error = "Escape/Home mapping mismatch";
            if (!PanelSurface.TryMap(Keys.VolumeUp, out int p2, out int u2) || p2 != 0x0C || u2 != 0xE9)
                error = "VolumeUp mapping mismatch";
            if (!PanelSurface.TryMap(Keys.A, out int p3, out int u3) || p3 != 0x07 || u3 != 0x04)
                error = "keyboard A mapping mismatch";

            log.AppendLine(error == null ? "PASS" : "FAIL: " + error);
            var code = Finish(log, error == null ? 0 : 1);
            Environment.Exit(code);
            return code;
        }
        catch (Exception ex)
        {
            log.AppendLine("FAIL: " + ex);
            var code = Finish(log, 1);
            Environment.Exit(code);
            return code;
        }
    }

    private static int Finish(StringBuilder log, int code)
    {
        try
        {
            var path = Path.Combine(AppContext.BaseDirectory, "selftest-result.txt");
            File.WriteAllText(path, log.ToString(), Encoding.UTF8);
        }
        catch { }
        return code;
    }

    private static void ReadExactly(Stream s, byte[] buf, int count)
    {
        int off = 0;
        while (off < count)
        {
            int n = s.Read(buf, off, count - off);
            if (n <= 0) throw new EndOfStreamException();
            off += n;
        }
    }
}
