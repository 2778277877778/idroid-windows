// SPDX-License-Identifier: GPL-3.0-or-later
using System.Buffers.Binary;
using System.Diagnostics;
using System.Net.Sockets;

namespace iDroidWin;

/// <summary>One panel frame, converted from the link's RGBA8 to BGRA8 for a 32bpp DIB.</summary>
public sealed class FrameData
{
    public required byte[] Pixels { get; init; }
    public required int Width { get; init; }
    public required int Height { get; init; }
    public required uint Sequence { get; init; }
}

/// <summary>
/// Client for iDroid's panel link (kernel/hostlink.h): 16-byte server headers
/// (IDFB/IDPW/IDSR) and 20-byte (48 for IDDM) client messages, little-endian, TCP.
/// </summary>
public sealed class PanelClient : IDisposable
{
    public const int DefaultPort = 27042;
    private const uint FrameMagic = 0x42464449;   // 'IDFB'
    private const uint PowerMagic = 0x57504449;   // 'IDPW'
    private const uint SensorRateMagic = 0x52534449; // 'IDSR'
    private const uint TouchMagic = 0x43544449;   // 'IDTC'
    private const uint KeyMagic = 0x594B4449;     // 'IDKY'
    private const uint WheelMagic = 0x52434449;   // 'IDCR'
    private const uint TimeMagic = 0x4D544449;    // 'IDTM'
    private const uint NoPicturesMagic = 0x504E4449; // 'IDNP'

    private readonly object _sendGate = new();
    private TcpClient? _client;
    private NetworkStream? _stream;
    private Thread? _reader;
    private volatile bool _running;
    private int _frames;
    private long _fpsWindow = Stopwatch.GetTimestamp();

    public bool Connected => _client?.Connected == true && _running;
    public int FramesPerSecond { get; private set; }

    public event Action<FrameData>? FrameReceived;
    public event Action<bool, int>? PowerChanged;   // on, refresh Hz
    public event Action<int, int>? SensorRate;      // sensor, microseconds
    public event Action<string>? Disconnected;
    public event Action<string>? Note;

    public void Connect(string host, int port)
    {
        Dispose();
        _client = new TcpClient { NoDelay = true };
        _client.Connect(host, port);
        _stream = _client.GetStream();
        _running = true;
        _reader = new Thread(ReadLoop) { IsBackground = true, Name = "panel-reader" };
        _reader.Start();
        Note?.Invoke($"panel link connected to {host}:{port}");
    }

    private void ReadLoop()
    {
        var header = new byte[16];
        try
        {
            while (_running && _stream != null)
            {
                ReadExactly(_stream, header, 16);
                uint magic = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(0));
                if (magic == FrameMagic)
                {
                    int w = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(4)));
                    int h = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(8)));
                    uint seq = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(12));
                    if (w <= 0 || h <= 0 || w > 16384 || h > 16384 || (long)w * h * 4 > 512L * 1024 * 1024)
                        throw new InvalidDataException($"implausible frame size {w}x{h}");
                    long bytes = (long)w * h * 4;
                    var rgba = new byte[bytes];
                    ReadExactly(_stream, rgba, (int)bytes);
                    // The link sends RGBA8; Windows' 32bpp DIB wants BGRA in memory.
                    for (long i = 0; i < bytes; i += 4)
                    {
                        (rgba[i], rgba[i + 2]) = (rgba[i + 2], rgba[i]);
                    }
                    CountFrame();
                    FrameReceived?.Invoke(new FrameData { Pixels = rgba, Width = w, Height = h, Sequence = seq });
                }
                else if (magic == PowerMagic)
                {
                    bool on = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(4)) != 0;
                    int hz = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(8)));
                    PowerChanged?.Invoke(on, hz);
                }
                else if (magic == SensorRateMagic)
                {
                    int sensor = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(4)));
                    int us = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(8)));
                    SensorRate?.Invoke(sensor, us);
                }
                else
                {
                    throw new InvalidDataException($"unknown panel header 0x{magic:X8}");
                }
            }
        }
        catch (Exception ex)
        {
            if (_running) Disconnected?.Invoke(ex.Message);
        }
        finally
        {
            _running = false;
        }
    }

    private void CountFrame()
    {
        _frames++;
        long now = Stopwatch.GetTimestamp();
        double seconds = (now - _fpsWindow) / (double)Stopwatch.Frequency;
        if (seconds >= 1.0)
        {
            FramesPerSecond = (int)(_frames / seconds);
            _frames = 0;
            _fpsWindow = now;
        }
    }

    private static void ReadExactly(Stream stream, byte[] buffer, int count)
    {
        int off = 0;
        while (off < count)
        {
            int n = stream.Read(buffer, off, count - off);
            if (n <= 0) throw new EndOfStreamException("panel link closed");
            off += n;
        }
    }

    private void Send(ReadOnlySpan<byte> message)
    {
        lock (_sendGate)
        {
            if (_stream == null || !_running) throw new InvalidOperationException("panel link is not connected");
            _stream.Write(message);
        }
    }

    public void Touch(int finger, int phase, float x, float y)
    {
        Span<byte> b = stackalloc byte[20];
        BinaryPrimitives.WriteUInt32LittleEndian(b[..4], TouchMagic);
        BinaryPrimitives.WriteUInt32LittleEndian(b[4..8], (uint)finger);
        BinaryPrimitives.WriteUInt32LittleEndian(b[8..12], (uint)phase);
        BinaryPrimitives.WriteSingleLittleEndian(b[12..16], x);
        BinaryPrimitives.WriteSingleLittleEndian(b[16..20], y);
        Send(b);
    }

    public void Key(int usagePage, int usage, bool down)
    {
        Span<byte> b = stackalloc byte[20];
        BinaryPrimitives.WriteUInt32LittleEndian(b[..4], KeyMagic);
        BinaryPrimitives.WriteUInt32LittleEndian(b[4..8], (uint)usagePage);
        BinaryPrimitives.WriteUInt32LittleEndian(b[8..12], (uint)usage);
        BinaryPrimitives.WriteUInt32LittleEndian(b[12..16], down ? 1u : 0u);
        BinaryPrimitives.WriteUInt32LittleEndian(b[16..20], 0);
        Send(b);
    }

    public void Wheel(float amount)
    {
        Span<byte> b = stackalloc byte[20];
        BinaryPrimitives.WriteUInt32LittleEndian(b[..4], WheelMagic);
        BinaryPrimitives.WriteSingleLittleEndian(b[4..8], amount);
        b[8..20].Clear();
        Send(b);
    }

    /// <summary>Tells the server when the input that follows happened (CLOCK_MONOTONIC ns).</summary>
    public void TimeNow()
    {
        Span<byte> b = stackalloc byte[20];
        BinaryPrimitives.WriteUInt32LittleEndian(b[..4], TimeMagic);
        // The raw Stopwatch value times 1e9 overflows Int64 after a few minutes of uptime;
        // widen before multiplying so the 64-bit nanosecond timestamp stays monotonic.
        ulong ns = (ulong)((UInt128)(ulong)Stopwatch.GetTimestamp() * 1_000_000_000UL / (ulong)Stopwatch.Frequency);
        BinaryPrimitives.WriteUInt64LittleEndian(b[4..12], ns);
        BinaryPrimitives.WriteUInt64LittleEndian(b[12..20], 0);
        Send(b);
    }

    /// <summary>Ask for every picture, including the ones the GPU host displays itself.</summary>
    public void RequestAllPictures(bool all)
    {
        Span<byte> b = stackalloc byte[20];
        BinaryPrimitives.WriteUInt32LittleEndian(b[..4], NoPicturesMagic);
        BinaryPrimitives.WriteUInt32LittleEndian(b[4..8], all ? 0u : 1u);
        b[8..20].Clear();
        Send(b);
    }

    public void Dispose()
    {
        _running = false;
        try { _stream?.Dispose(); } catch { }
        try { _client?.Dispose(); } catch { }
        _stream = null;
        _client = null;
    }
}
